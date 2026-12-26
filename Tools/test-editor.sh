#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/MicHarbor-editor.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 5 -module-cache-path "$work/modules" App/Editor.swift Tests/EditorResize.swift -o "$work/EditorResize"
"$work/EditorResize"
