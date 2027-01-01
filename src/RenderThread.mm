#include "RenderThread.h"
#import <CoreAudio/CoreAudio.h>
#include <algorithm>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <os/workgroup.h>
#include <pthread.h>
#include <unistd.h>
#include <vector>

namespace au3 {

// Threads in the audio device's workgroup are scheduled together with its I/O thread, which halves render times.
static os_unfair_lock groupLock = OS_UNFAIR_LOCK_INIT;
static os_workgroup_t group = nil;             // guarded by groupLock
static std::atomic<uint32_t> groupVersion{0};  // changes whenever group does

static os_workgroup_t findGroup() {
  AudioObjectPropertyAddress a{kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
  UInt32 size = 0;
  if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, nullptr, &size)) return nil;
  std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &size, ids.data())) return nil;
  ids.resize(size / sizeof(AudioObjectID));
  for (AudioObjectID id : ids) {
    UInt32 running = 0;
    size = sizeof running;
    a = {kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};  // in this process
    if (AudioObjectGetPropertyData(id, &a, 0, nullptr, &size, &running) || !running) continue;
    a = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    if (AudioObjectGetPropertyDataSize(id, &a, 0, nullptr, &size) || !size) continue;
    void* g = nullptr;
    size = sizeof g;
    a = {kAudioDevicePropertyIOThreadOSWorkgroup, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (!AudioObjectGetPropertyData(id, &a, 0, nullptr, &size, &g) && g) return (__bridge_transfer os_workgroup_t)g;
  }
  return nil;
}

void RenderThread::refreshWorkgroup() {
  static std::atomic<uint64_t> last{0};
  const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), before = last.load();
  if (before && now - before < NSEC_PER_SEC) return;
  last = now;
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{  // never on main: the audio system can be slow to answer
    os_workgroup_t g = findGroup();
    if (!g) return;  // audio stopped: keep the old one
    os_unfair_lock_lock(&groupLock);
    const bool changed = g != group;
    os_workgroup_t old = group;
    group = g;
    os_unfair_lock_unlock(&groupLock);
    if (changed) ++groupVersion;
    (void)old;
  });
}

RenderThread::RenderThread(double rate, void (*work)(void*), std::shared_ptr<void> keep) : core(std::make_shared<Core>()) {
  core->rate = rate > 0 ? rate : 48000;
  core->work = work;
  core->keep = std::move(keep);
  thread = std::thread([c = core]() mutable {
    loop(*c);
    // The last reference to an AU3 is dropped on the main thread.
    auto* last = new std::shared_ptr<Core>(std::move(c));
    dispatch_async(dispatch_get_main_queue(), ^{ delete last; });
  });
}

RenderThread::~RenderThread() {
  for (int i = 0; !idle() && i < 100; ++i) usleep(1000);  // merely slow?
  const bool hung = !idle();
  core->quit = true;
  dispatch_semaphore_signal(core->go);
  if (hung) thread.detach(); else thread.join();
}

bool RenderThread::run(uint32_t frames, double maxSeconds) noexcept {
  Core& c = *core;
  c.n = frames;
  c.started.fetch_add(1, std::memory_order_relaxed);
  dispatch_semaphore_signal(c.go);
  const dispatch_time_t until = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(maxSeconds * NSEC_PER_SEC));
  while (!dispatch_semaphore_wait(c.done, until)) if (idle()) return true;  // a signal may be left over from a late block
  return idle();
}

void RenderThread::loop(Core& c) {
  pthread_setname_np("AU3 Bridge render");
  mach_timebase_info_data_t tb;
  mach_timebase_info(&tb);
  const double ticks = 1e9 * tb.denom / tb.numer;
  auto realtime = [&](double seconds) {  // must be done within one audio block
    seconds = std::clamp(seconds, 0.0003, 0.05);
    thread_time_constraint_policy_data_t p{(uint32_t)(seconds * ticks), (uint32_t)(seconds * ticks * .5), (uint32_t)(seconds * ticks), 1};
    thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
  };
  uint32_t longest = 64, seen = 0;
  os_workgroup_t mine = nil;
  os_workgroup_join_token_s token;
  auto leave = [&] { if (mine) os_workgroup_leave(mine, &token); mine = nil; };
  realtime(longest / c.rate);
  for (;;) {
    dispatch_semaphore_wait(c.go, DISPATCH_TIME_FOREVER);
    if (c.quit) break;
    if (c.n > longest) { longest = c.n; realtime(longest / c.rate); }
    if (const uint32_t v = groupVersion.load(std::memory_order_acquire); v != seen && os_unfair_lock_trylock(&groupLock)) {
      os_workgroup_t g = group;
      os_unfair_lock_unlock(&groupLock);
      seen = v;
      leave();
      if (g && os_workgroup_join(g, &token) == 0) mine = g;
    }
    c.work(c.keep.get());
    c.finished.fetch_add(1, std::memory_order_release);
    dispatch_semaphore_signal(c.done);
  }
  leave();  // a thread may not end while it is in a workgroup
}

} // namespace au3
