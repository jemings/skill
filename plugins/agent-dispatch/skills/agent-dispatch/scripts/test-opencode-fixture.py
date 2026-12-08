#!/usr/bin/env python3
# test-opencode-fixture.py -- test-scripts.sh 의 OpenCode fixture DB 를 만든다(사내 v2.3.0 schema 가운데 opencode-state.py 가 쓰는 표와 열,
# 빈 part/session_part 표). 행은 WAL 에만 두므로(본 파일에는 schema 만) WAL 을 건너뛰는 읽기(immutable=1)는 행을 보지 못한다.
#
#   python3 -I test-opencode-fixture.py <spec> <db>
#
# spec 은 탭으로 칸을 가른 줄이다. 빈 칸 자리의 - 는 NULL 이다. 메시지 id 는 spec 순서대로 msg_0001 부터 매긴다.
#   session <id> <parent_id> <directory> <time_updated> <time_archived> <time_idle> <idle_outcome>
#   message <session_id> <type> <time_created> <data JSON>
#   drop <표> <열>          그 열 없이 표를 만든다
import os
import shutil
import sqlite3
import sys
import tempfile

TABLES = {
    "session_v2": ["id", "parent_id", "directory", "time_updated", "time_archived", "time_idle", "idle_outcome"],
    "session_message": ["id", "session_id", "type", "time_created", "data"],
    "part": ["id", "session_id", "type", "time_created", "data"],
    "session_part": ["id", "session_id", "type", "time_created", "data"],
    "migration": ["id"],
}


def value(v):
    if v == "-":
        return None
    return int(v) if v.lstrip("-").isdigit() else v


def main(spec, db):
    rows = [line.rstrip("\n").split("\t") for line in open(spec, encoding="utf-8") if line.strip()]
    for kind, table, col in [r for r in rows if r[0] == "drop"]:
        TABLES[table].remove(col)
    build = tempfile.mkdtemp()
    con = sqlite3.connect(os.path.join(build, "f.db"))
    con.execute("pragma journal_mode=wal")
    con.execute("pragma wal_autocheckpoint=0")
    for table, cols in TABLES.items():
        con.execute("create table %s (%s)" % (table, ", ".join(cols)))
    con.commit()
    con.execute("pragma wal_checkpoint(truncate)")
    con.execute("insert into migration (id) values ('20261201000000_fixture')")
    n = 0
    for r in rows:
        if r[0] == "session":
            rec = dict(zip(["id", "parent_id", "directory", "time_updated", "time_archived", "time_idle", "idle_outcome"], r[1:]))
        elif r[0] == "message":
            n += 1
            rec = dict(zip(["session_id", "type", "time_created", "data"], r[1:]), id="msg_%04d" % n)
        else:
            continue
        table = "session_v2" if r[0] == "session" else "session_message"
        cols = [c for c in TABLES[table] if c in rec]
        con.execute("insert into %s (%s) values (%s)" % (table, ", ".join(cols), ", ".join("?" * len(cols))),
                    [value(rec[c]) for c in cols])
    con.commit()
    os.makedirs(os.path.dirname(db), exist_ok=True)
    shutil.copy(os.path.join(build, "f.db"), db)
    shutil.copy(os.path.join(build, "f.db-wal"), db + "-wal")
    con.close()
    shutil.rmtree(build)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
