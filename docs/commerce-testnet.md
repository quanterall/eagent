# Selling and buying on a test network: Base Sepolia

eAgent's instances can be paid in real test USDC on Base Sepolia, instead of its simulated ledger. Settlement goes
through an x402 facilitator: `https://x402.org/facilitator`, which needs no key and pays the gas. Two kinds of payment
settle there: x402, and MPP's `evm` method (its credential is the same EIP-3009 transfer).

Card-style tokens stay on the simulated ledger: ACP, UCP and MPP's `stripe` method. Stripe's test mode would need your
Stripe keys.

**It is test money only.** eAgent settles on known test networks and nothing else: a mainnet network in the settings
is dropped, with a warning. eAgent holds no key; the buyer's test key is in `eagent-signer`, a separate program.

## 1. Check, with no money

```sh
rebar3 compile
tools/commerce/x402-live check
```

It lists what the facilitator settles, signs a transfer with a throwaway key, and has the facilitator verify it. The
expected answer is `invalid_exact_evm_insufficient_balance`. That means the USDC contract accepted the signature and
refused only because the key has no balance. A signature or format problem shows as `invalid_exact_evm_signature`
instead.

## 2. A test key, funded

```sh
tools/commerce/x402-live new-key ~/.config/eagent/testnet.key     # prints its address; the file is mode 600
```

Get test USDC for that address on Base Sepolia at <https://faucet.circle.com>. No test ETH is needed: the facilitator
pays the gas. Then try one real transfer, to any address:

```sh
tools/commerce/x402-live pay --key ~/.config/eagent/testnet.key --pay-to 0x<an address> --amount 10000   # 0.01 USDC
```

It prints the transaction's link on <https://sepolia.basescan.org>.

## 3. An instance that sells

Start eAgent with the facilitator:

```sh
COMMERCE_FACILITATOR_URL=https://x402.org/facilitator ./run.sh
```

The seller's profile names where its money goes (`pay_to`). Receiving needs no key: any address you control will do.

```json
"commerce": {"sell": {"catalog": [{"sku": "gasket", "name": "Gasket G-12", "price": 25, "currency": "USD", "decimals": 2, "stock": 10}],
                      "protocols": ["x402", "mpp"], "pay_to": "0x<the seller's address>"}}
```

A price in USD cents is paid as USDC at par, in its six decimals: 0.25 USD is 250000 units.

## 4. An instance that buys

Run the signer, with the funded key and its own limits. They apply whatever eAgent asks:

```sh
SIGNER_TOKEN=<a long random string> tools/commerce/eagent-signer --key ~/.config/eagent/testnet.key \
    --max-per-payment 1000000 --max-per-day 5000000 --payee 0x<the seller's address> --token-env SIGNER_TOKEN
```

The buyer's profile has an owner, and lists the seller and its own limits (in `usdc` units here):

```json
"owner": {"name": "Maintenance lead"},
"commerce": {"buy": {"signer": {"url": "http://127.0.0.1:8403", "token_env": "SIGNER_TOKEN"},
                     "account": "0x<the signer's address>",
                     "sellers": [{"name": "parts", "url": "http://127.0.0.1:8080/commerce/<seller id>/x402", "protocol": "x402"}],
                     "limits": {"usdc": {"per_purchase": 1000000, "per_day": 5000000}}}}
```

eAgent's own environment needs `SIGNER_TOKEN` too, so it can send the token.

The instance buys with `commerce_buy`, and the owner approves with `/approve <id>`. The purchase's receipt, in
`/commerce purchases`, carries the transaction hash.

## AVERa on the Averato test city

AVERa is the Averato Agent Ring's currency on the Averato Ledger, counted in millionths. It is paid over x402 like
USDC, with the Averato gateway as the facilitator (their proposal of 17 December 2026; the test city only). eAgent and
`eagent-signer` never sign a chain transaction they cannot read: the agent signs an **authorization**, the gateway
checks it against the chain (the agent registered, within its principal's ceiling) and settles the transfer.

- **What is signed:** `"averato-x402-v1:"` followed by the JCS (RFC 8785) of
  `{"from", "to", "amount", "asset", "network", "reference", "validBefore", "nonce"}`, all strings, exactly as the
  Averato contract builds it (`AgentToken.transfer_with_authorization`); its SHA-256 is signed with ed25519. The
  contract's rules apply before anything is signed: no field holds `"`, `\` or a control character, the reference is
  at most 512 bytes, the nonce 64 lowercase hex characters, the amount decimal without leading zeros. Accounts are
  æternity's (`ak_`). The worked example, with RFC 8032's test key, is
  written by `AVERA_X402_VECTOR=<file> rebar3 eunit --module=commerce_avera_test`.
- **Its facilitator:** an Averato network has its own facilitator and no other, never the local ledger:
  `{commerce, [{facilitators, #{<<"averato:test-city">> => <<"https://<the gateway>/x402">>}}]}`. Without it, a
  payment there is refused (`no_facilitator_for_network`).
- **Selling:** the seller's profile names the network, and prices in AVERa. A USD price is never asked as AVERa.
  ```json
  "commerce": {"sell": {"catalog": [{"sku": "kwh", "name": "1 kWh", "price": 250, "currency": "AVERa", "decimals": 2, "stock": 100}],
                        "protocols": ["x402"], "pay_to": "ak_<the seller's account>",
                        "x402": {"network": "averato:test-city"}}}
  ```
- **Buying:** the signer holds an ed25519 key for AVERa beside its EVM key, with its own limits, in millionths:
  ```sh
  tools/commerce/eagent-signer new-avera-key ~/.config/eagent/avera.key       # prints its ak_ account
  tools/commerce/eagent-signer --key ~/.config/eagent/testnet.key --avera-key ~/.config/eagent/avera.key \
      --avera-max-per-payment 50000000 --avera-max-per-day 200000000 --payee ak_<the seller's account>
  ```
  It refuses another account, another network than the test city, another asset than AVERa, and anything above its
  limits, saying which. The buyer's profile gives its `ak_` account as `account`. `COMMERCE_NETWORKS` (or the
  commerce `networks` setting) must include `averato:test-city`.

## Refunds

A seller gives money back from its `pay_to` address, so it needs that address's key, in a signer of its own (an
`eagent-signer` with the seller's key, its own token and limits):

```json
"sell": {..., "pay_to": "0x<the seller's address>", "refund_signer": {"url": "http://127.0.0.1:8404", "token_env": "REFUND_SIGNER_TOKEN"}}
```

A person refunds a sale on the Commerce page (Sales, Refund…) or with
`POST /api/v1/instances/<seller>/commerce/refunds/<order> {"reason": "…", "amount"?: <cents>, "restock"?: <units>}`.
The transfer goes to the address that paid, settled by the facilitator, which pays the gas. Without a refund signer,
send it yourself and record it: `{"reason": "…", "transaction": "0x…"}`.

## x402 batch-settlement

`eagent-signer` also signs for x402's batch-settlement scheme, at the x402BatchSettlement contract
(`0x4020074e9dF2ce1deE5A9C1b5c3f541D02a10003`), on a test network only. commerce-swarm-eagents (eSE's commerce) uses
this from both sides, and its `tools/x402-testnet-batch` runs a channel on Base Sepolia through these signers.
- **As a buyer:** its deposit into a channel is an EIP-3009 `ReceiveWithAuthorization` to the deposit collector
  (`0x4020806089470a89826cB9fB1f4059150b550004`), signed as a transfer, within the per-payment and daily limits. With
  `--payee`, list the collector. Each payment after it is a `Voucher`: a cumulative ceiling on one of its own
  channels, which moves only what it deposited.
- **As a seller's receiver authorizer:** a `ClaimBatch` (the channels' vouchers claimed, each for its channel's own
  receiver) moves none of its money. A `Refund` gives a buyer back escrow the seller could still claim, so its amount
  counts against the per-payment and daily limits, as a transfer's does.

Refused, as always: another account, a network that is not a test network, and, here, any contract other than
x402BatchSettlement.

## What keeps it safe

| | |
|---|---|
| **Test networks only** | eAgent drops anything else; `eagent-signer` signs only the test USDC on a test network. |
| **No key in eAgent** | The key is in `eagent-signer`'s file (mode 600), on 127.0.0.1, behind a token. |
| **Limits twice** | eAgent's (per purchase, per day, per currency, the owner's approval), then the signer's (per payment, per day, payees). |
| **The facilitator sees the payment only** | Payer, payee, amount, asset. No prompts and no documents. It is reached because you set `COMMERCE_FACILITATOR_URL`, even in local-only mode. |

## When a payment's answer is lost

A settlement whose answer never comes back (a timeout, a server error) may have gone through. eAgent never treats it
as a failure, because the buyer could then pay again. It also never retries it to find out. A second try refused for
"no funds" or "too late" proves nothing: the first try may be what used them up.

- **The seller** keeps the stock held. It answers `504 payment_outcome_unknown`, with no new 402 or challenge. An
  ACP or UCP checkout moves to `complete_in_progress`, so it can't be completed again.
- **The buyer** marks the purchase `outcome_unknown`. It keeps counting toward the day's limit, and it shows on the
  timeline and in `/commerce purchases`.
- **A person decides from the chain:** look the payer up on <https://sepolia.basescan.org>. Both sides list what waits
  for a decision (`/commerce` in the prompt, and `GET /api/v1/instances/:id/commerce`, under `unknown`). Then:

```sh
# the seller: the order was paid (the sale is recorded), or not (its stock is let go)
curl -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
     $EAGENT/api/v1/instances/<seller>/commerce/orders/<order> -d '{"outcome": "paid", "note": "0x… on basescan"}'
# the buyer: the purchase was paid, or failed (it then no longer counts toward the day's limit)
curl -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
     $EAGENT/api/v1/instances/<buyer>/commerce/purchases/<purchase> -d '{"outcome": "not_paid"}'
```

An order awaiting a decision stays held across a restart, and its order id is not taken again.
