// A tiny AU3 effect with a known result: out = gain * input delayed by 32 samples + sidechain.
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudioKit/CoreAudioKit.h>
#import <AVFoundation/AVFoundation.h>
#include <atomic>
#include <vector>
#include <cstring>

struct State { std::atomic<float> gain{.5f}; float delay[2][32] = {}; int pos = 0; std::vector<float> mem[2]; uint32_t max = 0; };

@interface TestEffect : AUAudioUnit @end
@implementation TestEffect { std::shared_ptr<State> s; AUAudioUnitBusArray *ins, *outs; AUParameterTree* tree; }
- (instancetype)initWithComponentDescription:(AudioComponentDescription)d options:(AudioComponentInstantiationOptions)o error:(NSError**)e {
  if (!(self = [super initWithComponentDescription:d options:o error:e])) return nil;
  s = std::make_shared<State>();
  AVAudioFormat* f = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000 channels:2];
  auto bus = [&](NSString* n) { AUAudioUnitBus* b = [[AUAudioUnitBus alloc] initWithFormat:f error:nil]; b.name = n; return b; };
  ins = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self busType:AUAudioUnitBusTypeInput busses:@[bus(@"Input"), bus(@"Sidechain")]];
  outs = [[AUAudioUnitBusArray alloc] initWithAudioUnit:self busType:AUAudioUnitBusTypeOutput busses:@[bus(@"Output")]];
  AUParameter* g = [AUParameterTree createParameterWithIdentifier:@"gain" name:@"Gain" address:0 min:0 max:1 unit:kAudioUnitParameterUnit_LinearGain unitName:nil
                                                            flags:kAudioUnitParameterFlag_IsReadable | kAudioUnitParameterFlag_IsWritable valueStrings:nil dependentParameters:nil];
  g.value = .5;
  tree = [AUParameterTree createTreeWithChildren:@[g]];
  auto st = s;
  tree.implementorValueObserver = ^(AUParameter*, AUValue v) { st->gain = v; };
  tree.implementorValueProvider = ^AUValue(AUParameter*) { return st->gain; };
  self.maximumFramesToRender = 4096;
  return self;
}
- (AUAudioUnitBusArray*)inputBusses { return ins; }
- (AUAudioUnitBusArray*)outputBusses { return outs; }
- (AUParameterTree*)parameterTree { return tree; }
- (NSTimeInterval)latency { return 32 / outs[0].format.sampleRate; }
- (BOOL)allocateRenderResourcesAndReturnError:(NSError**)e {
  s->max = self.maximumFramesToRender; for (auto& m : s->mem) m.assign(s->max * 2, 0.f); memset(s->delay, 0, sizeof s->delay); s->pos = 0;
  return [super allocateRenderResourcesAndReturnError:e];
}
- (AUInternalRenderBlock)internalRenderBlock {
  State* st = s.get();
  return ^AUAudioUnitStatus(AudioUnitRenderActionFlags*, const AudioTimeStamp* ts, AUAudioFrameCount n, NSInteger, AudioBufferList* out, const AURenderEvent* ev, AURenderPullInputBlock pull) {
    if (n > st->max || !pull) return kAudioUnitErr_TooManyFramesToProcess;
    struct { UInt32 n; AudioBuffer b[2]; } in[2];
    bool has[2];
    for (int k = 0; k < 2; ++k) {
      in[k].n = 2; for (int c = 0; c < 2; ++c) in[k].b[c] = {1, UInt32(n * 4), st->mem[k].data() + c * st->max};
      AudioUnitRenderActionFlags f = 0; has[k] = pull(&f, ts, n, k, (AudioBufferList*)&in[k]) == noErr;
    }
    for (UInt32 c = 0; c < out->mNumberBuffers; ++c) if (!out->mBuffers[c].mData) out->mBuffers[c].mData = in[0].b[c].mData;
    for (; ev; ev = ev->head.next) if (ev->head.eventType == AURenderEventParameter || ev->head.eventType == AURenderEventParameterRamp) st->gain = ev->parameter.value;
    const float g = st->gain;
    for (UInt32 i = 0; i < n; ++i) { for (UInt32 c = 0; c < 2 && c < out->mNumberBuffers; ++c) {
        float x = has[0] ? ((float*)in[0].b[c].mData)[i] : 0, sc = has[1] ? ((float*)in[1].b[c].mData)[i] : 0; std::swap(x, st->delay[c][st->pos]);
        ((float*)out->mBuffers[c].mData)[i] = g * x + sc; }
      st->pos = (st->pos + 1) % 32; }
    return noErr;
  };
}
@end

@interface TestEffectFactory : AUViewController <AUAudioUnitFactory> @end
@implementation TestEffectFactory
- (void)loadView { NSTextField* t = [NSTextField labelWithString:@"AU3 test effect"]; NSView* v = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 140)]; t.frame = NSMakeRect(20, 60, 320, 20); [v addSubview:t]; self.view = v; self.preferredContentSize = v.frame.size; }
- (AUAudioUnit*)createAudioUnitWithComponentDescription:(AudioComponentDescription)d error:(NSError**)e { return [[TestEffect alloc] initWithComponentDescription:d options:0 error:e]; }
@end
