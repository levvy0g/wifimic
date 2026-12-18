package main

import (
	"encoding/json"
	"math"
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

// Peer owns the current phone connection; a new offer replaces it (reconnects, page reloads).
type Peer struct {
	api *webrtc.API
	jb  *Jitter
	st  *Status
	mu  sync.Mutex
	pc  *webrtc.PeerConnection

	clean    atomic.Bool        // RNNoise on/off (phone toggle or Mac menu)
	controls atomic.Bool        // remote Dictate/Send allowed (Mac menu only)
	onAction func(name string) // called for an allowed remote action
}

// SetClean switches the RNNoise stage; it takes effect within one packet, crossfaded.
func (p *Peer) SetClean(on bool) {
	p.clean.Store(on)
	p.st.Update(func(s *StatusData) { s.Clean = on })
}

// SetControls allows or refuses remote actions from the phone. Only the Mac side can turn this on.
func (p *Peer) SetControls(on bool) {
	p.controls.Store(on)
	p.st.Update(func(s *StatusData) { s.Controls = on })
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
	pc, err := p.api.NewPeerConnection(webrtc.Configuration{}) // LAN only: host candidates, no STUN/TURN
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
	if err := pc.SetLocalDescription(answer); err != nil {
		pc.Close()
		return "", err
	}
	select { // host candidates gather in milliseconds; don't hang on odd interfaces
	case <-gathered:
	case <-time.After(2 * time.Second):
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
					Clean    bool `json:"clean"`
					Controls bool `json:"controls"`
				}{"stats", p.jb.Stats(), p.clean.Load(), p.controls.Load()})
				dc.SendText(string(b))
				time.Sleep(500 * time.Millisecond)
			}
		}()
	})
}

// actions: phone -> Mac {"a": "dictate" | "send"} on the "controls" channel. Ignored unless the user
// turned on Remote Controls in the Mac menu; at most 4 per second, so a stuck button can't flood keys.
func (p *Peer) actions(dc *webrtc.DataChannel) {
	var mu sync.Mutex
	var recent []time.Time
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		var c struct {
			A string `json:"a"`
		}
		if json.Unmarshal(m.Data, &c) != nil || (c.A != "dictate" && c.A != "send") {
			return
		}
		if !p.controls.Load() || p.onAction == nil {
			return
		}
		mu.Lock()
		now := time.Now()
		for len(recent) > 0 && now.Sub(recent[0]) > time.Second {
			recent = recent[1:]
		}
		if len(recent) >= 4 {
			mu.Unlock()
			return
		}
		recent = append(recent, now)
		mu.Unlock()
		p.onAction(c.A)
	})
}
