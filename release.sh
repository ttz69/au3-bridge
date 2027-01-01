#!/bin/zsh
# Builds the installer for other people.
#   ./release.sh            unsigned: no name inside, but macOS makes people allow it once
#   ./release.sh --signed   signed and notarized: no warning, but shows the certificate owner's legal name.
#                           Needs the certificates Developer ID Application and Developer ID Installer, and once:
#                           xcrun notarytool store-credentials au3-bridge
set -e
cd "${0:A:h}"
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" resources/Info.plist)
cert() { security find-identity -v | sed -n "s/.*\"\($1: .*\)\"/\1/p" | head -1; }
OUT="build/release/AU3-Bridge-$VERSION.pkg"
if [[ $1 != --signed ]]; then
  APP=-; RUNTIME=()
else
  APP=$(cert "Developer ID Application"); INST=$(cert "Developer ID Installer")
  [[ -n $APP && -n $INST ]] || { echo "Missing certificate: Developer ID Application or Developer ID Installer. See the top of this script."; exit 1; }
  xcrun notarytool history --keychain-profile au3-bridge >/dev/null 2>&1 || { echo "No access to Apple's notary service yet. See the top of this script."; exit 1; }
  RUNTIME=(--options runtime --timestamp)
fi
CMAKE=$(echo third_party/cmake-dist/*/CMake.app/Contents/bin/cmake)
"$CMAKE" -S . -B build -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=13.5 >/dev/null
"$CMAKE" --build build -j8 --target AU3Bridge au3prime > build/release.log 2>&1 || { grep -E "error|Undefined" -A3 build/release.log; echo "Build failed."; exit 1; }

W=build/release/work
rm -rf "$W"; mkdir -p "$W/root" "$W/scripts" "$W/res"
FINAL=$OUT; OUT="$W/${OUT:t}"; rm -f "$FINAL"  # only a finished, checked installer gets its final place
ditto "build/AU3 Bridge.vst3" "$W/root/AU3 Bridge.vst3"
{ cat LICENSE; echo; echo "---"; echo "AU3 Bridge contains Steinberg's VST 3 SDK:"; echo; cat third_party/vst3sdk/LICENSE.txt; } > "$W/res/license.txt"
mkdir -p "$W/root/AU3 Bridge.vst3/Contents/Resources"
cp "$W/res/license.txt" "$W/root/AU3 Bridge.vst3/Contents/Resources/LICENSE.txt"
cp installer/conclusion.txt "$W/res/"
xattr -cr "$W/root"
cp installer/postinstall build/au3prime "$W/scripts/"
codesign --force "${RUNTIME[@]}" --sign "$APP" "$W/scripts/au3prime"
codesign --force "${RUNTIME[@]}" --sign "$APP" "$W/root/AU3 Bridge.vst3"
codesign --verify --strict "$W/root/AU3 Bridge.vst3"

pkgbuild --analyze --root "$W/root" "$W/component.plist" >/dev/null
plutil -replace 0.BundleIsRelocatable -bool NO "$W/component.plist"  # else it may overwrite another copy
plutil -replace 0.BundleIsVersionChecked -bool NO "$W/component.plist"  # reinstalling or going back a version must work
export COPYFILE_DISABLE=1
pkgbuild --root "$W/root" --component-plist "$W/component.plist" --scripts "$W/scripts" --identifier io.github.ttz69.au3bridge \
  --version "$VERSION" --install-location Library/Audio/Plug-Ins/VST3 "$W/plugin.pkg" >/dev/null
sed "s/VERSION/$VERSION/" installer/distribution.xml > "$W/distribution.xml"
SIGN=(); [[ -n $INST ]] && SIGN=(--sign "$INST" --timestamp)
productbuild --distribution "$W/distribution.xml" --resources "$W/res" --package-path "$W" "${SIGN[@]}" "$OUT" >/dev/null
if [[ -z $INST ]]; then
  # The archive's index lists this Mac's user name as the owner of each file. Pack it again without.
  mkdir "$W/x"; xar -xf "$OUT" -C "$W/x"; rm "$OUT"
  (cd "$W/x" && xar -cf ../clean.pkg --distribution --compression=none --prop-exclude=user --prop-exclude=group *)
  mv "$W/clean.pkg" "$OUT"
  pkgutil --expand-full "$OUT" "$W/check"
  if xar --dump-toc=- -f "$OUT" | grep -qi "$USER" || grep -rqai "$USER" "$W/check"; then echo "The installer contains the name $USER. Not releasing it."; exit 1; fi
fi
if [[ -n $INST ]]; then
  echo "Apple is checking the installer. This usually takes a few minutes."
  xcrun notarytool submit "$OUT" --keychain-profile au3-bridge --wait
  xcrun stapler staple "$OUT"
  spctl --assess --type install -vv "$OUT"
fi
mv "$OUT" "$FINAL"
echo "Ready: $FINAL"
echo "SHA-256: $(shasum -a 256 "$FINAL" | cut -d" " -f1)"
