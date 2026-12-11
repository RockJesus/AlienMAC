#!/usr/bin/env bash
# AlienMAC 免 Xcode 自检：把不依赖外部框架的纯逻辑编成命令行程序跑一遍
#
# 用法：scripts/selfcheck.sh
# 退出码 0 = 全过；非 0 = 有断言失败（可直接当 CI 用）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# 官方 6.x 灯区表要跟机型库对得上：schema 正确、每台灯珠索引唯一、每个整机码都有官方条目
if command -v python3 >/dev/null 2>&1; then
    python3 - <<'PY'
import json, sys
z = json.load(open('Resources/awcc6-zones.json', encoding='utf-8'))
c = json.load(open('Resources/ModelCatalog.json', encoding='utf-8'))
bad = []
if z.get('schema') != 'alienmac.awcc6zones/1':
    bad.append('schema %r' % z.get('schema'))
models = {d['model'] for d in z['devices']}
for d in z['devices']:
    idx = [l['index'] for l in d['leds']]
    if len(idx) != len(set(idx)):
        bad.append('%s 灯珠索引重复' % d['model'])
    if any(not l.get('name') for l in d['leds']):
        bad.append('%s 有空灯名' % d['model'])
codes = set()
for m in c['models']:
    if m.get('chassisCode'):
        codes.add(m['chassisCode'])
    codes.update(m.get('chassisVariants') or [])
missing = codes - models
if missing:
    bad.append('机型库有、官方表缺：%s' % sorted(missing)[:5])
print('官方 6.x 灯区表：%d 台 / %d 灯珠 / %d 组 / %d 动画 / %d 宏键 · 机型库 %d 个整机码全部对上'
      % (len(z['devices']), z['ledCount'], z['groupCount'], z['animationCount'],
         z['macroKeyCount'], len(codes)))
if bad:
    print('✗ 官方灯区表自检失败：' + '；'.join(bad), file=sys.stderr)
    sys.exit(1)
PY
fi

if ! command -v swiftc >/dev/null 2>&1; then
    echo "找不到 swiftc：先装 Command Line Tools（xcode-select --install）" >&2
    exit 1
fi

OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT

swiftc -O \
    -target "x86_64-apple-macos13.0" \
    -framework IOKit -framework CryptoKit \
    Sources/Services/SecretStore.swift \
    Sources/Sendspin/SendspinBasics.swift \
    Sources/Sendspin/SendspinMessages.swift \
    Sources/Sendspin/TimeFilter.swift \
    Sources/Sendspin/SendspinIdentity.swift \
    Sources/Sendspin/NoiseCipherState.swift \
    Sources/Sendspin/NoiseHandshake.swift \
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
    Tools/selfcheck/main.swift \
    -o "$OUT/selfcheck"

"$OUT/selfcheck"
