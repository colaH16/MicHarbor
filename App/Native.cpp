#include "Native.h"
#include "../Driver/Queue.hpp"
#include <mach/mach_time.h>
struct CaptureQueue {
    SampleQueue audio;
    std::atomic<float> gain{0};
    std::atomic<bool> stopped{false};
    std::atomic<double> rate{48000.0};
    std::atomic<unsigned> quantum{0};
    std::atomic<unsigned> revision{0};
    mach_timebase_info_data_t timebase{};
    CaptureQueue() { mach_timebase_info(&timebase); }
};
CaptureQueue *mhCreate() { return new CaptureQueue; }
void mhDestroy(CaptureQueue *q) { delete q; }
void mhPush(CaptureQueue *q, const float *p, int n, double rate) {
    if (n<=0 || !std::isfinite(rate) || rate<8000 || rate>384000) return;
    if (rate!=q->rate.load(std::memory_order_relaxed)) {
        q->revision.fetch_add(1);
        q->audio.flush();
        q->rate.store(rate);
        q->revision.fetch_add(1);
    }
    q->quantum.store(unsigned(n));
    q->audio.push(p,n,mach_continuous_time());
}
bool mhPull(CaptureQueue *q, float *out, int n) {
    const auto revision=q->revision.load();
    if(revision&1) return false;
    const double rate=q->rate.load();
    const unsigned reserve=std::max(unsigned(rate/100), q->quantum.load());
    const double lifetime=std::max(0.090,2.5*reserve/rate);
    const auto ticks=uint64_t(lifetime*1e9*q->timebase.denom/q->timebase.numer);
    return q->audio.pull(out,n,rate/48000.0,reserve,mach_continuous_time(),ticks)
        && revision==q->revision.load();
}
double mhAge(CaptureQueue *q) {
    const auto t=q->audio.last();
    if(!t) return 1e9;
    return (mach_continuous_time()-t)*1e-9*q->timebase.numer/q->timebase.denom;
}
uint64_t mhDropped(CaptureQueue *q) { return q->audio.dropped(); }

// Separate SPSC instance. Only the engine writes or flushes. HAL only reads.
void mhMonitorGain(CaptureQueue *q, float gain) {
    q->gain.store(std::isfinite(gain) ? std::clamp(gain,0.f,1.f) : 0.f);
}
void mhMonitorStop(CaptureQueue *q) { q->stopped.store(true); }
bool mhMonitorStopped(CaptureQueue *q) { return q->stopped.load(); }
void mhMonitorFlush(CaptureQueue *q) { q->audio.flush(); }
void mhMonitorRead(CaptureQueue *q, float *out, int n, double rate) {
    if (n<=0) return;
    const auto ttl=uint64_t(90000000.0*q->timebase.denom/q->timebase.numer);
    if (rate>=8000 && rate<=384000 && !mhMonitorStopped(q) &&
        q->audio.pull(out,n,48000.0/rate,480,mach_continuous_time(),ttl)) {
        const auto gain=q->gain.load();
        for(int i=0; i<n; ++i) {
            const float v=out[i]*gain;
            out[i]=std::isfinite(v) ? std::clamp(v,-1.f,1.f) : 0.f;
        }
        if(!mhMonitorStopped(q)) return;
    }
    std::fill_n(out,n,0.f);
}
