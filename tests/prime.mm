// Loads each installed AU3 once and stores its layout for the plugin.
#import <Cocoa/Cocoa.h>
#include "Engine.h"
int main() { @autoreleasepool {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  [NSApplication sharedApplication];
  auto list = au3::installed();
  static int left = (int)list.size();
  std::vector<std::shared_ptr<au3::Engine>> keep;
  for (auto& e : list) {
    auto g = std::make_shared<au3::Engine>(e);
    keep.push_back(g);
    au3::Engine* p = g.get();
    g->load({.loaded = [p](NSString* err) {
      printf("%-16s %-14s %s  params %zu  outs %zu  ins %zu\n", p->entry.name.c_str(), p->entry.maker.c_str(),
             err ? err.UTF8String : "ok", p->meta.params.size(), p->meta.outs.size(), p->meta.ins.size());
      --left;
    }});
  }
  NSDate* end = [NSDate dateWithTimeIntervalSinceNow:45];
  while (left > 0 && end.timeIntervalSinceNow > 0) [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.05]];
  printf("%d of %zu did not load\n", left, list.size());
  return left ? 1 : 0;
} }
