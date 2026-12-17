// AirMic.driver — minimal CoreAudio AudioServerPlugIn.
//
// Publishes two devices that share one in-process ring buffer:
//   "AirMic"       visible 2ch input device (what apps record from)
//   "AirMic Feed"  hidden 2ch output device (the AirMic app plays phone audio into it)
// Audio written to the feed at sample time T is read back by the input at sample time T.
// Both devices run on one clock anchor, so their sample times line up exactly.
// Frames the feed has not written (app not running, network gap) read as silence.

#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

#define kSampleRate     48000.0
#define kChannels       2
#define kRingFrames     16384u           // ring size and zero-timestamp period (~341 ms)
#define kClockDomain    0x41694d63u      // 'AiMc'

enum { kPlugIn = kAudioObjectPlugInObject, kDevIn = 2, kStreamIn = 3, kDevOut = 4, kStreamOut = 5 };

#define kInUID   "AirMic_UID"
#define kOutUID  "AirMicFeed_UID"

// ---------------------------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------------------------
static AudioServerPlugInHostRef gHost;
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static UInt32  gRefCount;
static UInt32  gIOCount[2];               // [0] input device, [1] feed device
static UInt64  gAnchorHostTime;
static Float64 gTicksPerFrame;
static float   gRing[kRingFrames * kChannels];
static _Atomic SInt64 gWriteEnd = -1;      // sample time just past the newest frame written by the feed

static int devIndex(AudioObjectID dev) { return dev == kDevIn ? 0 : 1; }
static Boolean isDevice(AudioObjectID o) { return o == kDevIn || o == kDevOut; }
static Boolean isStream(AudioObjectID o) { return o == kStreamIn || o == kStreamOut; }

static AudioStreamBasicDescription format(void) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = f.mBytesPerFrame = sizeof(float) * kChannels;
    f.mFramesPerPacket = 1;
    f.mChannelsPerFrame = kChannels;
    f.mBitsPerChannel = 32;
    return f;
}

// ---------------------------------------------------------------------------------------------
// Property plumbing: one function answers both "how big" (outData == NULL) and "give me the data".
// ---------------------------------------------------------------------------------------------
#define PUT(T, v) do { if (outData) { if (inSize < sizeof(T)) return kAudioHardwareBadPropertySizeError; \
                       *(T *)outData = (v); } *outSize = sizeof(T); return kAudioHardwareNoError; } while (0)
#define PUT_LIST(arr, n) do { UInt32 _n = (n); if (outData) { UInt32 _fit = inSize / sizeof(AudioObjectID); \
                       if (_fit < _n) _n = _fit; memcpy(outData, (arr), _n * sizeof(AudioObjectID)); } \
                       *outSize = _n * sizeof(AudioObjectID); return kAudioHardwareNoError; } while (0)

static OSStatus prop(AudioObjectID obj, const AudioObjectPropertyAddress *a, UInt32 qualSize, const void *qual,
                     UInt32 inSize, UInt32 *outSize, void *outData) {
    const AudioObjectPropertySelector s = a->mSelector;
    const AudioObjectPropertyScope scope = a->mScope;

    if (obj == kPlugIn) {
        static const AudioObjectID devs[] = { kDevIn, kDevOut };
        switch (s) {
        case kAudioObjectPropertyBaseClass:      PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:          PUT(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner:          PUT(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer:   PUT(CFStringRef, CFSTR("AirMic"));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:     PUT_LIST(devs, 2);
        case kAudioPlugInPropertyBoxList:        PUT_LIST(devs, 0);
        case kAudioPlugInPropertyResourceBundle: PUT(CFStringRef, CFSTR(""));
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID found = kAudioObjectUnknown;
            if (outData) {
                if (qualSize != sizeof(CFStringRef) || !qual) return kAudioHardwareBadPropertySizeError;
                CFStringRef uid = *(const CFStringRef *)qual;
                if (CFStringCompare(uid, CFSTR(kInUID), 0) == kCFCompareEqualTo) found = kDevIn;
                else if (CFStringCompare(uid, CFSTR(kOutUID), 0) == kCFCompareEqualTo) found = kDevOut;
            }
            PUT(AudioObjectID, found);
        }
        }
        return kAudioHardwareUnknownPropertyError;
    }

    if (isDevice(obj)) {
        const Boolean in = obj == kDevIn;
        const AudioObjectID stream = in ? kStreamIn : kStreamOut;
        const Boolean scopeMatches = scope == kAudioObjectPropertyScopeGlobal ||
            (in ? scope == kAudioObjectPropertyScopeInput : scope == kAudioObjectPropertyScopeOutput);
        switch (s) {
        case kAudioObjectPropertyBaseClass:      PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:          PUT(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner:          PUT(AudioObjectID, kPlugIn);
        case kAudioObjectPropertyName:           PUT(CFStringRef, in ? CFSTR("AirMic") : CFSTR("AirMic Feed"));
        case kAudioObjectPropertyManufacturer:   PUT(CFStringRef, CFSTR("AirMic"));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:        PUT_LIST(&stream, scopeMatches ? 1 : 0);
        case kAudioObjectPropertyControlList:    PUT_LIST(&stream, 0);
        case kAudioDevicePropertyDeviceUID:      PUT(CFStringRef, in ? CFSTR(kInUID) : CFSTR(kOutUID));
        case kAudioDevicePropertyModelUID:       PUT(CFStringRef, CFSTR("AirMic_ModelUID"));
        case kAudioDevicePropertyTransportType:  PUT(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: PUT_LIST(&obj, 1);
        case kAudioDevicePropertyClockDomain:    PUT(UInt32, kClockDomain);
        case kAudioDevicePropertyDeviceIsAlive:  PUT(UInt32, 1);
        case kAudioDevicePropertyDeviceIsRunning: {
            pthread_mutex_lock(&gLock);
            UInt32 running = gIOCount[devIndex(obj)] > 0;
            pthread_mutex_unlock(&gLock);
            PUT(UInt32, running);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:       PUT(UInt32, in ? 1 : 0);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, 0);
        case kAudioDevicePropertyIsHidden:       PUT(UInt32, in ? 0 : 1);
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:   PUT(UInt32, 0);
        case kAudioDevicePropertyClockIsStable:  PUT(UInt32, 1);
        case kAudioDevicePropertyNominalSampleRate: PUT(Float64, kSampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            AudioValueRange r = { kSampleRate, kSampleRate };
            if (outData && inSize < sizeof r) { *outSize = 0; return kAudioHardwareNoError; }
            PUT(AudioValueRange, r);
        }
        case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, kRingFrames);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (outData) {
                if (inSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                ((UInt32 *)outData)[0] = 1; ((UInt32 *)outData)[1] = 2;
            }
            *outSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        }
        return kAudioHardwareUnknownPropertyError;
    }

    if (isStream(obj)) {
        const Boolean in = obj == kStreamIn;
        switch (s) {
        case kAudioObjectPropertyBaseClass:      PUT(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:          PUT(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner:          PUT(AudioObjectID, in ? kDevIn : kDevOut);
        case kAudioObjectPropertyOwnedObjects:   PUT_LIST(&obj, 0);
        case kAudioStreamPropertyIsActive:       PUT(UInt32, 1);
        case kAudioStreamPropertyDirection:      PUT(UInt32, in ? 1 : 0);
        case kAudioStreamPropertyTerminalType:   PUT(UInt32, in ? kAudioStreamTerminalTypeMicrophone
                                                             : kAudioStreamTerminalTypeSpeaker);
        case kAudioStreamPropertyStartingChannel: PUT(UInt32, 1);
        case kAudioStreamPropertyLatency:        PUT(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: PUT(AudioStreamBasicDescription, format());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription d = { format(), { kSampleRate, kSampleRate } };
            if (outData && inSize < sizeof d) { *outSize = 0; return kAudioHardwareNoError; }
            PUT(AudioStreamRangedDescription, d);
        }
        }
        return kAudioHardwareUnknownPropertyError;
    }
    return kAudioHardwareBadObjectError;
}

// ---------------------------------------------------------------------------------------------
// Driver interface
// ---------------------------------------------------------------------------------------------
static AudioServerPlugInDriverInterface gInterface;
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriver = &gInterfacePtr;

static HRESULT QueryInterface(void *drv, REFIID iid, LPVOID *out) {
    if (drv != gDriver || !out) return kAudioHardwareIllegalOperationError;
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, iid);
    Boolean ok = CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(req);
    if (!ok) return E_NOINTERFACE;
    pthread_mutex_lock(&gLock); gRefCount++; pthread_mutex_unlock(&gLock);
    *out = gDriver;
    return S_OK;
}
static ULONG AddRef(void *drv) { (void)drv; pthread_mutex_lock(&gLock); ULONG r = ++gRefCount; pthread_mutex_unlock(&gLock); return r; }
static ULONG Release(void *drv) { (void)drv; pthread_mutex_lock(&gLock); ULONG r = gRefCount ? --gRefCount : 0; pthread_mutex_unlock(&gLock); return r; }

static OSStatus Initialize(AudioServerPlugInDriverRef drv, AudioServerPlugInHostRef host) {
    if (drv != gDriver) return kAudioHardwareBadObjectError;
    gHost = host;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    gTicksPerFrame = (1e9 * tb.denom / tb.numer) / kSampleRate;
    return kAudioHardwareNoError;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *c, AudioObjectID *o) {
    (void)d; (void)desc; (void)c; (void)o; return kAudioHardwareUnsupportedOperationError;
}
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID o) { (void)d; (void)o; return kAudioHardwareUnsupportedOperationError; }
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID o, const AudioServerPlugInClientInfo *c) { (void)d; (void)o; (void)c; return 0; }
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID o, const AudioServerPlugInClientInfo *c) { (void)d; (void)o; (void)c; return 0; }
static OSStatus PerformConfigChange(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 a, void *i) { (void)d; (void)o; (void)a; (void)i; return 0; }
static OSStatus AbortConfigChange(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 a, void *i) { (void)d; (void)o; (void)a; (void)i; return 0; }

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a) {
    (void)d; (void)pid;
    UInt32 size = 0;
    return prop(obj, a, 0, NULL, 0, &size, NULL) == kAudioHardwareNoError;
}
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a, Boolean *out) {
    (void)d; (void)pid;
    UInt32 size = 0;
    OSStatus err = prop(obj, a, 0, NULL, 0, &size, NULL);
    if (err) return err;
    *out = false;  // fixed 48 kHz / 2ch Float32: nothing is settable
    return kAudioHardwareNoError;
}
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                    UInt32 qs, const void *q, UInt32 *out) {
    (void)d; (void)pid;
    return prop(obj, a, qs, q, 0, out, NULL);
}
static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                UInt32 qs, const void *q, UInt32 inSize, UInt32 *outSize, void *outData) {
    (void)d; (void)pid;
    if (!outData) return kAudioHardwareIllegalOperationError;
    return prop(obj, a, qs, q, inSize, outSize, outData);
}
static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress *a,
                                UInt32 qs, const void *q, UInt32 size, const void *data) {
    (void)d; (void)pid; (void)qs; (void)q;
    // Accept "set to what it already is" (some hosts do this); refuse anything else.
    if (isDevice(obj) && a->mSelector == kAudioDevicePropertyNominalSampleRate && size == sizeof(Float64) &&
        *(const Float64 *)data == kSampleRate) return kAudioHardwareNoError;
    if (isStream(obj) && (a->mSelector == kAudioStreamPropertyVirtualFormat || a->mSelector == kAudioStreamPropertyPhysicalFormat) &&
        size == sizeof(AudioStreamBasicDescription)) {
        AudioStreamBasicDescription want = format();
        return memcmp(data, &want, sizeof want) == 0 ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }
    return kAudioHardwareUnknownPropertyError;
}

// ---------------------------------------------------------------------------------------------
// IO
// ---------------------------------------------------------------------------------------------
static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    (void)d; (void)client;
    if (!isDevice(dev)) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    if (gIOCount[0] + gIOCount[1] == 0) {  // first IO on either device: fresh shared timeline
        gAnchorHostTime = mach_absolute_time();
        memset(gRing, 0, sizeof gRing);
        atomic_store(&gWriteEnd, -1);
    }
    gIOCount[devIndex(dev)]++;
    pthread_mutex_unlock(&gLock);
    return kAudioHardwareNoError;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    (void)d; (void)client;
    if (!isDevice(dev)) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    if (gIOCount[devIndex(dev)]) gIOCount[devIndex(dev)]--;
    pthread_mutex_unlock(&gLock);
    return kAudioHardwareNoError;
}

static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client,
                                 Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed) {
    (void)d; (void)dev; (void)client;
    // Most recent period boundary on the shared anchor: identical for both devices.
    const Float64 ticksPerPeriod = gTicksPerFrame * kRingFrames;
    const UInt64 elapsed = mach_absolute_time() - gAnchorHostTime;
    const UInt64 periods = (UInt64)(elapsed / ticksPerPeriod);
    *outSampleTime = (Float64)(periods * kRingFrames);
    *outHostTime = gAnchorHostTime + (UInt64)(periods * ticksPerPeriod);
    *outSeed = 1;
    return kAudioHardwareNoError;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op,
                                  Boolean *willDo, Boolean *inPlace) {
    (void)d; (void)client;
    *willDo = (dev == kDevIn && op == kAudioServerPlugInIOOperationReadInput) ||
              (dev == kDevOut && op == kAudioServerPlugInIOOperationWriteMix);
    *inPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *i) {
    (void)d; (void)dev; (void)c; (void)op; (void)n; (void)i; return 0;
}
static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 c, UInt32 op, UInt32 n, const AudioServerPlugInIOCycleInfo *i) {
    (void)d; (void)dev; (void)c; (void)op; (void)n; (void)i; return 0;
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op,
                              UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle, void *main, void *secondary) {
    (void)d; (void)stream; (void)client; (void)secondary;
    float *buf = (float *)main;

    if (dev == kDevOut && op == kAudioServerPlugInIOOperationWriteMix) {
        const SInt64 t0 = (SInt64)cycle->mOutputTime.mSampleTime;
        for (UInt32 f = 0; f < frames; f++) {
            float *slot = &gRing[((UInt64)(t0 + f) % kRingFrames) * kChannels];
            for (UInt32 c = 0; c < kChannels; c++) slot[c] = buf[f * kChannels + c];
        }
        SInt64 end = t0 + frames, cur = atomic_load(&gWriteEnd);
        while (end > cur && !atomic_compare_exchange_weak(&gWriteEnd, &cur, end)) {}
        return kAudioHardwareNoError;
    }

    if (dev == kDevIn && op == kAudioServerPlugInIOOperationReadInput) {
        const SInt64 t0 = (SInt64)cycle->mInputTime.mSampleTime;
        const SInt64 end = atomic_load(&gWriteEnd);
        for (UInt32 f = 0; f < frames; f++) {
            const SInt64 t = t0 + f;
            float *slot = &gRing[((UInt64)t % kRingFrames) * kChannels];
            const Boolean valid = t >= 0 && t < end && t >= end - (SInt64)kRingFrames;
            for (UInt32 c = 0; c < kChannels; c++) {
                buf[f * kChannels + c] = valid ? slot[c] : 0.0f;
                slot[c] = 0.0f;  // consume: never replay a frame
            }
        }
        return kAudioHardwareNoError;
    }
    return kAudioHardwareNoError;
}

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, AddDeviceClient, RemoveDeviceClient,
    PerformConfigChange, AbortConfigChange, HasProperty, IsPropertySettable, GetPropertyDataSize, GetPropertyData,
    SetPropertyData, StartIO, StopIO, GetZeroTimeStamp, WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation
};

// Factory named in Info.plist (CFPlugInFactories).
void *AirMic_Create(CFAllocatorRef alloc, CFUUIDRef type) {
    (void)alloc;
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    AddRef(gDriver);
    return gDriver;
}
