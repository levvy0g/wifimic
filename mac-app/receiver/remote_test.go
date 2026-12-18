package main

import (
	"encoding/binary"
	"encoding/json"
	"io"
	"math"
	"net"
	"path/filepath"
	"testing"
	"time"
)

func TestActionValidation(t *testing.T) {
	ok := []string{
		`{"a":"dictate"}`, `{"a":"send"}`, `{"a":"apps"}`, `{"a":"hello"}`,
		`{"a":"key","k":"escape"}`, `{"a":"click"}`, `{"a":"click","k":"right","n":2}`,
		`{"a":"move","x":3.5,"y":-2}`, `{"a":"scroll","x":0,"y":40}`,
		`{"a":"custom","i":3}`, `{"a":"app","id":"com.anthropic.claudefordesktop"}`,
	}
	bad := []string{
		`{"a":"type","k":"rm -rf"}`, `{"a":"key","k":"Esc; ls"}`, `{"a":"key","k":""}`,
		`{"a":"click","k":"middle"}`, `{"a":"custom","i":16}`, `{"a":"custom","i":-1}`,
		`{"a":"app","id":"../../etc"}`, `{"a":"app","id":"com.x y"}`, `{}`, `{"a":"shell"}`,
	}
	for _, s := range ok {
		var a Action
		if json.Unmarshal([]byte(s), &a) != nil || !a.valid() {
			t.Errorf("rejected %s", s)
		}
	}
	for _, s := range bad {
		var a Action
		if json.Unmarshal([]byte(s), &a) == nil && a.valid() {
			t.Errorf("accepted %s", s)
		}
	}
	// fields that don't belong to an action are dropped; deltas and click counts are clamped
	a := Action{A: "send", K: "x", ID: "y", X: 9}
	if !a.valid() || a != (Action{A: "send"}) {
		t.Errorf("send kept extra fields: %+v", a)
	}
	m := Action{A: "move", X: 1e9, Y: -1e9}
	if !m.valid() || m.X != 400 || m.Y != -400 {
		t.Errorf("move not clamped: %+v", m)
	}
	c := Action{A: "click", N: 50}
	if !c.valid() || c.N != 2 {
		t.Errorf("click count not clamped: %+v", c)
	}
}

func TestRate(t *testing.T) {
	r := &rate{limit: 12}
	n := 0
	for i := 0; i < 100; i++ {
		if r.allow() {
			n++
		}
	}
	if n != 12 {
		t.Fatalf("allowed %d in a burst, want 12", n)
	}
}

func TestTap(t *testing.T) {
	path := filepath.Join(t.TempDir(), "tap.sock")
	tap, err := StartTap(path)
	if err != nil {
		t.Fatal(err)
	}
	tap.Push([]float32{1, 2, 3}) // no reader yet: dropped, must not block
	c, err := net.Dial("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	time.Sleep(50 * time.Millisecond) // accept
	want := []float32{0.5, -0.25, 1}
	tap.Push(want)
	buf := make([]byte, 12)
	c.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := io.ReadFull(c, buf); err != nil {
		t.Fatal(err)
	}
	for i, w := range want {
		if g := math.Float32frombits(binary.LittleEndian.Uint32(buf[i*4:])); g != w {
			t.Fatalf("sample %d = %v, want %v", i, g, w)
		}
	}
	c.Close()
	time.Sleep(50 * time.Millisecond)
	for i := 0; i < 1000; i++ { // reader gone: pushes are dropped without blocking
		tap.Push(want)
	}
}
