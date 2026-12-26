#pragma once
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>

// One producer and one consumer. Producer never waits for the reader.
// Absolute indices let the consumer catch up after a stall without replay.
class SampleQueue {
    static constexpr uint64_t capacity = 32768;
    static_assert(std::atomic<float>::is_always_lock_free);
    std::atomic<float> data[capacity]{};
    alignas(64) std::atomic<uint64_t> end{0}, floorIndex{0}, stamp{0};
    std::atomic<uint64_t> skips{0};
    double cursor = 0, correction = 0;
    bool primed = false;
public:
    void push(const float *p, unsigned count, uint64_t time) noexcept {
        if (!count || count > capacity/2) return;
        const auto b = end.load(std::memory_order_relaxed);
        for (unsigned i=0; i<count; ++i)
            data[(b+i)%capacity].store(std::isfinite(p[i]) ? p[i] : 0, std::memory_order_relaxed);
        stamp.store(time, std::memory_order_release);
        end.store(b+count, std::memory_order_release);
    }
    // Serialized with push. Reader discards even blocks being read when flush occurred.
    void flush() noexcept {
        floorIndex.store(end.load(std::memory_order_acquire), std::memory_order_release);
        stamp.store(0, std::memory_order_release);
    }
    uint64_t last() const noexcept { return stamp.load(std::memory_order_acquire); }
    uint64_t dropped() const noexcept { return skips.load(std::memory_order_relaxed); }
    bool pull(float *out, unsigned n, double ratio, unsigned reserve, uint64_t now, uint64_t ttl) noexcept {
        const auto hi=end.load(std::memory_order_acquire), lo=floorIndex.load(std::memory_order_acquire);
        const auto time=last();
        if(!n || !time || (now>time && now-time>ttl) || lo>hi || !std::isfinite(ratio) || ratio<=0) {
            primed=false; cursor=double(hi); return false;
        }
        if(cursor < lo) { cursor=double(lo); primed=false; }
        const double target=n*ratio+reserve;
        if(target*2>=capacity) return false;
        if(hi-cursor>std::max(target*2.0, target+960)) {
            skips.fetch_add(uint64_t(hi-cursor-target), std::memory_order_relaxed);
            cursor=hi-target;
            correction=0;
        }
        if (!primed) {
            if(hi-cursor<target) return false;
            correction=0; primed=true;
        }
        const double error=(hi-cursor-target)/target;
        correction=0.98*correction+0.02*std::clamp(error*0.02,-0.004,0.004);
        const double step=ratio*(1+correction);
        if(cursor+(n-1)*step+1>=hi) {
            primed=false;
            return false;
        }
        double pos=cursor;
        for(unsigned i=0; i<n; ++i, pos+=step) {
            auto k=uint64_t(pos);
            const float a=data[k%capacity].load(std::memory_order_relaxed);
            const float b=data[(k+1)%capacity].load(std::memory_order_relaxed);
            out[i]=a+float(pos-k)*(b-a);
        }
        if(floorIndex.load(std::memory_order_acquire)!=lo || end.load(std::memory_order_acquire)-uint64_t(cursor)>=capacity) {
            primed=false; cursor=double(hi); return false;
        }
        cursor=pos;
        return true;
    }
};
