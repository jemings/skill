#!/usr/bin/env python3
"""Read OMP session headers and incrementally scan persistent JSONL transcripts."""
import argparse
import json
import os
import re
import sys
from datetime import datetime


def header(path, expected=None):
    if not path or not os.path.isabs(path):
        raise ValueError("PI_SESSION_FILE 은 절대경로여야 한다")
    with open(path, encoding="utf-8") as stream:
        for line in stream:
            if not line.strip():
                continue
            item = json.loads(line)
            if item.get("type") == "title":
                continue
            if item.get("type") != "session" or not isinstance(item.get("id"), str):
                raise ValueError("세션 header 가 아니다")
            if expected is not None and item["id"] != expected:
                raise ValueError("session id 가 PI_SESSION_ID 와 다르다")
            return item
    raise ValueError("세션 header 가 없다")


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
    value = re.sub(r"\b(?:\d+(?:\.\d+)?(?:ms|us|ns|[smh]))+\b", "<TIME>", value)
    value = re.sub(r"\b\d+(?:\.\d+)? (?:ms|secs?|seconds?|mins?|minutes?|hours?)\b", "<TIME>", value)
    value = re.sub(r"(?:/tmp|/var/tmp)/[^\s'\"]+", "<TMP>", value)
    value = re.sub(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b", "<UUID>", value)
    return re.sub(r"\s+", " ", value)


def tool_target(call):
    if not isinstance(call, dict):
        return "<no-target>"
    args = call.get("arguments", call.get("args", {}))
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except json.JSONDecodeError:
            return normalized(args)
    if not isinstance(args, dict):
        return "<no-target>"
    args = {key: value for key, value in args.items() if key != "i"}
    for key in ("path", "filePath", "file", "command", "url", "target"):
        if isinstance(args.get(key), str):
            return normalized(args[key])
    if len(args) == 0:
        return "<no-arguments>"
    return normalized(json.dumps(args, sort_keys=True, ensure_ascii=True))


def error_kind(message):
    body = text(message.get("content", ""))
    low = body.lower()
    if message.get("isError") is not True:
        return None
    if "no such file" in low or "not found" in low:
        return "not_found"
    if "permission denied" in low:
        return "permission"
    if "invalid" in low or "validation" in low or "expected" in low or "schema" in low:
        return "validation"
    if "timed out" in low or "timeout" in low:
        return "timeout"
    return "tool_error"


class Streaks:
    """호출(도구, 대상)마다 같은 실패가 이어진 횟수. 가장 나중에 실패한 호출이 끝에 있다."""

    def __init__(self):
        self.calls = {}

    def settle(self, call, failure):
        """호출 하나의 결과를 더한다. failure 는 (종류, 정규화한 본문)이고 성공이면 None 이다."""
        last, count = self.calls.pop(call, (None, 0))
        if failure is not None:
            self.calls[call] = (failure, count + 1 if failure == last else 1)

    def latest(self, least):
        """least 번 이상 이어진 실패 가운데 가장 나중 것의 이름을 낸다."""
        for (tool, target), ((kind, body), count) in reversed(list(self.calls.items())):
            if count >= least:
                return "%s | %s | %s | %s" % (tool, target[:500], kind, body[:500])
        return None


_result = {}


def agent(path, agent_id, after, expected):
    _result.clear()
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_-]*", agent_id) or agent_id.isdigit():
        raise ValueError("agent id 는 안전한 단일 path component 여야 합니다")
    parent_header = header(path, expected)
    rec = child_record(path, agent_id)
    child = header(rec)
    parent_link = child.get("parentSession")
    same_session = child["id"] == parent_header["id"]
    linked = isinstance(parent_link, str) and os.path.realpath(parent_link) == os.path.realpath(path)
    if not same_session and not linked:
        raise ValueError("하위 기록의 부모가 현재 PI_SESSION_FILE 과 다르다")
    latest = None
    reply = None
    missing_timestamp = 0
    notice = None
    api = None
    calls = {}
    streaks = Streaks()
    with open(rec, encoding="utf-8") as stream:
        for line in stream:
            try:
                entry = json.loads(line)
            except UnicodeDecodeError as exc:
                raise ValueError("OMP transcript UTF-8 decode 오류") from exc
            stamp = epoch(entry.get("timestamp"))
            if entry.get("type") == "custom_message" and entry.get("customType") == "irc:incoming":
                streaks = Streaks()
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
                    api = (msg.get("errorStatus", "-"), text(msg.get("errorMessage", "")).splitlines()[0])
                else:
                    api = None
                content = msg.get("content", [])
                if isinstance(content, list):
                    for call in content:
                        if isinstance(call, dict) and call.get("type") == "toolCall":
                            calls[str(call.get("id", call.get("toolCallId", "")))] = call
            elif role == "user":
                if msg.get("steering") is not True:
                    streaks = Streaks()
                body = text(msg.get("content", ""))
                if re.search(r"soft budget:\s*\d+", body) and "Wrap up now" in body:
                    notice = body
            elif role == "toolResult":
                call_id = str(msg.get("toolCallId", ""))
                call = calls.pop(call_id, None)
                if call is None:  # 강제 중단이 돌리지 않은 호출도 짝 없는 오류 결과로 남는다
                    continue
                key = (msg.get("toolName", call.get("name", "-")), tool_target(call))
                kind = error_kind(msg)
                streaks.settle(key, kind and (kind, normalized(text(msg.get("content", "")))))
    emit("rec", rec)
    emit("last", latest if latest is not None else "-")
    emit("reply", reply if reply is not None else "-", missing_timestamp)
    if api:
        emit("api", *api)
    if notice:
        emit("budget", notice)
    premise, nonconvergent = streaks.latest(2), streaks.latest(3)
    if premise:
        emit("premise", premise)
    if nonconvergent:
        emit("nonconvergent", nonconvergent)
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
    except (OSError, ValueError, TypeError, json.JSONDecodeError) as exc:
        print(str(exc), file=sys.stderr)
        return 4
    return 0


if __name__ == "__main__":
    sys.exit(main())
