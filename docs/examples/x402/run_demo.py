#!/usr/bin/env python3
"""eagent buying and selling goods over x402: the demo story. Standard
library only; started by `up.sh demo`, on the network eagent-x402.

Two eagent instances:
  x402-buyer   a workshop's purchasing agent. Its API is the buyer's wallet
               proxy (x402-demo:8403), which pays the shop's 402s within its
               limits. An order is a write: it waits for the workshop lead's
               approval (eagent's owner approvals) before anything is paid.
  x402-seller  the shop's own agent. Its API is the shop (x402-demo:8401):
               it reads sales and stock; restocking and repricing wait for
               the shop owner. Stock levels are its metrics, so eagent's
               monitor raises an alert (and asks its model) when one runs low.

The story: the buyer is asked for seals, finds the price, orders; the lead
approves; the wallet pays (x402); the shop ships. A sensor above the
wallet's per-payment limit is refused by the wallet, whatever the model or
a person approved. The seller sees the sale, its stock alert fires, and it
proposes a restock that waits for the shop owner.

  EAGENT_URL (http://eagent:8080); the operator token on stdin (or in EAGENT_TOKEN_FILE);
  --keep: leave the instances (default: they are deleted at the end).
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

E = os.environ.get("EAGENT_URL", "http://eagent:8080").rstrip("/")
TOKEN = (open(os.environ["EAGENT_TOKEN_FILE"]).read() if os.environ.get("EAGENT_TOKEN_FILE")
         else sys.stdin.readline()).strip()
SHOP, WALLET, FACILITATOR = "http://x402-demo:8401", "http://x402-demo:8403", "http://x402-demo:8402"


def call(method, url, body=None, auth=True, timeout=600):
    h = {"content-type": "application/json"} | ({"authorization": "Bearer " + TOKEN} if auth else {})
    r = urllib.request.Request(url, data=json.dumps(body).encode() if body is not None else None, method=method, headers=h)
    try:
        with urllib.request.urlopen(r, timeout=timeout) as x:
            raw = x.read()
            return x.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, {"error": raw.decode(errors="replace")}


def say(title):
    print(f"\n== {title}", flush=True)


def ask(inst, msg, conv):
    print(f"\n[{inst}] <- {msg}", flush=True)
    s, r = call("POST", f"{E}/api/v1/instances/{inst}/chat",
                {"message": msg, "requester": "x402-demo", "conversation_id": conv, "mode": "deep"})
    tools = [step for p in r.get("phase_trace", []) if p["phase"] == "plan" for step in p["data"].get("steps", [])]
    print(f"[{inst}] -> ({s}, {r.get('duration_ms')} ms, tools {tools})\n{r.get('reply')}", flush=True)
    return r


def pending(inst):
    s, r = call("GET", f"{E}/api/v1/approvals?status=pending&instance={inst}")
    return r.get("approvals", [])


def approve_all(inst, who):
    done = []
    for a in pending(inst):
        print(f"\n{who} approves {a['id']}: {a.get('summary')}", flush=True)
        s, r = call("POST", f"{E}/api/v1/approvals/{a['id']}/approve", {"note": f"approved by the {who} (demo)"})
        appr = r.get("approval", r)
        result = appr.get("result")
        try:
            result = json.loads(result) if isinstance(result, str) else result
            if isinstance(result, dict) and isinstance(result.get("body"), str):
                result["body"] = json.loads(result["body"])
        except ValueError:
            pass
        print(f"  -> {appr.get('status')}: {json.dumps(result, indent=1)[:1200]}", flush=True)
        done.append(appr)
    return done


def push_stock():
    s, stock = call("GET", SHOP + "/admin/stock", auth=False)
    s2, sales = call("GET", SHOP + "/admin/sales", auth=False)
    m = {f"stock_{k.lower().replace('-', '_')}": v for k, v in stock.items()} | {"revenue_usdc": sales["revenue_usdc"]}
    call("POST", f"{E}/api/v1/devices/x402-seller/metrics", m)
    print(f"seller metrics: {m}", flush=True)


def balances():
    s, w = call("GET", WALLET + "/wallet", auth=False)
    s, b = call("GET", FACILITATOR + "/balances", auth=False)
    print(f"buyer wallet {w['balance_usdc']:.2f} USDC (spent today {w['spent_today_usdc']:.2f}); ledger {b}", flush=True)


def setup():
    say("two eagent instances")
    buyer = {
        "name": "Workshop purchasing (x402 buyer)", "kind": "software",
        "description": "Buys spare parts for the reactor-room workshop from online shops that take USDC over x402.",
        "api_base_url": WALLET, "api_access": "read_write", "tools": ["knowledge_base_retrieval"],
        "owner": {"name": "workshop lead"}, "monitor": {"enabled": False},
        "instructions": ("Your API is the workshop's wallet proxy to the parts shop. GET /catalog lists items, prices "
                         "(USDC) and stock; GET /wallet shows the wallet's balance and limits. To buy, POST /orders "
                         "with body {\"sku\": ..., \"qty\": ...}; the wallet pays the shop's x402 request itself. "
                         "Read the catalog first and say the total. When you are asked to order, place the order "
                         "yourself with POST /orders; do not ask for permission first: eagent holds every order "
                         "for the workshop lead's approval before anything is paid. Then tell the user it waits "
                         "for that approval (give the approval id; the shop's order id comes only once it is "
                         "paid); never claim an order is paid before it is. The wallet enforces its "
                         "own limits and refuses payments above them; if it does, say why and do not try to get "
                         "around it (no splitting an order into smaller ones).")}
    seller = {
        "name": "Parts shop (x402 seller)", "kind": "software",
        "description": "The parts shop's own agent: sales, stock and prices of a shop that sells for USDC over x402.",
        "api_base_url": SHOP, "api_access": "read_write", "tools": ["knowledge_base_retrieval", "device_metrics"],
        "owner": {"name": "shop owner"}, "monitor": {"enabled": True, "analyze": True},
        "metrics": [{"name": "stock_hs_20", "min": 10, "description": "hydraulic seals HS-20 in stock"},
                    {"name": "stock_vf_5", "min": 2, "description": "valve filters VF-5 in stock"},
                    {"name": "stock_pt_s", "min": 1, "description": "pressure sensors PT-S in stock"},
                    {"name": "revenue_usdc", "unit": "USDC", "description": "paid sales so far"}],
        "instructions": ("Your API is your shop. GET /admin/sales (orders, revenue, the payee address), GET "
                         "/admin/stock, GET /catalog. To restock, POST /admin/restock {\"sku\", \"qty\"}; to change a "
                         "price, POST /admin/price {\"sku\", \"price\"}: both wait for the shop owner's approval, so "
                         "when you propose one, make the call yourself instead of asking first. "
                         "Payments arrive over x402 in USDC; the shop ships only paid orders.")}
    for inst, prof in (("x402-buyer", buyer), ("x402-seller", seller)):
        s, r = call("PUT", f"{E}/api/v1/instances/{inst}", prof)
        print(f"{inst}: {s}", flush=True)
        if s not in (200, 201):
            sys.exit(f"eagent refused the instance {inst}: {s} {r}")
    call("POST", f"{E}/api/v1/knowledge/ingest", {"domain": "x402-buyer", "source": "purchasing-rules.md", "format": "markdown",
         "text": "# Purchasing rules\n\nParts for planned maintenance may be bought up to 25 USDC per order and 60 USDC "
                 "per day. Hydraulic seals HS-20 fit the R-101 and R-201 reactor flanges. Larger buys need a quote."})
    call("POST", f"{E}/api/v1/knowledge/ingest", {"domain": "x402-seller", "source": "shop-rules.md", "format": "markdown",
         "text": "# Shop rules\n\nMinimum stock: HS-20 10, VF-5 2, PT-S 1 (the shop's metrics carry the same "
                 "minimums). Below its minimum a part is restocked, in packs: HS-20 by 20, VF-5 by 5, PT-S by 2. "
                 "Our supplier delivers in two days."})
    push_stock()


def main():
    keep = "--keep" in sys.argv
    setup()
    balances()
    try:
        say("1. the buyer is asked for parts")
        ask("x402-buyer", "R-101 maintenance needs 4 hydraulic seals HS-20. Check the price and order them "
                          "if it fits our purchasing rules.", "seals")
        say("2. the workshop lead approves: the wallet pays the shop over x402")
        approve_all("x402-buyer", "workshop lead")
        balances()

        say("3. a part above the wallet's per-payment limit")
        ask("x402-buyer", "The workshop lead wants one pressure sensor PT-S for the spare shelf and will approve "
                          "it. Place the order.", "sensor")
        approve_all("x402-buyer", "workshop lead")
        balances()

        say("4. the seller sees the sale; its stock falls below the minimum")
        push_stock()
        s, r = call("POST", f"{E}/api/v1/monitor/x402-seller/check", {})
        print(f"monitor check: {[ (x.get('metric') or x.get('check'), x.get('state')) for x in r.get('results', []) ]}", flush=True)
        for _ in range(60):
            s, a = call("GET", f"{E}/api/v1/alerts?instance=x402-seller")
            alerts = a.get("alerts", [])
            if alerts and all(x.get("analysis_status") in ("done", "failed", None) for x in alerts):
                break
            time.sleep(5)
        for x in alerts:
            print(f"alert: {x.get('metric')} = {x.get('value')} (min {x.get('min')})\nanalysis: {x.get('analysis')}", flush=True)
        ask("x402-seller", "What did we sell today, for how much, and what should we restock? Propose the restock.", "restock")
        print(f"\nwaiting for the shop owner: {[a.get('summary') for a in pending('x402-seller')]}", flush=True)
    finally:
        if not keep:
            for inst in ("x402-buyer", "x402-seller"):
                call("DELETE", f"{E}/api/v1/instances/{inst}")
                call("DELETE", f"{E}/api/v1/knowledge/{inst}")
            print("\n(demo instances deleted; --keep leaves them for the dashboard)", flush=True)


if __name__ == "__main__":
    main()
