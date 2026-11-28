#!/usr/bin/env python3
"""One card through eagent as a developer: locate, edit, check by program, commit by program.

    ./run_card.py card.md --name tank-drain

Needs the quickstart running with this example's overlay (see README.md). Python's standard library only.

The program does what a model is bad at: it keeps each request small (one location at a time, a fresh context),
it runs the tests itself and hands the failures back, and it commits. The model only reads and edits, with the
coding tools eagent starts for this card alone (task_tools), on work/<name>.
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
QS = os.path.join(HERE, "..", "quickstart")
COMPOSE = ["docker", "compose", "-f", "compose.yml", "-f", "../coding-agent/compose.yml"]

PROFILE = {
    "name": "Developer", "kind": "software", "tools": [], "mcp_writes": True,
    "instructions": (
        "You are a careful Erlang developer. Your tools work in the card's project only.\n"
        "- outline shows a module's functions; read_function reads one; replace_function rewrites one; "
        "compile_module checks one module in a second. read, edit and write work on any file.\n"
        "- Read before you change. Change only what the card asks; follow the code around you.\n"
        "- After a change, compile_module (or run compile) and fix what the compiler says.\n"
        "- Tests are eunit, in test/<module>_test.erl.\n"
        "- Answer in the form the request asks for (JSON when it gives a schema).")}

LOCATE = {"type": "object", "required": ["locations"], "properties": {
    "locations": {"type": "array", "minItems": 1, "items": {"type": "object", "required": ["file", "change"],
                  "properties": {"file": {"type": "string"}, "change": {"type": "string"}}}}}}
DONE = {"type": "object", "required": ["done"], "properties": {"done": {"type": "boolean"}, "note": {"type": "string"}}}


def env():
    e = {}
    for line in open(os.path.join(QS, ".env")):
        if "=" in line and not line.startswith("#"):
            k, v = line.strip().split("=", 1)
            e[k] = v
    return e


class Eagent:
    def __init__(self, e):
        self.base = os.environ.get("EAGENT_URL", "http://127.0.0.1:%s" % e.get("EAGENT_PORT", "8080"))
        self.h = {"authorization": "Bearer " + e["EAGENT_API_TOKEN"], "content-type": "application/json"}

    def call(self, method, path, body=None):
        req = urllib.request.Request(self.base + path, json.dumps(body).encode() if body is not None else None,
                                     self.h, method=method)
        return json.load(urllib.request.urlopen(req, timeout=60))

    def job(self, message, card, schema, rounds=12):
        j = self.call("POST", "/api/v1/instances/developer/jobs", {
            "message": message, "mode": "deep", "conversation_id": "%s-%d" % (card, time.time()),
            "max_tool_rounds": rounds, "output_schema": schema,
            "task_tools": {"name": "code", "params": {"worktree": "/work/" + card}}})
        while True:
            time.sleep(3)
            s = self.call("GET", "/api/v1/instances/developer/jobs/" + j["job_id"])
            if s["status"] != "running":
                break
        try:
            return json.loads((s.get("result") or {}).get("reply", ""))
        except ValueError:
            return None


def git(work, *args):
    return subprocess.run(["git", "-C", work] + list(args), capture_output=True, text=True)


def check(card):
    """The program's own check: the project's tests, in eagent's container."""
    r = subprocess.run(COMPOSE + ["exec", "-T", "eagent", "sh", "-c", "cd /work/%s && rebar3 eunit 2>&1" % card],
                       cwd=QS, capture_output=True, text=True, timeout=900)
    out = r.stdout + r.stderr
    return r.returncode == 0 and re.search(r"\b0 failures\b", out) is not None, out[-4000:]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("card")
    ap.add_argument("--name", required=True, help="the card's name: lower-case letters, digits, - and _")
    ap.add_argument("--fixes", type=int, default=3)
    a = ap.parse_args()
    if not re.fullmatch(r"[a-z0-9_-]+", a.name):
        sys.exit("--name: lower-case letters, digits, - and _ only")
    card = open(a.card).read()
    ea = Eagent(env())
    ea.call("PUT", "/api/v1/instances/developer", PROFILE)

    # the card's own copy of the project, in git, writable by eagent's container user
    work = os.path.join(HERE, "work", a.name)
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(os.path.join(HERE, "sample"), work)
    os.makedirs(os.path.join(work, ".eagent"))
    json.dump({"compile": "rebar3 compile", "test": "rebar3 eunit"}, open(os.path.join(work, ".eagent", "commands.json"), "w"))
    open(os.path.join(work, ".gitignore"), "w").write("_build/\n.eagent/\n")
    git(work, "init", "-q")
    git(work, "add", "-A")
    git(work, "-c", "user.name=example", "-c", "user.email=example@example.com", "commit", "-qm", "the project")
    subprocess.run(["chmod", "-R", "a+rwX", os.path.join(HERE, "work")])
    t0 = time.time()

    plan = ea.job("The card:\n%s\nFind where this change goes (outline, read_function, read). Change nothing yet. "
                  "Answer with the locations to change, in order: the file and the change there." % card, a.name, LOCATE)
    if not plan:
        sys.exit("no plan came back")
    print("plan:", "; ".join("%s: %s" % (l["file"], l["change"][:60]) for l in plan["locations"]))
    steps = "\n".join("%d. %s: %s" % (i + 1, l["file"], l["change"]) for i, l in enumerate(plan["locations"]))
    for i, l in enumerate(plan["locations"]):
        d = ea.job("The card:\n%s\nThe plan:\n%s\n\nMake change %d only (%s: %s), then compile_module and fix what "
                   "it reports. Answer done true when it is made and compiles." % (card, steps, i + 1, l["file"], l["change"]),
                   a.name, DONE, 16)
        print("edit %d: %s" % (i + 1, (d or {}).get("done")))

    for n in range(a.fixes + 1):
        ok, out = check(a.name)
        print("check %d: %s" % (n, "passed" if ok else "FAILED"))
        if ok or n == a.fixes:
            break
        ea.job("The card:\n%s\nThe tests failed:\n\n%s\n\nFind the cause, fix it, compile. Answer done true when fixed."
               % (card, out), a.name, DONE, 16)

    git(work, "add", "-A")
    git(work, "-c", "user.name=eagent", "-c", "user.email=eagent@example.com", "commit", "-qm",
        "%s (checks %s)" % (a.name, "passed" if ok else "FAILED"))
    print("\n%s in %d s; the change:\n" % ("PASSED" if ok else "FAILED", time.time() - t0))
    print(git(work, "show", "--stat", "--format=", "HEAD").stdout)
    print(git(work, "show", "--format=", "HEAD", "--", "src").stdout)


if __name__ == "__main__":
    main()
