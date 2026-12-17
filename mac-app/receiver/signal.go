package main

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

// Envelope is all the signaling server ever sees: room presence and opaque ciphertext.
type Envelope struct {
	T  string `json:"t"`            // "msg" | "peer"
	Up bool   `json:"up,omitempty"` // for "peer"
	IV string `json:"iv,omitempty"`
	CT string `json:"ct,omitempty"`
}

// Signal is the decrypted payload exchanged between Mac and phone.
type Signal struct {
	Type string `json:"type"` // "offer" | "answer" | "bye"
	SDP  string `json:"sdp,omitempty"`
}

// Box: AES-256-GCM, key = SHA-256("airmic/v1" || secret), additional data = room id.
// The pairing secret only travels in the QR code's URL fragment, so the server can't read or forge SDP.
type Box struct {
	aead cipher.AEAD
	room []byte
}

func NewBox(room, secret string) (*Box, error) {
	raw, err := base64.RawURLEncoding.DecodeString(secret)
	if err != nil || len(raw) < 16 {
		return nil, errors.New("bad pairing secret")
	}
	k := sha256.Sum256(append([]byte("airmic/v1"), raw...))
	blk, _ := aes.NewCipher(k[:])
	aead, _ := cipher.NewGCM(blk)
	return &Box{aead, []byte(room)}, nil
}

func (b *Box) Seal(s Signal) (Envelope, error) {
	pt, _ := json.Marshal(s)
	iv := make([]byte, 12)
	if _, err := rand.Read(iv); err != nil {
		return Envelope{}, err
	}
	ct := b.aead.Seal(nil, iv, pt, b.room)
	return Envelope{T: "msg", IV: base64.RawURLEncoding.EncodeToString(iv), CT: base64.RawURLEncoding.EncodeToString(ct)}, nil
}

func (b *Box) Open(e Envelope) (Signal, error) {
	var s Signal
	iv, err1 := base64.RawURLEncoding.DecodeString(e.IV)
	ct, err2 := base64.RawURLEncoding.DecodeString(e.CT)
	if err1 != nil || err2 != nil || len(iv) != 12 {
		return s, errors.New("malformed envelope")
	}
	pt, err := b.aead.Open(nil, iv, ct, b.room)
	if err != nil {
		return s, errors.New("decrypt failed (wrong key?)")
	}
	return s, json.Unmarshal(pt, &s)
}

// SignalClient keeps a reconnecting WebSocket to <server>/room/<room>?role=mac.
type SignalClient struct {
	url      string
	box      *Box
	onSignal func(Signal)
	onPeer   func(bool)
	onState  func(bool)
	mu       sync.Mutex
	conn     *websocket.Conn
}

func signalURL(server, room string) (string, error) {
	u, err := url.Parse(strings.TrimRight(server, "/"))
	if err != nil {
		return "", err
	}
	switch u.Scheme {
	case "https":
		u.Scheme = "wss"
	case "http":
		u.Scheme = "ws"
	}
	u.Path += "/room/" + room
	u.RawQuery = "role=mac"
	return u.String(), nil
}

func (c *SignalClient) Run() {
	backoff := 500 * time.Millisecond
	for {
		conn, _, err := websocket.DefaultDialer.Dial(c.url, nil)
		if err != nil {
			logf("signaling: %v (retry in %v)", err, backoff)
			time.Sleep(backoff)
			if backoff < 8*time.Second {
				backoff *= 2
			}
			continue
		}
		backoff = 500 * time.Millisecond
		c.mu.Lock()
		c.conn = conn
		c.mu.Unlock()
		c.onState(true)
		stop := make(chan struct{})
		go func() { // keepalive so idle proxies don't drop the socket
			t := time.NewTicker(20 * time.Second)
			defer t.Stop()
			for {
				select {
				case <-stop:
					return
				case <-t.C:
					c.mu.Lock()
					conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(5*time.Second))
					c.mu.Unlock()
				}
			}
		}()
		for {
			var e Envelope
			if err := conn.ReadJSON(&e); err != nil {
				break
			}
			switch e.T {
			case "peer":
				c.onPeer(e.Up)
			case "msg":
				if s, err := c.box.Open(e); err == nil {
					c.onSignal(s)
				} else {
					logf("signaling: dropped message: %v", err)
				}
			}
		}
		close(stop)
		c.mu.Lock()
		c.conn = nil
		c.mu.Unlock()
		conn.Close()
		c.onState(false)
		time.Sleep(backoff)
	}
}

func (c *SignalClient) Send(s Signal) error {
	e, err := c.box.Seal(s)
	if err != nil {
		return err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn == nil {
		return errors.New("signaling not connected")
	}
	return c.conn.WriteJSON(e)
}
