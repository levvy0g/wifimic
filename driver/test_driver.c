// Loads AirMic.driver's binary directly (no install, no coreaudiod) and exercises it the way the HAL does.
#include <CoreAudio/AudioServerPlugIn.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static int fails;
#define CHECK(cond, ...) do { if (cond) printf("  ok   "); else { printf("  FAIL "); fails++; } printf(__VA_ARGS__); printf("\n"); } while (0)

static OSStatus hPropsChanged(AudioServerPlugInHostRef h, AudioObjectID o, UInt32 n, const AudioObjectPropertyAddress *a) { (void)h; (void)o; (void)n; (void)a; return 0; }
static OSStatus hCopy(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef *d) { (void)h; (void)k; *d = NULL; return 0; }
static OSStatus hWrite(AudioServerPlugInHostRef h, CFStringRef k, CFPropertyListRef d) { (void)h; (void)k; (void)d; return 0; }
static OSStatus hDelete(AudioServerPlugInHostRef h, CFStringRef k) { (void)h; (void)k; return 0; }
static OSStatus hConfig(AudioServerPlugInHostRef h, AudioObjectID o, UInt64 a, void *i) { (void)h; (void)o; (void)a; (void)i; return 0; }
static AudioServerPlugInHostInterface host = { hPropsChanged, hCopy, hWrite, hDelete, hConfig };

static AudioServerPlugInDriverRef drv;
#define D (*drv)
enum { kPlugIn = 1, kDevIn = 2, kStreamIn = 3, kDevOut = 4, kStreamOut = 5 };
enum { CH = 2, RING = 16384 };

static UInt32 u32(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope sc) {
    AudioObjectPropertyAddress a = { s, sc, kAudioObjectPropertyElementMain };
    UInt32 v = 0xdeadbeef, size = 0;
    D->GetPropertyData(drv, o, 0, &a, 0, NULL, sizeof v, &size, &v);
    return v;
}
static void str(AudioObjectID o, AudioObjectPropertySelector s, char *out) {
    AudioObjectPropertyAddress a = { s, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef v = NULL; UInt32 size = 0;
    out[0] = 0;
    if (D->GetPropertyData(drv, o, 0, &a, 0, NULL, sizeof v, &size, &v) == 0 && v)
        CFStringGetCString(v, out, 128, kCFStringEncodingUTF8);
}
static UInt32 list(AudioObjectID o, AudioObjectPropertySelector s, AudioObjectPropertyScope sc, AudioObjectID *out) {
    AudioObjectPropertyAddress a = { s, sc, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    D->GetPropertyDataSize(drv, o, 0, &a, 0, NULL, &size);
    D->GetPropertyData(drv, o, 0, &a, 0, NULL, size, &size, out);
    return size / sizeof(AudioObjectID);
}
static AudioObjectID uidToDev(const char *uid) {
    AudioObjectPropertyAddress a = { kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef q = CFStringCreateWithCString(NULL, uid, kCFStringEncodingUTF8);
    AudioObjectID dev = 0; UInt32 size = 0;
    D->GetPropertyData(drv, kPlugIn, 0, &a, sizeof q, &q, sizeof dev, &size, &dev);
    CFRelease(q);
    return dev;
}
static void io(AudioObjectID dev, UInt32 op, Float64 sampleTime, float *buf, UInt32 frames) {
    AudioServerPlugInIOCycleInfo c; memset(&c, 0, sizeof c);
    c.mInputTime.mSampleTime = c.mOutputTime.mSampleTime = sampleTime;
    D->DoIOOperation(drv, dev, dev + 1, 0, op, frames, &c, buf, NULL);
}
static void fill(float *b, UInt32 frames, SInt64 t0) {
    for (UInt32 f = 0; f < frames; f++) for (int c = 0; c < CH; c++) b[f * CH + c] = sinf((float)(t0 + f) * 0.01f) * 0.5f + 0.001f * c;
}
static UInt32 mismatches(const float *b, UInt32 frames, SInt64 t0) {
    float ref[4096 * CH]; fill(ref, frames, t0);
    UInt32 bad = 0;
    for (UInt32 i = 0; i < frames * CH; i++) if (fabsf(b[i] - ref[i]) > 1e-7f) bad++;
    return bad;
}
static int silent(const float *b, UInt32 frames) { for (UInt32 i = 0; i < frames * CH; i++) if (b[i] != 0) return 0; return 1; }

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: %s path/to/AirMic\n", argv[0]); return 2; }
    void *lib = dlopen(argv[1], RTLD_NOW);
    if (!lib) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
    void *(*create)(CFAllocatorRef, CFUUIDRef) = dlsym(lib, "AirMic_Create");
    printf("factory\n");
    CHECK(create != NULL, "AirMic_Create exported");
    CHECK(create(NULL, kAudioServerPlugInDriverInterfaceUUID) == NULL, "rejects wrong type UUID");
    drv = create(NULL, kAudioServerPlugInTypeUUID);
    CHECK(drv != NULL, "returns driver for kAudioServerPlugInTypeUUID");
    void *iface = NULL;
    CHECK(D->QueryInterface(drv, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &iface) == 0 && iface == drv, "QueryInterface");
    CHECK(D->Initialize(drv, &host) == 0, "Initialize");

    printf("object model\n");
    AudioObjectID ids[8];
    UInt32 n = list(kPlugIn, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, ids);
    CHECK(n == 2 && ids[0] == kDevIn && ids[1] == kDevOut, "device list = {AirMic, AirMic Feed}");
    char name[128];
    str(kDevIn, kAudioObjectPropertyName, name);  CHECK(!strcmp(name, "AirMic"), "input name \"%s\"", name);
    str(kDevOut, kAudioObjectPropertyName, name); CHECK(!strcmp(name, "AirMic Feed"), "feed name \"%s\"", name);
    CHECK(uidToDev("AirMic_UID") == kDevIn && uidToDev("AirMicFeed_UID") == kDevOut && uidToDev("nope") == 0, "UID -> device");
    CHECK(u32(kDevIn, kAudioDevicePropertyIsHidden, 0) == 0 && u32(kDevOut, kAudioDevicePropertyIsHidden, 0) == 1, "feed hidden, mic visible");
    CHECK(u32(kDevIn, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput) == 1 &&
          u32(kDevOut, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput) == 0, "only AirMic can be default");
    CHECK(list(kDevIn, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, ids) == 1 && ids[0] == kStreamIn &&
          list(kDevIn, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, ids) == 0, "AirMic: 1 input stream, 0 output");
    CHECK(list(kDevOut, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, ids) == 1 && ids[0] == kStreamOut &&
          list(kDevOut, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, ids) == 0, "Feed: 1 output stream, 0 input");
    CHECK(u32(kStreamIn, kAudioStreamPropertyDirection, 0) == 1 && u32(kStreamOut, kAudioStreamPropertyDirection, 0) == 0, "stream directions");
    {
        AudioObjectPropertyAddress a = { kAudioStreamPropertyVirtualFormat, 0, 0 };
        AudioStreamBasicDescription f; UInt32 size = 0;
        D->GetPropertyData(drv, kStreamIn, 0, &a, 0, NULL, sizeof f, &size, &f);
        CHECK(f.mSampleRate == 48000 && f.mChannelsPerFrame == 2 && f.mBitsPerChannel == 32 && (f.mFormatFlags & kAudioFormatFlagIsFloat),
              "format 48000 Hz, 2ch, Float32");
        AudioObjectPropertyAddress r = { kAudioDevicePropertyNominalSampleRate, 0, 0 };
        Float64 sr = 48000, bad = 44100;
        CHECK(D->SetPropertyData(drv, kDevIn, 0, &r, 0, NULL, sizeof sr, &sr) == 0 &&
              D->SetPropertyData(drv, kDevIn, 0, &r, 0, NULL, sizeof bad, &bad) != 0, "accepts 48 kHz, refuses 44.1 kHz");
    }
    {
        AudioObjectPropertyAddress a = { kAudioDevicePropertyDeviceUID, 0, 0 };
        AudioObjectPropertyAddress bogus = { 'zzzz', 0, 0 };
        CHECK(D->HasProperty(drv, kDevIn, 0, &a) && !D->HasProperty(drv, kDevIn, 0, &bogus), "HasProperty known/unknown");
    }

    printf("io\n");
    CHECK(D->StartIO(drv, kDevOut, 1) == 0 && D->StartIO(drv, kDevIn, 2) == 0, "StartIO both devices");
    CHECK(u32(kDevIn, kAudioDevicePropertyDeviceIsRunning, 0) == 1, "AirMic reports running");
    Float64 s1, s2; UInt64 h1, h2, seed;
    D->GetZeroTimeStamp(drv, kDevIn, 0, &s1, &h1, &seed);
    D->GetZeroTimeStamp(drv, kDevOut, 0, &s2, &h2, &seed);
    CHECK(s1 == s2 && h1 == h2, "both devices share one clock (zero timestamps equal)");

    static float w[4096 * CH], r[4096 * CH];
    float pre[512 * CH];
    io(kDevIn, kAudioServerPlugInIOOperationReadInput, 1000, pre, 512);
    CHECK(silent(pre, 512), "nothing written yet -> silence");
    fill(w, 512, 1000); io(kDevOut, kAudioServerPlugInIOOperationWriteMix, 1000, w, 512);
    io(kDevIn, kAudioServerPlugInIOOperationReadInput, 1000, r, 512);
    CHECK(mismatches(r, 512, 1000) == 0, "feed -> AirMic loopback, sample-exact");
    io(kDevIn, kAudioServerPlugInIOOperationReadInput, 1000, r, 512);
    CHECK(silent(r, 512), "frames are consumed (no replay)");
    io(kDevIn, kAudioServerPlugInIOOperationReadInput, 1512, r, 512);
    CHECK(silent(r, 512), "beyond write head -> silence");

    SInt64 t = 2 * RING - 100;  // crosses the ring wrap point
    fill(w, 512, t); io(kDevOut, kAudioServerPlugInIOOperationWriteMix, (Float64)t, w, 512);
    io(kDevIn, kAudioServerPlugInIOOperationReadInput, (Float64)t, r, 512);
    CHECK(mismatches(r, 512, t) == 0, "wrap-around read is exact");

    // Feed writes ahead, mic reads behind (as the HAL schedules them): 2000 cycles, every frame recovered.
    UInt32 badFrames = 0; SInt64 base = 100000;
    for (int i = 0; i < 2000; i++) {
        SInt64 wt = base + (SInt64)i * 512 + 1024, rt = base + (SInt64)i * 512;
        fill(w, 512, wt); io(kDevOut, kAudioServerPlugInIOOperationWriteMix, (Float64)wt, w, 512);
        if (i >= 2) { io(kDevIn, kAudioServerPlugInIOOperationReadInput, (Float64)rt, r, 512); badFrames += mismatches(r, 512, rt); }
    }
    CHECK(badFrames == 0, "2000 IO cycles streamed with 0 bad samples (~21 s of audio)");

    // App quits: feed stops writing. Old ring content must never leak out later.
    SInt64 later = base + 2000 * 512 + 3 * RING;
    io(kDevIn, kAudioServerPlugInIOOperationReadInput, (Float64)later, r, 512);
    CHECK(silent(r, 512), "feed stopped -> clean silence, no stale audio");

    CHECK(D->StopIO(drv, kDevIn, 2) == 0 && D->StopIO(drv, kDevOut, 1) == 0, "StopIO both");
    CHECK(u32(kDevIn, kAudioDevicePropertyDeviceIsRunning, 0) == 0, "AirMic reports stopped");

    printf("%s (%d failure%s)\n", fails ? "FAILED" : "ALL PASSED", fails, fails == 1 ? "" : "s");
    return fails ? 1 : 0;
}
