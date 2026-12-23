#!/usr/bin/env python3
"""Read OMP session headers and incrementally scan persistent JSONL transcripts."""
import argparse
import json
import os
import re
import sys
from datetime import datetime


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


def normalized(value):
    # 줄:칸(12:34)과 가를 수 없어 초 없는 시각은 날짜가 붙은 것만 지운다. 통과/실패 개수는 진전의 흔적이라 남긴다
    value = re.sub(r"\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(?::\d{2}(?:[.,]\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?", "<TIME>", value)
    value = re.sub(r"(?<![\w:.])\d{1,2}:\d{2}:\d{2}(?:[.,]\d+)?(?![\w:])", "<TIME>", value)
    value = re.sub(r"\b(?:\d+(?:\.\d+)?(?:ms|[u\u00b5\u03bc]s|ns|[smh]))+\b", "<TIME>", value)
    value = re.sub(r"\b(?:\d+:)?\d+(?:\.\d+)? (?:ms|[u\u00b5\u03bc]s|ns|s(?!-)|secs?|seconds?|mins?|minutes?|hours?)\b", "<TIME>", value)
    value = re.sub(r"\b((?:duration|elapsed)(?:_?(?:ms|s|secs?|seconds))?[\"']?\s*[:=]?\s*)\d+(?:\.\d+)?\b", r"\1<TIME>", value)
    value = re.sub(r"\btmp\.(?=[a-z]*[A-Z0-9])[A-Za-z0-9]{6,}\b|(?<![\w.])tmp[a-z0-9_]{8}(?!\w)", "<TMP>", value)
    value = re.sub(r"\b(pytest-of-[^/\s]+/pytest)-\d+", r"\1-<N>", value)
    value = re.sub(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b", "<UUID>", value)
    value = re.sub(r"\b(?:local|artifact|proc)://[^\s`]+", "<URI>", value)
    return re.sub(r"<TIME>(?: <TIME>)+", "<TIME>", re.sub(r"\s+", " ", value))


def tool_target(call):
    """호출이 겨눈 것. 다른 파일의 실패가 한 호출로 모이지 않게 값을 그대로 쓴다. 겨눈 것을 적은 인자가 없으면 의도 `i` 를 뺀 전체다."""
    args = call.get("arguments", call.get("args", {}))
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except json.JSONDecodeError:
            return args
    if not isinstance(args, dict):
        return "<no-target>"
    named = {key: args[key] for key in ("command", "cwd", "path", "paths", "filePath", "file", "pattern", "url") if args.get(key)}
    if len(named) == 1 and isinstance(next(iter(named.values())), str):
        return next(iter(named.values()))
    named = named or {key: value for key, value in args.items() if key != "i"}
    return json.dumps(named, sort_keys=True, ensure_ascii=False) if named else "<no-arguments>"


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


class Streaks:
    """호출(도구, 대상)마다 같은 실패가 이어진 횟수와 마지막 시각. 가장 나중에 실패한 호출이 끝에 있다."""

    def __init__(self):
        self.calls = {}
        self.jobs = {}

    def settle(self, call, failure, at):
        """호출 하나의 결과를 더한다. failure 는 (종류, 정규화한 본문)이고 성공이면 None 이다."""
        last, count, _ = self.calls.pop(call, (None, 0, None))
        if failure is not None:
            self.calls[call] = (failure, count + 1 if failure == last else 1, at)

    def resume(self):
        self.calls = {}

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
        (tool, target), several = self.jobs.pop(job_id)
        if several:
            target = "%s [%s]" % (target, text(job.get("label")))
        self.settle((tool, target), (error_kind(body), normalized(body)) if job["status"] == "failed" else None, at)

    def latest(self, least):
        """least 번 이상 이어진 실패 가운데 가장 나중 것의 (이름, 시각)을 낸다."""
        for (tool, target), ((kind, body), count, at) in reversed(list(self.calls.items())):
            if count >= least:
                return "%s | %s | %s | %s" % (tool, " ".join(target.split())[:500], kind, body[:500]), at
        return None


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
    streaks = Streaks()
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
                streaks.resume()
            elif entry.get("type") == "custom_message" and entry.get("customType") == "async-result":
                jobs = dicts(fields(entry, "details").get("jobs"))
                ids = [str(job.get("jobId")) for job in jobs]
                for job in jobs:
                    streaks.settle_job(job, str(job.get("jobId")), delivered_body(text(entry.get("content")), job, ids), stamp)
            if entry.get("type") != "message":
                continue
            msg = entry.get("message", {})
            if not isinstance(msg, dict):
                continue
            if stamp is not None:
                latest = stamp
            role = msg.get("role")
            if role == "assistant":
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
                    streaks.resume()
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
                if call is None:  # 강제 중단이 돌리지 않은 호출도 짝 없는 오류 결과로 남는다
                    continue
                key = (msg.get("toolName", call.get("name", "-")), tool_target(call))
                body = text(msg.get("content", ""))
                details = fields(msg, "details")
                launched = job_ids(details)
                if msg.get("isError") is True:  # 호출의 결과가 이미 났으니 함께 띄운 job 의 끝은 세지 않는다
                    streaks.settle(key, (error_kind(body), normalized(body)), stamp)
                    streaks.forget(launched)
                elif launched:
                    streaks.launch(key, launched)
                else:
                    streaks.settle(key, None, stamp)
                jobs = dicts(details.get("jobs"))
                ids = [str(job.get("id")) for job in jobs]
                for job in jobs:
                    streaks.settle_job(job, str(job.get("id")), waited_body(body, job, ids), stamp)
    emit("rec", rec)
    emit("last", latest if latest is not None else "-")
    emit("reply", reply if reply is not None else "-", missing_timestamp)
    premise = streaks.latest(2)
    if premise:
        emit("premise", premise[0])
    repeated = streaks.latest(3)
    events = {"api": api, "budget": notice, "stop": stop, "nonconvergent": repeated and ((repeated[0],), repeated[1])}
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
    sys.exit(main())
