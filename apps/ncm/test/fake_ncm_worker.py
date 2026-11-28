"""ncm_worker's protocol without torch, for ncm_test: "generate" upper-cases
each input and gives growing prefixes as levels; inputs "crash" and "slow"
make it exit or sleep."""
import json, os, struct, sys, time
out = os.fdopen(os.dup(sys.stdout.fileno()), "wb", buffering=0)
sys.stdout = sys.stderr
loaded = []
def send(o):
    d = json.dumps(o).encode(); out.write(struct.pack(">I", len(d)) + d)
send({"id": 0, "ok": True, "ready": True, "loaded": []})
while True:
    h = sys.stdin.buffer.read(4)
    if len(h) < 4:
        break
    req = json.loads(sys.stdin.buffer.read(struct.unpack(">I", h)[0]))
    rep = {"id": req["id"], "ok": True}
    op = req.get("op")
    if op == "status":
        rep.update({"device": "fake", "torch": "none", "threads": 1, "env_token": os.environ.get("VLLM_API_KEY")})
    elif op in ("load", "generate"):
        if req["task"] not in loaded:
            loaded.append(req["task"])
        if op == "generate":
            ins = req["inputs"]
            if "crash" in ins:
                sys.exit(3)
            if "slow" in ins:
                time.sleep(5)
            outs = [{"text": i.upper(), "input_tokens": len(i.split()), "truncated": False} for i in ins]
            if req.get("levels"):
                for o in outs:
                    o["levels"] = [o["text"][:n] for n in range(1, len(o["text"]) + 1)]
            rep.update({"outputs": outs, "ms": 1, "env_token": os.environ.get("VLLM_API_KEY")})
    else:
        rep = {"id": req["id"], "ok": False, "error": "ValueError: unknown op"}
    rep["loaded"] = loaded
    send(rep)
