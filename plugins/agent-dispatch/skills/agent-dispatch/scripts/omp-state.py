#!/usr/bin/env python3
"""Read OMP session headers and incrementally scan persistent JSONL transcripts."""
import argparse
import json
import os
import re
import sys
from collections import Counter
from datetime import datetime
from typing import NamedTuple


class NotWritten(ValueError):
    """기다리면 생길 수 있는 기록: 파일이 없거나 header 줄까지 아직 쓰지 않았다."""


def header(path, expected=None):
    if not path or not os.path.isabs(path):
        raise ValueError("PI_SESSION_FILE 은 절대경로여야 한다")
    with open(path, "rb") as stream:
        for line in stream:
            if not line.strip():
                continue
            try:
                item = json.loads(line)
            except ValueError as exc:
                if line.endswith(b"\n"):
                    raise
                raise NotWritten(str(exc)) from exc
            if not isinstance(item, dict):
                raise ValueError("세션 header 가 아니다")
            if item.get("type") == "title":
                continue
            if item.get("type") != "session" or not isinstance(item.get("id"), str):
                raise ValueError("세션 header 가 아니다")
            if expected is not None and item["id"] != expected:
                raise ValueError("session id 가 PI_SESSION_ID 와 다르다")
            return item
    raise NotWritten("세션 header 가 없다")


def child_record(parent, agent_id):
    """OMP 19.8.9 는 하위 기록을 부모 기록 이름의 디렉터리에 둔다. 옆 자리는 그 배치가 아닌 판을 위한 것이다."""
    nested = os.path.join(os.path.splitext(parent)[0], agent_id + ".jsonl")
    sibling = os.path.join(os.path.dirname(parent), agent_id + ".jsonl")
    return sibling if os.path.exists(sibling) and not os.path.exists(nested) else nested


def text(value):
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return " ".join(text(item.get("text", item.get("content", ""))) for item in value if isinstance(item, dict))
    if isinstance(value, dict):
        return text(value.get("text", value.get("content", "")))
    return ""


def epoch(value):
    if isinstance(value, (int, float)):
        return int(value)
    if isinstance(value, str):
        try:
            return int(datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp())
        except ValueError:
            pass
    return None


def emit(key, *values):
    _result[key] = "\t".join(str(value).replace("\n", " ") for value in values) if values else ""


def identity(path, expected):
    emit("sid", header(path, expected)["id"])


TEMP_PATH = re.compile(r"(?<![\w.~}-])/(?:var/)?tmp(?:/[\w.@%+~-]+)+")
# 사람이 고른 이름: 낱말(앞에 약어가 붙기도 한다), 번호, 버전, 해시
CHOSEN = r"(?:[A-Z]*[a-z]{2,}(?:[A-Z][a-z]{2,})*\d*|[A-Z]+\d*|[a-z]\d+|v\d+[a-z]{2,}\d*|[0-9a-f]+)(?![A-Za-z0-9])"
# 임시 이름을 만드는 도구마다, 남길 앞부분 뒤에 실행마다 바뀌는 부분
RANDOM_NAMES = [re.compile(pattern) for pattern in (
    r"(/tmp\.)(?!%s)[A-Za-z0-9]{6,}(?!\w)" % CHOSEN,  # mktemp
    r"([-.])(?!%s)[A-Za-z0-9]{6}(?=/|\.*$)" % CHOSEN,  # mktemp <이름>.XXXXXX, Node mkdtemp
    r"(/tmp)(?!_[a-z_]*\d*(?!\w))[a-z0-9_]{8}(?!\w)",  # Python tempfile
    r"(/Test\w*?)\d{1,10}(?=/\d{3}(?!\w))",  # Go T.TempDir
    r"(/pytest-of-[^/]+/pytest-)\d+(?!\w)",
)]


def without_random_names(path):
    for name in RANDOM_NAMES:
        path = name.sub(r"\1<TMP>", path)
    return path


def normalized(value):
    # 줄:칸(12:34)과 가를 수 없어 초 없는 시각은 날짜가 붙은 것만 지운다. 통과/실패 개수는 진전의 흔적이라 남긴다
    value = re.sub(r"\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(?::\d{2}(?:[.,]\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?", "<TIME>", value)
    value = re.sub(r"(?<![\w:.])\d{1,2}:\d{2}:\d{2}(?:[.,]\d+)?(?![\w:])", "<TIME>", value)
    value = re.sub(r"\b(?:\d+(?:\.\d+)?(?:ms|[u\u00b5\u03bc]s|ns|[smh]))+\b", "<TIME>", value)
    value = re.sub(r"\b(?:\d+:)?\d+(?:\.\d+)? (?:ms|[u\u00b5\u03bc]s|ns|s(?!-)|secs?|seconds?|mins?|minutes?|hours?)\b", "<TIME>", value)
    value = re.sub(r"\b((?:duration|elapsed)(?:_?(?:ms|s|secs?|seconds)[\"']?(?:\s*[:=])?|[\"']?\s*[:=])\s*)\d+(?:\.\d+)?\b", r"\1<TIME>", value, flags=re.I)
    value = TEMP_PATH.sub(lambda path: without_random_names(path.group()), value)
    value = re.sub(r"\(pid \d+\)", "(pid <N>)", value)
    value = re.sub(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b", "<UUID>", value)
    value = re.sub(r"\b(?:local|artifact|proc)://[^\s`]+", "<URI>", value)
    return re.sub(r"<TIME>(?: <TIME>)+", "<TIME>", re.sub(r"\s+", " ", value))


class Call(NamedTuple):
    """되풀이를 세는 호출 하나. counted 마다 따로 세고, 보고에는 tool 과 target 을 적는다."""
    tool: str
    target: str
    counted: tuple


# edit 의 apply_patch 형식은 그 이름의 도구로 기록된다
FILE_TOOLS = ("edit", "apply_patch", "write")


def authored_path(raw):
    """머리줄에 적힌 경로. 따옴표로 묶은 것은 JSON 문자열이고, 묶지 않은 것 뒤의 all 은 경로가 아니다."""
    raw = re.sub(r"(?<!\s)\s+all$", "", raw.strip(), flags=re.I)
    if raw.startswith('"'):
        try:
            return json.loads(raw)
        except ValueError:
            pass
    return raw


def sloppy_paths(rows):
    return [authored_path(row[len("@@:open "):]) for row in rows if row.startswith("@@:open ")]


def retired_sloppy_paths(rows):
    return [authored_path(found.group(1)) for row in rows if (found := re.match(r"\*{3}[ \t]+Edit[ \t]+File:(.+)", row, re.I))]


def apply_patch_paths(rows):
    paths, updating = [], False
    for row in rows:
        found = re.match(r"([ \t]*)\*{3}[ \t]+(?:(Add|Update|Delete)[ \t]+File|Move to):(.+)", row, re.I)
        if not found or found.group(1) and (updating or not found.group(2)):  # 고치는 본문에서 들여 쓴 줄은 문맥이다
            continue
        updating = (found.group(2) or "update").lower() == "update"
        paths.append(found.group(3).strip())
    return paths


def hashline_paths(rows):
    found = [re.match(r"\[(.+?)(?:#[^\s#./\\:\[\]]{1,16})?\]\s*$|\s*MV (.+)", row) for row in rows]
    return [authored_path(each.group(1) or each.group(2)) for each in found if each]


def magic_paths(rows):
    paths, fenced = [], False
    for row in rows:
        if re.match(r"\s*```", row):
            fenced = not fenced
        elif not fenced and re.match(r"# +\S", row):
            paths.append(row[2:].strip())
    return paths


def patched_paths(source):
    """edit 의 input 이 고치려는 파일들. OMP 19.8.9 의 형식은 첫 파일 머리줄로 가른다. 뒤에 나온 다른 형식의 머리줄은 본문이다."""
    rows = source.lstrip("\ufeff").split("\n")
    first = next((row for row in rows if not re.fullmatch(r"<<['\"]?EOF['\"]?|\*{3}[ \t]+Begin Patch|", row.strip(), re.I)), "")
    for paths in (sloppy_paths, retired_sloppy_paths, apply_patch_paths, hashline_paths, magic_paths):
        if paths([first]):
            return list(dict.fromkeys(paths(rows)))
    return []


def edited_files(args):
    path, source = args.get("path"), args.get("input")
    if isinstance(path, str) and path.strip():
        return [path.strip()]
    return patched_paths(source) if isinstance(source, str) else []


def never_ran(details):
    """OMP 가 돌리지 않은 호출에 지어 넣은 결과인가. 출력 한도로 잘린 호출은 모델이 되풀이할 수 있는 실패라 뺀다."""
    return details.get("executed") is False and details.get("source") != "assistant_stop_length"


def file_at(path, cwd):
    return ("<file>", os.path.normpath(os.path.join(cwd, path)))


def called(tool, call, cwd):
    """기록의 toolCall 을 되풀이를 세는 호출로 읽는다. 파일을 고치는 호출은 내용이 아니라 고치려는 파일마다 세고,
    그 밖은 의도 `i` 와 `timeout` 을 뺀 인자 전체를 그대로 견준다."""
    args = call.get("arguments", call.get("args", {}))
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except json.JSONDecodeError:
            pass
    if isinstance(args, dict):
        files = edited_files(args) if tool in FILE_TOOLS else []
        if files:
            return Call(tool, ", ".join(files), tuple(dict.fromkeys(file_at(path, cwd) for path in files)))
        args = {key: value for key, value in args.items() if key not in ("i", "timeout")}
    exact = json.dumps(args, sort_keys=True, ensure_ascii=False)
    only = next(iter(args.values())) if isinstance(args, dict) and len(args) == 1 else args
    return Call(tool, only if isinstance(only, str) else exact, ((tool, exact),))


def failed_by_unit(call, is_error, details, cwd):
    """호출의 결과를 세는 단위마다 실패했는가로 가른다. 여러 파일 가운데 일부만 고친 edit 은 전체가 오류로 적히니 파일마다의 결과를 읽는다.
    일부라도 고친 파일에는 diff 가 있다. 고친 파일이 하나면 details 가 그 파일의 결과다."""
    if call.tool not in FILE_TOOLS:
        return dict.fromkeys(call.counted, is_error)
    results = dicts(details.get("perFileResults"))
    if not results:
        return dict.fromkeys(call.counted, is_error and not details.get("diff"))
    failed = dict.fromkeys(call.counted, False)  # 결과는 ~ 나 local:// 를 푼 경로로 적혀 부른 이름과 다를 수 있다
    for file in results:
        rejected = not file.get("diff") and bool(file.get("rejected") or file.get("isError"))
        for path in (file.get("sourcePath"), file.get("path")):
            if isinstance(path, str):
                failed[file_at(path, cwd)] = rejected
    return failed


class Failure(NamedTuple):
    kind: str
    body: str


def failure_of(body):
    return Failure(error_kind(body), normalized(body))


def error_kind(body):
    low = body.lower()
    if "no such file" in low or "not found" in low:
        return "not_found"
    if "permission denied" in low:
        return "permission"
    if "invalid" in low or "validation" in low or "expected" in low or "schema" in low:
        return "validation"
    if "timed out" in low or "timeout" in low:
        return "timeout"
    return "tool_error"


def dicts(value):
    return [item for item in value if isinstance(item, dict)] if isinstance(value, list) else []


def fields(entry, key):
    value = entry.get(key)
    return value if isinstance(value, dict) else {}


def job_ids(details):
    """이 호출이 백그라운드로 보낸 job 의 id 들."""
    ids = [job.get("id") for job in dicts(details.get("backgroundJobs"))] + [fields(details, "async").get("jobId")]
    return [str(job) for job in ids if job is not None]


def section_of(content, job_id, ids, heading, closing):
    """job_id 의 제목 뒤부터 다음 job 의 제목까지. job 의 출력에도 제목 꼴이 있을 수 있어 이 결과에 있는 id 의 제목만 경계로 본다."""
    known = "|".join(re.escape(each) for each in ids)
    return re.search(r"^%s.*?(?=^%s%s|\Z)" % (heading % re.escape(job_id), heading % ("(?:%s)" % known), closing), content, re.M | re.S)


def waited_body(content, job, ids):
    """`wait` 가 낸 글에서 그 job 의 실패 본문만. details 의 errorText 는 종료 상태뿐이라 글에서 읽는다."""
    section = section_of(content, str(job.get("id")), ids, r"### %s \[", r"|^## Still Running \(\d+\)$|^## Running Agents \(\d+\) ")
    error = text(job.get("errorText"))
    at = section.group().find("Error: " + error) if section else -1
    return error if at < 0 else section.group()[at + len("Error: "):].strip()


def delivered_body(content, job, ids):
    """async-result 가 전한 글에서 그 job 의 결과 본문만."""
    content = re.sub(r"\A\s*<system-notice>|</system-notice>\s*\Z", "", content)
    named = section_of(content, str(job.get("jobId")), ids, "\u2500\u2500 Job %s(?= \\(| \u2500\u2500)", "")
    return (named.group().partition("\n")[2] if named else content.partition("using the result below.\n")[2] or content).strip()


class Streak(NamedTuple):
    compared: object
    count: int
    at: object
    shown: str


class Work:
    """마지막 재개 뒤에 한 일: 요청 수, 도구별 결과 수, 호출마다 이어진 실패(가장 나중에 실패한 호출이 끝에 있다)."""

    def __init__(self):
        self.jobs = {}
        self.resume()

    def resume(self):
        self.requests = 0
        self.outcomes = Counter()
        self.failures = Counter()
        self.failing = {}

    def settle(self, call, failed, body, at):
        """호출 하나의 결과를 더한다. failed 는 세는 단위마다 실패했는가이고, 하나라도 실패했으면 실패한 호출이다."""
        self.outcomes[call.tool] += 1
        failure = failure_of(body) if any(failed.values()) else None
        if failure is not None:
            self.failures[call.tool] += 1
        # 파일을 고치지 못한 본문은 고치려던 내용을 되비추어 번마다 다르다
        compared = None if call.tool in FILE_TOOLS else failure
        for counted, unit_failed in failed.items():
            last = self.failing.pop(counted, None)
            if unit_failed:
                count = last.count + 1 if last and last.compared == compared else 1
                shown = "%s | %s | %s | %s" % (call.tool, " ".join(call.target.split())[:500], failure.kind, failure.body[:500])
                self.failing[counted] = Streak(compared, count, at, shown)

    def launch(self, call, ids):
        for job in ids:
            # 한 호출이 띄운 job 이 여럿이면 하나의 성공이 다른 것의 실패를 지우지 않게 이름표로 가른다
            self.jobs[job] = (call, len(ids) > 1)

    def forget(self, ids):
        for job in ids:
            self.jobs.pop(job, None)

    def settle_job(self, job, job_id, body, at):
        """끝난 job 의 결과를 그 id 를 가장 최근에 띄운 호출에 한 번만 더한다."""
        if job.get("status") not in ("failed", "completed") or job_id not in self.jobs:
            return
        call, several = self.jobs.pop(job_id)
        if several:
            label = text(job.get("label"))
            call = Call(call.tool, "%s [%s]" % (call.target, label), tuple((*counted, label) for counted in call.counted))
        self.settle(call, dict.fromkeys(call.counted, job["status"] == "failed"), body, at)

    def latest(self, least):
        """least 번 이상 이어진 실패 가운데 가장 나중 것이다."""
        return next((streak for streak in reversed(list(self.failing.values())) if streak.count >= least), None)

    def load(self):
        failed = ["%s %d/%d" % (tool, count, self.outcomes[tool]) for tool, count in self.failures.most_common()]
        return "요청 %d" % self.requests + (", 실패 " + ", ".join(failed) if failed else "")


_result = {}


def agent(path, agent_id, after, expected):
    _result.clear()
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_-]*", agent_id) or agent_id.isdigit():
        raise ValueError("agent id 는 안전한 단일 path component 여야 합니다")
    try:
        parent_header = header(path, expected)
    except NotWritten as exc:  # 이 세션의 기록이 비었으면 기다려도 낫지 않는다
        raise ValueError(str(exc)) from exc
    rec = child_record(path, agent_id)
    try:
        child = header(rec)
    except FileNotFoundError as exc:
        raise NotWritten(str(exc)) from exc
    parent_link = child.get("parentSession")
    same_session = child["id"] == parent_header["id"]
    linked = isinstance(parent_link, str) and os.path.realpath(parent_link) == os.path.realpath(path)
    if not same_session and not linked:
        raise ValueError("하위 기록의 부모가 현재 PI_SESSION_FILE 과 다르다")
    latest = None
    reply = None
    missing_timestamp = 0
    notice = None
    stop = None
    api = None
    calls = {}
    work = Work()
    cwd = text(child.get("cwd"))
    with open(rec, "rb") as stream:
        for line in stream:
            try:
                entry = json.loads(line)
            except ValueError:
                if line.endswith(b"\n"):
                    raise
                break  # 쓰는 중인 끝 줄
            if not isinstance(entry, dict):
                raise ValueError("OMP 기록의 줄이 JSON object 가 아니다")
            stamp = epoch(entry.get("timestamp"))
            if entry.get("type") == "custom_message" and entry.get("customType") == "irc:incoming":
                work.resume()
            elif entry.get("type") == "custom_message" and entry.get("customType") == "async-result":
                jobs = dicts(fields(entry, "details").get("jobs"))
                ids = [str(job.get("jobId")) for job in jobs]
                for job in jobs:
                    work.settle_job(job, str(job.get("jobId")), delivered_body(text(entry.get("content")), job, ids), stamp)
            if entry.get("type") != "message":
                continue
            msg = entry.get("message", {})
            if not isinstance(msg, dict):
                continue
            if stamp is not None:
                latest = stamp
            role = msg.get("role")
            if role == "assistant":
                work.requests += 1
                if stamp is None:
                    missing_timestamp += 1
                elif after > 0 and stamp >= after:
                    reply = stamp
                if msg.get("stopReason") == "error":
                    first = (text(msg.get("errorMessage", "")).splitlines() or ["-"])[0]
                    api = ((msg.get("errorStatus", "-"), first), stamp)
                else:
                    api = None
                content = msg.get("content", [])
                if isinstance(content, list):
                    for call in content:
                        if isinstance(call, dict) and call.get("type") == "toolCall":
                            calls[str(call.get("id", call.get("toolCallId", "")))] = call
            elif role == "user":
                if msg.get("steering") is not True:
                    work.resume()
                body = text(msg.get("content", ""))
                if re.search(r"soft budget:\s*\d+", body) and "Wrap up now" in body:
                    notice = ((body,), stamp)
            elif role == "developer":
                crossed = re.search(r"Request budget crossed.*", text(msg.get("content", "")))
                if crossed:
                    stop = ((crossed.group(),), stamp)
            elif role == "toolResult":
                call_id = str(msg.get("toolCallId", ""))
                call = calls.pop(call_id, None)
                details = fields(msg, "details")
                if call is None or never_ran(details):  # 강제 중단이 돌리지 않은 호출은 짝 없는 오류 결과로 남는다
                    continue
                call = called(msg.get("toolName", call.get("name", "-")), call, cwd)
                body = text(msg.get("content", ""))
                launched = job_ids(details)
                is_error = msg.get("isError") is True
                if launched and not is_error:
                    work.launch(call, launched)
                else:  # 오류면 호출의 결과가 이미 났으니 함께 띄운 job 의 끝은 세지 않는다
                    work.settle(call, failed_by_unit(call, is_error, details, cwd), body, stamp)
                    work.forget(launched)
                jobs = dicts(details.get("jobs"))
                ids = [str(job.get("id")) for job in jobs]
                for job in jobs:
                    work.settle_job(job, str(job.get("id")), waited_body(body, job, ids), stamp)
    emit("rec", rec)
    emit("last", latest if latest is not None else "-")
    emit("reply", reply if reply is not None else "-", missing_timestamp)
    emit("load", work.load())
    premise = work.latest(2)
    if premise:
        emit("premise", premise.shown)
    repeated = work.latest(3)
    events = {"api": api, "budget": notice, "stop": stop, "nonconvergent": repeated and ((repeated.shown,), repeated.at)}
    wake = []
    for key, event in events.items():
        if event:
            values, at = event
            emit(key, *values)
            if at is None or at >= after:
                wake.append(key)
    emit("wake", " ".join(wake))
    return _result


def main():
    _result.clear()
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    ident = sub.add_parser("identity")
    ident.add_argument("path")
    ident.add_argument("sid")
    ag = sub.add_parser("agent")
    ag.add_argument("parent")
    ag.add_argument("agent")
    ag.add_argument("after", type=int)
    ag.add_argument("sid")
    args = parser.parse_args()
    try:
        if args.command == "identity":
            identity(args.path, args.sid)
            for key, values in _result.items():
                print(f"{key}\t{values}")
        elif not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_-]*", args.agent) or args.agent.isdigit():
            raise ValueError("agent id 는 안전한 단일 path component 여야 한다")
        else:
            result = agent(args.parent, args.agent, args.after, args.sid)
            for key, values in result.items():
                print(f"{key}\t{values}")
    except NotWritten as exc:
        print(str(exc), file=sys.stderr)
        return 5
    except (OSError, ValueError, TypeError, json.JSONDecodeError) as exc:
        print(str(exc), file=sys.stderr)
        return 4
    return 0


if __name__ == "__main__":
    # 출력을 자른 자리에 남은 짝 없는 서로게이트는 UTF-8 로 쓸 수 없다. stderr 처럼 \udXXX 로 쓴다
    sys.stdout.reconfigure(errors="backslashreplace")
    sys.exit(main())
