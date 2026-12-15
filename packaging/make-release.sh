#!/bin/bash
# 打包发布产物：每个版本单独一个目录 dist/release/<版本>/，内含 TermHarbor-v<版本>.zip、.dmg 与 SHA256SUMS.txt。
# 版本号取自 packaging/Info.plist；先运行 build-app.sh 构建并验证应用。
# 已发布的版本不可覆盖：该版本目录已存在时直接退出，不构建、不改动任何文件。
# 发布新版本前先在 packaging/Info.plist 中提高 CFBundleShortVersionString。
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$ROOT/packaging/Info.plist")"
REL="$ROOT/dist/release/$VERSION"
if [ -e "$REL" ]; then echo "版本 $VERSION 已发布（$REL 已存在），拒绝覆盖。" >&2; exit 1; fi
"$ROOT/packaging/build-app.sh" >/dev/null
APP="$ROOT/dist/app.noindex/TermHarbor.app"
codesign --verify --strict "$APP"
mkdir -p "$REL"
ditto -c -k --keepParent "$APP" "$REL/TermHarbor-v$VERSION.zip"
STAGE="$(mktemp -d "$ROOT/dist/.dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "TermHarbor $VERSION" -srcfolder "$STAGE" -format UDZO -ov "$REL/TermHarbor-v$VERSION.dmg" >/dev/null
hdiutil verify "$REL/TermHarbor-v$VERSION.dmg" >/dev/null
(cd "$REL" && shasum -a 256 "TermHarbor-v$VERSION".zip "TermHarbor-v$VERSION".dmg > SHA256SUMS.txt)
cat "$REL/SHA256SUMS.txt"
