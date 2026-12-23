#!/usr/bin/env python3
"""Local unit tests for the streaming OMP JSONL adapter."""
import importlib.util
import json
import tempfile
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path

SPEC = importlib.util.spec_from_file_location("omp_state", Path(__file__).with_name("omp-state.py"))
omp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(omp)


TITLE = json.dumps({"type": "title", "v": 1, "title": "", "pad": "  "}) + "\n"


def child_header(parent):
    return TITLE + json.dumps({
        "type": "session", "version": 3, "id": "child", "cwd": "/repo", "parentSession": str(parent), "forkTrigger": "task",
    }) + "\n"


def iso(at=None):
    return datetime.fromtimestamp(time.time() if at is None else at, timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def message(role, content, at=None, **fields):
    if isinstance(content, str):
        content = [{"type": "text", "text": content}]
    return {"type": "message", "timestamp": iso(at), "message": {"role": role, "content": content, **fields}}


def tool_call(n, target="bash test.sh", tool="bash", at=None, **arguments):
    arguments = {"command" if tool == "bash" else "path": target, **arguments}
    return message("assistant", [{"type": "toolCall", "id": f"call_{n}", "name": tool, "arguments": arguments}], at, stopReason="toolUse")


def tool_result(n, error, value, tool="bash", at=None, **details):
    return message("toolResult", value, at, toolCallId=f"call_{n}", toolName=tool, isError=error, details=details)


def tool_pair(n, target="bash test.sh", error=True, value="FAIL case a\n\n[exit code 1]", tool="bash", at=None, **arguments):
    return [tool_call(n, target, tool, at, **arguments), tool_result(n, error, value, tool, at)]


def edit_ok(n, at=None):
    return tool_pair(n, "a.sh", False, "ok", "edit", at)


def fail_then_edit(values, at=None):
    """시험 실패 뒤 편집 성공을 values 의 본문마다 되풀이한 기록이다."""
    return [entry for n, value in enumerate(values)
            for entry in tool_pair(f"t{n}", value=value, at=at) + edit_ok(f"e{n}", at)]


class OmpStateTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        # OMP 19.8.9 의 배치: <cwd 키>/<시각>_<세션 id>.jsonl 과 그 이름의 디렉터리 안 <agent id>.jsonl
        self.parent = self.root / "sessions/-repo/2026-12-22T09-00-08-034Z_parent.jsonl"
        self.children = self.parent.with_suffix("")
        self.children.mkdir(parents=True)
        self.parent.write_text(TITLE + json.dumps({"type": "session", "version": 3, "id": "parent", "cwd": "/repo"}) + "\n")

    def tearDown(self):
        self.temp.cleanup()

    def read(self, name="Implement122"):
        return omp.agent(str(self.parent), name, 0, "parent")

    def record(self, name="Implement122"):
        return self.children / f"{name}.jsonl"

    def child(self, name="Implement122"):
        self.record(name).write_text(child_header(self.parent))

    def append(self, records, name="Implement122"):
        with self.record(name).open("a") as out:
            for record in records:
                json.dump(record, out)
                out.write("\n")

    def test_identity_errors_and_bounded_name(self):
        self.assertEqual(self.parent.stat().st_size > 0, True)
        self.assertEqual(omp.header(str(self.parent), "parent")["id"], "parent")
        for value, ident in [("", "parent"), ("relative.jsonl", "parent"), (str(self.parent), "other")]:
            with self.assertRaises(ValueError):
                omp.header(value, ident)
        with self.assertRaises(FileNotFoundError):
            self.read()
        self.child()
        self.assertEqual(self.read()["rec"], str(self.record()))
        for name in ("../other", "a/b", "122"):
            with self.assertRaises(ValueError):
                self.read(name)

    def test_sibling_record_is_read_only_without_nested_one(self):
        sibling = self.parent.with_name("Implement122.jsonl")
        sibling.write_text(child_header(self.parent))
        self.assertEqual(self.read()["rec"], str(sibling))
        self.child()
        self.assertEqual(self.read()["rec"], str(self.record()))

    def test_child_anchor_mismatch_or_invalid_header_is_unknown(self):
        self.child("other")
        self.record("other").write_text(child_header("/elsewhere.jsonl"))
        with self.assertRaises(ValueError):
            self.read("other")
        self.child("broken")
        with self.record("broken").open("a") as out:
            out.write("{bad json}\n")
        with self.assertRaises(json.JSONDecodeError):
            self.read("broken")

    def test_two_same_failures_premise_then_three_nonconvergent(self):
        for count, warning in [(1, False), (2, True), (3, True)]:
            name = f"count{count}"
            self.child(name)
            self.append((item for n in range(count) for item in tool_pair(n)), name)
            result = self.read(name)
            self.assertEqual("premise" in result, warning)
            self.assertEqual("nonconvergent" in result, count >= 3)

    def test_different_family_does_not_form_a_streak(self):
        self.child()
        self.append((item for n in range(3) for item in tool_pair(n, target=f"other{n}.sh")))
        result = self.read()
        self.assertNotIn("premise", result)
        self.assertNotIn("nonconvergent", result)

    def judged(self, records):
        """새 하위 기록에 records 를 쓰고 (전제 점검, 수렴 안 함) 여부를 낸다."""
        self.child()
        self.append(records)
        result = self.read()
        return "premise" in result, "nonconvergent" in result

    def test_success_of_the_same_call_resets_its_streak(self):
        failed = "FAIL case a\n\n[exit code 1]"
        self.assertEqual(self.judged(fail_then_edit([failed] * 3)), (True, True))
        passed = tool_pair("ok", error=False, value="pass 1 fail 0")
        self.assertEqual(self.judged(fail_then_edit([failed] * 3) + passed), (False, False))
        self.assertEqual(self.judged(fail_then_edit([failed] * 3) + passed + fail_then_edit([failed] * 2)), (True, False))

    def test_different_failure_of_the_same_call_resets_its_streak(self):
        tail = "log line\n" * 200 + "%d failed, 10 passed"
        self.assertEqual(self.judged(fail_then_edit([tail % 3, tail % 3, tail % 2])), (False, False))
        self.assertEqual(self.judged(fail_then_edit([tail % 3] * 3)), (True, True))

    def test_other_calls_do_not_touch_the_streak(self):
        records = [entry for n in range(3) for entry in
                   tool_pair(f"t{n}") + tool_pair(f"o{n}", "bash other.sh", value=f"FAIL {n}")]
        self.assertEqual(self.judged(records), (True, True))
        self.assertIn("bash | bash test.sh | tool_error | FAIL case a", self.read()["nonconvergent"])

    def test_elapsed_and_clock_times_are_not_part_of_a_failure(self):
        for values in (["FAIL a\n\n[took 3.01s]", "FAIL a\n\n[took 1m2.5s]", "FAIL a\n\n[took 900ms]"],
                       ["FAIL a in 3 seconds", "FAIL a in 1.5 seconds", "FAIL a in 12 seconds"],
                       ["09:00:01 FAIL a", "09:01:59.123 FAIL a", "10:00:00 FAIL a"],
                       ["2026-12-22T09:00:08.034Z FAIL a", "2026-12-22 09:00:09 FAIL a", "2026-12-23T01:02:03+09:00 FAIL a"]):
            self.assertEqual(self.judged(fail_then_edit(values)), (True, True), values)
        self.assertEqual(self.judged(fail_then_edit(["a.sh:12:34: bad", "a.sh:13:34: bad", "a.sh:14:34: bad"])), (False, False))

    def test_intent_argument_is_not_part_of_a_call(self):
        records = [entry for n in range(3) for entry in
                   [message("assistant", [{"type": "toolCall", "id": f"call_{n}", "name": "yield", "arguments": {"i": f"try {n}", "data": 1}}]),
                    tool_result(n, True, "schema mismatch", "yield")]]
        self.assertEqual(self.judged(records), (True, True))
        self.assertNotIn("try", self.read()["nonconvergent"])

    def test_resume_resets_every_streak(self):
        twice, once = fail_then_edit(["FAIL a"] * 2), tool_pair("last", value="FAIL a")
        incoming = {"type": "custom_message", "customType": "irc:incoming", "content": "<irc>\ncontinue\n</irc>", "timestamp": iso()}
        self.assertEqual(self.judged(twice + [message("user", "continue")] + once), (False, False))
        self.assertEqual(self.judged(twice + [incoming] + once), (False, False))
        self.assertEqual(self.judged(twice + [message("user", "[Wait interrupted by message]", steering=True)] + once), (True, True))

    def test_calls_that_never_ran_are_not_failures(self):
        aborted = "Tool was not executed because the run was aborted: Request was aborted."
        self.assertEqual(self.judged([tool_result(n, True, aborted) for n in range(3)]), (False, False))

    def test_numeric_tool_id_matches_string_result_id(self):
        self.child()
        records = tool_pair(1, "a.sh", value="No such file", tool="edit")
        records[0]["message"]["content"][0]["id"] = 101
        records[1]["message"]["toolCallId"] = "101"
        self.append(records)
        records = tool_pair(2, "a.sh", value="No such file", tool="edit")
        records[0]["message"]["content"][0]["id"] = 102
        records[1]["message"]["toolCallId"] = "102"
        self.append(records)
        self.assertTrue(self.read()["premise"].startswith("edit | a.sh | not_found"))

    def test_custom_timestamp_suffix_uses_integer_trace(self):
        self.assertEqual(omp.epoch("2026-01-01T00:00:00.001+09:00"), 1767193200)
        self.assertEqual(omp.epoch("2026-01-01T00:00:00.001Z"), 1767225600)

    def test_soft_budget_and_api_status_remain_separate(self):
        self.child()
        self.append([
            {"type": "message", "message": {"role": "assistant", "stopReason": "error", "errorStatus": 429, "errorMessage": "quota"}},
            {"type": "message", "message": {"role": "assistant", "stopReason": "error", "errorStatus": 503, "errorMessage": "unavailable"}},
            {"type": "message", "message": {"role": "user", "content": "You used 200 requests (soft budget: 200). Wrap up now"}},
        ])
        result = self.read()
        self.assertEqual(result["api"], "503\tunavailable")
        self.assertEqual(result["budget"], "You used 200 requests (soft budget: 200). Wrap up now")
        self.assertNotIn("assistant_count", result)

    def test_streaming_toolless_trace(self):
        self.child()
        self.append([{"type": "message", "timestamp": "2026-01-01T00:00:00+09:00", "message": {"role": "assistant", "content": []}}, {"type": "model_usage", "timestamp": "2026-01-01T00:00:01Z", "data": "x" * 5_000_000}])
        result = self.read()
        self.assertEqual(result["last"], "1767193200")
        self.assertNotIn("nonconvergent", result)


if __name__ == "__main__":
    unittest.main()
