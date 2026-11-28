# Changelog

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
