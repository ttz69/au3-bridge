// Lists every installed AU3 as its own plugin, plus two loaders that can hold any AU3.
#include "Plugin.h"
#include "public.sdk/source/main/pluginfactory.h"

using namespace Steinberg;

namespace au3 {

class Factory : public IPluginFactory3 {
public:
  Factory() {
    list.push_back({Kind::AnyInstrument, {}, "AU3 Instrument", "AU3 Bridge"});
    list.push_back({Kind::AnyEffect, {}, "AU3 Effect", "AU3 Bridge"});
    auto all = installed();
    for (auto& e : all) list.push_back({Kind::Fixed, e.desc, e.name, e.maker});
    noticeChanges(all);
  }
  virtual ~Factory() = default;
  DECLARE_FUNKNOWN_METHODS

  tresult PLUGIN_API getFactoryInfo(PFactoryInfo* i) override {
    *i = PFactoryInfo("AU3 Bridge", "", "", PFactoryInfo::kUnicode | PFactoryInfo::kClassesDiscardable);
    return kResultOk;
  }
  int32 PLUGIN_API countClasses() override { return (int32)list.size(); }
  tresult PLUGIN_API getClassInfo(int32 n, PClassInfo* i) override {
    if (!ok(n) || !i) return kInvalidArgument;
    TUID c; cid(n, c);
    *i = PClassInfo(c, PClassInfo::kManyInstances, kVstAudioEffectClass, list[n].name.c_str());
    return kResultOk;
  }
  tresult PLUGIN_API getClassInfo2(int32 n, PClassInfo2* i) override {
    if (!ok(n) || !i) return kInvalidArgument;
    TUID c; cid(n, c);
    *i = PClassInfo2(c, PClassInfo::kManyInstances, kVstAudioEffectClass, list[n].name.c_str(), 0, sub(n), list[n].maker.c_str(), "1.0.0", kVstVersionString);
    return kResultOk;
  }
  tresult PLUGIN_API getClassInfoUnicode(int32 n, PClassInfoW* i) override {
    PClassInfo2 a;
    if (!i || getClassInfo2(n, &a) != kResultOk) return kInvalidArgument;
    i->fromAscii(a);
    return kResultOk;
  }
  tresult PLUGIN_API setHostContext(FUnknown*) override { return kResultOk; }
  tresult PLUGIN_API createInstance(FIDString c, FIDString iid, void** obj) override {
    *obj = nullptr;
    Kind k; Desc d;
    if (!c || !parseCID(c, k, d)) return kNoInterface;  // also works for an AU3 that is no longer installed
    auto* p = new Plugin(k, d);
    tresult r = p->queryInterface(iid, obj);
    p->release();
    return r;
  }

private:
  struct Item { Kind kind; Desc desc; std::string name, maker; };
  std::vector<Item> list;
  bool ok(int32 n) const { return n >= 0 && n < (int32)list.size(); }
  void cid(int32 n, TUID c) const { makeCID(list[n].kind, list[n].desc, c); }
  const char* sub(int32 n) const {
    auto& i = list[n];
    if (i.kind == Kind::AnyEffect || (i.kind == Kind::Fixed && i.desc.isEffect())) return Vst::PlugType::kFx;
    return i.kind == Kind::Fixed && i.desc.type == kAudioUnitType_MusicDevice ? Vst::PlugType::kInstrumentSynth : Vst::PlugType::kInstrument;
  }
};

IMPLEMENT_REFCOUNT(Factory)
tresult PLUGIN_API Factory::queryInterface(const TUID iid, void** obj) {
  QUERY_INTERFACE(iid, obj, IPluginFactory3::iid, IPluginFactory3)
  QUERY_INTERFACE(iid, obj, IPluginFactory2::iid, IPluginFactory2)
  QUERY_INTERFACE(iid, obj, IPluginFactory::iid, IPluginFactory)
  QUERY_INTERFACE(iid, obj, FUnknown::iid, FUnknown)
  *obj = nullptr;
  return kNoInterface;
}
} // namespace au3

SMTG_EXPORT_SYMBOL IPluginFactory* PLUGIN_API GetPluginFactory() {
  static au3::Factory* f = [] { auto* x = new au3::Factory; return x; }();  // kept for the life of the process
  f->addRef();
  return f;
}
