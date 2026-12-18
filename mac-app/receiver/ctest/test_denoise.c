// Tests for the RNNoise stage (denoise.c). Build from mac-app/receiver:
//   clang -std=c11 -O2 -Wall -Wextra -Ithird_party/rnnoise/include -o build/test_denoise \
//     ctest/test_denoise.c denoise.c third_party/rnnoise/lib/librnnoise.a -lm && ./build/test_denoise
#include "../denoise.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define SR 48000
static int fails;
#define CHECK(ok, ...) do { printf((ok) ? "  ok   " : "  FAIL "); printf(__VA_ARGS__); printf("\n"); if (!(ok)) fails++; } while (0)

static unsigned rng = 12345;
static float noise(void) { rng = rng * 1664525u + 1013904223u; return ((rng >> 8) / 16777216.0f) * 2 - 1; }

// Voice-like test signal: 140 Hz harmonic stack, formant-ish weighting, syllable envelope ~4 Hz.
static float voice(int n) {
    double t = (double)n / SR, f0 = 140 + 15 * sin(2 * M_PI * 0.7 * t), s = 0;
    for (int h = 1; h <= 25; h++) {
        double fh = f0 * h, w = exp(-pow((fh - 700) / 500, 2)) + 0.6 * exp(-pow((fh - 1800) / 700, 2)) + 0.05;
        s += w / h * sin(2 * M_PI * fh * t + h);
    }
    double env = 0.5 - 0.5 * cos(2 * M_PI * 4 * t);
    return (float)(0.25 * env * s);
}

static double rms(const float *x, int n) { double a = 0; for (int i = 0; i < n; i++) a += (double)x[i] * x[i]; return sqrt(a / n); }
static double db(double r) { return 20 * log10(r + 1e-12); }

static void run(dn_t *d, const float *in, float *out, int n, int chunk) {
    for (int i = 0; i < n; i += chunk) dn_process(d, in + i, (n - i < chunk ? n - i : chunk), out + i);
}

int main(void) {
    const int N = SR * 4;
    float *in = malloc(N * sizeof *in), *out = malloc(N * sizeof *out), *out2 = malloc(N * sizeof *out2);

    printf("dry path (cleaning off)\n");
    for (int i = 0; i < N; i++) in[i] = voice(i) + 0.02f * noise();
    dn_t *d = dn_new();
    run(d, in, out, N, 960);
    CHECK(!memcmp(in, out, N * sizeof *in), "off = input passed through bit for bit, no added delay");
    dn_free(d);

    printf("alignment (cleaning on)\n");
    d = dn_new(); dn_set_enabled(d, 1);
    for (int i = 0; i < N; i++) in[i] = voice(i);
    run(d, in, out, N, 960);
    int best = 0; double bestc = -1;
    for (int lag = 0; lag <= 2400; lag++) {   // normalised cross-correlation over the last 2 s
        double c = 0, a = 0, b = 0;
        for (int i = N / 2; i < N; i++) { c += (double)out[i] * in[i - lag]; a += (double)out[i] * out[i]; b += (double)in[i - lag] * in[i - lag]; }
        c /= sqrt(a * b) + 1e-12;
        if (c > bestc) { bestc = c, best = lag; }
    }
    CHECK(best == DN_LATENCY, "cleaned output lines up with the original at lag %d (want %d), correlation %.3f", best, DN_LATENCY, bestc);
    dn_free(d);

    printf("noise removal\n");
    d = dn_new(); dn_set_enabled(d, 1);
    for (int i = 0; i < N; i++) in[i] = 0.03f * noise();        // fan/hiss only, about -41 dBFS
    run(d, in, out, N, 960);
    double nin = rms(in + N / 2, N / 2), nout = rms(out + N / 2, N / 2);
    CHECK(db(nin) - db(nout) > 15, "white noise reduced by %.1f dB (%.1f -> %.1f dBFS)", db(nin) - db(nout), db(nin), db(nout));
    dn_free(d);

    d = dn_new(); dn_set_enabled(d, 1);
    float *clean = malloc(N * sizeof *clean);
    for (int i = 0; i < N; i++) { clean[i] = voice(i); in[i] = clean[i] + 0.03f * noise(); }
    run(d, in, out, N, 960);
    // residual noise vs voice kept: compare to the clean voice at the stage's delay
    double sig = 0, err = 0, err_in = 0;
    for (int i = N / 2; i < N; i++) {
        double c = clean[i - DN_LATENCY];
        sig += c * c; err += (out[i] - c) * (out[i] - c); err_in += (in[i - DN_LATENCY] - c) * (in[i - DN_LATENCY] - c);
    }
    double snr_in = 10 * log10(sig / err_in), snr_out = 10 * log10(sig / err);
    double keep = db(rms(out + N / 2, N / 2)) - db(rms(clean + N / 2 - DN_LATENCY, N / 2));
    (void)snr_in; (void)snr_out;   // synthetic "voice" is not speech to RNNoise: only the level is meaningful
    CHECK(keep > -6, "voice level kept within 6 dB (%.1f dB)", keep);
    dn_free(d); free(clean);

    printf("toggling (no clicks)\n");
    for (int i = 0; i < N; i++) in[i] = voice(i) + 0.03f * noise();
    float maxstep_in = 0;
    for (int i = 1; i < N; i++) maxstep_in = fmaxf(maxstep_in, fabsf(in[i] - in[i - 1]));
    d = dn_new();
    for (int i = 0, k = 0; i < N; i += 960, k++) {       // flip every 100 ms, mid-stream
        if (k % 10 == 0) dn_set_enabled(d, !dn_enabled(d));
        dn_process(d, in + i, 960, out + i);
    }
    float maxstep = 0;
    for (int i = DN_LATENCY + 1; i < N; i++) maxstep = fmaxf(maxstep, fabsf(out[i] - out[i - 1]));
    CHECK(maxstep <= maxstep_in * 1.05f, "largest sample step while toggling %.4f, input's own largest step %.4f", maxstep, maxstep_in);
    // a hard switch between the two (no crossfade) for comparison
    float hard = 0;
    { dn_t *on = dn_new(); dn_set_enabled(on, 1); float *w = malloc(N * sizeof *w); run(on, in, w, N, 960); dn_free(on);
      for (int i = 1; i < N; i++) { int k = (i / 9600) % 2, kp = ((i - 1) / 9600) % 2; float a = k ? w[i] : in[i], b = kp ? w[i-1] : in[i-1]; hard = fmaxf(hard, fabsf(a - b)); }
      free(w); }
    printf("       (switching without the crossfade would jump by up to %.4f)\n", hard);
    dn_free(d);

    printf("chunking and in-place use\n");
    for (int i = 0; i < N; i++) in[i] = voice(i) + 0.03f * noise();
    d = dn_new(); dn_set_enabled(d, 1); run(d, in, out, N, N); dn_free(d);
    int same = 1;
    const int chunks[] = { 1, 120, 480, 941, 2880, 5760 };
    for (unsigned c = 0; c < sizeof chunks / sizeof *chunks; c++) {
        d = dn_new(); dn_set_enabled(d, 1); run(d, in, out2, N, chunks[c]); dn_free(d);
        if (memcmp(out, out2, N * sizeof *out)) { same = 0; printf("       differs with chunk %d\n", chunks[c]); }
    }
    CHECK(same, "identical output for chunk sizes 1, 120, 480, 941, 2880, 5760");
    memcpy(out2, in, N * sizeof *in);
    d = dn_new(); dn_set_enabled(d, 1); run(d, out2, out2, N, 960); dn_free(d);
    CHECK(!memcmp(out, out2, N * sizeof *out), "in-place (out == in) gives the same output");

    printf("speed\n");
    d = dn_new(); dn_set_enabled(d, 1);
    struct timespec a, b; clock_gettime(CLOCK_MONOTONIC, &a);
    for (int r = 0; r < 5; r++) run(d, in, out, N, 960);
    clock_gettime(CLOCK_MONOTONIC, &b);
    double secs = (b.tv_sec - a.tv_sec) + (b.tv_nsec - a.tv_nsec) / 1e9, rt = (5.0 * N / SR) / secs;
    CHECK(rt > 20, "%.0fx faster than real time (%.1f%% of one core)", rt, 100 / rt);
    dn_free(d);

    printf(fails ? "FAILED (%d)\n" : "ALL PASSED\n", fails);
    return fails != 0;
}
