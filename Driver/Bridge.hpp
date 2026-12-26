#pragma once
#include "Queue.hpp"
#include <CoreAudio/AudioServerPlugIn.h>
#include <Security/Security.h>
#include <mach/mach_time.h>
#include <mutex>
#include <array>
#ifndef MH_TEAM
#define MH_TEAM ""
#endif

namespace mh {
constexpr uint32_t version = 0x4d480001;
struct Header { uint32_t protocol, epoch; uint64_t key[2], sent; };
static_assert(sizeof(Header)==32);
inline SampleQueue fifo;
inline std::atomic<uint32_t> generation{0};
inline std::mutex writer;
inline pid_t sender = -1;
inline uint64_t key[2]{};
inline mach_timebase_info_data_t timebase{};
inline uint64_t ttl = 0;
inline std::atomic<uint64_t> revision{0};
inline void clear() {
    revision.fetch_add(1, std::memory_order_acq_rel);
    fifo.flush();
    revision.fetch_add(1, std::memory_order_release);
}

inline OSStatus requirement(SecRequirementRef *rule) {
    return SecRequirementCreateWithString(CFSTR("anchor apple generic and identifier \"app.cola16.MicHarbor\" and certificate leaf[subject.OU] = \"" MH_TEAM "\" and ! (entitlement[\"com.apple.security.get-task-allow\"] exists)"),kSecCSDefaultFlags,rule);
}

inline bool trusted(pid_t pid) {
    if (pid<=0 || !*MH_TEAM) return false;
    auto number=CFNumberCreate(nullptr,kCFNumberIntType,&pid);
    if (!number) return false;
    const void *keys[]={kSecGuestAttributePid}, *values[]={number};
    auto guest=CFDictionaryCreate(nullptr,keys,values,1,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
    SecCodeRef code=nullptr;
    SecRequirementRef rule=nullptr;
    bool ok=guest && SecCodeCopyGuestWithAttributes(nullptr,guest,kSecCSDefaultFlags,&code)==errSecSuccess &&
        requirement(&rule)==errSecSuccess &&
        SecCodeCheckValidity(code,kSecCSDefaultFlags,rule)==errSecSuccess;
    if(rule) CFRelease(rule);
    if(code) CFRelease(code);
    if(guest) CFRelease(guest);
    CFRelease(number);
    return ok;
}

inline void running(bool on) {
    std::lock_guard<std::mutex> lock(writer);
    if(!timebase.denom) {
        mach_timebase_info(&timebase);
        ttl=80000000ULL*timebase.denom/timebase.numer;
    }
    const auto old=generation.load();
    if((old & 1u)==unsigned(on)) return;
    sender=-1; clear();
    generation.store(old+1);
}
inline CFDataRef status() {
    uint32_t words[]={version,generation.load()};
    return CFDataCreate(nullptr,reinterpret_cast<const UInt8*>(words),sizeof words);
}

// A random capability per stream avoids a Security.framework call per buffer.
// Only a validated signed host can bind a new capability. Never expose it via GET.
inline OSStatus submit(pid_t pid, CFDataRef packet) {
    if(!packet || CFGetTypeID(packet)!=CFDataGetTypeID()) return kAudioHardwareIllegalOperationError;
    const auto bytes=CFDataGetLength(packet);
    if(bytes!=sizeof(Header) && bytes!=sizeof(Header)+480*sizeof(float)) return kAudioHardwareBadPropertySizeError;
    auto p=CFDataGetBytePtr(packet);
    Header h; memcpy(&h,p,sizeof h);
    if(h.protocol!=version || !pid || !(h.key[0]|h.key[1])) return kAudioHardwareIllegalOperationError;
    std::lock_guard<std::mutex> lock(writer);
    if(!(h.epoch&1) || generation.load()!=h.epoch) return kAudioHardwareNotRunningError;
    auto now=mach_continuous_time();
    if(h.sent>now || now-h.sent>ttl) return kAudioHardwareIllegalOperationError;
    if(pid!=sender || memcmp(key,h.key,sizeof key)) {
        if(bytes!=sizeof(Header) || !trusted(pid)) return kAudioHardwareIllegalOperationError;
        sender=pid; memcpy(key,h.key,sizeof key);
    }
    if(bytes==sizeof(Header)) { clear(); return noErr; }
    std::array<float,480> audio;
    memcpy(audio.data(),p+sizeof h,sizeof audio);
    fifo.push(audio.data(),audio.size(),h.sent);
    return noErr;
}

// The HAL can ask for the same time slice for more than one input client.
inline void read(float *out, UInt32 frames, Float64 when) noexcept {
    static std::atomic_flag busy=ATOMIC_FLAG_INIT;
    static std::array<float,8192> window{};
    static uint32_t epoch=0, count=0;
    static double previous=-1;
    static uint64_t saved=0, cachedRevision=0;
    std::fill_n(out,frames,0.0f);
    const auto g=generation.load();
    const auto serial=revision.load(std::memory_order_acquire);
    if((serial&1) || !(g&1) || !frames || frames>window.size() || busy.test_and_set(std::memory_order_acquire)) return;
    const auto t=mach_continuous_time();
    if(cachedRevision!=serial || previous!=when || count!=frames || epoch!=g || t-saved>ttl) {
        if(!fifo.pull(window.data(),frames,1,480,t,ttl)) std::fill_n(window.data(),frames,0.0f);
        cachedRevision=serial; previous=when; count=frames; epoch=g; saved=t;
    }
    if(fifo.last() && generation.load()==g) std::copy_n(window.data(),frames,out);
    if(revision.load(std::memory_order_acquire)!=serial) std::fill_n(out,frames,0.0f);
    busy.clear(std::memory_order_release);
}
}
