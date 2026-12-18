package main

import (
	"encoding/binary"
	"io"
	"math"
	"net"
	"os"
	"sync"
	"time"
)

// Tap streams the decoded (and, with AI Clean on, cleaned) 48 kHz mono audio to the menu bar app over a
// Unix socket, for AirMic Dictate. Raw little-endian float32 samples, no header. One reader at a time;
// audio flows only while it is connected, and a slow reader loses audio instead of stalling playback.
type Tap struct {
	mu sync.Mutex
	ch chan []float32
}

// StartTap listens on path (inside the app's 0700 support folder) and makes the socket owner-only.
func StartTap(path string) (*Tap, error) {
	os.Remove(path)
	ln, err := net.Listen("unix", path)
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		ln.Close()
		return nil, err
	}
	t := &Tap{}
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			ch := make(chan []float32, 100) // 2 s of 20 ms packets
			t.mu.Lock()
			if t.ch != nil {
				close(t.ch) // a new reader replaces the old one
			}
			t.ch = ch
			t.mu.Unlock()
			go t.serve(c, ch)
		}
	}()
	return t, nil
}

func (t *Tap) serve(c net.Conn, ch chan []float32) {
	defer c.Close()
	go func() { io.Copy(io.Discard, c); t.drop(ch) }() // reader hung up
	var buf []byte
	for pcm := range ch {
		buf = buf[:0]
		for _, v := range pcm {
			buf = binary.LittleEndian.AppendUint32(buf, math.Float32bits(v))
		}
		c.SetWriteDeadline(time.Now().Add(time.Second))
		if _, err := c.Write(buf); err != nil {
			t.drop(ch)
			return
		}
	}
}

func (t *Tap) drop(ch chan []float32) {
	t.mu.Lock()
	if t.ch == ch {
		close(ch)
		t.ch = nil
	}
	t.mu.Unlock()
}

// Push copies pcm to the reader, if one is connected. Never blocks the audio path.
func (t *Tap) Push(pcm []float32) {
	if t == nil {
		return
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.ch == nil {
		return
	}
	select {
	case t.ch <- append([]float32(nil), pcm...):
	default:
	}
}
