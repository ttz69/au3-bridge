#!/bin/zsh
# Builds AU3 Bridge, installs it for this user, and records every AU3's layout.
set -e
cd "${0:A:h}"
CMAKE=$(echo third_party/cmake-dist/*/CMake.app/Contents/bin/cmake)
"$CMAKE" -S . -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=13.5 >/dev/null
"$CMAKE" --build build -j8 --target AU3Bridge au3prime > build/install.log 2>&1 || { grep -E "error|Undefined" -A3 build/install.log; echo "Build failed, nothing installed."; exit 1; }
DEST="$HOME/Library/Audio/Plug-Ins/VST3"
mkdir -p "$DEST"
rm -rf "$DEST/AU3 Bridge.vst3"
ditto "build/AU3 Bridge.vst3" "$DEST/AU3 Bridge.vst3"
# DAWs rescan a plugin when its date changes; its list of AU3s can grow without a new build.
touch "$DEST/AU3 Bridge.vst3" "$DEST/AU3 Bridge.vst3/Contents/MacOS/AU3 Bridge"
codesign --verify "$DEST/AU3 Bridge.vst3"
./build/au3prime 2>/dev/null
echo "Installed in $DEST. Run this again after adding new AU3 apps, with your DAW closed."
