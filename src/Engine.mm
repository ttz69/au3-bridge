#import <AVFoundation/AVFoundation.h>
#include "Engine.h"
#include <libproc.h>
#include <signal.h>
#import <objc/runtime.h>
#include <algorithm>
#include <cmath>
#include <unordered_set>

// Forwards KVO and the "extension process died" notification to a block on the main queue.
@interface AU3BridgeObserver : NSObject
@property(copy) void (^fire)(NSString* what);
@end
@implementation AU3BridgeObserver
- (void)observeValueForKeyPath:(NSString*)k ofObject:(id)o change:(NSDictionary*)c context:(void*)x {
  auto f = self.fire;
  if (f) dispatch_async(dispatch_get_main_queue(), ^{ f(k); });
}
- (void)invalidated:(NSNotification*)n {
  auto f = self.fire;
  if (f) dispatch_async(dispatch_get_main_queue(), ^{ f(@"invalidated"); });
}
@end

namespace au3 {

static NSArray<NSString*>* const kKeys = @[@"allParameterValues", @"currentPreset", @"latency", @"parameterTree"];

bool MidiRing::push(const MidiOut& m) noexcept {
  uint32_t pos = head.load(std::memory_order_relaxed);
  for (;;) {
    Cell& c = cells[pos % N];
    int32_t d = (int32_t)(c.seq.load(std::memory_order_acquire) - pos);
    if (d == 0) {
      if (head.compare_exchange_weak(pos, pos + 1, std::memory_order_relaxed)) {
        c.m = m;
        c.seq.store(pos + 1, std::memory_order_release);
        return true;
      }
    } else if (d < 0) return false;  // full
    else pos = head.load(std::memory_order_relaxed);
  }
}
bool MidiRing::pop(MidiOut& m) noexcept {
  Cell& c = cells[tail % N];
  if (c.seq.load(std::memory_order_acquire) != tail + 1) return false;
  m = c.m;
  c.seq.store(tail + N, std::memory_order_release);
  ++tail;
  return true;
}

Engine::~Engine() { close(); }

// Gives the AU3 the DAW's transport and a way to send MIDI. Must be repeated before every allocate: AU3s drop these
// when their render resources are released, and their sequencers then stop following the DAW.
static void connectHost(AUAudioUnit* unit, std::shared_ptr<Shared> sh) {  // on q
  unit.musicalContextBlock = nil;
  unit.transportStateBlock = nil;
  unit.MIDIOutputEventBlock = nil;
  unit.musicalContextBlock = ^BOOL(double* tempo, double* num, NSInteger* den, double* beat, NSInteger* toNext, double* barBeat) {
    auto& t = sh->transport;
    if (tempo) *tempo = t.tempo.load(std::memory_order_relaxed);
    if (num) *num = t.num.load(std::memory_order_relaxed);
    if (den) *den = t.den.load(std::memory_order_relaxed);
    double b = t.beat.load(std::memory_order_relaxed);
    if (beat) *beat = b;
    if (toNext) {
      double spb = sh->sampleRate.load(std::memory_order_relaxed) * 60.0 / std::max(1.0, t.tempo.load(std::memory_order_relaxed));
      *toNext = (NSInteger)std::lround((std::ceil(b) - b) * spb);
    }
    if (barBeat) *barBeat = t.barBeat.load(std::memory_order_relaxed);
    return YES;
  };
  unit.transportStateBlock = ^BOOL(AUHostTransportStateFlags* f, double* pos, double* cs, double* ce) {
    auto& t = sh->transport;
    if (f) *f = (t.playing.load(std::memory_order_relaxed) ? AUHostTransportStateMoving : 0) |
                (t.recording.load(std::memory_order_relaxed) ? AUHostTransportStateRecording : 0) |
                (t.cycling.load(std::memory_order_relaxed) ? AUHostTransportStateCycling : 0) |
                (t.changed.load(std::memory_order_relaxed) ? AUHostTransportStateChanged : 0);
    if (pos) *pos = t.samplePos.load(std::memory_order_relaxed);
    if (cs) *cs = t.cycleStart.load(std::memory_order_relaxed);
    if (ce) *ce = t.cycleEnd.load(std::memory_order_relaxed);
    return YES;
  };
  unit.MIDIOutputEventBlock = ^OSStatus(AUEventSampleTime t, uint8_t, NSInteger n, const uint8_t* b) {
    if (n < 1 || n > 3) return noErr;  // no SysEx in version 1
    MidiOut m{(int64_t)t, (uint8_t)n, {b[0], n > 1 ? b[1] : uint8_t(0), n > 2 ? b[2] : uint8_t(0)}};
    sh->midi.push(m);
    return noErr;
  };
}

// macOS has no public call for this. If a later version changes it, pid stays 0 and a hung AU3 waits for the user.
static Engine::Process findProcess(AUAudioUnit* unit) {
  auto object = [](id o, const char* name) -> id {
    Ivar v = o ? class_getInstanceVariable(object_getClass(o), name) : nullptr;
    const char* t = v ? ivar_getTypeEncoding(v) : nullptr;
    return t && t[0] == '@' ? object_getIvar(o, v) : nil;
  };
  id c = object(unit, "_xpcConnection") ?: object(object(unit, "_strongInstance"), "_xpcConnection");
  Engine::Process p;
  if (![c isKindOfClass:NSXPCConnection.class]) return p;
  p.pid = [(NSXPCConnection*)c processIdentifier];
  char path[PROC_PIDPATHINFO_MAXSIZE] = "";
  if (p.pid > 1 && proc_pidpath(p.pid, path, sizeof path) > 0 && strstr(path, ".appex/")) p.path = path; else p.pid = 0;
  return p;
}

void Engine::end(const Process& p) {
  char path[PROC_PIDPATHINFO_MAXSIZE] = "";
  if (p.pid <= 1 || p.pid == getpid() || proc_pidpath(p.pid, path, sizeof path) <= 0 || p.path != path) return;  // already gone
  kill(p.pid, SIGKILL);
}

void Engine::load(Callbacks c) {
  cb = std::move(c);
  std::weak_ptr<Engine> weak = shared_from_this();
  // Must stay asynchronous: macOS completes this on the main run loop, so waiting here would deadlock.
  [AUAudioUnit instantiateWithComponentDescription:entry.desc.acd()
                                           options:kAudioComponentInstantiation_LoadOutOfProcess
                                 completionHandler:^(AUAudioUnit* unit, NSError* err) {
    dispatch_async(dispatch_get_main_queue(), ^{
      auto self = weak.lock();
      if (!self || self->closed) return;
      if (!unit) {
        if (self->cb.loaded) self->cb.loaded(err.localizedDescription ?: @"Unknown error");
        return;
      }
      self->au = unit;
      self->process = findProcess(unit);
      auto sh = self->shared;
      const Desc desc = self->entry.desc;
      dispatch_async(self->q, ^{
      connectHost(unit, sh);
      auto l = std::make_shared<Layout>(readLayout(unit, desc));
      dispatch_async(dispatch_get_main_queue(), ^{
        auto me = weak.lock();
        if (!me || me->closed) return;
        me->adopt(*l);
        if (me->cb.loaded) me->cb.loaded(nil);
      });
      });
    });
  }];
}

static std::string utf8(NSString* s) { return s ? std::string(s.UTF8String ?: "") : std::string(); }

Engine::Info Engine::readInfo(AUAudioUnit* au) {
  Info i;
  i.presets = au.factoryPresets ?: @[];
  if (au.supportsUserPresets) i.presets = [i.presets arrayByAddingObjectsFromArray:au.userPresets ?: @[]];
  i.current = au.currentPreset;
  i.latency = au.latency;
  i.tail = au.tailTime;
  return i;
}

void Engine::adopt(Layout l) {
  l.meta.uiW = meta.uiW; l.meta.uiH = meta.uiH;
  meta = std::move(l.meta);
  params = l.params;
  tree = l.tree;
  info = l.info;
  saveMeta(entry.desc, entry.version, meta);
  observe();
}

Engine::Layout Engine::readLayout(AUAudioUnit* au, const Desc& desc) {
  Meta m;
  m.known = true;
  auto buses = [](AUAudioUnitBusArray* a, std::vector<BusMeta>& v) {
    for (NSUInteger i = 0; i < a.count; ++i) v.push_back({utf8(a[i].name), (uint32_t)a[i].format.channelCount});
  };
  if (!desc.isInstrument()) buses(au.inputBusses, m.ins);
  buses(au.outputBusses, m.outs);
  AUParameterTree* tree = au.parameterTree;

  NSMutableArray* live = [NSMutableArray array];
  std::unordered_set<uint32_t> used;
  for (AUParameter* p in tree.allParameters) {
    ParamMeta x;
    x.address = p.address;
    uint64_t h = p.address;
    if (h >= 0x40000000ull) { h ^= h >> 33; h *= 0xff51afd7ed558ccdull; h ^= h >> 33; h &= 0x3fffffff; }
    while (!used.insert((uint32_t)h).second) h = (h + 1) & 0x3fffffff;
    x.id = (uint32_t)h;
    x.name = utf8(p.displayName);
    x.unit = utf8(p.unitName);
    x.min = p.minValue; x.max = p.maxValue; x.def = p.value;
    x.writable = (p.flags & kAudioUnitParameterFlag_IsWritable) != 0;
    if (p.unit == kAudioUnitParameterUnit_Boolean) x.steps = 1;
    else if (p.unit == kAudioUnitParameterUnit_Indexed) x.steps = (int)std::lround(p.maxValue - p.minValue);
    if (p.valueStrings.count && x.steps > 0) for (NSString* s in p.valueStrings) x.values.push_back(utf8(s));
    if (!(x.max > x.min)) x.max = x.min + 1;
    m.params.push_back(std::move(x));
    [live addObject:p];
  }
  return {std::move(m), live, tree, readInfo(au)};
}

void Engine::observe() {
  std::weak_ptr<Engine> weak = shared_from_this();
  AU3BridgeObserver* o = [AU3BridgeObserver new];
  o.fire = ^(NSString* what) {
    auto self = weak.lock();
    if (!self || self->closed) return;
    if ([what isEqualToString:@"invalidated"]) {
      if (!self->dead.exchange(true) && self->cb.died) self->cb.died();
    } else if ([what isEqualToString:@"latency"]) self->refreshInfo();
    else if ([what isEqualToString:@"currentPreset"]) { self->refreshInfo(); if (self->cb.valuesChanged) self->cb.valuesChanged(); }
    else if ([what isEqualToString:@"parameterTree"]) {
      AUAudioUnit* unit = self->au;
      const Desc desc = self->entry.desc;
      dispatch_async(self->q, ^{
        auto l = std::make_shared<Layout>(readLayout(unit, desc));
        dispatch_async(dispatch_get_main_queue(), ^{
          auto me = weak.lock();
          if (!me || me->closed) return;
          me->unobserve();
          me->adopt(*l);
          if (me->cb.layoutChanged) me->cb.layoutChanged();
        });
      });
    } else if (self->cb.valuesChanged) self->cb.valuesChanged();
  };
  observer = o;
  for (NSString* k in kKeys) [au addObserver:o forKeyPath:k options:0 context:nil];
  [NSNotificationCenter.defaultCenter addObserver:o selector:@selector(invalidated:)
      name:(__bridge NSString*)kAudioComponentInstanceInvalidationNotification object:au];

  NSMutableDictionary* index = [NSMutableDictionary dictionary];
  for (size_t i = 0; i < meta.params.size(); ++i) index[@(meta.params[i].address)] = @(i);
  token = [tree tokenByAddingParameterAutomationObserver:^(NSInteger n, const AUParameterAutomationEvent* ev) {
    std::vector<AUParameterAutomationEvent> copy(ev, ev + n);
    dispatch_async(dispatch_get_main_queue(), ^{
      auto self = weak.lock();
      if (!self || self->closed || !self->cb.param) return;
      for (auto& e : copy) {
        NSNumber* i = index[@(e.address)];
        if (!i) continue;
        self->cb.param(i.intValue, e.value, e.eventType == AUParameterAutomationEventTypeTouch ? ParamEvent::Touch
                     : e.eventType == AUParameterAutomationEventTypeRelease ? ParamEvent::Release : ParamEvent::Value);
      }
    });
  }];
}

void Engine::unobserve() {
  if (!observer) return;
  for (NSString* k in kKeys) @try { [au removeObserver:observer forKeyPath:k]; } @catch (NSException*) {}
  [NSNotificationCenter.defaultCenter removeObserver:observer];
  if (token) { [tree removeParameterObserver:token]; token = nullptr; }
  ((AU3BridgeObserver*)observer).fire = nil;
  observer = nil;
}

static void release(AUAudioUnit* unit, const std::shared_ptr<bool>& allocated) {  // on q
  if (*allocated) @try { [unit deallocateRenderResources]; } @catch (NSException*) {}
  *allocated = false;
}

std::shared_ptr<Engine::Prepared> Engine::prepare(double rate, uint32_t maxFrames, bool offline, std::vector<bool> inOn, std::vector<bool> outOn,
                                                  double timeout, std::function<void(std::shared_ptr<Prepared>)> late) {
  auto r = std::make_shared<Prepared>();
  if (!au || dead) return r;
  AUAudioUnit* unit = au;
  r->unit = unit;
  auto alloc = allocated;
  auto sh = shared;
  const bool inputs = !entry.desc.isInstrument();
  shared->sampleRate = rate;
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  std::weak_ptr<Engine> weak = shared_from_this();
  dispatch_async(q, ^{
    release(unit, alloc);
    connectHost(unit, sh);
    auto setup = [&](AUAudioUnitBusArray* a, const std::vector<bool>& on, std::vector<uint32_t>& ch) {
      for (NSUInteger i = 0; i < a.count; ++i) {
        AUAudioUnitBus* b = a[i];
        AVAudioFormat* f = b.format.channelCount > 2
            ? [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatFloat32 sampleRate:rate interleaved:NO channelLayout:b.format.channelLayout]
            : [[AVAudioFormat alloc] initStandardFormatWithSampleRate:rate channels:std::max<uint32_t>(1, b.format.channelCount)];
        NSError* fe = nil;
        if (f && ![b.format isEqual:f] && ![b setFormat:f error:&fe]) NSLog(@"AU3 Bridge: bus %lu format refused: %@", (unsigned long)i, fe);
        b.enabled = i == 0 || (i < on.size() && on[i]);
        ch.push_back(std::clamp<uint32_t>(b.format.channelCount, 1, 8));
      }
    };
    if (inputs) setup(unit.inputBusses, inOn, r->inCh);
    setup(unit.outputBusses, outOn, r->outCh);
    unit.maximumFramesToRender = maxFrames;
    unit.renderingOffline = offline;
    NSError* ae = nil;
    if ([unit allocateRenderResourcesAndReturnError:&ae]) {
      *alloc = true;
      r->render = unit.renderBlock;
      r->midi = unit.scheduleMIDIEventBlock;
      r->param = unit.scheduleParameterBlock;
      r->latency = unit.latency;
      r->ok = r->render != nil;
    } else NSLog(@"AU3 Bridge: an AU3 could not start: %@", ae);
    dispatch_semaphore_signal(sem);
    dispatch_async(dispatch_get_main_queue(), ^{ if (auto s = weak.lock(); s && !s->closed && !r->used) late(r); });
  });
  if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)))) return nullptr;
  return r;
}

void Engine::unprepare() {
  if (!au) return;
  AUAudioUnit* unit = au;
  auto alloc = allocated;
  const bool gone = dead;
  dispatch_async(q, ^{ if (gone) *alloc = false; release(unit, alloc); });
}

static NSDictionary* readState(AUAudioUnit* unit) {
  @try { return unit.fullStateForDocument ?: unit.fullState; } @catch (NSException*) { return nil; }
}

NSDictionary* Engine::state(double timeout) {
  if (!au || dead) return nil;
  AUAudioUnit* unit = au;
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  NSMutableArray* box = [NSMutableArray array];
  dispatch_async(q, ^{
    NSDictionary* d = readState(unit);
    @synchronized(box) { if (d) [box addObject:d]; }
    dispatch_semaphore_signal(sem);
  });
  if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)))) return nil;
  @synchronized(box) { return box.firstObject; }
}

void Engine::stateAsync(std::function<void(NSDictionary*)> done) {
  if (!au || dead) return;
  AUAudioUnit* unit = au;
  std::weak_ptr<Engine> weak = shared_from_this();
  dispatch_async(q, ^{
    NSDictionary* d = readState(unit);
    dispatch_async(dispatch_get_main_queue(), ^{ if (auto s = weak.lock(); s && !s->closed) done(d); });
  });
}

void Engine::setState(NSDictionary* d) {
  if (!au || dead || !d) return;
  AUAudioUnit* unit = au;
  dispatch_async(q, ^{
    @try { unit.fullStateForDocument = d; }
    @catch (NSException* x) { NSLog(@"AU3 Bridge: an AU3 refused its saved state: %@", x); }
  });
  refreshInfo();
}

void Engine::setPreset(AUAudioUnitPreset* p) {
  if (!au || dead || !p) return;
  AUAudioUnit* unit = au;
  info.current = p;
  dispatch_async(q, ^{ @try { unit.currentPreset = p; } @catch (NSException*) {} });
  refreshInfo();
}

void Engine::setParam(int i, double v) {
  if (!au || dead || i >= (int)params.count) return;
  AUParameter* p = params[i];
  dispatch_async(q, ^{ p.value = (AUValue)v; });
}

void Engine::readValues(std::function<void(const std::vector<float>&)> done) {
  if (!au || dead) return;
  NSArray<AUParameter*>* ps = params;
  std::weak_ptr<Engine> weak = shared_from_this();
  dispatch_async(q, ^{
    auto v = std::make_shared<std::vector<float>>();
    for (AUParameter* p in ps) v->push_back(p.value);
    dispatch_async(dispatch_get_main_queue(), ^{ if (auto s = weak.lock(); s && !s->closed && s->params == ps) done(*v); });
  });
}

void Engine::refreshInfo() {
  if (!au || dead) return;
  AUAudioUnit* unit = au;
  std::weak_ptr<Engine> weak = shared_from_this();
  const int seq = ++infoSeq;
  dispatch_async(q, ^{
    auto i = std::make_shared<Info>(readInfo(unit));
    dispatch_async(dispatch_get_main_queue(), ^{
      auto s = weak.lock();
      if (!s || s->closed || seq != s->infoSeq) return;
      s->info = *i;
      if (s->cb.infoChanged) s->cb.infoChanged();
    });
  });
}

void Engine::requestView(std::function<void(AUViewController*)> done) {
  if (view || !au || dead) { done(view); return; }
  std::weak_ptr<Engine> weak = shared_from_this();
  [au requestViewControllerWithCompletionHandler:^(AUViewControllerBase* vc) {
    dispatch_async(dispatch_get_main_queue(), ^{
      auto self = weak.lock();
      if (!self || self->closed) return;
      self->view = (AUViewController*)vc;
      done(self->view);
    });
  }];
}

void Engine::close() {
  if (closed) return;
  closed = true;
  unobserve();
  unprepare();
  cb = {};
  [view.view removeFromSuperview];
  view = nil;
  params = nil;
  tree = nil;
  AUAudioUnit* unit = au;
  au = nil;
  // The last reference is dropped on the main thread, after any work still queued. Apple's dealloc waits for the AU3's
  // answer, so ask for one here first: a hung AU3 then only holds up this queue, until it answers or is gone.
  if (unit) dispatch_async(q, ^{ readState(unit); dispatch_async(dispatch_get_main_queue(), ^{ (void)unit.class; }); });
}

} // namespace au3
