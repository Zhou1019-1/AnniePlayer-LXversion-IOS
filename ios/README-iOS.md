# 安妮播放器 Lite · iOS 版（工程脚手架）

> ⚠️ **状态：文件已全部落地，但没有任何一行经过 iOS 编译验证。**
> 开发机目前只有 Command Line Tools、没有 Xcode / iOS SDK，`xcodebuild` 跑不了。
> 文中所有命令都是按标准 Xcode 工程写的，第一次真机/模拟器构建时可能需要小修（见文末「已知假设」）。

## 一、目标与方案

- **单源码**：iOS 与 macOS 共用同一份 `src/*.swift`，平台差异用 `#if os(macOS)` / `#if os(iOS)` 分支。
- **UI 复用**：桌面版前端 `web/`（12MB，含洛雪 ESM 模块）原样打进 iOS bundle，
  由 WKWebView 通过**本地 HTTP 服务**加载（`file://` 下 ES module 会被 CORS 拦）。
- **macOS 构建不受影响**：`./build-dmg.sh` 仍是唯一的 macOS 出包路径，行为不变。

## 二、目录

```
ios/
├── project.yml            # XcodeGen 工程描述（target: AnniePlayerIOS）
├── Info.plist             # iOS 权限/场景/后台播放/ATS/Documents 配置
├── build-sim.sh           # 模拟器构建
├── build-ipa.sh           # 未签名 IPA 打包
└── AnniePlayerIOS.xcodeproj   # 由 xcodegen generate 生成（可重建，不进版本库也行）
src/
├── iOSHost.swift          # 【新增】iOS 宿主：AppDelegate + SceneDelegate + WKWebView + UIDelegate
├── App.swift              # 【改】macOS 部分整段包进 #if os(macOS)；BackgroundBridge 改为跨平台
└── BootOverlay.swift      # 【改】分平台：NSView 版（mac）+ UIView 版（iOS），同名同接口
```

## 三、工程参数

| 项 | 值 |
|---|---|
| Xcode 工程 | `ios/AnniePlayerIOS.xcodeproj` |
| target / scheme | `AnniePlayerIOS` |
| 产物名 | `AnniePlayer.app`（可执行名 `AnniePlayer`） |
| Bundle ID | `com.annie.player.ios` |
| 最低系统 | iOS 15.0 |
| 设备族 | iPhone + iPad（`1,2`） |
| 签名 | 默认 `CODE_SIGNING_ALLOWED=NO`（无证书也能构建/IPA 打包） |
| 前端资源 | `../web` 以 **folder reference** 打进 bundle 根 → 运行时 `Bundle.main.url(forResource: "web")` |

## 四、构建

前置：装好 **Xcode**（不是只有 CLT）+ `brew install xcodegen`。

```bash
cd /Users/moxian/Documents/deepseek-harness/default-workspace/annie-player-lite

# 0) 生成/重建工程（src/ 里新增 .swift 文件后必须重跑，否则新文件不进工程）
cd ios && xcodegen generate && cd ..

# 1) 模拟器构建（产物：build/ios/Build/Products/Debug-iphonesimulator/AnniePlayer.app）
./ios/build-sim.sh

# 1b) 构建并装到已开机的模拟器上跑（日志直接终端输出）
SIM_LAUNCH=1 ./ios/build-sim.sh

# 2) 未签名 IPA（产物：dist/安妮播放器-iOS-1.0.0-unsigned.ipa）
./ios/build-ipa.sh 1.0.0
```

- 未签名 IPA 不能直接装：真机要自签（Sideloadly / AltStore / 自己的开发者证书）。
- 免费证书 7 天过期，删 App 重装；付费开发者证书 1 年。

## 五、iOS 上不可用的功能

延续桌面版实现，但 iOS 系统层面没有对应能力，代码里走**明确失败 / no-op**，不静默假装成功：

| 功能 | iOS 上的行为 |
|---|---|
| 桌面歌词悬浮窗 | 不可用（iOS 没有跨 App 悬浮窗；`dlyrics*` 返回失败/空） |
| 菜单栏托盘图标 | 不可用（iOS 没有菜单栏） |
| 迷你模式窗口 | 不可用（无多窗口；`winMin*` / `mini*` 为 no-op） |
| App 内重启 | 不可用（iOS 禁止自杀重启；`relaunch` 返回失败） |
| 用 ffmpeg 写音频标签 | 不可用（`MediaTagService` 的写标签路径在 iOS 上跳过，只读不吃写） |
| 「在 Finder 中显示」 | 换成系统分享面板 / 文件 App |
| 选择任意目录 | 受限：`UIDocumentPicker` + security-scoped URL，只在本次进程内有效 |

## 六、iOS 侧的加载链路（排查用）

```
IOSAppDelegate.didFinishLaunching   → AVAudioSession = .playback（后台播放）
                                  → beginReceivingRemoteControlEvents（AudioEngine 自注册 command）
IOSSceneDelegate.scene(willConnect) → UIWindow(rootViewController: IOSRootViewController)
IOSRootViewController.viewDidLoad  → bgView（#16181d / #f6f4ef 跟随深浅色）
                                  → WKWebView（Bridge.fullInjectJS + Bridge.messageNames 注册）
                                  → BootOverlayView（原生同色遮罩，防白屏）
                                  → LocalServer.shared.start(rootDir: web/) → http://127.0.0.1:PORT/index.html
WKWebView.didFinish                → Bridge 的 didFinish → 1.5s 后遮罩淡出（前端也会主动调 bootSplashShown）
```

启动日志关键行（Console.app / `simctl launch --console-pty`）：

- `=== AnnieIOS 启动 ===`
- `本地服务: http://127.0.0.1:20123  目录: .../AnniePlayer.app/web`
- `[NAV] ✅ 加载完成 http://127.0.0.1:.../index.html`

## 七、实测记录（2026-11-11，iPhone 18 Pro 模拟器 · iOS 27.2 · Xcode 27.2）

**已验证跑通**（都是实机跑出来的日志/截图，不是推断）：

| 项 | 证据 |
|---|---|
| 模拟器编译 + 启动 | `BUILD SUCCEEDED`，App 在 iPhone 18 Pro 上起来，无崩溃 |
| 本地 HTTP 服务 + WebView 加载 | `[NAV] 开始加载 http://127.0.0.1:PORT/index.html` → `[NAV] ✅ 加载完成` |
| 移动端布局 | 单列 + 抽屉式侧栏（`#ios-drawer-btn` 注入成功）、顶栏压缩、状态栏/安全区正常 |
| 本地播放 | FLAC / M4A 都能播：`engineStatus` 实测 `playing=true`，position 19.4→29.5→39.5 持续推进，duration 260.48s |
| 在线搜索 | `streamSearch({provider:'kw',keywords:'晴天'})` 返回 `total=30 n=30`，首条「晴天 (KTV版伴奏)」周杰伦；`streamSongUrl` 拿到播放地址 |
| 页面导航 | 抽屉 → 在线音乐视图切换正常，平台标签/搜索框/音质选择都在 |
| Release 配置 | Release 构建能跑；已关掉 `ENABLE_DEBUG_DYLIB`，IPA 内无 `*.debug.dylib` / `__preview.dylib` |
| IPA 组装 | `dist/安妮播放器-iOS-1.0.0-unsigned.ipa` 5.7MB，`Payload/AnniePlayer.app` 13MB，arm64 可执行文件，未签名 |
| macOS 回归 | `swiftc -typecheck -target arm64-apple-macosx13.0 src/*.swift` 0 error；macOS 包重打 + 启动实测正常 |

**还没有验证到的**（要真机/交互才能过一遍）：

1. **添加音乐文件夹 / 曲库扫描**：走的是 `UIDocumentPickerViewController`，模拟器里没法脚本点击系统弹窗；
   选完目录后的 security-scoped 授权只在本次会话有效，重启后外部目录读不到（需要 bookmark 持久化，未做）。
2. **写标签**：iOS 只能 m4a/mp4（AVFoundation 导出，且 m4a 会重编码成 AAC）；mp3/flac/wav 明确返回不支持。
3. **桌面歌词 / 迷你模式 / 菜单栏托盘**：iOS 上不实现，调用会返回 `{ok:false, reason:...}`。
4. **后台播放**：Info.plist 的 `UIBackgroundModes=audio` 和 `AVAudioSession=.playback` 都配了，但没实测切后台/锁屏。
5. **App 图标**：暂无 Asset Catalog，装上为系统默认图标。
6. 模拟器上页面首帧加载偏慢（这台 8G 内存的 Mac 同时跑 iOS 27 模拟器时曾出现 60s 超时），
   已在 `IOSNavigationDelegateProxy` 加了 3 次自动重试；真机上预期不明显。

**排障开关**（只在模拟器/调试用，正常启动不受影响）：

```bash
SIMCTL_CHILD_ANNIE_IOS_DEBUG=1 xcrun simctl launch booted com.annie.player.ios   # 每 10s 打印页面状态
SIMCTL_CHILD_ANNIE_IOS_EVAL='JS 代码'  xcrun simctl launch booted com.annie.player.ios   # 页面就绪后执行一段 JS
```

## 八、GPL-3.0 合规

`build-ipa.sh` 会把 `LICENSE` 拷进 `.app`。正式分发时还应把 `THIRDPARTY/` 一并塞进 bundle。
