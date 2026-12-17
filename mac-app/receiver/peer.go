package main

import (
	"encoding/json"
	"math"
	"sync"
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
		if dc.Label() == "ctl" {
			p.control(dc)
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

// readAudio: RTP -> Opus decode (with FEC / PLC for lost packets) -> jitter ring.
func (p *Peer) readAudio(t *webrtc.TrackRemote) {
	dec, err := NewOpusDecoder()
	if err != nil {
		logf("opus: %v", err)
		return
	}
	defer dec.Close()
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
					p.jb.Push(dec.Decode(nil, frame, false)) // concealment
				}
				p.jb.Push(dec.Decode(pkt.Payload, frame, true)) // recover the frame right before this one
				p.st.Update(func(s *StatusData) { s.Lost += uint32(lost) })
			}
		}
		pcm := dec.Decode(pkt.Payload, 5760, false)
		if pcm == nil {
			continue
		}
		have, last, frame = true, pkt.SequenceNumber, len(pcm)
		peak := float32(0)
		for _, v := range pcm {
			peak = float32(math.Max(float64(peak), math.Abs(float64(v))))
		}
		p.st.Peak(peak)
		p.jb.Push(pcm)
	}
}

// control: phone -> Mac {live, gain, device}; Mac -> phone buffer stats twice a second.
func (p *Peer) control(dc *webrtc.DataChannel) {
	dc.OnMessage(func(m webrtc.DataChannelMessage) {
		var c struct {
			Live   *bool    `json:"live"`
			Gain   *float32 `json:"gain"`
			Device *string  `json:"device"`
		}
		if json.Unmarshal(m.Data, &c) != nil {
			return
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
				}{"stats", p.jb.Stats()})
				dc.SendText(string(b))
				time.Sleep(500 * time.Millisecond)
			}
		}()
	})
}
