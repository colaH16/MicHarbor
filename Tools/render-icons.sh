#!/bin/bash
# Optional artwork regeneration. Normal builds use the checked-in ICNS and PNGs.
set -euo pipefail
cd "$(dirname "$0")/../Resources/Icons"
work="$(mktemp -d "${TMPDIR:-/tmp}/MicHarbor-icons.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/MicHarbor.iconset"
for points in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [[ $scale == 2 ]]; then suffix="@2x"; fi
        rsvg-convert -w "$((points * scale))" -h "$((points * scale))" MicHarbor.svg \
            -o "$work/MicHarbor.iconset/icon_${points}x${points}${suffix}.png"
    done
done
iconutil -c icns "$work/MicHarbor.iconset" -o "$work/MicHarbor.icns"
for icon in TideIdle TideActive TideMuted; do
    rsvg-convert -w 18 -h 18 "$icon.svg" -o "$work/$icon.png"
    rsvg-convert -w 36 -h 36 "$icon.svg" -o "$work/$icon@2x.png"
done
cp "$work/MicHarbor.icns" "$work"/*.png .
