// Hosts one AU3.
//
// RULE: the main thread never makes a blocking call into the AU3. With its window open, an AU3 may itself be
// waiting for the DAW's main thread to draw, and both would freeze for good. So every property read, property
// write and resource call goes through one serial queue (`q`), and the results come back to the main thread.
#pragma once
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudioKit/CoreAudioKit.h>
#include "Catalog.h"
#include <atomic>
#include <functional>
#include <memory>

namespace au3 {

struct Transport {  // written by the audio thread just before render, read by the AU during render
  std::atomic<double> tempo{120}, beat{0}, barBeat{0}, samplePos{0}, cycleStart{0}, cycleEnd{0};
  std::atomic<int> num{4}, den{4};
  std::atomic<bool> playing{false}, recording{false}, cycling{false}, changed{false};
};

struct MidiOut { int64_t time; uint8_t len; uint8_t b[3]; };

// Fixed-size queue. Producers may be any AU thread, the consumer is the audio thread.
class MidiRing {
public:
  MidiRing() { for (uint32_t i = 0; i < N; ++i) cells[i].seq.store(i, std::memory_order_relaxed); }
  bool push(const MidiOut& m) noexcept;
  bool pop(MidiOut& m) noexcept;
private:
  static constexpr uint32_t N = 2048;
  struct Cell { std::atomic<uint32_t> seq; MidiOut m; } cells[N];
  std::atomic<uint32_t> head{0};
  uint32_t tail = 0;
};

struct Shared {  // outlives the AU, because its callbacks may arrive late
  Transport transport;
  MidiRing midi;
  std::atomic<double> sampleRate{48000};
};

enum class ParamEvent { Value, Touch, Release };

class Engine : public std::enable_shared_from_this<Engine> {
public:
  struct Callbacks {
    std::function<void(NSString* error)> loaded;  // nil error = ready
    std::function<void()> died;                   // the AU3's process went away
    std::function<void(int index, double value, ParamEvent)> param;
    std::function<void()> valuesChanged, infoChanged, layoutChanged;
  };

  explicit Engine(const Entry& e) : entry(e) {}
  ~Engine();
  void load(Callbacks cb);
  void close();

  struct RT {  // used by the audio thread through unretained copies; `Prepared` keeps them alive
    __unsafe_unretained AURenderBlock render = nil;
    __unsafe_unretained AUScheduleMIDIEventBlock midi = nil;
    __unsafe_unretained AUScheduleParameterBlock param = nil;
  };
  struct Prepared {
    bool ok = false, used = false;
    AUAudioUnit* unit = nil;  // released only after a render in progress has returned: Apple's dealloc waits for that
    AURenderBlock render = nil;
    AUScheduleMIDIEventBlock midi = nil;
    AUScheduleParameterBlock param = nil;
    std::vector<uint32_t> inCh, outCh;
    double latency = 0;
  };
  struct Info {
    NSArray<AUAudioUnitPreset*>* presets = @[];
    AUAudioUnitPreset* current = nil;
    double latency = 0, tail = 0;
  };

  // Waits at most `timeout`. If the AU3 needs longer, `late` runs on the main thread once it is done.
  std::shared_ptr<Prepared> prepare(double rate, uint32_t maxFrames, bool offline, std::vector<bool> inOn, std::vector<bool> outOn,
                                    double timeout, std::function<void(std::shared_ptr<Prepared>)> late);
  void unprepare();
  NSDictionary* state(double timeoutSec);  // nil if the AU3 does not answer in time
  void stateAsync(std::function<void(NSDictionary*)> done);
  void setState(NSDictionary*);
  void setPreset(AUAudioUnitPreset*);
  void setParam(int index, double value);
  void readValues(std::function<void(const std::vector<float>&)> done);
  void refreshInfo();

  const Entry entry;
  Meta meta;
  Info info;  // main thread copy
  AUViewController* view = nil;
  void requestView(std::function<void(AUViewController*)> done);
  std::shared_ptr<Shared> shared = std::make_shared<Shared>();
  std::atomic<bool> dead{false};

  struct Process { pid_t pid = 0; std::string path; };
  Process process;            // where the AU3 runs; every copy of it in this DAW shares that process
  static void end(const Process&);  // for a hung one only

private:
  struct Layout { Meta meta; NSArray<AUParameter*>* params; AUParameterTree* tree; Info info; };
  static Layout readLayout(AUAudioUnit*, const Desc&);  // on q
  static Info readInfo(AUAudioUnit*);                   // on q
  void adopt(Layout);
  void observe();
  void unobserve();
  dispatch_queue_t q = dispatch_queue_create("au3bridge.engine", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
  AUAudioUnit* au = nil;
  NSArray<AUParameter*>* params = nil;  // same order as meta.params
  AUParameterTree* tree = nil;
  std::shared_ptr<bool> allocated = std::make_shared<bool>(false);  // on q
  Callbacks cb;
  id observer = nil;
  AUParameterObserverToken token = nullptr;
  bool closed = false;
  int infoSeq = 0;  // only the newest answer counts, so quick preset clicks do not jump back
};

} // namespace au3
