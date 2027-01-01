#include "Editor.h"
#include "Plugin.h"
#include <cmath>

using namespace Steinberg;

// --- look: flat dark strip, one accent, system type -----------------------------------------------
static NSColor* rgb(uint32_t v) { return [NSColor colorWithSRGBRed:((v >> 16) & 255) / 255. green:((v >> 8) & 255) / 255. blue:(v & 255) / 255. alpha:1]; }
namespace look {
constexpr CGFloat bar = 32, pad = 10;
static NSColor* surface() { return rgb(0x262b2f); }
static NSColor* field() { return rgb(0x31363a); }
static NSColor* ground() { return rgb(0x1c2024); }
static NSColor* hover() { return rgb(0x3c4247); }
static NSColor* line() { return rgb(0x13181d); }
static NSColor* text() { return rgb(0xd9dbde); }
static NSColor* dim() { return rgb(0x92969c); }
static NSColor* warn() { return rgb(0xe8a33d); }
}

@interface AU3BridgeButton : NSControl
@property(nonatomic, copy) NSString* label;
@property(nonatomic) BOOL chevron, filled, strong, leftAligned;
@property(copy) void (^tap)(NSView*);
@end
@implementation AU3BridgeButton { BOOL _over, _down; }
- (instancetype)initWithFrame:(NSRect)f {
  if ((self = [super initWithFrame:f])) { _label = @""; }
  return self;
}
- (void)setLabel:(NSString*)l { _label = [l copy]; self.needsDisplay = YES; self.accessibilityLabel = l; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return self.chevron ? NSAccessibilityPopUpButtonRole : NSAccessibilityButtonRole; }
- (BOOL)accessibilityPerformPress { if (self.tap && self.enabled) self.tap(self); return YES; }
- (NSDictionary*)attrs {
  NSMutableParagraphStyle* ps = [NSMutableParagraphStyle new];
  ps.lineBreakMode = NSLineBreakByTruncatingTail;
  return @{NSFontAttributeName: [NSFont systemFontOfSize:12 weight:self.strong ? NSFontWeightSemibold : NSFontWeightRegular],
           NSForegroundColorAttributeName: self.enabled ? look::text() : look::dim(), NSParagraphStyleAttributeName: ps};
}
- (CGFloat)idealWidth { return std::ceil([self.label sizeWithAttributes:self.attrs].width) + 16 + (self.chevron ? 14 : 0); }
- (void)drawRect:(NSRect)r {
  NSRect b = self.bounds;
  if (self.filled || (_over && self.enabled)) {
    [(_over && self.enabled ? look::hover() : look::field()) setFill];
    [[NSBezierPath bezierPathWithRoundedRect:b xRadius:3 yRadius:3] fill];
  }
  NSSize s = [self.label sizeWithAttributes:self.attrs];
  CGFloat room = b.size.width - 16 - (self.chevron ? 14 : 0);
  CGFloat x = self.leftAligned ? 8 : 8 + std::max<CGFloat>(0, (room - s.width) / 2);
  [self.label drawInRect:NSMakeRect(x, (b.size.height - s.height) / 2, std::min(room, std::ceil(s.width) + 1), s.height) withAttributes:self.attrs];
  if (self.chevron) {
    NSBezierPath* p = [NSBezierPath bezierPath];
    CGFloat cx = b.size.width - 13, cy = b.size.height / 2;
    [p moveToPoint:NSMakePoint(cx - 3.5, cy + 1.5)]; [p lineToPoint:NSMakePoint(cx, cy - 2)]; [p lineToPoint:NSMakePoint(cx + 3.5, cy + 1.5)];
    p.lineWidth = 1.3;
    [look::dim() setStroke]; [p stroke];
  }
}
- (void)updateTrackingAreas {
  for (NSTrackingArea* a in self.trackingAreas) [self removeTrackingArea:a];
  [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:self.bounds options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways owner:self userInfo:nil]];
  [super updateTrackingAreas];
}
- (void)mouseEntered:(NSEvent*)e { _over = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent*)e { _over = NO; self.needsDisplay = YES; }
- (void)mouseDown:(NSEvent*)e { if (self.enabled && self.tap) self.tap(self); }
- (BOOL)acceptsFirstMouse:(NSEvent*)e { return YES; }
@end

@interface AU3BridgeMenuItem : NSMenuItem
@property(copy) void (^run)(void);
@end
@implementation AU3BridgeMenuItem
+ (instancetype)title:(NSString*)t on:(BOOL)on run:(void (^)(void))r {
  AU3BridgeMenuItem* i = [[AU3BridgeMenuItem alloc] initWithTitle:t action:@selector(go) keyEquivalent:@""];
  i.target = i; i.run = r; i.state = on ? NSControlStateValueOn : NSControlStateValueOff;
  return i;
}
- (void)go { if (self.run) self.run(); }
@end

@interface AU3BridgeRootView : NSView
@property AU3BridgeButton *name, *prev, *preset, *next, *reload, *action;
@property NSTextField *info, *message;
@property NSView* hosted;
@end
@implementation AU3BridgeRootView
- (instancetype)initWithFrame:(NSRect)f {
  if (!(self = [super initWithFrame:f])) return nil;
  self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
  auto button = ^(NSString* l) { AU3BridgeButton* b = [[AU3BridgeButton alloc] initWithFrame:NSZeroRect]; b.label = l; [self addSubview:b]; return b; };
  _name = button(@""); _name.strong = YES; _name.leftAligned = YES;
  _prev = button(@"‹"); _next = button(@"›");
  _prev.accessibilityLabel = @"Previous preset"; _next.accessibilityLabel = @"Next preset";
  _preset = button(@""); _preset.chevron = YES; _preset.filled = YES; _preset.leftAligned = YES;
  _reload = button(@"Reload"); _reload.filled = YES;
  _action = button(@"Choose AU3"); _action.filled = YES; _action.chevron = YES;
  auto label = ^(NSTextAlignment a) {
    NSTextField* t = [NSTextField labelWithString:@""];
    t.alignment = a; t.textColor = look::dim(); t.lineBreakMode = NSLineBreakByTruncatingTail;
    [self addSubview:t];
    return t;
  };
  _info = label(NSTextAlignmentRight); _info.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
  _message = label(NSTextAlignmentCenter); _message.font = [NSFont systemFontOfSize:13];
  return self;
}
- (BOOL)isFlipped { return NO; }
- (NSRect)contentRect { return NSMakeRect(0, 0, self.bounds.size.width, std::max<CGFloat>(0, self.bounds.size.height - look::bar)); }
- (void)layout {
  [super layout];
  CGFloat W = self.bounds.size.width, y = self.bounds.size.height - look::bar + 5, h = 22, x = 4;
  CGFloat infoW = self.reload.hidden ? 120 : 210;
  CGFloat nameW = std::min(self.name.idealWidth, W * .35);
  self.name.frame = NSMakeRect(x, y, nameW, h); x += nameW + 8;
  if (!self.preset.hidden) {
    CGFloat pw = std::clamp<CGFloat>(W - x - infoW - 52 - look::pad, 90, 260);
    self.prev.frame = NSMakeRect(x, y, 22, h); x += 24;
    self.preset.frame = NSMakeRect(x, y, pw, h); x += pw + 2;
    self.next.frame = NSMakeRect(x, y, 22, h); x += 30;
  }
  CGFloat right = W - look::pad;
  if (!self.reload.hidden) { CGFloat w = self.reload.idealWidth; self.reload.frame = NSMakeRect(right - w, y, w, h); right -= w + 8; }
  self.info.hidden = right - x < 40;
  self.info.frame = NSMakeRect(x, y + 3, std::max<CGFloat>(0, right - x), 15);
  NSRect c = self.contentRect;
  self.hosted.frame = c;
  self.message.frame = NSMakeRect(20, NSMidY(c) + (self.action.hidden ? -9 : 8), std::max<CGFloat>(0, W - 40), 18);
  CGFloat aw = self.action.idealWidth + 8;
  self.action.frame = NSMakeRect((W - aw) / 2, NSMidY(c) - 26, aw, 24);
}
- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; self.needsLayout = YES; self.needsDisplay = YES; }
- (void)drawRect:(NSRect)r {
  NSRect b = self.bounds;
  [look::ground() setFill]; NSRectFill(self.contentRect);
  [look::surface() setFill]; NSRectFill(NSMakeRect(0, b.size.height - look::bar, b.size.width, look::bar));
  [look::line() setFill]; NSRectFill(NSMakeRect(0, b.size.height - look::bar, b.size.width, 1));
}
@end

namespace au3 {

static NSString* ns(const std::string& s) { return [NSString stringWithUTF8String:s.c_str()] ?: @""; }

Editor::Editor(Plugin* p) : plugin(p) {
  p->editor = this;
  p->addRef();
  bool empty = p->status == Status::Empty;
  double w = p->meta.uiW > 0 ? p->meta.uiW : empty ? 520 : 900, h = p->meta.uiH > 0 ? p->meta.uiH : empty ? 300 : 600;
  rect = ViewRect(0, 0, (int32)w, (int32)(h + look::bar));
}
Editor::~Editor() {
  if (clicks) [NSEvent removeMonitor:clicks];
  if (plugin) { if (plugin->editor == this) plugin->editor = nullptr; plugin->release(); }
}
void Editor::pluginGone() {
  root.hosted = nil;
  Plugin* p = plugin;
  plugin = nullptr;
  if (p) p->release();
}

tresult PLUGIN_API Editor::isPlatformTypeSupported(FIDString t) { return FIDStringsEqual(t, kPlatformTypeNSView) ? kResultTrue : kResultFalse; }

tresult PLUGIN_API Editor::attached(void* parent, FIDString type) {
  if (isPlatformTypeSupported(type) != kResultTrue || !parent) return kResultFalse;
  root = [[AU3BridgeRootView alloc] initWithFrame:NSMakeRect(0, 0, rect.getWidth(), rect.getHeight())];
  root.name.tap = ^(NSView* v) { if (plugin && plugin->generic()) showAUMenu(v); };
  root.action.tap = ^(NSView* v) { showAUMenu(v); };
  root.preset.tap = ^(NSView* v) { showPresetMenu(v); };
  root.prev.tap = ^(NSView*) { stepPreset(-1); };
  root.next.tap = ^(NSView*) { stepPreset(1); };
  root.reload.tap = ^(NSView*) { reload(); };
  [(__bridge NSView*)parent addSubview:root];
  // An AU3's interface ignores the click that activates its window. Activating the window just before makes that click count.
  __weak AU3BridgeRootView* ours = root;
  clicks = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown handler:^NSEvent*(NSEvent* e) {
    AU3BridgeRootView* r = ours;
    NSWindow* w = r.window;
    if (r.hosted && w && e.window == w && !w.isKeyWindow && w.canBecomeKeyWindow && NSApp.isActive &&
        NSPointInRect([r.hosted convertPoint:e.locationInWindow fromView:nil], r.hosted.bounds)) [w makeKeyWindow];
    return e;
  }];
  refresh(true);
  return CPluginView::attached(parent, type);
}

tresult PLUGIN_API Editor::removed() {
  if (clicks) { [NSEvent removeMonitor:clicks]; clicks = nil; }
  [root.hosted removeFromSuperview];
  root.hosted = nil;
  for (AU3BridgeButton* b in @[root.name, root.action, root.preset, root.prev, root.next, root.reload]) b.tap = nil;
  [root removeFromSuperview];
  root = nil;
  return CPluginView::removed();
}

tresult PLUGIN_API Editor::onSize(ViewRect* r) {
  if (!r) return kInvalidArgument;
  rect = *r;
  [root setFrame:NSMakeRect(0, 0, r->getWidth(), r->getHeight())];
  return kResultTrue;
}
tresult PLUGIN_API Editor::checkSizeConstraint(ViewRect* r) {
  r->right = std::max(r->right, r->left + 420);
  r->bottom = std::max(r->bottom, r->top + 232);
  return kResultTrue;
}

void Editor::fit(double w, double h) {
  ViewRect r(0, 0, (int32)std::lround(w), (int32)std::lround(h + look::bar));
  if (r.getWidth() == rect.getWidth() && r.getHeight() == rect.getHeight()) return;
  const bool smaller = r.getWidth() < rect.getWidth() || r.getHeight() < rect.getHeight();
  if (!plugFrame || plugFrame->resizeView(this, &r) != kResultTrue) return;
  onSize(&r);
  if (!smaller) return;
  // Studio Pro shrinks its contents but not its window on the first request.
  IPtr<Editor> keep(this);
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_main_queue(), ^{
    if (!root || !plugin || !plugFrame) return;
    ViewRect again = rect;
    plugFrame->resizeView(keep, &again);
  });
}

void Editor::fill() {
  auto engine = plugin->engine;
  IPtr<Editor> keep(this);
  engine->requestView([this, keep, engine](AUViewController* vc) {
    if (!root || !plugin || plugin->engine != engine) return;
    if (!vc) { root.message.stringValue = @"This AU3 has no interface of its own."; root.message.hidden = NO; return; }
    NSSize s = vc.preferredContentSize;
    if (s.width < 50 || s.height < 50) s = vc.view.frame.size;
    if (s.width < 50 || s.height < 50) s = NSMakeSize(900, 600);
    if (root.hosted != vc.view) {
      [root.hosted removeFromSuperview];
      root.hosted = vc.view;
      [root addSubview:vc.view];
    }
    root.message.hidden = YES;
    plugin->rememberUISize(s.width, s.height);
    fit(s.width, s.height);
    root.needsLayout = YES;
  });
}

void Editor::refresh(bool content) {
  if (!root || !plugin) return;
  Status st = plugin->status;
  bool ready = st == Status::Ready;
  root.name.label = ns(plugin->title());
  root.name.chevron = plugin->generic();
  NSUInteger count = ready ? plugin->engine->info.presets.count : 0;
  NSString* current = ready ? plugin->engine->info.current.name : nil;
  root.preset.hidden = root.prev.hidden = root.next.hidden = count == 0;
  root.preset.label = current.length ? current : @"Presets";
  root.reload.hidden = !(st == Status::Stopped || st == Status::Failed);
  root.action.hidden = !(st == Status::Empty || (st == Status::Missing && plugin->generic()));
  if (content) {
    if (!ready) { [root.hosted removeFromSuperview]; root.hosted = nil; }
    NSString* m = @"";
    switch (st) {
      case Status::Empty: m = @"No AU3 loaded"; break;
      case Status::Loading: m = [NSString stringWithFormat:@"Loading %@…", ns(plugin->title())]; break;
      case Status::Ready: break;
      case Status::Missing: m = @"This AU3 isn’t installed on this Mac. Its saved sound is kept."; break;
      case Status::Failed: m = [NSString stringWithFormat:@"%@ couldn’t load. %@", ns(plugin->title()), ns(plugin->error)]; break;
      case Status::Stopped: m = [NSString stringWithFormat:@"%@ stopped twice in a minute. Reload to restore its last sound.", ns(plugin->title())]; break;
    }
    root.message.stringValue = m;
    root.message.hidden = ready;
    if (ready) fill();
  }
  root.needsLayout = YES;
  root.needsDisplay = YES;
  tick();
}

void Editor::tick() {
  if (!root || !plugin) return;
  Status s = plugin->status;
  root.info.textColor = s == Status::Stopped || s == Status::Failed || s == Status::Missing ? look::warn() : look::dim();
  root.info.stringValue = s == Status::Ready ? [NSString stringWithFormat:@"%.1f ms   %2.0f%%", plugin->latencyMs(), plugin->load() * 100]
      : s == Status::Stopped ? @"Stopped" : s == Status::Failed ? @"Not loaded" : s == Status::Missing ? @"Missing" : @"";
  root.info.toolTip = @"Latency added by the AU3, and how much of each audio buffer it uses";
}

void Editor::showAUMenu(NSView* from) {
  if (!plugin) return;
  NSMenu* m = [NSMenu new];
  std::string maker;
  IPtr<Editor> keep(this);
  for (auto& e : installed()) {
    if (e.desc.isEffect() != (plugin->kind == Kind::AnyEffect)) continue;
    if (e.maker != maker) { maker = e.maker; [m addItem:[NSMenuItem sectionHeaderWithTitle:ns(maker)]]; }
    Desc d = e.desc;
    [m addItem:[AU3BridgeMenuItem title:ns(e.name) on:d == plugin->desc run:^{ if (keep && plugin) plugin->choose(d); }]];
  }
  if (!m.numberOfItems) { NSMenuItem* i = [m addItemWithTitle:@"No AU3s of this type are installed" action:nil keyEquivalent:@""]; i.enabled = NO; }
  [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, -4) inView:from];
}

void Editor::showPresetMenu(NSView* from) {
  if (!plugin || plugin->status != Status::Ready) return;
  AUAudioUnitPreset* cur = plugin->engine->info.current;
  NSArray<AUAudioUnitPreset*>* all = plugin->engine->info.presets;
  NSMenu* m = [NSMenu new];
  NSMenu* into = m;
  const NSUInteger group = 40;
  IPtr<Editor> keep(this);
  for (NSUInteger i = 0; i < all.count; ++i) {
    if (all.count > group && i % group == 0) {  // hundreds of presets: one submenu per 40
      NSMenuItem* s = [m addItemWithTitle:[NSString stringWithFormat:@"%lu – %lu", (unsigned long)i + 1, (unsigned long)std::min(i + group, all.count)] action:nil keyEquivalent:@""];
      into = [NSMenu new];
      s.submenu = into;
    }
    AUAudioUnitPreset* p = all[i];
    BOOL on = cur && p.number == cur.number && [p.name isEqualToString:cur.name];
    if (on && into != m) m.itemArray.lastObject.state = NSControlStateValueOn;
    [into addItem:[AU3BridgeMenuItem title:p.name on:on run:^{ if (keep && plugin) plugin->selectPreset(p); }]];
  }
  [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, -4) inView:from];
}

void Editor::stepPreset(int by) {
  if (!plugin || plugin->status != Status::Ready) return;
  NSArray<AUAudioUnitPreset*>* all = plugin->engine->info.presets;
  if (!all.count) return;
  AUAudioUnitPreset* cur = plugin->engine->info.current;
  NSInteger at = -1;
  for (NSUInteger i = 0; cur && i < all.count; ++i) if (all[i].number == cur.number && [all[i].name isEqualToString:cur.name]) { at = i; break; }
  NSInteger n = (NSInteger)all.count;
  plugin->selectPreset(all[at < 0 ? (by > 0 ? 0 : n - 1) : (at + by + n) % n]);
}

void Editor::reload() { if (plugin) plugin->reload(); }

} // namespace au3
