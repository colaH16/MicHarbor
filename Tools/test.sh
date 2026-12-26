#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/MicHarbor-tests.XXXXXXXX")"
echo "Test directory $work"
clang++ -std=c++17 -O2 -Wall Tests/DriverTest.cpp Driver/HAL.cpp -framework CoreAudio \
    -framework CoreFoundation -framework Security -o "$work/DriverTest"
"$work/DriverTest"
clang++ -std=c++17 -O2 -Wall Tests/NativeTest.cpp App/Native.cpp -o "$work/NativeTest"
"$work/NativeTest"
clang++ -std=c++17 -O3 -Wall Tests/QueueTest.cpp -o "$work/QueueTest"
"$work/QueueTest" ${MH_LONG:+--long}
swiftc -swift-version 5 -module-cache-path "$work/modules" -parse-as-library \
    App/Library.swift App/Effects.swift Tests/Models.swift -o "$work/ModelTest"
"$work/ModelTest" "$@"
