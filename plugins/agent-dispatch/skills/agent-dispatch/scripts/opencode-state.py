#!/usr/bin/env python3
# opencode-state.py -- in-flight.sh 가 OpenCode 하네스에서 세션 기록을 읽을 때 부르는 helper(#118). 직접 부르지 않는다.
# <data> 는 ${XDG_DATA_HOME:-~/.local/share}/opencode 다. 기록은 <data>/opencode.db(SQLite, WAL)를 mode=ro URI 로 연다
# (immutable=1 은 WAL 을 건너뛰어 최근 기록을 놓친다). 백그라운드 셸 출력은 <data>/shell/<키>/<shell id>.out 이다.
#
#   python3 -I opencode-state.py sessions <data> <out> <첫 번호> <since|-> <tail> <자기 세션 id|->
#     살아 있는 최상위 세션(parent_id null, time_archived null, time_updated 가 since(epoch 초)보다 늦다, 자기 세션은 뺀다)마다
#     번호 i(첫 번호부터)를 매겨 <out>/<i>.scwd(directory), .tcwd(셸 도구의 workdir), .cmd(셸 도구의 command),
#     .ask(user 의 text)를 쓰고 "<이름>\t<세션 id>" 한 줄을 낸다. 이름은 세션 id 에 마지막 idle(time_idle, idle_outcome)을 붙인 것.
#     tcwd, cmd 는 마지막 <tail> 메시지의 assistant content[] 안 셸 도구에서, ask 는 그 세션의 모든 user 메시지에서 읽는다.
#   python3 -I opencode-state.py agent <data> <세션 id> <after|0>
#     줄마다 "<키>\t<값>": last <마지막 메시지의 epoch 초> / out <기록의 셸 도구 흔적에 나온 sh_ id 의 .out 경로>(있는 것만) /
#     error <마지막 assistant 의 error> / reply <after 이후 마지막 assistant time.created 의 epoch 초|-> <time.created 를 못 읽은 assistant 수>
#     (reply 는 after 가 0 이 아닐 때만). 그 세션이 없으면 exit 4.
#
# exit 3 과 이유 한 줄(stdout): DB 가 없다, 쓰는 열이 없다(pragma table_info), DB 를 읽지 못했다, 읽은 세션의 관측 type 이 비었다.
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
SHELL_ID = re.compile(r"(?<![A-Za-z0-9_])sh_[A-Za-z0-9]+")


class Unreadable(Exception):
    pass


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
    except (TypeError, ValueError):
        return {}
    return d if isinstance(d, dict) else {}


def shell_tools(d):
    for it in d.get("content") or []:
        if isinstance(it, dict) and it.get("type") == "tool" and it.get("name") == "shell":
            yield it


def shell_input(it, key):
    st = it.get("state")
    inp = st.get("input") if isinstance(st, dict) else None
    v = inp.get(key) if isinstance(inp, dict) else None
    return v if isinstance(v, str) and v else None


def messages(con, sid, limit=-1):
    rows = con.execute(
        "select type, time_created, data from (select type, time_created, data, id from session_message"
        " where session_id = ? order by time_created desc, id desc limit ?) order by time_created, id",
        (sid, limit)).fetchall()
    if not {typ for typ, _, _ in rows if typ}:
        raise Unreadable("세션 %s 의 메시지 type 을 하나도 읽지 못했다" % sid)
    return rows


def local_minute(ms):
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(ms / 1000))


def write_lines(path, lines):
    with open(path, "w", encoding="utf-8") as f:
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
        recent = messages(con, sid, int(tail))
        tools = [it for _, _, data in recent for it in shell_tools(parse(data))]
        asks = [parse(data).get("text") for typ, _, data in messages(con, sid) if typ == "user"]
        base = os.path.join(out, str(i))
        write_lines(base + ".scwd", [directory] if directory else [])
        write_lines(base + ".tcwd", [w for w in (shell_input(it, "workdir") for it in tools) if w])
        write_lines(base + ".cmd", [c for c in (shell_input(it, "command") for it in tools) if c])
        write_lines(base + ".ask", [a for a in asks if isinstance(a, str) and a])
        name = sid if idle is None else "%s(마지막 idle %s %s)" % (sid, local_minute(idle), outcome or "-")
        print("%s\t%s" % (name, sid))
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
    rows = messages(con, sid)
    created = [t for _, t, _ in rows if isinstance(t, int)]
    if created:
        print("last\t%d" % (max(created) // 1000))
    assistants = [parse(d) for typ, _, d in rows if typ == "assistant"]
    shell_ids = []
    for d in assistants:
        for it in shell_tools(d):
            for s in SHELL_ID.findall(json.dumps(it)):
                if s not in shell_ids:
                    shell_ids.append(s)
    for s in shell_ids:
        for path in sorted(glob.glob(os.path.join(glob.escape(data), "shell", "*", s + ".out"))):
            print("out\t%s" % path)
    if assistants and assistants[-1].get("error"):
        print("error\t%s" % error_text(assistants[-1]["error"]))
    if after:
        last, unread = "-", 0
        for d in assistants:
            t = (d.get("time") or {}).get("created") if isinstance(d.get("time"), dict) else None
            if isinstance(t, (int, float)) and not isinstance(t, bool):
                if int(t // 1000) >= after:
                    last = str(int(t // 1000))
            else:
                unread += 1
        print("reply\t%s %d" % (last, unread))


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
