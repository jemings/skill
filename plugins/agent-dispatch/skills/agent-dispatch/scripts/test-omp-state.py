#!/usr/bin/env python3
"""Local unit tests for the streaming OMP JSONL adapter."""
import importlib.util
import itertools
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


def call_pair(n, tool, arguments, error=True, value="not found"):
    call = {"type": "toolCall", "id": f"call_{n}", "name": tool, "arguments": arguments}
    return [message("assistant", [call], stopReason="toolUse"), tool_result(n, error, value, tool)]


def budget_notice(at=None):
    return message("user", "[budget notice] You have used 200 requests in this run (soft budget: 200). Wrap up now: "
                   "finish the current step and deliver your final report.", at, steering=True)


def budget_stop(at=None):
    return message("developer", "<system-reminder>\nRequest budget crossed; in-flight turn stopped \u2192 forced wrap-up. "
                   "Tools disabled.\n\n- Consolidate all gathered value.\n</system-reminder>", at)


def api_error(at=None):
    return message("assistant", [], at, stopReason="error", errorStatus=429, errorMessage="429 rate limit\n(type=rate_limit)")


def edit_ok(n, at=None):
    return tool_pair(n, "a.sh", False, "ok", "edit", at)


def fail_then_edit(values, at=None):
    """시험 실패 뒤 편집 성공을 values 의 본문마다 되풀이한 기록이다."""
    return [entry for n, value in enumerate(values)
            for entry in tool_pair(f"t{n}", value=value, at=at) + edit_ok(f"e{n}", at)]


def file_result(path, changed, **fields):
    """edit 결과의 파일 하나. 일부 연산이라도 들어간 파일은 rejected 가 있어도 diff 가 남는다."""
    return {"path": path, "diff": "-1|old\n+1|new" if changed else "", "op": "update", **fields}


def patch_pair(n, paths, details, error=True):
    source = "".join(f"@@:open {path}\n@@:find\nold {n}\n@@:rep\nnew\n" for path in paths)
    call, result = call_pair(n, "edit", {"input": source}, error, f"rejected {n}")
    result["message"]["details"] = details
    return [call, result]


def label(job):
    """job 의 첫 글자로 갈리는 이름표. 갈리는 자리가 실패 본문에서라면 지울 무작위 이름이다."""
    return f"bash /tmp/tmp.{job[0]}B3dE6gH1j/run.sh"


def launched(n, *jobs, target="bash test.sh", moved=False, error=False):
    """명령을 백그라운드로 보낸 bash 호출. moved 면 포그라운드로 돌다 넘어간 것이다."""
    if moved:
        return [tool_call(n, target), tool_result(n, False, f"[backgrounded as {jobs[0]} (incoming message)]",
                                                  **{"async": {"state": "running", "jobId": jobs[0], "type": "bash"}})]
    body = "FAIL a\n\n[exit code 1]" if error else "(no output, exit code 0)"
    listed = "".join(f"\n- `proc://{job}` -- run; output: `proc://{job}/streams`" for job in jobs)
    return [tool_call(n, target), tool_result(n, error, f"{body}\n\nBackground jobs from this command:{listed}",
                                              backgroundJobs=[{"id": job, "label": label(job)} for job in jobs])]


def waited(n, *jobs):
    """`wait` 의 결과. jobs 는 (id, 상태, 실패 본문)이다."""
    sections = "\n\n".join(
        f"### {job} [bash] \u2014 {status}\nLabel: run\nDelivery: delivered by this wait.\n"
        + (f"Error: {body}\nOutput: local://{n}.log" if body else "```\nok\n```") for job, status, body in jobs)
    details = [{"id": job, "type": "bash", "status": status, "label": label(job), "durationMs": 1003,
                **({"errorText": body.split("\n")[0]} if body else {})} for job, status, body in jobs]
    return [tool_call(f"w{n}", "", "wait"), tool_result(f"w{n}", False, f"## Completed ({len(jobs)})\n\n{sections}", "wait", jobs=details)]


def async_result(n, *jobs):
    """기다리지 않은 job 의 결과. jobs 는 (id, 상태, 본문)이다."""
    if len(jobs) == 1:
        body = f"Background job {jobs[0][0]} (run) has completed.\nResume your work using the result below.\n{jobs[0][2]}"
    else:
        body = f"{len(jobs)} background jobs have completed. Resume your work using the results below.\n\n" + "\n\n".join(
            f"\u2500\u2500 Job {job} (run) \u2500\u2500\n{text}" for job, _, text in jobs)
    return [{"type": "custom_message", "customType": "async-result", "timestamp": iso(),
             "content": f"<system-notice>\n{body}\nOutput: local://{n}.log\n</system-notice>",
             "details": {"jobs": [{"jobId": job, "type": "bash", "status": status, "label": label(job), "durationMs": 1007}
                                  for job, status, _ in jobs]}}]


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

    def read(self, name="Implement122", after=0):
        return omp.agent(str(self.parent), name, after, "parent")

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
        with self.assertRaises(omp.NotWritten):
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

    def test_line_being_written_is_skipped_only_at_the_end(self):
        for partial in (b'{"type":"message","timest', '{"type":"message","text":"\ud55c'.encode()[:-1], b"{"):
            self.child()
            self.append([message("assistant", "one", 1767225600)])
            with self.record().open("ab") as out:
                out.write(partial)
            self.assertEqual(self.read()["last"], "1767225600")
            with self.record().open("ab") as out:
                out.write(b"\n")
            with self.assertRaises(ValueError):
                self.read()
        self.child()
        with self.record().open("a") as out:
            out.write(json.dumps(message("assistant", "no newline yet", 1767225601)))
        self.assertEqual(self.read()["last"], "1767225601")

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
                       ["FAIL a\nTime:        1.234 s", "FAIL a\nTime:        1.301 s", "FAIL a\nTime:        2 s"],
                       ["FAIL a\n[INFO] Total time:  1.234 s", "FAIL a\n[INFO] Total time:  0.998 s", "FAIL a\n[INFO] Total time:  01:02 min"],
                       ["FAIL a\n# duration_ms 1.234", "FAIL a\n# duration_ms 0.998", "FAIL a\n# duration_ms 12"],
                       ['FAIL a "duration": 1.2', 'FAIL a "duration": 33', 'FAIL a "duration": 0.4'],
                       ['FAIL a "durationMs": 12', 'FAIL a "durationMs": 9', 'FAIL a "durationMs": 130'],
                       ["FAIL a elapsed=1.2", "FAIL a elapsed=33", "FAIL a elapsed=0.4"],
                       ["FAIL a 12\u00b5s", "FAIL a 1.5\u03bcs", "FAIL a 3 \u00b5s"],
                       ["FAIL a in 58.1s", "FAIL a in 1m 2.5s", "FAIL a in 1 min 3 s"],
                       ["FAIL a in 3 seconds", "FAIL a in 1.5 seconds", "FAIL a in 12 seconds"],
                       ["09:00:01 FAIL a", "09:01:59.123 FAIL a", "10:00:00 FAIL a"],
                       ["2026-12-22T09:00:08.034Z FAIL a", "2026-12-22 09:00:09 FAIL a", "2026-12-23T01:02:03+09:00 FAIL a"]):
            with self.subTest(values[0]):
                self.assertEqual(self.judged(fail_then_edit(values)), (True, True))
        for values in (["9 failed", "8 failed", "7 failed"], ["3 s-expressions bad", "2 s-expressions bad", "1 s-expressions bad"],
                       ["duration test: 9 failed", "duration test: 8 failed", "duration test: 7 failed"],
                       ["elapsed 9 failed", "elapsed 8 failed", "elapsed 7 failed"]):
            for pair in itertools.combinations(values, 2):
                with self.subTest(pair):
                    self.assertEqual(self.judged(fail_then_edit(pair)), (False, False))
        self.assertEqual(self.judged(fail_then_edit(["a.sh:12:34: bad", "a.sh:13:34: bad", "a.sh:14:34: bad"])), (False, False))

    def test_only_the_random_part_of_a_path_is_not_part_of_a_failure(self):
        for values in (["/tmp/tmp.aB3dE6gH1j/a.sh: bad", "/tmp/tmp.Zk29fQwErT/a.sh: bad", "/tmp/tmp.X1y2Z3/a.sh: bad"],
                       ["/tmp/tmpab12cd34/a.py", "/tmp/tmp_x9kq0zz/a.py", "/tmp/tmpqwertyui/a.py"],
                       ["/tmp/pytest-of-me/pytest-7/test_a0", "/tmp/pytest-of-me/pytest-8/test_a0", "/tmp/pytest-of-me/pytest-12/test_a0"],
                       ["/tmp/app-jqUJho/x: bad", "/tmp/app-RWuG80/x: bad", "/tmp/app-b3KdPz/x: bad"],
                       ["in '/var/tmp/foo.aB3dE6'", "in '/var/tmp/foo.Zk29fQ'", "in '/var/tmp/foo.X1y2Z3'"],
                       ["cwd=/tmp/wt/my.app-jqUJho.", "cwd=/tmp/wt/my.app-RWuG80.", "cwd=/tmp/wt/my.app-b3KdPz."],
                       ["removing /tmp/app-jqUJho...", "removing /tmp/app-RWuG80...", "removing /tmp/app-b3KdPz..."],
                       ["/tmp/TestA1234567/001/x", "/tmp/TestA998456/001/x", "/tmp/TestA4294967295/001/x"],
                       ["server (pid 174000) gone", "server (pid 98) gone", "server (pid 1740021) gone"],
                       ["id 0f8fad5b-d9cb-469f-a165-70867728950e bad", "id 7c9e6679-7425-40de-944b-e07fc1f90ae7 bad", "id 16FD2706-8BAF-433B-82EB-8C7FADA847DA bad"],
                       ["see local://0.log", "see local://1.log", "see local://2.log"]):
            with self.subTest(values[0]):
                self.assertEqual(self.judged(fail_then_edit(values)), (True, True))
        for values in (["/tmp/wt/a.sh: bad", "/tmp/wt/b.sh: bad", "/tmp/wt/c.sh: bad"],
                       ["/tmp/tmp.aB3dE6gH1j/a.sh: bad", "/tmp/tmp.aB3dE6gH1j/b.sh: bad", "/tmp/tmp.aB3dE6gH1j/c.sh: bad"],
                       ["/tmp/tmpab12cd34/a.py", "/tmp/tmpab12cd34/b.py", "/tmp/tmpab12cd34/c.py"],
                       ["/tmp/pytest-of-me/pytest-7/test_a", "/tmp/pytest-of-me/pytest-7/test_b", "/tmp/pytest-of-me/pytest-7/test_c"],
                       ["tmp.config bad", "tmp.output bad", "tmp.result bad"], ["tmp_file bad", "tmp_dirs bad", "tmp_logs bad"],
                       ["tmp_fixture bad", "tmp_results bad", "tmp_outputs bad"],
                       ["/tmp/tmp_fixture/a", "/tmp/tmp_results/a", "/tmp/tmp_outputs/a"], ["/tmp/tmp_case_01", "/tmp/tmp_case_02", "/tmp/tmp_case_03"],
                       ["/tmp/tmp.config", "/tmp/tmp.output", "/tmp/tmp.README", "/tmp/tmp.LICENSE"],
                       ["/tmp/app-config/x", "/tmp/app-server/x", "/tmp/app-Router/x"], ["/tmp/wt/test-case01", "/tmp/wt/test-case02", "/tmp/wt/test-case03"],
                       ["/tmp/wt/t-UIView/x", "/tmp/wt/t-UIMenu/x", "/tmp/wt/t-DBTest/x", "/tmp/wt/t-IOTest/x"],
                       ["/tmp/wt/test-OAuth1", "/tmp/wt/test-OAuth2"], ["/tmp/wt/api-v1beta/x", "/tmp/wt/api-v2beta/x", "/tmp/wt/api-v10rc1/x", "/tmp/wt/api-v10rc2/x"],
                       ["/tmp/a-FooBar", "/tmp/a-FooBaz", "/tmp/a-fooBar"], ["/tmp/run-202612", "/tmp/run-202611", "/tmp/run-v20261", "/tmp/run-v20262"],
                       ["/tmp/wt-3fa9c1/x", "/tmp/wt-7be20d/x", "/tmp/wt-90ac4e/x"], ["/tmp/TestA1/x", "/tmp/TestA2/x", "/tmp/TestA3/x"],
                       ["/tmp/TestA123456/001/x", "/tmp/TestA123456/001/y", "/tmp/TestB123456/001/x"],
                       ["/srv/app-jqUJho/x", "/srv/app-RWuG80/x", "/srv/app-b3KdPz/x"], ["./tmp/app-jqUJho", "./tmp/app-RWuG80", "./tmp/app-b3KdPz"],
                       ["id 0f8fad5b bad", "id 7c9e6679 bad", "id 16fd2706 bad"]):
            for pair in itertools.combinations(values, 2):
                with self.subTest(pair):
                    self.assertEqual(self.judged(fail_then_edit(pair)), (False, False))

    def test_target_is_compared_exactly(self):
        def attempts(tool, *arguments, error=True):
            return [entry for n, args in enumerate(arguments) for entry in
                    [message("assistant", [{"type": "toolCall", "id": f"call_{tool}{n}", "name": tool, "arguments": args}], stopReason="toolUse"),
                     tool_result(f"{tool}{n}", error, "not found", tool)] + edit_ok(f"e{tool}{n}")]
        for first, second, third in (("/tmp/wt/AGENTS.md", "/tmp/wt/docs/a.md", "/tmp/wt/src/z.py"), ("local://0.log", "local://1.log", "local://2.log")):
            self.assertEqual(self.judged(attempts("read", {"path": first}, {"path": second}, {"path": third})), (False, False), first)
            self.assertEqual(self.judged(attempts("read", *[{"path": first}] * 3)), (True, True), first)
        for key in ("cwd", "path", "paths", "pattern", "url"):
            varied = [{"command": "make", "pattern": "x", key: value} for value in ("/a", "/b", "/c")]
            self.assertEqual(self.judged(attempts("any", *varied)), (False, False), key)
        self.assertEqual(self.judged(attempts("edit", *[{"path": "b.sh", "edits": f"try {n}", "i": f"why {n}"} for n in range(3)])), (True, True))

    def edits(self, *steps):
        """파일을 고치는 호출들. 단계는 경로(실패) 나 (경로, 도구, 실패 여부)이고 내용과 실패 본문은 번마다 다르다."""
        steps = [(step, "edit", True) if isinstance(step, str) else step for step in steps]
        return [entry for n, (path, tool, error) in enumerate(steps) for entry in
                call_pair(f"x{n}", tool, {"path": path, "content": f"try {n}"}, error, f"no match for try {n}" if error else "ok")]

    def test_calls_that_differ_in_any_argument_are_different_calls(self):
        def attempts(tool, *arguments):
            return [entry for n, each in enumerate(arguments) for entry in call_pair(n, tool, each)]
        lsp = {"action": "rename", "file": "a.ts", "symbol": "x"}
        different = {
            "lsp": [{**lsp, "line": n} for n in range(3)],
            "ast_grep": [{"pat": f"foo({n})", "path": "src"} for n in range(3)],
            "find": [{"paths": ["src"], "limit": n} for n in range(3)],
            "bash": [{"command": "make", "env": {"CASE": str(n)}} for n in range(3)],
            "grep": [{"pattern": "src"}, {"path": "src"}, {"url": "src"}],
            "eval": [{"command": "make", "cwd": f"/tmp/tmp.{name}/a"} for name in ("aB3dE6gH1j", "Zk29fQwErT", "X1y2Z3aaaa")],
            "read": [{"path": f"/tmp/app-{name}/a"} for name in ("jqUJho", "RWuG80", "b3KdPz")],
        }
        for tool, arguments in different.items():
            self.assertEqual(self.judged(attempts(tool, *arguments)), (False, False), tool)
            self.assertEqual(self.judged(attempts(tool, *[arguments[0]] * 3)), (True, True), tool)
        across = [entry for n, tool in enumerate(("read", "grep", "find")) for entry in call_pair(n, tool, {"path": "src/a"})]
        self.assertEqual(self.judged(across), (False, False))
        same = [{**lsp, "timeout": 10 * n, "i": f"try {n}"} for n in range(3)]
        self.assertEqual(self.judged(attempts("lsp", *same)), (True, True))
        self.assertEqual(self.judged(attempts("bash", *[{"command": "make", "timeout": n} for n in range(3)])), (True, True))
        self.assertTrue(self.read()["nonconvergent"].startswith("bash | make | "))

    def test_failures_on_one_file_are_a_streak_whatever_was_written(self):
        self.assertEqual(self.judged(self.edits("a.sh", "a.sh")), (True, False))
        self.assertEqual(self.judged(self.edits(*["a.sh"] * 3)), (True, True))
        self.assertTrue(self.read()["nonconvergent"].startswith("edit | a.sh | tool_error | no match for try 2"))
        self.assertEqual(self.judged(self.edits("a.sh", ("a.sh", "write", True), "a.sh")), (True, True))
        self.assertEqual(self.judged(self.edits("a.sh", "b.sh", "c.sh")), (False, False))
        self.assertEqual(self.judged(self.edits("./a.sh", "/repo/a.sh", "docs/../a.sh")), (True, True))

    def test_only_a_success_on_the_same_file_resets_its_failures(self):
        for tool in ("edit", "write"):
            self.assertEqual(self.judged(self.edits("a.sh", "a.sh", ("a.sh", tool, False), "a.sh")), (False, False), tool)
        others = [("b.sh", "edit", False), ("b.sh", "write", False), ("a.sh", "read", False), ("bash -n a.sh", "bash", False)]
        for other in others:
            self.assertEqual(self.judged(self.edits("a.sh", other, "a.sh", other, "a.sh")), (True, True), other)

    def test_edited_files_are_read_from_the_headers_of_each_input_format(self):
        formats = {
            "sloppy": "\n@@:open %s\n@@:find\nold {n}\n@@:rep\nnew",
            "sloppy, quoted": '@@:open "%s"\r\n@@:find\r\nold {n}\r\n@@:rep\r\nnew',
            "sloppy, all": "@@:open %s all\n@@:find\nold {n}\n@@:rep\nnew",
            "retired sloppy": '*** Begin Patch\n*** Edit File: "%s" all\n*** Find\nold {n}\n*** Replace\nnew\n*** End Patch',
            "update": "*** Begin Patch\n*** Update File: %s\n@@\n-old {n}\n+new\n*** End Patch",
            "bare update": "*** Update File: %s\n@@\n-old {n}\n+new",
            "add in a heredoc": "<<'EOF'\n*** Begin Patch\n  *** Add File: %s\n+new {n}\n*** End Patch\nEOF",
            "delete": "*** Begin Patch\n*** Delete File: %s\n*** End Patch\n{n}",
            "move": "*** Begin Patch\n*** Update File: old{n}.sh\n*** Move to: %s\n@@\n-old\n+new\n*** End Patch",
            "hashline": "*** Begin Patch\n[%s#1A2{n}]\nPUT 3.={n}:\n+new\n*** End Patch",
            "hashline, no tag": "\ufeff[%s]\nPUT >$:\n+new {n}",
            "hashline, placeholder tag": "[%s#AUTO]\nPUT >$:\n+new {n}",
            "hashline move": "[old{n}.sh#1A2B]\nMV %s",
            "magic": "# %s\n- Rename it {n}.",
        }
        for name, shape in formats.items():
            for tool in ("edit", "apply_patch"):
                def attempts(*paths):
                    return [entry for n, path in enumerate(paths) for entry in
                            call_pair(n, tool, {"input": (shape % path).replace("{n}", str(n))}, value=f"no match {n}")]
                self.assertEqual(self.judged(attempts(*["src/a b.sh"] * 3)), (True, True), name)
                self.assertRegex(self.read()["nonconvergent"], r"^%s \| (old2\.sh, )?src/a b\.sh \| tool_error" % tool, name)
                self.assertEqual(self.judged(attempts("a.sh", "b.sh", "c.sh")), (False, False), name)

    def test_an_edit_that_names_no_file_is_counted_by_its_whole_arguments(self):
        for inputs, expected in ((["old\nnew"] * 3, (True, True)), ([f"old {n}\nnew" for n in range(3)], (False, False))):
            records = [entry for n, each in enumerate(inputs) for entry in call_pair(n, "edit", {"input": each}, value=f"no header {n}")]
            self.assertEqual(self.judged(records), expected)

    def test_each_file_of_a_patch_has_its_own_streak(self):
        def patch(n, *paths, error=True):
            return call_pair(n, "edit", {"input": "".join(f"@@:open {path}\n@@:find\nold {n}\n@@:rep\nnew\n" for path in paths)}, error)
        self.assertEqual(self.judged(patch(1, "a.sh", "b.sh") + patch(2, "b.sh") + patch(3, "c.sh", "b.sh")), (True, True))
        self.assertTrue(self.read()["nonconvergent"].startswith("edit | c.sh, b.sh | "))
        self.assertEqual(self.judged(patch(1, "a.sh", "./a.sh") + patch(2, "a.sh", "/repo/a.sh")), (True, False))
        self.assertEqual(self.judged(patch(1, "a.sh", "b.sh") + patch(2, "b.sh", "a.sh") + patch(3, "a.sh", "b.sh", error=False)
                                     + patch(4, "a.sh", "b.sh")), (False, False))

    def partly(self, n, changed, rejected):
        """changed 는 고치고 rejected 는 거절한 edit. OMP 는 결과 전체를 오류로 적는다."""
        files = [file_result(f"/repo/{path}", True) for path in changed]
        files += [file_result(f"/repo/{path}", False, rejected="Operation 1 did not match") for path in rejected]
        return patch_pair(n, [*changed, *rejected], {"diff": "+1|new", "rejected": "Operation 1 did not match", "perFileResults": files})

    def test_a_partly_rejected_edit_is_settled_file_by_file(self):
        partly = self.partly
        healthy = partly(1, ["a.sh"], ["b.sh"]) + partly(2, ["a.sh"], ["c.sh"]) + partly(3, ["a.sh"], ["d.sh"])
        self.assertEqual(self.judged(healthy), (False, False))
        self.assertEqual(self.judged(self.edits("a.sh", "a.sh") + partly(3, ["a.sh"], ["b.sh"]) + self.edits("a.sh")), (False, False))
        self.assertEqual(self.judged(partly(1, ["a.sh"], ["b.sh"]) + partly(2, ["c.sh"], ["b.sh"]) + partly(3, ["d.sh"], ["b.sh"])), (True, True))
        self.assertEqual(self.load(partly(1, ["a.sh"], ["b.sh"])), "요청 1, 실패 edit 1/1")

    def test_a_rejected_file_fails_even_when_the_whole_edit_is_not_an_error(self):
        def described(n, changed, failed):
            files = [file_result(f"/repo/{changed}", True), {"path": failed, "diff": "", "isError": True, "errorText": "no change"}]
            call, result = call_pair(n, "edit", {"input": f"# {changed}\n- Try {n}.\n# {failed}\n- Try {n}."}, False, f"[{failed}] not applied")
            result["message"]["details"] = {"diff": "+1|new", "perFileResults": files}
            return [call, result]
        self.assertEqual(self.judged([entry for n in range(3) for entry in described(n, "a.sh", "b.sh")]), (True, True))
        self.assertEqual(self.judged(described(1, "a.sh", "b.sh") + described(2, "b.sh", "a.sh") + described(3, "a.sh", "b.sh")), (False, False))

    def test_a_file_changed_only_in_part_did_not_fail(self):
        rejected = "Operation 2 did not match"
        alone = file_result("/repo/a.sh", True, rejected=rejected)  # 파일이 하나면 perFileResults 없이 details 가 그 파일의 결과다
        among = {"diff": "+1|new", "rejected": rejected, "perFileResults": [alone, file_result("/repo/b.sh", True)]}
        for paths, details in ((["a.sh"], alone), (["a.sh", "b.sh"], among)):
            self.assertEqual(self.judged([entry for n in range(3) for entry in patch_pair(n, paths, details)]), (False, False))
            self.assertEqual(self.judged(self.edits("a.sh", "a.sh") + patch_pair(3, paths, details) + self.edits("a.sh")), (False, False))
        nothing = {"diff": "", "errorKind": "no_match"}
        self.assertEqual(self.judged([entry for n in range(3) for entry in patch_pair(n, ["a.sh"], nothing)]), (True, True))

    def test_a_moved_file_is_settled_under_both_names(self):
        moved = {"diff": "+1|new", "perFileResults": [file_result("/repo/b.sh", True, sourcePath="/repo/a.sh"), file_result("/repo/c.sh", True)]}
        records = self.edits("a.sh", "a.sh") + self.edits("b.sh", "b.sh") + patch_pair(9, ["a.sh", "c.sh"], moved, error=False)
        self.assertEqual(self.judged(records), (False, False))
        refused = [file_result(f"/repo/to{n}.sh", False, rejected="Operation 1 did not match", sourcePath="/repo/a.sh") for n in range(3)]
        records = [entry for n, file in enumerate(refused) for entry in
                   patch_pair(n, ["a.sh", "c.sh"], {"diff": "+1|new", "perFileResults": [file, file_result("/repo/c.sh", True)]})]
        self.assertEqual(self.judged(records), (True, True))

    def test_a_changed_file_named_otherwise_in_the_result_did_not_fail(self):
        for name, resolved in (("~/a.sh", "/home/me/a.sh"), ("local://a.md", "/home/me/.omp/local/a.md")):
            for other in (file_result("/repo/b.sh", True), file_result("/repo/b.sh", False, rejected="Operation 1 did not match")):
                details = {"diff": "+1|new", "perFileResults": [file_result(resolved, True), other]}
                changed = patch_pair(3, [name, "b.sh"], details, error="rejected" in other)
                self.assertEqual(self.judged(self.edits(name, name) + changed + self.edits(name)), (False, False), (name, other))

    def test_headers_quoted_in_the_new_text_are_not_edited_files(self):
        quoted = {
            "sloppy": "@@:open %s\n@@:find\nold\n@@:rep\n*** Update File: same.sh\n[same.sh#1A2B]\n# same.sh\n @@:open same.sh\n\\@@:open same.sh",
            "retired sloppy": "*** Edit File: %s\n*** Find\nold\n*** Replace\n@@:open same.sh\n*** Update File: same.sh",
            "update": "*** Begin Patch\n*** Update File: %s\n@@\n *** Add File: same.sh\n-@@:open same.sh\n+[same.sh#1A2B]\n*** End Patch",
            "hashline": "[%s#1A2B]\nPUT 1.=1:\n+[same.sh#1A2B]\n+*** Update File: same.sh",
            "magic": "# %s\n- Add this:\n```\n# same.sh\n```",
        }
        for name, shape in quoted.items():
            records = [entry for n, path in enumerate(("a.sh", "b.sh", "c.sh")) for entry in call_pair(n, "edit", {"input": shape % path})]
            self.assertEqual(self.judged(records), (False, False), name)

    def test_success_of_another_temporary_script_keeps_the_streak(self):
        records = [entry for n in range(3) for entry in
                   tool_pair(f"t{n}", "bash /tmp/wt/test.sh") + tool_pair(f"b{n}", "bash /tmp/wt/build.sh", False, "ok")]
        self.assertEqual(self.judged(records), (True, True))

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

    def test_background_failures_count_for_the_launching_call(self):
        by_wait = [entry for n in range(3) for entry in
                   launched(n, f"sleep-{n}") + waited(n, (f"sleep-{n}", "failed", "exit 3\nboom")) + edit_ok(f"e{n}")]
        self.assertEqual(self.judged(by_wait), (True, True))
        self.assertIn("bash | bash test.sh | tool_error | exit 3 boom", self.read()["nonconvergent"])
        by_async = [entry for n in range(3) for entry in
                    launched(n, f"sleep-{n}", moved=True) + async_result(n, (f"sleep-{n}", "failed", "exit 3\nboom")) + edit_ok(f"e{n}")]
        self.assertEqual(self.judged(by_async), (True, True))
        self.assertEqual(self.judged(by_wait[:12] + by_async[10:]), (True, True))
        self.assertEqual(self.judged(by_async + launched(4, "z") + async_result(4, ("z", "completed", "ok"))), (False, False))

    def test_job_body_is_not_cut_at_its_own_headings(self):
        for own in ("## Results", "### summary", "### j-9 [x]", "\u2500\u2500 Job x \u2500\u2500"):
            for deliver in (waited, async_result):
                shrinking = [entry for n in range(3) for entry in launched(n, f"j-{n}")
                             + deliver(n, (f"j-{n}", "failed", f"exit 1\n{own}\n{9 - n} failed"), (f"k-{n}", "failed", "exit 2"))]
                self.assertEqual(self.judged(shrinking), (False, False), (own, deliver))
                same = [entry for n in range(3) for entry in launched(n, f"j-{n}")
                        + deliver(n, (f"j-{n}", "failed", f"exit 1\n{own}\n9 failed"), (f"j-{n}-x", "failed", f"exit {n}"))]
                self.assertEqual(self.judged(same), (True, True), (own, deliver))

    def test_wait_body_ends_before_what_is_still_running(self):
        records = [entry for n in range(3) for entry in launched(n, f"j-{n}") + waited(n, (f"j-{n}", "failed", "exit 1\nboom"))]
        for n, tail in enumerate(("## Still Running (1)\n\n- `k-1` [bash] \u2014 run \u2014 up 3s", "## Running Agents (1) \u2014 not job-backed\n\n- `A`", "")):
            records[4 * n + 3]["message"]["content"][0]["text"] += "\n\n" + tail
        self.assertEqual(self.judged(records), (True, True))

    def test_launch_itself_is_neither_success_nor_failure(self):
        self.assertEqual(self.judged(fail_then_edit(["FAIL a"] * 3) + launched("bg", "j-1")), (True, True))
        self.assertEqual(self.judged(fail_then_edit(["FAIL a"] * 3) + launched("bg", "j-1", moved=True)), (True, True))

    def test_job_outcome_counts_once_for_the_latest_launch(self):
        failed = ("j-1", "failed", "exit 3\nboom")
        self.assertEqual(self.judged(launched(1, "j-1") + waited(1, failed) + async_result(1, failed) * 3), (False, False))
        self.assertEqual(self.judged(async_result(1, failed) * 3), (False, False))
        self.assertEqual(self.judged(launched(1, "j-1") + waited(1, ("j-1", "running", "")) * 3), (False, False))
        reused = [entry for n in range(3) for entry in
                  launched(n, "j-1", target=f"bash {n % 2}.sh") + async_result(n, failed)]
        self.assertEqual(self.judged(reused), (True, False))
        self.assertIn("bash | bash 0.sh", self.read()["premise"])

    def test_running_snapshot_is_not_an_outcome(self):
        records = [entry for n in range(3) for entry in launched(n, f"j-{n}") + waited(f"r{n}", (f"j-{n}", "running", ""))
                   + waited(n, (f"j-{n}", "failed", "exit 3\nboom"))]
        self.assertEqual(self.judged(records), (True, True))

    def test_relaunched_id_belongs_to_the_later_call(self):
        records = [entry for n in range(3) for entry in launched(f"a{n}", "j-1", target="bash old.sh")
                   + launched(f"b{n}", "j-1", target="bash new.sh") + async_result(n, ("j-1", "failed", "exit 3"))]
        self.assertEqual(self.judged(records), (True, True))
        self.assertIn("bash | bash new.sh", self.read()["nonconvergent"])

    def test_jobs_of_one_call_are_counted_apart(self):
        records = [entry for n in range(3) for entry in launched(n, f"a-{n}", f"b-{n}", f"c-{n}")
                   + waited(n, (f"a-{n}", "completed", ""), (f"b-{n}", "failed", "exit 3\nboom"))
                   + async_result(n, (f"c-{n}", "failed", "exit 4"))]
        self.assertEqual(self.judged(records), (True, True))
        records = [entry for n in range(3) for entry in launched(n, f"a-{n}", f"b-{n}")
                   + async_result(n, (f"a-{n}", "completed", f"done {n}"), (f"b-{n}", "failed", "exit 3"))]
        self.assertEqual(self.judged(records), (True, True))

    def test_foreground_failure_with_a_background_job_is_a_failure(self):
        records = [entry for n in range(3) for entry in
                   launched(n, f"serve-{n}", target="serve & bash test.sh", error=True)
                   + async_result(n, (f"serve-{n}", "failed", "exit 143"))]
        self.assertEqual(self.judged(records), (True, True))
        reused = launched("old", "j-1", target="bash old.sh") + launched("new", "j-1", error=True) + async_result(1, ("j-1", "failed", "FAIL a"))
        again = launched("again", "j-2", target="bash old.sh") + async_result(1, ("j-2", "failed", "FAIL a"))
        self.assertEqual(self.judged(reused + again), (False, False))

    def test_job_launched_before_a_resume_counts_after_it(self):
        records = launched("bg", "j-1") + [message("user", "continue")] + async_result(1, ("j-1", "failed", "FAIL a"))
        self.assertEqual(self.judged(records + launched("bg2", "j-1") + async_result(2, ("j-1", "failed", "FAIL a"))), (True, False))

    def load(self, records):
        self.child()
        self.append(records)
        return self.read()["load"]

    def test_load_counts_requests_and_failed_calls_since_the_last_resume(self):
        self.assertEqual(self.load([]), "요청 0")
        self.assertEqual(self.load(tool_pair(1, error=False) + [message("assistant", "done")]), "요청 2")
        work = tool_pair("t1") + self.edits("a.sh", "b.sh", ("c.sh", "edit", False), "a.sh", ("d.sh", "read", False)) + tool_pair("t2", error=False)
        self.assertEqual(self.load(work), "요청 7, 실패 edit 3/4, bash 1/2")
        steering = message("user", "[Wait interrupted by message]", steering=True)
        self.assertEqual(self.load(work + [steering] + tool_pair("t3")), "요청 8, 실패 edit 3/4, bash 2/3")
        incoming = {"type": "custom_message", "customType": "irc:incoming", "content": "<irc>\ncontinue\n</irc>", "timestamp": iso()}
        for resumed in (message("user", "continue"), incoming):
            self.assertEqual(self.load(work + [resumed]), "요청 0")
            self.assertEqual(self.load(work + [resumed] + tool_pair("t3")), "요청 1, 실패 bash 1/1")

    def test_load_counts_a_background_outcome_for_the_launching_tool(self):
        failed = launched(1, "j-1") + waited(1, ("j-1", "failed", "exit 3"))
        self.assertEqual(self.load(failed), "요청 2, 실패 bash 1/1")
        self.assertEqual(self.load(failed + launched(2, "j-2", moved=True)), "요청 3, 실패 bash 1/1")
        self.assertEqual(self.load(failed + launched(2, "j-2") + async_result(2, ("j-2", "completed", "ok")) * 2), "요청 3, 실패 bash 1/2")
        never_ran = tool_result(9, True, "Tool was not executed because the run was aborted: Request was aborted.")
        self.assertEqual(self.load(failed + [never_ran]), "요청 2, 실패 bash 1/1")

    def test_calls_that_never_ran_are_not_failures(self):
        aborted = "Tool was not executed because the run was aborted: Request was aborted."
        self.assertEqual(self.judged([tool_result(n, True, aborted) for n in range(3)]), (False, False))

    def dropped(self, n, source, tool="edit"):
        """응답이 끊기거나 건너뛰어 돌지 않은 호출. OMP 가 짝이 되는 오류 결과를 만들어 넣는다."""
        call, result = call_pair(n, tool, {"path": "a.sh", "content": f"try {n}"}, value="Tool call was not executed")
        result["message"]["details"] = {"__synthetic": True, "source": source, "executed": False}
        return [call, result]

    def test_calls_omp_answered_without_running_are_neither_success_nor_failure(self):
        for source in ("assistant_stop_error", "assistant_stop_aborted", "assistant_stop_skipped", "interrupt_skipped"):
            for tool in ("edit", "bash"):
                records = [entry for n in range(3) for entry in self.dropped(n, source, tool)]
                self.assertEqual(self.judged(records), (False, False), (source, tool))
                self.assertEqual(self.load(records), "요청 3", (source, tool))
            between = self.edits("a.sh", "a.sh") + self.dropped(3, source) + self.edits("a.sh")
            self.assertEqual(self.judged(between), (True, True), source)

    def test_a_call_cut_at_the_output_limit_is_a_failure(self):
        records = [entry for n in range(3) for entry in self.dropped(n, "assistant_stop_length", "write")]
        self.assertEqual(self.judged(records), (True, True))
        self.assertEqual(self.load(records), "요청 3, 실패 write 3/3")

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
        self.append([message("assistant", [], stopReason="error", errorStatus=503, errorMessage="unavailable"), api_error(), budget_notice()])
        result = self.read()
        self.assertEqual(result["api"], "429\t429 rate limit")
        self.assertTrue(result["budget"].startswith("[budget notice] You have used 200 requests"))
        self.assertNotIn("stop", result)
        self.append([budget_stop()])
        self.assertTrue(self.read()["stop"].startswith("Request budget crossed; in-flight turn stopped"))
        self.child()
        self.append([message("assistant", [], stopReason="error")])
        self.assertEqual(self.read()["api"], "-\t-")

    def test_only_events_after_the_given_time_wake(self):
        events = {"nonconvergent": fail_then_edit(["FAIL a"] * 3, 1000), "budget": [budget_notice(1000)],
                  "stop": [budget_stop(1000)], "api": [api_error(1000)]}
        for key, records in events.items():
            self.child()
            self.append(records)
            for after, woken in ((0, key), (999, key), (1000, key), (1001, "")):
                result = self.read(after=after)
                self.assertIn(key, result)
                self.assertEqual(result["wake"], woken, (key, after))
        self.child()
        self.append(events["nonconvergent"] + tool_pair("again", value="FAIL a", at=2000))
        self.assertEqual(self.read(after=1500)["wake"], "nonconvergent")
        self.child()
        self.append(events["nonconvergent"] + [entry for n in range(3) for entry in tool_pair(f"n{n}", "bash other.sh", at=2000)])
        result = self.read(after=1500)
        self.assertEqual(result["wake"], "nonconvergent")
        self.assertIn("bash | bash other.sh", result["nonconvergent"])

    def test_event_without_a_timestamp_wakes(self):
        for key, record in (("budget", budget_notice()), ("stop", budget_stop()), ("api", api_error())):
            del record["timestamp"]
            self.child()
            self.append([record])
            self.assertEqual(self.read(after=2_000_000_000)["wake"], key)

    def test_streaming_toolless_trace(self):
        self.child()
        self.append([{"type": "message", "timestamp": "2026-01-01T00:00:00+09:00", "message": {"role": "assistant", "content": []}}, {"type": "model_usage", "timestamp": "2026-01-01T00:00:01Z", "data": "x" * 5_000_000}])
        result = self.read()
        self.assertEqual(result["last"], "1767193200")
        self.assertNotIn("nonconvergent", result)


if __name__ == "__main__":
    unittest.main()
