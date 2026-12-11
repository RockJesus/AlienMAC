#!/usr/bin/env bash
# 生成一张本机专用的自签代码签名证书，让每次重编译后的「辅助功能/输入监控」授权不再失效。
#
# 背景：用 ad-hoc 签名（codesign -s -）时每次编译 cdhash 都变，macOS 的 TCC 会当成新程序，
# 之前点开的辅助功能授权就失效了。换成固定的自签身份后，重编多少次都还是同一个「程序身份」。
#
# 用法：
#   scripts/make-signing-cert.sh
# 重复跑是安全的：已有同名证书时会直接跳过。
set -euo pipefail

CN="AlienMAC Dev"
KC="$HOME/Library/Keychains/login.keychain-db"
WORK="/tmp/alienmac-signing"

if security find-certificate -c "$CN" -Z "$KC" >/dev/null 2>&1; then
    echo "已存在证书「${CN}」，跳过生成。"
    exit 0
fi

mkdir -p "$WORK"
cd "$WORK"

echo "· 生成自签证书（10 年，仅 codeSigning 用途）"
openssl req -x509 -newkey rsa:2048 -keyout key.pem -out cert.pem -days 3650 -nodes \
    -subj "/CN=$CN/O=AlienMAC/OU=Local Dev" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -addext "basicConstraints=critical,CA:false" >/dev/null 2>&1

# OpenSSL 3 默认用 AES-256 + SHA-256 做 PKCS#12 的 MAC，macOS 的 Security 框架读不了
# （会报 MAC verification failed）。这里统一输出成老式 SHA1/3DES 的 PKCS#12。
OPENSSL_LEGACY=()
if openssl version | grep -qE "OpenSSL 3|OpenSSL 4"; then
    OPENSSL_LEGACY=(-legacy -macalg sha1 -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES)
fi
openssl pkcs12 -export ${OPENSSL_LEGACY[@]+"${OPENSSL_LEGACY[@]}"} -inkey key.pem -in cert.pem \
    -out am.p12 -passout pass:amdev -name "$CN"

echo "· 导入登录钥匙串"
security import am.p12 -k "$KC" -P amdev -T /usr/bin/codesign >/dev/null
rm -f am.p12 key.pem

echo "· 放行 codesign 使用私钥（需要登录密码）"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "" "$KC" >/dev/null 2>&1 || \
    echo "  跳过：钥匙串密码不是空串，请手动执行 security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k <登录密码> ~/Library/Keychains/login.keychain-db"

cat <<'TIP'

完成。首次用它签名时，系统可能弹一次
「codesign 想要使用您钥匙串中的密钥 "am" 进行签名」，
输入登录密码并点「始终允许」，之后就不会再问了。
TIP
