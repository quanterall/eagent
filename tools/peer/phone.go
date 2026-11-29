package main

// test-phone: the messenger's side of the protocol, for testing the companion end to end through the real
// meeting point. It shows a pairing code (or takes one), waits for the agent, makes the offer, checks the
// agent's proof, and then chats: the agent's card, a message (ack and answer), the same message again (ack,
// no second answer), and a sync.
//
//	eagent-peer test-phone [code] [message]

import (
	"crypto/rand"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"time"

	"github.com/gorilla/websocket"
	"github.com/pion/webrtc/v4"
)

func testPhone(rv string, args []string) int {
	var k []byte
	if len(args) > 0 && args[0] != "" {
		var err error
		if k, err = parseCode(args[0]); err != nil {
			log.Print(err)
			return 2
		}
	} else {
		k = make([]byte, 16)
		_, _ = rand.Read(k)
	}
	text := "Hello from the test phone. What are you?"
	if len(args) > 1 {
		text = args[1]
	}
	fmt.Printf("pairing code: %s\n", codeOf(k))
	ws, _, err := websocket.DefaultDialer.Dial(rv, nil)
	if err != nil {
		log.Printf("meeting point: %v", err)
		return 1
	}
	defer ws.Close()
	meet := todayID(k)
	send := func(f any) { _ = ws.WriteJSON(f) }
	signal := func(p map[string]any) { send(map[string]any{"type": "signal", "token": meet, "payload": p}) }
	send(map[string]any{"type": "join", "tokens": meetIDs(k, time.Now())})
	signal(map[string]any{"type": "agent.hello"})

	got := make(chan map[string]any, 32)
	var pc *webrtc.PeerConnection
	var dc *webrtc.DataChannel
	link := fmt.Sprintf("link-%d", time.Now().UnixNano())
	offer := func() {
		if pc != nil {
			return
		}
		pc, _ = webrtc.NewPeerConnection(webrtc.Configuration{ICEServers: stun})
		pc.OnICECandidate(func(c *webrtc.ICECandidate) {
			if c != nil {
				signal(map[string]any{"type": "agent.ice", "link": link, "candidate": c.ToJSON()})
			}
		})
		ordered := true
		dc, _ = pc.CreateDataChannel("agent", &webrtc.DataChannelInit{Ordered: &ordered})
		dc.OnMessage(func(m webrtc.DataChannelMessage) {
			var x map[string]any
			if json.Unmarshal(m.Data, &x) == nil {
				got <- x
			}
		})
		dc.OnOpen(func() { got <- map[string]any{"type": "_open"} })
		o, _ := pc.CreateOffer(nil)
		_ = pc.SetLocalDescription(o)
		sdp := pc.LocalDescription().SDP
		signal(map[string]any{"type": "agent.offer", "link": link, "sdp": sdp, "auth": auth(k, "phone", link, sdp)})
		fmt.Println("phone: offer sent")
	}
	go func() {
		for {
			_, data, err := ws.ReadMessage()
			if err != nil {
				return
			}
			var f struct {
				Type    string `json:"type"`
				Payload setup  `json:"payload"`
			}
			if json.Unmarshal(data, &f) != nil {
				continue
			}
			switch {
			case f.Type == "here" || (f.Type == "signal" && f.Payload.Type == "agent.hello"):
				offer()
			case f.Type == "signal" && f.Payload.Type == "agent.answer" && f.Payload.Link == link:
				if f.Payload.Auth != auth(k, "agent", link, f.Payload.SDP) {
					fmt.Println("phone: the agent's fingerprint proof is WRONG")
					os.Exit(1)
				}
				fmt.Println("phone: the agent's answer, its fingerprint proved")
				_ = pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: f.Payload.SDP})
			case f.Type == "signal" && f.Payload.Type == "agent.ice" && f.Payload.Link == link && f.Payload.Candidate != nil:
				if pc != nil {
					_ = pc.AddICECandidate(*f.Payload.Candidate)
				}
			}
		}
	}()
	go func() {
		for range time.Tick(25 * time.Second) {
			_ = ws.WriteMessage(websocket.TextMessage, []byte("ping"))
		}
	}()

	deadline := time.After(5 * time.Minute)
	next := func(want string) map[string]any {
		for {
			select {
			case x := <-got:
				if x["type"] == want {
					return x
				}
				if x["type"] == "error" {
					fmt.Printf("phone: an error from the agent: %v\n", x)
				}
			case <-deadline:
				fmt.Printf("phone: no %q in time\n", want)
				os.Exit(1)
			}
		}
	}
	sendDC := func(o any) { b, _ := json.Marshal(o); _ = dc.SendText(string(b)) }

	next("_open")
	fmt.Println("phone: data channel open")
	card := next("agent")
	fmt.Printf("phone: the agent: %v (%v)\n", card["name"], card["title"])
	msg := map[string]any{"type": "message", "conversation": "c-phone-test",
		"message": map[string]any{"id": "m-1", "text": text, "at": time.Now().UTC().Format(time.RFC3339)},
		"from":    map[string]any{"name": "Test phone"}}
	sendDC(msg)
	ack := next("ack")
	fmt.Printf("phone: ack for %v\n", ack["id"])
	r := next("reply")
	fmt.Printf("phone: reply: %v\n", r["reply"].(map[string]any)["text"])
	sendDC(msg) // the same id again: acknowledged, not answered twice
	next("ack")
	sendDC(map[string]any{"type": "sync", "conversation": "c-phone-test"})
	rs := next("replies")
	n := len(rs["replies"].([]any))
	fmt.Printf("phone: sync: %d repl(ies)\n", n)
	if n != 1 {
		fmt.Println("phone: FAILED: the repeated message was answered again")
		return 1
	}
	fmt.Println("phone: PASSED")
	return 0
}
