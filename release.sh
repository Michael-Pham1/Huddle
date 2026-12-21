#!/bin/zsh
# Tests and builds Huddle, and packs it into dist/Huddle-<version>.dmg (drag the app onto the Applications shortcut).
# With --publish, also tags v<version> and uploads the DMG as a GitHub release (needs gh, logged in).
# The version is CFBundleShortVersionString in Info.plist: bump it before releasing.
set -euo pipefail
src=${0:A:h}
cd $src
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
dmg=dist/Huddle-$version.dmg
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# The release is tagged on GitHub's main, so what's packed has to be exactly that.
if [[ ${1-} == --publish ]]; then
  git fetch -q origin main
  [[ -z $(git status --porcelain) && $(git rev-parse HEAD) == $(git rev-parse origin/main) ]] ||
    { echo "Commit everything and push main before publishing."; exit 1 }
fi

./test.sh
./build.sh "$tmp/stage/Huddle.app"
codesign --verify --strict "$tmp/stage/Huddle.app"
ln -s /Applications "$tmp/stage/Applications"
# The installer window: its background, size and icon spots (drawn by ./assets/make.sh dmg).
mkdir "$tmp/stage/.background"
cp assets/dmg-background.tiff "$tmp/stage/.background/background.tiff"
cp assets/dmg.DS_Store "$tmp/stage/.DS_Store"
mkdir -p dist; rm -f $dmg
hdiutil create -volname Huddle -srcfolder "$tmp/stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 -quiet $dmg
echo "Packed $dmg ($(du -h $dmg | cut -f1))"

if [[ ${1-} == --publish ]]; then
  gh release create v$version $dmg --target main --title "Huddle $version" --generate-notes
fi
