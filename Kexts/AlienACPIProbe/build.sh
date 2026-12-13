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
ARCH="x86_64"
TARGET_MIN="macos12.0"
OUT="build/kexts/${KEXT_NAME}.kext"
SRC="Kexts/${KEXT_NAME}/src/${KEXT_NAME}.cpp"
PLIST="Kexts/${KEXT_NAME}/Info.plist"

SDK="$(xcrun --sdk macosx --show-sdk-path)"
KHEAD="${SDK}/System/Library/Frameworks/Kernel.framework/Versions/A/Headers"

if [ ! -d "$KHEAD" ]; then
    echo "找不到内核头目录：$KHEAD" >&2
    exit 1
fi

echo "=== 构建 ${KEXT_NAME} (${ARCH}) ==="
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS"

echo "· 编译内核对象"
clang++ -c -x c++ -arch "$ARCH" -mkernel \
    -fno-common -fno-exceptions -fno-rtti -DKERNEL=1 \
    -I "$KHEAD" \
    -target "${ARCH}-apple-${TARGET_MIN}" \
    "$SRC" -o "$OUT/Contents/MacOS/${KEXT_NAME}.o"

echo "· 链接 kext bundle"
ld -arch "$ARCH" -kext -undefined suppress -flat_namespace \
    -o "$OUT/Contents/MacOS/${KEXT_NAME}" \
    "$OUT/Contents/MacOS/${KEXT_NAME}.o"
rm -f "$OUT/Contents/MacOS/${KEXT_NAME}.o"

echo "· 组装 bundle"
cp "$PLIST" "$OUT/Contents/Info.plist"
printf 'KMET????' > "$OUT/Contents/PkgInfo"

echo "· ad-hoc 签名（真机未签名 kext 依赖 amfi 放行，与 App 链路一致）"
codesign --force --sign - "$OUT"

echo "· 校验"
plutil -lint "$OUT/Contents/Info.plist"
file "$OUT/Contents/MacOS/${KEXT_NAME}"

echo "完成：${OUT}"
