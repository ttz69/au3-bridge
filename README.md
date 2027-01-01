# AU3 Bridge

Use your AU3 plugins in DAWs that don't support AU3. AU3 Bridge is a VST3 plugin for Apple silicon Macs.

### [⬇ Download for Mac](https://github.com/ttz69/au3-bridge/releases/latest)

On that page, click the `.pkg` file under **Assets**. Then follow the [install steps](#install): macOS asks you to allow it once.

- Every installed AU3 appears in the DAW under its own name, with its own window, parameters, outputs and MIDI.
- **AU3 Instrument** and **AU3 Effect** are loaders that can hold any AU3.
- It adds no latency. An AU3 that crashes or hangs is replaced, with its sound, and your DAW keeps running.

Built for and tested with Fender Studio Pro 8.1. Other VST3 hosts should work but are untested.

## Install

1. Quit your DAW. Download the newest `AU3-Bridge-….pkg` from [Releases](https://github.com/ttz69/au3-bridge/releases).
2. Open it. macOS says it can't check the file, because this free project has no paid Apple signature. Click **Done**, not Move to Trash.
3. Open **System Settings > Privacy & Security**, scroll down to the message about AU3 Bridge, and click **Open Anyway**. Confirm with your password or Touch ID.
4. Follow the installer. It installs for your user only. Then start your DAW.

You only have to allow it once per download. Only do this if the file comes from this page; each release lists the file's SHA-256, which `shasum -a 256 <file>` shows for your copy. If you'd rather not allow it, [build it yourself](#build-it-yourself): that needs no exception.

Needs an Apple silicon Mac with macOS 13.5 or newer, and a DAW that runs natively, not under Rosetta.

**Added a new AU3 later?** Open its app once. AU3 Bridge notices it the next time your DAW uses AU3 Bridge, and lists it after the following restart. Until then, load it with AU3 Instrument or AU3 Effect.

**Uninstall:** delete `AU3 Bridge.vst3` in `~/Library/Audio/Plug-Ins/VST3`, and `~/Library/Application Support/AU3 Bridge`.

## Build it yourself

    ./setup.sh      # once: fetches the VST3 SDK and CMake into third_party
    ./install.sh    # builds and installs; quit the DAW first

Needs Apple's command line tools (`xcode-select --install`).

## Design rules

1. Each instance renders on its own real-time thread in the audio device's workgroup (`src/RenderThread.h`) while the DAW's thread waits. No extra buffer, no allocation. Rendering directly on Studio Pro's worker threads, which are not real-time, caused about 4 dropouts per second at 64 samples.
2. The main thread never makes an unbounded blocking call into an AU3 (see `src/Engine.h`). Breaking this froze Studio Pro.
3. AU3 loading is asynchronous: macOS completes it on the main run loop, so waiting there deadlocks.
4. The transport and MIDI-out connections are handed over again before every audio start; AU3s drop them on restart.
5. Every output bus is marked `kMain`; Studio Pro silently refuses to switch on `kAux` outputs.
6. Bypass is always the first parameter; Studio Pro remembers it by position.
7. The DAW waits for a render at most one block (4 ms or more). A render touches only its own buffers (`Plugin::Live`), so a hung one can be left behind.
8. Saving always writes something usable: the live state, else the last known one, also if the AU3 is missing or crashed.
9. DAWs rescan a plugin only when its date changes. So the plugin updates its own date when the installed AU3s have changed (`noticeChanges`).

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

## Releasing

Set the version in `resources/Info.plist`, then run `./release.sh`. It builds `build/release/AU3-Bridge-….pkg` and prints its SHA-256 for the release notes. `./release.sh --signed` signs and notarizes it with an Apple developer account.

## Licence

[MIT](LICENSE). Contains Steinberg's VST 3 SDK, also under the MIT licence. VST is a trademark of Steinberg Media Technologies GmbH.

AU3 Bridge is not affiliated with Apple, AudioKit, Fender or Steinberg. Product names belong to their owners.
