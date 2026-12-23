#!/usr/bin/env python3
"""OMP monitor tests. Git, session files and OMP lease queries are local fixtures."""
from datetime import datetime, timezone
import json
import shutil
import os
import subprocess
import time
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
        self.sleep_log, self.sleep_append = self.root / "sleeps", self.root / "sleep-append"

    def flight(self, *args, lease="held", session_file=True):
        env = os.environ | {
            "PATH": f"{self.bin}:{os.environ.get('PATH', '')}",
            "PI_SESSION_FILE": str(self.parent) if session_file else "",
            "PI_SESSION_ID": "parent",
            "IN_FLIGHT_HARNESS": "omp",
            "AGENT_DISPATCH_STATE_DIR": str(self.root / "claims"),
            "OMP_LEASE_MODE": lease,
            "OMP_LEASE_PATH": str(self.lease_log),
            "SLEEP_LOG": str(self.sleep_log),
            "SLEEP_APPEND": str(self.sleep_append),
            "SLEEP_RECORD": str(self.record()),
        }
        return subprocess.run(
            [str(self.native_executable), os.path.join(SCRIPTS, "in-flight.sh"), *args], cwd=self.repo, env=env,
            text=True, capture_output=True, timeout=10,
        )

    def stub_sleep(self, body):
        """sleep 을 body 로 바꾼다. 부른 초는 $SLEEP_LOG 에 body 가 적는다."""
        stub = self.bin / "sleep"
        stub.write_text("#!/usr/bin/env bash\n" + body + "\n")
        stub.chmod(0o755)

    def sleeps(self):
        return self.sleep_log.read_text().split() if self.sleep_log.exists() else []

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
        for record, line in ((fixtures.api_error(), "    API 오류 429 429 rate limit\n"),
                             (fixtures.budget_notice(), "    OMP budget notice [budget notice] You have used 200 requests"),
                             (fixtures.budget_stop(), "    OMP budget stop Request budget crossed; ")):
            self.child()
            self.append([self.fresh_message(), record])
            result = self.flight("--agent", "Implement122", "--wait", "--interval", "1")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(result.stdout.startswith("WORKING Implement122 "), result.stdout)
            self.assertIn(line, result.stdout)

    def test_rearmed_wait_does_not_end_for_what_was_already_told(self):
        now = int(time.time())
        told = fail_then_edit(["FAIL a"] * 3, now - 60) + [fixtures.budget_notice(now - 60), fixtures.budget_stop(now - 60), fixtures.api_error(now - 60)]
        self.child()
        self.append(told)
        self.stub_sleep('printf "%s\\n" "$1" >> "$SLEEP_LOG"; [ "$(wc -l < "$SLEEP_LOG")" -lt 3 ] || cat "$SLEEP_APPEND" >> "$SLEEP_RECORD"')
        self.sleep_append.write_text(json.dumps(fixtures.budget_notice(now)) + "\n")
        result = self.flight("--agent", "Implement122", "--after", str(now - 10), "--wait", "--interval", "7")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.sleeps(), ["7"] * 3)
        self.assertTrue(result.stdout.startswith("WORKING Implement122 "), result.stdout)
        self.assertRegex(result.stdout, r"\n    NONCONVERGENT bash \| bash test.sh .* \(--after 앞\)\n")
        self.assertRegex(result.stdout, r"\n    API 오류 429 .* \(--after 앞\)\n")
        self.assertRegex(result.stdout, r"\n    OMP budget stop .* \(--after 앞\)\n")
        self.assertNotRegex(result.stdout, r"\n    OMP budget notice .*--after 앞")

    def test_budget_notice_before_after_is_only_evidence(self):
        now = int(time.time())
        self.child()
        self.append([fixtures.budget_notice(now - 60), self.fresh_message()])
        result = self.flight("--agent", "Implement122", "--after", str(now - 10))
        self.assertTrue(result.stdout.startswith("WORKING Implement122 "), result.stdout)
        self.assertRegex(result.stdout, r"\n    OMP budget notice \[budget notice\] .* \(--after 앞\)\n")

    def fake_clock(self):
        """지금에서 시작해 가짜 sleep 만 앞으로 돌리는 시계. $SLEEP_APPEND 가 있으면 세 번째 잠에서 기록에 덧붙인다."""
        clock = self.root / "clock"
        clock.write_text(str(int(time.time())))
        self.stub_sleep(f'printf "%s\\n" "$1" >> "$SLEEP_LOG"; echo $(( $(cat "{clock}") + $1 )) > "{clock}.new"; mv "{clock}.new" "{clock}"\n'
                        '[ "$(wc -l < "$SLEEP_LOG")" != 3 ] || [ ! -f "$SLEEP_APPEND" ] || cat "$SLEEP_APPEND" >> "$SLEEP_RECORD"')
        date = self.bin / "date"
        date.write_text(f'#!/usr/bin/env bash\nif [ "$1" = +%s ]; then cat "{clock}"; else exec {shutil.which("date")} "$@"; fi\n')
        date.chmod(0o755)

    def test_wait_holds_until_idle_min_for_a_record_not_written_yet(self):
        header = fixtures.child_header(self.parent)
        for started in (None, "", fixtures.TITLE[:20], fixtures.TITLE, header[:-30]):
            if started is not None:
                self.record().write_text(started)
            self.fake_clock()
            self.sleep_log.unlink(missing_ok=True)
            result = self.flight("--agent", "Implement122", "--wait", "--interval", "250", "--idle-min", "10")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(self.sleeps(), ["250", "250", "100"], started)
            self.assertTrue(result.stdout.startswith("UNKNOWN Implement122 - -\n    OMP 기록을 읽지 못했다("), result.stdout)
            self.sleep_log.unlink()
            result = self.flight("--agent", "Implement122")
            self.assertTrue(result.stdout.startswith("UNKNOWN Implement122 - -\n    OMP 기록을 읽지 못했다("), result.stdout)
            self.assertEqual(self.sleeps(), [])

    def test_wait_goes_on_when_the_record_appears(self):
        self.fake_clock()
        self.sleep_append.write_text(fixtures.child_header(self.parent) + "".join(
            json.dumps(entry) + "\n" for entry in fail_then_edit(["FAIL a"] * 3)))
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "60", "--idle-min", "10")
        self.assertEqual(self.sleeps(), ["60"] * 3)
        self.assertTrue(result.stdout.startswith("NONCONVERGENT Implement122 "), result.stdout)

    def test_wait_ends_at_the_third_failed_edit_of_one_file(self):
        self.child()
        *twice, call, result = self.edits(*["a.sh"] * 3)
        self.append(twice)
        self.fake_clock()
        self.sleep_append.write_text(json.dumps(call) + "\n" + json.dumps(result) + "\n")
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "60")
        self.assertEqual(self.sleeps(), ["60"] * 3)
        self.assertTrue(result.stdout.startswith("NONCONVERGENT Implement122 "), result.stdout)
        self.assertIn("\n    NONCONVERGENT edit | a.sh | tool_error | no match for try 2 ", result.stdout)

    def test_a_character_cut_in_half_does_not_hide_the_verdict(self):
        half = "\ud83d"  # 출력을 UTF-16 단위로 자른 자리에 남는 짝 없는 서로게이트
        self.child()
        self.append([entry for n in range(3) for entry in tool_pair(n, f"bash {half}.sh", value=f"FAIL {half} cut")])
        result = self.flight("--agent", "Implement122")
        self.assertIn("NONCONVERGENT bash | bash \\ud83d.sh | tool_error | FAIL \\ud83d cut", result.stdout)

    def test_check_min_ends_a_wait_without_a_record(self):
        self.fake_clock()
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "60", "--idle-min", "10", "--check-min", "1")
        self.assertEqual(self.sleeps(), ["60"])
        self.assertTrue(result.stdout.startswith("UNKNOWN Implement122 - -\n"), result.stdout)
        self.assertTrue(result.stdout.endswith("\n    보고 확인 1분 경과\n"), result.stdout)

    def test_wait_ends_at_once_for_a_record_that_waiting_cannot_fix(self):
        self.stub_sleep("exit 1")
        broken = {"부모가 다르다": fixtures.child_header("/elsewhere.jsonl"), "깨진 header": '{"type":"session","ver\n', "header 가 아니다": '{"type":"message"}\n'}
        for name, content in broken.items():
            self.record().write_text(content)
            result = self.flight("--agent", "Implement122", "--wait", "--interval", "1")
            self.assertTrue(result.stdout.startswith("UNKNOWN Implement122 - -\n"), (name, result.stdout))
        self.record().unlink()
        self.parent.write_text("")
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "1")
        self.assertTrue(result.stdout.startswith("UNKNOWN Implement122 - -\n"), result.stdout)

    def test_check_min_ends_a_working_wait(self):
        self.child()
        self.append([self.fresh_message()])
        self.fake_clock()
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "600", "--idle-min", "90", "--check-min", "60")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.sleeps(), ["600"] * 6)
        self.assertTrue(result.stdout.startswith("WORKING Implement122 60 "), result.stdout)
        self.assertTrue(result.stdout.endswith("\n    보고 확인 60분 경과\n"), result.stdout)

    def test_load_is_evidence_that_never_ends_a_wait(self):
        self.child()
        self.append(self.edits(*(f"{n}.sh" for n in range(300))) + [self.fresh_message()])
        self.fake_clock()
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "600", "--check-min", "10")
        self.assertEqual(self.sleeps(), ["600"])
        self.assertTrue(result.stdout.startswith("WORKING Implement122 10 "), result.stdout)
        self.assertIn("\n    요청 301, 실패 edit 300/300\n", result.stdout)
        self.child()
        result = self.flight("--agent", "Implement122")
        self.assertIn("\n    요청 0\n", result.stdout)

    def test_successful_assistant_clears_previous_api_error(self):
        self.child()
        self.append([fixtures.api_error(), self.fresh_message()])
        result = self.flight("--agent", "Implement122")
        self.assertNotIn("API 오류", result.stdout)

    def test_wait_ends_at_the_third_failure_with_edits_between(self):
        self.child()
        self.append(fail_then_edit(["FAIL a"] * 3))
        result = self.flight("--agent", "Implement122", "--wait", "--interval", "1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.startswith("NONCONVERGENT Implement122 "), result.stdout)
        self.assertRegex(result.stdout, r"\n    NONCONVERGENT bash \| bash test\.sh .* -- 같은 실패 두 번에 전제 점검, 이 판정에서 오케스트레이터가 확인; 중단하지 않음\n")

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
