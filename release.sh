#!/bin/zsh
# Builds Huddle and packs it into dist/Huddle-<version>.dmg (drag the app onto the Applications shortcut).
# With --publish, also tags v<version> and uploads the DMG as a GitHub release (needs gh, logged in).
# The version is CFBundleShortVersionString in Info.plist: bump it before releasing.
set -euo pipefail
src=${0:A:h}
cd $src
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
dmg=dist/Huddle-$version.dmg
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

./build.sh "$tmp/stage/Huddle.app"
ln -s /Applications "$tmp/stage/Applications"
mkdir -p dist; rm -f $dmg
hdiutil create -volname Huddle -srcfolder "$tmp/stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 -quiet $dmg
echo "Packed $dmg ($(du -h $dmg | cut -f1))"

if [[ ${1-} == --publish ]]; then
  gh release create v$version $dmg --title "Huddle $version" --generate-notes
fi
