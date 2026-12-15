#!/bin/bash
# 构建 TermHarbor.app（本地使用，ad-hoc 签名，无需开发者账号）。
# 用法：packaging/build-app.sh [输出目录]   → 产物 <输出目录>/app.noindex/TermHarbor.app（默认 dist/）
#      验证构建时传入其他目录，避免替换 dist/ 中与已发布版本一致的应用。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$ROOT/core"
OUT="${1:-$ROOT/dist}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
# 应用放在 app.noindex/ 中：Spotlight / 启动台不收录，搜索时只出现 /Applications 中安装的那一个。
mkdir -p "$OUT/app.noindex"
APP="$OUT/app.noindex/TermHarbor.app"

cd "$CORE"
# --disable-sandbox：只关闭 SwiftPM 自身编译 manifest 时的 sandbox-exec（在已处于沙箱的终端中无法嵌套）。
swift build -c release --disable-sandbox --product TermHarbor
swift build -c release --disable-sandbox --product termharbor-launch
BIN="$(swift build -c release --disable-sandbox --show-bin-path)"

# 先在同一文件系统的临时目录完整组装、签名并验证；全部成功后才替换旧包。任何一步失败，旧的 TermHarbor.app 保持不变。
STAGE="$(mktemp -d "$OUT/.build-app.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
NEW="$STAGE/TermHarbor.app"
mkdir -p "$NEW/Contents/MacOS" "$NEW/Contents/Resources"
cp "$ROOT/packaging/Info.plist" "$NEW/Contents/Info.plist"
mkdir -p "$NEW/Contents/Resources/Licenses"
cp "$ROOT/LICENSE" "$NEW/Contents/Resources/Licenses/TermHarbor.txt"
cp "$CORE/.build/checkouts/SwiftTerm/LICENSE" "$NEW/Contents/Resources/Licenses/SwiftTerm.txt"
# 界面文字的本地化表（程序内只写英文键，见 core/Sources/TermHarborApp/L10n.swift）。
cp -R "$ROOT/packaging/zh-Hant.lproj" "$NEW/Contents/Resources/"
# 应用图标：新格式（Assets.car，与 Terminal 相同，由 macOS 统一加圆角）加兼容用的 AppIcon.icns。
# 由 packaging/icon/make-icon.sh 从 AppIcon-full.svg 生成（需要 Xcode），这里只复制已生成的结果。
cp "$ROOT/packaging/icon/compiled/Assets.car" "$ROOT/packaging/icon/compiled/AppIcon.icns" "$NEW/Contents/Resources/"
plutil -replace CFBundleIconName -string AppIcon "$NEW/Contents/Info.plist"
for f in TermHarbor termharbor-launch; do
  [ -x "$BIN/$f" ] || { echo "缺少构建产物：$BIN/$f" >&2; exit 1; }
  cp "$BIN/$f" "$NEW/Contents/MacOS/"
done
chmod 755 "$NEW/Contents/MacOS/"*

codesign --force --sign - --timestamp=none "$NEW/Contents/MacOS/termharbor-launch"
codesign --force --sign - --timestamp=none "$NEW"
codesign --verify --strict --verbose=1 "$NEW"
plutil -lint "$NEW/Contents/Info.plist" >/dev/null

# 替换：旧包先改名保留，新包就位后再删除旧包。
if [ -e "$APP" ]; then mv "$APP" "$STAGE/previous.app"; fi
mv "$NEW" "$APP"
echo "$APP"
