// RNNoise stage for the 48 kHz mono stream: Opus decode -> dn_process -> jitter ring.
//
// Off: the input passes straight through, no added delay. On: the cleaned signal, DN_LATENCY samples
// (30 ms) behind. RNNoise runs all the time, so it is never cold when switched on. A switch crossfades
// between the two over DN_FADE samples: the output stays continuous (no click), and the 30 ms step in
// delay is heard once as a short repeat (on) or skip (off) of the crossfaded audio.
#pragma once

#define DN_FRAME   480   // RNNoise frame: 10 ms at 48 kHz
#define DN_FADE    480   // on/off crossfade length
#define DN_LATENCY 1440  // delay of the cleaned signal: 480 frame buffering + 960 RNNoise lookahead (measured)

typedef struct dn dn_t;

dn_t *dn_new(void);
void  dn_free(dn_t *d);
// Thread-safe; takes effect at the next dn_process call, with a crossfade.
void  dn_set_enabled(dn_t *d, int on);
int   dn_enabled(dn_t *d);
// Processes n samples (float, -1..1). Always writes exactly n samples to out (out may equal in).
// With cleaning off and settled, out is a bit-exact copy of in.
void  dn_process(dn_t *d, const float *in, int n, float *out);
// Speech probability of the last frame RNNoise saw (0..1).
float dn_vad(dn_t *d);
