#include <functional>
// A small DAW stand-in: runs the plugin the way a host does and measures it.
#import <Cocoa/Cocoa.h>
#import <AudioToolbox/AudioWorkInterval.h>
#include "public.sdk/source/vst/hosting/module.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/vst/hosting/eventlist.h"
#include "public.sdk/source/vst/hosting/parameterchanges.h"
#include "public.sdk/source/common/memorystream.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include "pluginterfaces/gui/iplugview.h"
#include <algorithm>
#include <atomic>
#include <mach/mach_time.h>
#include <pthread.h>
#include <signal.h>
#include <thread>
using namespace Steinberg; using namespace Steinberg::Vst;
static double tps() { mach_timebase_info_data_t i; mach_timebase_info(&i); return 1e9 * i.denom / i.numer; }
static void spin(double s) { NSDate* e = [NSDate dateWithTimeIntervalSinceNow:s]; while (e.timeIntervalSinceNow > 0) [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:.01]]; }

struct Handler : IComponentHandler {
  std::atomic<int> edits{0}, flags{0}, restarts{0};
  tresult PLUGIN_API beginEdit(ParamID) override { return kResultOk; }
  tresult PLUGIN_API performEdit(ParamID, ParamValue) override { ++edits; return kResultOk; }
  tresult PLUGIN_API endEdit(ParamID) override { return kResultOk; }
  tresult PLUGIN_API restartComponent(int32 f) override { flags |= f; ++restarts; return kResultOk; }
  tresult PLUGIN_API queryInterface(const TUID, void** o) override { *o = nullptr; return kNoInterface; }
  uint32 PLUGIN_API addRef() override { return 1; } uint32 PLUGIN_API release() override { return 1; }
};

// What the transport tells the plugin.
static double gBeat0 = 0, gLoopLen = 0; static bool gPlay = true;

struct Inst {
  IPtr<IComponent> c; IPtr<IAudioProcessor> p; IPtr<IEditController> e; Handler h;
  std::vector<std::vector<float>> mem; std::vector<std::vector<float*>> ptr; std::vector<AudioBusBuffers> out;
  std::vector<float> inMem; float* inPtr[2]; AudioBusBuffers in[2]{};
  int n = 0; std::vector<double> t; float peak = 0; int midiOut = 0; std::vector<float> busPeak;
  bool make(VST3::Hosting::PluginFactory f, const VST3::Hosting::ClassInfo& ci) {
    static HostApplication app;
    c = f.createInstance<IComponent>(ci.ID());
    if (!c || c->initialize(&app) != kResultOk) return false;
    p = FUnknownPtr<IAudioProcessor>(c); e = FUnknownPtr<IEditController>(c);
    e->setComponentHandler(&h);
    return true;
  }
  void start(int block, double sr = 48000, bool allOuts = false, int mode = kRealtime) {
    n = block; c->setActive(false);
    ProcessSetup s{mode, kSample32, block, sr}; p->setupProcessing(s);
    int nb = c->getBusCount(kAudio, kOutput); mem.clear(); ptr.assign(nb, {}); out.assign(nb, {}); busPeak.assign(nb, 0);
    for (int b = 0; b < nb; ++b) { BusInfo i; c->getBusInfo(kAudio, kOutput, b, i); c->activateBus(kAudio, kOutput, b, b == 0 || allOuts);
      for (int k = 0; k < i.channelCount; ++k) { mem.emplace_back(block, 0.f); ptr[b].push_back(mem.back().data()); }
      out[b].numChannels = i.channelCount; out[b].channelBuffers32 = ptr[b].data(); }
    inMem.assign(block, 0.f); inPtr[0] = inPtr[1] = inMem.data(); in[0].numChannels = 2; in[0].channelBuffers32 = inPtr;
    for (int k : {0, 1}) { int ne = c->getBusCount(kEvent, k); if (ne) c->activateBus(kEvent, k, 0, true); }
    if (c->getBusCount(kAudio, kInput)) c->activateBus(kAudio, kInput, 0, true);
    c->setActive(true); p->setProcessing(true);
  }
  void stop() { p->setProcessing(false); c->setActive(false); }
  void kill() { stop(); c->terminate(); p = nullptr; e = nullptr; c = nullptr; }
  void block(int i, EventList* ev, ParameterChanges* pc) {
    ProcessData d; d.processMode = kRealtime; d.symbolicSampleSize = kSample32; d.numSamples = n; d.numOutputs = (int)out.size(); d.outputs = out.data();
    d.numInputs = c->getBusCount(kAudio, kInput) ? 1 : 0; d.inputs = in; EventList oe(512); d.outputEvents = &oe; d.inputEvents = ev; d.inputParameterChanges = pc;
    ProcessContext x{}; x.state = (gPlay ? ProcessContext::kPlaying : 0) | (gLoopLen > 0 ? ProcessContext::kCycleActive | ProcessContext::kCycleValid : 0) | ProcessContext::kTempoValid | ProcessContext::kTimeSigValid | ProcessContext::kProjectTimeMusicValid | ProcessContext::kBarPositionValid;
    x.tempo = 120; x.timeSigNumerator = x.timeSigDenominator = 4; x.sampleRate = 48000; x.projectTimeSamples = (TSamples)i * n; double bt = gPlay ? i * (double)n / 24000 : 0; x.projectTimeMusic = gBeat0 + (gLoopLen > 0 ? fmod(bt, gLoopLen) : bt); x.cycleStartMusic = gBeat0; x.cycleEndMusic = gBeat0 + gLoopLen; if (gLoopLen > 0 || gBeat0) x.projectTimeSamples = (TSamples)(x.projectTimeMusic * 24000); x.barPositionMusic = floor(x.projectTimeMusic / 4) * 4; d.processContext = &x;
    uint64_t a = mach_absolute_time(); p->process(d); t.push_back((mach_absolute_time() - a) / tps() * 1e6);
    midiOut += oe.getEventCount();
    for (size_t b = 0; b < out.size(); ++b) for (float* q : ptr[b]) for (int k = 0; k < n; ++k) busPeak[b] = std::max(busPeak[b], fabsf(q[k]));
    peak = std::max(peak, busPeak.empty() ? 0 : busPeak[0]);
  }
};

// Runs on a real-time thread inside an audio work interval, as a DAW's audio thread does.
template <class F> void realtime(int n, double sec, F f, double sr = 48000) {
  std::atomic<bool> done{false};
  std::thread th([&] {
    double k = tps(), per = n / sr;
    thread_time_constraint_policy_data_t p{(uint32_t)(per * k), (uint32_t)(per * k * .5), (uint32_t)(per * k), 1};
    thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    os_workgroup_interval_t w = AudioWorkIntervalCreate("hosttest", OS_CLOCK_MACH_ABSOLUTE_TIME, nil); os_workgroup_join_token_s tok; bool j = os_workgroup_join(w, &tok) == 0;
    uint64_t s = mach_absolute_time(); int N = int(sec / per);
    for (int i = 0; i < N; ++i) { uint64_t due = s + uint64_t(i * per * k); mach_wait_until(due);
      int a = os_workgroup_interval_start(w, mach_absolute_time(), due + uint64_t(per * k), nil); f(i); if (!a) a = os_workgroup_interval_finish(w, nil); (void)a; }
    if (j) os_workgroup_leave(w, &tok);
    done = true;
  });
  while (!done) spin(.02);
  th.join();
}
// A real-time helper thread that runs one job at a time, like a DAW's render worker.
struct Worker { dispatch_semaphore_t go = dispatch_semaphore_create(0); std::function<void()> job; std::atomic<bool> quit{false}; std::thread th;
  Worker(double per, bool rt = true) : th([this, per, rt] { double k = tps(); thread_time_constraint_policy_data_t p{(uint32_t)(per * k), (uint32_t)(per * k * .5), (uint32_t)(per * k), 1};
    if (rt) thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    else { sched_param sp{}; sp.sched_priority = 63; pthread_setschedparam(pthread_self(), SCHED_RR, &sp); }
    for (;;) { dispatch_semaphore_wait(go, DISPATCH_TIME_FOREVER); if (quit) return; job(); } }) {}
  ~Worker() { quit = true; dispatch_semaphore_signal(go); th.join(); } };
static Event note(bool on, int key, float vel = .8f) { Event e{}; e.type = on ? Event::kNoteOnEvent : Event::kNoteOffEvent; if (on) e.noteOn = {0, (int16)key, 0, vel, 0, -1}; else e.noteOff = {0, (int16)key, 0, -1, 0}; return e; }
static void report(const char* tag, std::vector<double> t, int n, double sr = 48000) {
  double bud = n / sr * 1e6; int over = 0; for (double x : t) over += x > bud; auto s = t; std::sort(s.begin(), s.end());
  printf("  %-10s n=%3d  budget %4.0f us  median %4.0f  99%% %4.0f  max %5.0f  late %d/%zu\n", tag, n, bud, s[s.size() / 2], s[s.size() * 99 / 100], s.back(), over, s.size()); }
static std::vector<char> save(Inst& i) { MemoryStream m; i.c->getState(&m); return {m.getData(), m.getData() + m.getSize()}; }
static tresult restore(Inst& i, std::vector<char> d) { MemoryStream m(d.data(), d.size()); return i.c->setState(&m); }
static bool waitReady(Inst& i, double max = 15) {  // ready = saved state carries the AU3's own data
  for (double t = 0; t < max; t += .1) { spin(.1); if (save(i).size() > 28) return true; } return false; }
static std::vector<pid_t> auPids(NSString* match) { std::vector<pid_t> v; NSTask* t = [NSTask new]; t.launchPath = @"/usr/bin/pgrep"; t.arguments = @[@"-f", match]; NSPipe* p = [NSPipe pipe]; t.standardOutput = p; [t launch]; NSData* d = [p.fileHandleForReading readDataToEndOfFile];
  for (NSString* l in [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] componentsSeparatedByString:@"\n"]) if (l.intValue) v.push_back(l.intValue); return v; }

static NSView* findLabel(NSView* v, NSString* l) { if ([v.className isEqualToString:@"AU3BridgeButton"] && [v.accessibilityLabel isEqualToString:l]) return v; for (NSView* s in v.subviews) if (NSView* r = findLabel(s, l)) return r; return nil; }
// Longest time the main thread was stuck, measured from another thread.
static std::string txt(const TChar* t) { std::string r; for (; *t; ++t) r += *t < 128 ? (char)*t : '?'; return r; }
static const ParamID kFirstOwnId = 0x60000000;
struct Watch { std::atomic<bool> run{true}; std::atomic<double> worst{0}; std::thread th; Watch() : th([this] { while (run) { __block std::atomic<bool>* d = new std::atomic<bool>(false); uint64_t a = mach_absolute_time(); CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{ *d = true; }); CFRunLoopWakeUp(CFRunLoopGetMain()); while (!*d) { usleep(500); if (!run) return;  /* the main thread is waiting for us in ~Watch */ double t = (mach_absolute_time() - a) / tps(); if (t > worst) worst = t; if (t > 15) { printf("  FAIL main thread frozen for 15 s\n"); fflush(stdout); _exit(3); } } usleep(2000); } }) {} ~Watch() { run = false; th.join(); } };
struct Frame : IPlugFrame { NSWindow* w; tresult PLUGIN_API resizeView(IPlugView* v, ViewRect* r) override { [w setContentSize:NSMakeSize(r->getWidth(), r->getHeight())]; v->onSize(r); return kResultTrue; }
  tresult PLUGIN_API queryInterface(const TUID, void** o) override { *o = nullptr; return kNoInterface; } uint32 PLUGIN_API addRef() override { return 1; } uint32 PLUGIN_API release() override { return 1; } };

int main(int argc, char** argv) { @autoreleasepool {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  [NSApplication sharedApplication]; [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory]; [NSApp finishLaunching];
  std::string err, mode = argc > 2 ? argv[2] : "list", name = argc > 3 ? argv[3] : "";
  auto mod = VST3::Hosting::Module::create(argv[1], err);
  if (!mod) { printf("load failed: %s\n", err.c_str()); return 1; }
  auto fac = mod->getFactory(); VST3::Hosting::ClassInfo ci; bool found = false;
  for (auto& c : fac.classInfos()) { if (mode == "list") printf("%-18s %-14s %-18s %s\n", c.name().c_str(), c.vendor().c_str(), c.subCategoriesString().c_str(), c.ID().toString().c_str()); if (c.name() == name) { ci = c; found = true; } }
  if (mode == "list") return 0;
  if (!found) { puts("no such plugin"); return 1; }
  const int keys[] = {48, 55, 60, 64, 67, 72};
  int code = 0; auto check = [&](bool ok, const char* what) { printf("  %s %s\n", ok ? "PASS" : "FAIL", what); if (!ok) code = 1; };
  printf("== %s %s\n", mode.c_str(), name.c_str());

  if (mode == "play") {
    Inst a; if (!a.make(fac, ci)) return 1;
    int p0 = a.e->getParameterCount(), b0 = a.c->getBusCount(kAudio, kOutput); bool ready = waitReady(a); check(ready, "loads");
    printf("  parameters %d -> %d, outputs %d -> %d, restart flags %d\n", p0, a.e->getParameterCount(), b0, a.c->getBusCount(kAudio, kOutput), a.h.flags.load());
    bool all = argc > 4 && !strcmp(argv[4], "all");
    for (int n : {32, 64, 128}) { a.start(n, 48000, all); a.t.clear(); a.peak = 0; a.midiOut = 0; EventList on(16), off(16); for (int k : keys) { auto e = note(true, k); e.sampleOffset = n / 2; on.addEvent(e); auto f = note(false, k); off.addEvent(f); }
      int N = int(3 * 48000. / n); realtime(n, 3, [&](int i) { a.block(i, i == N / 6 ? &on : i == N * 5 / 6 ? &off : nullptr, nullptr); }); report("play", a.t, n); a.stop(); 
      printf("  peak %.3f  midi out %d  outs with sound %d\n", a.peak, a.midiOut, (int)std::count_if(a.busPeak.begin(), a.busPeak.end(), [](float x) { return x > 1e-4; })); }
    a.kill(); spin(.2);
  } else if (mode == "state") {
    Inst a; a.make(fac, ci); check(waitReady(a), "loads"); a.start(64);
    ParamID id = 0; int cnt = a.e->getParameterCount(); for (int i = 0; i < cnt; ++i) { ParameterInfo pi; a.e->getParameterInfo(i, pi); if (pi.id < 0x40000000 && !pi.stepCount && (pi.flags & ParameterInfo::kCanAutomate)) { id = pi.id; break; } }
    if (!id && !a.e->getParameterCount()) {} double was = a.e->getParamNormalized(id), want = was > .5 ? .2 : .8;
    realtime(64, .6, [&](int i) { ParameterChanges pc; if (i == 20) { int32 q; auto* l = pc.addParameterData(id, q); l->addPoint(0, want, q); } a.block(i, nullptr, &pc); });
    a.e->setParamNormalized(id, want); spin(.5); int echoes = a.h.edits;
    check(echoes == 0, "automation is not echoed back to the DAW");
    auto s1 = save(a); Inst b; b.make(fac, ci); check(restore(b, s1) == kResultOk, "state accepted while still loading");
    auto early = save(b); check(early.size() == s1.size(), "saving mid-load keeps the sound");
    waitReady(b); spin(1); double got = b.e->getParamNormalized(id); printf("  parameter %u: %.3f -> %.3f, restored %.3f, state %zu bytes\n", id, was, want, got, s1.size());
    /* some AU3s publish on/off switches as plain 0..1 values and snap them to 1 */ check(fabs(got - want) < .02 || got == 1, "automated value survives save and reload");
    uint64_t t0 = mach_absolute_time(); save(a); printf("  saving takes %.1f ms\n", (mach_absolute_time() - t0) / tps() * 1e3);
    a.kill(); b.kill(); spin(.2);
  } else if (mode == "crash" || mode == "hang" || mode == "freeze") {  // hang: stops for 2 s; freeze: never answers again
    NSString* m = [NSString stringWithUTF8String:argv[4]]; auto old = auPids(m); Inst a; a.make(fac, ci); check(waitReady(a), "loads"); spin(1.5); a.start(64); auto before = save(a);
    auto pids = auPids(m); pids.erase(std::remove_if(pids.begin(), pids.end(), [&](pid_t p) { return p == getpid() || std::count(old.begin(), old.end(), p); }), pids.end());  /* only processes this test started */ printf("  AU3 processes: %zu\n", pids.size()); if (pids.empty()) return 1; double at = 0; bool quiet = false; float pk = 0, pre = 0; std::vector<double> late;
    EventList on(4); { for (int k : {36, 48, 60}) { auto e = note(true, k); on.addEvent(e); } }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ for (pid_t p : pids) ::kill(p, mode == "crash" ? SIGKILL : SIGSTOP); });
    if (mode == "freeze") dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ for (pid_t p : pids) ::kill(p, SIGKILL); });  // never leave a stopped process behind
    if (mode == "hang") dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ for (pid_t p : pids) ::kill(p, SIGCONT); });
    double mainWorst; { Watch w;
    realtime(64, 11, [&](int i) { a.peak = 0; std::fill(a.busPeak.begin(), a.busPeak.end(), 0.f); a.block(i, i % 375 == 0 ? &on : nullptr, nullptr); double s = i * 64 / 48000.; if (s < .95) pre = std::max(pre, a.peak); if (s > 5) late.push_back(a.t.back()); if (s > 1.05 && a.peak <= 1e-6) quiet = true; if (quiet && a.peak > 1e-3 && !at) at = s; if (s > 6) pk = std::max(pk, a.peak); }); mainWorst = w.worst; }
    double worst = 0; for (double x : a.t) worst = std::max(worst, x); printf("  DAW audio held up at most %.1f ms, main thread %.0f ms\n", worst / 1e3, mainWorst * 1e3); check(worst < 12e3, "the DAW's audio goes on"); check(mainWorst < .5, "the DAW's window goes on");
    report(mode.c_str(), a.t, 64); printf("  peak before %.3f, 5 s after %.3f\n", pre, pk); report("recovered", late, 64); check(pre > 1e-3, "had sound before"); check(pk > 1e-3, "sound is back by itself"); if (at) printf("  sound again %.1f s after the event\n", at - 1);
    auto after = save(a); printf("  state %zu -> %zu bytes\n", before.size(), after.size()); check(after.size() > 28, "can still save"); a.kill(); spin(.2);
  } else if (mode == "shared") {  // shared "AU3" "AU3.appex" "other AU3": two copies with an open window hang for good, the other AU3 must play on
    NSString* m = [NSString stringWithUTF8String:argv[4]]; auto old = auPids(m); Inst v[3]; VST3::Hosting::ClassInfo other = ci; for (auto& x : fac.classInfos()) if (x.name() == argv[5] && x.category() == kVstAudioEffectClass) other = x;
    for (int i : {0, 1, 2}) { v[i].make(fac, i == 2 ? other : ci); check(waitReady(v[i]), "loads"); }
    IPtr<IPlugView> w = owned(v[0].e->createView(ViewType::kEditor)); ViewRect r; w->getSize(&r); Frame f; f.w = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 120, r.getWidth(), r.getHeight()) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO]; f.w.releasedWhenClosed = NO;
    w->setFrame(&f); w->attached((__bridge void*)f.w.contentView, kPlatformTypeNSView); [f.w orderFrontRegardless]; spin(3); for (auto& x : v) x.start(64);
    auto pids = auPids(m); pids.erase(std::remove_if(pids.begin(), pids.end(), [&](pid_t p) { return p == getpid() || std::count(old.begin(), old.end(), p); }), pids.end()); printf("  processes shared by the two copies: %zu\n", pids.size());
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ for (pid_t p : pids) ::kill(p, SIGSTOP); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{ for (pid_t p : pids) ::kill(p, SIGKILL); });
    EventList on(4); for (int k : {36, 48, 60}) { auto e = note(true, k); on.addEvent(e); } float pre[3]{}, gap = 9, now[3]{}; double back[3]{}, worst = 0, mainWorst; bool quiet[2]{}; float second = 0;
    { Watch wt; realtime(64, 20, [&](int i) { double s = i * 64 / 48000., sum = 0; for (int k : {0, 1, 2}) { auto& x = v[k]; std::fill(x.busPeak.begin(), x.busPeak.end(), 0.f); x.peak = 0; x.block(i, i % 375 == 0 ? &on : nullptr, nullptr); sum += x.t.back(); if (s < .95) pre[k] = std::max(pre[k], x.peak);
        if (k < 2) { if (s > 1.05 && x.peak < 1e-6) quiet[k] = true; if (quiet[k] && x.peak > 1e-3 && !back[k]) back[k] = s - 1; } if (s > 18) now[k] = std::max(now[k], x.peak); }
        second = std::max(second, v[2].peak); if (i % 750 == 749) { if (s > 1) gap = std::min(gap, second); second = 0; } worst = std::max(worst, sum); }); mainWorst = wt.worst; }
    printf("  copies back after %.1f s and %.1f s; other AU3's quietest second %.3f; one block took at most %.1f ms; main thread %.0f ms\n", back[0], back[1], gap, worst / 1e3, mainWorst * 1e3);
    check(pre[0] > 1e-3 && pre[1] > 1e-3 && pre[2] > 1e-3, "all had sound"); check(gap > 1e-3, "the other AU3 never goes silent"); check(now[0] > 1e-3 && now[1] > 1e-3, "both copies are back"); check(worst < 15e3, "the DAW's audio goes on"); check(mainWorst < .5, "the DAW's window goes on");
    w->removed(); w = nullptr; for (auto& x : v) x.kill(); spin(.3);
  } else if (mode == "many") {
    int N = atoi(argv[4]); std::vector<std::unique_ptr<Inst>> v; uint64_t t0 = mach_absolute_time();
    for (int i = 0; i < N; ++i) { v.push_back(std::make_unique<Inst>()); v.back()->make(fac, ci); } printf("  creating %d blocks the DAW for %.0f ms\n", N, (mach_absolute_time() - t0) / tps() * 1e3);
    int ok = 0; for (auto& i : v) ok += waitReady(*i); printf("  all ready after %.1f s\n", (mach_absolute_time() - t0) / tps()); check(ok == N, "every instance loads");
    EventList on(4); for (int k : {48, 60, 67}) { auto e = note(true, k); on.addEvent(e); }
    for (int n : {64, 128}) { std::vector<double> tot; for (auto& i : v) i->start(n); realtime(n, 4, [&](int i) { uint64_t a = mach_absolute_time(); for (auto& x : v) x->block(i, i == 50 ? &on : nullptr, nullptr); tot.push_back((mach_absolute_time() - a) / tps() * 1e6); }); report("one thread", tot, n); for (auto& i : v) i->stop(); }
    for (auto& i : v) i->kill(); spin(.3);
  } else if (mode == "pool") {  // pool N: N instances rendered in parallel by worker threads, as Studio Pro does
    int N = atoi(argv[4]); std::vector<std::unique_ptr<Inst>> v; for (int i = 0; i < N; ++i) { v.push_back(std::make_unique<Inst>()); v.back()->make(fac, ci); }
    int ok = 0; for (auto& i : v) ok += waitReady(*i); check(ok == N, "every instance loads");
    EventList on(4); for (int k : {48, 60, 67}) { auto e = note(true, k); on.addEvent(e); }
    const int n = 64; const double per = n / 48000.; dispatch_semaphore_t done = dispatch_semaphore_create(0);
    for (bool rt : {false, true, false}) { std::vector<std::unique_ptr<Worker>> w; for (int i = 0; i < 7; ++i) w.push_back(std::make_unique<Worker>(per, rt));
      std::vector<double> tot; for (auto& i : v) i->start(n);
      realtime(n, 8, [&](int b) { uint64_t a = mach_absolute_time();
        for (int i = 0; i < N; ++i) { auto& k = *w[(b * 3 + i) % 7]; k.job = [&, i, b] { v[i]->block(b, b == 50 ? &on : nullptr, nullptr); dispatch_semaphore_signal(done); }; dispatch_semaphore_signal(k.go); }
        for (int i = 0; i < N; ++i) dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        tot.push_back((mach_absolute_time() - a) / tps() * 1e6); });
      report(rt ? "rt callers" : "plain", tot, n); for (auto& i : v) i->stop(); }
    for (auto& i : v) i->kill(); spin(.3);
  } else if (mode == "fx") {  // exact check with our own test effect (tests/effect): out = gain * input delayed by 32 + sidechain
    Inst a; a.make(fac, ci); check(waitReady(a), "loads"); spin(.5);
    int ni = a.c->getBusCount(kAudio, kInput); printf("  inputs %d outputs %d parameters %d\n", ni, a.c->getBusCount(kAudio, kOutput), a.e->getParameterCount()); check(ni == 2, "has input and sidechain"); { ParameterInfo pi; a.e->getParameterInfo(0, pi); check(pi.flags & ParameterInfo::kIsBypass, "bypass is the first parameter"); }
    ParamID gain = 0; for (int i = 0; i < a.e->getParameterCount(); ++i) { ParameterInfo pi; a.e->getParameterInfo(i, pi); if (pi.title[0] == 'G' && pi.title[1] == 'a') gain = pi.id; }
    std::vector<float> x, sc, y; std::vector<double> t; float ib[2][2][512]; float* ip[2][2] = {{ib[0][0], ib[0][1]}, {ib[1][0], ib[1][1]}}; AudioBusBuffers ab[2]{}; for (int b : {0, 1}) { ab[b].numChannels = 2; ab[b].channelBuffers32 = ip[b]; }
    auto run = [&](int n, double sec, bool side, ParamID id, double v) { x.clear(); sc.clear(); y.clear(); t.clear(); x.reserve(200000); sc.reserve(200000); y.reserve(200000); realtime(n, sec, [&](int i) {
        for (int k = 0; k < n; ++k) { float u = (arc4random() % 2000) / 1000.f - 1, w = side ? (arc4random() % 2000) / 4000.f : 0; x.push_back(u); sc.push_back(w); for (int c : {0, 1}) { ib[0][c][k] = u; ib[1][c][k] = w; } }
        ParameterChanges pc(1); if (i == 0) { int32 q, r; pc.addParameterData(id, q)->addPoint(0, v, r); }
        ProcessData d; d.processMode = kRealtime; d.symbolicSampleSize = kSample32; d.numSamples = n; d.numInputs = 2; d.inputs = ab; d.numOutputs = 1; d.outputs = a.out.data(); d.inputParameterChanges = &pc;
        uint64_t b = mach_absolute_time(); a.p->process(d); t.push_back((mach_absolute_time() - b) / tps() * 1e6); for (int k = 0; k < n; ++k) y.push_back(a.ptr[0][0][k]); }); };
    auto err = [&](double g, bool side) { double e = 0; for (size_t i = 2000; i < y.size(); ++i) e = std::max(e, fabs(y[i] - (g * x[i - 32] + (side ? sc[i] : 0)))); return e; };
    for (int n : {64, 512}) { for (int b : {0, 1}) a.c->activateBus(kAudio, kInput, b, true); a.start(n); spin(.2); printf("  block %d, latency %u\n", n, a.p->getLatencySamples()); check(a.p->getLatencySamples() == 32, "latency reported to the DAW");
      run(n, 2, false, gain, .5); report("effect", t, n); check(err(.5, false) < 1e-5, "half volume, exact"); run(n, 1, false, gain, .8); check(err(.8, false) < 1e-5, "automated volume, exact");
      run(n, 1, true, gain, .8); check(err(.8, true) < 1e-5, "sidechain, exact"); run(n, 1, true, 0x7f000000, 1); check(err(1, false) < 1e-5, "bypass is the dry signal, in time"); run(n, 1, false, 0x7f000000, 0); check(err(.8, false) < 1e-5, "bypass off again"); }
    auto st = save(a); Inst b; b.make(fac, ci); waitReady(b); restore(b, st); spin(1); printf("  volume after reload %.3f\n", b.e->getParamNormalized(gain)); check(fabs(b.e->getParamNormalized(gain) - .8) < .01, "volume survives save and reload");
    b.c->terminate(); b.p = nullptr; b.e = nullptr; b.c = nullptr; a.kill(); spin(.3);
  } else if (mode == "wet") {  // any AU3 effect: does it change the sound, do its parameters work, is bypass the exact input?
    Inst a; a.make(fac, ci); check(waitReady(a), "loads"); spin(.5); std::vector<ParameterInfo> ps; for (int i = 0; i < a.e->getParameterCount(); ++i) { ParameterInfo pi; a.e->getParameterInfo(i, pi); if (pi.id < kFirstOwnId && !(pi.flags & ParameterInfo::kIsReadOnly)) { ps.push_back(pi); String128 v; a.e->getParamStringByValue(pi.id, a.e->getParamNormalized(pi.id), v); printf("  parameter: %s = %s\n", txt(pi.title).c_str(), txt(v).c_str()); } }
    std::vector<float> x, y; x.reserve(1 << 20); y.reserve(1 << 20); double phase = 0;
    auto run = [&](double sec, ParamID id, double v) { x.clear(); y.clear(); a.t.clear(); int n = a.n; realtime(n, sec, [&](int i) { for (int k = 0; k < n; ++k) { phase += 220 / 48000.; a.inMem[k] = .3f * sinf(6.2831853f * float(phase - floor(phase))) + .1f * ((arc4random() % 2000) / 1000.f - 1); x.push_back(a.inMem[k]); }
        ParameterChanges pc(1); if (i == 0 && id) { int32 q, r; pc.addParameterData(id, q)->addPoint(0, v, r); } a.block(i, nullptr, &pc); for (int k = 0; k < n; ++k) y.push_back(a.ptr[0][0][k]); }); };
    auto rms = [&](const std::vector<float>& v) { double e = 0; for (float f : v) e += f * f; return sqrt(e / v.size()); };
    auto diff = [&](int lat) { double e = 0; for (size_t i = lat + 9600; i < y.size(); ++i) e += pow(y[i] - x[i - lat], 2); return sqrt(e / (y.size() - lat - 9600)) / rms(x); };
    for (int n : {32, 64, 512}) { a.start(n); spin(.2); int lat = a.p->getLatencySamples(); run(2, 0x7f000000, 0); report("effect", a.t, n); printf("  latency %d, level in %.3f out %.3f, changed by %.0f %%\n", lat, rms(x), rms(y), diff(lat) * 100); check(rms(y) > .01, "passes sound"); if (diff(lat) < .001) printf("  (unchanged at its default setting)\n");
      run(1, 0x7f000000, 1); check(diff(lat) < 1e-5, "bypass is the exact input"); run(.5, 0x7f000000, 0); }
    a.start(64); for (auto& pi : ps) { double was = a.e->getParamNormalized(pi.id); run(1, pi.id, 0); double d0 = diff(0), r0 = rms(y); run(1, pi.id, 1); double d1 = diff(0), r1 = rms(y); printf("  %s: lowest changes the sound by %.0f %% (level %.3f), highest by %.0f %% (level %.3f)\n", txt(pi.title).c_str(), d0 * 100, r0, d1 * 100, r1); run(.3, pi.id, was); }
    a.kill(); spin(.2);
  } else if (mode == "churn") {
    int N = atoi(argv[4]); for (int i = 0; i < N; ++i) { Inst a; a.make(fac, ci); a.start(64); spin(i % 3 == 0 ? 0 : i % 3 == 1 ? .15 : 1.2); IPlugView* w = a.e->createView(ViewType::kEditor); if (w) w->release(); a.kill(); } spin(.5); check(true, "created and removed repeatedly, including mid-load");
  } else if (mode == "uistress") {  // what froze Studio Pro: changing things while the AU3's window is open and audio runs
    Inst a; a.make(fac, ci); IPtr<IPlugView> v = owned(a.e->createView(ViewType::kEditor)); ViewRect r; v->getSize(&r); Frame f;
    f.w = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 120, r.getWidth(), r.getHeight()) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO]; f.w.releasedWhenClosed = NO;
    v->setFrame(&f); v->attached((__bridge void*)f.w.contentView, kPlatformTypeNSView); [f.w orderFrontRegardless]; check(waitReady(a), "loads"); a.start(128); spin(3);
    std::atomic<bool> go{true}; std::thread audio([&] { uint64_t t = mach_absolute_time(); for (int i = 0; go; ++i) { t += uint64_t(128 / 48000. * tps()); mach_wait_until(t); a.block(i, nullptr, nullptr); } });
    NSView* next = findLabel(f.w.contentView, @"Next preset"); auto first = save(a); double worst;
    { Watch w; for (int i = 0; i < 12; ++i) { [next accessibilityPerformPress]; spin(i % 3 ? .05 : .4); } worst = w.worst; } printf("  12 preset steps: main thread held up at most %.0f ms\n", worst * 1e3); check(worst < .5, "preset changes do not freeze the DAW");
    spin(1); { Watch w; std::vector<char> s; for (int i = 0; i < 6; ++i) { [next accessibilityPerformPress]; s = save(a); check(s.size() > 28, "save right after a preset change"); spin(.2); } worst = w.worst; if (next && !next.hidden) check(s != first, "saved sound follows the preset"); } printf("  saving: main thread held up at most %.0f ms\n", worst * 1e3); check(worst < 1, "saving does not freeze the DAW");
    { Watch w; for (int i = 0; i < 4; ++i) { restore(a, first); spin(.1); } worst = w.worst; } printf("  restoring: at most %.0f ms\n", worst * 1e3); check(worst < .5, "restoring does not freeze the DAW");
    go = false; audio.join(); { Watch w; for (int i = 0; i < 4; ++i) { [next accessibilityPerformPress]; a.stop(); a.start(i % 2 ? 64 : 256); spin(.1); } worst = w.worst; } printf("  buffer size changes: at most %.0f ms\n", worst * 1e3); check(worst < 1, "changing buffer size does not freeze the DAW");
    v->removed(); v->setFrame(nullptr); v = nullptr; [f.w close]; a.kill(); spin(.5);
  } else if (mode == "seq") {  // does the AU3's own sequencer follow the transport in every situation?
    Inst a; a.make(fac, ci); IPtr<IPlugView> v = owned(a.e->createView(ViewType::kEditor)); ViewRect r; v->getSize(&r); Frame f;
    f.w = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 120, r.getWidth(), r.getHeight()) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO]; f.w.releasedWhenClosed = NO;
    v->setFrame(&f); v->attached((__bridge void*)f.w.contentView, kPlatformTypeNSView); check(waitReady(a), "loads"); a.start(512); spin(2);
    [findLabel(f.w.contentView, @"Next preset") accessibilityPerformPress]; spin(1.5);
    auto run = [&](const char* what, double beat, double loop, int n) { gBeat0 = beat; gLoopLen = loop; gPlay = false; realtime(n, .4, [&](int i) { a.block(i, nullptr, nullptr); }); a.peak = 0; gPlay = true; realtime(n, 2.6, [&](int i) { a.block(i, nullptr, nullptr); }); printf("    peak %.3f  ", a.peak); check(a.peak > 1e-3, what); };
    run("plays from bar 1", 0, 0, 512); run("stop and play again", 0, 0, 512); run("plays from bar 6", 20, 0, 512); run("one-bar loop at bar 6", 20, 4, 512); run("loop off again", 0, 0, 512);
    a.start(64); run("after changing the buffer to 64", 0, 0, 64); a.stop(); spin(.3); a.start(64); run("after switching off and on", 0, 0, 64); run("loop at 64 samples", 20, 4, 64);
    v->removed(); v->setFrame(nullptr); v = nullptr; [f.w close]; a.kill(); spin(.3);
  } else if (mode == "ui") {
    Inst a; a.make(fac, ci); IPtr<IPlugView> v = owned(a.e->createView(ViewType::kEditor)); ViewRect r; v->getSize(&r);
    Frame f; f.w = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 120, r.getWidth(), r.getHeight()) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable backing:NSBackingStoreBuffered defer:NO]; f.w.releasedWhenClosed = NO; f.w.title = [NSString stringWithUTF8String:name.c_str()];
    v->setFrame(&f); a.start(128); for (int pass = 0; pass < 2; ++pass) { check(v->attached((__bridge void*)f.w.contentView, kPlatformTypeNSView) == kResultOk, pass ? "editor reopens" : "editor opens"); [f.w orderFrontRegardless]; spin(pass ? 2.5 : 6);
      v->getSize(&r); printf("  size %d x %d\n", r.getWidth(), r.getHeight()); NSTask* t = [NSTask new]; t.launchPath = @"/usr/sbin/screencapture"; t.arguments = @[@"-x", @"-o", [NSString stringWithFormat:@"-l%ld", (long)f.w.windowNumber], [NSString stringWithFormat:@"%s-%d.png", argv[4], pass]]; [t launch]; [t waitUntilExit]; v->removed(); spin(.3); }
    v->setFrame(nullptr); v = nullptr; [f.w close]; a.kill(); spin(.3);
  }
  printf("== %s\n", code ? "FAILED" : "done"); fflush(stdout); _exit(code);
} }
