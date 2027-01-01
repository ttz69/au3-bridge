#pragma once
// One real-time thread per plugin instance. DAWs such as Studio Pro call plugins from worker threads that are not real-time,
// so macOS may interrupt an AU3 in the middle of a render (stalls of 8-10 ms, seen as dropouts). The DAW's thread hands the
// render to this thread and waits for it: same block, no added buffer.
#import <AudioToolbox/AudioToolbox.h>
#include <atomic>
#include <memory>
#include <thread>

namespace au3 {

class RenderThread {
public:
  // `work` runs once per block. It and `keep` (whatever it touches) outlive this object if the AU3 never returns.
  RenderThread(double sampleRate, void (*work)(void*), std::shared_ptr<void> keep);
  ~RenderThread();  // main thread; leaves a hung thread behind instead of waiting for it
  // Audio thread. True once the block is finished. False: the AU3 is late; do not call run() again until idle() is true.
  bool run(uint32_t frames, double maxSeconds) noexcept;
  bool idle() const noexcept { return core->finished.load(std::memory_order_acquire) == core->started.load(std::memory_order_relaxed); }
  static void refreshWorkgroup();  // main thread, now and then: looks up the group of the audio device in use

private:
  struct Core {
    dispatch_semaphore_t go = dispatch_semaphore_create(0), done = dispatch_semaphore_create(0);
    void (*work)(void*) = nullptr;
    std::shared_ptr<void> keep;
    uint32_t n = 0;
    double rate = 48000;
    std::atomic<uint64_t> started{0}, finished{0};  // blocks
    std::atomic<bool> quit{false};
  };
  static void loop(Core&);
  const std::shared_ptr<Core> core;
  std::thread thread;
};

} // namespace au3
