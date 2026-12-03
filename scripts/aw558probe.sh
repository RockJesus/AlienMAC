#!/usr/bin/env bash
# AW558 真机体检（命令行版）：不开 App、不写设备状态，只跑 4 条只读探测
# 用法：scripts/aw558probe.sh [--watch]
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swiftc -O -target "x86_64-apple-macos13.0" -framework IOKit \
    Sources/Models/AlienwareModels.swift \
    Sources/Models/AlienChassisPIDs.swift \
    Sources/Models/PeripheralKnownGood.swift \
    Sources/Models/AWCCModelCodes.swift \
    Sources/Services/PeripheralLightSender.swift \
    Sources/Services/ChannelMemory.swift \
    Sources/Services/FXDeviceStatus.swift \
    Sources/Services/MouseCyclePlan.swift \
    Sources/Services/FXMouseCodec.swift \
    Sources/Services/AW558Reply.swift \
    Sources/Models/AW558Capability.swift \
    Sources/Models/AW558Snapshot.swift \
    Sources/Models/AW558KeyWatch.swift \
    Sources/Models/AW558MouseButtons.swift \
    Sources/Models/AW558OfficialProfile.swift \
    Sources/Models/AW558ControlSettings.swift \
    Tools/aw558probe/main.swift \
    -o "$OUT/aw558probe"
"$OUT/aw558probe" "$@"
