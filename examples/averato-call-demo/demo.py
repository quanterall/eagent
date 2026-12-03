#!/usr/bin/env python3
"""The reactor-room demo for the Averato Messenger (a pump owner agent in a group call): demo copies of the vacuum pump
P-301 and its two evacuation valves, with SIMULATED readings. Python's standard library only.

    ./demo.py setup       the three instances, the pump's maintenance log, and 30 past switches as history
    ./demo.py run         a switch that hangs: XV-308 stuck at 62 %, PT-101 near 0.55 bar(a) (leave it running)
    ./demo.py fix         XV-308 freed (the technician cycled it): PT-101 falls below 0.2 bar(a), the switch completes
    ./demo.py teardown    the three instances removed

EAGENT_URL (default http://127.0.0.1:8080) and EAGENT_API_TOKEN, or EAGENT_TOKEN_FILE.
"""
import json
import os
import random
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
URL = os.environ.get("EAGENT_URL", "http://127.0.0.1:8080").rstrip("/")
STATE = os.path.join(HERE, ".demo-state")
IDS = ["demo-p301", "demo-xv307", "demo-xv308"]


def token():
    t = os.environ.get("EAGENT_API_TOKEN")
    if not t and os.environ.get("EAGENT_TOKEN_FILE"):
        t = open(os.environ["EAGENT_TOKEN_FILE"]).read().strip()
    if not t:
        sys.exit("set EAGENT_API_TOKEN or EAGENT_TOKEN_FILE")
    return t


def call(method, path, body=None):
    req = urllib.request.Request(URL + path, json.dumps(body).encode() if body is not None else None,
                                 {"authorization": "Bearer " + token(), "content-type": "application/json"}, method=method)
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read() or b"{}")


def readings(ts_ms, p301, xv307, xv308, pt101, evac, cmd=None):
    """One moment's readings, to each instance's own metrics."""
    cmd = cmd if cmd is not None else (100 if p301 else 0)
    call("POST", "/api/devices/demo-p301/metrics", {"ts": ts_ms, "metrics": {
        "p_301": p301, "xv_307": xv307, "xv_308": xv308, "pt_101": round(pt101, 3), "evac_min": round(evac, 2)}})
    call("POST", "/api/devices/demo-xv307/metrics", {"ts": ts_ms, "metrics": {"xv_307": xv307, "xv_307_cmd": cmd}})
    call("POST", "/api/devices/demo-xv308/metrics", {"ts": ts_ms, "metrics": {"xv_308": xv308, "xv_308_cmd": cmd}})


def setup():
    for i in IDS:
        call("PUT", "/api/v1/instances/" + i, json.load(open(os.path.join(HERE, "profiles", i + ".json"))))
        print("instance", i)
    try:
        call("POST", "/api/knowledge/vector/ingest", {"domain": "demo-p301", "source": "p301-log.md",
                                                      "text": open(os.path.join(HERE, "p301-log.md")).read()})
        print("document p301-log.md")
    except Exception as e:  # noqa: BLE001 (no embedder: the agent then has no log to search)
        print("WARNING: the maintenance log wasn't added (%s): the agent can't search it" % e)
    # 30 past switches over the last 30 days: each evacuation about 2.4 minutes, PT-101 from 0.95 to below 0.2
    now = int(time.time() * 1000)
    rnd = random.Random(301)
    for k in range(30, 0, -1):
        t0 = now - k * 86_400_000 + rnd.randint(0, 3_600_000)
        dur = rnd.uniform(2.2, 2.8)
        for s in range(0, int(dur * 60) + 1, 15):
            f = min(1.0, s / (dur * 60))
            readings(t0 + s * 1000, 100, 100, 100, 0.95 - 0.77 * f, s / 60)
        readings(t0 + int(dur * 60_000) + 5000, 0, 0, 0, 0.18, 0)
    print("history: 30 past switches")


def run():
    """A switch that hangs, live, until ./demo.py fix."""
    open(STATE, "w").write("stuck")
    t0, pt = time.time(), 0.62
    print("switching: P-301 at 100 %, XV-307 at 100 %, XV-308 stuck at 62 %  (./demo.py fix to free it)")
    while True:
        state = open(STATE).read().strip() if os.path.exists(STATE) else "stuck"
        evac = (time.time() - t0) / 60 + 3.5          # it has been hanging for 3.5 minutes already
        if state == "stuck":
            pt = max(0.50, pt - 0.0015)               # about 0.01 bar a minute, never below 0.5
            readings(int(time.time() * 1000), 100, 100, 62, pt + random.uniform(-0.003, 0.003), evac)
        elif state.startswith("fixed"):
            since = time.time() - float(state.split()[1])
            pt = max(0.18, 0.55 - 0.37 * since / 150)  # below 0.2 in about 2.5 minutes
            done = pt <= 0.181
            readings(int(time.time() * 1000), 0 if done else 100, 0 if done else 100, 0 if done else 100, pt, 0 if done else evac)
            if done:
                print("PT-101 %.2f bar(a): switch completed" % pt)
                os.remove(STATE)
                return
        time.sleep(10)


def fix():
    open(STATE, "w").write("fixed %f" % time.time())
    print("XV-308 freed: evacuating with both valves at 100 %")


def teardown():
    for i in IDS:
        try:
            call("DELETE", "/api/v1/instances/" + i)
            print("removed", i)
        except Exception as e:  # noqa: BLE001 (already gone)
            print(i, e)


if __name__ == "__main__":
    {"setup": setup, "run": run, "fix": fix, "teardown": teardown}.get(
        (sys.argv[1:] or ["?"])[0], lambda: sys.exit(__doc__))()
