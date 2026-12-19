#!/usr/bin/env bash
# Local synthetic workloads only. No device, screen capture or Muse connection.
set -euo pipefail
cd "$(dirname "$0")/.."
baseline=${1:-1a0f739dbc409d3038092498cdd884e6688f0dde}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git show "$baseline:Sources/Core/PointerModel.swift" | sed 's/PointerMath/BaselineMath/g;s/PointerCalibration/BaselineCalibration/g' >"$tmp/PreviousPointer.swift"
git show "$baseline:Sources/Core/MuseVoice.swift" | sed '/^struct MuseChatAck/,$d;s/MuseVoiceNote/BaselineVoice/g' >"$tmp/PreviousVoice.swift"
xcrun swiftc -O -whole-module-optimization Sources/Core/{PointerModel,ProbeLogic,MuseVoice}.swift \
    "$tmp"/Previous*.swift Tests/Performance/main.swift -o "$tmp/measure"
"$tmp/measure"

# Use one simulator and an identical plan for both versions. Times are simulated seconds.
git archive "$baseline" Sources/Core | tar -x -C "$tmp"
for core in "$tmp/Sources/Core" Sources/Core; do
    if [[ "$core" == Sources/Core ]]; then echo "Candidate"; else echo "Baseline"; fi
    xcrun swiftc -whole-module-optimization "$core"/*.swift Tests/Support/*.swift Tests/Performance/Plan/main.swift -o "$tmp/plan"
    "$tmp/plan"
done
