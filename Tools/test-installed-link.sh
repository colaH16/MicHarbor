#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
app="${1:-/Applications/MicHarbor.app}"
/usr/bin/codesign --verify --strict --deep "$app"
team="$(/usr/bin/plutil -extract MHTeam raw "$app/Contents/Info.plist")"
[[ "$team" =~ ^[A-Z0-9]{10}$ ]]
/usr/bin/codesign --verify -R="anchor apple generic and identifier \"app.cola16.MicHarbor\" and certificate leaf[subject.OU] = \"$team\"" "$app"
work="$(mktemp -d "${TMPDIR:-/tmp}/MicHarbor-link.XXXXXXXX")"
bundle="$work/LinkCheck.app/Contents"
mkdir -p "$bundle/MacOS"
cp Resources/App.plist "$bundle/Info.plist"
plutil -replace MHTeam -string "$team" "$bundle/Info.plist"
plutil -replace CFBundleIdentifier -string app.cola16.MicHarbor.LinkCheck "$bundle/Info.plist"
swiftc -swift-version 5 -module-cache-path "$work/modules" App/Transport.swift Tests/InstalledLink.swift \
    -o "$bundle/MacOS/MicHarbor"
"$bundle/MacOS/MicHarbor"
