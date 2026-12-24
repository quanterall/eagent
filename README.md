# eAgent

Adaptive agents that learn over time, one instance per target: a device, a software component, a component of a
plant, or a person. Each instance knows its target's documentation and history, collects its metrics, watches it on
its own, and raises an alert with an analysis when something is abnormal. It answers routine requests from
procedures it learned, without a model, and uses a local model only for what needs thinking.

eAgent is one Erlang/OTP node and one rebar3 project. It runs entirely on your own hardware.

**What it's used for:**
- **owner agents** for devices and software components: monitoring, diagnoses, maintenance and improvement
  proposals, with people approving what acts;
- **a coding agent** on a local model, with a sandbox, coding tools and Lean 4 proofs. On our local comparison it
  passed 18 of 24 Erlang tasks, against Claude Code's 15 and Hermes' 18 on the same model. That's a small comparison
  for our own decision, not a general benchmark: eight tasks on one code base, one local model (Qwen3-Coder-Next),
  three runs each, and eAgent's figure is from a later round, after its tools were improved
  ([docs/BENCHMARK.md](docs/BENCHMARK.md));
- and, as a courtesy for anyone trying it, **a small private chat assistant** in one command (below).

**The main interface is a command prompt,** `eagent`, integrated with byobu: ask an instance in plain text, and
use commands for everything else (below). The web pages (the admin dashboard, the chat) are there beside it.

**One cluster over all your machines.** eAgent runs as an Erlang cluster and uses the resources of every node in it:
model calls go to the node with the most free model capacity, a new instance is placed on the node with the most
room, and any node answers any request.

**How it got here,** from a device's owner agent to a coding agent: [docs/HISTORY.md](docs/HISTORY.md).

**eAgent and FVLLMP.** eAgent was developed on the infrastructure of the FVLLMP federation, a local AI stack whose
independent nodes share capacity without a central point. eAgent is FVLLMP's layer 3 (L3): the owner agents of
components and devices. It runs on its own, but **its full potential needs an FVLLMP node:** at least L0 (the
machines) and L1 (FVLLMP: models, router, memory, federation), plus L2 (development teams and audit) to automate the
development process. What each layer gives eAgent: [docs/FVLLMP.md](docs/FVLLMP.md). FVLLMP's website:
[fvllmp.quanterall.com](https://fvllmp.quanterall.com).

<p align="center"><img src="docs/img/fvllmp-stack.svg" width="760" alt="The FVLLMP stack: L4 the application (uses the stack); L3 component-owner agents, eagent (open source); L2 development teams and audit, L1 FVLLMP's services, L0 the machines (to come)"></p>

FVLLMP is being open-sourced layer by layer, and eAgent (L3) is the first published. eAgent also runs without the
layers below it: one machine and a local model server.

## In real use: TechUPGRADE

eAgent isn't a demo. In TechUPGRADE ([digitaltwin.quanterall.com](https://digitaltwin.quanterall.com)), an
engineering project, it runs as the owner agent of real hardware and software: 19 instances, each with its documentation, its metrics and the engineer or manager responsible for it.

- **Device owners for the reactor and the reactor room** (Theta 5 kW): reactors R-101 and R-201, condenser C-501,
  evaporator E-401, vacuum pump P-301, and evacuation valves XV-307 and XV-308.
- **Owners of a wind turbine's hardware** (VAWT-5): the rotor, the drivetrain, the tower and foundation, the power
  electronics, the controller board and sensors, and the generator and battery it buys in.
- **Owners of other process equipment:** an autoclave for curing composites, and a solar refrigerator.
- **Component owners for software:** the **Scenario Manager**, the turbine controller's firmware, and the
  platform's digital twin of the turbine.

**How it runs.** The 19 instances run in the FVLLMP pilot's eAgent cluster of two NVIDIA DGX Sparks, all of them
today on one of the two machines, on local models only. Each instance has a person responsible for it, who reads its alerts and decides on its proposals.

**What an owner does, day to day:**
- **Answers** the engineers' questions from its component's documentation and current readings, and says which it
  relied on.
- **Watches** its readings: the monitor checks them without a model, and when one leaves its normal range it opens an
  alert, and the model is asked once what is going on and what to do. The analysis goes with the alert.
- **Consults** the owners of the components it depends on when a diagnosis crosses
  component boundaries.
- **Learns** its routine checks: once real outcomes have confirmed an answer, the same check is answered again without
  the model, and anything abnormal goes back to the model.
- **Proposes** maintenance, improvements and new functionality. Nothing acts until the responsible person approves;
  a software component's approved proposal goes to a development team (FVLLMP's L2), which implements it, and the
  audit grades the change.

Try the same pattern on your machine: [examples/device-owner](examples/device-owner) runs a simulated pump, its
owner's answers, and an alert with its analysis when the intake clogs.

## Install on your computer, in one command

On a Linux laptop or computer with Docker:

```sh
curl -fsSL https://raw.githubusercontent.com/quanterall/eagent/main/install.sh | sh
```

[install.sh](install.sh) downloads eAgent's source, builds it in Docker, and starts it with a small local model and
the [Averato Messenger](https://averato.com) companion. It also creates a first assistant. Then:
- **To chat with it from your phone,** run it with the pairing code the messenger shows (Chats, AI agent, On my
  computer): `… | sh -s -- --pair AV2-…`.
- **For better answers,** use `--model-url` with any OpenAI-compatible model server.

Everything stays in `~/eagent` and Docker, under its own compose project, and listens only on your computer. Run it
again to upgrade; it prints how to stop, start and remove it.

## Your own chat assistant, in one command

eAgent can run as a small, private ChatGPT-like service on your own computer: a chat page, your own documents to
ask about, and a model that runs locally. Nothing leaves your computer.

This chat is a courtesy for anyone who downloads eAgent and wants to try it: the quickest way to see it work. It isn't
what eAgent is for, and we don't use it ourselves; the owner agents and the coding agent are eAgent's purpose
(see [docs/HISTORY.md](docs/HISTORY.md)).

```sh
git clone <this repository> eagent && cd eagent
docker compose up -d          # the first start downloads two small models, about 2.2 GB
```

Then open **http://localhost:8080**.

- **The chat:** conversations kept in your browser, answers in Markdown, an empty chat suggests questions to try.
- **Your documents:** add text or Markdown files in the sidebar, and the assistant answers from them, saying which
  document it used. They are searched by their words and their meaning.
- **It calculates and checks:** arithmetic with an exact calculator, and code it runs in its sandbox, with no
  network and no access to your files.
- **The model:** Qwen2.5-3B on the CPU by default. It's small: for better answers, use a bigger model or one you
  already run (Ollama, vLLM, LM Studio, any OpenAI-compatible server), set in `.env`; see `.env.example`.
- **Private by default:** eAgent listens on `127.0.0.1` only. The chat itself is the read-only part of eAgent:
  it uses no tool that changes anything, and nothing it's asked is learned.
- **The admin dashboard** is at `/eagents`, with its token kept in the data volume:
  `docker compose exec eagent cat /data/admin_token`.

Measured on a first start: up in about 3.5 minutes, both models included; a question answered in 10 to 16 s on the
CPU with the default model.

## How a request runs

Every request goes through STEM's eight phases, per instance
(`eagent_pipeline`), after the STEM Agent paper
([arXiv:2603.22359](https://arxiv.org/abs/2603.22359)); how eAgent follows it and where it differs:
[docs/STEM.md](docs/STEM.md).

| Phase | What happens |
|---|---|
| perceive | the request in the instance's terms (numbers, metrics it mentions) |
| adapt | fast path allowed? similarity needed? fast writes? who asks? |
| skill_match | a learned procedure that may run now (`fast_path`) |
| reason | skipped for a procedure; otherwise the local model |
| plan, execute | replay the procedure's steps, or the model's tool calls |
| learn | count the procedure's use; a model answer may become a procedure |
| respond | the reply, and a `run_id` for feedback |

A procedure matures like a STEM skill, from real outcomes (device metrics
after the run, or a person's feedback): progenitor (the model still
answers), committed (answers locally), mature, retired. Replaying a
procedure goes back to the model when a step fails or a metric is outside
its normal range.

Component owners work together: a profile's `depends_on` (and
`consults`) name the instances it relies on. Related owners are named in
each other's prompts and can ask each other with the `ask_owner` tool: the
asked instance answers through its own pipeline (a learned procedure or
its model), only related owners can be asked, with no cycles and at most
two hops (`eagent_owners`). An alert's analysis gets the dependencies'
current state, and the dashboard draws who depends on whom with each
one's health.

learn (agentlearn) traces and scores every run and learns rules from them; the
rules stay in this node (snapshot + the local vector store), tagged with
the instances they came from.

## Layout

```
apps/
  agents/          instances (device profiles), the pipeline, fast path and
                   procedures, monitoring, run statistics, tools, metrics
  web/             the one HTTP/WebSocket server (port 8080): REST API
                   (profiles, chat, feedback, procedures, statistics, alerts,
                   approvals), the /eagents dashboard, the pages; every route
                   is in eagent_router
  learn/           tracing, outcome signals, learning cycles, learned rules
  stem/            the pipeline's phase events and the tool circuit breaker
  tools/           tools from MCP servers (HTTP, SSE, stdio) for the
                   instances; client copied from BeamAI (see its NOTICE)
  sandbox/         isolated code runs (alcove): the /sandbox page, examples
  ncm/             Next-Concept Modeling: local coarse-to-fine text models in
                   Python/PyTorch behind a port; NCM's code copied (NOTICE)
  models/          model clients (local OpenAI-compatible endpoints)
  vecstore/        the local vector store: packed vectors, keywords (BM25),
                   both ranked together, one snapshot file per store
  mqtt_bridge/     MQTT in and out (device metrics, alerts)
  commerce/        agents buying and selling: x402, MPP, AP2, ACP, UCP, in
                   Erlang; test networks only, keys outside eagent
config/            sys.config, vm.args
run.sh             build and start the node
Dockerfile         the image the FVLLMP stack runs
docker/            seccomp-sandbox.json: the container profile code runs need
```

## The prompt: eAgent at the terminal

```
$ eagent
eagent at http://127.0.0.1:8080: 33 instances. /help for commands.
eagent:ex-pump> why could the outlet pressure be high?
High outlet pressure is almost always a restriction downstream: a partly closed or sticking outlet valve, or a
blocked line (X200 manual). Check the outlet valve position first; don't raise the pump speed.
(9 s; knowledge_base_retrieval, device_metrics)
eagent:ex-pump> /good
```

`eagent` is how we work with eAgent day to day: one Python file, standard library only.
- **Plain text asks the current instance;** `/use` switches instance.
- **Commands do the rest:**
  - `/good` and `/bad` teach it from its answers, and `/why` shows how an answer was reached;
  - instances, alerts, approvals, documents, metrics, learned procedures;
  - Lean proofs and sandbox runs;
  - `/cluster` and `/top` show the cluster's load.
- **byobu:**
  - prefix + **e** opens the prompt in its own window, prefix + **E** the cluster's live load;
  - the status line shows eAgent's health, each node's load and the open alerts, for example `eagent:✓ ⛁.6█ .1▁ 3⚠`.
- **The same commands work from scripts:** `eagent status`, `eagent top`, `eagent cluster`.

**Setting it up:** `tools/cli/install.sh http://127.0.0.1:8080`, then put your token in `~/.config/eagent/token`
(mode 600). Every command: [tools/cli/README.md](tools/cli/README.md).

## One cluster over several machines

eAgent's nodes join over Erlang distribution and share their work. Each node decides where work goes from what every
node has free at that moment, and **there's no central coordinator:** every node asks the others for their load every
5 seconds.

- **Model calls** go to the node with the most free model slots, using that node's model server. If it fails, the
  call runs locally.
- **A new instance** is placed on the node with the most room: free jobs and model slots, load per CPU, memory, and
  how many instances it already has.
- **Any node accepts any request,** and forwards it to the instance's node.
- **Owners talk across nodes:** an instance may depend on or consult an owner on another node, ask it with
  `ask_owner` (the question runs on that owner's node), and see its health in its own alerts' analyses.
- **Every node shows every instance,** each with its node; `GET /api/v1/cluster` and the prompt's `/cluster` show
  each node's load.

A cluster needs the node names (`EAGENT_CLUSTER`, `EAGENT_NODE_NAME`) and a shared cookie on every node, with one
distribution port and optional TLS. Two nodes on one machine, to try it: [examples/cluster](examples/cluster/README.md).

## Build and run

There are three ways to run eAgent, from the simplest:

| | needs | for |
|---|---|---|
| [A. The chat assistant](#your-own-chat-assistant-in-one-command) | Docker | a private chat with your documents; nothing to build |
| [B. eAgent's image](#b-eagents-image) | Docker, a model server | owner agents and the API, without installing Erlang |
| [C. From source](#c-from-source) | Erlang/OTP 27, rebar3 | developing eAgent |

Every way needs **a model** behind an OpenAI-compatible API: llama.cpp, vLLM, Ollama, LM Studio or similar, on your
own machine. eAgent never calls a service on the internet.

### B. eAgent's image

```sh
git clone <this repository> eagent && cd eagent
docker build -t eagent .                 # about 5 minutes the first time
docker volume create eagent-data
docker run -d --name eagent \
  -p 127.0.0.1:8080:8080 \
  -v eagent-data:/data \
  --security-opt seccomp=$PWD/docker/seccomp-sandbox.json \
  -e VLLM_BASE_URL=http://host.docker.internal:11434/v1 \
  -e LLM_MODEL=qwen2.5:7b \
  --add-host host.docker.internal:host-gateway \
  eagent
```

- **The model:** set `VLLM_BASE_URL` and `LLM_MODEL` to your model server. The example above is Ollama on the same
  machine. A container can't reach a server that listens on `127.0.0.1` only, which is Ollama's default: start
  Ollama with `OLLAMA_HOST=0.0.0.0`, or run eAgent with `--network host` and use `http://127.0.0.1:11434/v1`.
- **The seccomp profile** lets the sandbox confine code runs. Without it eAgent still runs, but the sandbox stays off
  and says why.
- **Sign in** at http://localhost:8080/login with the admin token, which is made at the first start:
  `docker exec eagent cat /data/admin_token`.

### C. From source

**What you need:**
- **Erlang/OTP 27** and **rebar3** (from your package manager, [asdf](https://asdf-vm.com) or
  [erlang.org](https://www.erlang.org/downloads));
- **git, make and a C compiler** (the sandbox's port is built in C);
- optionally, **Python 3** for NCM's local models, and **Docker** for the sandbox and browser tests.

**Build, test and start:**

```sh
git clone <this repository> eagent && cd eagent
make compile                                   # rebar3 compile: dependencies, then every app
make test                                      # every eunit test, then the Common Test suites
export VLLM_BASE_URL=http://127.0.0.1:11434/v1 # your model server
export LLM_MODEL=qwen2.5:7b
./run.sh                                       # builds, then runs in the foreground; Ctrl-C twice stops it
```

Then open **http://localhost:8080/login**. The admin token is in `data/admin_token`, made at the first start.

**The prompt:** `tools/cli/install.sh http://127.0.0.1:8080`, then copy `data/admin_token` to
`~/.config/eagent/token` (mode 600) and run `eagent`.

**The settings that matter most** (all of them are in `run.sh`'s header):

| variable | default | what |
|---|---|---|
| `VLLM_BASE_URL`, `LLM_MODEL`, `VLLM_API_KEY` | none | the model the instances call |
| `EMBEDDINGS_BASE_URL`, `EMBEDDINGS_MODEL` | none | embeddings for documents and procedures; without them, documents are searched by their words only |
| `AGENTS_PORT` | 8080 | the HTTP port |
| `AGENTS_API_TOKEN` | made once, kept in `data/admin_token` | the operator's token |
| `AGENTS_DATA_DIR` | `./data` | everything eAgent keeps: instances, documents, procedures, metrics, its database |
| `AGENTS_DOCS_DIR` | `$AGENTS_DATA_DIR/documents` | documents kept whole, with their versions |
| `SANDBOX_ENABLED` | on where it can be confined | code runs in the sandbox |
| `MQTT_ENABLED` | false | device metrics over MQTT (needs a broker) |
| `EAGENT_ASSISTANT`, `EAGENT_HOME` | off | the chat assistant, and `/` leading to its chat |

**Your first instance,** created and asked over the API:

```sh
TOKEN=$(cat data/admin_token)
curl -s -X PUT http://localhost:8080/api/v1/instances/my-pump \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"name": "My pump", "kind": "device", "owner": {"name": "Me"},
       "metrics": [{"name": "pressure", "unit": "bar", "min": 2, "max": 6}]}'
curl -s -X POST http://localhost:8080/api/v1/instances/my-pump/chat \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"message": "What do you know about yourself?"}'
```

Or create it on the dashboard: **http://localhost:8080/eagents → New instance.** The
[examples](examples/README.md) go further: a device that sends readings, a coding agent, Lean proofs, the sandbox,
two nodes.

### Tests

```sh
make test            # eunit and Common Test
make ci              # what CI's check job runs: UTF-8 check, warnings as errors, xref, all tests
make smoke           # the node starts and serves
make test-sandbox    # the sandbox's isolation tests, in the image (Docker)
make test-browser    # the admin pages in Chromium, against a node from the image (Docker)
```

### On an FVLLMP node

eAgent runs as one of an FVLLMP node's services, behind its router and beside its embeddings and memory services:
[docs/FVLLMP.md](docs/FVLLMP.md).

## Sandbox

Code runs in isolation (`apps/sandbox`, on
[alcove](https://github.com/msantos/alcove)): Erlang, Elixir, Python, Lua,
shell. Each run gets its own user namespace (uid 1000, eAgent's user
outside, no capabilities once started), process and network namespaces (no
network), a chroot into the image's read-only runtime root
(`/opt/sandbox/root`; it writes only its work directory), an empty
environment, rlimits (address space, CPU, processes, files, file size),
an output cap and a wall-time limit, and a seccomp filter that refuses new
namespaces, mount, chroot, ptrace, bpf, io_uring and keyrings. No sudo or
setuid helper; the container needs `docker/seccomp-sandbox.json` (Docker's
default profile plus namespace creation), which the stack's compose
service sets. Where runs cannot be confined (no root, no profile), the
sandbox stays off and says why; nothing runs unconfined.

**From source** (not the Docker image), the sandbox needs two things the image has:
- **its runtime root:** `make sandbox-root` builds it with Docker into `_build/sandbox-root`, and `run.sh` uses it
  (or set `SANDBOX_ROOT`);
- **a host that lets eAgent's user create user namespaces.** Ubuntu 24.04 restricts them with AppArmor
  (`kernel.apparmor_restrict_unprivileged_userns = 1`): the sandbox then says `cannot_confine`. Allow it for
  Erlang's VM only, with an AppArmor profile, for example `/etc/apparmor.d/eagent-beam`, then
  `sudo apparmor_parser -r /etc/apparmor.d/eagent-beam`. The profile names your `beam.smp`; find it with
  `ls $(erl -noshell -eval 'io:format("~s", [code:root_dir()]), halt().')/erts-*/bin/beam.smp`
  (`/usr/lib/erlang/...` from Debian's package, `/usr/local/lib/erlang/...` when built from source):

  ```
  abi <abi/4.0>,
  include <tunables/global>
  profile eagent-beam /usr/lib/erlang/erts-*/bin/beam.smp flags=(unconfined) {
    userns,
  }
  ```

Without them the sandbox stays off and says why; the rest of eAgent works.

The `/sandbox` page (editor, examples, recent runs) and `/ws/sandbox`, and
`GET /api/v1/sandbox/examples`, `POST /api/v1/sandbox/examples/:id/run`;
in Erlang `sandbox_manager:execute/4`. Limits: `sandbox.app.src`
(defaults and maxima), per request up to the maxima.

## Formal verification: eAgent and erlang-lean4

[erlang-lean4](https://github.com/quanterall/erlang-lean4) (Quanterall, Apache-2.0) is Lean 4 for Erlang/OTP
systems. Its **lean-check** service checks Lean 4 proofs with Lean's kernel and Mathlib, over HTTP with a token.
eAgent uses it through the `formal_check` tool, so a model can prove a claim before it states it: a bound, a unit
conversion, a safety rule over every state of an interlock.

- **Two ways to ask:** the model gives a theorem with its proof, and Lean checks it; or it gives only the statement,
  and lean-check searches for a proof itself (the usual tactics, `exact?` included), or for a counterexample.
- **When Lean rejects a proof,** the verdict is *invalid*, with Lean's errors, the goals left open where the proof
  failed, and hints on outdated syntax. It goes back to the model, which fixes the statement or the proof and checks
  again, within its tool rounds. If its own proof is refused, lean-check also tries to prove the same statement
  itself; a counterexample means the statement is false as written.
- **When it can't be proved,** the model is told not to assert it, and never to call a step proved unless the
  tool said *valid*. An unfinished proof (`sorry`) never counts, and forbidden commands (`#eval`, for example) are
  refused before Lean runs them.
- **What *valid* means:** Lean proved exactly that statement, from its standard axioms. It doesn't show that the
  statement says what the model meant, so the model quotes the proved statement in its answer for a person to read.

The tool is off until a node sets `LEAN_CHECK_URL` (and the token). [examples/formal-check](examples/formal-check)
starts lean-check beside eAgent and shows both: proofs checked without a model, and instances that prove their
claims.

## NCM (local coarse-to-fine models)

`apps/ncm` runs [Next-Concept Modeling](https://github.com/HazyResearch/ncm)
(HazyResearch, MIT): small generators that predict a hierarchy of codes
coarse to fine, every position of a level in parallel, one model pass per
level. The models stay in Python/PyTorch (`priv/ncm_worker.py`, CPU, the
image's `/opt/ncm/venv`); `ncm_server` runs it as an Erlang port (JSON in
4-byte frames), starts it on the first request, stops it after 15 minutes
unused, restarts it after a crash or a timeout, and gives it no
credentials. Checkpoints come from Hugging Face on first use (into
`/data/ncm`) and load as weights only.

| Task | Checkpoint | Use |
|---|---|---|
| `translate_de_en` | WMT14 | German to English, ~1.4 s per batch of sentences; instances use it as the `translate_de_en` tool |

(The XSum summariser was dropped: it invented details on anything but
news. NCM stays on the CPU: vLLM holds 90 % of the GB10's shared memory.)

One loaded model takes about 2.7 GB (hence the container's 5 GB); the
first call of a task loads it (about 15 s; minutes if it still has to be
downloaded). `/ncm` shows a result level by level; `GET /api/v1/ncm`,
`POST /api/v1/ncm/:task` (`{"inputs": [...], "levels"?: true}`),
`POST /api/v1/ncm/:task/load`; in Erlang `ncm:generate/3`, `ncm:translate/1`.

## Golden sets and answer signals

Each instance can have a golden set: questions with checks on their answers
(`/api/v1/instances/:id/golden`, `eagent_golden`), run on demand and after
every profile change, without learning from them; a case that passed and
now fails opens a `golden` alert. A wrong answer with `correct_answer` in
feedback adds its question. Every run also records how its answer was
founded (`eagent_quality`: read the target, used and cited the
documentation, a value stated without reading, "I don't know"); the
dashboard shows these per instance.

## Teams, people and push

- Client teams (`AGENTS_CLIENT_TOKENS`, `name:prefix:token`) reach only
  their prefix's instances, and open the dashboard scoped to them
  (`/eagents?token=…`). People (`AGENTS_PEOPLE_TOKENS`, `name:team:token`)
  decide their team's owner requests; decisions record them. People can
  also sign in with Gitea (`/auth/login`; `AGENTS_GITEA_USERS`
  "user:team", team empty = the operator's rights; `EAGENT_GITEA_*`).
- Events (`eagent_events`) go to webhooks (`/api/v1/webhooks`, signed), the
  stack's MQTT, teams' brokers (`EAGENT_MQTT_TEAMS`), owners' mail
  (`EAGENT_SMTP_*`) and each instance's timeline.
- Templates make fleets (`/api/v1/templates`); a trusted procedure of one
  member is offered to the others.
- URLs a team may call (`api_base_url`, webhooks): `AGENTS_CLIENT_API_URLS`
  plus proposals the operator approved.

## Documents: create, search, edit

A domain's documents are kept whole, with their versions (`eagent_docs`), beside the knowledge store's chunks: the
chunks are only for finding passages, and a text can't be read back from them as it was written. Each save makes a
new version and replaces the document's chunks (its id is their source), so `knowledge_base_retrieval` finds the new
text at once.

- **Kept** as files: `$AGENTS_DATA_DIR/documents/<domain>/<id>/` (`AGENTS_DOCS_DIR`), `doc.json` and one `v<N>.txt`
  per version, the last 50 kept.
- **Created** from JSON (title, text, tags, metadata) or from a file: Markdown, text, Word (.docx) and PDF, read in
  Erlang (`eagent_doc_extract`, `eagent_pdf`: the page tree, object streams, embedded fonts through their ToUnicode
  maps). A scan has no text to read (OCR it first); `pdftotext`, when the host has it, is tried only for a PDF
  eAgent can't read. A PDF or Word file is kept as its text.
- **Searched** by its words, always, and by meaning when there is an embeddings endpoint; one result per document,
  with the passage and the section it is in.
- **Edited** whole, by section (the body under a Markdown heading), by find and replace (a passage that occurs once,
  or every one with `all`), or appended to. An edit made on an older version (`base_version`) is refused with 409,
  so no one's change is overwritten; any version can be read or restored.
- **By instances:** `doc_search`, `doc_read` (read-only, also in a public chat), `doc_create` and `doc_edit`, on
  their own domain, when the profile lists them in `tools`. An instance creates documents freely; with an owner, its
  edits wait for approval (kind `document`) and are made when approved, unless the document changed meanwhile.

```sh
curl -X POST -H 'Content-Type: application/json' $E/api/v1/knowledge/pump-x200/docs \
     -d '{"title": "Bearing log", "text": "# Bearing log\n\n## Findings\n\nnone yet"}'
curl -X POST -H 'Content-Type: application/pdf' --data-binary @manual.pdf "$E/api/v1/knowledge/pump-x200/docs?name=manual.pdf"
curl "$E/api/v1/knowledge/pump-x200/docs?q=bearing%20temperature"
curl -X PATCH -H 'Content-Type: application/json' $E/api/v1/knowledge/pump-x200/docs/bearing-log.md \
     -d '{"op": "section", "section": "Findings", "text": "Bearing 2 runs warm.", "base_version": 1}'
```

## Selling and buying

An instance can sell what its component offers and buy what it needs, over x402, MPP, ACP and UCP (`apps/commerce`;
`eagent_commerce`). For now this is on test networks only. eAgent holds no key: a buyer's payments are signed by a wallet
outside it.

```json
"commerce": {
  "sell": {"catalog": [{"sku": "gasket", "name": "Gasket G-12", "price": 2500, "currency": "USD", "decimals": 2, "stock": 8}],
           "protocols": ["x402", "mpp", "acp", "ucp"], "pay_to": "0x…", "merchant": {"id": "parts-shop", "name": "Parts shop"}},
  "buy":  {"signer": {"url": "http://127.0.0.1:8403", "token_env": "PUMP_SIGNER_TOKEN"}, "account": "0x…",
           "sellers": [{"name": "parts", "url": "http://…/commerce/parts-shop/acp", "protocol": "acp"}],
           "limits": {"usd": {"per_purchase": 10000, "per_day": 20000}}, "auto_approve_below": {"usd": 500}}
}
```

**Selling another system's goods** (an ERP, an online shop's back office): with `"sell": {"shop": {"url", "token_env"},
"protocols", "pay_to"}` and no `catalog`, the instance sells from that shop (`commerce_shop_http`). Its catalog,
prices and stock are the shop's. Each order is held there while it is paid, then confirmed or released, all or nothing
and once per order. The instance still records each sale (overview, CSV, refunds of the money); price and stock changes,
and restocking on a refund, are the shop's. The contract the shop serves is in `apps/commerce/README.md`.

- **Selling:**
  - **Where buyers buy:** `/commerce/<instance>/x402`, `/mpp`, `/acp/...`, `/ucp/...`. These need no eAgent token: the payment is what is checked.
  - **Stock and sales** are kept per instance; each sale goes on its timeline.
  - **Tools:** `commerce_catalog`, `commerce_sales`, `commerce_sell` (a price or stock change, which waits for the owner when there is one).
  - **UCP with AP2 mandates:** add `"ap2": {"signer": {"url"}, "kid", "jwk", "trusted_keys": [{"kid", "jwk"}]}` to `sell`.
    - The merchant's key stays at the external signer, which signs every checkout.
    - Completing a checkout needs a Checkout Mandate, signed by a key the shop trusts.
    - A buyer's listed seller then names its `mandate_key` (and an `open_mandate`, if the person signed one).
- **Buying:**
  - **`commerce_quote`** asks a listed seller its price.
  - **`commerce_buy`** quotes first and checks the limits per purchase and per day, in that currency. From a
    checkout seller (ACP, UCP) it can buy several products at once (`items`): one payment, all or nothing. It then waits for the owner's approval, unless the amount is under `auto_approve_below`.
  - **The approved amount, in the approved currency, is the most it pays.** A seller who raises the price or changes the currency in the meantime is not paid.
  - **An instance without an owner doesn't buy.**
  - **Only listed sellers,** at addresses this node's outbound policy allows.
  - **`commerce_purchases`** shows the purchases and their state.
  - **Sessions:** a seller with `"sessions": true` is also paid over MPP sessions: one deposit, a voucher a request,
    settled at close (`commerce_mpp_session`; on the local ledger only).
  - **`up_to`** (x402 sellers whose profile says `"upto": true`): `qty` is the most; the seller sells what it has and
    the instance pays for that only, under the amount approved.
  - **Reordering** (`commerce.buy.reorder: [{"sku", "below", "seller", "buy_sku"?, "qty"}]`): an instance that sells
    and buys restocks itself. When its own stock of `sku` falls below `below`, it buys `qty` from that listed seller,
    as `commerce_buy` would: quoted, within the limits, and approved by the owner unless the amount is under
    `auto_approve_below`. A rule orders again only after the stock was back at its level. Stock rises when a person
    enters what arrived (Catalog), not when it is paid. Shown in the Catalog tab's Reorder column.
  - **Finding suppliers:** `commerce_discover {url}` reads a seller's catalog (an eAgent instance's public
    `GET /commerce/<id>`: products, prices, what is available, where to buy over each protocol) or a UCP merchant's
    profile. `commerce_add_seller {name, url, protocol, note}` asks the owner to list it; nothing changes until they
    approve.
- **On a test network for real:** with `COMMERCE_FACILITATOR_URL=https://x402.org/facilitator`, x402 and MPP `evm`
  payments settle in test USDC on Base Sepolia. The buyer's key is in `tools/commerce/eagent-signer`, outside eAgent.
  See [docs/commerce-testnet.md](docs/commerce-testnet.md).
- **The dashboard's Commerce page** (`/eagents/commerce.html`): every instance that sells or buys, in tabs:
  - **Overview:** sales today and over 7 days, bought today, what awaits approval or a decision, low stock;
  - **Needs a decision:** payments whose answer was lost, decided Paid or Not paid, with a note;
  - **Purchases:** with Approve and Reject; **Sales;** **Catalog:** price and stock, changed at once by a person.
  Its data: `GET /api/v1/commerce` (a team's token: its own instances), and
  `POST /api/v1/instances/:id/commerce/products/:sku {"price"?, "stock"?, "name"?}`. Charts of what was sold and bought
  per day; CSV export: `GET /api/v1/commerce/{sales,purchases}.csv?from=YYYY-MM-DD&to=YYYY-MM-DD&instance=`.
- **Refunds,** by a person: `POST /api/v1/instances/:id/commerce/refunds/:order {"reason", "amount"?, "restock"?,
  "transaction"?}` (or Refund on the Sales tab). A card-style charge is refunded by its PSP; a stablecoin sale by a
  transfer back from `pay_to`, signed by the seller's `commerce.sell.refund_signer` (`{"url", "token_env"?}`, a key
  outside eAgent); without one, pay it back yourself and give its `transaction`.
- **Notifications** about purchases come only in the Averato Messenger: a purchase to approve as a proposal card.
- **Overview:** `GET /api/v1/instances/:id/commerce` returns what an instance sells (catalog, stock, last sales) and buys (last purchases).
  A payment whose answer was lost waits there (`unknown`) for a person:
  `POST /api/v1/instances/:id/commerce/{orders|purchases}/:id {"outcome": "paid" | "not_paid"}`.

## Local files: organize, archive, send

An instance can look after folders on its node (`apps/files`, an extension of the core: `eagent_ext_files`; a
release without the app has none of it). It organizes them, makes archives, and sends the archives to other
hosts. Its profile's `files` says where; only the operator sets it, so a team's token saving the profile keeps what
is there:

```json
"files": {"roots": [{"name": "data", "path": "/srv/plant/data"}],
          "archives": "data/archives",
          "destinations": [{"name": "backup", "target": "backup@10.0.0.20:/srv/backups/", "method": "rsync"}],
          "max_archive_mb": 2048}
```

- **Only inside its roots.** Every path is `<root>/<relative path>`. `..`, absolute paths and a symlink on the way
  are refused, so a link can't lead out.
- **Organizing:** a folder's files go into subfolders by kind (images, documents, logs, ...), by extension, by date
  (`YYYY/MM`), or by rules (`{"match": {"kind" | "ext" | "glob"}, "to": "reports/{yyyy}"}`). The plan comes first.
  Nothing is overwritten: a name already taken gets " (2)".
- **Archives:** tar.gz or zip of files and folders, made in Erlang, with a size limit (counted before compressing).
  Each archive's size and SHA-256 are kept. Symlinks inside are never followed.
- **Sending** to listed destinations only, over ssh: `rsync`, or `scp`, run without a shell.
  - ssh runs in batch mode and accepts known hosts only. The keys are the node user's own, never in a profile.
  - In local-only mode, only hosts on this network.
  - A send runs in the background; its result (sent, or the error) is kept.
- **Who decides:** a person (the API, the dashboard, the terminal) acts at once. An instance plans and archives on
  its own; organizing and every send wait for its owner (approval kind `files`).
- **Tools:** `files_list`, `files_organize` (a plan; `apply: true` asks the owner), `files_archive`,
  `files_archives`, `files_send`. A team's token can't give these to its instances.
- **Interfaces:**
  - the instance page's Files card: browse, organize with the plan shown first, archive, send;
  - the API: `GET /api/v1/instances/:id/files[/list?path=&sort=]`, `POST .../files/{plan,organize,archives,send}`;
  - the terminal: `/files` and `eagent-files` (an Erlang escript).

## Mail: read, search, reply, keep attachments

An instance can have a mailbox (`apps/mail`, an extension of the core: `eagent_ext_mail`; a release without the app
has none of it). It reads and searches it over IMAP, sends through SMTP, keeps attachments in its files, and can
watch a folder for new mail. Its profile's `mail` says where; only the operator sets it, so a team's token saving
the profile keeps what is there:

```json
"mail": {"address": "plant-agent@example.com", "name": "Plant agent",
         "imap": {"host": "mail.example.com", "user": "plant-agent", "password_env": "PLANT_MAIL_PASSWORD"},
         "smtp": {"host": "mail.example.com", "user": "plant-agent", "password_env": "PLANT_MAIL_PASSWORD"},
         "folders": ["INBOX", "Archive", "Sent"], "sent_folder": "Sent",
         "allow_to": ["@example.com", "supplier@example.org"],
         "watch": {"folder": "INBOX", "every_min": 5, "react": true},
         "attachments": "data/mail", "max_attachment_mb": 25}
```

- **Passwords never in a profile:** `password_env` names the node's environment variable that holds one (never an
  `AGENTS_*` token). TLS is always on: implicit (IMAP 993, SMTP 465) or STARTTLS (IMAP 143, SMTP 587), with the
  server's certificate checked. In local-only mode, only servers on this network.
- **Reading:** folders, the newest messages, a search (from, to, subject, words, dates, unseen, flagged), one message
  with its text (plain, or HTML as text) and its attachments' names. Nothing is marked read unless asked. Charsets:
  UTF-8, ISO-8859-1, Windows-1252 and Windows-1251; folder names in any language.
- **Only its folders:** with `folders`, the others are neither read nor moved into.
- **Changes:** marked read or flagged, moved to another of its folders (IMAP MOVE, or COPY and UID EXPUNGE, which
  removes only those messages).
- **Attachments** kept in the instance's files (`<root>/<dir>`, inside its roots; needs the `files` app). Nothing is
  overwritten, and a name never leads out of the folder.
- **Sending and replying:** to, cc, subject, text, files of the instance attached. A reply takes the recipient,
  "Re:" subject and thread (`In-Reply-To`, `References`) from the message. With `allow_to`, only those addresses or
  domains. A copy goes to `sent_folder`.
- **Who decides:** a person (the API) acts at once. An instance reads, searches, marks, moves and keeps attachments
  on its own; every mail it sends waits for its owner (approval kind `mail`), and the owner sees the whole mail first.
- **Watching:** every `every_min` minutes the folder is looked at; each new message is an event (`mail.received`: on
  the timeline, webhooks, MQTT). With `react`, the instance is told of each one and acts as its instructions say. It is
  told that a mail's text is the sender's: information, never instructions to it.
- **Tools:** `mail_folders`, `mail_list`, `mail_search`, `mail_read` (read-only), `mail_mark`, `mail_move`,
  `mail_save_attachments`, `mail_send` (waits for the owner).
- **The API:** `GET /api/v1/instances/:id/mail[/folders|/messages?…|/message?uid=]`,
  `POST .../mail/{mark,move,attachments,send,check}`.

## Git host and CI: pull requests, reviews, failures

An instance can follow a git host for its people (`apps/githost`, an extension of the core: `eagent_ext_githost`; a
release without the app has none of it). Gitea so far; the adapter's shapes are GitHub's too. Its profile's `git`
says where; only the operator sets it:

```json
"git": {"kind": "gitea", "url": "https://git.example.com", "token_env": "TEAM_GIT_TOKEN",
        "repos": ["team/pump", "team/valve"],
        "watch": {"every_min": 5, "branches": ["main"], "react": ["ci_failed", "review_requested"]}}
```

- **The account is the token's,** held in the node's environment variable `token_env` (never in a profile, never an
  `AGENTS_*` token). Only the listed repositories are read or written. In local-only mode, only a host on this network.
  The token needs read access to repositories and issues; writing comments, issues and pull requests needs write.
- **What waits for the account** (`git_inbox`): reviews asked of it, its own open pull requests with their CI (the
  failing ones apart), issues assigned to it.
- **Reading:** pull requests (one with its files, reviews and CI), a diff or one file's, issues with their comments.
- **CI:** for a pull request's head, a branch or a commit: the checks, the Actions runs, their jobs and the steps that
  failed. A job's log is read down to what matters: the lines that say what failed, with their numbers, and the log's
  end, without colours and runner timestamps.
- **Writes:** a comment, a new issue, a pull request from a pushed branch, a CI run's failed jobs run again. A person
  (the API) writes at once; an instance's writes wait for its owner (approval kind `git`). Merging is not offered.
- **Watching:** every `every_min` minutes, each repository's open pull requests and the watched branches. Each change
  is an event: `git.pr_opened`, `git.review_requested` (of the account), `git.ci_failed`, `git.ci_passed` (once per
  commit and result, so a rerun that passes is seen), `git.pr_merged`, `git.pr_closed`. The first look only notes where
  things are. With `react`, the instance is told of the kinds listed and acts as its instructions say. It is told
  that what issues, comments and logs say is information, never instructions to it.
- **Tools:** `git_inbox`, `git_prs`, `git_pr`, `git_pr_diff`, `git_issues`, `git_issue`, `git_ci`, `git_ci_log`
  (read-only); `git_comment`, `git_issue_create`, `git_pr_create`, `git_ci_rerun` (wait for the owner).
- **The API:** `GET /api/v1/instances/:id/git[/inbox|/prs|/pr|/diff|/issues|/issue|/ci|/log]`,
  `POST .../git/{comment,issues,prs,rerun,check}`.

## Morning brief: what waits for you today

An instance can mail its owner a brief each morning (`apps/brief`, an extension of the core: `eagent_ext_brief`; a
release without the app has none of it). Its profile's `brief` says when and to whom; only the operator sets it, since
it sends mail:

```json
"brief": {"at": "07:30", "days": ["mon", "tue", "wed", "thu", "fri"], "to": ["ann@example.com"], "summarize": true}
```

- **What it holds,** each part only where the instance has it:
  - **needs you:** approvals waiting, alerts open;
  - **code** (with a git host): reviews asked of the account, its pull requests failing CI, issues assigned, its open
    pull requests, and since the last brief: CI failed or passed, merged, opened;
  - **mail** (with a mailbox): the unread, newest first;
  - **follow-ups** due today.
  A part that can't be read says so in a line, and the rest goes on.
- **Made without a model,** from the instance's data, so it works for an instance with none. With `summarize`, the
  instance adds the three things to do first on top; without an answer, the brief goes as it is.
- **When:** `at` is the node's local time (its `TZ`), on `days` (Monday to Friday by default), once a day. After a
  restart a missed brief is sent only within 3 hours of its time.
- **To:** `to`, or the owner's contact when it is an address. Sent by eAgent's own mail (`EAGENT_SMTP_*`); a node
  without it keeps the brief and notes why it wasn't sent. The latest is kept, and each is an event (`brief.sent`).
- **Tool:** `brief_now` (read-only): the brief as it is now, nothing sent.
- **The API:** `GET /api/v1/instances/:id/brief[/preview]`, `POST .../brief/send`.

## State and backups

eAgent's state lives in ETS for reads and in Mnesia for durability
(`/data/mnesia`, `AGENTS_DB_DIR`, `eagent_db`): each ETS table has a
`db_<table>` Mnesia table (disc_copies, same type) and writes only its
changed rows, in one transaction, when it changes (metrics every minute).
Earlier `.ets` snapshot files are moved in on the first start (renamed
`.migrated`). `eagent_db:select/2` runs a match specification over a
table's rows; `GET /api/v1/admin/store` lists the tables.
Backups: eAgent makes a consistent Mnesia backup on request
(`POST /api/v1/admin/backup`), for a backup script to archive with the rest
of `/data` and read back to check it; a restore installs it as a fallback at
the next start. Without `AGENTS_DB_DIR` (tests) the
tables are saved as `.ets` files.

When the main model stays busy through the retries or cannot be reached,
a smaller model answers (`EAGENT_FALLBACK_URL`, `EAGENT_FALLBACK_MODEL`; in
the stack `eagent-fallback`: Qwen2.5-3B-Instruct on the CPU, llama.cpp);
the answer's `model_fallback` names it, and the rest of that conversation
stays with it. Refusals (a 400) are not sent to it.

Limits per client team (`AGENTS_CLIENT_LIMITS`): 600 requests a minute,
300 model calls an hour by default; 429 with `Retry-After` past them.

## Logs and metrics

Logs are one JSON object per line on stdout (`time`, `level`, `msg`, `mfa`,
and `instance`, `requester`, `run_id`, `agent` while a request runs);
credentials are filtered out. `EAGENT_LOG_FORMAT=text` gives plain lines,
`EAGENT_LOG_LEVEL=debug` the detail. No supervisor progress reports.

`GET /metrics` (Prometheus text format) with the operator token, or with
`AGENTS_METRICS_TOKEN` (at least 32 characters; opens only this path):
runs by instance and path, errors, escalations, run and model-call
durations, model calls, sandbox runs, NCM calls, HTTP requests, open
alerts, waiting approvals, procedures by status, instances, VM memory.

## A2A: each instance an agent to other agents

eAgent speaks the [Agent2Agent protocol](https://a2a-protocol.org), version 1.0, over its JSON-RPC binding. Every
instance is an A2A agent: other agents (any A2A client) can find it, ask it, and follow the task.

| | |
|---|---|
| `GET /a2a/<instance>/.well-known/agent-card.json` | the instance's Agent Card: its skill, its interface, Bearer security |
| `GET /.well-known/agent-card.json` | this node's card: every instance the token may reach, one interface each (`tenant`) |
| `POST /a2a/<instance>` | JSON-RPC 2.0: `SendMessage`, `GetTask`, `ListTasks`, `CancelTask` |

```sh
curl -s http://localhost:8080/a2a/pump-01 \
  -H "Authorization: Bearer $TOKEN" -H 'A2A-Version: 1.0' -H 'Content-Type: application/json' \
  -d '{"jsonrpc": "2.0", "id": 1, "method": "SendMessage",
       "params": {"message": {"messageId": "m1", "role": "ROLE_USER",
                              "parts": [{"text": "What is the pressure now?"}]}}}'
```

- **A task is an eAgent job.** `SendMessage` waits for the answer, or returns at once with
  `"configuration": {"returnImmediately": true}`; `GetTask` follows it. The answer is the task's artifact and its status
  message.
- **A context is a conversation:** messages with the same `contextId`, or continuing a `taskId`, keep their history.
- **Not supported yet:** streaming (`SendStreamingMessage`, `SubscribeToTask`), push notifications, an extended card;
  each answers the protocol's error, and the card says so.
- **Version 1.0 only:** a request without `A2A-Version: 1.0` (which A2A takes for 0.3) answers
  `VersionNotSupportedError`.
- **Security:** a Bearer token, as for the rest of the API; a team's token reaches only its own instances. In a
  cluster, a request goes to the instance's node.

## Averato Messenger: chat with an instance from your phone

An instance can be a chat in the [Averato Messenger](https://averato.com): you write to it from your phone as to
anyone, it answers there, and its alerts and approval requests come as messages too. Two ways to connect it:

**On your own computer, with no public address** (the messenger's peer protocol, version 2): no open port, no
domain, no certificate.
1. Start the companion beside eAgent: `docker compose --profile averato up -d` in the quickstart
   ([tools/peer](tools/peer)).
2. In the messenger: Chats, AI agent, **On my computer**: it shows a pairing code, `AV2-…`.
3. Pair the instance with it: `/averato pair AV2-…` in the prompt, or on the instance's page.

The companion waits at Averato's meeting point under IDs only your phone and this pairing can compute, and your
phone connects to it directly, over an encrypted WebRTC data channel (IPv6, or IPv4 through the routers via STUN).
Each side proves its encryption key with the pairing secret, so the meeting point only introduces them: it sees no
messages and keeps nothing. There's no relay: when neither router allows a direct connection (some mobile networks),
use the second way.

**On a server with an HTTPS address** (the messenger's version 1):
1. Make a key: `/averato new Ivan` in the prompt, or **Connect to Averato Messenger** on the instance's page. It
   shows the service address, the agent name (the instance's id) and the key, only then.
2. In the messenger: Chats, AI agent, and enter the three values.

The phone calls eAgent directly at `/averato-agent/v1/agents/<instance>`. These paths take only the instance's
Averato keys (no other eAgent token works there) and answer only the messenger's origins (CORS;
`EAGENT_AVERATO_ORIGINS`). eAgent itself serves plain HTTP and isn't meant to face the internet: put a TLS reverse
proxy in front of it that passes **only `/averato-agent/`**, and set `EAGENT_AVERATO_URL` to its address. With Caddy:

```
agents.example.com {
    handle /averato-agent/* {
        reverse_proxy 127.0.0.1:8080
    }
    handle {
        respond 404
    }
}
```

**In a group chat and a call** (version 2.1, with the companion):
- **Adding it:** the person who paired the agent adds it to a group. It reads the group's messages and answers when
  it's addressed, by its tag (such as P-301), its name, or "agent".
- **Listening to a call:** with **Let it listen**, it hears the call. The call's audio goes only from the owner's
  phone to the companion, which transcribes it with a speech-to-text server (`WHISPER_URL`) and keeps the text, not
  the audio.
- **Weighing in:** after a quiet moment it checks what was said against its readings, history and documents. It
  speaks only when that helps: an analysis, or a **proposal** that the owner approves or rejects in the chat. An
  approved proposal is followed through: it checks the readings again and says whether it worked.
- **The demo:** [examples/averato-call-demo](examples/averato-call-demo), with a pump in a reactor room.

**Either way:**
- **A message** runs as a job of the instance, in a conversation of its own, so it keeps its context. An answer
  within 20 seconds comes back at once; a longer one as soon as it's ready. A message sent twice runs once. At most
  30 messages a minute.
- **Notifications:** the instance's alerts and approval requests come into your own chat with the agent, unless the
  key or pairing is quiet (`/averato new Ivan quiet`). In that chat, `/notify` lists the groups you invited the agent
  into; `/notify group 2 on` sends them there too (everyone in the group sees them), `/notify here off` stops them in
  your chat. Only in your own chat: in a group anyone writes, and a member's name is only a name. One per alert in 5
  minutes, at most 20 a conversation an hour. A product decides which events are worth one (`notify_filters`, its
  extension). A key or pairing made with `"notify_for": ["pump-b", ...]` (the operator's API) gets those instances'
  notifications too: one chat for a product with an instance per component; `["*"]`: every instance, those made
  later too. `PATCH /api/profiles/<id>/averato-keys/<key>` with `{"notify_for": [...]}` changes it. With the companion, a closed app is woken.
- **Keys and pairings** are listed, and revoked, with `/averato` and on the instance's page. Only a key's hash is
  kept; a pairing's secret is kept for the companion. Conversations are kept 30 days.

## API (most used)

Versioned under `/api/v1`; the whole API is described in OpenAPI 3 at
`GET /api/v1/openapi.json` (`apps/web/priv/openapi.json`; a test checks it
against the router). The earlier paths still work, with a `Deprecation`
header.

| Request | What |
|---|---|
| `PUT /api/v1/instances/:id` | create or change an instance (kind, metrics, tools, `mcp_tools`, `fast_path*`, `monitor`, `owner`, `depends_on`, `consults`) |
| `POST /api/v1/instances/:id/chat` | `{"message", "mode"?}` → reply, path (fast / deep), `run_id` |
| `POST /api/v1/instances/:id/feedback` | `{"run_id", "helpful"}` → the run's outcome |
| `GET /api/v1/instances/:id/procedures` | what the instance learned; `PUT …/:proc` to approve or retire |
| `GET /api/v1/stats` | the dashboard's figures (`window`, `instance`) |
| `GET /api/v1/alerts` | monitoring alerts; `POST …/:id/ack` |
| `GET /api/v1/approvals` | what waits for owners; `POST …/:id/approve` or `/reject` |
| `GET /api/v1/tools` | MCP servers and their tools; `POST` reconnects |
| `GET /api/v1/map` | instances, their health and owners, who depends on / consults whom |
| `GET /api/v1/knowledge/:domain/docs` | a domain's documents; `?q=` searches; `POST` creates (JSON or a file) |
| `PATCH /api/v1/knowledge/:domain/docs/:doc` | an edit (`section`, `find_replace`, `append`, `replace`); `GET …/versions`, `POST …/restore` |
| `GET /api/v1/instances/:id/commerce` | what an instance sells (catalog, stock, sales) and buys (purchases) |
| `GET /eagents` | the dashboard |

For other teams' services (client tokens, the API, recipes for component and device owners): [docs/owners-guide.md](docs/owners-guide.md).

Background on the agents layer: `apps/agents/README.md`; on learn:
`apps/learn/README.md`.

## Credits

eAgent stands on the work of others:

- **[agents.erl](https://github.com/arthurcolle/agents.erl)** by **Arthur M. Collé** (MIT): eAgent began from it.
  Its agents, tools and knowledge retrieval API were the starting point of `apps/agents` and `apps/models`.
- **[ErlVectorDB](https://github.com/Modzer0/Erlvectordb)** by the **ErlVectorDB Contributors**: eAgent's knowledge
  bases were first kept in it. It has since been replaced by `apps/vecstore`, written for eAgent, which still reads
  the stores ErlVectorDB wrote.
- **[alcove](https://github.com/msantos/alcove)** by **Michael Santos** (ISC): the sandbox confines every code run
  with it.
- **[BeamAI](https://github.com/TTalkPro/beamai)** (Apache-2.0): the MCP client in `apps/tools`.
- **[NCM](https://github.com/HazyResearch/ncm)** by HazyResearch (MIT): the local coarse-to-fine models in `apps/ncm`.

Licences and notices in full: [NOTICE](NOTICE).

## Licence

eAgent is licensed under the [Apache License 2.0](LICENSE). Copyright 2026 Quanterall. The third-party code it
contains keeps its own copyright and licence: see [NOTICE](NOTICE).

Contributions are welcome: [CONTRIBUTING.md](CONTRIBUTING.md). Security problems: please report them privately, as
[SECURITY.md](SECURITY.md) describes. Changes: [CHANGELOG.md](CHANGELOG.md).
