// Tests/DriverTest.cpp: synthetic in-process test of the MicHarbor HAL plug-in (AC-003, AC-007, AC-015).
// clang++ -std=c++17 Tests/DriverTest.cpp Driver/HAL.cpp -framework CoreAudio -framework CoreFoundation -framework Security -o DriverTest
// Not covered: a successful 'mhin' handoff, which needs a genuinely signed sender process.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#include "../Driver/Bridge.hpp"

extern "C" void* MicHarborFactory(CFAllocatorRef, CFUUIDRef);

#define CHECK(c) do { if (!(c)) { std::fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #c); std::exit(1); } } while (0)

static constexpr AudioObjectID kDev = 2, kStream = 3;
static constexpr pid_t kPid = 101;
static constexpr UInt32 kRead = kAudioServerPlugInIOOperationReadInput;
static AudioServerPlugInDriverRef drv = nullptr;

static OSStatus hostChanged(AudioServerPlugInHostRef, AudioObjectID, UInt32, const AudioObjectPropertyAddress*) { return 0; }
static OSStatus hostCopy(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef* out) { if (out) *out = nullptr; return 0; }
static OSStatus hostWrite(AudioServerPlugInHostRef, CFStringRef, CFPropertyListRef) { return 0; }
static OSStatus hostDelete(AudioServerPlugInHostRef, CFStringRef) { return 0; }
static OSStatus hostConfig(AudioServerPlugInHostRef, AudioObjectID, UInt64, void*) { return 0; }

static AudioObjectPropertyAddress addr(UInt32 sel, UInt32 scope = kAudioObjectPropertyScopeGlobal) { return {sel, scope, 0}; }

template <class T> static T get(AudioObjectID obj, UInt32 sel, UInt32 scope = kAudioObjectPropertyScopeGlobal) {
    const auto a = addr(sel, scope);
    T value{};
    UInt32 size = 0;
    CHECK((*drv)->HasProperty(drv, obj, kPid, &a));
    CHECK((*drv)->GetPropertyDataSize(drv, obj, kPid, &a, 0, nullptr, &size) == 0 && size == sizeof(T));
    size = 0;
    CHECK((*drv)->GetPropertyData(drv, obj, kPid, &a, 0, nullptr, sizeof(T), &size, &value) == 0 && size == sizeof(T));
    return value;
}

struct State { uint32_t version, generation; };
static State state() {
    CFDataRef d = get<CFDataRef>(kDev, 'mhst');
    CHECK(d && CFGetTypeID(d) == CFDataGetTypeID() && CFDataGetLength(d) == 8);
    State s;
    std::memcpy(&s, CFDataGetBytePtr(d), sizeof s);
    CFRelease(d);
    return s;
}
static bool same(State a, State b) { return a.version == b.version && a.generation == b.generation; }
static UInt32 running() { return get<UInt32>(kDev, kAudioDevicePropertyDeviceIsRunning); }

static OSStatus setInput(pid_t pid, const void* value, UInt32 size) {
    const auto a = addr('mhin');
    return (*drv)->SetPropertyData(drv, kDev, pid, &a, 0, nullptr, size, value);
}

static void readSilence(UInt32 client) {
    constexpr UInt32 frames = 512;
    std::vector<float> buf(frames + 8, 1.0f);
    AudioServerPlugInIOCycleInfo info{};
    info.mNominalIOBufferFrameSize = frames;
    info.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    Boolean will = false, inPlace = false;
    CHECK((*drv)->WillDoIOOperation(drv, kDev, client, kRead, &will, &inPlace) == 0 && will && inPlace);
    CHECK((*drv)->BeginIOOperation(drv, kDev, client, kRead, frames, &info) == 0);
    CHECK((*drv)->DoIOOperation(drv, kDev, kStream, client, kRead, frames, &info, buf.data(), nullptr) == 0);
    CHECK((*drv)->EndIOOperation(drv, kDev, client, kRead, frames, &info) == 0);
    for (UInt32 i = 0; i < frames; ++i) CHECK(buf[i] == 0.0f);
    for (UInt32 i = frames; i < buf.size(); ++i) CHECK(buf[i] == 1.0f); // no overrun
}

int main() {
    // The signing requirement must parse; otherwise trusted() rejects every sender.
    SecRequirementRef rule = nullptr;
    CHECK(mh::requirement(&rule) == errSecSuccess && rule);
    CFRelease(rule);

    // Factory and COM interface
    CHECK(MicHarborFactory(nullptr, kAudioServerPlugInDriverInterfaceUUID) == nullptr);
    drv = static_cast<AudioServerPlugInDriverRef>(MicHarborFactory(nullptr, kAudioServerPlugInTypeUUID));
    CHECK(drv && *drv);
    void* itf = nullptr;
    CHECK((*drv)->QueryInterface(drv, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), &itf) == 0 && itf);
    (*drv)->Release(itf);
    static const AudioServerPlugInHostInterface host{hostChanged, hostCopy, hostWrite, hostDelete, hostConfig};
    CHECK((*drv)->Initialize(drv, &host) == 0);

    // Discovery
    CHECK(get<AudioObjectID>(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList) == kDev);
    CFStringRef uid = get<CFStringRef>(kDev, kAudioDevicePropertyDeviceUID);
    CHECK(uid && CFEqual(uid, CFSTR("app.cola16.MicHarbor.input")));
    CFRelease(uid);
    CHECK(get<AudioObjectID>(kDev, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput) == kStream);
    CHECK(get<UInt32>(kStream, kAudioStreamPropertyDirection) == 1);
    CHECK(get<Float64>(kDev, kAudioDevicePropertyNominalSampleRate) == 48000.0);
    const auto f = get<AudioStreamBasicDescription>(kStream, kAudioStreamPropertyVirtualFormat);
    CHECK(f.mSampleRate == 48000.0 && f.mFormatID == kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsFloat));
    CHECK(f.mChannelsPerFrame == 1 && f.mBitsPerChannel == 32 && f.mBytesPerFrame == 4 && f.mFramesPerPacket == 1);
    const auto bogus = addr('zzzz'), rateAddr = addr(kAudioDevicePropertyNominalSampleRate);
    CHECK(!(*drv)->HasProperty(drv, kDev, kPid, &bogus));
    const Float64 badRate = 44100.0;
    CHECK((*drv)->SetPropertyData(drv, kDev, kPid, &rateAddr, 0, nullptr, sizeof badRate, &badRate) != 0);

    // Idle state, then rejected writes that must not change it
    const State idle = state();
    CHECK((idle.generation & 1u) == 0 && running() == 0);
    const UInt8 bytes[8] = {};
    CFDataRef junk = CFDataCreate(nullptr, bytes, sizeof bytes), empty = CFDataCreate(nullptr, bytes, 0);
    CFStringRef wrongType = CFSTR("not data");
    CFDataRef null = nullptr;
    CHECK(setInput(0, &junk, sizeof junk) != 0);
    CHECK(setInput(kPid, &junk, sizeof junk) != 0 && setInput(kPid, &empty, sizeof empty) != 0);
    CHECK(setInput(kPid, &wrongType, sizeof wrongType) != 0 && setInput(kPid, &null, sizeof null) != 0);
    CHECK(setInput(kPid, &junk, 4) != 0 && setInput(kPid, nullptr, 0) != 0);
    CFRelease(junk); CFRelease(empty);
    CHECK(same(state(), idle));

    // First start, second client, first stop, last stop
    const AudioServerPlugInClientInfo c1{11, kPid, true, CFSTR("test.one")}, c2{12, 102, true, CFSTR("test.two")};
    CHECK((*drv)->AddDeviceClient(drv, kDev, &c1) == 0 && (*drv)->AddDeviceClient(drv, kDev, &c2) == 0);
    CHECK((*drv)->StartIO(drv, kDev, 11) == 0);
    // AC-007: no cached audio may cross a flush at the exact same HAL timestamp.
    float in[1536], out[480];
    std::fill_n(in,1536,0.25f);
    mh::fifo.push(in,1536,mach_continuous_time());
    mh::read(out,480,4800);
    CHECK(out[0] == 0.25f);
    mh::clear();
    std::fill_n(in,1536,-0.25f);
    mh::fifo.push(in,1536,mach_continuous_time());
    mh::read(out,480,4800);
    CHECK(out[0] == -0.25f);
    auto active = addr(kAudioStreamPropertyIsActive);
    UInt32 v=0;
    CHECK((*drv)->SetPropertyData(drv,kStream,0,&active,0,nullptr,sizeof v,&v)==0);
    CHECK(!(state().generation & 1));
    readSilence(11);
    v=1;
    CHECK((*drv)->SetPropertyData(drv,kStream,0,&active,0,nullptr,sizeof v,&v)==0);
    readSilence(11);
    const State on = state();
    CHECK(on.version == idle.version && (on.generation & 1u) && running() == 1);
    CHECK((*drv)->StartIO(drv, kDev, 12) == 0 && same(state(), on));
    const UInt32 period = get<UInt32>(kDev, kAudioDevicePropertyZeroTimeStampPeriod);
    Float64 s1 = -1, s2 = -1; UInt64 h1 = 0, h2 = 0, seed1 = 0, seed2 = 0;
    CHECK((*drv)->GetZeroTimeStamp(drv, kDev, 11, &s1, &h1, &seed1) == 0);
    CHECK((*drv)->GetZeroTimeStamp(drv, kDev, 12, &s2, &h2, &seed2) == 0);
    CHECK(period > 0 && s1 >= 0 && std::fmod(s1, period) == 0 && std::fmod(s2, period) == 0);
    CHECK(h1 > 0 && s2 >= s1 && h2 >= h1 && seed1 == seed2);
    readSilence(11); readSilence(12);
    CHECK((*drv)->StopIO(drv, kDev, 11) == 0 && same(state(), on) && running() == 1);
    readSilence(12);
    CHECK((*drv)->StopIO(drv, kDev, 12) == 0);
    const State off = state();
    CHECK(off.version == idle.version && !(off.generation & 1u) && off.generation != idle.generation && running() == 0);
    CHECK((*drv)->RemoveDeviceClient(drv, kDev, &c1) == 0 && (*drv)->RemoveDeviceClient(drv, kDev, &c2) == 0);
    std::puts("DriverTest: PASS");
}
