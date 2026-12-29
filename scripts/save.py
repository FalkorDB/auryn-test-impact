"""The job's embedded FalkorDB and its database file (run.sh, embedded mode only).

  save.py off    turn off the server's automatic background saves for this job
  save.py save   write the database to disk (SAVE), for keep() to hand to the cache

The embedded server starts with a save schedule (falkordb-lite's default: a background save after
1000 writes in 15 s, 200 in 60 s, ...). Recording writes far more than that, so the server keeps
forking background saves the job never uses, and the one running when keep() comes refuses SAVE
("Background save already in progress"): the save step failed and the branch's graph went stale.
keep() saves explicitly and the server dies with the job, so `off` loses nothing.

`save` still waits out a background save that is running (one that started before `off`, or on a
server started again later with the schedule back): it polls INFO persistence until that one ends,
then saves again, since the background save holds an older state. Bounded (AURYN_SAVE_WAIT seconds,
default 600); past that it fails, so the step never reports a save that didn't happen.
"""

from __future__ import annotations

import json
import os
import pathlib
import sys
import time

import redis

IN_PROGRESS = "background save already in progress"


def connect() -> redis.Redis:
    info = json.loads((pathlib.Path(os.environ["AURYN_HOME"]) / "run" / "server.json").read_text())
    return redis.Redis(host="127.0.0.1", port=int(info["port"]))


def save(r, wait: float, poll: float = 0.5, clock=time.monotonic, sleep=time.sleep) -> int:
    """SAVE, after any background save in progress; returns how many times it waited for one."""
    deadline = clock() + wait
    waited = 0
    while True:
        try:
            r.save()
            return waited
        except redis.ResponseError as e:
            if IN_PROGRESS not in str(e).lower():
                raise
            if clock() >= deadline:
                raise TimeoutError(f"a background save was still running after {wait:g}s; nothing saved") from e
            waited += 1
            while clock() < deadline and int(r.info("persistence").get("rdb_bgsave_in_progress", 0)):
                sleep(poll)


def main(argv: list[str]) -> int:
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "off":
        connect().config_set("save", "")
        return 0
    if cmd == "save":
        waited = save(connect(), float(os.environ.get("AURYN_SAVE_WAIT", "600")))
        if waited:
            print(f"Waited for the server's background save to end ({waited}x), then saved.")
        return 0
    print(f"usage: {argv[0]} off|save", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
