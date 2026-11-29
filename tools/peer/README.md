# eagent-peer: chat with eagent's instances from your phone, with no public address

The companion for the Averato Messenger's peer protocol (version 2). It runs beside eagent on the same computer and
carries each paired chat over a direct, encrypted WebRTC data channel to the person's phone. It needs no open
port, no domain and no certificate. Pair an instance first: `/averato pair <code>` in eagent's prompt, with the
code the messenger shows under **On my computer**.

```sh
docker build -t eagent-peer tools/peer
docker run -d --network host -e EAGENT_URL=http://127.0.0.1:8080 -e EAGENT_API_TOKEN=... eagent-peer
```

or, with the quickstart: `docker compose --profile averato up -d`.

| setting | |
|---|---|
| `EAGENT_URL` | eagent, default `http://127.0.0.1:8080` |
| `EAGENT_API_TOKEN` or `EAGENT_TOKEN_FILE` | the operator's token: it reads the pairings |
| `AVERATO_RV_URL` | the meeting point, default `wss://averato.com/ws/rv`; the test city: `wss://test-city.averato.com/ws/rv` |

**How it works.**
- **Meeting:** for each pairing it joins Averato's meeting point under the day's meeting ID, computed from the
  pairing secret, as the phone does. It answers the phone's offer once the phone's fingerprint proof checks out,
  and proves its own.
- **Messages:** what the phone says goes to eagent's Averato API on this computer, as the pairing's key. eagent's
  answers, alerts and approval requests go back over the channel.
- **Away:** when the phone is away and a reply is waiting, it sends a wake.

Run it with `--network host`: the host's IPv6, and no extra NAT, give the phone its best chance of a direct
connection.

**Testing.**
- `go test ./...` checks the protocol against values from Averato's reference agent.
- `eagent-peer test-phone` plays the phone through a real meeting point: it shows a pairing code, waits for the
  agent, makes the offer, checks the agent's proof, and chats. Pair the code it prints with an instance, start the
  companion, and it ends with `PASSED`.
