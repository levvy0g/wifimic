// Output sinks that drive jb_pull: CoreAudio (AUHAL into a device by UID) and a null real-time sink.
#include "jitter.h"
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

// --- CoreAudio -------------------------------------------------------------------------------
static AudioUnit gUnit;
static UInt32 gChannels;

static OSStatus render(void *ctx, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                       UInt32 bus, UInt32 frames, AudioBufferList *io) {
    (void)flags; (void)ts; (void)bus;
    jb_pull((jb_t *)ctx, (float *)io->mBuffers[0].mData, (int)frames, (int)gChannels);
    return noErr;
}

static AudioObjectID deviceForUID(const char *uid) {
    CFStringRef s = CFStringCreateWithCString(NULL, uid, kCFStringEncodingUTF8);
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    AudioObjectID dev = kAudioObjectUnknown;
    UInt32 size = sizeof dev;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof s, &s, &size, &dev);
    CFRelease(s);
    return dev;
}

static UInt32 outputChannels(AudioObjectID dev) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput,
                                     kAudioObjectPropertyElementMain };
    UInt32 size = 0, ch = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &size) || !size) return 0;
    AudioBufferList *bl = malloc(size);
    if (!AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, bl))
        for (UInt32 i = 0; i < bl->mNumberBuffers; i++) ch += bl->mBuffers[i].mNumberChannels;
    free(bl);
    return ch;
}

#define FAIL(msg) do { snprintf(err, errlen, "%s (OSStatus %d)", msg, (int)st); goto fail; } while (0)

int sink_coreaudio_start(jb_t *jb, const char *uid, char *err, int errlen) {
    OSStatus st = 0;
    AudioObjectID dev = deviceForUID(uid);
    if (dev == kAudioObjectUnknown) { snprintf(err, errlen, "audio device '%s' not found (is AirMic.driver installed?)", uid); return -1; }
    gChannels = outputChannels(dev);
    if (!gChannels) { snprintf(err, errlen, "device '%s' has no output channels", uid); return -1; }
    if (gChannels > 2) gChannels = 2;

    AudioComponentDescription d = { kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0 };
    AudioComponent comp = AudioComponentFindNext(NULL, &d);
    if ((st = AudioComponentInstanceNew(comp, &gUnit))) FAIL("AUHAL create failed");
    if ((st = AudioUnitSetProperty(gUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, sizeof dev)))
        FAIL("cannot select output device");

    AudioStreamBasicDescription f = {0};
    f.mSampleRate = 48000; f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mChannelsPerFrame = gChannels; f.mBitsPerChannel = 32; f.mFramesPerPacket = 1;
    f.mBytesPerFrame = f.mBytesPerPacket = 4 * gChannels;
    if ((st = AudioUnitSetProperty(gUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f)))
        FAIL("unsupported stream format");

    UInt32 frames = 256;  // ~5 ms device IO buffer; ignored by devices that refuse it
    AudioUnitSetProperty(gUnit, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &frames, sizeof frames);

    AURenderCallbackStruct cb = { render, jb };
    if ((st = AudioUnitSetProperty(gUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb)))
        FAIL("cannot set render callback");
    if ((st = AudioUnitInitialize(gUnit))) FAIL("AUHAL initialize failed");
    if ((st = AudioOutputUnitStart(gUnit))) FAIL("AUHAL start failed");
    return 0;
fail:
    if (gUnit) { AudioComponentInstanceDispose(gUnit); gUnit = NULL; }
    return -1;
}

void sink_coreaudio_stop(void) {
    if (!gUnit) return;
    AudioOutputUnitStop(gUnit);
    AudioUnitUninitialize(gUnit);
    AudioComponentInstanceDispose(gUnit);
    gUnit = NULL;
}

// --- Null sink: pulls 5 ms blocks on a real-time schedule, like a device would ----------------
static pthread_t gNullThread;
static _Atomic int gNullRun;
static jb_t *gNullJb;
static double gNullRate;

static void *nullLoop(void *arg) {
    (void)arg;
    enum { BLOCK = 240 };
    float buf[BLOCK * 2];
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    const double ticksPerFrame = (1e9 * tb.denom / tb.numer) / gNullRate;
    const uint64_t start = mach_absolute_time();
    for (uint64_t blocks = 1; atomic_load(&gNullRun); blocks++) {
        jb_pull(gNullJb, buf, BLOCK, 2);
        mach_wait_until(start + (uint64_t)(blocks * BLOCK * ticksPerFrame));
    }
    return NULL;
}

int sink_null_start(jb_t *jb, double rate) {
    gNullJb = jb; gNullRate = rate;
    atomic_store(&gNullRun, 1);
    return pthread_create(&gNullThread, NULL, nullLoop, NULL);
}

void sink_null_stop(void) {
    if (!atomic_exchange(&gNullRun, 0)) return;
    pthread_join(gNullThread, NULL);
}
