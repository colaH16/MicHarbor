// Offline, accelerated, synthetic tests for SampleQueue (AC-006 / AC-011).
// Time is simulated. "Depth" is frames queued behind the newest pushed frame;
// it is NOT a measurement of device, driver or end-to-end latency.
// Usage: QueueTest [--long]   (default 300 simulated s per drift; --long = 8 h)
#include "../Driver/Queue.hpp"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <memory>
#include <vector>

namespace {
constexpr unsigned N = 480, RESERVE = 480;            // 10 ms at 48 kHz
constexpr uint64_t MS = 1000000, PERIOD = 10 * MS, TTL = 100 * MS; // ns
constexpr double RATIO = 1.0, TARGET = N * RATIO + RESERVE;
const double LIMIT = std::max(TARGET * 2, TARGET + 960);
constexpr uint64_t M = 65536;                         // code period > 32768 ring
constexpr float SENTINEL = -9.f;
unsigned gChannels = 1;
int gFails = 0;
std::vector<float> gTable;

#define CHECK(c) do { if (!(c)) { ++gFails; \
  std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); } } while (0)

// Detect mono or interleaved stereo from the number of floats pull() writes.
void probeLayout() {
  std::vector<float> in(2048, 0.25f), out(128, SENTINEL);
  auto q = std::make_unique<SampleQueue>();
  q->push(in.data(), 1024, PERIOD);
  CHECK(q->pull(out.data(), 64, 1.0, 64, PERIOD, TTL));
  gChannels = out[64] != SENTINEL ? 2 : 1;
}

// Code (index mod M) maps to [0.25,0.75): float resolution is <= 2^-7 frame
// for any run length, and silence is distinguishable from valid data.
void buildTable() {
  gTable.resize((M + N) * gChannels);
  for (uint64_t i = 0; i < M + N; ++i)
    for (unsigned c = 0; c < gChannels; ++c)
      gTable[i * gChannels + c] = 0.25f + float(i % M) / float(2 * M);
}

struct Rig {
  std::unique_ptr<SampleQueue> q = std::make_unique<SampleQueue>();
  std::vector<float> out = std::vector<float>(N * gChannels + 8);
  uint64_t hi = 0, jumps = 0, backs = 0, bad = 0;
  double pos = 0, code = 0, first = 0;
  bool have = false;

  void push(uint64_t t) {
    q->push(gTable.data() + (hi % M) * gChannels, N, t);
    hi += N;
  }
  // Absolute position of a code; signed/double math avoids unsigned underflow.
  double absolute(double c) const {
    double lag = double(hi % M) - c;
    if (lag < 0) lag += double(M);
    return double(hi) - lag;
  }
  double depth() const { return double(hi) - first; }

  bool pull(uint64_t now) {
    std::fill(out.begin(), out.end(), SENTINEL);
    const bool ok = q->pull(out.data(), N, RATIO, RESERVE, now, TTL);
    for (size_t i = ok ? size_t(N) * gChannels : 0; i < out.size(); ++i)
      if (out[i] != SENTINEL) { ++bad; break; }       // overrun or false+write
    if (!ok) return false;
    for (unsigned i = 0; i < N; ++i) {
      const float v = out[i * gChannels];
      if (gChannels == 2 && v != out[i * 2 + 1]) ++bad;
      const double c = (double(v) - 0.25) * double(2 * M);
      if (!(c >= -0.1 && c < double(M) + 0.1)) ++bad;
      if (!have) {
        pos = absolute(c); code = c; have = true;
      } else {
        double e = code + 1;
        if (e >= double(M)) e -= double(M);
        if (e >= double(M) - 3 || e < 2) {            // interpolating code wrap
          code = e; pos += 1;
        } else {
          const double d = c - code;
          if (std::fabs(d - 1) <= 0.1) pos += d;
          else {
            const double p = absolute(c);
            ++jumps;
            if (!(p >= pos)) ++backs;
            pos = p;
          }
          code = c;
        }
      }
      if (i == 0) first = pos;
    }
    return true;
  }
  // Paired push/pull at nominal cadence; returns the number of good pulls.
  unsigned run(uint64_t& t, unsigned blocks) {
    unsigned good = 0;
    for (unsigned i = 0; i < blocks; ++i) {
      t += PERIOD; push(t); good += pull(t + PERIOD / 2);
    }
    return good;
  }
};

void testPrimeAndTtl() {
  Rig r;
  uint64_t t = PERIOD;
  CHECK(!r.pull(t));
  r.push(t);
  CHECK(!r.pull(t));                                  // below target
  t += PERIOD; r.push(t);
  t += PERIOD; r.push(t);
  CHECK(r.pull(t - 1));                               // now < stamp: no underflow
  CHECK(r.depth() <= LIMIT + 2);
  CHECK(r.bad == 0);

  Rig s;
  t = PERIOD;
  for (int i = 0; i < 3; ++i) s.push(t);
  t += TTL + 1;
  CHECK(!s.pull(t));                                  // expired, out untouched
  const double fresh = double(s.hi);
  for (int i = 0; i < 3; ++i) s.push(t);
  CHECK(s.pull(t));
  CHECK(s.first >= fresh - 1);
  CHECK(s.bad == 0);
}

void testOverload() {
  Rig r;
  uint64_t t = 0;
  CHECK(r.run(t, 100) >= 97);
  CHECK(r.jumps == 0 && r.q->dropped() == 0);

  for (int blocks : {10, 100}) {                      // burst, then ring overrun
    const uint64_t drops = r.q->dropped(), jumps = r.jumps;
    t += PERIOD;
    for (int i = 0; i < blocks; ++i) r.push(t);
    CHECK(r.pull(t));
    CHECK(r.depth() <= LIMIT + 2);
    CHECK(r.q->dropped() > drops);
    CHECK(r.jumps == jumps + 1);
  }
  const uint64_t drops = r.q->dropped();
  double worst = 0;
  unsigned misses = 0;
  for (int i = 0; i < 1000; ++i) {                    // sustained 2x producer
    t += PERIOD; r.push(t); r.push(t);
    if (r.pull(t)) worst = std::max(worst, r.depth()); else ++misses;
  }
  CHECK(misses == 0);
  CHECK(worst <= LIMIT + 2);
  CHECK(r.q->dropped() > drops);
  CHECK(r.backs == 0 && r.bad == 0);
  std::printf("overload: max depth %.1f frames, dropped %llu, jumps %llu\n",
              worst, (unsigned long long)r.q->dropped(),
              (unsigned long long)r.jumps);
}

// Push/pull until audio returns; it must start at or after index `fresh`.
void checkRecovery(Rig& r, uint64_t& t, double fresh) {
  bool ok = false;
  for (int i = 0; i < 5 && !ok; ++i) {
    t += PERIOD; r.push(t); ok = r.pull(t + PERIOD / 2);
  }
  CHECK(ok);
  CHECK(r.first >= fresh - 1);
  CHECK(r.depth() <= LIMIT + 2);
  const uint64_t jumps = r.jumps;
  CHECK(r.run(t, 200) == 200);
  CHECK(r.jumps == jumps);
  CHECK(r.backs == 0 && r.bad == 0);
}

void testStall() {
  Rig r;
  uint64_t t = 0;
  r.run(t, 100);
  unsigned good = 0;
  bool last = true;
  for (int i = 0; i < 100; ++i) { t += PERIOD; last = r.pull(t); good += last; }
  CHECK(!last);
  CHECK(good <= unsigned(LIMIT / N) + 1);             // only drains the queue
  CHECK(r.jumps == 0);
  checkRecovery(r, t, double(r.hi));
}

void testMuteFlush() {
  Rig r;
  uint64_t t = 0;
  r.run(t, 100);
  r.q->flush();
  CHECK(!r.pull(t + PERIOD / 2));
  checkRecovery(r, t, double(r.hi));
  for (int i = 0; i < 200; ++i) { t += PERIOD; r.push(t); } // muted, not pulling
  r.q->flush();
  CHECK(!r.pull(t));
  checkRecovery(r, t, double(r.hi));
}

void report(int ppm, unsigned window, std::vector<double>& d) {
  if (d.empty()) return;
  std::sort(d.begin(), d.end());
  auto pct = [&](double p) {
    const size_t rank = size_t(std::ceil(p * double(d.size())));
    return d[std::min(d.size(), std::max<size_t>(rank, 1)) - 1];
  };
  std::printf("%+4d ppm window %3u: n=%zu depth frames median %.1f p95 %.1f "
              "p99 %.1f max %.1f\n", ppm, window, d.size(), pct(.5), pct(.95),
              pct(.99), d.back());
  CHECK(d.back() <= LIMIT + 2);
  d.clear();
}

void testDrift(int ppm, uint64_t seconds) {
  constexpr uint64_t WINDOW = 300000 * MS;            // 5 simulated minutes
  Rig r;
  std::vector<double> depths;
  depths.reserve(31000);
  // Consumer period = 1e13 / (1e6 + ppm) ns, with an exact remainder carry.
  const uint64_t den = uint64_t(1000000 + ppm), num = 10000000000000ull;
  const uint64_t step = num / den, frac = num % den;
  uint64_t tc = PERIOD + PERIOD / 2, rem = 0, next = PERIOD + WINDOW;
  uint64_t misses = 0, startup = 0;
  unsigned window = 0;
  bool primed = false;
  for (uint64_t k = 1; k <= seconds * 100; ++k) {
    const uint64_t tp = k * PERIOD;
    r.push(tp);
    while (tc < tp + PERIOD) {                        // producer wins ties
      if (tc >= next) { report(ppm, window++, depths); next += WINDOW; }
      if (r.pull(tc)) { primed = true; depths.push_back(r.depth()); }
      else if (primed) ++misses;
      else ++startup;
      tc += step; rem += frac;
      if (rem >= den) { rem -= den; ++tc; }
    }
  }
  report(ppm, window, depths);
  std::printf("%+4d ppm total: %llu s simulated, misses %llu, jumps %llu, "
              "dropped %llu\n", ppm, (unsigned long long)seconds,
              (unsigned long long)misses, (unsigned long long)r.jumps,
              (unsigned long long)r.q->dropped());
  CHECK(primed && startup <= 4);
  CHECK(misses == 0);
  CHECK(r.jumps == 0 && r.backs == 0 && r.bad == 0);
  CHECK(r.q->dropped() == 0);
}
} // namespace

int main(int argc, char** argv) {
  uint64_t seconds = 300;
  for (int i = 1; i < argc; ++i) {
    if (!std::strcmp(argv[i], "--long")) seconds = 8 * 3600;
    else { std::fprintf(stderr, "usage: %s [--long]\n", argv[0]); return 2; }
  }
  probeLayout();
  buildTable();
  std::printf("synthetic queue test, %u channel(s); not a latency measurement\n",
              gChannels);
  testPrimeAndTtl();
  testOverload();
  testStall();
  testMuteFlush();
  for (int ppm : {0, 150, -150}) testDrift(ppm, seconds);
  std::printf("%s (%d failed checks)\n", gFails ? "FAILED" : "PASSED", gFails);
  return gFails ? 1 : 0;
}
