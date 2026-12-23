#!/usr/bin/env python3
"""OMP monitor tests. Git, session files and OMP lease queries are local fixtures."""
from datetime import datetime, timezone
import json
import shutil
import os
import subprocess
import unittest

from pathlib import Path
from importlib.util import spec_from_file_location, module_from_spec

fixture_loader = spec_from_file_location("_omp_test_fixtures", Path(__file__).with_name("test-omp-state.py"))
fixtures = module_from_spec(fixture_loader)
fixture_loader.loader.exec_module(fixtures)
OmpStateTests = fixtures.OmpStateTests
tool_pair, fail_then_edit = fixtures.tool_pair, fixtures.fail_then_edit

SCRIPTS = os.path.dirname(__file__)


class MonitorTests(OmpStateTests):
    def setUp(self):
        super().setUp()
        self.repo = os.path.join(str(self.root), "repo")
        os.mkdir(self.repo)
        subprocess.run(["git", "-C", self.repo, "init", "-q"], check=True, capture_output=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.omp = self.bin / "omp"
        self.omp.write_text('''#!/usr/bin/env bash
set -eu
printf '%s\\n' "$@" > "$OMP_LEASE_PATH"
case $OMP_LEASE_MODE in
    held) printf '{"held":["%s"],"unknown":[]}\n' "$5" ;;
  empty) printf '%s\n' '{"unknown":["other"],"held":[]}' ;;
  fail) exit 1 ;;
esac
''')
        self.omp.chmod(0o755)
        self.native_executable = self.root / "omp"
        shutil.copy2("/bin/bash", self.native_executable)
        self.native = subprocess.Popen([str(self.native_executable), "-c", "read -r"], stdin=subprocess.PIPE)
        self.addCleanup(self.native.wait)
        self.addCleanup(self.native.terminate)
        self.addCleanup(self.native.stdin.close)
        self.gh = self.bin / "gh"
        self.gh.write_text("""#!/usr/bin/env bash
case "$*" in
  (pr list*) printf '[]\\n' ;;
  (repo view*) printf 'o/r\\n' ;;
  *) printf 'unsupported mock gh call: %s\\n' "$*" >&2; exit 2 ;;
esac
""")
        self.gh.chmod(0o755)
        self.other = self.root / "other.jsonl"
        self.other.write_text(json.dumps({"type": "session", "id": "other"}) + "\n")
        self.claim = self.root / "claims/claims/o_r_141.json"
        self.claim.parent.mkdir(parents=True)
        self.lease_log = self.root / "leases"

    def flight(self, *args, lease="held", session_file=True):
        env = os.environ | {
            "PATH": f"{self.bin}:{os.environ.get('PATH', '')}",
            "PI_SESSION_FILE": str(self.parent) if session_file else "",
            "PI_SESSION_ID": "parent",
            "IN_FLIGHT_HARNESS": "omp",
            "AGENT_DISPATCH_STATE_DIR": str(self.root / "claims"),
            "OMP_LEASE_MODE": lease,
            "OMP_LEASE_PATH": str(self.lease_log),
        }
        return subprocess.run(
            [str(self.native_executable), os.path.join(SCRIPTS, "in-flight.sh"), *args], cwd=self.repo, env=env,
            text=True, capture_output=True, timeout=10,
        )

    def write_claim(self):
        self.claim.write_text(json.dumps({
            "pid": self.native.pid, "procStart": "-", "name": "omp:other",
            "sessionId": "other", "sessionFile": str(self.other),
        }))

    def fresh_message(self):
        return {
            "type": "message", "timestamp": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
            "message": {"role": "assistant", "content": [], "stopReason": "stop"},
        }

    def test_foreign_claim_and_peers_use_verified_lease(self):
        self.write_claim()
        result = self.flight("--repo", "o/r", "141")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("session\nlease\n--json\n--\nother\n", self.lease_log.read_text())
        self.assertIn("#141 BUSY", result.stdout)
        self.assertIn("omp:other", result.stdout)
        result = self.flight("--peers", "--repo", "o/r")
        self.assertIn("omp:other", result.stdout)
        self.assertIn("claim #141", result.stdout)
        for mode in ("fail", "empty"):
            result = self.flight("--repo", "o/r", "141", lease=mode)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("#141 MAYBE", result.stdout)
        result = self.flight("--peers", "--repo", "o/r", lease="empty")
        self.assertIn("OMP session lease 확인 불가", result.stdout)
        self.assertNotIn("#141 MAYBE", result.stdout)

        # A live non-OMP pid with a valid lease cannot forge BUSY.
        worker = self.root / "worker"
        shutil.copy2("/bin/bash", worker)
        process = subprocess.Popen([str(worker), "-c", "read -r"], stdin=subprocess.PIPE)
        self.addCleanup(process.wait)
        self.addCleanup(process.terminate)
        self.addCleanup(process.stdin.close)
        self.claim.write_text(self.claim.read_text().replace(str(self.native.pid), str(process.pid)))
        result = self.flight("--repo", "o/r", "141")
        self.assertIn("#141 MAYBE", result.stdout)
        self.assertIn("live OMP 프로세스가 아니다", result.stdout)

    def test_own_claim_release_and_nonpersistent_unknown(self):
        result = self.flight("--claim", "--repo", "o/r", "141")
        self.assertEqual(result.returncode, 0, result.stderr)
        claim = json.loads(self.claim.read_text())
        self.assertIsInstance(claim["pid"], int)
        self.assertEqual(claim["sessionId"], "parent")
        self.assertEqual(claim["sessionFile"], str(self.parent))
        self.assertGreater(int(claim["procStart"]), 1)
        result = self.flight("--release", "--repo", "o/r", "141")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.claim.exists())
        result = self.flight("--agent", "Implement122", session_file=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("UNKNOWN Implement122", result.stdout)
        self.assertIn("PI_SESSION_FILE", result.stdout)

    def test_stale_timestamp_and_after_response(self):
        self.child()
        message = self.fresh_message()
        message["timestamp"] = 946684800
        self.append([message])
        result = self.flight("--agent", "Implement122")
        self.assertIn("STALLED Implement122", result.stdout)
        self.append([self.fresh_message()])
        result = self.flight("--agent", "Implement122", "--after", "946684801")
        self.assertIn("깨움 뒤 응답", result.stdout)

    def test_current_parent_identity_is_required_for_agent_trace(self):
        self.child()
        self.append([self.fresh_message()])
        result = self.flight("--agent", "Implement122")
        self.assertIn("WORKING Implement122", result.stdout)
        self.parent.write_text(json.dumps({"type": "session", "id": "other"}) + "\n")
        result = self.flight("--agent", "Implement122")
        self.assertIn("UNKNOWN Implement122", result.stdout)

    def test_wait_stops_for_api_and_budget_evidence(self):
        self.child()
        error = self.fresh_message()
        error["message"]["stopReason"] = "error"
        error["message"]["errorStatus"] = 503
        error["message"]["errorMessage"] = "unavailable"
        notice = self.fresh_message()
        notice["message"] = {"role": "user", "content": "soft budget: 200. Wrap up now after 200 requests"}
        self.append([self.fresh_message(), error, notice])
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("API 오류 503 unavailable", result.stdout)
        self.assertIn("OMP budget notice soft budget: 200", result.stdout)

    def test_successful_assistant_clears_previous_api_error(self):
        self.child()
        self.test_wait_stops_for_api_and_budget_evidence()
        self.append([self.fresh_message()])
        result = self.flight("--agent", "Implement122")
        self.assertNotIn("API 오류", result.stdout)

    def test_wait_ends_at_the_third_failure_with_edits_between(self):
        self.child()
        self.append(fail_then_edit(["FAIL a"] * 3))
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.startswith("NONCONVERGENT Implement122 "), result.stdout)

    def test_working_and_recovery_after_nonconvergence(self):
        self.child()
        self.append([self.fresh_message()])
        result = self.flight("--agent", "Implement122")
        self.assertIn("WORKING Implement122", result.stdout)
        self.append(tool_pair(1) + tool_pair(2) + tool_pair(3))
        result = self.flight("--agent", "Implement122")
        self.assertIn("NONCONVERGENT Implement122", result.stdout)
        self.assertIn("bash | bash test.sh", result.stdout)
        self.append(tool_pair(4, error=False, value="ok"))
        result = self.flight("--agent", "Implement122")
        self.assertNotIn("NONCONVERGENT", result.stdout)


if __name__ == "__main__":
    unittest.main()
