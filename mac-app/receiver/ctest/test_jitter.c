// Jitter ring tests: deterministic scenarios + a real two-thread lock-free run.
#include "../jitter.h"
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static int fails;
#define CHECK(c, ...) do { printf((c) ? "  ok   " : "  FAIL "); if (!(c)) fails++; printf(__VA_ARGS__); printf("\n"); } while (0)
#define RATE 48000.0
#define SINE_STEP (float)(2 * M_PI * 440 / RATE * 0.5)   // largest per-sample change of the 0.5-amp test tone

static float tone(uint64_t i) { return (float)(0.5 * sin(2 * M_PI * fmod(440.0 * (double)i / RATE, 1.0))); }
static float maxstep(const float *x, int n) { float m = 0; for (int i = 1; i < n; i++) m = fmaxf(m, fabsf(x[i] - x[i - 1])); return m; }

// Simulated clock: producer delivers 20 ms Opus frames with jitter, consumer pulls 256-frame device blocks.
static void simulate(jb_t *jb, double seconds, double jitter_ms, float *out, int *outn) {
    uint64_t src = 0; double clock = 0; int n = 0, k = 0;
    float chunk[960];
    srand(7);
    // Frame k is captured at k*20 ms and arrives with independent jitter (in order, as on a LAN).
    double arrive = jitter_ms / 1000.0;
    while (clock < seconds) {
        while (arrive <= clock) {
            for (int i = 0; i < 960; i++) chunk[i] = tone(src + i);
            jb_push(jb, chunk, 960); src += 960; k++;
            double a = k * 0.020 + (rand() / (double)RAND_MAX) * jitter_ms / 1000.0;
            arrive = a > arrive ? a : arrive;
        }
        jb_pull(jb, out + n, 256, 1); n += 256;
        clock += 256 / RATE;
    }
    *outn = n;
}

typedef struct { jb_t *jb; _Atomic int run; } ctx_t;
static void *producer(void *p) {
    ctx_t *c = p; float chunk[960]; uint64_t k = 0;
    struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
    double start = t.tv_sec + t.tv_nsec / 1e9;
    for (int f = 0; atomic_load(&c->run); f++) {
        for (int i = 0; i < 960; i++, k++) chunk[i] = (float)k / 65536.0f;   // exact ramp
        jb_push(c->jb, chunk, 960);
        double due = start + (f + 1) * 0.020 + ((rand() % 11) - 5) / 1000.0;  // ±5 ms scheduling jitter
        clock_gettime(CLOCK_MONOTONIC, &t);
        double now = t.tv_sec + t.tv_nsec / 1e9;
        if (due > now) usleep((useconds_t)((due - now) * 1e6));
    }
    return NULL;
}

int main(void) {
    static float out[48000 * 12];
    int n;

    printf("steady stream, 20 ms frames, +-8 ms jitter, 40 ms target\n");
    jb_t *jb = jb_new(RATE, 40, 120); jb_set_live(jb, 1);
    simulate(jb, 10, 8, out, &n);
    jb_stats_t st; jb_get_stats(jb, &st);
    CHECK(st.underruns == 0 && st.drops == 0, "0 underruns, 0 drops over 10 s (got %u / %u)", st.underruns, st.drops);
    CHECK(maxstep(out + 4800, n - 4800) <= SINE_STEP * 1.001f, "no clicks after start-up fade: max step %.4f <= tone slope %.4f",
          maxstep(out + 4800, n - 4800), SINE_STEP);
    CHECK(st.fill_frames / 48 <= 70, "buffer stays near target (%u ms)", st.fill_frames / 48);
    jb_free(jb);

    printf("network burst (400 ms arrives at once)\n");
    jb = jb_new(RATE, 40, 120); jb_set_live(jb, 1);
    float burst[19200]; for (int i = 0; i < 19200; i++) burst[i] = tone(i);
    jb_push(jb, burst, 2400);  jb_pull(jb, out, 256, 1);
    jb_push(jb, burst + 2400, 19200 - 2400);
    jb_pull(jb, out + 256, 256, 1);
    jb_get_stats(jb, &st);
    CHECK(st.drops == 1 && st.fill_frames / 48 >= 30 && st.fill_frames / 48 <= 40,
          "trimmed once, back to ~target (fill %u ms)", st.fill_frames / 48);
    CHECK(maxstep(out, 512) <= SINE_STEP * 1.5f, "trim is a crossfade, not a click (max step %.4f)", maxstep(out, 512));
    jb_free(jb);

    printf("starvation\n");
    jb = jb_new(RATE, 40, 120); jb_set_live(jb, 1);
    jb_push(jb, burst, 2400);
    for (int i = 0; i < 20; i++) jb_pull(jb, out + i * 256, 256, 1);
    jb_get_stats(jb, &st);
    CHECK(st.underruns == 1, "underrun counted once while live");
    CHECK(maxstep(out, 20 * 256) <= SINE_STEP * 1.05f, "decays to silence without a step");
    int silent = 1; for (int i = 19 * 256; i < 20 * 256; i++) if (out[i] != 0) silent = 0;
    CHECK(silent, "then exact digital silence");
    jb_set_live(jb, 0); jb_push(jb, burst, 2400);
    for (int i = 0; i < 20; i++) jb_pull(jb, out, 256, 1);
    jb_get_stats(jb, &st);
    CHECK(st.underruns == 1, "muted drain is not counted as an underrun");
    jb_free(jb);

    printf("gain + stereo\n");
    jb = jb_new(RATE, 10, 120); jb_set_live(jb, 1);
    float ones[4800]; for (int i = 0; i < 4800; i++) ones[i] = 0.25f;
    jb_push(jb, ones, 4800);
    float st2[512];
    jb_pull(jb, st2, 256, 2); jb_set_gain(jb, 2.0f); jb_pull(jb, st2, 256, 2);
    CHECK(st2[0] == st2[1] && fabsf(st2[510] - 0.5f) < 1e-4f, "mono duplicated to L/R, gain reaches 2x");
    float m = 0; for (int i = 2; i < 512; i += 2) m = fmaxf(m, fabsf(st2[i] - st2[i - 2]));
    CHECK(m < 0.002f, "gain change is ramped (max step %.5f)", m);
    jb_free(jb);

    printf("two real threads, 4 s, lock-free (±5 ms producer jitter)\n");
    ctx_t c = { jb_new(RATE, 40, 120), 1 }; jb_set_live(c.jb, 1);
    pthread_t th; pthread_create(&th, NULL, producer, &c);
    sink_null_start(c.jb, RATE);
    sleep(4);
    sink_null_stop(); atomic_store(&c.run, 0); pthread_join(th, NULL);
    jb_get_stats(c.jb, &st);
    CHECK(st.underruns == 0 && st.drops == 0, "real-time producer/consumer: %u underruns, %u drops, %llu frames played",
          st.underruns, st.drops, (unsigned long long)st.played);
    jb_free(c.jb);

    printf("%s (%d failure%s)\n", fails ? "FAILED" : "ALL PASSED", fails, fails == 1 ? "" : "s");
    return fails != 0;
}
