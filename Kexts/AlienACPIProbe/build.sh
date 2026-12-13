#!/usr/bin/env bash
# AlienACPIProbe kext 构建脚本（x86_64，目标 17R4 Intel 机）。
#
# 用法：
#   Kexts/AlienACPIProbe/build.sh
#
# 产物：build/kexts/AlienACPIProbe.kext
# 说明：本探针只做 GOPS 只读，不暴露 UserClient、不调 SWUV、不接 App。
#       真机加载/回读步骤见同目录 README.md。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

KEXT_NAME="AlienACPIProbe"
PROJ="Kexts/${KEXT_NAME}/AlienACPIProbe.xcodeproj"
DD="build/kexts/.derivedData"
OUT="build/kexts/${KEXT_NAME}.kext"

rm -rf "$OUT" "$DD"
mkdir -p build/kexts

echo "=== xcodebuild ${KEXT_NAME} (x86_64) ==="
xcodebuild -project "$PROJ" -scheme "$KEXT_NAME" -configuration Release \
  -derivedDataPath "$DD" \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO

SRC="$DD/Build/Products/Release/${KEXT_NAME}.kext"
cp -R "$SRC" "$OUT"

echo "· ad-hoc 签名（先内联 Mach-O，再 bundle CodeResources）"
codesign --force --sign - "$OUT/Contents/MacOS/${KEXT_NAME}"
codesign --force --sign - "$OUT"

echo "· 校验"
plutil -lint "$OUT/Contents/Info.plist"
kextlibs "$OUT" | grep -E 'IOACPIFamily|kpi'
file "$OUT/Contents/MacOS/${KEXT_NAME}"

rm -rf "$DD"
echo "完成：${OUT}"
