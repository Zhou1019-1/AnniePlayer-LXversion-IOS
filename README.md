# 安妮播放器 iOS（AnniePlayer · LXversion）

安妮播放器的 iOS 原生版本（Swift + UIKit），前端资源与音源协议兼容洛雪音乐（LX Music）自定义音源。
版本：**v1.0.0（正式版）**，可覆盖升级旧版「安妮播放器 0.2.x」（同一 Bundle ID，数据保留） · Bundle ID：`com.annie.player.ios` · 最低系统：iOS 18.0 · 架构：arm64

## 安装说明

发布的 `annie-player-ios-arm64-1.0.0.ipa` 是**未签名**包，不能直接双击安装：

1. 使用 **Sideloadly / AltStore / 爱思助手** 或 Xcode 自签并安装到自己的 iPhone（需要 Apple ID）；
2. 或克隆本仓库，用 Xcode 打开 `ios/AnniePlayerIOS.xcodeproj`，将 Team 改成你自己的开发者账号，连真机运行（会自动签名）；
3. 免费 Apple ID 签名的证书 7 天过期需重签，付费开发者账号 1 年。

> 首次打开如果提示“未受信任的开发者”，去 设置 → 通用 → VPN 与设备管理 信任对应证书。

## 功能

- 主页（AM 风格陈列）：专属精选推荐（随机打乱 + 活动/主题热推卡）、最近播放、为你推荐、最新发行、新歌速递、精选歌单、心情主场、唱作人、专属电台、喜爱的艺人、音乐回忆
- 搜索：搜索框 + 分类卡片网格（50 个分类）→ 独立分类页（专辑推荐/歌单/新歌/新发布专辑/精选艺人）
- 新发现：为你发现、新歌精选、新近发布、精选歌单、区域热门、风格行
- 播放页：封面 / 歌词（MelismaKit 逐字歌词）/ 队列 / 音量 / 隔空播放（AVRoutePickerView）
- 资料库：已下载、我已经喜欢、歌单（多选删除、滑动选择）
- 分类页按网易云「标签」数据（不走关键词搜索）
- 音源：内置洛雪音源（1010 音源）+ 自定义洛雪音源导入（本地 / URL）+ 多源取流兜底
- 远程热更新：主页活动卡 / 定时主题（`remote-config.json`，改 JSON 即生效，不用重打 IPA）
- 多平台账号（网易云 / QQ / 酷我 / 酷狗）：设置 → 账号，可网页登录或填 Cookie
- 浅色/深色适配、动态歌词、本地音频特征分析（BPM / 能量 / 明亮度）

## 已知限制

- 未签名：需要自签安装
- 在线音源依赖第三方洛雪脚本，可能随时失效；VIP / 版权歌曲可能拿不到直链
- Qobuz 需要网络代理，且登录依赖 Qobuz 官方接口（app_id/app_secret 会从 play.qobuz.com 自动提取）
- 网易云/QQ 等平台账号目前只做了登录凭据保存，尚未接入推荐画像

## 从源码构建

需要 macOS + Xcode 15 以上（项目用 iOS 18 SDK）：

```bash
# 生成工程（如已存在可跳过；会保留 MelismaKit 依赖）
cd ios && xcodegen generate && cd ..
# 未签名 IPA（输出到 dist/）
bash ios/build-ipa.sh 1.0.0
```

MelismaKit 依赖：`https://github.com/kmgcc/melismakit.git`（≥1.0.0）。

## 许可证

- 本项目：代码以 **GPL-3.0** 开源（见 LICENSE）
- 第三方：
  - **MelismaKit** — AGPL-3.0-only（歌词渲染组件），源码：https://github.com/kmgcc/melismakit
  - **lx-music-desktop** — Apache-2.0（前端 / 音源协议，见 THIRDPARTY/lx-music-desktop/）
  - 内置音源脚本 **1010🎵音源（手机版）v2.1.0** — MIT，作者 Lincoln，来源：https://github.com/Lingeng27/lx-music-1010-source
- 本项目不提供任何音乐资源，音源来自公开的第三方接口，仅供学习交流使用。

## 致谢

- 原版 Windows 安妮播放器：**无敌章鱼哥** 出品 · 交流 QQ 群 1023637098
- 洛雪音乐（LX Music）社区的音源协议与脚本作者
- MelismaKit 作者
