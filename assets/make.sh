#!/bin/zsh
# Regenerates the app icon from make-icon.swift (assets/AppIcon.icns, assets/icon.png),
# or with "visuals", the README images from make-visuals.swift (assets/*.png).
set -euo pipefail
cd ${0:A:h}/..
swiftc=/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc
[[ -x $swiftc ]] || swiftc=$(xcrun --find swiftc)
sdk=/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk
[[ -d $sdk ]] || sdk=$(xcrun --sdk macosx --show-sdk-path)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
if [[ ${1-} == visuals ]]; then
  "$swiftc" -sdk "$sdk" -module-cache-path "$tmp/mc" assets/make-visuals.swift -o "$tmp/make-visuals"
  "$tmp/make-visuals" assets
else
  "$swiftc" -sdk "$sdk" -module-cache-path "$tmp/mc" assets/make-icon.swift -o "$tmp/make-icon"
  "$tmp/make-icon"
fi
