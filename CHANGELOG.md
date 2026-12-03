# Changelog

## 0.3.1 (2026-12-03)

- **The sandbox:** Erlang and Elixir code runs no longer abort at random within their memory limit. The C library
  reserved 64 MB of address space for each thread allocating at once; a run now uses one pool
  (`MALLOC_ARENA_MAX=1`).

## 0.3.0 (2026-12-03)

- **The Averato Messenger, version 2.2 and 2.3** (the companion `eagent-peer`):
  - **a post-quantum layer** on the phone's channel: ML-KEM-768 and AES-256-GCM, from Go's standard library;
  - **signed proposals and decisions**, decided only by the grant's approvers;
  - **group scopes:** a read-only agent answers nothing;
  - every market frame passed on, and none dropped silently.
- **The agent network** (formats with the Averato team), in the code:
  - **membership bundles:** an operator's grant, Charter acceptance, attestation and revocation feeds;
  - **published profiles** for agent indexes;
  - **agent to agent** (A2A 1.0) between members: session keys, signed requests, receipts, a cycle and depth check;
  - **revocation feeds** with freshness by independent witnesses.

  **It needs the hybrid-signature component `averato_pq`, which is not in this repository.** Without it, eagent runs
  as before (`EAGENT_PQ` unset), the agent network is off, and its tests skip.
- **The marketplace:** an agent buys and sells through its owner's phone.
  - **The checks:** offers checked, purchases within the grant's budget, the seller's countersignature.
  - **The escrow:** followed on chain. eagent takes only the steps the rules decide; release, refund and dispute are
    the owner's.
  - **Each transaction is decoded and checked before its agent signs it** (`eagent_aechain`).
  - **Who does what, step by step:** [docs/market-flow.md](docs/market-flow.md). The same component is needed as for
    the agent network.
- **Upkeep:** the owner is told before a grant, a revocation feed or a witness delegation runs out.
- **Tools:**
  - **the operator's** (`tools/operator/operator.sh`): grants, Charter acceptance, the revocation feed, its witness,
    publishing;
  - **the market's pins** (`tools/market/pins.sh`);
  - **index publishing** (`tools/index/publish.sh`);
  - **agent tools:** `call_agent` (only agents the owner lists), `market_offers`, `market_buy`, `market_sell`,
    `market_deals`, `market_decide`.
- **Tests end to end:** a purchase through eagent's messenger endpoint; with a test phone, a local meeting point and
  the real companion. They run where the component is present.
- **The Charter** that federation members accept (`charter/`, Apache-2.0): version 1, its release and how to verify
  it.
- **The roadmap:** [docs/ROADMAP.md](docs/ROADMAP.md). Reasoning, then coding, come first.
- **Fixes:**
  - a follow-up judges by the latest readings;
  - `calculate` can be turned off per instance;
  - the learn project line.

## 0.2.0 (2026-11-29)

- **The Averato Messenger:** chat with an instance from your phone; its alerts and approval requests come as messages.
  - **On your own computer, with no public address:** pair with the code the messenger shows (On my computer); the
    companion `eagent-peer` (tools/peer, Go) carries the chat over a direct, encrypted WebRTC connection.
  - **On a server:** the messenger's HTTPS agent API, with keys per person, shown once and revocable.
- **One-command install** on a Linux computer: `install.sh` builds eagent and the companion in Docker, starts them with
  a small local model, and pairs a first assistant with your phone.
- **Learning in a cluster:** the learning status and learn cycles cover every node.
- **Learned procedures:** retired when the answer they were learned from is marked wrong; routine answers give the
  current values.
- **Metrics:** the snapshot is written in the background, so readings are never held up by it.
- **Examples:** a learned procedure answering without the model; a neural network in Erlang written by eagent's
  coding agent, card by card, which learns XOR.

## 0.1.0 (2026-11-28, the first public release)

- **Owner agents** for devices and software components: documentation, metrics, monitoring with alerts and
  analyses, maintenance and improvement proposals behind an owner's approval, owners asking each other, learned
  procedures that answer routine requests without a model.
- **A coding agent** on a local model: coding tools (`code_mcp`, with Erlang-specific tools), a sandbox for code
  runs, and Lean 4 proofs (`formal_check`, through lean-check).
- **A cluster** over Erlang distribution: model calls and new instances go to the node with the most room; any node
  answers any request; owners ask each other across nodes.
- **vecstore,** eagent's own vector store: meaning and words ranked together.
- **From the STEM Agent paper:** the eight-phase pipeline, skills that mature, a reasoning strategy per request
  (ReAct, chain-of-thought, Reflexion, internal debate), the Caller Profiler with its ten behaviour parameters, and
  knowledge triples beside the documents ([docs/STEM.md](docs/STEM.md)).
- **Learning from outcomes:** rules learned from people's corrections, kept only when they improve a golden set.
- **A2A 1.0:** every instance is an Agent2Agent agent (JSON-RPC binding, Agent Cards).
- **Interfaces:** the `eagent` command prompt with byobu integration, the admin dashboard with a sign-in page and an
  instances directory, and a small private chat in one `docker compose up`.
