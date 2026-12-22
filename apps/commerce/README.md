# commerce: agents buying and selling

Five agent-commerce protocols in Erlang, for eAgent's instances and for the swarm engine (eSE), which uses eAgent as a
library. **Test networks only** until the owner decides otherwise, and **eAgent holds no key**: a buyer's signatures
and payment credentials come from a signer outside it.

| Protocol | Who | What | Module |
|---|---|---|---|
| **x402** v2 | Coinbase | an HTTP request paid with a stablecoin transfer the payer signed (EIP-3009): `402` + `PAYMENT-REQUIRED`, `PAYMENT-SIGNATURE`, `PAYMENT-RESPONSE`; the `exact` scheme, and `upto` (a Permit2 transfer signed for the most, settled for what was used) | `commerce_x402` |
| **MPP** | Stripe, Tempo | HTTP's `Payment` authentication scheme (draft-httpauth-payment-01), `charge` intent; methods `evm` (EIP-3009 bound to the challenge) and `stripe` (a payment token); the `session` intent with `evm` (a payment channel: one deposit, a voucher a request, settled at close) | `commerce_mpp`, `commerce_mpp_session` |
| **AP2** v0.2 | Google | Checkout and Payment Mandates: SD-JWT chains (Delegate SD-JWT) proving a person authorized what the agent buys; constraints; receipts | `commerce_ap2`, `commerce_sdjwt` |
| **ACP** 2026-04-17 | OpenAI, Stripe | checkout sessions over REST, paid with a delegated payment token | `commerce_acp` |
| **UCP** 2026-08-25 | Google | discovery (`/.well-known/ucp`) and checkout sessions over REST, with the AP2 mandates extension | `commerce_ucp` |

## For a seller (eSE's contract)

Each protocol module gives a sales desk what it needs, as `ese_sales:buy/2` takes it:

- **`Mod:offer(Quote)`**: a quote (`#{product, name, price, currency, decimals, qty, total}`) as that protocol's offer:
  - x402: a `PaymentRequired`;
  - MPP: the charge request;
  - AP2: the checkout;
  - ACP and UCP: a line item.
- **`Mod:steps(Credential, Requirements)`** returns `#{check, pay}`:
  - `check` verifies before stock is held;
  - `pay` settles while it is held. Its receipt is the protocol's own (x402's `SettlementResponse`, MPP's `Payment-Receipt`, …).
- **x402's `verify/2` and `settle/2`** return the facilitator's answers as decoded maps. They fit eSE's `ese.x402.facilitator` module slot unchanged.
- **ACP and UCP's `handle(Request, Opts)`** serve their whole REST APIs from request maps (`#{method, path, headers, body}`, header names in lowercase). They complete through a shop: any module with `quote/2`, `reserve/1`, `confirm/2`, `release/1`. `ese_sales` is one as it is; `commerce_shop_simple` is one for eAgent and the tests.
  - **A shop that exports `buy/2`** runs the whole purchase itself (`commerce_shop:buy/3` delegates to it). `ese_sales:buy/2` claims the order atomically, so one order is never paid twice.
  - **A shop without `buy/2`** must refuse a second `reserve` of an order it still holds, as `commerce_shop_simple` does.
  - **A checkout of several lines** (`commerce_shop:buy_lines/3`): every line held, or none and nothing paid; one
    payment for all; each line its own order (`<checkout>-1`, `-2`, ...). A single line still goes through `buy/3`;
    a shop that exports `buy_lines/2` (as eSE's) runs several lines itself, with its admission and early sold-out.

### A shop that is another system's

`commerce_shop_http` is a shop reached over HTTP (`{commerce_shop_http, #{url, token}}`): an ERP or an online shop's
back office whose catalog, prices, stock and orders stay its own. Below its base URL, with a Bearer token, JSON both
ways, amounts as integers in the currency's smallest unit:

| Request | Answer |
|---|---|
| `GET /catalog` | `{"products": [{"sku", "name", "price", "currency", "decimals", "available"}]}` |
| `POST /quote {"sku", "qty"}` | `{"product", "name", "price", "total", "currency", "decimals", "available"}`; 404 unknown |
| `POST /reserve {"order", "product", "qty", "price", "buyer"}` | the hold (`order`, `qty`, `price`, `total`, `currency`, `decimals`), all or none; 409 `sold_out`, `price_changed`, `unknown_product`, `in_progress` |
| `POST /confirm {"order", "receipt"}` | the sale; 409 `no_hold` (released or expired meanwhile) |
| `POST /release {"order"}` | `{}`: the goods back |
| `POST /unknown {"order", "why"}` | optional: paid or not is not known; kept held for a person |

The same order asked again gets the same answer: each order is reserved, confirmed or released once. An eAgent instance
sells from such a shop with `commerce.sell.shop` (README, Selling and buying).

## For a buyer

Each client keeps to its own limit before anything is signed (`max_amount`), and can ask a person or a policy first (`approve`):

- **`commerce_x402:pay/4` and `commerce_mpp:pay/4`:** make the request and pay when the answer is 402.
  - x402 `upto` (`scheme => upto`): the Permit2 transfer is signed for the most (`max_amount` limits it); a seller
    selling `upto` (`commerce_x402:sell/3` with `upto => true`) fills what it has, at least one, and settles that
    much. Its witness names the facilitator that may settle it (`commerce_rails:upto_facilitator/1`).
- **`commerce_x402:transfer/3`:** a transfer the sender starts itself, e.g. a seller's refund.
- **`commerce_mpp_session:open/4`, `next/4`, `close/2`:** an MPP session. The deposit (`deposit`, within
  `max_amount`) is an EIP-3009 transfer into the escrow, its nonce bound to the channel; each request then signs a
  voucher for the cumulative amount; close pays the seller that much and returns the rest. A seller offers it with
  `commerce_mpp:sell/3`'s `sessions => true`.
- **`commerce_acp:buy/3` and `commerce_ucp:buy/3`:** a checkout, its total within the limit, a payment token from the signer scoped to it, then complete.
  - With UCP and AP2, the business's `merchant_authorization` is first checked against the key it publishes.
- **`commerce_ap2:open/3` and `close/4`:** the mandates.

## The signer: keys outside eAgent

`commerce_signer` is a behaviour: `sign_jws/3`, `sign_typed_data/3`, `payment_token/2`. `commerce_signer_http` reaches one over HTTP:

| Request | Answer |
|---|---|
| `POST <url>/jws {"key", "signing_input"}` | `{"signature": base64url r‖s}` (ES256) |
| `POST <url>/typed_data {"account", "typed_data"}` | `{"signature": "0x…"}` (EIP-712, 65 bytes) |
| `POST <url>/payment_token {"provider", "amount", "currency", "merchant", "expires_at", …}` | `{"token", "type"}` |

The signer applies its own limits as well. A signer that makes the whole x402 payload (eSE's `ese_signer`) is used through the `payload_signer` option of `commerce_x402:pay/4`.

## Settlement

The `backend` setting:

- **`local` (default):** `commerce_ledger`, a simulated test network on this node.
  - It checks an EIP-3009 transfer as the token contract would: the signer recovered with real secp256k1 recovery, the time window, the nonce, the balance.
  - It checks an `upto` Permit2 transfer as x402's proxy and Permit2 would: the signature over the most, the payee,
    this ledger as the named facilitator, the deadline, the nonce, never more settled than signed; 0 moves nothing.
  - It issues and captures one-use payment tokens, playing a credential provider or PSP for ACP, UCP, AP2 and MPP's
    `stripe` method, and refunds a capture (`refund_charge/2`).
  - It is the escrow contract of MPP sessions: a channel opened from a deposit bound to it, vouchers checked against
    the channel's signer and deposit, closed once.
- **`{http, Url}`, or `COMMERCE_FACILITATOR_URL`:** an x402 facilitator (`/verify`, `/settle`). It settles x402, and
  MPP's `evm` method as the same EIP-3009 transfer, in real test USDC on Base Sepolia; see
  [docs/commerce-testnet.md](../../docs/commerce-testnet.md). Checked against `https://x402.org/facilitator`: a
  signed transfer is accepted (refused only for an empty balance), a tampered one is refused for its signature.
- **`{module, M}`:** your own `M:verify(Kind, Proof, Req)` and `M:settle(Kind, Proof, Req)`.

`networks` lists the networks money may move on (default: Base Sepolia only); the clients pay on no other.

## Checked against the specifications

`commerce_vectors_test` uses the specifications' own values:

- Keccak-256;
- an Ethereum key's address, and EIP-3009 signers recovered;
- EIP-712's own example (nested structs), for any typed data (`commerce_eip712:digest/1`);
- MPP's three HMAC challenge-binding vectors;
- AP2's encoded Checkout Mandate chain: its digests, `sd_hash`, `checkout_hash`, and its real ES256 signature;
- AP2's line-item examples.

`commerce_protocols_test` runs every protocol buyer-to-seller over HTTP, including the refusals:

- a replayed transfer;
- a tampered challenge;
- a token over its allowance;
- an unknown or broken constraint;
- a key nobody endorsed;
- the buyer's own limit.

## Not yet

- **Real money:** only test networks; a mainnet network in the settings is dropped. Card-style tokens (ACP, UCP, MPP
  `stripe`) stay on the simulated ledger: Stripe's test mode would need your Stripe keys.
- **x402:** `exact` and `upto` on EVM. Not batch settlement, auth-capture, or Solana. `upto` needs the buyer's
  one-time Permit2 approval of the token on a real chain (not done here: the buyer's wallet does it).
- **MPP:** `charge` with `evm` (authorization) and `stripe`; `session` with `evm` on the local ledger only (a real
  chain needs an escrow contract and a key paying its gas; eAgent holds none), opened by `authorization`, without
  topUp or a forced close. Subscriptions are defined only for tempo, solana and stripe: not here, nor the other
  methods.
- **AP2:**
  - no transport binding of its own; the mandates ride on UCP here;
  - `payment.budget` and `payment.agent_recurrence` need a credential provider's history, so they fail as `unresolved_constraint`.
- **ACP and UCP:**
  - no fulfillment or discounts;
  - not ACP's order webhooks, nor UCP's order capability, identity linking or signed webhooks.
