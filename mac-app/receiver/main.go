// airmic-receiver: receives the phone's Opus track over LAN WebRTC and plays it into "AirMic Feed".
// Talks to its host app over stdout (JSON lines) and logs to stderr.
package main

import (
	"bufio"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"sync"
	"syscall"
	"time"
)

func logf(format string, a ...any) { fmt.Fprintf(os.Stderr, "airmic: "+format+"\n", a...) }

// StatusData is what the menu bar app renders.
type StatusData struct {
	Ev        string  `json:"ev"`
	Signaling bool    `json:"signaling"`
	PhoneUp   bool    `json:"phoneOnline"`
	Peer      string  `json:"peer"` // WebRTC connection state
	Device    string  `json:"device"`
	Live      bool    `json:"live"`
	Gain      float32 `json:"gain"`
	Level     float32 `json:"level"`
	Lost      uint32  `json:"lostPackets"`
	Output    bool    `json:"output"`   // audio device open
	Clean     bool    `json:"clean"`    // RNNoise on
	Controls  bool    `json:"controls"` // remote controls allowed
	JitterStats
}

type Status struct {
	mu   sync.Mutex
	d    StatusData
	peak float32
	out  *json.Encoder
}

func (s *Status) Update(f func(*StatusData)) { s.mu.Lock(); f(&s.d); s.mu.Unlock() }
func (s *Status) Peak(p float32) {
	s.mu.Lock()
	if p > s.peak {
		s.peak = p
	}
	s.mu.Unlock()
}

func (s *Status) emit(v any) { s.mu.Lock(); s.out.Encode(v); s.mu.Unlock() }

func (s *Status) loop(jb *Jitter) {
	for range time.Tick(100 * time.Millisecond) {
		s.mu.Lock()
		s.d.Level = max(s.peak*s.d.Gain, s.d.Level*0.6)
		if s.d.Level < 1e-4 {
			s.d.Level = 0
		}
		s.peak = 0
		s.d.JitterStats = jb.Stats()
		s.d.Ev = "status"
		s.out.Encode(s.d)
		s.mu.Unlock()
	}
}

func randToken(n int, enc func([]byte) string) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return enc(b)
}

func main() {
	server := flag.String("server", "https://airmic.example.pages.dev", "web + signaling base URL")
	device := flag.String("device", "AirMicFeed_UID", `CoreAudio output device UID, or "null" for no device`)
	latency := flag.Float64("latency", 40, "jitter buffer target (ms)")
	maxLatency := flag.Float64("max-latency", 120, "trim buffered audio above this (ms)")
	room := flag.String("room", "", "fixed room id (default: random per launch)")
	key := flag.String("key", "", "fixed pairing secret (default: random per launch)")
	exitOnEOF := flag.Bool("exit-on-stdin-eof", false, "exit when stdin closes (set by the menu bar app)")
	clean := flag.Bool("clean", false, "start with RNNoise cleaning on")
	tapPath := flag.String("tap", "", "Unix socket path for the audio tap (AirMic Dictate)")
	flag.Parse()

	if *room == "" {
		*room = randToken(10, roomAlphabet)
	}
	if *key == "" {
		*key = randToken(16, base64.RawURLEncoding.EncodeToString)
	}
	box, err := NewBox(*room, *key)
	if err != nil {
		logf("%v", err)
		os.Exit(2)
	}

	jb := NewJitter(*latency, *maxLatency)
	jb.SetGain(1)
	st := &Status{out: json.NewEncoder(os.Stdout), d: StatusData{Peer: "waiting", Gain: 1}}
	st.emit(map[string]string{"ev": "pair", "url": strings.TrimRight(*server, "/") + "/#r=" + *room + "&k=" + *key,
		"room": *room})

	// A missing output device (driver not installed yet, coreaudiod restarting) must not block pairing:
	// keep signaling up and retry the device until it appears.
	go func() {
		reported := ""
		for {
			err := StartSink(jb, *device)
			if err == nil {
				st.Update(func(s *StatusData) { s.Output = true })
				if reported != "" {
					st.emit(map[string]string{"ev": "error", "message": ""})
				}
				return
			}
			if err.Error() != reported {
				reported = err.Error()
				logf("%v (retrying)", err)
				st.emit(map[string]string{"ev": "error", "message": reported})
			}
			time.Sleep(2 * time.Second)
		}
	}()
	defer StopSinks()
	go st.loop(jb)

	peer := &Peer{api: newAPI(), jb: jb, st: st}
	peer.SetClean(*clean)
	if *tapPath != "" {
		if peer.tap, err = StartTap(*tapPath); err != nil {
			logf("audio tap: %v", err)
		}
	}
	peer.onAction = func(a Action) {
		if a.A != "move" && a.A != "scroll" {
			logf("remote action: %s", a.A)
		}
		st.emit(struct {
			Ev string `json:"ev"`
			Action
		}{"action", a})
	}
	wsURL, err := signalURL(*server, *room)
	if err != nil {
		logf("bad -server: %v", err)
		os.Exit(2)
	}
	var sig *SignalClient
	sig = &SignalClient{
		url: wsURL,
		box: box,
		onState: func(up bool) {
			st.Update(func(s *StatusData) { s.Signaling = up })
			logf("signaling %s", map[bool]string{true: "connected", false: "disconnected"}[up])
		},
		onPeer: func(up bool) { st.Update(func(s *StatusData) { s.PhoneUp = up }) },
		onSignal: func(s Signal) {
			switch s.Type {
			case "offer":
				answer, err := peer.HandleOffer(s.SDP)
				if err != nil {
					logf("offer: %v", err)
					return
				}
				if err := sig.Send(Signal{Type: "answer", SDP: answer}); err != nil {
					logf("send answer: %v", err)
				}
			case "bye":
				peer.Close()
			}
		},
	}
	go sig.Run()

	quit := make(chan os.Signal, 1)
	signal.Notify(quit, syscall.SIGINT, syscall.SIGTERM)
	// Commands from the menu bar app, one JSON object per line on stdin:
	//   {"cmd":"clean","on":true}     RNNoise on/off
	//   {"cmd":"controls","on":true}  allow remote controls from the phone
	//                                 ("on":false,"why":"accessibility": wanted, but not permitted yet)
	//   {"cmd":"phone","msg":{...}}   forward a message to the phone's controls channel
	go func() {
		sc := bufio.NewScanner(os.Stdin)
		sc.Buffer(make([]byte, 64<<10), 128<<10)
		for sc.Scan() {
			var c struct {
				Cmd string          `json:"cmd"`
				On  bool            `json:"on"`
				Why string          `json:"why"`
				Msg json.RawMessage `json:"msg"`
			}
			if json.Unmarshal(sc.Bytes(), &c) != nil {
				continue
			}
			switch c.Cmd {
			case "clean":
				peer.SetClean(c.On)
			case "controls":
				why := ""
				if !c.On && c.Why == "accessibility" {
					why = c.Why
				}
				peer.SetControls(c.On, why)
			case "phone":
				peer.SendToPhone(c.Msg)
			}
		}
		if *exitOnEOF {
			quit <- syscall.SIGTERM
		}
	}()
	<-quit
	peer.Close()
}

// roomAlphabet maps each random byte to one of 32 unambiguous characters (256 % 32 == 0: unbiased).
func roomAlphabet(b []byte) string {
	const a = "abcdefghijkmnpqrstuvwxyz23456789" // no l/o/0/1
	out := make([]byte, len(b))
	for i, c := range b {
		out[i] = a[int(c)%len(a)]
	}
	return string(out)
}
