#!/usr/bin/env python3
"""Local unit tests for the streaming OMP JSONL adapter."""
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location("omp_state", Path(__file__).with_name("omp-state.py"))
omp = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(omp)


TITLE = json.dumps({"type": "title", "v": 1, "title": "", "pad": "  "}) + "\n"


def child_header(parent):
    return TITLE + json.dumps({
        "type": "session", "version": 3, "id": "child", "cwd": "/repo", "parentSession": str(parent), "forkTrigger": "task",
    }) + "\n"


def tool_pair(n, target="a.sh", error=True, value="No such file", tool="bash"):
    return [
        {"type": "message", "message": {"role": "assistant", "content": [{"type": "toolCall", "id": str(n), "name": tool, "arguments": {"path": target}}]}},
        {"type": "message", "message": {"role": "toolResult", "toolCallId": str(n), "toolName": tool, "isError": error, "content": value}},
    ]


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

    def test_success_resets_streak(self):
        self.child()
        for n in range(6):
            self.append(tool_pair(n, error=n != 3, value="No such file" if n != 3 else "ok"))
        result = self.read()
        self.assertIn("premise", result)
        self.assertNotIn("nonconvergent", result)

    def test_numeric_tool_id_matches_string_result_id(self):
        self.child()
        records = tool_pair(1, tool="edit")
        records[0]["message"]["content"][0]["id"] = 101
        records[1]["message"]["toolCallId"] = "101"
        self.append(records)
        records = tool_pair(2, tool="edit")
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
