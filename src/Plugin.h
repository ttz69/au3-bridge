#pragma once
#include "Engine.h"
#include "RenderThread.h"
#include "public.sdk/source/vst/vstsinglecomponenteffect.h"
#include "pluginterfaces/vst/ivstmidicontrollers.h"
#include "pluginterfaces/vst/ivstparameterchanges.h"
#include "pluginterfaces/vst/ivstevents.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include <map>
#include <set>

namespace au3 {
namespace SV = Steinberg::Vst;
class Editor;

enum class Kind { Fixed, AnyInstrument, AnyEffect };
enum class Status { Empty, Loading, Ready, Missing, Failed, Stopped };

// Class ids carry the AU3's own codes, so a saved project can always name the AU3 it needs.
void makeCID(Kind, const Desc&, Steinberg::TUID out);
bool parseCID(const Steinberg::TUID, Kind&, Desc&);

// Audio thread never waits: if the main thread is swapping the AU3, that block is passed over.
class Gate {
  std::atomic<bool> taken{false};
public:
  bool tryEnter() noexcept { return !taken.exchange(true, std::memory_order_acquire); }
  void leave() noexcept { taken.store(false, std::memory_order_release); }
  void enterFromMain();
};

class Plugin : public SV::SingleComponentEffect, public SV::IMidiMapping {
public:
  Plugin(Kind k, const Desc& d) : kind(k), desc(d) {}
  using Steinberg::Vst::SingleComponentEffect::setState;

  Steinberg::tresult PLUGIN_API initialize(Steinberg::FUnknown*) override;
  Steinberg::tresult PLUGIN_API terminate() override;
  Steinberg::tresult PLUGIN_API setActive(Steinberg::TBool) override;
  Steinberg::tresult PLUGIN_API setProcessing(Steinberg::TBool) override { return Steinberg::kResultOk; }
  Steinberg::tresult PLUGIN_API setupProcessing(SV::ProcessSetup&) override;
  Steinberg::tresult PLUGIN_API canProcessSampleSize(Steinberg::int32 s) override { return s == SV::kSample32 ? Steinberg::kResultTrue : Steinberg::kResultFalse; }
  Steinberg::tresult PLUGIN_API process(SV::ProcessData&) override;
  Steinberg::uint32 PLUGIN_API getLatencySamples() override { return latency; }
  Steinberg::uint32 PLUGIN_API getTailSamples() override { return tail; }
  Steinberg::tresult PLUGIN_API setState(Steinberg::IBStream*) override;
  Steinberg::tresult PLUGIN_API getState(Steinberg::IBStream*) override;
  Steinberg::tresult PLUGIN_API setParamNormalized(SV::ParamID, SV::ParamValue) override;
  Steinberg::IPlugView* PLUGIN_API createView(Steinberg::FIDString) override;
  Steinberg::tresult PLUGIN_API getMidiControllerAssignment(Steinberg::int32, Steinberg::int16, SV::CtrlNumber, SV::ParamID&) override;

  OBJ_METHODS(Plugin, SV::SingleComponentEffect)
  DEFINE_INTERFACES
    DEF_INTERFACE(SV::IMidiMapping)
  END_DEFINE_INTERFACES(SV::SingleComponentEffect)
  REFCOUNT_METHODS(SV::SingleComponentEffect)

  // --- used by the editor (main thread) ---
  const Kind kind;
  Desc desc;
  Entry entry;
  Meta meta;
  Status status = Status::Empty;
  std::string error;
  std::shared_ptr<Engine> engine;
  Editor* editor = nullptr;
  bool generic() const { return kind != Kind::Fixed; }
  std::string title() const;
  void choose(const Desc&);
  void reload();
  void selectPreset(AUAudioUnitPreset*);
  void rememberUISize(double w, double h);
  double latencyMs() const { return rate > 0 ? latency * 1000.0 / rate : 0; }
  float load() const { return cpu.load(std::memory_order_relaxed); }

private:
  struct Ev { int32_t offset; uint32_t order; uint8_t what, len, b[3]; AUParameterAddress addr; float value; };
  struct Slot { uint32_t id; int index; double min, max; AUParameterAddress addr; };
  struct ABL8 { UInt32 n; AudioBuffer b[8]; };
  struct Live {  // everything a render touches: it stays valid even if the AU3 hangs and is left behind
    std::shared_ptr<Engine::Prepared> held;  // keeps the blocks alive
    __unsafe_unretained AURenderBlock render = nil;
    AURenderPullInputBlock pull = nil;
    std::vector<uint32_t> inCh, outCh;
    std::vector<std::vector<float>> in, out;
    std::vector<uint8_t> want;   // per output: does the DAW use it?
    std::vector<OSStatus> status;
    AudioTimeStamp ts{};
    uint32_t n = 0, maxFrames = 0;
    void work() noexcept;
  };

  void start();
  void onLoaded(NSString* err);
  void onDied();
  void retry();
  void onParam(int, double, ParamEvent);
  void endGesture(int);
  void syncValues();
  void syncSoon();
  void adoptValues(const std::vector<float>&);
  void snapshotSoon();
  void snapshot();
  void activateEngine();
  void goLive(std::shared_ptr<Engine::Prepared>);
  void deactivateEngine();
  void buildBuses();
  void buildParams();
  void updateLatency();
  void restart(Steinberg::int32 flags);
  void markDirty();
  void tick();
  void afterMain(double sec, void (Plugin::*fn)());
  bool takesMidi() const { return kind == Kind::AnyInstrument || (desc.valid() && desc.type != kAudioUnitType_Effect); }
  bool isEffect() const { return kind == Kind::AnyEffect || (kind == Kind::Fixed && desc.isEffect()); }

  void collect(SV::ProcessData&) noexcept;
  void emitMidi(SV::ProcessData&, int64_t start) noexcept;
  void passOver(SV::ProcessData&) noexcept;
  void pushMidi(int32_t off, uint8_t len, uint8_t a, uint8_t b, uint8_t c) noexcept;

  std::shared_ptr<Plugin*> alive;  // main thread only; emptied in terminate()
  NSDictionary* lastState = nil;
  std::set<int> touched;            // changed since lastState was taken
  std::map<int, double> gestures;   // parameter index -> time of last movement (<0: AU3 holds it)
  Engine::Process hung;             // the process that stopped answering
  int hangTries = 0;                // restarts left to get past it
  double lastDeath = -1e9, lastSnap = 0, loadStart = 0;
  bool active = false, syncQueued = false, snapQueued = false;
  double rate = 48000;
  int32_t maxFrames = 512;
  bool offline = false;
  Steinberg::uint32 latency = 0, tail = 0;
  dispatch_source_t timer = nil;
  std::shared_ptr<int> wanted;

  // --- audio thread state, changed only while holding the gate ---
  Gate gate;
  Engine::RT rt;
  std::shared_ptr<Live> live;
  Engine* rtEngine = nullptr;
  std::unique_ptr<RenderThread> renderThread;
  std::shared_ptr<Shared> rtShared;
  std::vector<Slot> slots;
  std::unique_ptr<std::atomic<uint64_t>[]> hostMoved, uiHolds;
  std::vector<Ev> evs;
  size_t evCount = 0;
  std::vector<float> dry;
  size_t dryPos = 0, dryLen = 0;
  int64_t sampleTime = 0;
  bool wasPlaying = false;
  int badRenders = 0;
  std::atomic<bool> bypassed{false}, renderFailed{false};
  std::atomic<uint64_t> lateSince{0};  // when the AU3 began to miss its time, 0 = in time
  std::atomic<float> cpu{0};
};

constexpr uint32_t kBypassId = 0x7f000000, kMidiId = 0x60000000, kMidiPer = 130;

} // namespace au3
