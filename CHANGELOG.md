# Changelog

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
