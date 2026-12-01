#!/usr/bin/env bash
# 从 project.yml 重新生成 AlienMAC.xcodeproj
#
# 用法：scripts/gen-project.sh
#
# 什么时候要跑：新增/删除/改名源文件、改 Resources、改 Targets 之后。
# 不跑的话 Xcode 里的工程文件还是旧的，会报「cannot find type ... in scope」。
# build.sh / create_dmg.sh 会自动跑这一步；直接 open AlienMAC.xcodeproj 前先手动跑一次。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if ! command -v xcodegen >/dev/null 2>&1; then
    echo "找不到 xcodegen：brew install xcodegen（或在 GitHub releases 下 xcodegen.zip 解到 /usr/local/bin）" >&2
    exit 1
fi

echo "· xcodegen $(xcodegen --version 2>/dev/null | tail -1 || echo ok)"
xcodegen generate
echo "✓ AlienMAC.xcodeproj 已按 project.yml 重新生成"
