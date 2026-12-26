#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET=14.0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/MicHarbor-build.XXXXXXXX")"
echo "Build directory $scratch"
team="${MH_TEAM:-}"
identity="${MH_IDENTITY:--}"
if [[ "$identity" != "-" ]]; then
    [[ "$team" =~ ^[A-Z0-9]{10}$ ]] || { echo "Set MH_TEAM to the signing team ID" >&2; exit 2; }
elif [[ -n "$team" ]]; then
    echo "MH_TEAM requires MH_IDENTITY" >&2
    exit 2
fi

app="$scratch/MicHarbor.app"
driver="$app/Contents/Resources/MicHarbor.driver"
mkdir -p "$app/Contents/MacOS" "$driver/Contents/MacOS"
cp Resources/Icons/MicHarbor.icns Resources/Icons/Tide{Idle,Active,Muted}{,@2x}.png "$app/Contents/Resources/"
cp Resources/App.plist "$app/Contents/Info.plist"
cp Resources/Driver.plist "$driver/Contents/Info.plist"
if [[ -n "$team" ]]; then
    plutil -replace MHTeam -string "$team" "$app/Contents/Info.plist"
fi
plutil -lint "$driver/Contents/Info.plist" "$app/Contents/Info.plist"
clang++ -std=c++17 -O2 -Wall -fvisibility=hidden -bundle Driver/HAL.cpp "-DMH_TEAM=\"$team\"" \
    -framework Security -framework CoreFoundation -framework CoreAudio -o "$driver/Contents/MacOS/MicHarbor"
clang++ -std=c++17 -O2 -Wall -c App/Native.cpp -o "$scratch/Native.o"
swiftc -swift-version 5 -O -parse-as-library -module-cache-path "$scratch/modules" \
    -import-objc-header App/Native.h App/*.swift "$scratch/Native.o" -lc++ \
    -o "$app/Contents/MacOS/MicHarbor"

codesign --force --sign "$identity" --options runtime "$driver"
codesign --force --sign "$identity" --options runtime --entitlements Resources/Audio.entitlements "$app"
for bundle in "$driver" "$app"; do
    codesign --verify --strict "$bundle"
    if [[ -n "$team" ]]; then
        codesign -dvv "$bundle" 2>&1 | grep -Fx "TeamIdentifier=$team"
    fi
done
mkdir -p dist
out="dist/MicHarbor-build3-$(basename "$scratch" | cut -d. -f2)"
mkdir "$out"
# File providers can attach FinderInfo to a bare bundle after it is signed.
# Ship the archive from the private build directory and check a fresh extraction.
archive="$out/MicHarbor-0.1.0-3.zip"
ditto -c -k --norsrc --noextattr --keepParent "$app" "$archive"
ditto -x -k "$archive" "$scratch/verify"
checked="$scratch/verify/MicHarbor.app"
codesign --verify --deep --strict "$checked"
codesign --verify --strict "$checked/Contents/Resources/MicHarbor.driver"
echo "$PWD/$archive"
