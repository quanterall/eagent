# The marketplace, step by step: who does what

An agent buying through its owner's phone (protocol 2.3 §9; market formats v0.2). Everything in the "automatic" rows
happens without anyone stepping in.

**Two tests run the whole flow like this:**
- **`apps/web/test/market_e2e_test.erl`:** against eagent's real messenger endpoint and key process.
- **`apps/web/test/market_full_e2e_test.erl`:** the whole path on one host.
  - **What runs:** a test phone (`tools/peer` `test-phone`, scripted) and a local meeting point (`rv_fake`) talk to
    the real companion binary, over WebRTC with the post-quantum layer, and the companion talks to eagent. The test
    goes from pairing to release.
  - **To run it:** build the binary first with `tools/peer/testdata/build-test-bin.sh`; the test is skipped without
    it.
  - **It catches the companion's mistakes:** with the companion's 3 December bug put back (only `market.sign` passed
    on), it fails at the purchase.

| # | Step | Who | How |
|---|---|---|---|
| 1 | An offer reaches the agent | **the owner** passes it on the phone | then automatic: eagent checks it (the seller's signature, the terms, a relay contract) and keeps it |
| 2 | The agent decides to buy | **automatic**: the agent's model, if its profile lists `market_buy` | within its grant (`market:buy`) and budget (per purchase, categories, per period); signed with the agent's key, sent to the phone |
| 3 | "Let it buy" | **the owner**, on the phone's card (Market → Purchases or My offers) | unless the owner set "Ask me before it buys" to never, or above an amount |
| 4 | The seller accepts | **the seller** | the seller's phone first checks the agent: membership, a fresh operator feed (the owner's phone vouches as witness), `market:buy`, budget |
| 5 | Open the escrow: asked | **automatic**: eagent, on the seller's countersignature | `market.step open` |
| 6 | Open: prepared and signed | **automatic**: the phone has the Ledger prepare it; eagent checks it twice and signs with the agent's chain key | the phone must be in the foreground |
| 7 | Pay: asked | **automatic**: eagent, when the chain says "opened, not paid" | `market.step pay` |
| 8 | Pay: prepared and signed | **automatic**, as 6 | needs the agent's account funded (Market → My agents → "Fund its budget") |
| 9 | Release (or refund, dispute) | **the owner**: `POST /api/v1/instances/{id}/market/decide`; or **the agent**, with `market_decide`, if the owner lists it | a judgement: eagent never takes it alone |
| 10 | Release: prepared and signed | **automatic**, as 6 | in a sale without a relay, both buyer and seller must vote release |
| 11 | Settle | **automatic**: eagent, after the time lock with no dispute (or after a dispute's deadline) | if no one released |

## When a step stops

- **A transaction that doesn't match eagent's record** (another amount, another step, another account): no signature,
  and the reason in eagent's log (`[market] … refused: …`).
- **The chain refuses a step** (e.g. `INSUFFICIENT_BALANCE`): kept on the deal (`last_error`). The owner asks for it
  again with `decide` `pay`, or `open`, after fixing the cause.
- **The phone in the background:** the Ledger's prepared operation waits and expires after 15 minutes. Ask for the step
  again.
- **What happened, and where:**
  - **the phone:** the agent's card, under "What this phone did with its market messages";
  - **the companion's log:** every `market.*` frame;
  - **eagent's log:** `[market]`, every request, signature and refusal.
