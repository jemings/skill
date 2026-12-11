#!/usr/bin/env python3
# opencode-state.py -- in-flight.sh 가 OpenCode 하네스에서 세션 기록을 읽을 때 부르는 helper(#118). 직접 부르지 않는다.
# <data> 는 ${XDG_DATA_HOME:-~/.local/share}/opencode 다. 기록은 <data>/opencode.db(SQLite, WAL)를 mode=ro URI 로 연다
# (immutable=1 은 WAL 을 건너뛰어 최근 기록을 놓친다). 백그라운드 셸 출력은 <data>/shell/<키>/<shell id>.out 이다.
# DB 옆에 -wal/-shm 이 없으면 SQLite 는 mode=ro 에서도 그 파일을 만든다 -- data 디렉터리가 읽기 전용이면 열지 못해 exit 3 이다.
#
#   python3 -I opencode-state.py sessions <data> <out> <첫 번호> <since|-> <tail> <자기 세션 id|->
#     살아 있는 최상위 세션(parent_id null, time_archived null, time_updated 가 since(epoch 초)보다 늦다, 자기 세션은 뺀다)마다
#     번호 i(첫 번호부터)를 매겨 <out>/<i>.scwd(directory), .tcwd(셸 도구의 workdir), .cmd(셸 도구의 command),
#     .ask(user 의 text)를 쓰고 "<이름>\t<세션 id>\t<판정 불가 이유|빈 값>" 한 줄을 낸다. 이름은 세션 id 에 마지막 idle
#     (time_idle, idle_outcome)을 붙인 것. tcwd, cmd 는 마지막 <tail> 메시지의 assistant content[] 안 셸 도구에서, ask 는 그 세션의
#     모든 user 메시지에서 읽는다. 메시지 행이 없는 세션은 건너뛰고, 아는 type 이 없거나 메시지를 읽지 못한(깊은 중첩 JSON 등)
#     세션은 scwd 만 쓰고 이유를 단다. 쓸 수 없는 글자(lone surrogate)는 ? 로 바꿔 쓴다.
#   python3 -I opencode-state.py agent <data> <세션 id> <after|0>
#     줄마다 "<키>\t<값>": empty -(메시지 행이 없다) / last <마지막 메시지의 epoch 초> / out <background 셸 도구의 state.metadata(안쪽까지),
#     state.title 값 가운데 통째로 sh_ id 인 것의 .out 경로>(있는 것만) /
#     pid <background 셸 도구의 state.metadata.pid(1 보다 큰 정수만)> <그 항목의 sh_ id|-> <그 항목이 처음 나온 메시지 행의
#     time_created 의 epoch 초|-> <그 항목의 state.input.command(탭, 줄바꿈은 빈칸으로, 200자까지. 없으면 빈 값)>
#     (같은 pid 와 sh_ id 는 한 번) / error <마지막 assistant 의 error> /
#     reply <after 이후 마지막 assistant time.created 의 epoch 초|-> <time.created 를 못 읽은 assistant 수>(after 가 0 이 아닐 때만).
#     그 세션이 없으면 exit 4, 아는 type 이 없으면 exit 3.
#
# exit 3 과 이유 한 줄(stdout): DB 가 없다, 쓰는 열이 없다(pragma table_info), DB 를 읽지 못했다, (agent) 아는 type 이 없다, 메시지를 읽지 못했다.
# 메시지 JSON 에 키가 없으면 그 값은 판정 불가로 센다(reply 의 못 읽은 수, 나머지는 그 값을 내지 않는다).
import glob
import json
import os
import pathlib
import re
import sqlite3
import sys
import time

COLUMNS = {
    "session_v2": ("id", "parent_id", "directory", "time_updated", "time_archived", "time_idle", "idle_outcome"),
    "session_message": ("id", "session_id", "type", "time_created", "data"),
}
SHELL_ID = re.compile(r"sh_[A-Za-z0-9_-]+")
# 사내 v2.3.0 의 관측 type 과 v2.2.5 의 shell
KNOWN_TYPES = {"user", "assistant", "idle", "synthetic", "system", "compaction", "shell"}


class Unreadable(Exception):
    pass


# 한 세션의 이상한 행(깊은 중첩 JSON, 인코딩할 수 없는 글)이 내는 예외. 그 세션만 판정 불가로 둔다
ODD_ROW = (ValueError, RecursionError, UnicodeError)


def odd_reason(sid, e):
    return "세션 %s 의 메시지를 읽지 못했다: %s" % (sid, first_line(e))


def connect(data):
    db = os.path.join(data, "opencode.db")
    if not os.path.isfile(db):
        raise Unreadable("DB 가 없다: " + db)
    con = sqlite3.connect(pathlib.Path(db).absolute().as_uri() + "?mode=ro", uri=True)
    missing = []
    for table, cols in COLUMNS.items():
        have = {r[1] for r in con.execute("pragma table_info(%s)" % table)}
        missing += [table + "." + c for c in cols if c not in have]
    if missing:
        raise Unreadable("쓰는 열이 없다: %s (migration %s)" % (", ".join(missing), latest_migration(con)))
    return con


def latest_migration(con):
    try:
        row = con.execute("select max(id) from migration").fetchone()
    except sqlite3.Error:
        return "-"
    return row[0] or "-"


def parse(data):
    try:
        d = json.loads(data)
    except RecursionError:
        raise ValueError("메시지 JSON 의 중첩이 너무 깊다") from None
    except (TypeError, ValueError):
        return {}
    return d if isinstance(d, dict) else {}


def shell_tools(d):
    content = d.get("content")
    if not isinstance(content, list):
        return
    for it in content:
        if isinstance(it, dict) and it.get("type") == "tool" and it.get("name") == "shell":
            yield it


def shell_input(it, key):
    st = it.get("state")
    inp = st.get("input") if isinstance(st, dict) else None
    v = inp.get(key) if isinstance(inp, dict) else None
    return v if isinstance(v, str) and v else None


def is_background(it):
    st = it.get("state")
    inp = st.get("input") if isinstance(st, dict) else None
    return isinstance(inp, dict) and inp.get("background") is True


def own_shell_ids(it):
    # 셸이 스스로 적는 자리의, 통째로 id 인 값만 본다. state.output 과 글 값(명령, 설명, 목록)에는 남의 sh_ id 가 섞인다.
    # .out 은 background 셸만 남긴다
    if not is_background(it):
        return []
    st = it["state"]
    found, todo = [], [st.get("metadata"), st.get("title")]
    for v in todo:
        if isinstance(v, dict):
            todo.extend(v.values())
        elif isinstance(v, list):
            todo.extend(v)
        elif isinstance(v, str) and SHELL_ID.fullmatch(v):
            found.append(v)
    return found


def own_shell_pid(it):
    # background 셸이 스스로 적은 pid. 정수가 아니거나(글, 참거짓, 소수) 1 이하면 None -- 부르는 쪽이 이 pid 를 kill 한다
    if not is_background(it):
        return None
    meta = it["state"].get("metadata")
    p = meta.get("pid") if isinstance(meta, dict) else None
    return p if type(p) is int and p > 1 else None


def shell_command(it):
    # 기록된 셸 명령 한 줄. 부르는 쪽은 그 앞 40자가 pid 의 args 에 있어야 그 셸로 본다
    c = it["state"]["input"].get("command")
    if not isinstance(c, str):
        return ""
    return c.replace("\t", " ").replace("\r", " ").replace("\n", " ").strip()[:200]


def messages(con, sid, limit=-1):
    return con.execute(
        "select type, time_created, data from (select type, time_created, data, id from session_message"
        " where session_id = ? order by time_created desc, id desc limit ?) order by time_created, id",
        (sid, limit)).fetchall()


def unreadable_types(con, sid):
    # 메시지 행이 없으면 None, 아는 type 이 하나도 없으면 그 이유, 있으면 빈 값
    types = {t for (t,) in con.execute("select distinct type from session_message where session_id = ?", (sid,))}
    if not types:
        return None
    if types & KNOWN_TYPES:
        return ""
    return "세션 %s 의 메시지에 아는 type 이 없다: %s" % (sid, ", ".join(sorted(str(t) for t in types)))


def local_minute(ms):
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(ms / 1000))


def write_lines(path, lines):
    with open(path, "w", encoding="utf-8", errors="replace") as f:
        for line in lines:
            f.write(line + "\n")


def sessions(con, out, first, since, tail, me):
    if since == "-":
        return
    rows = con.execute(
        "select id, directory, time_idle, idle_outcome from session_v2 where parent_id is null"
        " and time_archived is null and time_updated > ? order by time_updated, id", (int(since) * 1000,)).fetchall()
    i = int(first)
    for sid, directory, idle, outcome in rows:
        if sid == me:
            continue
        why = unreadable_types(con, sid)
        if why is None:
            continue
        base = os.path.join(out, str(i))
        try:
            recent = [] if why else messages(con, sid, int(tail))
            tools = [it for _, _, data in recent for it in shell_tools(parse(data))]
            asks = [] if why else [parse(data).get("text") for typ, _, data in messages(con, sid) if typ == "user"]
            write_lines(base + ".tcwd", [w for w in (shell_input(it, "workdir") for it in tools) if w])
            write_lines(base + ".cmd", [c for c in (shell_input(it, "command") for it in tools) if c])
            write_lines(base + ".ask", [a for a in asks if isinstance(a, str) and a])
        except ODD_ROW as e:
            why = odd_reason(sid, e)
            for ext in (".tcwd", ".cmd", ".ask"):
                write_lines(base + ext, [])
        write_lines(base + ".scwd", [directory] if directory else [])
        name = sid if idle is None else "%s(마지막 idle %s %s)" % (sid, local_minute(idle), outcome or "-")
        print("%s\t%s\t%s" % (name, sid, why))
        i += 1


def first_line(v):
    return str(v).split("\n")[0]


def error_text(e):
    if isinstance(e, dict):
        d = e.get("data")
        msg = d.get("message") if isinstance(d, dict) else e.get("message")
        return ("%s %s" % (e.get("name") or "-", first_line(msg or ""))).strip()
    return first_line(e if isinstance(e, str) else json.dumps(e, ensure_ascii=False))


def agent(con, data, sid, after):
    if con.execute("select 1 from session_v2 where id = ?", (sid,)).fetchone() is None:
        sys.exit(4)
    why = unreadable_types(con, sid)
    if why:
        raise Unreadable(why)
    try:
        lines = agent_lines(con, data, sid, after)
    except ODD_ROW as e:
        raise Unreadable(odd_reason(sid, e))
    if why is None:
        print("empty\t-")
    for line in lines:
        print(line)


def agent_lines(con, data, sid, after):
    lines = []
    rows = messages(con, sid)
    created = [t for _, t, _ in rows if isinstance(t, int)]
    if created:
        lines.append("last\t%d" % (max(created) // 1000))
    assistants, shell_ids, pids = [], [], []
    for typ, t, raw in rows:
        if typ != "assistant":
            continue
        d = parse(raw)
        assistants.append(d)
        for it in shell_tools(d):
            ids = own_shell_ids(it)
            for s in ids:
                if s not in shell_ids:
                    shell_ids.append(s)
            # 부르는 쪽은 그 시각보다 먼저 뜬 프로세스를 재사용된 pid 로 본다. 행은 시각 차례라 처음 나온 행의 시각이 남는다
            p, s = own_shell_pid(it), (ids[0] if ids else "-")
            if p is not None and all(q[:2] != (p, s) for q in pids):
                pids.append((p, s, t // 1000 if type(t) is int else "-", shell_command(it)))
    for s in shell_ids:
        for path in sorted(glob.glob(os.path.join(glob.escape(data), "shell", "*", s + ".out"))):
            lines.append("out\t%s" % path)
    for p, s, t, c in pids:
        lines.append(("pid\t%s %s %s %s" % (p, s, t, c)).rstrip())
    if assistants and assistants[-1].get("error"):
        lines.append("error\t%s" % error_text(assistants[-1]["error"]))
    if after:
        last, unread = "-", 0
        for d in assistants:
            t = (d.get("time") or {}).get("created") if isinstance(d.get("time"), dict) else None
            if isinstance(t, (int, float)) and not isinstance(t, bool):
                if int(t // 1000) >= after:
                    last = str(int(t // 1000))
            else:
                unread += 1
        lines.append("reply\t%s %d" % (last, unread))
    return lines


def main(argv):
    mode, data = argv[1], argv[2]
    try:
        con = connect(data)
        if mode == "sessions":
            sessions(con, argv[3], argv[4], argv[5], argv[6], argv[7])
        else:
            agent(con, data, argv[3], int(argv[4]))
    except Unreadable as e:
        print(e)
        sys.exit(3)
    except sqlite3.Error as e:
        print("DB 를 읽지 못했다: %s" % e)
        sys.exit(3)


if __name__ == "__main__":
    main(sys.argv)
