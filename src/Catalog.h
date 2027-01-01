// What AU3s are installed, and what we remember about each one between sessions.
#pragma once
#import <AudioToolbox/AudioToolbox.h>
#include <string>
#include <vector>

namespace au3 {

struct Desc {
  uint32_t type = 0, sub = 0, manu = 0;
  bool valid() const { return type && sub && manu; }
  bool operator==(const Desc& o) const { return type == o.type && sub == o.sub && manu == o.manu; }
  bool isInstrument() const { return type == kAudioUnitType_MusicDevice || type == kAudioUnitType_Generator; }
  bool isMidi() const { return type == kAudioUnitType_MIDIProcessor; }
  bool isEffect() const { return !isInstrument() && !isMidi(); }
  AudioComponentDescription acd() const { return {type, sub, manu, 0, 0}; }
};

struct Entry {
  Desc desc;
  std::string name, maker;
  uint32_t version = 0;
};

struct BusMeta { std::string name; uint32_t channels = 2; bool operator==(const BusMeta&) const = default; };

struct ParamMeta {
  uint32_t id = 0;          // VST3 id: derived from the address, so it is stable between sessions
  uint64_t address = 0;
  std::string name, unit, group;
  double min = 0, max = 1, def = 0;
  int steps = 0;            // 0 = continuous
  bool writable = true;
  std::vector<std::string> values;
  // The default is left out on purpose: it follows the loaded sound, not the layout.
  bool sameShape(const ParamMeta& o) const {
    return id == o.id && name == o.name && unit == o.unit && min == o.min && max == o.max &&
           steps == o.steps && writable == o.writable && values == o.values;
  }
};

struct Meta {
  bool known = false;
  std::vector<BusMeta> ins, outs;
  std::vector<ParamMeta> params;
  double uiW = 0, uiH = 0;
  bool sameBuses(const Meta& o) const { return ins == o.ins && outs == o.outs; }
  bool sameParams(const Meta& o) const;
};

std::vector<Entry> installed();           // AU3 only, sorted by maker then name
bool find(const Desc&, Entry& out);
Meta loadMeta(const Desc&, uint32_t version);
void saveMeta(const Desc&, uint32_t version, const Meta&);
void noticeChanges(const std::vector<Entry>&);  // makes DAWs rescan when the installed AU3s differ from last time

} // namespace au3
