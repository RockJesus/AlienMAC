#!/usr/bin/env bash
# AlienMAC 免 Xcode 构建：只用 Command Line Tools 的 swiftc，一条命令出 .app + .dmg + .zip
#
# 用法：
#   scripts/build-clt.sh              # 全量编译并打包
#   scripts/build-clt.sh --no-dmg     # 只出 .app（调试用，快一点）
#
# 不需要 Xcode、不需要 xcodegen、不需要 xcodebuild。
# 产物落在 build/：AlienMAC.app / AlienMAC-<版本>.dmg / AlienMAC-<版本>.app.zip
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP="build/AlienMAC.app"
BIN="build/AlienMAC-bin"

if ! command -v swiftc >/dev/null 2>&1; then
    echo "找不到 swiftc：先装 Command Line Tools（xcode-select --install）" >&2
    exit 1
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)
echo "=== 免 Xcode 构建 AlienMAC $VERSION ==="

mkdir -p build

SWIFT_FILE_COUNT=$(find Sources -name '*.swift' | wc -l | tr -d ' ')
echo "· 编译 ${SWIFT_FILE_COUNT} 个源文件（universal: arm64 + x86_64, macOS 12.0）"

# 通用二进制：分别为每个架构编译，再用 lipo 合并；部署目标与 project.yml 一致为 macOS 12.0。
ARCHS=("arm64" "x86_64")
TARGET_MIN="macos12.0"
FRAMEWORKS=(-framework IOKit -framework CoreFoundation -framework Carbon -framework Network -framework WebKit \
  -framework CryptoKit -framework AudioToolbox -framework AVFoundation)
ARCH_BINS=()
for arch in "${ARCHS[@]}"; do
  echo "· 编译 $arch"
  arch_bin="build/bin-${arch}"
  find Sources -name '*.swift' -not -path 'Sources/Helpers/FanHelper/*' -print0 \
    | xargs -0 swiftc -O -wmo \
        -target "${arch}-apple-${TARGET_MIN}" \
        "${FRAMEWORKS[@]}" \
        -o "$arch_bin"
  ARCH_BINS+=("$arch_bin")
done

echo "· 合并 universal 主二进制"
lipo -create "${ARCH_BINS[@]}" -o "$BIN"
rm -f "${ARCH_BINS[@]}"

echo "· 组装 app 包"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AlienMAC"

# 提权 root helper（AlienMACFanHelper）：独立 universal 二进制，随包放进 Contents/MacOS。
# 主 App 经 osascript 提权拉起它执行 SMC 写档 / NVRAM 标记；不进主二进制 target。
HELPER_NAME="AlienMACFanHelper"
# 源文件用 glob 取，跟 project.yml 里的 AlienMACFanHelper target 同口径；
# 再往目录里加文件不用改脚本（写死列表时漏过一次）。
HELPER_SRC=()
while IFS= read -r f; do HELPER_SRC+=("$f"); done < <(find Sources/Helpers/FanHelper -name '*.swift' | sort)
if [ "${#HELPER_SRC[@]}" -eq 0 ]; then
  echo "找不到 Sources/Helpers/FanHelper/*.swift" >&2
  exit 1
fi
HELPER_ARCH_BINS=()
for arch in "${ARCHS[@]}"; do
  echo "· 编译 helper $arch"
  helper_arch_bin="build/helper-${arch}"
  swiftc -O \
      -target "${arch}-apple-${TARGET_MIN}" \
      -framework IOKit -framework CoreFoundation \
      "${HELPER_SRC[@]}" \
      -o "$helper_arch_bin"
  HELPER_ARCH_BINS+=("$helper_arch_bin")
done
lipo -create "${HELPER_ARCH_BINS[@]}" -o "$APP/Contents/MacOS/$HELPER_NAME"
rm -f "${HELPER_ARCH_BINS[@]}"
chmod +x "$APP/Contents/MacOS/$HELPER_NAME"

# Info.plist 里的 $(BUILD_SETTING) 由 Xcode 展开，CLT 路径下自己替换掉
sed -e 's/$(DEVELOPMENT_LANGUAGE)/zh-Hans/g' \
    -e 's/$(EXECUTABLE_NAME)/AlienMAC/g' \
    -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.alienmac.AlienMAC/g' \
    -e 's/$(PRODUCT_NAME)/AlienMAC/g' \
    Resources/Info.plist > "$APP/Contents/Info.plist"

for f in Resources/*; do
    base=$(basename "$f")
    case "$base" in
        Info.plist|AlienMAC.entitlements) continue ;;
    esac
    cp -R "$f" "$APP/Contents/Resources/"
done

printf 'APPL????' > "$APP/Contents/PkgInfo"

# 优先用本机固定的自签身份（scripts/make-signing-cert.sh 生成），
# 这样每次重编译的「身份」不变，辅助功能/输入监控的授权不会失效。
# 没有证书、或显式 ALIENMAC_SIGN=adhoc 时，退回 ad-hoc 签名。
SIGN_ID="${ALIENMAC_SIGN_ID:-AlienMAC Dev}"

# 先单独签 helper 独立可执行，再签整个 app；否则 --deep 校验时
# 会把未签名的 helper 判为 “code object is not signed at all”。
HAVE_CERT=0
if security find-certificate -c "${SIGN_ID}" -Z "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
  HAVE_CERT=1
fi

sign_helper() {
  if [ "${ALIENMAC_SIGN:-}" != "adhoc" ] && [ "$HAVE_CERT" = "1" ]; then
    codesign --force --sign "${SIGN_ID}" "$APP/Contents/MacOS/$HELPER_NAME" 2>/dev/null \
      || codesign --force --sign - "$APP/Contents/MacOS/$HELPER_NAME"
  else
    codesign --force --sign - "$APP/Contents/MacOS/$HELPER_NAME"
  fi
}
sign_helper

# 没有固定身份就悄悄退回 ad-hoc，等于把两台机器的辅助功能授权一起废掉，
# 而且下次打开 App 才发现「开关明明开着却不能用」。宁可直接失败。
if [ "$HAVE_CERT" = "0" ] && [ "${ALIENMAC_SIGN:-}" != "adhoc" ]; then
    echo "✗ 找不到签名身份「${SIGN_ID}」。"
    echo "  直接用 ad-hoc 签会把已授予的辅助功能权限全部作废（cdhash 每次都变）。"
    echo "  先执行：scripts/make-signing-cert.sh"
    echo "  确认要 ad-hoc 才继续：ALIENMAC_SIGN=adhoc scripts/build-clt.sh"
    exit 1
fi

if [ "${ALIENMAC_SIGN:-}" = "adhoc" ]; then
    echo "· 签名（ad-hoc，显式要求；权限每次重编后会失效）"
    codesign --force --sign - "$APP"
else
    echo "· 签名（本机自签身份「${SIGN_ID}」）"
    if ! codesign --force --sign "${SIGN_ID}" "$APP" 2>/dev/null; then
        echo "✗ 自签签名失败。首次使用私钥请在钥匙串弹框点「始终允许」，再重试。"
        echo "  不要退回 ad-hoc：那会让两台的辅助功能授权立即失效。"
        exit 1
    fi
fi
codesign --verify "$APP"

if [ "${1:-}" = "--no-dmg" ]; then
    echo "完成：${APP}（$(du -sh "$APP" | cut -f1)）"
    exit 0
fi

echo "· 打 dmg / zip"
rm -f "build/AlienMAC-$VERSION.dmg" "build/AlienMAC-$VERSION.app.zip"
hdiutil create -quiet -volname AlienMAC -srcfolder "$APP" -ov -format UDZO "build/AlienMAC-$VERSION.dmg"
ditto -c -k --keepParent "$APP" "build/AlienMAC-$VERSION.app.zip"

echo "完成："
ls -l "build/AlienMAC-$VERSION.dmg" "build/AlienMAC-$VERSION.app.zip" | awk '{print "  " $9 "  " $5 " B"}'
