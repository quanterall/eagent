# A pump's owner agent in a group call: the reactor-room demo

Act 4 of the demo video. In TechUPGRADE's reactor room a reactor switch hangs:
1. **The call:** the technician (Ivan) and the senior engineer (Peter) talk in a group call in the Averato Messenger.
2. **The agent joins:** Peter adds the vacuum pump P-301's owner agent and asks it for the pump's state.
3. **It listens:** it hears the rest of the call (its audio, transcribed on his eagent's computer), and proposes what
   to do, from its readings, its history and its maintenance log.
4. **The decision:** Peter approves in the chat, Ivan frees the valve, and the agent confirms from the readings that
   it worked.

**Everything here is a demo copy with simulated readings** (`demo-p301`, `demo-xv307`, `demo-xv308`).
TechUPGRADE's real instances are not touched.

## What it needs

- **eagent 0.3 or later**, and the companion `eagent-peer` with a speech-to-text server: `WHISPER_URL` (any
  OpenAI-compatible `/audio/transcriptions`, such as Whisper on a GPU) and `WHISPER_LANGUAGE=en`.
- **Two phones** in the Averato Messenger (the test city until averato.com has protocol 2.1): Peter's, which pairs
  the agent, and Ivan's.

## Setting it up

```sh
cd examples/averato-call-demo
export EAGENT_URL=http://127.0.0.1:8080 EAGENT_API_TOKEN=...      # or EAGENT_TOKEN_FILE
./demo.py setup     # the three instances, the maintenance log, 30 past switches as history
```

Then:
1. On **Peter's phone**: Chats → 🤖 AI agent → **On my computer**, name it "P-301", and copy the pairing code. Pair
   it with the demo pump: `eagent`, then `/use demo-p301` and `/averato pair AV2-…`.
2. Make a **group** with Peter and Ivan (Chats → New group). Open its members, then **🤖 Add my agent**.

## Running it

| | who | what |
|---|---|---|
| 1 | you | `./demo.py run`: the switch hangs (XV-308 stuck at 62 %, PT-101 near 0.55 bar(a)). Leave it running. |
| 2 | Ivan | writes or says in the group: the switch is hanging, PT-101 stuck at 0.55, the pump sounds normal |
| 3 | Peter | "P-301, what's your state?": the agent answers from its readings (it's addressed by its tag, P-301) |
| 4 | Peter | starts a group call and taps **🎧 Let P-301 listen**; both see the banner |
| 5 | both | talk it over (what happened in October, whether to switch anyway) |
| 6 | the agent | after a quiet moment, an analysis and a **proposal** card |
| 7 | Peter | **Approve** |
| 8 | you | `./demo.py fix`: Ivan cycles XV-308 on the panel; PT-101 falls below 0.2 bar(a) in about 2.5 minutes |
| 9 | the agent | three minutes after the approval, it checks the readings and says whether it worked |

`./demo.py teardown` removes the three instances.

**What the agent keeps:** the transcript of what it heard, in the conversation on this computer, for 30 days. Not the
audio: each sentence is transcribed and dropped.
