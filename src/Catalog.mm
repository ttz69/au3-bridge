#import <Foundation/Foundation.h>
#include "Catalog.h"
#include <algorithm>
#include <dlfcn.h>
#include <sys/time.h>

namespace au3 {

bool Meta::sameParams(const Meta& o) const {
  return params.size() == o.params.size() &&
         std::equal(params.begin(), params.end(), o.params.begin(),
                    [](auto& a, auto& b) { return a.sameShape(b); });
}

static bool describe(AudioComponent c, Entry& e) {
  AudioComponentDescription d{};
  if (AudioComponentGetDescription(c, &d) || !(d.componentFlags & kAudioComponentFlag_IsV3AudioUnit)) return false;
  switch (d.componentType) {
    case kAudioUnitType_MusicDevice: case kAudioUnitType_Generator: case kAudioUnitType_Effect:
    case kAudioUnitType_MusicEffect: case kAudioUnitType_MIDIProcessor: break;
    default: return false;  // speech voices, panners, mixers...
  }
  e.desc = {d.componentType, d.componentSubType, d.componentManufacturer};
  CFStringRef n = nullptr;
  AudioComponentCopyName(c, &n);
  NSString* full = CFBridgingRelease(n) ?: @"AU3";
  NSRange r = [full rangeOfString:@": "];
  e.maker = r.length ? [full substringToIndex:r.location].UTF8String : "AU3";
  e.name = r.length ? [full substringFromIndex:NSMaxRange(r)].UTF8String : full.UTF8String;
  UInt32 v = 0;
  AudioComponentGetVersion(c, &v);
  e.version = v;
  return true;
}

std::vector<Entry> installed() {
  std::vector<Entry> out;
  @autoreleasepool {
    AudioComponentDescription any{};
    for (AudioComponent c = nullptr; (c = AudioComponentFindNext(c, &any));) {
      Entry e;
      if (describe(c, e)) out.push_back(std::move(e));
    }
  }
  std::sort(out.begin(), out.end(), [](auto& a, auto& b) {
    return a.maker != b.maker ? a.maker < b.maker : a.name < b.name;
  });
  return out;
}

bool find(const Desc& d, Entry& out) {
  if (!d.valid()) return false;
  @autoreleasepool {
    auto acd = d.acd();
    AudioComponent c = AudioComponentFindNext(nullptr, &acd);
    return c && describe(c, out);
  }
}

static NSURL* fileFor(const Desc& d, uint32_t version) {
  NSURL* dir = [[NSFileManager.defaultManager URLForDirectory:NSApplicationSupportDirectory
                                                     inDomain:NSUserDomainMask appropriateForURL:nil create:YES error:nil]
      URLByAppendingPathComponent:@"AU3 Bridge/layouts"];
  [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
  return [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%08x-%08x-%08x-%u.plist", d.type, d.sub, d.manu, version]];
}

static NSString* S(const std::string& s) { return [NSString stringWithUTF8String:s.c_str()] ?: @""; }
static std::string str(id o) { return [o isKindOfClass:NSString.class] ? std::string([o UTF8String]) : std::string(); }
static double num(id o) { return [o isKindOfClass:NSNumber.class] ? [o doubleValue] : 0; }
static uint64_t u64(id o) { return [o isKindOfClass:NSNumber.class] ? [o unsignedLongLongValue] : 0; }
static NSArray* arr(id o) { return [o isKindOfClass:NSArray.class] ? o : @[]; }

Meta loadMeta(const Desc& d, uint32_t version) {
  Meta m;
  @autoreleasepool {
    NSData* data = [NSData dataWithContentsOfURL:fileFor(d, version)];
    NSDictionary* p = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil] : nil;
    if (![p isKindOfClass:NSDictionary.class] || num(p[@"format"]) != 1) return m;
    auto buses = [](NSArray* a, std::vector<BusMeta>& v) {
      for (NSArray* b in a) if ([b isKindOfClass:NSArray.class] && b.count == 2) v.push_back({str(b[0]), (uint32_t)num(b[1])});
    };
    buses(arr(p[@"ins"]), m.ins);
    buses(arr(p[@"outs"]), m.outs);
    for (NSDictionary* q in arr(p[@"params"])) {
      if (![q isKindOfClass:NSDictionary.class]) continue;
      ParamMeta x;
      x.id = (uint32_t)u64(q[@"id"]); x.address = u64(q[@"addr"]);
      x.name = str(q[@"name"]); x.unit = str(q[@"unit"]); x.group = str(q[@"group"]);
      x.min = num(q[@"min"]); x.max = num(q[@"max"]); x.def = num(q[@"def"]);
      x.steps = (int)num(q[@"steps"]); x.writable = num(q[@"rw"]) != 0;
      for (id s in arr(q[@"values"])) x.values.push_back(str(s));
      m.params.push_back(std::move(x));
    }
    m.uiW = num(p[@"uiW"]); m.uiH = num(p[@"uiH"]);
    m.known = true;
  }
  return m;
}

void saveMeta(const Desc& d, uint32_t version, const Meta& m) {
  @autoreleasepool {
    auto buses = [](const std::vector<BusMeta>& v) {
      NSMutableArray* a = [NSMutableArray array];
      for (auto& b : v) [a addObject:@[S(b.name), @(b.channels)]];
      return a;
    };
    NSMutableArray* ps = [NSMutableArray array];
    for (auto& x : m.params) {
      NSMutableArray* vs = [NSMutableArray array];
      for (auto& s : x.values) [vs addObject:S(s)];
      [ps addObject:@{@"id": @(x.id), @"addr": @(x.address), @"name": S(x.name), @"unit": S(x.unit), @"group": S(x.group),
                      @"min": @(x.min), @"max": @(x.max), @"def": @(x.def), @"steps": @(x.steps), @"rw": @(x.writable), @"values": vs}];
    }
    NSDictionary* p = @{@"format": @1, @"ins": buses(m.ins), @"outs": buses(m.outs), @"params": ps, @"uiW": @(m.uiW), @"uiH": @(m.uiH)};
    [[NSPropertyListSerialization dataWithPropertyList:p format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil]
        writeToURL:fileFor(d, version) atomically:YES];
  }
}

// DAWs scan a plugin again only when its date changes, so a newly installed AU3 would never get listed.
void noticeChanges(const std::vector<Entry>& now) {
  @autoreleasepool {
    Dl_info me{};
    if (!dladdr((const void*)&noticeChanges, &me) || !me.dli_fname) return;
    NSString* binary = [NSFileManager.defaultManager stringWithFileSystemRepresentation:me.dli_fname length:strlen(me.dli_fname)];
    NSRange r = [binary rangeOfString:@".vst3/Contents/MacOS/" options:NSBackwardsSearch];
    if (r.location == NSNotFound) return;
    NSString* bundle = [binary substringToIndex:r.location + 5];
    NSMutableArray* ids = [NSMutableArray array];
    for (auto& e : now) [ids addObject:[NSString stringWithFormat:@"%08x-%08x-%08x %@", e.desc.type, e.desc.sub, e.desc.manu, S(e.name)]];
    NSURL* file = [[fileFor({}, 0).URLByDeletingLastPathComponent URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"listed.plist"];
    NSDictionary* old = [NSDictionary dictionaryWithContentsOfURL:file error:nil];
    NSArray* before = [old[bundle] isKindOfClass:NSArray.class] ? old[bundle] : nil;
    if ([before isEqualToArray:ids]) return;
    NSMutableDictionary* all = [NSMutableDictionary dictionaryWithDictionary:old ?: @{}];
    all[bundle] = ids;
    if (![all writeToURL:file error:nil] || !before) return;  // first run: the DAW is scanning right now
    utimes(bundle.fileSystemRepresentation, nullptr);
    utimes(binary.fileSystemRepresentation, nullptr);
  }
}

} // namespace au3
