# AU3 Bridge

A VST3 plugin for Apple silicon Macs that runs AU3 plugins in DAWs without AU3 support, built for Fender Studio Pro 8.1.

- Every installed AU3 appears in the DAW under its own name.
- **AU3 Instrument** and **AU3 Effect** are loaders that can hold any AU3, including ones added since the last plugin scan.

## Build and install

    ./setup.sh      # once: fetches the VST3 SDK and CMake into third_party
    ./install.sh

Needs Apple's command line tools (`xcode-select --install`). Installs to `~/Library/Audio/Plug-Ins/VST3`. Quit the DAW first. Run `./install.sh` again after adding an AU3 app, so the DAW lists it by name. To uninstall, delete `AU3 Bridge.vst3` there and
`~/Library/Application Support/AU3 Bridge`.

## Design rules

1. Each instance renders on its own real-time thread in the audio device's workgroup (`src/RenderThread.h`) while the DAW's thread waits. No extra buffer, no allocation. Rendering directly on Studio Pro's worker threads, which are not real-time, caused about 4 dropouts per second at 64 samples.
2. The main thread never makes an unbounded blocking call into an AU3 (see `src/Engine.h`). Breaking this froze Studio Pro.
3. AU3 loading is asynchronous: macOS completes it on the main run loop, so waiting there deadlocks.
4. The transport and MIDI-out connections are handed over again before every audio start; AU3s drop them on restart.
5. Every output bus is marked `kMain`; Studio Pro silently refuses to switch on `kAux` outputs.
6. Bypass is always the first parameter; Studio Pro remembers it by position.
7. The DAW waits for a render at most one block (4 ms or more). A render touches only its own buffers (`Plugin::Live`), so a hung one can be left behind.
8. Saving always writes something usable: the live state, else the last known one, also if the AU3 is missing or crashed.

## Tests

    build/hosttest "build/AU3 Bridge.vst3" list
    build/hosttest "build/AU3 Bridge.vst3" play|state|churn N|many N|uistress "Super J8"
    build/hosttest "build/AU3 Bridge.vst3" seq "Super 808"      # AU3 sequencer follows the transport
    build/hosttest "build/AU3 Bridge.vst3" pool "Super J8" 2   # parallel, not real-time callers, as in Studio Pro
    build/hosttest "build/AU3 Bridge.vst3" wet "J_NO Chorus v3"   # any AU3 effect: sound, parameters, bypass
    tests/effect/build.sh && build/hosttest "build/AU3 Bridge.vst3" fx "Test Effect"   # exact effect check; "build.sh remove" cleans up
    build/hosttest "build/AU3 Bridge.vst3" crash|hang|freeze "Super 808" "Super808 AU.appex"
    build/hosttest "build/AU3 Bridge.vst3" shared "Super 808" "Super808 AU.appex" "Super J8"   # two copies hang, another AU3 plays on
    build/validator "build/AU3 Bridge.vst3"      # Steinberg's validator (build target: validator)

## Known limits

- An AU3 that hangs goes silent (effects pass the dry signal) and is replaced, with its sound, after about 9 seconds. During an offline export the DAW still waits for it.
- AudioKit's Super 606, 808 and 909 leak about 180 bytes per rendered block, also in a host without this bridge: some 420 MB an hour at 64 samples, 55 MB at 512. Restarting the DAW frees it.
- J_NO Chorus v3 always lights "I" when its window opens, also without this bridge. Its restored sound is right.
- No SysEx and no VST3 note expression. After a crash, edits from the last ~10 seconds can be lost.
