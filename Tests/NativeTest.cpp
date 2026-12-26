#include "../App/Native.h"
#include <cassert>
#include <algorithm>
#include <cstdio>
#include <thread>
#include <chrono>
#include <vector>

// AC-006/010. Real callbacks can deliver several 10ms blocks at a time.
static void run(int hz, int quantum) {
    CaptureQueue *q = mhCreate();
    std::vector<float> chunk(quantum, 0.125f);
    float out[480];
    int sent=0, misses=0;
    for(int i=0; i<3000; ++i) {
        while(sent <= i*(hz/100)) {
            mhPush(q,chunk.data(),quantum,hz);
            sent+=quantum;
        }
        if(!mhPull(q,out,480)) { if(i>30) ++misses; }
        else assert(out[0] == 0.125f);
    }
    printf("%d Hz / %d frames: %d misses after startup\n",hz,quantum,misses);
    assert(!misses);
    assert(mhDropped(q)==0);
    mhDestroy(q);
}
static void preview(double rate, int count) {
    auto q=mhCreate();
    std::vector<float> sent(480,0.5f), heard(count,1.f);
    auto expect=[&](float sample) {
        mhMonitorRead(q,heard.data(),count,rate);
        for(float v:heard) assert(v==sample);
    };
    expect(0);
    mhMonitorGain(q,0.25f);
    for(int i=0;i<100;++i) mhPush(q,sent.data(),480,48000);
    expect(0.125f);
    assert(mhDropped(q)>0);
    for(float v:sent) assert(v==0.5f);
    mhMonitorFlush(q);
    expect(0);
    for(int i=0;i<6;++i) mhPush(q,sent.data(),480,48000);
    mhMonitorGain(q,1);
    expect(0.5f);
    mhMonitorStop(q);
    assert(mhMonitorStopped(q));
    mhPush(q,sent.data(),480,48000);
    expect(0);
    mhDestroy(q);
}
int main() {
    preview(44100,441);
    preview(48000,480);
    preview(96000,960);
    run(16000,512);
    run(44100,256);
    run(44100,4096);
    // At 44.1 kHz callbacks of 4096 frames can be over 90 ms apart.
    auto slow = mhCreate();
    std::vector<float> input(4096,0.125f);
    float block[480];
    mhPush(slow,input.data(),4096,44100);
    mhPush(slow,input.data(),4096,44100);
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    assert(mhPull(slow,block,480) && block[0]==0.125f);
    mhDestroy(slow);
    run(48000,2048);
    run(96000,512);
    CaptureQueue *q=mhCreate();
    float oldRate[1024], newRate[1024], out[480];
    std::fill_n(oldRate,1024,-0.5f);
    std::fill_n(newRate,1024,0.5f);
    mhPush(q,oldRate,1024,48000);
    mhPush(q,oldRate,1024,48000);
    mhPush(q,newRate,1024,16000);
    mhPush(q,newRate,1024,16000);
    assert(mhPull(q,out,480));
    for(float sample:out) assert(sample==0.5f);
    mhDestroy(q);
    puts("NativeTest: PASS");
}
