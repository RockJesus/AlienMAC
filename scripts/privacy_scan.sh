#!/usr/bin/env bash
# 仓库脱敏自检：令牌、私网 IP、邮箱、手机号、绝对用户路径、私有子域名、私钥。
# 只扫描 git 跟踪的文本文件；图片/视频单独看元数据。
set -uo pipefail
cd "$(dirname "$0")/.."

FAIL=0
scan() {
  local label="$1" pattern="$2"
  local hits
  hits=$(git ls-files -z \
    | grep -zvE '\.(png|icns|mp4|app)$' \
    | xargs -0 grep -nIE "$pattern" 2>/dev/null \
    | grep -vE 'shields\.io|apple\.com/DTDs|https://rockjesus\.cn|作者博客|github\.com/RockJesus|com\.alienmac|removeObject|set\(password|对方 IP，例如 192\.168\.1\.23|127\.0\.0\.1' || true)
  if [ -n "$hits" ]; then
    echo "❌ $label"
    echo "$hits" | sed 's/^/   /'
    FAIL=1
  else
    echo "✅ $label"
  fi
}

scan "GitHub / 云厂商令牌" 'ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{12,}|xox[baprs]-[A-Za-z0-9-]{10,}|sk-[A-Za-z0-9]{20,}'
scan "私钥文件头" '-----BEGIN [A-Z ]*PRIVATE KEY-----'
scan "邮箱地址" '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
# 只查真正可能暴露网络拓扑的地址：私网 / 回环 / 链路本地。
# 原来的全量 IPv4 正则会命中 AWCC 版本号（1.0.0.0、6.14.20.0 这类），把门禁刷成永远失败，
# 真出事时反而看不出来。
OCT='(25[0-5]|2[0-4][0-9]|1?[0-9]{1,2})'
scan "私网 / 本机 IPv4" "\b(10\.(${OCT}\.){2}${OCT}|192\.168\.(${OCT}\.){2}${OCT}|172\.(1[6-9]|2[0-9]|3[01])\.(${OCT}\.){2}${OCT}|127\.0\.0\.1|169\.254\.(${OCT}\.){2}${OCT})\b"
scan "硬编码 HA 主机 / 账号" '\b(host|username)\s*=\s*"[^"]{3,}"'
scan "手机号" '\b1[3-9][0-9]{9}\b'
scan "绝对用户路径" '/Users/[A-Za-z0-9._-]+|/home/[A-Za-z0-9._-]+|[A-Za-z]:\\\\Users\\\\'
scan "私有子域名" '(ha|fn|dyc|[a-z0-9-]+)\.rockjesus\.cn'
scan "MQTT 明文密码落盘" 'defaults\.set\([^)]*AlienMAC\.haPass'

# 图片：二进制里可能残留导出时的本机路径
IMG_HITS=""
while IFS= read -r f; do
  [ -z "$f" ] && continue
  if grep -aqE '/Users/[A-Za-z0-9._-]+|/home/[A-Za-z0-9._-]+' "$f"; then
    IMG_HITS="${IMG_HITS}   $f: 内嵌本机路径"$'\n'
  fi
done < <(git ls-files | grep -iE '\.(jpg|jpeg|png|heic|tiff)$')
if [ -n "$IMG_HITS" ]; then
  echo "❌ 图片内嵌本机路径"
  printf '%s' "$IMG_HITS"
  FAIL=1
else
  echo "✅ 图片内嵌本机路径"
fi

# 图片元数据：作者 / 版权 / 来源 / GPS 可能带出设备主人信息
img_meta() {
  if command -v exiftool >/dev/null 2>&1; then
    # UserComment: Screenshot 是 macOS 系统截图自动写入的默认值，不含任何可识别的
    # 作者/设备信息；不去掉它，仓库里每张截图都会把门禁刷成永远失败。
    exiftool -s -Artist -Copyright -Creator -OwnerName -GPSLatitude -GPSLongitude -UserComment "$1" 2>/dev/null \
      | awk -F': ' 'NF>1 && $2!="" && $2!="-"' \
      | grep -vE '^UserComment *: *Screenshot *$'
  elif command -v mdls >/dev/null 2>&1; then
    mdls -name kMDItemAuthors -name kMDItemCopyright -name kMDItemWhereFroms "$1" 2>/dev/null \
      | grep -vE '= \(null\)|= \(\)|^$'
  fi
}
if command -v exiftool >/dev/null 2>&1 || command -v mdls >/dev/null 2>&1; then
  META_HITS=""
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    m=$(img_meta "$f")
    [ -n "$m" ] && META_HITS="${META_HITS}   $f: ${m}"$'\n'
  done < <(git ls-files | grep -iE '\.(jpg|jpeg|png|heic|tiff)$')
  if [ -n "$META_HITS" ]; then
    echo "❌ 图片元数据（作者 / 版权 / 来源 / GPS）"
    printf '%s' "$META_HITS"
    FAIL=1
  else
    echo "✅ 图片元数据（作者 / 版权 / 来源 / GPS）"
  fi
else
  echo "⏭  跳过图片元数据检查（本机既无 exiftool 也无 mdls，CI 环境正常跳过）"
fi

# 构建产物：本机用户名会被编进编译路径，发布前必须干净
APP_BIN="build/AlienMAC.app/Contents/MacOS/AlienMAC"
if [ -f "$APP_BIN" ]; then
  BIN_HITS=$(grep -aohE '/Users/[A-Za-z0-9._-]+' "$APP_BIN" 2>/dev/null | sort -u | head -5)
  if [ -n "$BIN_HITS" ]; then
    echo "❌ 构建产物内嵌本机路径"
    printf '%s\n' "$BIN_HITS" | sed 's/^/   /'
    FAIL=1
  else
    echo "✅ 构建产物内嵌本机路径"
  fi
else
  echo "⏭  跳过构建产物检查（无 $APP_BIN，CI 中正常跳过）"
fi

if [ "$FAIL" -ne 0 ]; then
  echo ""
  echo "脱敏自检未通过：请删掉命中内容后重试。"
  exit 1
fi
echo ""
echo "全部通过。"
