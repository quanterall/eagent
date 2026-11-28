# eagent buying and selling goods over x402

Two eagent instances trade spare parts for USDC with the
[x402](https://docs.x402.org) payment protocol (version 2): one buys, the
other runs the shop. Everything runs on this host: the payment network is
simulated, and no real money is used.

```
            eagent                                  x402-demo (container, network eagent-x402)
 ┌──────────────────────────┐   device_api    ┌──────────────────────────────────────────────┐
 │ x402-buyer               │ ──────────────▶ │ :8403 wallet proxy (buyer's key, limits)     │
 │  purchasing agent        │                 │        │ 402 → sign EIP-3009 → retry          │
 │  writes wait for the     │                 │        ▼                                      │
 │  workshop lead           │                 │ :8401 shop ── /verify, /settle ──▶ :8402      │
 │                          │   device_api    │        ▲                       facilitator    │
 │ x402-seller              │ ──────────────▶ │  /admin (sales, stock,         (simulated     │
 │  shop's agent, stock     │                 │   restock, price)               USDC ledger)  │
 │  metrics + monitor       │                 └──────────────────────────────────────────────┘
 └──────────────────────────┘
```

## What happens

1. **The buyer is asked for parts.** The model reads the catalog through
   its API and checks the purchasing rules in its documentation. It then
   calls `POST /orders`.
2. **eagent holds the order.** It's a write, and the instance has an owner,
   so eagent queues it as an approval. Nothing is paid yet.
3. **The workshop lead approves**, on the dashboard or through
   `POST /api/v1/approvals/:id/approve`. eagent then makes the call to the
   wallet proxy, and payment follows the x402 steps:
   - the shop answers **402** with `PAYMENT-REQUIRED`: amount, USDC on
     `eip155:84532`, the payee;
   - the wallet checks its limits and signs an EIP-3009
     `TransferWithAuthorization` (EIP-712);
   - it sends the request again with `PAYMENT-SIGNATURE`;
   - the shop has the facilitator verify and settle the payment, then
     answers **201** with the order and a `PAYMENT-RESPONSE` receipt.
4. **The wallet's limits hold, whatever was approved.** A 38 USDC sensor
   is above the 25 USDC per-payment limit. The wallet refuses it even
   after a person approved the order.
5. **The seller reacts.** It sees the sale, and its stock metric falls
   below the minimum. eagent's monitor raises an alert and the seller's
   model analyses it. The seller then proposes a restock, which waits for
   the shop owner.

## Safeguards

The safeguards don't depend on what the model does:

- **eagent never holds a key.** The model sees prices, receipts and
  refusals, and only the wallet proxy can sign.
- **Every purchase needs a person.** An order is an API write, so it waits
  for the instance owner's approval (`approval.writes`). A learned
  procedure never replays a write without the model (`fast_path_writes`
  is false by default).
- **The wallet's own limits:**
  - per payment (`X402_MAX_PER_PAYMENT`, 25 USDC);
  - per day (`X402_MAX_PER_DAY`, 60 USDC);
  - only the known payee, network and token.
- **The facilitator's checks:**
  - the signature;
  - the exact amount and the payee;
  - the validity window;
  - nonce reuse, so a replayed signature is refused;
  - the balance.

  Tested: a replayed, a tampered and a misdirected signature are each
  refused.

## Run it

```
bash docs/examples/x402/up.sh                    # build and start x402-demo; eagent joins its network
EAGENT_TOKEN_FILE=<file with eagent's operator token> \
  bash docs/examples/x402/up.sh demo [--keep]     # the story above (5-10 min of model time)
bash docs/examples/x402/up.sh down               # stop, remove the network
```

The demo creates the instances `x402-buyer` and `x402-seller` and deletes
them at the end. With `--keep` they stay, so you can look at their
approvals, alerts and history on the dashboard. The token is passed on
stdin and is never written into a container.

| File | What it is |
|---|---|
| `x402_demo.py` | shop (:8401), facilitator (:8402) and buyer's wallet proxy (:8403); standard library plus `eth-account` |
| `run_demo.py` | the story, driving eagent's API (standard library) |
| `Dockerfile`, `up.sh` | the container (read-only, no capabilities, no published ports) and its start/stop |

## Towards real money

The payments are real x402 v2 "exact" payments: real EIP-712 signatures,
real headers, real facilitator API. Only the ledger is simulated, and the
transaction hashes are made up. A testnet run would need four changes:

- `FACILITATOR_URL` pointing at a real facilitator;
- a funded Base Sepolia key in place of `Account.create()`;
- the shop's payee set to your own address;
- an exception in eagent's local-only outbound policy for the facilitator,
  or the shop running outside it.

Keep the wallet proxy as the only holder of the key.

Each payment runs as its own approval, as above. Repeat orders could later
reuse a learned procedure for the catalog reads, but every payment still
waits for a person.
