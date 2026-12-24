#!/bin/bash
# 安妮播放器 Lite · iOS 版 —— 模拟器构建
#
# 用法：
#   ./ios/build-sim.sh            # 构建 Debug（模拟器）
#   SIM_LAUNCH=1 ./ios/build-sim.sh   # 构建 + 启动到已开机的模拟器
#   ./ios/build-sim.sh Release    # 指定构建配置，默认 Debug
#
# 产物：
#   build/ios/Build/Products/<Config>-iphonesimulator/AnniePlayer.app
#
# 前置：Xcode（不是只有 Command Line Tools）、xcodegen
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IOS="$ROOT/ios"
PROJ="$IOS/AnniePlayerIOS.xcodeproj"
CONFIG="${1:-Debug}"
DD="$ROOT/build/ios"

[ -d "/Applications/Xcode.app" ] || echo "⚠️ 没找到 /Applications/Xcode.app —— xcodebuild 可能只有 CLT，构建会失败"
command -v xcodegen >/dev/null || { echo "❌ 缺少 xcodegen（brew install xcodegen）"; exit 1; }

# 工程不存在（或源码里新增了 .swift 文件后）就重新生成
if [ ! -d "$PROJ" ] || [ "${REGEN:-0}" = "1" ]; then
  echo "=== 生成 Xcode 工程（xcodegen）==="
  ( cd "$IOS" && xcodegen generate )
fi

echo "=== 构建 $CONFIG · iphonesimulator ==="
xcodebuild \
  -project "$PROJ" \
  -scheme AnniePlayerIOS \
  -configuration "$CONFIG" \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO \
  build

APP="$DD/Build/Products/${CONFIG}-iphonesimulator/AnniePlayer.app"
if [ ! -d "$APP" ]; then
  echo "❌ 构建产物不存在: $APP"
  exit 1
fi
echo ""
echo "✅ 产物: $APP"
echo "   web 资源: $(du -sh "$APP/web" 2>/dev/null | cut -f1 || echo '⚠️ 缺失 ！')"

if [ "${SIM_LAUNCH:-0}" = "1" ]; then
  DEVICE_ID="$(xcrun simctl list devices booted -j | python3 -c 'import sys,json;d=json.load(sys.stdin)["devices"];print(next((x["udid"] for v in d.values() for x in v if x["state"]=="Booted"),""))')"
  if [ -z "$DEVICE_ID" ]; then
    echo "⚠️ 没有已开机的模拟器（先在 Xcode 或 Simulator.app 里开一个），跳过安装"
  else
    echo "=== 安装并启动到模拟器 $DEVICE_ID ==="
    xcrun simctl install "$DEVICE_ID" "$APP"
    xcrun simctl launch --console-pty "$DEVICE_ID" com.annie.player.ios
  fi
fi
