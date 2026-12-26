// MicHarbor: a single always-published virtual microphone (mono Float32, 48 kHz).
//
// See Tools/build.sh for bundle creation and the sender signing requirement.
//
// Locking: gIOMutex only serialises StartIO/StopIO transitions. No property
// handler and no realtime function ever takes it, so bridge hooks cannot
// deadlock against property traffic.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <sys/types.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <initializer_list>
#include <mutex>

#include "Bridge.hpp"

namespace {

// MARK: - Constants and state

constexpr AudioObjectID kPlugIn = kAudioObjectPlugInObject;
constexpr AudioObjectID kDevice = 2;
constexpr AudioObjectID kStream = 3;

constexpr Float64 kSampleRate = 48000.0;
constexpr UInt32 kZeroTimeStampPeriod = 16384;

constexpr AudioObjectPropertySelector kStatusProperty = 'mhst';  // read only, CFData
constexpr AudioObjectPropertySelector kSubmitProperty = 'mhin';  // write only, CFData

constexpr AudioStreamBasicDescription kFormat = {
    kSampleRate,
    kAudioFormatLinearPCM,
    kAudioFormatFlagsNativeFloatPacked,
    sizeof(Float32),  // bytes per packet
    1,                // frames per packet
    sizeof(Float32),  // bytes per frame
    1,                // channels per frame
    32,               // bits per channel
    0};

std::atomic<AudioServerPlugInHostRef> gHost{nullptr};
std::atomic<ULONG> gRefCount{0};
std::atomic<bool> gStreamActive{true};

std::mutex gIOMutex;                      // guards start/stop transitions only
std::atomic<UInt32> gIOClients{0};        // written under gIOMutex, read anywhere
std::atomic<UInt64> gAnchorHostTime{0};   // host time of sample 0
std::atomic<Float64> gTicksPerFrame{0.0};

extern AudioServerPlugInDriverRef const gDriver;

bool validDriver(const void* driver) { return driver == gDriver; }

// MARK: - Property output

// Emits a property value. With no destination it only computes the size, so the
// same table serves HasProperty, GetPropertyDataSize and GetPropertyData.
struct Output {
    void* data = nullptr;
    UInt32 capacity = 0;
    UInt32 size = 0;

    template <class T>
    OSStatus value(const T& v) {
        size = sizeof(T);
        if (!data) return noErr;
        if (capacity < sizeof(T)) return kAudioHardwareBadPropertySizeError;
        std::memcpy(data, &v, sizeof(T));
        return noErr;
    }

    // Lists may legitimately be truncated to the caller's buffer.
    template <class T>
    OSStatus list(std::initializer_list<T> items) {
        size_t count = items.size();
        if (data) {
            count = std::min(count, static_cast<size_t>(capacity) / sizeof(T));
            if (count) std::memcpy(data, items.begin(), count * sizeof(T));
        }
        size = static_cast<UInt32>(count * sizeof(T));
        return noErr;
    }

    // The caller owns one reference to any string it receives.
    OSStatus string(CFStringRef s) {
        const OSStatus err = value(s);
        if (err == noErr && data) CFRetain(s);
        return err;
    }
};

struct Qualifier {
    UInt32 size = 0;
    const void* data = nullptr;
};

bool isInputOrGlobal(AudioObjectPropertyScope scope) {
    return scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeGlobal;
}

bool isDirectional(AudioObjectPropertyScope scope) {
    return scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeOutput;
}

bool isCustomAddress(const AudioObjectPropertyAddress& a) {
    return a.mScope == kAudioObjectPropertyScopeGlobal &&
           a.mElement == kAudioObjectPropertyElementMain;
}

// Looks up a UID passed as a CFString qualifier.
OSStatus translateUID(const Qualifier& q, CFStringRef uid, AudioObjectID match, Output& out) {
    AudioObjectID found = kAudioObjectUnknown;
    if (out.data) {
        if (q.size != sizeof(CFStringRef) || !q.data) return kAudioHardwareBadPropertySizeError;
        const CFStringRef wanted = *static_cast<const CFStringRef*>(q.data);
        if (!wanted || CFGetTypeID(wanted) != CFStringGetTypeID())
            return kAudioHardwareIllegalOperationError;
        if (uid && CFEqual(wanted, uid)) found = match;
    }
    return out.value(found);
}

OSStatus readStatus(const Qualifier& q, Output& out) {
    if (!out.data) return out.value<CFPropertyListRef>(nullptr);
    if (q.size != 0 || out.capacity < sizeof(CFPropertyListRef))
        return kAudioHardwareBadPropertySizeError;
    const CFDataRef status = mh::status();  // already retained for the caller
    if (!status) return kAudioHardwareUnspecifiedError;
    return out.value<CFPropertyListRef>(status);
}

// MARK: - Property tables

OSStatus plugInProperty(const AudioObjectPropertyAddress& a, const Qualifier& q, Output& out) {
    switch (a.mSelector) {
        case kAudioObjectPropertyBaseClass:
            return out.value<AudioClassID>(kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            return out.value<AudioClassID>(kAudioPlugInClassID);
        case kAudioObjectPropertyOwner:
            return out.value<AudioObjectID>(kAudioObjectUnknown);
        case kAudioObjectPropertyName:
            return out.string(CFSTR("MicHarbor"));
        case kAudioObjectPropertyManufacturer:
            return out.string(CFSTR("cola16"));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
            return out.list<AudioObjectID>({kDevice});
        case kAudioPlugInPropertyBundleID:
            return out.string(CFSTR("app.cola16.MicHarbor.driver"));
        case kAudioPlugInPropertyBoxList:
            return out.list<AudioObjectID>({});
        case kAudioPlugInPropertyTranslateUIDToBox:
            return translateUID(q, nullptr, kAudioObjectUnknown, out);
        case kAudioPlugInPropertyTranslateUIDToDevice:
            return translateUID(q, CFSTR("app.cola16.MicHarbor.input"), kDevice, out);
        case kAudioPlugInPropertyResourceBundle:
            return out.string(CFSTR(""));
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

OSStatus deviceProperty(const AudioObjectPropertyAddress& a, const Qualifier& q, Output& out) {
    switch (a.mSelector) {
        case kAudioObjectPropertyBaseClass:
            return out.value<AudioClassID>(kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            return out.value<AudioClassID>(kAudioDeviceClassID);
        case kAudioObjectPropertyOwner:
            return out.value<AudioObjectID>(kPlugIn);
        case kAudioObjectPropertyName:
            return out.string(CFSTR("MicHarbor"));
        case kAudioObjectPropertyManufacturer:
            return out.string(CFSTR("cola16"));
        case kAudioDevicePropertyDeviceUID:
            return out.string(CFSTR("app.cola16.MicHarbor.input"));
        case kAudioDevicePropertyModelUID:
            return out.string(CFSTR("app.cola16.MicHarbor.model"));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            return isInputOrGlobal(a.mScope) ? out.list<AudioObjectID>({kStream})
                                             : out.list<AudioObjectID>({});
        case kAudioObjectPropertyControlList:
            return out.list<AudioObjectID>({});
        case kAudioDevicePropertyRelatedDevices:
            return out.list<AudioObjectID>({kDevice});
        case kAudioDevicePropertyTransportType:
            return out.value<UInt32>(kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyIsHidden:
            return out.value<UInt32>(0);
        case kAudioDevicePropertyDeviceIsAlive:
            return out.value<UInt32>(1);
        case kAudioDevicePropertyDeviceIsRunning:
            return out.value<UInt32>(gIOClients.load(std::memory_order_acquire) > 0 ? 1 : 0);
        case kAudioDevicePropertyNominalSampleRate:
            return out.value<Float64>(kSampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates:
            return out.list<AudioValueRange>({AudioValueRange{kSampleRate, kSampleRate}});
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return out.value<UInt32>(kZeroTimeStampPeriod);

        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            if (!isDirectional(a.mScope)) return kAudioHardwareUnknownPropertyError;
            return out.value<UInt32>(a.mScope == kAudioObjectPropertyScopeInput ? 1 : 0);
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
            if (!isDirectional(a.mScope)) return kAudioHardwareUnknownPropertyError;
            return out.value<UInt32>(0);
        case kAudioDevicePropertyPreferredChannelLayout: {
            if (a.mScope != kAudioObjectPropertyScopeInput)
                return kAudioHardwareUnknownPropertyError;
            AudioChannelLayout layout = {};
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout.mNumberChannelDescriptions = 1;
            layout.mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Mono;
            return out.value(layout);
        }

        // CFData travels as a property list; the HAL has no dedicated CFData type.
        case kAudioObjectPropertyCustomPropertyInfoList:
            return out.list<AudioServerPlugInCustomPropertyInfo>(
                {{kStatusProperty, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                  kAudioServerPlugInCustomPropertyDataTypeNone},
                 {kSubmitProperty, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                  kAudioServerPlugInCustomPropertyDataTypeNone}});
        case kStatusProperty:
            return isCustomAddress(a) ? readStatus(q, out) : kAudioHardwareUnknownPropertyError;
        case kSubmitProperty:
            if (!isCustomAddress(a)) return kAudioHardwareUnknownPropertyError;
            if (out.data) return kAudioHardwareUnsupportedOperationError;  // write only
            return out.value<CFPropertyListRef>(nullptr);
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

OSStatus streamProperty(const AudioObjectPropertyAddress& a, Output& out) {
    switch (a.mSelector) {
        case kAudioObjectPropertyBaseClass:
            return out.value<AudioClassID>(kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            return out.value<AudioClassID>(kAudioStreamClassID);
        case kAudioObjectPropertyOwner:
            return out.value<AudioObjectID>(kDevice);
        case kAudioObjectPropertyOwnedObjects:
            return out.list<AudioObjectID>({});
        case kAudioObjectPropertyName:
            return out.string(CFSTR("MicHarbor Input"));
        case kAudioStreamPropertyIsActive:
            return out.value<UInt32>(gStreamActive.load() ? 1 : 0);
        case kAudioStreamPropertyDirection:
            return out.value<UInt32>(1);  // 1 == input
        case kAudioStreamPropertyTerminalType:
            return out.value<UInt32>(kAudioStreamTerminalTypeMicrophone);
        case kAudioStreamPropertyStartingChannel:
            return out.value<UInt32>(1);
        case kAudioStreamPropertyLatency:
            return out.value<UInt32>(0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            return out.value(kFormat);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return out.list<AudioStreamRangedDescription>(
                {AudioStreamRangedDescription{kFormat, {kSampleRate, kSampleRate}}});
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

OSStatus property(AudioObjectID object, const AudioObjectPropertyAddress& a, const Qualifier& q,
                  Output& out) {
    switch (object) {
        case kPlugIn: return plugInProperty(a, q, out);
        case kDevice: return deviceProperty(a, q, out);
        case kStream: return streamProperty(a, out);
        default:      return kAudioHardwareBadObjectError;
    }
}

// The rate and formats accept writes of their one supported value, because many
// clients configure a device unconditionally before using it.
bool isSettable(AudioObjectID object, const AudioObjectPropertyAddress& a) {
    if (object == kDevice)
        return a.mSelector == kAudioDevicePropertyNominalSampleRate ||
               a.mSelector == kSubmitProperty;
    if (object == kStream)
        return a.mSelector == kAudioStreamPropertyIsActive ||
               a.mSelector == kAudioStreamPropertyVirtualFormat ||
               a.mSelector == kAudioStreamPropertyPhysicalFormat;
    return false;
}

bool isOurFormat(const AudioStreamBasicDescription& f) {
    return f.mSampleRate == kFormat.mSampleRate && f.mFormatID == kFormat.mFormatID &&
           f.mFormatFlags == kFormat.mFormatFlags &&
           f.mBytesPerPacket == kFormat.mBytesPerPacket &&
           f.mFramesPerPacket == kFormat.mFramesPerPacket &&
           f.mBytesPerFrame == kFormat.mBytesPerFrame &&
           f.mChannelsPerFrame == kFormat.mChannelsPerFrame &&
           f.mBitsPerChannel == kFormat.mBitsPerChannel;
}

// Copies a fixed-size setter payload after checking its exact size.
template <class T>
bool readInput(UInt32 size, const void* data, T& value) {
    if (size != sizeof(T) || !data) return false;
    std::memcpy(&value, data, sizeof(T));
    return true;
}

// MARK: - COM

HRESULT QueryInterface(void* driver, REFIID iid, LPVOID* outInterface) {
    if (!outInterface) return E_POINTER;
    *outInterface = nullptr;
    if (!validDriver(driver)) return E_NOINTERFACE;

    const CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(nullptr, iid);
    if (!requested) return E_NOINTERFACE;
    const bool supported = CFEqual(requested, IUnknownUUID) ||
                           CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requested);
    if (!supported) return E_NOINTERFACE;

    gRefCount.fetch_add(1);
    *outInterface = gDriver;
    return S_OK;
}

ULONG AddRef(void* driver) {
    return validDriver(driver) ? gRefCount.fetch_add(1) + 1 : 0;
}

// The driver is static storage, so reaching zero frees nothing.
ULONG Release(void* driver) {
    if (!validDriver(driver)) return 0;
    ULONG count = gRefCount.load();
    while (count > 0 && !gRefCount.compare_exchange_weak(count, count - 1)) {}
    return count > 0 ? count - 1 : 0;
}

// MARK: - Lifecycle

OSStatus Initialize(AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    mach_timebase_info_data_t timebase = {};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.numer == 0)
        return kAudioHardwareUnspecifiedError;
    const Float64 ticksPerSecond = 1.0e9 * timebase.denom / timebase.numer;
    gTicksPerFrame.store(ticksPerSecond / kSampleRate);
    gHost.store(host);
    return noErr;
}

OSStatus CreateDevice(AudioServerPlugInDriverRef, CFDictionaryRef,
                      const AudioServerPlugInClientInfo*, AudioObjectID*) {
    return kAudioHardwareUnsupportedOperationError;
}

OSStatus DestroyDevice(AudioServerPlugInDriverRef, AudioObjectID) {
    return kAudioHardwareUnsupportedOperationError;
}

OSStatus checkDevice(AudioServerPlugInDriverRef driver, AudioObjectID device) {
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    return device == kDevice ? noErr : kAudioHardwareBadDeviceError;
}

OSStatus AddDeviceClient(AudioServerPlugInDriverRef driver, AudioObjectID device,
                         const AudioServerPlugInClientInfo*) {
    return checkDevice(driver, device);
}

OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef driver, AudioObjectID device,
                            const AudioServerPlugInClientInfo*) {
    return checkDevice(driver, device);
}

// The configuration is fixed, so changes are never requested.
OSStatus PerformConfigurationChange(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                    UInt64, void*) {
    return checkDevice(driver, device);
}

OSStatus AbortConfigurationChange(AudioServerPlugInDriverRef driver, AudioObjectID device,
                                  UInt64, void*) {
    return checkDevice(driver, device);
}

// MARK: - Property entry points

Boolean HasProperty(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t,
                    const AudioObjectPropertyAddress* address) {
    if (!validDriver(driver) || !address) return false;
    Output sizeOnly;
    return property(object, *address, {}, sizeOnly) == noErr;
}

OSStatus IsPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t,
                            const AudioObjectPropertyAddress* address, Boolean* outSettable) {
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    if (!address || !outSettable) return kAudioHardwareIllegalOperationError;
    Output sizeOnly;
    const OSStatus err = property(object, *address, {}, sizeOnly);
    if (err == noErr) *outSettable = isSettable(object, *address);
    return err;
}

OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t,
                             const AudioObjectPropertyAddress* address, UInt32 qualifierSize,
                             const void* qualifier, UInt32* outSize) {
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    if (!address || !outSize) return kAudioHardwareIllegalOperationError;
    Output sizeOnly;
    const OSStatus err = property(object, *address, {qualifierSize, qualifier}, sizeOnly);
    if (err == noErr) *outSize = sizeOnly.size;
    return err;
}

OSStatus GetPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t,
                         const AudioObjectPropertyAddress* address, UInt32 qualifierSize,
                         const void* qualifier, UInt32 capacity, UInt32* outSize, void* outData) {
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    if (!address || !outSize || (!outData && capacity > 0))
        return kAudioHardwareIllegalOperationError;

    // A null buffer of size zero is valid for empty lists; never written to.
    char empty = 0;
    Output out;
    out.data = outData ? outData : &empty;
    out.capacity = capacity;
    const OSStatus err = property(object, *address, {qualifierSize, qualifier}, out);
    *outSize = err == noErr ? out.size : 0;
    return err;
}

OSStatus SetPropertyData(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t clientPID,
                         const AudioObjectPropertyAddress* address, UInt32 qualifierSize,
                         const void*, UInt32 size, const void* data) {
    if (!validDriver(driver)) return kAudioHardwareBadObjectError;
    if (!address) return kAudioHardwareIllegalOperationError;
    Output sizeOnly;
    const OSStatus err = property(object, *address, {}, sizeOnly);
    if (err != noErr) return err;
    if (!isSettable(object, *address)) return kAudioHardwareUnsupportedOperationError;

    switch (address->mSelector) {
        case kSubmitProperty: {
            CFPropertyListRef packet = nullptr;
            if (qualifierSize != 0 || !readInput(size, data, packet))
                return kAudioHardwareBadPropertySizeError;
            if (!packet || CFGetTypeID(packet) != CFDataGetTypeID())
                return kAudioHardwareIllegalOperationError;
            return mh::submit(clientPID, static_cast<CFDataRef>(packet));
        }
        case kAudioDevicePropertyNominalSampleRate: {
            Float64 rate = 0;
            if (!readInput(size, data, rate)) return kAudioHardwareBadPropertySizeError;
            return rate == kSampleRate ? noErr : kAudioDeviceUnsupportedFormatError;
        }
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: {
            AudioStreamBasicDescription format = {};
            if (!readInput(size, data, format)) return kAudioHardwareBadPropertySizeError;
            return isOurFormat(format) ? noErr : kAudioDeviceUnsupportedFormatError;
        }
        case kAudioStreamPropertyIsActive: {
            UInt32 active = 0;
            if (!readInput(size, data, active)) return kAudioHardwareBadPropertySizeError;
            bool changed;
            {
                std::lock_guard<std::mutex> lock(gIOMutex);
                changed = gStreamActive.exchange(active != 0) != (active != 0);
                if (changed && gIOClients.load() > 0) mh::running(active != 0);
            }
            const AudioServerPlugInHostRef host = gHost.load();
            if (changed && host) host->PropertiesChanged(host, object, 1, address);
            return noErr;
        }
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

// MARK: - IO

OSStatus StartIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32) {
    if (const OSStatus err = checkDevice(driver, device)) return err;
    std::lock_guard<std::mutex> lock(gIOMutex);
    const UInt32 clients = gIOClients.load(std::memory_order_relaxed);
    if (clients == UINT32_MAX) return kAudioHardwareIllegalOperationError;
    if (clients == 0) {
        mh::running(gStreamActive.load());
        gAnchorHostTime.store(mach_absolute_time(), std::memory_order_relaxed);
    }
    gIOClients.store(clients + 1, std::memory_order_release);  // publishes the anchor
    return noErr;
}

OSStatus StopIO(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32) {
    if (const OSStatus err = checkDevice(driver, device)) return err;
    std::lock_guard<std::mutex> lock(gIOMutex);
    const UInt32 clients = gIOClients.load(std::memory_order_relaxed);
    if (clients == 0) return kAudioHardwareIllegalOperationError;
    gIOClients.store(clients - 1, std::memory_order_release);
    if (clients == 1) mh::running(false);
    return noErr;
}

// Realtime. Derived purely from the anchor, so it needs no lock or mutable state.
OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32,
                          Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed) {
    if (const OSStatus err = checkDevice(driver, device)) return err;
    if (!outSampleTime || !outHostTime || !outSeed) return kAudioHardwareIllegalOperationError;
    if (gIOClients.load(std::memory_order_acquire) == 0) return kAudioHardwareNotRunningError;

    const UInt64 anchor = gAnchorHostTime.load(std::memory_order_relaxed);
    const Float64 ticksPerPeriod =
        gTicksPerFrame.load(std::memory_order_relaxed) * kZeroTimeStampPeriod;
    if (ticksPerPeriod <= 0) return kAudioHardwareNotRunningError;

    const UInt64 now = mach_absolute_time();
    const UInt64 elapsed = now > anchor ? now - anchor : 0;
    const UInt64 periods = static_cast<UInt64>(static_cast<Float64>(elapsed) / ticksPerPeriod);
    *outSampleTime = static_cast<Float64>(periods) * kZeroTimeStampPeriod;
    *outHostTime = anchor + static_cast<UInt64>(static_cast<Float64>(periods) * ticksPerPeriod);
    *outSeed = 1;
    return noErr;
}

OSStatus WillDoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32,
                           UInt32 operation, Boolean* outWillDo, Boolean* outInPlace) {
    if (const OSStatus err = checkDevice(driver, device)) return err;
    if (outWillDo) *outWillDo = operation == kAudioServerPlugInIOOperationReadInput;
    if (outInPlace) *outInPlace = true;
    return noErr;
}

OSStatus BeginIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32, UInt32,
                          UInt32, const AudioServerPlugInIOCycleInfo*) {
    return checkDevice(driver, device);
}

// Realtime.
OSStatus DoIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device,
                       AudioObjectID stream, UInt32, UInt32 operation, UInt32 frames,
                       const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer,
                       void*) {
    if (const OSStatus err = checkDevice(driver, device)) return err;
    if (stream != kStream) return kAudioHardwareBadStreamError;
    if (operation != kAudioServerPlugInIOOperationReadInput || frames == 0) return noErr;
    if (!inIOCycleInfo || !ioMainBuffer) return kAudioHardwareIllegalOperationError;
    if (gStreamActive.load()) {
        mh::read(static_cast<float*>(ioMainBuffer), frames, inIOCycleInfo->mInputTime.mSampleTime);
    } else {
        std::fill_n(static_cast<float*>(ioMainBuffer), frames, 0.0f);
    }
    return noErr;
}

OSStatus EndIOOperation(AudioServerPlugInDriverRef driver, AudioObjectID device, UInt32, UInt32,
                        UInt32, const AudioServerPlugInIOCycleInfo*) {
    return checkDevice(driver, device);
}

// MARK: - Interface table

AudioServerPlugInDriverInterface gInterface = {
    nullptr,  // reserved
    QueryInterface,
    AddRef,
    Release,
    Initialize,
    CreateDevice,
    DestroyDevice,
    AddDeviceClient,
    RemoveDeviceClient,
    PerformConfigurationChange,
    AbortConfigurationChange,
    HasProperty,
    IsPropertySettable,
    GetPropertyDataSize,
    GetPropertyData,
    SetPropertyData,
    StartIO,
    StopIO,
    GetZeroTimeStamp,
    WillDoIOOperation,
    BeginIOOperation,
    DoIOOperation,
    EndIOOperation};

AudioServerPlugInDriverInterface* gInterfacePtr = &gInterface;
AudioServerPlugInDriverRef const gDriver = &gInterfacePtr;

}  // namespace

// MARK: - CFPlugIn factory

// Name this function under CFPlugInFactories in the bundle's Info.plist.
extern "C" __attribute__((visibility("default"))) void* MicHarborFactory(
    CFAllocatorRef, CFUUIDRef requestedTypeUUID) {
    if (!requestedTypeUUID || !CFEqual(requestedTypeUUID, kAudioServerPlugInTypeUUID))
        return nullptr;
    gRefCount.fetch_add(1);  // the caller owns the returned reference
    return gDriver;
}
