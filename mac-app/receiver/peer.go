package main

import (
	"encoding/json"
	"math"
	"regexp"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/ice/v4"
	"github.com/pion/interceptor"
	"github.com/pion/webrtc/v4"
)

// Opus fmtp we answer with: the phone's encoder follows the receiver's parameters.
const opusFmtp = "minptime=10;useinbandfec=1;usedtx=0;stereo=0;sprop-stereo=0;maxaveragebitrate=96000"

func newAPI() *webrtc.API {
	m := &webrtc.MediaEngine{}
	if err := m.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{MimeType: webrtc.MimeTypeOpus, ClockRate: 48000, Channels: 2, SDPFmtpLine: opusFmtp},
		PayloadType:        111,
	}, webrtc.RTPCodecTypeAudio); err != nil {
		panic(err)
	}
	ir := &interceptor.Registry{}
	_ = webrtc.ConfigureRTCPReports(ir)

	se := webrtc.SettingEngine{}
	se.SetICEMulticastDNSMode(ice.MulticastDNSModeQueryOnly) // resolve the phone's "<uuid>.local" host candidates
	se.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeUDP4})
	se.SetICETimeouts(3*time.Second, 8*time.Second, time.Second)
	return webrtc.NewAPI(webrtc.WithMediaEngine(m), webrtc.WithInterceptorRegistry(ir), webrtc.WithSettingEngine(se))
}

// On the same Wi-Fi the phone connects by local (host) address, which ICE ranks first. STUN adds this Mac's
// public address so the two can also meet across networks. No TURN relay: audio is always phone to Mac.
var iceServers = []webrtc.ICEServer{{URLs: []string{"stun:stun.cloudflare.com:3478", "stun:stun.l.google.com:19302"}}}

const (
	gatherMax   = 1500 * time.Millisecond // answer anyway when STUN is blocked or slow
	gatherGrace = 100 * time.Millisecond  // after the first public address, for the remaining ones
)

// Peer owns the current phone connection; a new offer replaces it (reconnects, page reloads).
type Peer struct {
	api *webrtc.API
	jb  *Jitter
	st  *Status
	mu  sync.Mutex
	pc  *webrtc.PeerConnection

	clean    atomic.Bool         // RNNoise on/off (phone toggle or Mac menu)
	controls atomic.Bool         // remote controls allowed (Mac menu only)
	ctlWhy   atomic.Value        // why controls are off although wanted ("accessibility"), for the phone
	onAction func(a Action)      // called for an allowed, validated remote action
	tap      *Tap                // audio for AirMic Dictate (nil: no tap)
	ccMu     sync.Mutex          //
	cc       *webrtc.DataChannel // current "controls" channel, for Mac -> phone messages
}

// SendToPhone forwards a message from the Mac app (dictation text, app list, button labels) to the
// phone's controls channel. Only while remote controls are on.
func (p *Peer) SendToPhone(msg []byte) {
	if !p.controls.Load() || len(msg) == 0 || len(msg) > 64<<10 {
		return
	}
	p.ccMu.Lock()
	cc := p.cc
	p.ccMu.Unlock()
	if cc != nil && cc.ReadyState() == webrtc.DataChannelStateOpen {
		cc.SendText(string(msg))
	}
}

// SetClean switches the RNNoise stage; it takes effect within one packet, crossfaded.
func (p *Peer) SetClean(on bool) {
	p.clean.Store(on)
	p.st.Update(func(s *StatusData) { s.Clean = on })
}

// SetControls allows or refuses remote actions from the phone. Only the Mac side can turn this on.
// why says what blocks them when the user turned them on ("accessibility"), "" otherwise.
func (p *Peer) SetControls(on bool, why string) {
	p.controls.Store(on)
	p.ctlWhy.Store(why)
	p.st.Update(func(s *StatusData) { s.Controls = on })
}

func (p *Peer) why() string {
	w, _ := p.ctlWhy.Load().(string)
	return w
}

func (p *Peer) Close() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.pc != nil {
		p.pc.Close()
		p.pc = nil
	}
	p.jb.SetLive(false)
}

func (p *Peer) HandleOffer(sdp string) (string, error) {
	p.Close()
	pc, err := p.api.NewPeerConnection(webrtc.Configuration{ICEServers: iceServers})
	if err != nil {
		return "", err
	}
	pc.OnTrack(func(t *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		if t.Kind() == webrtc.RTPCodecTypeAudio {
			go p.readAudio(t)
		}
	})
	pc.OnDataChannel(func(dc *webrtc.DataChannel) {
		switch dc.Label() {
		case "ctl":
			p.control(dc)
		case "controls":
			p.actions(dc)
		}
	})
	pc.OnConnectionStateChange(func(s webrtc.PeerConnectionState) {
		p.st.Update(func(s2 *StatusData) { s2.Peer = s.String() })
		logf("phone: %s", s)
		if s != webrtc.PeerConnectionStateConnected {
			p.jb.SetLive(false)
			p.st.Update(func(s2 *StatusData) { s2.Live = false })
		}
	})
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: sdp}); err != nil {
		pc.Close()
		return "", err
	}
	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		pc.Close()
		return "", err
	}
	gathered := webrtc.GatheringCompletePromise(pc)
	public := make(chan struct{}, 1)
	pc.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c != nil && c.Typ == webrtc.ICECandidateTypeSrflx {
			select {
			case public <- struct{}{}:
			default:
			}
		}
	})
	if err := pc.SetLocalDescription(answer); err != nil {
		pc.Close()
		return "", err
	}
	select {
	case <-gathered:
	case <-public:
		select {
		case <-gathered:
		case <-time.After(gatherGrace):
		}
	case <-time.After(gatherMax):
	}
	p.mu.Lock()
	p.pc = pc
	p.mu.Unlock()
	return pc.LocalDescription().SDP, nil
}

// readAudio: RTP -> Opus decode (with FEC / PLC for lost packets) -> RNNoise stage -> jitter ring.
func (p *Peer) readAudio(t *webrtc.TrackRemote) {
	dec, err := NewOpusDecoder()
	if err != nil {
		logf("opus: %v", err)
		return
	}
	defer dec.Close()
	den := NewDenoiser()
	if den == nil {
		logf("rnnoise: cannot create")
		return
	}
	defer den.Close()
	cleanOn := false
	push := func(pcm []float32) []float32 {
		if on := p.clean.Load(); on != cleanOn {
			cleanOn = on
			den.SetEnabled(on)
		}
		out := den.Process(pcm)
		p.jb.Push(out)
		p.tap.Push(out)
		return out
	}
	var last uint16
	have, frame := false, 960
	for {
		pkt, _, err := t.ReadRTP()
		if err != nil {
			return
		}
		if have {
			diff := pkt.SequenceNumber - last // uint16 wraps correctly
			if diff == 0 || diff > 0x8000 {
				continue // duplicate or late packet
			}
			if lost := int(diff) - 1; lost > 0 && lost < 50 {
				for i := 0; i < lost-1 && i < 5; i++ {
					push(dec.Decode(nil, frame, false)) // concealment
				}
				push(dec.Decode(pkt.Payload, frame, true)) // recover the frame right before this one
				p.st.Update(func(s *StatusData) { s.Lost += uint32(lost) })
			}
		}
		pcm := dec.Decode(pkt.Payload, 5760, false)
		if pcm == nil {
			continue
		}
		have, last, frame = true, pkt.SequenceNumber, len(pcm)
		out := push(pcm)
		peak := float32(0)
		for _, v := range out {
			peak = float32(math.Max(float64(peak), math.Abs(float64(v))))
		}
		p.st.Peak(peak)
	}
}

// control: phone -> Mac {live, gain, device, clean}; Mac -> phone stats twice a second
// (buffer, and the clean/controls state, so the phone shows what the Mac menu set).
func (p *Peer) control(dc *webrtc.DataChannel) {
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		var c struct {
			Live   *bool    `json:"live"`
			Gain   *float32 `json:"gain"`
			Device *string  `json:"device"`
			Clean  *bool    `json:"clean"`
		}
		if json.Unmarshal(m.Data, &c) != nil {
			return
		}
		if c.Clean != nil {
			p.SetClean(*c.Clean)
		}
		p.st.Update(func(s *StatusData) {
			if c.Live != nil {
				s.Live = *c.Live
				p.jb.SetLive(*c.Live)
			}
			if c.Gain != nil && *c.Gain >= 0.25 && *c.Gain <= 4 {
				s.Gain = *c.Gain
				p.jb.SetGain(*c.Gain)
			}
			if c.Device != nil && len(*c.Device) < 64 {
				s.Device = *c.Device
			}
		})
	})
	dc.OnOpen(func() {
		go func() {
			for dc.ReadyState() == webrtc.DataChannelStateOpen {
				b, _ := json.Marshal(struct {
					T string `json:"t"`
					JitterStats
					Clean       bool   `json:"clean"`
					Controls    bool   `json:"controls"`
					ControlsWhy string `json:"controlsWhy,omitempty"`
				}{"stats", p.jb.Stats(), p.clean.Load(), p.controls.Load(), p.why()})
				dc.SendText(string(b))
				time.Sleep(500 * time.Millisecond)
			}
		}()
	})
}

// Action is one remote control from the phone, after validation. The Mac app maps it to events.
type Action struct {
	A  string  `json:"a"`
	K  string  `json:"k,omitempty"`  // key name (key), button (click: "left" / "right")
	X  float64 `json:"x,omitempty"`  // pointer / scroll delta
	Y  float64 `json:"y,omitempty"`  //
	I  int     `json:"i,omitempty"`  // custom button index
	N  int     `json:"n,omitempty"`  // click count
	ID string  `json:"id,omitempty"` // app bundle id
}

var (
	keyName  = regexp.MustCompile(`^[a-z0-9]{1,16}$`)
	bundleID = regexp.MustCompile(`^[A-Za-z0-9._-]{1,200}$`)
)

func clampDelta(v float64) (float64, bool) {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return 0, false
	}
	return math.Max(-400, math.Min(400, v)), true
}

// valid checks the shape of an action; the Mac app also only acts on names it knows.
func (a *Action) valid() bool {
	switch a.A {
	case "dictate", "send", "apps", "hello":
		*a = Action{A: a.A}
	case "key":
		if !keyName.MatchString(a.K) {
			return false
		}
		*a = Action{A: a.A, K: a.K}
	case "click":
		if a.K != "" && a.K != "left" && a.K != "right" {
			return false
		}
		n := min(max(a.N, 1), 2)
		*a = Action{A: a.A, K: a.K, N: n}
	case "move", "scroll":
		x, okx := clampDelta(a.X)
		y, oky := clampDelta(a.Y)
		if !okx || !oky {
			return false
		}
		*a = Action{A: a.A, X: x, Y: y}
	case "custom":
		if a.I < 0 || a.I > 15 {
			return false
		}
		*a = Action{A: a.A, I: a.I}
	case "app":
		if !bundleID.MatchString(a.ID) {
			return false
		}
		*a = Action{A: a.A, ID: a.ID}
	default:
		return false
	}
	return true
}

// rate is a sliding one-second window.
type rate struct {
	mu     sync.Mutex
	recent []time.Time
	limit  int
}

func (r *rate) allow() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	for len(r.recent) > 0 && now.Sub(r.recent[0]) > time.Second {
		r.recent = r.recent[1:]
	}
	if len(r.recent) >= r.limit {
		return false
	}
	r.recent = append(r.recent, now)
	return true
}

// actions: phone -> Mac remote controls on the "controls" channel, and Mac -> phone replies (SendToPhone).
// Ignored unless the user turned on Remote controls in the Mac menu. Rate-limited so a stuck button
// can't flood the Mac: 12 key-like actions and 200 pointer moves per second.
func (p *Peer) actions(dc *webrtc.DataChannel) {
	p.ccMu.Lock()
	p.cc = dc
	p.ccMu.Unlock()
	keys, pointer := &rate{limit: 12}, &rate{limit: 200}
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		var a Action
		if len(m.Data) > 1024 || json.Unmarshal(m.Data, &a) != nil || !a.valid() {
			return
		}
		if !p.controls.Load() || p.onAction == nil {
			return
		}
		r := keys
		if a.A == "move" || a.A == "scroll" {
			r = pointer
		}
		if r.allow() {
			p.onAction(a)
		}
	})
}
