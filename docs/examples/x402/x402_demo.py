#!/usr/bin/env python3
"""x402 demo services for eagent: a shop that sells goods for USDC over x402
(v2), a local facilitator with a simulated ledger, and the buyer's wallet
proxy. One process, three ports:

  :8401  shop         GET  /catalog, /catalog/<sku>           free
                      POST /orders {"sku", "qty"}             x402: 402 + PAYMENT-REQUIRED,
                                                              then PAYMENT-SIGNATURE -> 201 + PAYMENT-RESPONSE
                      GET  /admin/stock, /admin/sales         the seller's view
                      POST /admin/price {"sku", "price"}      the seller changes a price
                      POST /admin/restock {"sku", "qty"}      goods arrive
  :8402  facilitator  GET  /supported, /balances
                      POST /verify, /settle                   x402 facilitator API
  :8403  wallet       ANY  /<path>                            the buyer's proxy to the shop: pays a 402
                                                              within its limits, signs with a key eagent
                                                              never sees
                      GET  /wallet                            address, balance, spent today, limits

Payments are x402 v2, scheme "exact" on network eip155:84532 (Base Sepolia)
in USDC: an EIP-3009 TransferWithAuthorization signed with EIP-712, exactly
as on chain. The facilitator checks the signature, the amount, the payee,
the validity window and the nonce, then moves the amount in its own ledger
(no chain, no real money; the transaction hash is made up). Pointing the
shop at a real facilitator and funding a real testnet key is the only
change for a testnet run.

The buyer's key, the seller's address and the ledger live in this process
only. Limits (env): X402_MAX_PER_PAYMENT (USDC, default 25),
X402_MAX_PER_DAY (60), X402_BUYER_START (100).
"""
import base64
import json
import os
import secrets
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from eth_account import Account
from eth_account.messages import encode_typed_data

NETWORK = "eip155:84532"                                   # Base Sepolia (CAIP-2)
CHAIN_ID = 84532
USDC = "0x036CbD53842c5426634e7929541eC2318f3dCF7e"        # USDC on Base Sepolia
DECIMALS = 6
SHOP_URL = os.environ.get("X402_SHOP_URL", "http://127.0.0.1:8401")
FACILITATOR_URL = os.environ.get("X402_FACILITATOR_URL", "http://127.0.0.1:8402")
MAX_PER_PAYMENT = float(os.environ.get("X402_MAX_PER_PAYMENT", "25"))
MAX_PER_DAY = float(os.environ.get("X402_MAX_PER_DAY", "60"))

BUYER = Account.create()
SELLER = Account.create()
LEDGER_LOCK = threading.Lock()     # the facilitator's ledger
STOCK_LOCK = threading.Lock()      # the shop's stock and orders
WALLET_LOCK = threading.Lock()     # the wallet's spending


def atomic(usdc):
    return int(round(usdc * 10 ** DECIMALS))


def usdc(units):
    return units / 10 ** DECIMALS


def b64(obj):
    return base64.b64encode(json.dumps(obj, separators=(",", ":")).encode()).decode()


def unb64(text):
    return json.loads(base64.b64decode(text))


TYPES = {"TransferWithAuthorization": [
    {"name": "from", "type": "address"}, {"name": "to", "type": "address"},
    {"name": "value", "type": "uint256"}, {"name": "validAfter", "type": "uint256"},
    {"name": "validBefore", "type": "uint256"}, {"name": "nonce", "type": "bytes32"}]}


def domain(req):
    extra = req.get("extra") or {}
    return {"name": extra.get("name", "USDC"), "version": extra.get("version", "2"),
            "chainId": CHAIN_ID, "verifyingContract": req["asset"]}


def typed(auth):
    return {"from": auth["from"], "to": auth["to"], "value": int(auth["value"]),
            "validAfter": int(auth["validAfter"]), "validBefore": int(auth["validBefore"]),
            "nonce": bytes.fromhex(auth["nonce"][2:])}


# -- the facilitator: a simulated USDC ledger ------------------------------------------------

LEDGER = {BUYER.address: atomic(float(os.environ.get("X402_BUYER_START", "100"))), SELLER.address: 0}
USED_NONCES = set()


def check(payload, req):
    """None when the payment pays req; else the reason (x402 invalidReason)."""
    try:
        if payload.get("x402Version") != 2:
            return "invalid_x402_version"
        acc = payload.get("accepted") or {}
        if (acc.get("scheme"), acc.get("network")) != ("exact", NETWORK) or req.get("network") != NETWORK:
            return "invalid_network"
        auth = payload["payload"]["authorization"]
        if auth["to"].lower() != req["payTo"].lower():
            return "invalid_exact_evm_payload_recipient_mismatch"
        if int(auth["value"]) != int(req["amount"]) or acc.get("amount") != req["amount"]:
            return "invalid_exact_evm_payload_authorization_value"
        if acc.get("asset", "").lower() != req["asset"].lower():
            return "invalid_payload"
        now = int(time.time())
        if not int(auth["validAfter"]) <= now < int(auth["validBefore"]):
            return "invalid_exact_evm_payload_authorization_valid_before"
        signer = Account.recover_message(encode_typed_data(domain(req), TYPES, typed(auth)),
                                         signature=payload["payload"]["signature"])
        if signer.lower() != auth["from"].lower():
            return "invalid_exact_evm_payload_signature"
        if auth["nonce"] in USED_NONCES:
            return "invalid_exact_evm_payload_authorization_nonce_used"
        if LEDGER.get(signer, 0) < int(auth["value"]):
            return "insufficient_funds"
        return None
    except (KeyError, ValueError, TypeError) as e:
        return f"invalid_payload: {e}"


class Facilitator(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/supported":
            return reply(self, 200, {"kinds": [{"x402Version": 2, "scheme": "exact", "network": NETWORK}]})
        if self.path == "/balances":
            return reply(self, 200, {a: usdc(v) for a, v in LEDGER.items()})
        reply(self, 404, {"error": "not found"})

    def do_POST(self):
        body = read(self)
        payload, req = body.get("paymentPayload", {}), body.get("paymentRequirements", {})
        payer = ((payload.get("payload") or {}).get("authorization") or {}).get("from", "")
        with LEDGER_LOCK:
            why = check(payload, req)
            if self.path == "/verify":
                return reply(self, 200, {"isValid": why is None, "payer": payer}
                             | ({"invalidReason": why} if why else {}))
            if self.path == "/settle":
                if why:
                    return reply(self, 200, {"success": False, "errorReason": why, "payer": payer,
                                             "transaction": "", "network": NETWORK})
                auth = payload["payload"]["authorization"]
                USED_NONCES.add(auth["nonce"])
                LEDGER[auth["from"]] -= int(auth["value"])
                LEDGER[auth["to"]] = LEDGER.get(auth["to"], 0) + int(auth["value"])
                return reply(self, 200, {"success": True, "payer": payer, "network": NETWORK,
                                         "transaction": "0x" + secrets.token_hex(32)})
        reply(self, 404, {"error": "not found"})

    def log_message(self, *a):
        pass


# -- the shop ------------------------------------------------------------------------------

CATALOG = {
    "HS-20": {"name": "Hydraulic seal HS-20", "price": 4.50, "stock": 12},
    "VF-5": {"name": "Valve filter VF-5", "price": 12.00, "stock": 6},
    "PT-S": {"name": "Pressure sensor PT-S (0-10 bar)", "price": 38.00, "stock": 3},
}
ORDERS = []


def facilitator(path, payload, req):
    data = json.dumps({"x402Version": 2, "paymentPayload": payload, "paymentRequirements": req}).encode()
    r = urllib.request.Request(FACILITATOR_URL + path, data=data, headers={"content-type": "application/json"})
    with urllib.request.urlopen(r, timeout=30) as resp:
        return json.loads(resp.read())


class Shop(BaseHTTPRequestHandler):
    def do_GET(self):
        p = self.path.split("?")[0].rstrip("/")
        if p == "/catalog":
            return reply(self, 200, {"currency": "USDC", "network": NETWORK, "items": [
                {"sku": s, "name": i["name"], "price": i["price"], "in_stock": i["stock"]} for s, i in CATALOG.items()]})
        if p.startswith("/catalog/") and p[9:] in CATALOG:
            i = CATALOG[p[9:]]
            return reply(self, 200, {"sku": p[9:], "name": i["name"], "price": i["price"], "in_stock": i["stock"]})
        if p == "/admin/stock":
            return reply(self, 200, {s: i["stock"] for s, i in CATALOG.items()})
        if p == "/admin/sales":
            return reply(self, 200, {"orders": ORDERS, "revenue_usdc": round(sum(o["total"] for o in ORDERS), 2),
                                     "payee": SELLER.address})
        reply(self, 404, {"error": "not found"})

    def do_POST(self):
        p, body = self.path.split("?")[0].rstrip("/"), read(self)
        if p == "/orders":
            return self.order(body)
        if p == "/admin/price" and body.get("sku") in CATALOG and isinstance(body.get("price"), (int, float)) and body["price"] > 0:
            CATALOG[body["sku"]]["price"] = round(float(body["price"]), 2)
            return reply(self, 200, {"sku": body["sku"], "price": CATALOG[body["sku"]]["price"]})
        if p == "/admin/restock" and body.get("sku") in CATALOG and isinstance(body.get("qty"), int) and body["qty"] > 0:
            CATALOG[body["sku"]]["stock"] += body["qty"]
            return reply(self, 200, {"sku": body["sku"], "in_stock": CATALOG[body["sku"]]["stock"]})
        reply(self, 400, {"error": "unknown request"})

    def order(self, body):
        sku, qty = body.get("sku"), body.get("qty")
        if sku not in CATALOG or not isinstance(qty, int) or qty < 1:
            return reply(self, 400, {"error": "order needs a known sku and a whole qty >= 1"})
        item = CATALOG[sku]
        if item["stock"] < qty:
            return reply(self, 409, {"error": f"only {item['stock']} {sku} in stock"})
        total = round(item["price"] * qty, 2)
        resource = {"url": f"{SHOP_URL}/orders", "description": f"{qty} x {item['name']}",
                    "mimeType": "application/json"}
        req = {"scheme": "exact", "network": NETWORK, "amount": str(atomic(total)), "asset": USDC,
               "payTo": SELLER.address, "maxTimeoutSeconds": 120, "extra": {"name": "USDC", "version": "2"}}
        sig = self.headers.get("PAYMENT-SIGNATURE")
        if not sig:
            required = {"x402Version": 2, "error": "PAYMENT-SIGNATURE header is required",
                        "resource": resource, "accepts": [req], "extensions": {}}
            return reply(self, 402, required, {"PAYMENT-REQUIRED": b64(required)})
        try:
            payload = unb64(sig)
        except ValueError:
            return reply(self, 400, {"error": "PAYMENT-SIGNATURE is not base64 JSON"})
        v = facilitator("/verify", payload, req)
        if not v.get("isValid"):
            required = {"x402Version": 2, "error": v.get("invalidReason", "invalid payment"),
                        "resource": resource, "accepts": [req], "extensions": {}}
            return reply(self, 402, required, {"PAYMENT-REQUIRED": b64(required)})
        with STOCK_LOCK:                             # stock may have gone meanwhile
            if item["stock"] < qty:
                return reply(self, 409, {"error": f"only {item['stock']} {sku} in stock"})
            s = facilitator("/settle", payload, req)
            if not s.get("success"):
                return reply(self, 402, {"x402Version": 2, "error": s.get("errorReason"),
                                         "resource": resource, "accepts": [req], "extensions": {}})
            item["stock"] -= qty
            order = {"order_id": f"ord-{len(ORDERS) + 1:04d}", "sku": sku, "qty": qty, "total": total,
                     "currency": "USDC", "payer": s["payer"], "transaction": s["transaction"],
                     "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
            ORDERS.append(order)
        reply(self, 201, order, {"PAYMENT-RESPONSE": b64({"success": True, "transaction": s["transaction"],
                                                          "network": NETWORK, "payer": s["payer"]})})

    def log_message(self, *a):
        pass


# -- the buyer's wallet proxy ----------------------------------------------------------------

SPENT = {}          # date -> USDC paid that day


def sign(req, resource):
    now = int(time.time())
    auth = {"from": BUYER.address, "to": req["payTo"], "value": req["amount"],
            "validAfter": str(now - 5), "validBefore": str(now + int(req.get("maxTimeoutSeconds", 60))),
            "nonce": "0x" + secrets.token_hex(32)}
    signed = Account.sign_typed_data(BUYER.key, domain(req), TYPES, typed(auth))
    return {"x402Version": 2, "resource": resource, "accepted": req,
            "payload": {"signature": "0x" + signed.signature.hex().removeprefix("0x"), "authorization": auth},
            "extensions": {}}


def refuse(req):
    """None when the wallet may pay req; else why not."""
    if (req.get("scheme"), req.get("network"), req.get("asset", "").lower()) != ("exact", NETWORK, USDC.lower()):
        return "the shop asks for another scheme, network or token than this wallet pays with"
    if req.get("payTo", "").lower() != SELLER.address.lower():
        return "the payee is not the known shop"
    amount = usdc(int(req["amount"]))
    if amount > MAX_PER_PAYMENT:
        return f"{amount:.2f} USDC is above this wallet's limit of {MAX_PER_PAYMENT:.2f} USDC per payment"
    today = SPENT.get(time.strftime("%Y-%m-%d"), 0.0)
    if today + amount > MAX_PER_DAY:
        return (f"{amount:.2f} USDC would exceed today's limit of {MAX_PER_DAY:.2f} USDC "
                f"({today:.2f} USDC already paid today)")
    return None


def forward(method, path, body, headers):
    r = urllib.request.Request(SHOP_URL + path, data=body if method != "GET" else None, method=method,
                               headers={"content-type": "application/json"} | headers)
    try:
        with urllib.request.urlopen(r, timeout=60) as resp:
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers), e.read()


class Wallet(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.rstrip("/") == "/wallet":
            return reply(self, 200, {"address": BUYER.address, "balance_usdc": usdc(LEDGER.get(BUYER.address, 0)),
                                     "spent_today_usdc": round(SPENT.get(time.strftime("%Y-%m-%d"), 0.0), 2),
                                     "max_per_payment_usdc": MAX_PER_PAYMENT, "max_per_day_usdc": MAX_PER_DAY,
                                     "network": NETWORK})
        self.proxy("GET")

    def do_POST(self):
        self.proxy("POST")

    def proxy(self, method):
        body = self.rfile.read(int(self.headers.get("content-length") or 0)) if method == "POST" else None
        status, headers, raw = forward(method, self.path, body, {})
        if status != 402:
            return self.relay(status, raw)
        required = unb64(headers.get("PAYMENT-REQUIRED") or headers.get("payment-required"))
        req = next((a for a in required.get("accepts", []) if a.get("scheme") == "exact" and a.get("network") == NETWORK), None)
        if req is None:
            return reply(self, 402, {"status": "payment_refused", "reason": "no payment option this wallet supports",
                                     "shop": required})
        why = refuse(req)
        if why:
            return reply(self, 402, {"status": "payment_refused", "reason": why,
                                     "amount_usdc": usdc(int(req["amount"])), "for": required["resource"]["description"]})
        with WALLET_LOCK:                            # one payment at a time: limits hold
            why = refuse(req)
            if why:
                return reply(self, 402, {"status": "payment_refused", "reason": why,
                                         "amount_usdc": usdc(int(req["amount"])), "for": required["resource"]["description"]})
            status, headers, raw = forward(method, self.path, body, {"PAYMENT-SIGNATURE": b64(sign(req, required["resource"]))})
            if status in (200, 201):
                day = time.strftime("%Y-%m-%d")
                SPENT[day] = SPENT.get(day, 0.0) + usdc(int(req["amount"]))
        receipt = headers.get("PAYMENT-RESPONSE") or headers.get("payment-response")
        try:
            shop = json.loads(raw)
        except ValueError:
            shop = raw.decode(errors="replace")
        reply(self, status, {"paid_usdc": usdc(int(req["amount"])) if receipt else 0,
                             "payment": unb64(receipt) if receipt else None, "shop": shop})

    def relay(self, status, raw):
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *a):
        pass


# -- shared ----------------------------------------------------------------------------------

def read(h):
    raw = h.rfile.read(int(h.headers.get("content-length") or 0))
    try:
        return json.loads(raw) if raw else {}
    except ValueError:
        return {}


def reply(h, status, obj, headers=None):
    data = json.dumps(obj).encode()
    h.send_response(status)
    h.send_header("content-type", "application/json")
    for k, v in (headers or {}).items():
        h.send_header(k, v)
    h.send_header("content-length", str(len(data)))
    h.end_headers()
    h.wfile.write(data)


def main():
    servers = [ThreadingHTTPServer(("0.0.0.0", port), cls)
               for port, cls in ((8401, Shop), (8402, Facilitator), (8403, Wallet))]
    for s in servers[1:]:
        threading.Thread(target=s.serve_forever, daemon=True).start()
    print(f"x402 demo: shop :8401, facilitator :8402, wallet :8403; buyer {BUYER.address} "
          f"({usdc(LEDGER[BUYER.address]):.2f} USDC), seller {SELLER.address}", flush=True)
    servers[0].serve_forever()


if __name__ == "__main__":
    main()
