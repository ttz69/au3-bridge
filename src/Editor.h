#pragma once
#include "public.sdk/source/common/pluginview.h"
#import <Cocoa/Cocoa.h>

@class AU3BridgeRootView;
namespace au3 {
class Plugin;
class Editor : public Steinberg::CPluginView {
public:
  explicit Editor(Plugin*);
  ~Editor() override;
  Steinberg::tresult PLUGIN_API isPlatformTypeSupported(Steinberg::FIDString) override;
  Steinberg::tresult PLUGIN_API attached(void* parent, Steinberg::FIDString) override;
  Steinberg::tresult PLUGIN_API removed() override;
  Steinberg::tresult PLUGIN_API onSize(Steinberg::ViewRect*) override;
  Steinberg::tresult PLUGIN_API canResize() override { return Steinberg::kResultTrue; }
  Steinberg::tresult PLUGIN_API checkSizeConstraint(Steinberg::ViewRect*) override;
  void refresh(bool contentToo);
  void tick();
  void pluginGone();
  void showAUMenu(NSView* from);
  void showPresetMenu(NSView* from);
  void stepPreset(int by);
  void reload();
private:
  void fill();
  void fit(double w, double h);
  Plugin* plugin;
  AU3BridgeRootView* root = nil;
  id clicks = nil;  // event monitor, while attached
};
} // namespace au3
