#!/bin/bash
# 由 AppIcon-full.svg 生成新格式图标（与 Terminal 相同，macOS 统一加圆角，Finder 小尺寸也不会加灰白底板）：
#   1. 渲染 1024 像素的 AppIcon.icon/Assets/artwork.png；
#   2. 用 Xcode 的 actool 编译成 Assets.car 与兼容用的 AppIcon.icns。
# 用法：packaging/icon/make-icon.sh [输出目录]   默认输出到临时目录，不覆盖仓库中的 compiled/；确认效果后再手动替换。
# 需要完整的 Xcode（Command Line Tools 没有 actool）。日常构建 build-app.sh 只复制 compiled/ 中的结果，不需要 Xcode。
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="${1:-$(mktemp -d)}"
mkdir -p "$OUT"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cp -R "$DIR/AppIcon.icon" "$WORK/"
swift "$DIR/render-png.swift" "$DIR/AppIcon-full.svg" "$WORK/AppIcon.icon/Assets/artwork.png" 1024
xcrun actool "$WORK/AppIcon.icon" --compile "$OUT" --platform macosx --minimum-deployment-target 14.0 \
  --app-icon AppIcon --output-partial-info-plist "$WORK/partial.plist" >/dev/null
cp "$WORK/AppIcon.icon/Assets/artwork.png" "$OUT/artwork.png"
echo "$OUT"
