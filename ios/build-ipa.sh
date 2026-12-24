#!/bin/bash
# 安妮播放器 Lite · iOS 版 —— 打未签名 IPA
#
# 用法：
#   ./ios/build-ipa.sh [版本号]        # 默认 1.0.0
#
# 产物：
#   dist/安妮播放器-iOS-<版本>-unsigned.ipa
#
# 说明：
#   · 产物是**未签名** IPA，不能直接双击安装；
#     需要用 Sideloadly / AltStore / Xcode（自己的开发者证书）自签后装真机。
#   · 需要 Xcode（真实 SDK，不是只有 CLT）。CODE_SIGNING_ALLOWED=NO 保证无证书也能打出包。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IOS="$ROOT/ios"
PROJ="$IOS/AnniePlayerIOS.xcodeproj"
VERSION="${1:-1.0.0}"
SAFE_VER="$(echo "$VERSION" | tr -cd '0-9A-Za-z.-')"
DD="$ROOT/build/ios-ipa"
DIST="$ROOT/dist"

[ -d "/Applications/Xcode.app" ] || echo "⚠️ 没找到 /Applications/Xcode.app —— xcodebuild 可能只有 CLT，构建会失败"
command -v xcodegen >/dev/null || { echo "❌ 缺少 xcodegen（brew install xcodegen）"; exit 1; }

if [ ! -d "$PROJ" ] || [ "${REGEN:-0}" = "1" ]; then
  echo "=== 生成 Xcode 工程（xcodegen）==="
  ( cd "$IOS" && xcodegen generate )
fi

echo "=== 构建 Release · iphoneos（不签名）==="
xcodebuild \
  -project "$PROJ" \
  -scheme AnniePlayerIOS \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DD" \
  MARKETING_VERSION="$SAFE_VER" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  build

APP="$DD/Build/Products/Release-iphoneos/AnniePlayer.app"
if [ ! -d "$APP" ]; then
  echo "❌ 构建产物不存在: $APP"
  exit 1
fi
[ -d "$APP/web" ] || { echo "❌ bundle 内缺 web/ 资源（检查 project.yml 的 folder reference）"; exit 1; }

echo "=== 组装 Payload ==="
STAGE="$ROOT/build/ipa-stage"
rm -rf "$STAGE"; mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
# 顺带塞进许可证（GPL-3.0 合规）
if [ -f "$ROOT/LICENSE" ]; then
  cp "$ROOT/LICENSE" "$STAGE/Payload/AnniePlayer.app/LICENSE.txt" || true
fi

mkdir -p "$DIST"
OUT="$DIST/安妮播放器-iOS-${SAFE_VER}-unsigned.ipa"
rm -f "$OUT"
( cd "$STAGE" && zip -qry "$OUT" Payload )

echo ""
echo "✅ IPA: ${OUT}（$(du -h "${OUT}" | cut -f1)）"
echo "   ⚠️ 未签名：真机安装需要自签（Sideloadly / AltStore / 自己的开发者证书）"
echo "   ⚠️ 免费证书 7 天过期，付费开发者证书 1 年；企业证书另说"
