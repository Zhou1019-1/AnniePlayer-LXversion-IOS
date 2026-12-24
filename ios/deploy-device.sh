#!/bin/bash
# 安妮播放器 Lite · iOS —— 真机部署（走你的 Apple ID / 个人团队签名）
#
# 前置（一次性）：
#   1. iPhone 打开「开发者模式」：设置 → 隐私与安全性 → 开发者模式 → 打开 → 重启
#   2. Xcode → Settings… → Accounts → + → 登录 Apple ID（免费账号即可）
#   3. iPhone 解锁，弹「信任此电脑」时点信任
#
# 用法：
#   ./ios/deploy-device.sh                 # 自动找唯一连接的 iPhone
#   UDID=00008150-xxxx ./ios/deploy-device.sh
#   TEAM=ABCDE12345 ./ios/deploy-device.sh # 手动指定团队（自动找不到时）
#
# 说明：
#   · 用 -allowProvisioningUpdates 让 Xcode 自动建证书/描述文件（免费证书 7 天过期）
#   · 装完自动启动；App 在手机上叫「安妮播放器」
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
DD="$ROOT/build/ios-device"

# ---- 1) 找设备 ----
if [ -z "${UDID:-}" ]; then
  # 设备表里第 3 列有时是名字的一部分（如 "OPPO A5 air"），改成按 UDID 格式抓
  # （BSD awk 不支持 {n} 区间量词，所以用 grep -E）
  UDID=$(xcrun devicectl list devices 2>/dev/null \
    | awk '/physical/ && /connected/' \
    | grep -oE '[0-9A-F]{8}-[0-9A-F]{8,16}(-[0-9A-F]{4,12})*' \
    | head -1)
  [ -n "$UDID" ] || { echo "❌ 没找到连接的 iPhone。插好线、解锁屏幕后重试。"; xcrun devicectl list devices 2>/dev/null; exit 1; }
fi
echo "=== 设备 UDID: $UDID ==="

# ---- 2) 找签名团队 ----
if [ -z "${TEAM:-}" ]; then
  # 团队号以工程里为准（Xcode 选过一次团队后会写进 pbxproj / project.yml）
  TEAM=$(grep -o 'DEVELOPMENT_TEAM = [A-Z0-9]*' "$ROOT/ios/AnniePlayerIOS.xcodeproj/project.pbxproj" 2>/dev/null \
    | head -1 | awk '{print $3}')
fi
if [ -z "${TEAM:-}" ]; then
  echo "❌ 工程里没有 DEVELOPMENT_TEAM（先在 Xcode → Signing & Capabilities 选一次团队）"
  exit 1
fi
[ -n "${TEAM:-}" ] || {
  echo "❌ 没找到 Apple 开发证书。"
  echo "   去 Xcode → Settings… → Accounts 登录 Apple ID 后再跑一次。"
  echo "   （已经有团队号可以这样指定：TEAM=ABCDE12345 ./ios/deploy-device.sh）"
  exit 1
}
echo "=== 签名团队: $TEAM ==="

# ---- 3) 构建（自动签名）----
echo "=== 构建 Release · iphoneos（自动签名）==="
xcodebuild -project "$ROOT/ios/AnniePlayerIOS.xcodeproj" \
  -scheme AnniePlayerIOS -configuration Release \
  -destination "id=$UDID" -derivedDataPath "$DD" \
  DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic \
  -allowProvisioningUpdates build 2>&1 \
  | grep -E "error:|warning: .*signing|BUILD SUCCEEDED|BUILD FAILED" | tail -15

APP="$DD/Build/Products/Release-iphoneos/AnniePlayer.app"
[ -d "$APP" ] || { echo "❌ 构建产物不存在：$APP"; exit 1; }
codesign -dv "$APP" 2>&1 | grep -E "Identifier|TeamIdentifier" | head -2

# ---- 4) 装 + 启动 ----
echo "=== 安装到手机 ==="
xcrun devicectl device install app --device "$UDID" "$APP" 2>&1 | tail -5
echo "=== 启动 ==="
xcrun devicectl device process launch --device "$UDID" com.annie.player.v1 2>&1 | tail -3

echo ""
echo "✅ 完成。若手机上提示「不受信任的开发者」，去："
echo "   设置 → 通用 → VPN与设备管理 → 开发者 App → 信任"
echo ""
echo "看实时日志："
echo "   xcrun devicectl device process launch --device $UDID --console com.annie.player.v1"
