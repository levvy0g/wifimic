package main

/*
#cgo CFLAGS: -O2 -I${SRCDIR}/third_party/opus/include -I${SRCDIR}/third_party/rnnoise/include
#cgo LDFLAGS: ${SRCDIR}/third_party/opus/lib/libopus.a ${SRCDIR}/third_party/rnnoise/lib/librnnoise.a -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -lm
#include <stdlib.h>
#include "jitter.h"
#include "denoise.h"
#include <opus/opus.h>
*/
import "C"

import (
	"errors"
	"unsafe"
)

const sampleRate = 48000

// Jitter wraps the C lock-free jitter ring that the CoreAudio render thread reads from.
type Jitter struct{ p *C.jb_t }

type JitterStats struct {
	FillMs    float64 `json:"bufferMs"`
	Underruns uint32  `json:"underruns"`
	Drops     uint32  `json:"drops"`
}

func NewJitter(targetMs, maxMs float64) *Jitter {
	return &Jitter{C.jb_new(sampleRate, C.double(targetMs), C.double(maxMs))}
}

func (j *Jitter) Push(pcm []float32) {
	if len(pcm) > 0 {
		C.jb_push(j.p, (*C.float)(unsafe.Pointer(&pcm[0])), C.int(len(pcm)))
	}
}
func (j *Jitter) SetGain(g float32) { C.jb_set_gain(j.p, C.float(g)) }
func (j *Jitter) SetLive(on bool) {
	v := 0
	if on {
		v = 1
	}
	C.jb_set_live(j.p, C.int(v))
}
func (j *Jitter) Stats() JitterStats {
	var s C.jb_stats_t
	C.jb_get_stats(j.p, &s)
	return JitterStats{float64(s.fill_frames) / 48, uint32(s.underruns), uint32(s.drops)}
}

// StartSink connects the jitter ring to an output: a CoreAudio device UID, or "null" (real-time pacing, no device).
func StartSink(j *Jitter, deviceUID string) error {
	if deviceUID == "null" {
		C.sink_null_start(j.p, sampleRate)
		return nil
	}
	uid := C.CString(deviceUID)
	defer C.free(unsafe.Pointer(uid))
	var buf [256]C.char
	if C.sink_coreaudio_start(j.p, uid, &buf[0], C.int(len(buf))) != 0 {
		return errors.New(C.GoString(&buf[0]))
	}
	return nil
}

func StopSinks() {
	C.sink_coreaudio_stop()
	C.sink_null_stop()
}

// OpusDecoder decodes mono 48 kHz Opus (libopus, statically linked).
type OpusDecoder struct {
	d   *C.OpusDecoder
	pcm [5760]float32 // 120 ms max frame
}

func NewOpusDecoder() (*OpusDecoder, error) {
	var e C.int
	d := C.opus_decoder_create(sampleRate, 1, &e)
	if e != C.OPUS_OK {
		return nil, errors.New(C.GoString(C.opus_strerror(e)))
	}
	return &OpusDecoder{d: d}, nil
}

// Decode a packet. fec=true recovers the *previous* (lost) frame from this packet's in-band FEC.
// data=nil runs packet-loss concealment for `frames` samples.
func (o *OpusDecoder) Decode(data []byte, frames int, fec bool) []float32 {
	var p *C.uchar
	if len(data) > 0 {
		p = (*C.uchar)(unsafe.Pointer(&data[0]))
	}
	f := 0
	if fec {
		f = 1
	}
	if frames <= 0 || frames > len(o.pcm) {
		frames = len(o.pcm)
	}
	n := C.opus_decode_float(o.d, p, C.opus_int32(len(data)), (*C.float)(unsafe.Pointer(&o.pcm[0])), C.int(frames), C.int(f))
	if n < 0 {
		return nil
	}
	return o.pcm[:int(n)]
}

// Samples in a packet (for sizing PLC/FEC of a lost packet).
func OpusPacketSamples(data []byte) int {
	if len(data) == 0 {
		return 960
	}
	n := C.opus_packet_get_nb_samples((*C.uchar)(unsafe.Pointer(&data[0])), C.opus_int32(len(data)), sampleRate)
	if n <= 0 {
		return 960
	}
	return int(n)
}

func (o *OpusDecoder) Close() { C.opus_decoder_destroy(o.d) }

// Denoiser is the RNNoise stage (denoise.c): fixed delay, click-free on/off. One per audio stream.
type Denoiser struct {
	d   *C.dn_t
	out [5760]float32
}

func NewDenoiser() *Denoiser {
	d := C.dn_new()
	if d == nil {
		return nil
	}
	return &Denoiser{d: d}
}

func (n *Denoiser) SetEnabled(on bool) {
	v := 0
	if on {
		v = 1
	}
	C.dn_set_enabled(n.d, C.int(v))
}

// Process returns len(pcm) samples (delayed by C.DN_LATENCY); the slice is reused by the next call.
func (n *Denoiser) Process(pcm []float32) []float32 {
	if len(pcm) == 0 || len(pcm) > len(n.out) {
		return pcm
	}
	C.dn_process(n.d, (*C.float)(unsafe.Pointer(&pcm[0])), C.int(len(pcm)), (*C.float)(unsafe.Pointer(&n.out[0])))
	return n.out[:len(pcm)]
}

func (n *Denoiser) Close() { C.dn_free(n.d) }
