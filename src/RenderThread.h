#pragma once
// One real-time thread per plugin instance. DAWs such as Studio Pro call plugins from worker threads that are not real-time,
// so macOS may interrupt an AU3 in the middle of a render (stalls of 8-10 ms, seen as dropouts). The DAW's thread hands the
// render to this thread and waits for it: same block, no added buffer.
#import <AudioToolbox/AudioToolbox.h>
#include <atomic>
#include <thread>

namespace au3 {

class RenderThread {
public:
  explicit RenderThread(double sampleRate);
  ~RenderThread();  // only while no run() is in progress
  template <class F> void run(uint32_t frames, F& f) noexcept {
    fn = [](void* p) { (*static_cast<F*>(p))(); };
    ctx = &f;
    n = frames;
    dispatch_semaphore_signal(go);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
  }
  static void refreshWorkgroup();  // main thread, now and then: looks up the group of the audio device in use

private:
  void loop();
  dispatch_semaphore_t go = dispatch_semaphore_create(0), done = dispatch_semaphore_create(0);
  void (*fn)(void*) = nullptr;
  void* ctx = nullptr;
  uint32_t n = 0;
  const double rate;
  std::atomic<bool> quit{false};
  std::thread thread;
};

} // namespace au3
