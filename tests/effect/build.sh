#!/bin/zsh
# Builds the test effect and makes macOS aware of it. "build.sh remove" takes it away again.
set -e
cd "${0:A:h}/../.."
A="$PWD/build/AU3 Test Effect.app"; X="$A/Contents/PlugIns/TestEffect.appex"
LS=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [[ "$1" == remove ]]; then pluginkit -r "$X" || true; $LS -u "$A" || true; rm -rf "$A"; exit; fi
rm -rf "$A"; mkdir -p "$A/Contents/MacOS" "$X/Contents/MacOS"
F=(-std=c++20 -fobjc-arc -O2 -arch arm64 -mmacosx-version-min=13.5 -framework Cocoa -framework AudioToolbox -framework AVFoundation -framework CoreAudioKit)
clang++ $F tests/effect/app.mm -o "$A/Contents/MacOS/app"
clang++ $F -fapplication-extension -Wl,-e,_NSExtensionMain tests/effect/effect.mm -o "$X/Contents/MacOS/TestEffect"
plist() { print -r -- '<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>'"$1"'</dict></plist>'; }
common='<key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string><key>LSMinimumSystemVersion</key><string>13.5</string><key>CFBundleInfoDictionaryVersion</key><string>6.0</string><key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>'
plist "$common<key>CFBundleIdentifier</key><string>local.au3bridge.testeffect</string><key>CFBundleName</key><string>AU3 Test Effect</string><key>CFBundleExecutable</key><string>app</string><key>CFBundlePackageType</key><string>APPL</string>" > "$A/Contents/Info.plist"
plist "$common<key>CFBundleIdentifier</key><string>local.au3bridge.testeffect.au</string><key>CFBundleName</key><string>TestEffect</string><key>CFBundleDisplayName</key><string>TestEffect</string><key>CFBundleExecutable</key><string>TestEffect</string><key>CFBundlePackageType</key><string>XPC!</string><key>NSExtension</key><dict><key>NSExtensionPointIdentifier</key><string>com.apple.AudioUnit-UI</string><key>NSExtensionPrincipalClass</key><string>TestEffectFactory</string><key>NSExtensionAttributes</key><dict><key>AudioComponents</key><array><dict><key>type</key><string>aufx</string><key>subtype</key><string>tstF</string><key>manufacturer</key><string>A3Br</string><key>name</key><string>AU3 Bridge: Test Effect</string><key>version</key><integer>1</integer><key>sandboxSafe</key><true/><key>tags</key><array><string>Effects</string></array></dict></array></dict></dict>" > "$X/Contents/Info.plist"
plist '<key>com.apple.security.app-sandbox</key><true/>' > build/testeffect.entitlements
codesign --force --sign - --entitlements build/testeffect.entitlements "$X"
codesign --force --sign - --entitlements build/testeffect.entitlements "$A"
$LS -f "$A"; pluginkit -a "$X"
