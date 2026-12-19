package main

import (
	"encoding/json"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/pion/webrtc/v4"
)

// connect runs a phone stand-in against Peer.HandleOffer with the given ICE servers on both sides.
func connect(t *testing.T, servers []webrtc.ICEServer) (offer, answer string, took time.Duration, pair *webrtc.ICECandidatePair) {
	t.Helper()
	old := iceServers
	iceServers = servers
	defer func() { iceServers = old }()
	peer := &Peer{api: newAPI(), jb: NewJitter(40, 120), st: &Status{out: json.NewEncoder(io.Discard)}}
	defer peer.Close()

	phone, err := newAPI().NewPeerConnection(webrtc.Configuration{ICEServers: servers})
	if err != nil {
		t.Fatal(err)
	}
	defer phone.Close()
	if _, err := phone.CreateDataChannel("ctl", nil); err != nil {
		t.Fatal(err)
	}
	up := make(chan struct{})
	phone.OnConnectionStateChange(func(s webrtc.PeerConnectionState) {
		if s == webrtc.PeerConnectionStateConnected {
			close(up)
		}
	})
	o, err := phone.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	gathered := webrtc.GatheringCompletePromise(phone)
	if err := phone.SetLocalDescription(o); err != nil {
		t.Fatal(err)
	}
	select {
	case <-gathered:
	case <-time.After(3 * time.Second):
	}
	offer = phone.LocalDescription().SDP
	t0 := time.Now()
	if answer, err = peer.HandleOffer(offer); err != nil {
		t.Fatal(err)
	}
	took = time.Since(t0)
	if err := phone.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: answer}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-up:
	case <-time.After(10 * time.Second):
		t.Fatal("phone and Mac did not connect")
	}
	if pair, err = phone.SCTP().Transport().ICETransport().GetSelectedCandidatePair(); err != nil || pair == nil {
		t.Fatalf("no selected pair: %v", err)
	}
	return
}

func direct(c *webrtc.ICECandidate) bool { // prflx: a local address learned from the packet itself
	return c.Typ == webrtc.ICECandidateTypeHost || c.Typ == webrtc.ICECandidateTypePrflx
}

// With STUN both sides offer a public address, and the local one still wins on the same network.
func TestSTUNAndLocalPreference(t *testing.T) {
	offer, answer, took, pair := connect(t, iceServers)
	if !direct(pair.Local) || !direct(pair.Remote) {
		t.Errorf("same network must use local addresses, got %s <-> %s", pair.Local.Typ, pair.Remote.Typ)
	}
	if !strings.Contains(answer, " typ host") {
		t.Error("answer has no local address")
	}
	if took > gatherMax+500*time.Millisecond {
		t.Errorf("answer took %v", took)
	}
	t.Logf("answer in %v, selected %s <-> %s", took.Round(time.Millisecond), pair.Local.Typ, pair.Remote.Typ)
	if !strings.Contains(offer, " typ srflx") && !strings.Contains(answer, " typ srflx") {
		t.Skip("STUN unreachable from here (offline or UDP blocked)")
	}
	if !strings.Contains(answer, " typ srflx") {
		t.Error("answer has no public (srflx) address")
	}
}

// Blocked STUN must neither break nor stall a connection on the same Wi-Fi.
func TestBlockedSTUNStillConnects(t *testing.T) {
	_, answer, took, _ := connect(t, []webrtc.ICEServer{{URLs: []string{"stun:192.0.2.1:3478"}}}) // TEST-NET: never answers
	if strings.Contains(answer, " typ srflx") {
		t.Error("unexpected public address")
	}
	if took > gatherMax+500*time.Millisecond {
		t.Errorf("blocked STUN delayed the answer by %v", took)
	}
	t.Logf("answer in %v", took.Round(time.Millisecond))
}
