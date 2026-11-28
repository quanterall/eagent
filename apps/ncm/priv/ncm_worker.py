"""eagent's NCM worker: Next-Concept Modeling (HazyResearch, see priv/ncm and
the app's NOTICE) behind an Erlang port.

Run by ncm_server with {packet, 4}: every message, both ways, is a 4-byte
big-endian length and a JSON object. Requests carry an "id" that the reply
repeats:

  {"op": "status"}
  {"op": "load", "task": T, "repo": R, "path": P}
  {"op": "generate", "task": T, "repo": R, "path": P, "inputs": [str, ...],
   "levels": bool}

Replies: {"id", "ok": true, ...} or {"id", "ok": false, "error": str}; every
reply also says which tasks are loaded. One request at a time; models are
loaded on first use (downloaded once into HF_HOME, weights only: no pickled
code runs) and the least recently used is dropped past NCM_MAX_LOADED.

stdout is the protocol: anything printed by libraries goes to stderr (the
node's log).
"""
import json
import os
import struct
import sys
import time
import traceback
from collections import OrderedDict

PROTO = os.fdopen(os.dup(sys.stdout.fileno()), "wb", buffering=0)
sys.stdout = sys.stderr
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "ncm"))

import torch  # noqa: E402
from omegaconf import OmegaConf  # noqa: E402

DEVICE = os.environ.get("NCM_DEVICE", "cpu")
MAX_LOADED = int(os.environ.get("NCM_MAX_LOADED", "1"))
torch.set_num_threads(int(os.environ.get("NCM_THREADS", "8")))
LOADED = OrderedDict()


def log(*a):
    print("[ncm_worker]", *a, file=sys.stderr, flush=True)


def read_msg():
    head = sys.stdin.buffer.read(4)
    if len(head) < 4:
        return None
    (n,) = struct.unpack(">I", head)
    return json.loads(sys.stdin.buffer.read(n))


def write_msg(obj):
    data = json.dumps(obj).encode()
    PROTO.write(struct.pack(">I", len(data)) + data)


class Model:
    """One NCM task: frozen tokenizer + next-concept generator."""

    def __init__(self, repo, path):
        from huggingface_hub import hf_hub_download
        from models.next_concept import NextConceptTransformer
        from tokenization.vqvae_tokenizer import VQVAETokenizer
        from transformers import AutoTokenizer

        get = lambda f: hf_hub_download(repo_id=repo, filename=f"{path}/{f}")
        cfg = OmegaConf.load(get("config.yaml"))
        cfg.tokenizer.vqvae.checkpoint_path = get(cfg.checkpoints.tokenizer)
        gen = get(cfg.checkpoints.generator)
        self.tk = VQVAETokenizer.from_config(cfg.tokenizer)
        self.tk.vqvae = self.tk.vqvae.to(DEVICE).eval()
        self.net = NextConceptTransformer(vqvae_local=self.tk.vqvae, config=cfg.model).to(DEVICE)
        sd = torch.load(gen, map_location="cpu", weights_only=True)
        self.net.load_state_dict(sd["model"], strict=True)
        self.net.eval()
        self.src = AutoTokenizer.from_pretrained(str(cfg.tokenizer.pre_tokenizer.model_id))
        self.prefix_len = int(cfg.model.prefix_len)
        self.eos = self.tk.pre_tokenizer.eos_token_id
        self.pad = self.tk.pre_tokenizer.pad_token_id
        g = cfg.get("generation", {}) or {}
        self.freq = float(g.get("frequency_penalty", 0.0) or 0.0)
        self.mu = float(g.get("frequency_deficit", 0.0) or 0.0)
        adj = str(g.get("adjacency_penalty", "") or "")
        self.adj = [float(v) for v in adj.split(",")] if adj else None
        allow = g.get("frequency_allowance")
        # "generator.pt:inference.token_unigram": a tensor inside the generator checkpoint
        self.allow = None
        if allow and str(allow).startswith(cfg.checkpoints.generator + ":"):
            obj = sd
            for k in str(allow).split(":", 1)[1].split("."):
                obj = obj[k]
            self.allow = obj.double().to(DEVICE)
        self.cut_at_eos = bool(g.get("cut_at_eos", True))

    def prefix(self, text):
        ids = self.src(text)["input_ids"]
        return (ids[: self.prefix_len] + [self.pad] * self.prefix_len)[: self.prefix_len], len(ids)

    def pick(self, logits):
        """Final tokens; the task's frequency/adjacency penalties as in NCM's eval."""
        if self.freq <= 0 and not self.adj:
            return logits.argmax(-1)
        B, T, V = logits.shape
        lg = logits.double()
        allow = (self.allow[:V] * T)[None, :] if self.allow is not None else None
        al = self.adj[0] if self.adj else 0.0
        aw = int(self.adj[1]) if self.adj and len(self.adj) > 1 else 1
        ad = self.adj[2] if self.adj and len(self.adj) > 2 else 1.0
        cnt = torch.zeros(B, V, dtype=torch.float64, device=lg.device)
        out = torch.empty(B, T, dtype=torch.long, device=lg.device)
        hist = []
        for t in range(T):
            step = lg[:, t, :].clone()
            if self.freq > 0:
                step -= self.freq * ((cnt - allow).clamp_min(0.0) if allow is not None else cnt)
                if self.mu > 0 and allow is not None:
                    step += self.mu * ((T - t) / T) * (allow - cnt).clamp_min(0.0)
            for j, h in enumerate(reversed(hist[-aw:])):
                step.scatter_add_(1, h[:, None],
                                  torch.full((B, 1), -al * ad ** j, dtype=torch.float64, device=lg.device))
            p = step.argmax(-1)
            out[:, t] = p
            hist.append(p)
            cnt.scatter_add_(1, p[:, None], torch.ones(B, 1, dtype=torch.float64, device=lg.device))
        return out

    def decode(self, ids):
        ids = list(ids)
        if self.cut_at_eos and self.eos in ids:
            ids = ids[: ids.index(self.eos)]
        return self.tk.pre_tokenizer.decode([t for t in ids if t not in (self.eos, self.pad)],
                                            skip_special_tokens=True).strip()

    def generate(self, inputs, levels):
        pre = [self.prefix(t) for t in inputs]
        x = torch.tensor([p for p, _ in pre], device=DEVICE)
        with torch.no_grad():
            g = self.net.generate(None, x, temperature=1.0, top_k=1, top_p=0.0,
                                  cfg_scale=0.0, cfg_null_eos=self.eos)
            _, zl = self.tk.vqvae.vq.idx_to_zhats(g, return_zlevels=True)
            final = self.pick(self.tk.vqvae.decoder(zl[-1])).tolist()
            per_level = None
            if levels:   # coarse to fine: what each level of codes decodes to
                per_level = [[self.decode(r) for r in self.pick(self.tk.vqvae.decoder(z)).tolist()]
                             for z in zl]
        out = []
        for i, ((_, n), ids) in enumerate(zip(pre, final)):
            o = {"text": self.decode(ids), "input_tokens": n, "truncated": n > self.prefix_len}
            if per_level is not None:
                o["levels"] = [lv[i] for lv in per_level]
            out.append(o)
        return out


def model(req):
    task = req["task"]
    if task in LOADED:
        LOADED.move_to_end(task)
        return LOADED[task]
    t0 = time.time()
    m = Model(req["repo"], req["path"])
    LOADED[task] = m
    while len(LOADED) > MAX_LOADED:
        old, _ = LOADED.popitem(last=False)
        log("dropped", old)
    log("loaded", task, "in %.1fs" % (time.time() - t0))
    return m


def handle(req):
    op = req.get("op")
    if op == "status":
        return {"device": DEVICE, "torch": torch.__version__, "threads": torch.get_num_threads()}
    if op == "load":
        t0 = time.time()
        model(req)
        return {"ms": int((time.time() - t0) * 1000)}
    if op == "generate":
        m = model(req)
        inputs = req.get("inputs") or []
        if not inputs or not all(isinstance(s, str) and s.strip() for s in inputs):
            raise ValueError("inputs must be non-empty strings")
        t0 = time.time()
        outs = m.generate(inputs, bool(req.get("levels")))
        return {"outputs": outs, "ms": int((time.time() - t0) * 1000)}
    raise ValueError("unknown op %r" % op)


def main():
    log("ready on", DEVICE, "torch", torch.__version__)
    write_msg({"id": 0, "ok": True, "ready": True, "loaded": []})
    while True:
        req = read_msg()
        if req is None:
            return
        rid = req.get("id")
        try:
            rep = handle(req)
            rep.update({"id": rid, "ok": True})
        except Exception as e:  # reply, keep serving
            log("error:", traceback.format_exc(limit=3))
            rep = {"id": rid, "ok": False, "error": "%s: %s" % (type(e).__name__, e)}
        rep["loaded"] = list(LOADED)
        write_msg(rep)


if __name__ == "__main__":
    main()
