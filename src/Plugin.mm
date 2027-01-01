#include "Plugin.h"
#include "Editor.h"
#include "base/source/fstreamer.h"
#include <algorithm>
#include <cmath>
#include <mach/mach_time.h>

using namespace Steinberg;
using namespace Steinberg::Vst;

namespace au3 {

static double ticksPerSec() {
  static const double t = [] { mach_timebase_info_data_t i; mach_timebase_info(&i); return 1e9 * i.denom / i.numer; }();
  return t;
}
static double nowSec() { return mach_absolute_time() / ticksPerSec(); }
static void copyName(const std::string& s, String128 out) {
  NSString* n = [NSString stringWithUTF8String:s.c_str()] ?: @"";
  NSUInteger len = std::min<NSUInteger>(n.length, 127);
  [n getCharacters:(unichar*)out range:NSMakeRange(0, len)];
  out[len] = 0;
}

void Gate::enterFromMain() { while (!tryEnter()) usleep(50); }

static void put4(char* p, uint32_t v) { for (int i = 0; i < 4; ++i) p[i] = char(v >> (24 - 8 * i)); }
static uint32_t get4(const char* p) { uint32_t v = 0; for (int i = 0; i < 4; ++i) v = (v << 8) | uint8_t(p[i]); return v; }
void makeCID(Kind k, const Desc& d, TUID out) {
  put4(out, k == Kind::Fixed ? 'AU3B' : 'AU3G');
  put4(out + 4, k == Kind::AnyInstrument ? 'inst' : k == Kind::AnyEffect ? 'efct' : d.type);
  put4(out + 8, k == Kind::Fixed ? d.sub : 0);
  put4(out + 12, k == Kind::Fixed ? d.manu : 0);
}
bool parseCID(const TUID c, Kind& k, Desc& d) {
  if (get4(c) == 'AU3G') {
    uint32_t t = get4(c + 4);
    if (t != 'inst' && t != 'efct') return false;
    k = t == 'inst' ? Kind::AnyInstrument : Kind::AnyEffect;
    d = {};
    return true;
  }
  if (get4(c) != 'AU3B') return false;
  k = Kind::Fixed;
  d = {get4(c + 4), get4(c + 8), get4(c + 12)};
  return d.valid();
}

// --- parameters -------------------------------------------------------------------------------
class AUParam : public Parameter {
public:
  AUParam(const ParamMeta& m) : m(m) {
    info = {};
    info.id = m.id;
    copyName(m.name, info.title);
    copyName(m.name, info.shortTitle);
    copyName(m.unit, info.units);
    info.stepCount = m.steps;
    info.defaultNormalizedValue = toNormalized(m.def);
    info.unitId = kRootUnitId;
    info.flags = m.writable ? ParameterInfo::kCanAutomate : ParameterInfo::kIsReadOnly;
    if (!m.values.empty()) info.flags |= ParameterInfo::kIsList;
    valueNormalized = info.defaultNormalizedValue;
  }
  ParamValue toPlain(ParamValue n) const override {
    double v = m.min + n * (m.max - m.min);
    return m.steps > 0 ? std::round(v) : v;
  }
  ParamValue toNormalized(ParamValue p) const override { return std::clamp((p - m.min) / (m.max - m.min), 0.0, 1.0); }
  void toString(ParamValue n, String128 s) const override {
    double v = toPlain(n);
    size_t i = (size_t)std::llround(v - m.min);
    if (i < m.values.size()) return copyName(m.values[i], s);
    if (m.steps == 1) return copyName(v > m.min ? "On" : "Off", s);
    double range = m.max - m.min;
    char b[64];
    snprintf(b, sizeof b, "%.*f", m.steps > 0 || range >= 1000 ? 0 : range >= 20 ? 1 : 2, v);
    copyName(b, s);
  }
  bool fromString(const TChar* s, ParamValue& n) const override {
    NSString* t = [NSString stringWithCharacters:(const unichar*)s length:std::char_traits<char16_t>::length((const char16_t*)s)];
    for (size_t i = 0; i < m.values.size(); ++i)
      if ([t caseInsensitiveCompare:[NSString stringWithUTF8String:m.values[i].c_str()] ?: @""] == NSOrderedSame) { n = toNormalized(m.min + i); return true; }
    double v;
    if (![[NSScanner scannerWithString:t] scanDouble:&v]) return false;
    n = toNormalized(v);
    return true;
  }
private:
  ParamMeta m;
};

void Plugin::buildParams() {
  parameters.removeAll();
  // Bypass comes first: Studio Pro remembers its position and would take another parameter for it once an AU3 is chosen.
  if (isEffect()) {
    parameters.addParameter(STR16("Bypass"), nullptr, 1, bypassed ? 1 : 0, ParameterInfo::kCanAutomate | ParameterInfo::kIsBypass, kBypassId);
    parameters.getParameter(kBypassId)->setNormalized(bypassed ? 1 : 0);
  }
  for (auto& m : meta.params) parameters.addParameter(new AUParam(m));
  if (takesMidi())  // VST3 delivers controllers, pitch bend and pressure as parameters
    for (int ch = 0; ch < 16; ++ch)
      for (uint32_t c = 0; c < kMidiPer; ++c) {
        ParameterInfo i{};
        i.id = kMidiId + ch * kMidiPer + c;
        char t[48];
        if (c == kPitchBend) snprintf(t, sizeof t, "MIDI %d Pitch Bend", ch + 1);
        else if (c == kAfterTouch) snprintf(t, sizeof t, "MIDI %d Pressure", ch + 1);
        else snprintf(t, sizeof t, "MIDI %d CC %u", ch + 1, c);
        copyName(t, i.title);
        i.defaultNormalizedValue = c == kPitchBend ? 0.5 : 0;
        i.flags = ParameterInfo::kIsHidden;
        parameters.addParameter(new Parameter(i));
      }

  gate.enterFromMain();
  slots.clear();
  for (size_t i = 0; i < meta.params.size(); ++i) {
    auto& m = meta.params[i];
    if (m.writable) slots.push_back({m.id, (int)i, m.min, m.max, m.address});
  }
  std::sort(slots.begin(), slots.end(), [](auto& a, auto& b) { return a.id < b.id; });
  hostMoved.reset(new std::atomic<uint64_t>[meta.params.size() + 1]());
  uiHolds.reset(new std::atomic<uint64_t>[meta.params.size() + 1]());
  gate.leave();
}

tresult PLUGIN_API Plugin::getMidiControllerAssignment(int32 bus, int16 ch, CtrlNumber c, ParamID& id) {
  if (!takesMidi() || bus != 0 || ch < 0 || ch > 15 || c < 0 || c >= (int)kMidiPer) return kResultFalse;
  id = kMidiId + ch * kMidiPer + c;
  return kResultTrue;
}

// --- buses ------------------------------------------------------------------------------------
static SpeakerArrangement arrangement(uint32_t ch) {
  switch (ch) {
    case 1: return SpeakerArr::kMono;
    case 4: return SpeakerArr::k40Music;
    case 6: return SpeakerArr::k51;
    case 8: return SpeakerArr::k71Cine;
    default: return SpeakerArr::kStereo;
  }
}

void Plugin::buildBuses() {
  removeAllBusses();
  std::vector<BusMeta> ins = meta.ins, outs = meta.outs;
  if (kind == Kind::AnyInstrument) {  // fixed layout: the DAW never has to rewire when you switch AU3s
    ins.clear(); outs.assign(1, {"Main", 2});
    for (int i = 2; i <= 16; ++i) outs.push_back({"Out " + std::to_string(i), 2});
  } else if (kind == Kind::AnyEffect) {
    ins = {{"Input", 2}, {"Sidechain", 2}}; outs = {{"Output", 2}};
  } else {
    if (outs.empty()) outs.push_back({"Output", 2});
    if (isEffect() && ins.empty()) ins.push_back({"Input", 2});
  }
  auto add = [&](const std::vector<BusMeta>& v, bool input) {
    for (size_t i = 0; i < v.size(); ++i) {
      std::string n = v[i].name.empty() ? (input ? (i ? "Sidechain" : "Input") : (i ? "Out " + std::to_string(i + 1) : "Main")) : v[i].name;
      String128 name;
      copyName(n, name);
      // Studio Pro won't let you switch on outputs marked kAux, so every output is a main one.
      auto t = i && input ? kAux : kMain;
      int32 f = i ? 0 : BusInfo::kDefaultActive;
      if (input) addAudioInput(name, arrangement(v[i].channels), t, f);
      else addAudioOutput(name, arrangement(v[i].channels), t, f);
    }
  };
  add(ins, true);
  add(outs, false);
  if (takesMidi()) addEventInput(STR16("MIDI In"), 16);
  if (!isEffect()) addEventOutput(STR16("MIDI Out"), 16);
}

// --- life cycle -------------------------------------------------------------------------------
tresult PLUGIN_API Plugin::initialize(FUnknown* ctx) {
  tresult r = SingleComponentEffect::initialize(ctx);
  if (r != kResultOk) return r;
  alive = std::make_shared<Plugin*>(this);
  evs.resize(8192);
  processContextRequirements.needTempo().needTimeSignature().needProjectTimeMusic().needBarPositionMusic().needTransportState().needCycleMusic();
  tail = isEffect() ? 0 : kInfiniteTail;
  if (desc.valid()) {
    Entry e;
    if (find(desc, e)) { entry = e; meta = loadMeta(desc, e.version); }
  }
  buildBuses();
  buildParams();
  timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
  dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC, 100 * NSEC_PER_MSEC);
  std::weak_ptr<Plugin*> w = alive;
  dispatch_source_set_event_handler(timer, ^{ if (auto p = w.lock()) (*p)->tick(); });
  dispatch_resume(timer);
  if (desc.valid()) start();
  return kResultOk;
}

tresult PLUGIN_API Plugin::terminate() {
  alive.reset();
  if (timer) { dispatch_source_cancel(timer); timer = nil; }
  if (editor) editor->pluginGone();
  editor = nullptr;
  deactivateEngine();
  if (engine) engine->close();
  engine.reset();
  lastState = nil;
  return SingleComponentEffect::terminate();
}

std::string Plugin::title() const {
  if (!entry.name.empty()) return entry.name;
  return desc.valid() ? "AU3 not installed" : kind == Kind::AnyEffect ? "AU3 Effect" : "AU3 Instrument";
}

void Plugin::start() {
  deactivateEngine();
  if (engine) engine->close();
  engine.reset();
  gestures.clear();
  error.clear();
  Entry e;
  if (!find(desc, e)) {  // keep lastState: saving the project must not lose the sound
    status = Status::Missing;
    if (editor) editor->refresh(true);
    return;
  }
  entry = e;
  status = Status::Loading;
  loadStart = nowSec();
  engine = std::make_shared<Engine>(e);
  engine->meta.uiW = meta.uiW; engine->meta.uiH = meta.uiH;
  std::weak_ptr<Plugin*> w = alive;
  auto with = [w](auto fn) { return [w, fn](auto... a) { if (auto p = w.lock()) fn(*p, a...); }; };
  engine->load({
      .loaded = with([](Plugin* p, NSString* err) { p->onLoaded(err); }),
      .died = with([](Plugin* p) { p->onDied(); }),
      .param = with([](Plugin* p, int i, double v, ParamEvent e) { p->onParam(i, v, e); }),
      .valuesChanged = with([](Plugin* p) { p->syncSoon(); }),
      .infoChanged = with([](Plugin* p) { p->updateLatency(); if (p->editor) p->editor->refresh(false); }),
      .layoutChanged = with([](Plugin* p) {
        p->meta = p->engine->meta;
        p->buildParams();
        p->restart(kParamTitlesChanged | kParamValuesChanged);
      }),
  });
  if (editor) editor->refresh(true);
}

// The next try, a moment later, because a process that was just ended needs that to disappear.
void Plugin::retry() {
  --hangTries;
  loadStart = nowSec();
  afterMain(0.5, &Plugin::start);
}

void Plugin::onLoaded(NSString* err) {
  if (err) {
    if (hangTries > 0) { retry(); return; }
    error = err.UTF8String;
    status = Status::Failed;
    if (editor) editor->refresh(true);
    return;
  }
  hangTries = 0;
  int32 flags = 0;
  bool buses = kind == Kind::Fixed && !meta.sameBuses(engine->meta);
  bool params = !meta.sameParams(engine->meta);
  std::map<uint32_t, double> moved;
  for (int i : touched) if (i < (int)meta.params.size()) moved[meta.params[i].id] = getParamNormalized(meta.params[i].id);
  meta = engine->meta;
  if (buses) { buildBuses(); flags |= kIoChanged; }
  if (params) { buildParams(); flags |= kParamTitlesChanged | kParamValuesChanged; }
  if (lastState) engine->setState(lastState);
  touched.clear();
  for (size_t i = 0; i < meta.params.size(); ++i) {
    auto it = moved.find(meta.params[i].id);
    if (it == moved.end()) continue;
    engine->setParam((int)i, meta.params[i].min + it->second * (meta.params[i].max - meta.params[i].min));
    touched.insert((int)i);
  }
  status = Status::Ready;
  if (active) activateEngine();
  updateLatency();
  syncValues();
  if (flags) restart(flags);
  snapshotSoon();
  if (editor) editor->refresh(true);
}

void Plugin::onDied() {
  if (status != Status::Ready && status != Status::Loading) return;
  if (status == Status::Loading && hangTries > 0) { retry(); return; }  // another copy ended the hung process
  NSLog(@"AU3 Bridge: %s stopped unexpectedly", entry.name.c_str());
  double t = nowSec();
  bool again = t - lastDeath > 60;  // one automatic restart; a repeat offender waits for the user
  lastDeath = t;
  status = Status::Stopped;
  deactivateEngine();
  if (again) start();
  else if (editor) editor->refresh(true);
}

void Plugin::tick() {
  if (active) RenderThread::refreshWorkgroup();
  if (renderFailed.exchange(false) && engine) { engine->dead = true; onDied(); }
  if (status == Status::Loading && nowSec() - loadStart > 30) {  // if it does answer later, onLoaded still takes it
    error = "The AU3 does not respond.";
    status = Status::Failed;
    if (editor) editor->refresh(true);
  }
  // Late once is a click. Late for seconds means it hangs: replace it, with its sound.
  if (const uint64_t t = lateSince; t && renderThread && !renderThread->idle() && (mach_absolute_time() - t) / ticksPerSec() > 3) {
    NSLog(@"AU3 Bridge: %s does not respond", entry.name.c_str());
    if (engine) { engine->dead = true; hung = engine->process; }
    hangTries = 2;
    onDied();
  }
  // A new copy lands in the same process. If that hangs as a whole, it has to go.
  if (status == Status::Loading && hangTries > 0 && nowSec() - loadStart > 3) { Engine::end(hung); retry(); }
  // AU3s do not announce edits such as sequencer steps, so while the window is open keep a recent copy for crash recovery.
  if (editor && nowSec() - lastSnap > 10) snapshotSoon();
  if (editor) editor->tick();
}

void Plugin::choose(const Desc& d) {
  if (!generic()) return;
  desc = d;
  lastState = nil;
  hangTries = 0;
  touched.clear();
  meta = {};
  Entry e;
  if (find(d, e)) meta = loadMeta(d, e.version);
  buildParams();
  restart(kParamTitlesChanged | kParamValuesChanged);
  lastDeath = -1e9;
  start();
  markDirty();
}

void Plugin::reload() { if (desc.valid()) { lastDeath = -1e9; start(); } }

void Plugin::selectPreset(AUAudioUnitPreset* p) {
  if (status != Status::Ready) return;
  engine->setPreset(p);
  syncSoon();
  markDirty();
  if (editor) editor->refresh(false);
}

void Plugin::rememberUISize(double w, double h) {
  if (!engine || (meta.uiW == w && meta.uiH == h)) return;
  meta.uiW = engine->meta.uiW = w;
  meta.uiH = engine->meta.uiH = h;
  saveMeta(desc, entry.version, meta);
}

void Plugin::restart(int32 f) { if (componentHandler) componentHandler->restartComponent(f); }
void Plugin::markDirty() {
  FUnknownPtr<IComponentHandler2> h(componentHandler);
  if (h) h->setDirty(true);
}
void Plugin::afterMain(double sec, void (Plugin::*fn)()) {
  std::weak_ptr<Plugin*> w = alive;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    if (auto p = w.lock()) ((*p)->*fn)();
  });
}

void Plugin::updateLatency() {
  if (status != Status::Ready) return;
  uint32 l = (uint32)std::lround(engine->info.latency * rate);
  double t = engine->info.tail;
  if (isEffect()) tail = !(t < 1e6) ? kInfiniteTail : (uint32)std::lround(t * rate);
  if (l == latency) return;
  latency = l;
  restart(kLatencyChanged);
}

// --- values travelling between AU3 and DAW ------------------------------------------------------
void Plugin::syncSoon() { if (!syncQueued) { syncQueued = true; afterMain(0.05, &Plugin::syncValues); } }

void Plugin::syncValues() {
  syncQueued = false;
  if (status != Status::Ready) return;
  std::weak_ptr<Plugin*> w = alive;
  engine->readValues([w](const std::vector<float>& v) { if (auto p = w.lock()) (*p)->adoptValues(v); });
}

void Plugin::adoptValues(const std::vector<float>& v) {
  if (status != Status::Ready || v.size() != meta.params.size()) return;
  bool changed = false;
  uint64_t now = mach_absolute_time(), recent = (uint64_t)(0.3 * ticksPerSec());
  for (size_t i = 0; i < v.size(); ++i) {
    if (gestures.count((int)i) || now - hostMoved[i].load(std::memory_order_relaxed) < recent) continue;
    Parameter* p = parameters.getParameter(meta.params[i].id);
    if (!p) continue;
    double n = p->toNormalized(v[i]);
    if (std::fabs(n - p->getNormalized()) > 1e-5) { p->setNormalized(n); changed = true; }
  }
  if (changed) { restart(kParamValuesChanged); snapshotSoon(); }
}

// Keeps a recent copy of the sound, used to restore it if the AU3 crashes.
void Plugin::snapshotSoon() { if (!snapQueued) { snapQueued = true; afterMain(1.0, &Plugin::snapshot); } }

void Plugin::snapshot() {
  snapQueued = false;
  lastSnap = nowSec();
  if (status != Status::Ready) return;
  std::weak_ptr<Plugin*> w = alive;
  std::weak_ptr<Engine> e = engine;
  engine->stateAsync([w, e](NSDictionary* s) {
    auto p = w.lock();
    if (p && s && (*p)->engine == e.lock()) { (*p)->lastState = s; (*p)->touched.clear(); }
  });
}

void Plugin::onParam(int i, double v, ParamEvent ev) {
  if (status != Status::Ready || i >= (int)meta.params.size() || !meta.params[i].writable) return;
  ParamID id = meta.params[i].id;
  Parameter* p = parameters.getParameter(id);
  if (!p) return;
  auto g = gestures.find(i);
  uint64_t now = mach_absolute_time();
  if (ev == ParamEvent::Release) { if (g != gestures.end()) endGesture(i); return; }
  if (g == gestures.end()) {
    // The DAW's own automation comes back to us here; sending it on would overwrite the user's lane.
    if (ev == ParamEvent::Value && now - hostMoved[i].load(std::memory_order_relaxed) < (uint64_t)(0.3 * ticksPerSec())) return;
    double n = p->toNormalized(v);
    if (ev == ParamEvent::Value && std::fabs(n - p->getNormalized()) < 1e-6) return;
    beginEdit(id);
    gestures[i] = 0;
  }
  gestures[i] = ev == ParamEvent::Touch || gestures[i] < 0 ? -1 : nowSec();
  uiHolds[i].store(now + (uint64_t)(0.5 * ticksPerSec()), std::memory_order_relaxed);
  double n = p->toNormalized(v);
  p->setNormalized(n);
  performEdit(id, n);
  touched.insert(i);
  if (gestures[i] > 0) {
    std::weak_ptr<Plugin*> w = alive;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      auto q = w.lock();
      if (!q) return;
      auto it = (*q)->gestures.find(i);
      if (it != (*q)->gestures.end() && it->second > 0 && nowSec() - it->second > 0.3) (*q)->endGesture(i);
    });
  }
}

void Plugin::endGesture(int i) {
  gestures.erase(i);
  uiHolds[i].store(mach_absolute_time() + (uint64_t)(0.1 * ticksPerSec()), std::memory_order_relaxed);
  endEdit(meta.params[i].id);
}

tresult PLUGIN_API Plugin::setParamNormalized(ParamID id, ParamValue v) {
  tresult r = SingleComponentEffect::setParamNormalized(id, v);
  if (r != kResultOk || id >= kMidiId) return r;
  if (!NSThread.isMainThread) return r;
  for (size_t i = 0; i < meta.params.size(); ++i) {
    if (meta.params[i].id != id) continue;
    touched.insert((int)i);
    if (status == Status::Ready && !active && meta.params[i].writable)
      engine->setParam((int)i, meta.params[i].min + v * (meta.params[i].max - meta.params[i].min));
    break;
  }
  return r;
}

// --- saving -----------------------------------------------------------------------------------
tresult PLUGIN_API Plugin::getState(IBStream* s) {
  if (!s) return kInvalidArgument;
  @autoreleasepool {
    if (status == Status::Ready && engine)
      if (NSDictionary* d = engine->state(4)) { lastState = d; if (NSThread.isMainThread) touched.clear(); }
    NSData* data = lastState ? [NSPropertyListSerialization dataWithPropertyList:lastState format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil] : nil;
    IBStreamer w(s, kLittleEndian);
    bool ok = w.writeInt32u('AU3S') && w.writeInt32u(1) && w.writeInt32u(desc.type) && w.writeInt32u(desc.sub) &&
              w.writeInt32u(desc.manu) && w.writeInt32u(bypassed ? 1 : 0) && w.writeInt32u((uint32)data.length);
    if (ok && data.length) ok = w.writeRaw(data.bytes, (TSize)data.length) == (TSize)data.length;
    return ok ? kResultOk : kResultFalse;
  }
}

tresult PLUGIN_API Plugin::setState(IBStream* s) {
  if (!s) return kInvalidArgument;
  @autoreleasepool {
    IBStreamer r(s, kLittleEndian);
    uint32 magic = 0, ver = 0, by = 0, len = 0;
    Desc d;
    if (!r.readInt32u(magic) || magic != 'AU3S' || !r.readInt32u(ver) || ver != 1 || !r.readInt32u(d.type) || !r.readInt32u(d.sub) ||
        !r.readInt32u(d.manu) || !r.readInt32u(by) || !r.readInt32u(len) || len > (256u << 20)) return kResultFalse;
    NSDictionary* dict = nil;
    if (len) {
      NSMutableData* data = [NSMutableData dataWithLength:len];
      if (r.readRaw(data.mutableBytes, len) != (TSize)len) return kResultFalse;
      dict = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
      if (![dict isKindOfClass:NSDictionary.class]) return kResultFalse;
    }
    if (!generic() && d.valid() && !(d == desc)) return kResultFalse;
    bypassed = by != 0;
    std::weak_ptr<Plugin*> w = alive;
    auto apply = ^{
      auto q = w.lock();
      if (!q) return;
      Plugin* p = *q;
      if (Parameter* b = p->parameters.getParameter(kBypassId)) b->setNormalized(by ? 1 : 0);
      if (p->generic() && d.valid() && !(d == p->desc)) p->choose(d);
      p->lastState = dict;
      p->touched.clear();
      if (p->status == Status::Ready && dict) { p->engine->setState(dict); p->syncSoon(); }
    };
    if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
    return kResultOk;
  }
}

IPlugView* PLUGIN_API Plugin::createView(FIDString name) {
  if (!FIDStringsEqual(name, ViewType::kEditor) || editor) return nullptr;
  return new Editor(this);
}

// --- starting and stopping audio ----------------------------------------------------------------
tresult PLUGIN_API Plugin::setupProcessing(ProcessSetup& s) {
  rate = s.sampleRate;
  maxFrames = s.maxSamplesPerBlock;
  offline = s.processMode == kOffline;
  return SingleComponentEffect::setupProcessing(s);
}

tresult PLUGIN_API Plugin::setActive(TBool on) {
  if ((on != 0) == active) return kResultOk;
  active = on != 0;
  if (active) { activateEngine(); updateLatency(); } else deactivateEngine();
  return kResultOk;
}

void Plugin::activateEngine() {
  if (status != Status::Ready || !engine) return;
  deactivateEngine();
  auto on = [&](BusList& l) { std::vector<bool> v; for (auto& b : l) v.push_back(b->isActive()); return v; };
  std::weak_ptr<Plugin*> w = alive;
  auto token = wanted = std::make_shared<int>(0);  // a newer activation makes this one stale
  auto r = engine->prepare(rate, (uint32_t)maxFrames, offline, on(audioInputs), on(audioOutputs), 2.0, [w, token](std::shared_ptr<Engine::Prepared> late) {
    if (auto p = w.lock(); p && (*p)->wanted == token) (*p)->goLive(late);
  });
  if (r) goLive(r);
}

void Plugin::goLive(std::shared_ptr<Engine::Prepared> r) {
  if (!r || r->used) return;
  r->used = true;
  if (!r->ok || !active) return;
  const uint32_t mf = (uint32_t)maxFrames;
  auto l = std::make_shared<Live>();
  l->held = r;
  l->render = r->render;
  l->inCh = r->inCh; l->outCh = r->outCh;
  l->maxFrames = mf;
  for (uint32_t c : l->inCh) l->in.emplace_back((size_t)c * mf, 0.f);
  for (uint32_t c : l->outCh) l->out.emplace_back((size_t)c * mf, 0.f);
  l->want.assign(l->outCh.size(), 0);
  l->status.assign(l->outCh.size(), -1);
  Live* q = l.get();  // not a shared_ptr: the block belongs to it
  if (!l->inCh.empty()) l->pull = ^AUAudioUnitStatus(AudioUnitRenderActionFlags*, const AudioTimeStamp*, AUAudioFrameCount n, NSInteger bus, AudioBufferList* b) {
    if (bus < 0 || bus >= (NSInteger)q->in.size() || n > mf) return kAudioUnitErr_NoConnection;
    for (UInt32 c = 0; c < b->mNumberBuffers; ++c) {
      float* src = q->in[bus].data() + (size_t)std::min(c, q->inCh[bus] - 1) * mf;
      if (b->mBuffers[c].mData) memcpy(b->mBuffers[c].mData, src, n * sizeof(float));
      else b->mBuffers[c].mData = src;
      b->mBuffers[c].mDataByteSize = n * sizeof(float);
    }
    return noErr;
  };
  const size_t dl = (size_t)std::lround(r->latency * rate);
  std::vector<float> dr(dl * 2, 0.f);
  // An offline export may take as long as it likes, so it renders directly.
  auto th = offline ? nullptr : std::make_unique<RenderThread>(rate, [](void* x) { static_cast<Live*>(x)->work(); }, l);
  gate.enterFromMain();
  rt.render = r->render; rt.midi = r->midi; rt.param = r->param;
  live.swap(l);
  dry.swap(dr);
  dryLen = dl; dryPos = 0;
  rtShared = engine->shared;
  badRenders = 0;
  lateSince = 0;
  rtEngine = engine.get();
  renderThread.swap(th);
  gate.leave();
}

void Plugin::deactivateEngine() {
  wanted.reset();
  gate.enterFromMain();
  rtEngine = nullptr;
  rt = {};
  lateSince = 0;
  auto old = std::move(live);
  auto th = std::move(renderThread);
  gate.leave();
  th.reset();
  if (engine) engine->unprepare();
  cpu = 0;
}

// --- audio thread: no locks, no allocation, no Objective-C messages -------------------------------
void Plugin::pushMidi(int32_t off, uint8_t len, uint8_t a, uint8_t b, uint8_t c) noexcept {
  if (evCount < evs.size()) { evs[evCount] = {off, (uint32_t)evCount, 0, len, {a, b, c}, 0, 0}; ++evCount; }
}

void Plugin::collect(ProcessData& d) noexcept {
  evCount = 0;
  const int32 last = std::max(0, d.numSamples - 1);
  const uint64_t now = mach_absolute_time();
  if (auto* pc = d.inputParameterChanges) {
    for (int32 i = 0, n = pc->getParameterCount(); i < n; ++i) {
      IParamValueQueue* q = pc->getParameterData(i);
      if (!q) continue;
      const ParamID id = q->getParameterId();
      const int32 points = q->getPointCount();
      int32 off; ParamValue v;
      if (id == kBypassId) {
        if (points > 0 && q->getPoint(points - 1, off, v) == kResultTrue) bypassed.store(v >= 0.5, std::memory_order_relaxed);
        continue;
      }
      if (id >= kMidiId && id < kMidiId + 16 * kMidiPer) {
        const uint8_t ch = uint8_t((id - kMidiId) / kMidiPer), c = uint8_t((id - kMidiId) % kMidiPer);
        for (int32 k = 0; k < points; ++k) {
          if (q->getPoint(k, off, v) != kResultTrue) continue;
          off = std::clamp(off, 0, last);
          if (c == kPitchBend) { int b = std::clamp((int)std::lround(v * 16383), 0, 16383); pushMidi(off, 3, 0xE0 | ch, b & 127, uint8_t(b >> 7)); }
          else if (c == kAfterTouch) pushMidi(off, 2, 0xD0 | ch, uint8_t(std::lround(v * 127)) & 127, 0);
          else pushMidi(off, 3, 0xB0 | ch, c, uint8_t(std::lround(v * 127)) & 127);
        }
        continue;
      }
      auto s = std::lower_bound(slots.begin(), slots.end(), id, [](const Slot& a, ParamID b) { return a.id < b; });
      if (s == slots.end() || s->id != id) continue;
      if (now < uiHolds[s->index].load(std::memory_order_relaxed)) continue;  // the user is turning this knob in the AU3
      hostMoved[s->index].store(now, std::memory_order_relaxed);
      for (int32 k = 0; k < points && evCount < evs.size(); ++k)
        if (q->getPoint(k, off, v) == kResultTrue) {
          evs[evCount] = {std::clamp(off, 0, last), (uint32_t)evCount, 1, 0, {0, 0, 0}, s->addr, float(s->min + v * (s->max - s->min))};
          ++evCount;
        }
    }
  }
  if (auto* in = d.inputEvents) {
    for (int32 i = 0, n = in->getEventCount(); i < n; ++i) {
      Event e;
      if (in->getEvent(i, e) != kResultTrue) continue;
      const int32 off = std::clamp(e.sampleOffset, 0, last);
      auto v7 = [](float v) { return uint8_t(std::clamp((int)std::lround(v * 127), 0, 127)); };
      if (e.type == Event::kNoteOnEvent) pushMidi(off, 3, 0x90 | (e.noteOn.channel & 15), e.noteOn.pitch & 127, std::max<uint8_t>(1, v7(e.noteOn.velocity)));
      else if (e.type == Event::kNoteOffEvent) pushMidi(off, 3, 0x80 | (e.noteOff.channel & 15), e.noteOff.pitch & 127, v7(e.noteOff.velocity));
      else if (e.type == Event::kPolyPressureEvent) pushMidi(off, 3, 0xA0 | (e.polyPressure.channel & 15), e.polyPressure.pitch & 127, v7(e.polyPressure.pressure));
    }
  }
  // "order" keeps controllers ahead of notes at the same sample; std::sort does not allocate.
  std::sort(evs.begin(), evs.begin() + evCount, [](const Ev& a, const Ev& b) { return a.offset != b.offset ? a.offset < b.offset : a.order < b.order; });
}

void Plugin::passOver(ProcessData& d) noexcept {
  const size_t bytes = (size_t)std::max(0, d.numSamples) * sizeof(float);
  for (int32 b = 0; b < d.numOutputs; ++b) {
    auto& o = d.outputs[b];
    const bool thru = b == 0 && isEffect() && d.numInputs > 0 && d.inputs[0].numChannels > 0 && d.inputs[0].channelBuffers32;
    for (int32 c = 0; o.channelBuffers32 && c < o.numChannels; ++c) {
      if (!o.channelBuffers32[c]) continue;
      const float* src = thru ? d.inputs[0].channelBuffers32[std::min(c, d.inputs[0].numChannels - 1)] : nullptr;
      if (src) { if (src != o.channelBuffers32[c]) memmove(o.channelBuffers32[c], src, bytes); }
      else memset(o.channelBuffers32[c], 0, bytes);
    }
    o.silenceFlags = thru ? d.inputs[0].silenceFlags : (o.numChannels >= 64 ? ~0ull : (1ull << o.numChannels) - 1);
  }
}

void Plugin::emitMidi(ProcessData& d, int64_t start) noexcept {
  MidiOut m;
  while (rtShared->midi.pop(m)) {
    if (!d.outputEvents) continue;
    Event e{};
    e.sampleOffset = (int32)std::clamp<int64_t>(m.time - start, 0, std::max(0, d.numSamples - 1));
    const uint8_t s = m.b[0] & 0xF0, ch = m.b[0] & 15;
    if (s == 0x90 && m.b[2]) { e.type = Event::kNoteOnEvent; e.noteOn = {ch, m.b[1], 0, m.b[2] / 127.f, 0, -1}; }
    else if (s == 0x80 || s == 0x90) { e.type = Event::kNoteOffEvent; e.noteOff = {ch, m.b[1], m.b[2] / 127.f, -1, 0}; }
    else if (s == 0xA0) { e.type = Event::kPolyPressureEvent; e.polyPressure = {ch, m.b[1], m.b[2] / 127.f, -1}; }
    else if (s == 0xB0 || s == 0xD0 || s == 0xE0) {
      e.type = Event::kLegacyMIDICCOutEvent;
      if (s == 0xB0) e.midiCCOut = {m.b[1], (int8)ch, (int8)m.b[2], 0};
      else e.midiCCOut = {uint8(s == 0xD0 ? kAfterTouch : kPitchBend), (int8)ch, (int8)m.b[1], (int8)m.b[2]};
    } else continue;
    d.outputEvents->addEvent(e);
  }
}

void Plugin::Live::work() noexcept {  // on the render thread
  for (size_t b = 0; b < out.size(); ++b) {
    status[b] = -1;
    if (!want[b]) continue;
    ABL8 l;
    l.n = outCh[b];
    for (uint32_t c = 0; c < l.n; ++c) l.b[c] = {1, (UInt32)(n * sizeof(float)), out[b].data() + (size_t)c * maxFrames};
    AudioUnitRenderActionFlags f = 0;
    status[b] = render(&f, &ts, n, (NSInteger)b, (AudioBufferList*)&l, pull);
    for (uint32_t c = 0; status[b] == noErr && c < l.n; ++c) {
      float* p = out[b].data() + (size_t)c * maxFrames;
      if (l.b[c].mData && l.b[c].mData != p) memcpy(p, l.b[c].mData, n * sizeof(float));
    }
  }
}

tresult PLUGIN_API Plugin::process(ProcessData& d) {
  if (!gate.tryEnter()) { passOver(d); return kResultOk; }
  const uint64_t t0 = mach_absolute_time();
  collect(d);
  const int32 n = d.numSamples;
  if (!rtEngine || !rt.render || rtEngine->dead.load(std::memory_order_relaxed) || n > maxFrames) {
    passOver(d);
    gate.leave();
    return kResultOk;
  }
  for (size_t i = 0; i < evCount; ++i) {
    const Ev& e = evs[i];
    const AUEventSampleTime at = AUEventSampleTimeImmediate + e.offset;
    if (e.what == 1) { if (rt.param) rt.param(at, 0, e.addr, e.value); }
    else if (rt.midi) rt.midi(at, 0, e.len, e.b);
  }
  if (n <= 0) { gate.leave(); return kResultOk; }

  if (const ProcessContext* c = d.processContext) {
    auto& t = rtShared->transport;
    auto put = [](auto& a, auto v) { a.store(v, std::memory_order_relaxed); };
    const bool playing = c->state & ProcessContext::kPlaying;
    if (c->state & ProcessContext::kTempoValid) put(t.tempo, c->tempo);
    if (c->state & ProcessContext::kTimeSigValid) { put(t.num, (int)c->timeSigNumerator); put(t.den, (int)c->timeSigDenominator); }
    if (c->state & ProcessContext::kProjectTimeMusicValid) put(t.beat, c->projectTimeMusic);
    if (c->state & ProcessContext::kBarPositionValid) put(t.barBeat, c->barPositionMusic);
    if (c->state & ProcessContext::kCycleValid) { put(t.cycleStart, c->cycleStartMusic); put(t.cycleEnd, c->cycleEndMusic); }
    put(t.samplePos, (double)c->projectTimeSamples);
    put(t.cycling, (c->state & ProcessContext::kCycleActive) != 0);
    put(t.recording, (c->state & ProcessContext::kRecording) != 0);
    put(t.playing, playing);
    put(t.changed, playing != wasPlaying);
    wasPlaying = playing;
  }

  const size_t bytes = (size_t)n * sizeof(float);
  Live& l = *live;
  bool done = !renderThread || renderThread->idle();  // otherwise it is still busy with an earlier block
  if (done) {
    lateSince.store(0, std::memory_order_relaxed);
    for (size_t b = 0; b < l.in.size(); ++b)
      for (uint32_t c = 0; c < l.inCh[b]; ++c) {
        float* dst = l.in[b].data() + (size_t)c * l.maxFrames;
        const bool has = (int32)b < d.numInputs && d.inputs[b].numChannels > 0 && d.inputs[b].channelBuffers32;
        const float* src = has ? d.inputs[b].channelBuffers32[std::min<int32>((int32)c, d.inputs[b].numChannels - 1)] : nullptr;
        if (src) memcpy(dst, src, bytes); else memset(dst, 0, bytes);
      }
    for (size_t b = 0; b < l.out.size(); ++b)
      l.want[b] = (int32)b < d.numOutputs && d.outputs[b].channelBuffers32 && d.outputs[b].numChannels > 0 &&
                  (b == 0 || (b < audioOutputs.size() && audioOutputs[b]->isActive()));
    l.n = (uint32_t)n;
    l.ts = {};
    l.ts.mSampleTime = (double)sampleTime;
    l.ts.mHostTime = t0;
    l.ts.mFlags = kAudioTimeStampSampleTimeValid | kAudioTimeStampHostTimeValid;
    // A block's own length is all the time there is; beyond that only this plugin goes silent, not the whole DAW.
    if (!renderThread) l.work();
    else if (!renderThread->run((uint32_t)n, std::clamp(maxFrames / rate, 0.004, 0.1))) {
      done = false;
      lateSince.store(mach_absolute_time(), std::memory_order_relaxed);
    }
  }
  sampleTime += n;
  emitMidi(d, sampleTime - n);

  // Effects: the dry signal, delayed by the AU3's latency so that it stays in time. Used for bypass and while the AU3 is late.
  const bool fx = isEffect() && !l.in.empty() && d.numOutputs > 0 && d.outputs[0].channelBuffers32;
  const bool useDry = fx && (!done || bypassed.load(std::memory_order_relaxed));
  if (fx && (useDry || dryLen)) {
    auto& o = d.outputs[0];
    const int32 ins = d.numInputs > 0 && d.inputs[0].channelBuffers32 ? d.inputs[0].numChannels : 0;
    for (int32 i = 0; i < n; ++i) {
      float x[2];
      for (int32 c = 0; c < 2; ++c) {  // read both first: the DAW may pass the same buffer as input and output
        const float* src = ins > 0 ? d.inputs[0].channelBuffers32[std::min(c, ins - 1)] : nullptr;
        x[c] = src ? src[i] : 0;
        if (dryLen) std::swap(x[c], dry[dryPos * 2 + c]);
      }
      if (useDry) for (int32 c = 0; c < std::min(o.numChannels, 2); ++c) if (o.channelBuffers32[c]) o.channelBuffers32[c][i] = x[c];
      if (dryLen && ++dryPos == dryLen) dryPos = 0;
    }
  }
  for (int32 b = 0; b < d.numOutputs; ++b) {
    auto& o = d.outputs[b];
    if (!o.channelBuffers32 || o.numChannels <= 0) continue;
    const bool good = done && b < (int32)l.out.size() && l.want[b] && l.status[b] == noErr;
    const bool dryHere = b == 0 && useDry;
    for (int32 c = dryHere ? 2 : 0; c < o.numChannels; ++c) {
      float* p = o.channelBuffers32[c];
      if (!p) continue;
      if (good) memcpy(p, l.out[b].data() + (size_t)std::min<uint32_t>((uint32_t)c, l.outCh[b] - 1) * l.maxFrames, bytes);
      else memset(p, 0, bytes);
    }
    o.silenceFlags = good || dryHere ? 0 : (1ull << std::min(o.numChannels, 63)) - 1;
  }
  if (!done) { gate.leave(); return kResultOk; }
  const bool ok = l.out.empty() || !l.want[0] || l.status[0] == noErr;
  if (ok) badRenders = 0;
  else if (++badRenders == 50) renderFailed.store(true, std::memory_order_relaxed);

  const float used = float((mach_absolute_time() - t0) / ticksPerSec() * rate / n);
  cpu.store(cpu.load(std::memory_order_relaxed) * 0.98f + used * 0.02f, std::memory_order_relaxed);
  gate.leave();
  return kResultOk;
}

} // namespace au3
