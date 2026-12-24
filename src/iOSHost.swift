// iOS 宿主：UIApplicationDelegate + SceneDelegate + WKWebView 容器
//
// ⚠️ 2026-11-11 iOS 移植（与 macOS 共用 src/*.swift 的单源码方案）：
//    macOS 窗口/菜单栏/迷你模式全部在 App.swift 的 #if os(macOS) 里；
//    iOS 只保留一条链路：
//      UIApplicationDelegate → SceneDelegate → UIWindow
//        → 根 UIViewController（背景层 + WKWebView + 启动遮罩）
//        → WKWebView 加载 http://127.0.0.1:PORT/index.html
//
//    复用点（与 macOS 完全一致）：
//      · Bridge.fullInjectJS       JS 侧 window.mine 注入脚本
//      · Bridge.messageNames       JS → Swift 消息名
//      · Bridge.shared             WKNavigationDelegate + 全部 185 个方法实现
//      · LocalServer.shared       本地 HTTP 服务（file:// 下 ES module 会被 CORS 拦）
//      · BootOverlayView.shared   启动遮罩（iOS 版在 BootOverlay.swift 的 #if os(iOS)）
//      · BackgroundBridge.shared  网页切主题时同步窗口底色
//
//    iOS 上**没有**：菜单栏、迷你模式、桌面歌词悬浮窗、托盘图标（见 README-iOS.md）。

#if os(iOS)

import UIKit
import WebKit
import AVFoundation
import MediaPlayer

// MARK: - 主题色（与 index.html 的 boot-splash --bs-bg 完全一致）

enum IOSHostTheme {
    /// 深 #16181d / 浅 #f6f4ef
    static func background(for traits: UITraitCollection) -> UIColor {
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0x16 / 255.0, green: 0x18 / 255.0, blue: 0x1d / 255.0, alpha: 1.0)
            : UIColor(red: 0xf6 / 255.0, green: 0xf4 / 255.0, blue: 0xef / 255.0, alpha: 1.0)
    }

    static var currentBackground: UIColor {
        background(for: UITraitCollection.current)
    }
}

// MARK: - AppDelegate

@main
final class IOSAppDelegate: UIResponder, UIApplicationDelegate {

    func applicationWillTerminate(_ application: UIApplication) {
        // 退出 App 时把灵动岛/锁屏实时活动收掉，不然它会一直挂着
        if #available(iOS 16.2, *) { LiveActivityManager.shared.end() }
        NSLog("[LIVE] App 退出，实时活动已结束")
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        NSLog("=== AnnieIOS 启动 ===")

        /* 2026-11-15 用户要求：0.1.2 改动太大，**本次安装一次性清空**旧数据
         *   （设置 / 全部列表 / 主题 / 缓存），避免旧状态和新逻辑打架。
         *   保留：已下载的歌曲、本地曲库里的音频文件（那是用户的东西，不是缓存）。
         *   做法：按版本号打标记，只跑一次；先清原生偏好，再清缓存目录；
         *        网页侧的 localStorage 由 web/m/m.js 开头用同一个标记再清一次。 */
        FirstRunWipe.runIfNeeded()

        // ⚠️ 2026-11-15：下载目录从 Application Support/AnnieMac/Downloads 迁到
        //   Documents/下载（「文件」App 可见 + 跨版本更新保留）。
        //   后台线程跑、幂等；任何一步失败只写 Documents/迁移日志.txt 并保留旧文件，
        //   不影响启动和其它功能。
        StorageMigration.startIfNeeded()

        // 清掉上一次运行残留的实时活动（用户只要系统媒体卡片）
        if #available(iOS 16.2, *) { LiveActivityManager.shared.end() }

        // 音频会话：.playback 才能后台播放 / 锁屏继续
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            NSLog("[AUDIO] AVAudioSession = .playback 已激活")
        } catch {
            NSLog("[AUDIO] ❌ AVAudioSession 配置失败: \(error)")
        }

        // ⚠️ 2026-11-11：别的 App 开始放歌时，系统会给我们发音频中断 → 我们要暂停，
        //    和网易云/QQ 音乐一样（而不是两边一起响）。
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
                guard let info = note.userInfo,
                      let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                switch type {
                case .began:
                    NSLog("[AUDIO] 被其它 App 打断 → 暂停并立刻释放音频会话（否则对面没声音）")
                    Bridge.shared.webView?.evaluateJavaScript(
                        "window.__anniePauseIfPlaying && window.__anniePauseIfPlaying();", completionHandler: nil)
                    // 立刻把会话交还，别等 3 秒：Apple Music 这类应用需要马上拿到输出
                    Task { @MainActor in AudioEngine.shared.deactivateSession() }
                case .ended:
                    NSLog("[AUDIO] 打断结束（保持暂停，等用户自己点播放，避免抢音频）")
                @unknown default: break
                }
            }

        // 锁屏 / 控制中心的播放控制：
        //   AudioEngine 自己已经注册了 MPRemoteCommandCenter 的各个 command（见 AudioEngine.swift），
        //   这里不再重复注册（重复注册会覆盖掉 AudioEngine 的闭包）。
        //   只确保 App 能接收远程控制事件。
        application.beginReceivingRemoteControlEvents()
        NSLog("[AUDIO] 开始接收远程控制事件（控制中心 / 锁屏 / AirPods）")

        return true
    }

    /// 2026-11-18：V1 原生播放页要能真的转到横屏。
    ///   之前转屏只"内容转了、窗口没转"，因为这一步没声明方向（默认只认 Info.plist 的第一项）。
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        .allButUpsideDown
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default Configuration",
                                          sessionRole: connectingSceneSession.role)
        config.delegateClass = IOSSceneDelegate.self
        return config
    }
}

// MARK: - SceneDelegate

final class IOSSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene,
               willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else {
            NSLog("[SCENE] ❌ scene 不是 UIWindowScene: \(scene)")
            return
        }
        let window = UIWindow(windowScene: windowScene)
        window.backgroundColor = IOSHostTheme.background(for: window.traitCollection)
        #if V1_NATIVE
        if ProcessInfo.processInfo.environment["V1_LAB"] == "1" {
            window.rootViewController = V1LabController()
        } else if ProcessInfo.processInfo.environment["V1_LEGACY_SHELL"] == "1" {
            window.rootViewController = V1PlayerController()
        } else {
            window.rootViewController = V1RootController()
        }
        #else
        window.rootViewController = IOSRootViewController()
        #endif
        window.makeKeyAndVisible()
        self.window = window
        NSLog("[SCENE] 窗口已创建 \(window.bounds)")
    }

    /// 灵动岛 / 锁屏卡片里点按钮会走 annie://toggle，回到 App 执行播放/暂停
    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        guard let url = URLContexts.first?.url else { return }
        NSLog("[URL] 收到深链 \(url.absoluteString)")
        let js: String?
        switch url.host ?? "" {
        case "toggle": js = "window.__annieTogglePlay && window.__annieTogglePlay();"
        case "prev":   js = "window.__anniePrev && window.__anniePrev();"
        case "next":   js = "window.__annieNext && window.__annieNext();"
        default:       js = nil
        }
        if let js { Bridge.shared.webView?.evaluateJavaScript(js, completionHandler: nil) }
    }

    /// 进后台且没在播放 → 把音频会话交还系统，别压住别的播放器
    func sceneDidEnterBackground(_ scene: UIScene) {
        if #available(iOS 16.2, *) { LiveActivityManager.shared.end() }
        Task { @MainActor in
            if !AudioEngine.shared.isPlaying { AudioEngine.shared.deactivateSession() }
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        NSLog("[SCENE] sceneDidDisconnect")
    }
}

// MARK: - 转屏「网页已不透明」信号接收器

/// WKUserContentController 会**强引用** script message handler；直接把手 VC 注册进去就会形成
/// 「VC 持 webView → webView 持 controller → controller 持 VC」的环。所以单开一个小对象，
/// 只对 host 持 weak 引用。
final class RotReadyReceiver: NSObject, WKScriptMessageHandler {
    weak var host: IOSRootViewController?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "rotready" else { return }
        host?.handleWebRotReady(message.body)
    }
}

// MARK: - 根视图控制器

final class IOSRootViewController: UIViewController {

    private(set) var webView: WKWebView!
    private let bgView = UIView()
    private let uiProxy = IOSUIDelegateProxy()
    private let navProxy = IOSNavigationDelegateProxy()
    /// 网页 →「转屏后已完全不透明」信号接收器（见下方转屏时间轴测量）
    private let rotReadyReceiver = RotReadyReceiver()
    /// iOS 26+：原生液态玻璃底栏（系统材质，图标用 UIKit 画在上面）
    var glassTabBar: AnyObject?
    /// 2026-11-16 iPad：原生两条栏的宽度约束（iPad 上收窄到 720 居中，手机仍是通栏）
    private var nativeBarWidth: NSLayoutConstraint?
    private var nativePlayerWidth: NSLayoutConstraint?

    override func viewDidLoad() {
        super.viewDidLoad()

        let bg = IOSHostTheme.background(for: traitCollection)
        view.backgroundColor = bg
        // 网页是桌面布局，整体铺满，不引入安全区的额外约束（安全区交给网页 CSS / Lead 的移动适配）
        view.insetsLayoutMarginsFromSafeArea = false

        // 底层背景视图：网页切主题时由 BackgroundBridge 更新成网页给出的具体色
        bgView.translatesAutoresizingMaskIntoConstraints = false
        bgView.backgroundColor = bg
        view.addSubview(bgView)
        NSLayoutConstraint.activate([
            bgView.topAnchor.constraint(equalTo: view.topAnchor),
            bgView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bgView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bgView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        BackgroundBridge.shared.layer = bgView.layer

        // 代理需要强引用（WKWebView 的 delegate 是 weak）
        uiProxy.host = self
        navProxy.host = self

        rotReadyReceiver.host = self
        let web = IOSWebViewFactory.make(uiDelegate: uiProxy, navigationDelegate: navProxy,
                                         extraHandlers: [(rotReadyReceiver, "rotready")])
        if #available(iOS 16.4, *) { web.isInspectable = true }
        /* 2026-11-16 修「点搜索框后整个界面能被上下拖动」：
         *   那是 WKWebView 自己的 scrollView 在响应（键盘弹出/焦点滚动也会带动它）。
         *   我们的界面全部在网页内部的滚动容器里滚，所以直接关掉它。 */
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.showsVerticalScrollIndicator = false
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.topAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        self.webView = web

        // 2026-11-16 验证：iOS 26+ 的公开 API UIGlassEffect（系统真实液态玻璃），
        //   叠在 WKWebView 之上，系统自己折射/模糊下面的网页内容。
        //   ANNIE_GLASS_TEST=1 时底部放一块，供截图对比。
        if ProcessInfo.processInfo.environment["ANNIE_GLASS_TEST"] == "1" {
            if #available(iOS 26.0, *) {
                let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
                glass.translatesAutoresizingMaskIntoConstraints = false
                glass.layer.cornerRadius = 26
                glass.layer.cornerCurve = .continuous
                glass.clipsToBounds = true
                view.addSubview(glass)
                NSLayoutConstraint.activate([
                    glass.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
                    glass.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
                    glass.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
                    glass.heightAnchor.constraint(equalToConstant: 52),
                ])
                NSLog("[GLASS] 系统玻璃已插入（UIGlassEffect .regular）")
            } else {
                NSLog("[GLASS] 本系统没有 UIGlassEffect")
            }
        }

        /* 2026-11-16：原生底栏 + mini player 改成**所有系统都装**。
         *   iOS 26+ 用液态玻璃，老系统（iPadOS 15–18）用标准材料 —— 但图标、配色、
         *   按压/拖动/吸附手感完全一致（主人：「iPad 上没看到同款控件图标/配色/手感」）。 */
        do {
            let bar = IOSGlassTabBar()
            bar.onTap = { [weak self] key in
                self?.webView.evaluateJavaScript("window.__nativeTab && window.__nativeTab('\(key)');",
                                                 completionHandler: nil)
            }
            view.addSubview(bar)
            NSLayoutConstraint.activate([
                bar.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 14),
                bar.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -14),
                bar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
                bar.heightAnchor.constraint(equalToConstant: 52),
            ])
            let bw = bar.widthAnchor.constraint(equalToConstant: 0)
            bw.isActive = true
            nativeBarWidth = bw
            glassTabBar = bar
            GlassBarRegistry.shared.bar = bar

            // 原生玻璃 mini player（在底栏之上，间距 8）
            let player = IOSGlassMiniPlayer()
            player.onPrev = { [weak self] in self?.webView.evaluateJavaScript("window.__nativePrev && window.__nativePrev();", completionHandler: nil) }
            player.onToggle = { [weak self] in self?.webView.evaluateJavaScript("window.__nativeToggle && window.__nativeToggle();", completionHandler: nil) }
            player.onNext = { [weak self] in self?.webView.evaluateJavaScript("window.__nativeNext && window.__nativeNext();", completionHandler: nil) }
            player.onOpen = { [weak self] in self?.webView.evaluateJavaScript("window.__nativeOpenNp && window.__nativeOpenNp();", completionHandler: nil) }
            view.addSubview(player)
            let bottomToBar = player.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -8)
            let bottomToSafe = player.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8)
            bottomToSafe.isActive = false
            NSLayoutConstraint.activate([
                player.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 14),
                player.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -14),
                player.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                player.heightAnchor.constraint(equalToConstant: 64),
                bottomToBar,
            ])
            let pw = player.widthAnchor.constraint(equalToConstant: 0)
            pw.isActive = true
            nativePlayerWidth = pw
            GlassPlayerRegistry.shared.player = player

            /* 2026-11-16 主人：返回键改由网页自己画（原生玻璃切页时消失有延迟），
             *   这里不再安装原生返回键；类留着备查。 */

            /* 下面这两套（原生分段栏 / 原生搜索框）依赖 iOS 26 的玻璃材质，
             *   老系统上仍由网页自绘（见 m.js 的 USE_NATIVE_FLOATS）。 */
            if #available(iOS 26.0, *) {
            /* 原生玻璃分段栏（单曲/歌手/专辑），位置由网页给 */
            let seg = IOSGlassSegmented(labels: ["单曲", "歌手", "专辑"])
            seg.onPick = { [weak self] idx in
                self?.webView.evaluateJavaScript("window.__nativeSeg && window.__nativeSeg(\(idx));", completionHandler: nil)
            }
            view.addSubview(seg)
            GlassSegRegistry.shared.seg = seg

            /* 原生玻璃搜索框（我的 / 在线 两条），位置由网页给 */
            /* 2026-11-16：搜索框 = mine / online 两个独立实例
             *   （常驻半透磨砂 + 聚焦液态玻璃，切页不重建玻璃，共用反而互相打断）。 */
            for scope in ["mine", "online"] {
                let sf = IOSGlassSearchField(scope: scope)
                sf.onText = { [weak self] text in
                    let js = "window.__nativeSearchInput && window.__nativeSearchInput(" +
                             JSStr.quote(scope) + "," + JSStr.quote(text) + ");"
                    self?.webView.evaluateJavaScript(js, completionHandler: nil)
                }
                sf.onReturn = { [weak self] in
                    self?.webView.evaluateJavaScript(
                        "window.__nativeSearchReturn && window.__nativeSearchReturn(" + JSStr.quote(scope) + ");",
                        completionHandler: nil)
                }
                sf.onFocus = { [weak self] focused in
                    self?.webView.evaluateJavaScript(
                        "window.__nativeSearchFocus && window.__nativeSearchFocus(" + JSStr.quote(scope) + "," +
                        (focused ? "true" : "false") + ");", completionHandler: nil)
                }
                view.addSubview(sf)
                GlassSearchRegistry.shared.register(scope: scope, field: sf)
                GlassStyle.shared.registerSearch(scope: scope, field: sf)
            }
            }   // #available(iOS 26.0, *)：原生分段栏 + 搜索框
            GlassStyle.shared.register(bar: bar)
            GlassStyle.shared.register(player: player)
            NSLog("[GLASS] 原生玻璃搜索框已安装")
            /* 两种落点约束：底栏在时贴在它上方；底栏走开时（子页面）自己沉到底部 */
            GlassBarRegistry.shared.attach(tabBar: bar, player: player,
                                           playerBottomToBar: bottomToBar,
                                           playerBottomToSafe: bottomToSafe)
            NSLog("[GLASS] 原生底栏 + mini player 已安装（\(GlassMaterial.hasLiquidGlass ? "液态玻璃" : "标准材料")）")
        }

        if ProcessInfo.processInfo.environment["ANNIE_LOG_FPS"] == "1" { FPSProbe.shared.start() }
        if ProcessInfo.processInfo.environment["ANNIE_GLASS_OFF"] == "1" {
            if let tv = glassTabBar as? UIView { tv.isHidden = true }
            if let pv = GlassPlayerRegistry.shared.player as? UIView { pv.isHidden = true }
            GlassSearchRegistry.shared.hide(scope: "mine")
            GlassSearchRegistry.shared.hide(scope: "online")
            GlassSegRegistry.shared.hide()
            NSLog("[GLASS] ANNIE_GLASS_OFF：原生玻璃全部隐藏")
        }

        // 原生启动遮罩：必须最后加，才能盖在 webView 上面
        BootOverlayView.shared.attach(to: view, color: bg)

        // 隔空投放按钮（原生 AVRoutePickerView，默认隐藏，全屏播放页里由网页打开）
        AirPlayBridge.shared.install(in: view)

        // 加载真正的 UI（本地 HTTP 服务，见 IOSWebViewFactory.loadLocalUI）
        IOSWebViewFactory.loadLocalUI(into: web)

        NSLog("[HOST] 根视图完成：web=\(web.frame) bg=\(bg)")

        // 调试：ANNIE_ROTATE_TEST=1 → 转横屏；=2 → 先横再转回竖屏；=3 → 直接转竖屏
        //   （2026-11-12 修：原来 =2 的判断嵌在 =1 里面，永远走不到）
        let rotateTest = ProcessInfo.processInfo.environment["ANNIE_ROTATE_TEST"] ?? ""
        if ["1", "2", "3"].contains(rotateTest) {
            let delay = Double(ProcessInfo.processInfo.environment["ANNIE_ROTATE_AFTER"] ?? "") ?? 8.0
            if rotateTest == "3" {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.requestOrientation(.portrait, tag: "portrait")
                }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.requestOrientation(.landscapeRight, tag: "landscapeRight")
                }
                if rotateTest == "2" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay + 6) { [weak self] in
                        self?.requestOrientation(.portrait, tag: "portrait")
                    }
                }
            }
        }

        // 取证用：ANNIE_ROT_CAP=1 + ANNIE_ROT_LOOP=1 时自动往返转屏（外部截图抓相位用）
        if ProcessInfo.processInfo.environment["ANNIE_ROT_LOOP"] == "1" {
            let period = Double(ProcessInfo.processInfo.environment["ANNIE_ROT_LOOP_SEC"] ?? "") ?? 3.0
            var land = false
            Timer.scheduledTimer(withTimeInterval: period, repeats: true) { [weak self] _ in
                land.toggle()
                self?.requestOrientation(land ? .landscapeRight : .portrait, tag: land ? "loop-L" : "loop-P")
            }
        }

        // 调试：ANNIE_IOS_DEBUG=1 时周期性把网页侧关键状态打到日志（模拟器排障用）
        if ProcessInfo.processInfo.environment["ANNIE_IOS_DEBUG"] == "1" {
            var tick = 0
            Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { t in
                tick += 1
                if tick > 30 { t.invalidate(); return }
                Self.debugDump(web)
            }
        }
    }

    /// 把网页侧渲染状态打到 stderr（定位白屏/半透明这类只能看运行态的问题）
    static func debugDump(_ web: WKWebView) {
        let js = """
        (function(){
          try {
            var h = document.documentElement, r = document.getElementById('am-root');
            var cs = r ? getComputedStyle(r) : null;
            var chain = [], n = r;
            while (n && n !== document.documentElement) {
              var c = getComputedStyle(n);
              chain.push(n.id ? '#'+n.id : (n.className ? '.'+String(n.className).split(' ')[0] : n.tagName)
                + ':op='+c.opacity+',disp='+c.display+',vis='+c.visibility);
              n = n.parentElement;
            }
            var fade = document.getElementById('theme-fade');
            return JSON.stringify({
              theme: h.dataset.theme, cls: h.className,
              lsTheme: (function(){try{return localStorage.getItem('annieplayer.theme')}catch(e){return '?'}})(),
              bodyBg: getComputedStyle(document.body).backgroundColor,
              htmlBg: getComputedStyle(h).backgroundColor,
              amDisplay: cs ? cs.display : 'no-root',
              amOpacity: cs ? cs.opacity : '-',
              amBg: cs ? cs.backgroundColor : '-',
              amText: cs ? cs.color : '-',
              chain: chain,
              fades: fade ? getComputedStyle(fade).opacity + '/' + getComputedStyle(fade).backgroundColor : 'none',
              splashes: [!!document.getElementById('boot-splash'), !!document.getElementById('theme-splash'), !!document.getElementById('ios-scrim')],
              sheets: document.styleSheets.length,
              vw: window.innerWidth, vh: window.innerHeight, dpr: devicePixelRatio,
              topbar: !!document.querySelector('.am-topbar'),
              sidebar: (function(){var s=document.querySelector('.am-side'); if(!s) return 'none'; var r=s.getBoundingClientRect(); return Math.round(r.x)+','+Math.round(r.width)})(),
              cards: document.querySelectorAll('.am-table .am-tr').length,
              rootCls: r ? r.className : '-',
              h1: (function(){var e=document.querySelector('.am-view-h'); if(!e) return 'none'; var c=getComputedStyle(e); return c.color+'/'+c.opacity+'/'+c.fontWeight+'/'+getComputedStyle(e.parentElement).opacity})(),
              top: (function(){var e=document.querySelector('.am-topbar'); var c=getComputedStyle(e); return c.opacity+'/'+c.backgroundColor+'/'+c.backdropFilter})(),
              hit: (function(){var e=document.elementFromPoint(200,400); var out=[]; while(e){var c=getComputedStyle(e); out.push((e.id?'#'+e.id:e.className||e.tagName)+':op='+c.opacity+',bg='+c.backgroundColor); e=e.parentElement;} return out.slice(0,6).join(' | ')})(),
              vars: (function(){var c=getComputedStyle(r); return ['--am-text','--am-text-2','--am-glass','--am-glass-2'].map(function(k){return k+'='+c.getPropertyValue(k).trim()}).join(';')})(),
              bodyLen: document.body.innerHTML.length,
              title: document.title
            });
          } catch (e) { return 'ERR: ' + (e && e.message); }
        })();
        """
        // 原生侧状态：遮罩是否还在、透明度多少、webView 自身 alpha（白屏/半透明排查关键）
        let ov = BootOverlayView.shared
        NSLog("[DEBUG] 原生: overlay.superview=\(ov.superview != nil) overlay.alpha=\(ov.alpha) web.alpha=\(web.alpha) web.subviews=\(web.subviews.count)")
        web.evaluateJavaScript(js) { result, error in
            NSLog("[DEBUG] 页面状态: \(result ?? "nil") err=\(error?.localizedDescription ?? "-")")
        }
        // 播放器引擎状态（播放验证：position 是否在推进）
        web.callAsyncJavaScript(
            "const s = await window.mine.engineStatus(); return JSON.stringify(s);",
            arguments: [:], in: nil, in: .page
        ) { result in
            switch result {
            case .success(let v): NSLog("[DEBUG] 引擎: \(v)")
            case .failure(let e): NSLog("[DEBUG] 引擎查询失败: \(e.localizedDescription)")
            }
        }
    }

    override var prefersStatusBarHidden: Bool { false }

    /// 调试用：ANNIE_LANDSCAPE_ONLY=1 时只允许横屏。
    /// （模拟器没法用命令转屏，Xcode 27 里也没有 Simulator.app 可发快捷键，
    ///  这样启动就能直接把窗口拉到横屏，用来实测横屏版式。）
    // MARK: - 转屏过渡
    /// 2026-11-12 用户反馈「全屏模式下旋转屏幕没有动画过渡」：
    ///   窗口本身有系统旋转动画，但 WKWebView 的内容会瞬间重排，看着就像硬切。
    ///   这里在转屏前拍一张旧画面盖住，转完立刻摘掉，露出重排好的新布局。
    ///   （2026-11-13 改为不再淡出，见下方 viewWillTransition 的修复说明）
    private var rotationSnap: UIView?

    /// 转屏旧画面快照是否启用（2026-11-13「让转屏真正活起来」）：
    ///   规则 —— **只在网页侧全页 FLIP 没开的时候才盖旧画面**。
    ///   FLIP 打开时，网页内容在转屏里一直在动、不做整页重排，再盖一张旧画面
    ///   只会把 FLIP 的位移整段遮死（用户反馈「播放器还是能看到快照」）。
    ///   开关优先级：
    ///     · 环境变量 ANNIE_ROT_SNAP=1 → 强制启用（回退旧行为：快照 + 200ms 淡出）
    ///     · 环境变量 ANNIE_ROT_SNAP=0 → 强制不启用
    ///     · 不设 → 自动：网页报 FLIP 已开就不盖，FLIP 关（__NPFA.disable()）就盖
    ///   网页侧状态由 refreshRotFlipActive() 在页面加载完 / 每次转屏结束后刷新并缓存，
    ///   viewWillTransition 里同步读缓存（转屏那一刻不能等异步 JS 回调）。
    private var rotationSnapshotEnabled: Bool {
        let env = ProcessInfo.processInfo.environment["ANNIE_ROT_SNAP"]
        if env == "1" { return true }
        if env == "0" { return false }
        return !rotFlipActive
    }

    /// 网页侧全页 FLIP 是否开启（缓存值）。
    /// 2026-11-16：网页侧 FLIP 已默认关闭（主人要求停掉转屏残余），所以这里初值改成 false，
    ///   让「转屏快照」从第一次转屏就生效 —— 那一帧残影正是靠这张旧画面盖掉的。
    private var rotFlipActive = false

    /// 异步刷新「网页侧 FLIP 是否开着」。页面加载完、每次转屏结束后各刷一次。
    func refreshRotFlipActive() {
        guard let web = webView else { return }
        let js = "!!(window.__NP_FLIP_ALL && window.__NPFA && window.__NPFA.isActive"
            + " && window.__NPFA.isActive())"
        web.evaluateJavaScript(js) { [weak self] r, _ in
            guard let self = self, let n = r as? NSNumber else { return }
            self.rotFlipActive = n.boolValue
            NSLog("[ROTN] 网页 FLIP 状态=\(n.boolValue ? "开" : "关")（快照=\(n.boolValue ? "不盖" : "盖")）")
        }
    }

    /// 2026-11-13 转屏快照三轮迭代（真机实测）：
    ///   ① 最初：快照取旧尺寸 + 0.22s 淡出 → 转完左上角残留一块旧方向画面；
    ///   ② 上一版：动画里把 frame 拉到新 bounds + 等比 contentMode → 形变没了，
    ///      但旧位图被整体等比放大 1.6–2.1×，摘掉时「缩回」；
    ///   ③ 本次方案 B：快照保持旧尺寸、只让四边距自适应保持居中，
    ///      靠系统给窗口加的旋转 transform 刚性旋转，completion 里立刻摘掉（不淡出）。
    ///      420×912 转 90° 正好是 912×420，转屏前后都能盖满屏幕。1.2s 兜底清理保留。
    // MARK: - 转屏时间轴测量（2026-11-13「闪一下」取证）
    /// 用户反复反馈：转屏时**还是会闪一下**（不是歪、不是残影，是一帧的亮/暗跳变）。
    /// 怀疑：快照被摘掉的那一刻，网页还没完全不透明（或已不透明但底色与快照最后一帧不一致）。
    ///
    /// 测量办法：把两边的时刻都换算成「相对 viewWillTransition 起点的毫秒」打到同一条日志：
    ///   · 原生：begin / snap-add / transition-complete / snap-remove
    ///   · 网页：startRot 起点、opacity 逐帧实测值、到达 1 的时刻
    ///     （网页通过 "rotready" 桥消息上报，原生收到时记下 t=，再和网页自报的 t= 对照）
    /// 日志前缀统一 `[ROTN]`，一次转屏一组、带 #序号，方便逐条对时间。
    private var rotSeq = 0
    private var rotStartAt: CFTimeInterval = 0
    private var rotDir = "?"
    private var rotWebReadyMs = -1        // 网页上报 opacity=1 的到达时刻（相对起点，-1 未收到）
    private var rotTransitionDoneMs = -1
    private var rotRemovedMs = -1
    private var rotFadeStarted = false
    private var rotFadeLink: CADisplayLink?
    private var rotFadeStartAt: CFTimeInterval = 0
    private var fadeTrace: [(Int, Int)] = []

    /// 日志 + 落盘（取证用，仅 ANNIE_ROT_CAP=1 写盘）
    private func rotNote(_ s: String) {
        NSLog(s)
        rotFileLog(s)
    }

    private func rotMs(_ t: CFTimeInterval) -> Int {
        guard rotStartAt > 0 else { return 0 }
        return Int(((t - rotStartAt) * 1000).rounded())
    }

    /// 网页侧上报的「已不透明」信号（JSON 字符串：{t, tag, op}）
    func handleWebRotReady(_ body: Any) {
        var webSelfT = -1
        var tag = "-"
        var op = "-"
        if let s = body as? String,
           let d = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] {
            webSelfT = (d["t"] as? NSNumber)?.intValue ?? -1
            tag = (d["tag"] as? String) ?? "-"
            op = String(describing: d["op"] ?? "-")
        }
        let now = rotMs(CACurrentMediaTime())
        rotWebReadyMs = now
        rotNote("[ROTN] #\(rotSeq) web-ready 到达 t=\(now)ms 网页自报t=\(webSelfT)ms tag=\(tag) op=\(op)")
        // 网页逐帧实测的 opacity 时间轴（相对网页自己的 t= 基准，间隔即每帧）
        if let s2 = body as? String,
           let d2 = try? JSONSerialization.jsonObject(with: Data(s2.utf8)) as? [String: Any],
           let samples = d2["samples"] as? [[Any]], !samples.isEmpty {
            var parts: [String] = []
            for pair in samples {
                let t = (pair.first as? NSNumber)?.intValue ?? 0
                let o = (pair.count > 1 ? (pair[1] as? NSNumber)?.doubleValue : nil) ?? 0
                parts.append("\(t):\(String(format: "%.3f", o))")
            }
            rotNote("[ROTN] #\(rotSeq) web-opacity 逐帧 \(parts.joined(separator: " "))")
        }
        rotCapNote("web-ready t=\(now) webT=\(webSelfT) tag=\(tag)")
        rotationTryRelease()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        removeRotationSnap(reason: "new-transition")
        rotSeq += 1
        rotStartAt = CACurrentMediaTime()
        rotWebReadyMs = -1
        rotTransitionDoneMs = -1
        rotRemovedMs = -1
        rotDir = size.width > size.height ? "竖→横" : "横→竖"
        let seq = rotSeq
        startRotationCapture(seq: seq, t0: rotStartAt)
        rotNote("[ROTN] #\(seq) begin \(rotDir) to=\(Int(size.width))x\(Int(size.height))"
            + " web=\(Int(webView?.frame.width ?? 0))x\(Int(webView?.frame.height ?? 0))")
        // 2026-11-13「让转屏活起来」：全页元素级 FLIP 开启后，转屏期间网页内容是**一直在动**的，
        // 不再需要一张旧画面盖住 webView —— 快照会把 FLIP 前 300ms 完全遮死，
        // 用户看到的是静止旧图。所以默认**不加快照**（网页侧从 resize 起就把元素静态摆到
        // 「随屏幕转过去」的位置，再由系统窗口旋转动画带着走，不会露出重排后的新版式）。
        // 想回退到旧行为（有快照+淡出）就设环境变量 ANNIE_ROT_SNAP=1。
        let wantSnap = rotationSnapshotEnabled
        if wantSnap, let web = webView, let snap = makeRotationSnapshot(web) {
            // 快照必须**铺满整个窗口**，不能只保持旧尺寸居中。
            // 实测（iPad mini 5 / iPadOS 17.5，768×1024 ↔ 1024×768）：窗口 bounds 在转屏开始
            // 那一帧就换成新方向，而快照仍是 768×1024 → 居中后左右各留 128pt 空隙，
            // 那两块露出的是下面还没重绘的网页/窗口底色。网页在转屏开始后约 440ms 才把
            // 新版式画出来 → 那两块在 440ms 时从「暗底」一帧变成「新内容」，
            // 1276ms 快照被摘掉时另外 75% 面积又跳一次。这就是用户说的「闪一下」。
            // 所以这里改成 scaleAspectFill + 宽高都弹性：永远是满屏的旧画面，
            // 没有空隙可露，也就没有第一处跳变。
            /* 2026-11-16 主人对比后选了原来的观感：「还是原本巨大一张好看点」——
             *   恢复 scaleAspectFill（旧画面铺满窗口，放大 2.17 倍那张），不做留白。 */
            snap.contentMode = .scaleAspectFill
            snap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            snap.isUserInteractionEnabled = false
            snap.alpha = 1
            view.addSubview(snap)
            rotationSnap = snap
            rotFadeStarted = false
            rotNote("[ROTN] #\(seq) snap-add t=\(rotMs(CACurrentMediaTime()))ms size=\(Int(snap.bounds.width))x\(Int(snap.bounds.height))"
                + " viewBounds=\(Int(view.bounds.width))x\(Int(view.bounds.height))")
            rotCapNote("snap-add")
        } else {
            rotNote("[ROTN] #\(seq) snap-skip（FLIP 期间不拿旧画面盖 webView）")
            rotCapNote("snap-skip")
        }
        coordinator.animate(alongsideTransition: { _ in
        }, completion: { [weak self] _ in
            guard let self = self else { return }
            self.rotTransitionDoneMs = self.rotMs(CACurrentMediaTime())
            rotNote("[ROTN] #\(self.rotSeq) transition-complete t=\(self.rotTransitionDoneMs)ms"
                + " 网页ready=\(self.rotWebReadyMs == -1 ? "未收到" : "\(self.rotWebReadyMs)ms")")
            self.rotationTryRelease()
            self.refreshRotFlipActive()
        })
        // 兜底：网页信号丢 / completion 不来，最晚 900ms 也要开始淡出，不能一直盖着
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.rotationTryRelease(force: true)
        }
    }

    /// 取「旧画面快照」。
    ///
    /// 为什么不用 `snapshotView(afterScreenUpdates:)`：它的内容由渲染服务托管，
    /// 实测 App 内抓帧（drawHierarchy）时**同一相位会忽有忽无**（一帧拍到、下一帧拍不到），
    /// 抓出来的帧不能代表屏幕，亮度对比也就不成立。
    /// 这里改成把 webView **同步**渲染成一张位图（drawHierarchy 对 WKWebView 的远端内容
    /// 是有效的，实测整窗抓帧一直能拿到网页画面），再放进普通 UIImageView：
    /// 显示和抓帧都走同一份位图，行为可预期。
    ///
    /// 同步渲染还有个额外好处：viewWillTransition 这一刻网页还没收到 resize，
    /// 版式还是旧的 —— 拍到的必然是「转屏前的画面」。
    /// 位图空白/全黑（渲染服务没准备好）就退回 snapshotView：宁可显示旧图，绝不留黑屏。
    private func makeRotationSnapshot(_ web: WKWebView) -> UIView? {
        // 取证模式（ANNIE_ROT_CAP=1）才做位图：web.drawHierarchy 要 40–60ms 主线程时间，
        // 正式运行时没必要付这个成本，用系统 snapshotView 就够（显示效果完全一样）。
        let wantBitmap = ProcessInfo.processInfo.environment["ANNIE_ROT_CAP"] == "1"
        if !wantBitmap {
            guard let sv = web.snapshotView(afterScreenUpdates: false) else { return nil }
            sv.frame = web.bounds
            return sv
        }
        let bounds = web.bounds
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = UIScreen.main.scale
        fmt.opaque = true
        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: fmt)
        let img = renderer.image { _ in
            web.drawHierarchy(in: CGRect(origin: .zero, size: bounds.size), afterScreenUpdates: false)
        }
        if let cg = img.cgImage, !bitmapLooksBlank(cg) {
            let iv = UIImageView(image: img)
            iv.contentMode = .scaleAspectFill
            iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            iv.isUserInteractionEnabled = false
            iv.backgroundColor = IOSHostTheme.currentBackground
            iv.tag = 90211     // 取证标记：位图路径
            rotNote("[ROTN] #\(rotSeq) snap=bitmap \(Int(bounds.width))x\(Int(bounds.height))")
            return iv
        }
        guard let sv = web.snapshotView(afterScreenUpdates: false) else { return nil }
        sv.frame = bounds
        rotNote("[ROTN] #\(rotSeq) ⚠️ 位图空白，退回 snapshotView")
        sv.tag = 90212
        return sv
    }

    /// 位图是否「没内容」：抽 64 个点，最大最小亮度差 < 3 就算空白（全黑/全白）。
    private func bitmapLooksBlank(_ cg: CGImage) -> Bool {
        let n = 8
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8,
                                  bytesPerRow: n * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
        var lo = 255, hi = 0
        for i in stride(from: 0, to: px.count, by: 4) {
            let v = (Int(px[i]) + Int(px[i + 1]) + Int(px[i + 2])) / 3
            lo = min(lo, v); hi = max(hi, v)
        }
        return (hi - lo) < 3
    }

    /// 什么时候把快照淡出。
    /// 实测结论（旧逻辑）：原来是在 transition completion 里**立刻摘掉**；但这台设备
    /// completion 要 ~2000ms 才回调，实际生效的是 1200ms 兜底 —— 无论 1200 还是 2000，
    /// 摘掉都是一次**硬切**：旧版式位图（含满屏旧背景）一帧换成新版式，
    /// 两版式的平均亮度差 16/255（48.6 → 65.4），用户看到的就是「闪一下」。
    /// 网页侧虽然早就 opacity=1（527–771ms 就报 ready），但硬切本身就会闪，
    /// 所以改成：等网页报「已完全不透明」、且至少过了 300ms（别在系统转屏动画刚开始时动），
    /// 再用 180ms 淡出。没有一帧突变 = 不闪。
    private func rotationTryRelease(force: Bool = false) {
        guard rotationSnap != nil, !rotFadeStarted else { return }
        let elapsed = rotMs(CACurrentMediaTime())
        if !force {
            if elapsed < 300 { return }          // 系统转屏动画刚开始，别动
            if rotWebReadyMs < 0 { return }      // 网页还没报「完全不透明」
        }
        rotFadeStarted = true
        rotNote("[ROTN] #\(rotSeq) fade-out begin t=\(elapsed)ms"
            + " 网页ready=\(rotWebReadyMs == -1 ? "未收到" : "\(rotWebReadyMs)ms")"
            + " force=\(force)")
        rotCapNote("fade-begin t=\(elapsed)")
        // 用 CADisplayLink 手动逐帧推 alpha：实测 UIView.animate 在系统转屏 transition
        // 期间会被延后甚至瞬时化（completion 到 1.8s 才回调），那样淡出就退化成硬切。
        rotFadeStartAt = CACurrentMediaTime()
        fadeTrace = []
        rotFadeLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(rotFadeTick))
        link.add(to: .main, forMode: .common)
        rotFadeLink = link
    }

    @objc private func rotFadeTick() {
        guard let snap = rotationSnap, rotFadeStartAt > 0 else {
            rotFadeLink?.invalidate(); rotFadeLink = nil; return
        }
        let now = CACurrentMediaTime()
        let p = min(1.0, max(0.0, (now - rotFadeStartAt) / ROT_FADE_SEC))
        snap.alpha = CGFloat(1.0 - p)
        fadeTrace.append((rotMs(now), Int((p * 1000).rounded())))
        if p >= 1.0 {
            let parts = fadeTrace.map { "\($0.0):\($0.1)" }.joined(separator: " ")
            rotNote("[ROTN] #\(rotSeq) fade-alpha 逐帧(ms:alpha×1000) \(parts)")
            fadeTrace = []
            removeRotationSnap(reason: "fade-done")
        }
    }

    /// 快照淡出时长（秒）。180ms ≈ 11 帧 @60Hz，相邻帧亮度差 ≈ 总差/11 ≈ 1.5/255，
    /// 远低于「看得出闪」的 8/255。
    private let ROT_FADE_SEC: TimeInterval = 0.20

    // MARK: - 取证：转屏逐帧抓图（仅 ANNIE_ROT_CAP=1 时开）
    /// 为什么要 App 内抓帧：`devicectl device capture screenshot` 单张要 2.4–3s、
    /// 录屏在这台 iPad 上不被支持，而系统转屏动画只有约 0.3s，外部连拍根本抓不到中段。
    /// 所以用 CADisplayLink 跟着屏幕刷新逐帧把窗口渲染成图（就是屏幕上正在显示的东西），
    /// 存进 App Documents/rotcap/，再用 devicectl copy 取回本地算亮度。
    /// 帧图只用于取证，Release 默认不开（不设 ANNIE_ROT_CAP 就一行都不会执行）。
    private var capLink: CADisplayLink?
    private var capT0: CFTimeInterval = 0
    private var capName = ""
    /// 每次启动的抓帧目录前缀：同一台设备上可能有别的会话并发跑抓帧，
    /// 固定用 rot001/rot002 会互相覆盖文件名（实测同一 ms 的文件被别的实例覆盖成
    /// 另一个 App 状态的画面，取证就失真了）。带上启动时间戳，目录天然隔离。
    private let capTag = "L" + String(Int(Date().timeIntervalSince1970))
    private var capFrames: [[String: Any]] = []
    private var capEvents: [String] = []
    private var capSeq = 0
    private var capTickCount = 0

    static func rotCapDir() -> URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("rotcap", isDirectory: true)
    }

    private func startRotationCapture(seq: Int, t0: CFTimeInterval) {
        guard ProcessInfo.processInfo.environment["ANNIE_ROT_CAP"] == "1" else { return }
        capLink?.invalidate()
        capLink = nil
        capSeq = seq
        capT0 = t0
        capName = String(format: "%@-rot%03d", capTag, seq)
        capFrames = []
        capTickCount = 0
        capEvents = ["seq=\(seq)", "dir=\(rotDir)"]
        let dir = Self.rotCapDir().appendingPathComponent(capName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let link = CADisplayLink(target: self, selector: #selector(capTick))
        link.add(to: .main, forMode: .common)
        capLink = link
    }

    private func rotCapNote(_ s: String) {
        guard capLink != nil || !capEvents.isEmpty else { return }
        capEvents.append("t=\(Int(((CACurrentMediaTime() - capT0) * 1000).rounded())) \(s)")
        rotFileLog("t=\(Int(((CACurrentMediaTime() - capT0) * 1000).rounded())) \(s)")
    }

    /// 取证日志落盘（console 连接会被 devicectl 断开，落文件更可靠）
    private func rotFileLog(_ s: String) {
        guard ProcessInfo.processInfo.environment["ANNIE_ROT_CAP"] == "1" else { return }
        let dir = Self.rotCapDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("live.log")
        let line = "[\(Int(Date().timeIntervalSince1970 * 1000))] \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    @objc private func capTick() {
        let ms = Int(((CACurrentMediaTime() - capT0) * 1000).rounded())
        // 抓帧本身（web.drawHierarchy ~40ms）会占满主线程，把 display link 拖到 20Hz，
        // 那样淡出的逐帧 alpha 就被"稀疏化"，量出来的相邻帧差偏大。
        // 所以每 4 个 display link 才真抓一帧：alpha 采样保持 60Hz，图片 ~15Hz。
        capTickCount += 1
        if ms > 1600 {
            finishRotationCapture()
            return
        }
        guard let win = view.window, let web = webView, win.bounds.width > 0 else { return }
        // 合成口径 = 屏幕真正合成的东西：网页画面 + 盖在上面的转屏快照（按当前 alpha）。
        // 不直接抓整窗，是因为整窗 drawHierarchy 对 WKWebView 的快照层时拍不到（实测忽有忽无）。
        // 快照层是我们自己渲染的位图，按 frame/alpha 叠上去与屏幕一致。
        let size = win.bounds.size
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 0.2        // 低分辨率：亮度统计够用（154×115 仍有一万多个像素），抓帧更快
                               // → display link 才不会被 40ms 的 web.drawHierarchy 拖到 20Hz
        fmt.opaque = true
        let r = UIGraphicsImageRenderer(size: size, format: fmt)
        let img = r.image { ctx in
            web.drawHierarchy(in: CGRect(origin: .zero, size: web.bounds.size), afterScreenUpdates: false)
            if let snap = rotationSnap, snap.alpha > 0.001 {
                ctx.cgContext.saveGState()
                ctx.cgContext.setAlpha(snap.alpha)
                snap.layer.render(in: ctx.cgContext)
                ctx.cgContext.restoreGState()
            }
        }
        guard let data = img.pngData() else { return }
        let file = String(format: "%@-%04dms.png", capName, ms)
        let dir = Self.rotCapDir().appendingPathComponent(capName, isDirectory: true)
        try? data.write(to: dir.appendingPathComponent(file))
        capFrames.append(["ms": ms, "file": file,
                          "w": Int(win.bounds.width), "h": Int(win.bounds.height),
                          "snapAlpha": rotationSnap.map { Double($0.alpha) } ?? -1,
                          "snapFrame": rotationSnap.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)),\(Int($0.frame.width))x\(Int($0.frame.height))" } ?? "-"])
    }

    private func finishRotationCapture() {
        capLink?.invalidate()
        capLink = nil
        let dir = Self.rotCapDir().appendingPathComponent(capName, isDirectory: true)
        let manifest: [String: Any] = [
            "seq": capSeq,
            "dir": rotDir,
            "frames": capFrames,
            "events": capEvents,
            "rotStartAt": rotStartAt,
            "rotWebReadyMs": rotWebReadyMs,
            "rotTransitionDoneMs": rotTransitionDoneMs,
            "rotRemovedMs": rotRemovedMs,
        ]
        if let d = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted]) {
            try? d.write(to: dir.appendingPathComponent("manifest.json"))
        }
        rotNote("[ROTN] #\(capSeq) 抓帧完成 \(capFrames.count) 帧 → \(dir.path)")
    }

    /// 立刻摘掉转屏快照（不淡出）。重复调用安全。
    private func removeRotationSnap(reason: String = "?") {
        rotFadeLink?.invalidate()
        rotFadeLink = nil
        rotFadeStartAt = 0
        guard let snap = rotationSnap else { return }
        rotationSnap = nil
        rotRemovedMs = rotMs(CACurrentMediaTime())
        rotNote("[ROTN] #\(rotSeq) snap-remove reason=\(reason) t=\(rotRemovedMs)ms"
            + " 网页ready=\(rotWebReadyMs == -1 ? "未收到" : "\(rotWebReadyMs)ms")"
            + " transitionDone=\(rotTransitionDoneMs)ms")
        rotCapNote("snap-remove reason=\(reason)")
        snap.layer.removeAllAnimations()
        snap.removeFromSuperview()
    }

    /// 调试：把窗口转成指定方向（模拟器/真机都没法用命令转屏时用来实测转屏）
    private func requestOrientation(_ mask: UIInterfaceOrientationMask, tag: String = "") {
        guard let scene = view.window?.windowScene else {
            NSLog("[ROT] 没有 windowScene")
            return
        }
        guard #available(iOS 16.0, *) else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { err in
            NSLog("[ROT] \(tag) 失败: \(err)")
        }
        NSLog("[ROT] \(tag) 已请求 mask=\(mask.rawValue)")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if ProcessInfo.processInfo.environment["ANNIE_LANDSCAPE_ONLY"] == "1" { return .landscape }
        return .all
    }

    // MARK: - 安全区（横屏灵动岛）

    /// ⚠️ 2026-11-12 用户反馈「横屏全都跟灵动岛重叠」：
    ///   横屏时灵动岛在屏幕**左/右边缘**，网页只写 env(safe-area-inset-top) 完全挡不住；
    ///   这里把 webView 真实的 safeAreaInsets 写进网页的 CSS 变量，网页所有安全区都读它。
    private var lastPushedInsets = UIEdgeInsets(top: -999, left: -999, bottom: -999, right: -999)

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        /* 2026-11-16 iPad 适配：网页主体内容居中收窄到 720，原生两条栏跟着同样的宽度，
         *   否则 iPad 上一条通栏底栏横跨 1024pt，跟内容对不齐。手机仍是一像素不动的通栏。 */
        let full = max(0, view.bounds.width - 28)
        let w = (UIDevice.current.userInterfaceIdiom == .pad) ? min(full, 720) : full
        if let c = nativeBarWidth, c.constant != w { c.constant = w }
        if let c = nativePlayerWidth, c.constant != w { c.constant = w }
        pushSafeInsets()
    }

    private var a11yObserved = false

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        pushSafeInsets()
    }

    private var lastA11y = (reduceT: false, contrast: false)

    /// 2026-11-16：系统里改「降低透明度 / 增强对比度」时立即把新状态推给网页
    ///   （液态玻璃材质的浓度就靠它调整）
    private func observeA11yChanges() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
                       object: nil, queue: .main) { [weak self] _ in
            self?.pushSafeInsets(force: true)
        }
        nc.addObserver(forName: UIAccessibility.darkerSystemColorsStatusDidChangeNotification,
                       object: nil, queue: .main) { [weak self] _ in
            self?.pushSafeInsets(force: true)
        }
    }

    func pushSafeInsets(force: Bool = false) {
        guard let web = webView else { return }
        let i = web.safeAreaInsets
        /* 2026-11-16：液态玻璃材质要跟随系统的「降低透明度 / 增强对比度」，
         *   这两个状态没有可靠的 CSS 媒体查询，所以跟安全区一起推给网页。 */
        if !a11yObserved { a11yObserved = true; observeA11yChanges() }
        let reduceT = UIAccessibility.isReduceTransparencyEnabled
        let contrast = UIAccessibility.isDarkerSystemColorsEnabled
        let a11yChanged = (reduceT != lastA11y.reduceT) || (contrast != lastA11y.contrast)
        if !force, !a11yChanged,
           abs(i.top - lastPushedInsets.top) < 0.5, abs(i.left - lastPushedInsets.left) < 0.5,
           abs(i.bottom - lastPushedInsets.bottom) < 0.5, abs(i.right - lastPushedInsets.right) < 0.5 {
            return
        }
        lastPushedInsets = i
        lastA11y = (reduceT, contrast)
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        let js = "window.__nativeInsets && window.__nativeInsets({top:\(i.top),left:\(i.left),bottom:\(i.bottom),right:\(i.right),reduceTransparency:\(reduceT),increaseContrast:\(contrast),iosMajor:\(major),liquidGlass:\(major >= 26)});"
        web.evaluateJavaScript(js, completionHandler: nil)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // 系统深浅色切换：只更新原生底色（网页自己会跟随 prefers-color-scheme 重绘）
        let bg = IOSHostTheme.background(for: traitCollection)
        view.backgroundColor = bg
        bgView.backgroundColor = bg
    }

    /// 弹窗 / 新窗口请求要从最上层 VC 弹出
    var topPresenter: UIViewController {
        var top: UIViewController = self
        while let presented = top.presentedViewController {
            top = presented
        }
        return top
    }
}

// MARK: - WKUIDelegate（JS 弹窗 / window.open / JS 打开的窗口）

/// iOS 上 WKUIDelegate 不实现的话：
///   · alert / confirm / prompt **完全静默**（网页看起来「没反应」）
///   · window.open / target=_blank 被直接拦掉
/// Bridge 只实现了 didFinish，所以 iOS 侧用这个薄代理补齐，其余全部转发/放行。
final class IOSUIDelegateProxy: NSObject, WKUIDelegate {
    weak var host: IOSRootViewController?

    // JS 打开的窗口：不建新 WKWebView（iOS 上没有独立窗口概念），直接在同一个 WebView 里导航
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            NSLog("[UI] window.open → 同窗口加载 \(url.absoluteString)")
            webView.load(navigationAction.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        present(title: webView.url?.host ?? "提示", message: message) { _ in
            completionHandler()
        }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: webView.url?.host ?? "确认", message: message,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        presenter()?.present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: webView.url?.host ?? "输入", message: prompt,
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.text = defaultText
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        presenter()?.present(alert, animated: true)
    }

    private func presenter() -> UIViewController? {
        if let host { return host.topPresenter }
        // 兜底：从当前 key window 找根 VC
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let root = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })?.rootViewController
        return root
    }

    private func present(title: String, message: String, completion: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default) { _ in completion(true) })
        guard let presenter = presenter() else {
            NSLog("[UI] ❌ 没有可用的 presenter，alert 丢弃: \(message)")
            completion(true)
            return
        }
        presenter.present(alert, animated: true)
    }
}

// MARK: - WKNavigationDelegate（转发给 Bridge，补上错误可见性）

final class IOSNavigationDelegateProxy: NSObject, WKNavigationDelegate {
    weak var host: IOSRootViewController?

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        NSLog("[NAV] 开始加载 \(webView.url?.absoluteString ?? "-")")
    }

    /// 首帧就绪 → 交给 Bridge 的遮罩淡出逻辑（它自带 1.5s 兜底，前端也会主动调 bootSplashShown）
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        NSLog("[NAV] ✅ 加载完成 \(webView.url?.absoluteString ?? "-")")
        Bridge.shared.webView(webView, didFinish: navigation)

        // 安全区：页面解析完再推一次（横屏灵动岛在左右两侧，网页必须知道真实 inset）
        host?.pushSafeInsets(force: true)
        // AirPlay 图标：把系统 airplayaudio 符号做成蒙版交给网页，
        // 这样图标是网页的一部分（跟工具栏一起缩放/过渡），造型又是系统原样。
        if let mask = AirPlayBridge.shared.symbolMaskDataURL() {
            webView.evaluateJavaScript(
                "window.__setAirplayIcon && window.__setAirplayIcon('\(mask)')",
                completionHandler: nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.host?.pushSafeInsets(force: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.host?.pushSafeInsets(force: true)
        }

        // 转屏快照策略要跟着网页侧 FLIP 开关走：页面加载完先同步一次状态
        host?.refreshRotFlipActive()

        /* 2026-11-16 主人：「安妮播放器开屏动画还是没做进去」——
         *   原生遮罩是一块**纯色**，它一直盖到 m.js 初始化完成才撤；
         *   而网页里那套开屏动画（粉色圆角块 + 5 根电平条）在页面一加载就开始播、
         *   最短只等 1.15s，等原生遮罩撤掉时动画往往已经播完 —— 用户看到的就是「没做进去」。
         *   改成：页面一加载完就把原生遮罩撤掉，让位给网页那套真动画继续播完。 */
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            BootOverlayView.shared.dismiss()
        }

        // 调试通道：ANNIE_IOS_EVAL=一段 JS 时，页面就绪后执行并把结果打到日志
        //   （模拟器里没法点屏幕，用它驱动点击/查询做验收）
        if let code = ProcessInfo.processInfo.environment["ANNIE_IOS_EVAL"], !code.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                webView.evaluateJavaScript(code) { r, e in
                    NSLog("[EVAL] 结果=\(r ?? "nil") err=\(e?.localizedDescription ?? "-")")
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        NSLog("[NAV] ❌ didFail: \(error.localizedDescription)")
        BootOverlayView.shared.dismiss()
    }

    /// ⚠️ 2026-11-11：本地服务首帧加载在低内存/高负载的模拟器上会 60s 超时
    ///   （实测 Mac 8G 内存跑 iOS 27 模拟器时系统整体在 swap，TCP 本地回环都能拖过 60s）。
    ///   这里做 3 次自动重试，失败才把遮罩撤掉——避免一次抖动就留白屏。
    private var loadRetry = 0

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        NSLog("[NAV] ❌ didFailProvisional: \(error.localizedDescription) url=\(webView.url?.absoluteString ?? "-")")
        let ns = error as NSError
        // -1001 超时 / -1005 连接中断（本地服务还活着就重试）
        let retriable = ns.code == -1001 || ns.code == -1005 || ns.code == -1004
        if retriable, loadRetry < 3 {
            loadRetry += 1
            NSLog("[NAV] ↻ 第 \(loadRetry) 次重试加载")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                IOSWebViewFactory.loadLocalUI(into: webView)
            }
            return
        }
        BootOverlayView.shared.dismiss()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        loadRetry = 0
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        NSLog("[NAV] ⚠️ WebContent 进程被系统回收，重新加载（先盖遮罩避免白屏）")
        BootOverlayView.shared.dismiss()
        // 重新走一遍「占位页 + 本地服务」流程，比裸 reload 稳
        IOSWebViewFactory.loadLocalUI(into: webView)
    }
}

/// 把 Swift 字符串安全地塞进 JS 字面量（原生 → 网页传文本用）
enum JSStr {
    static func quote(_ s: String) -> String {
        if let d = try? JSONSerialization.data(withJSONObject: [s]),
           let j = String(data: d, encoding: .utf8), j.count >= 2 {
            return String(j.dropFirst().dropLast())
        }
        return "\"\""
    }
}

// MARK: - WKWebView 构建 & 本地资源加载

enum IOSWebViewFactory {

    /// 构造配置与 WebView（与 macOS App.swift 的 makeWebView 逻辑保持一致）
    static func make(uiDelegate: WKUIDelegate, navigationDelegate: WKNavigationDelegate,
                     extraHandlers: [(WKScriptMessageHandler, String)] = []) -> WKWebView {
        let cfg = WKWebViewConfiguration()

        // 内联视频 / 自动播放：媒体一律不需要用户手势
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []   // iOS 10+ 标记 deprecated，但仍生效（自动播放关键）
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.allowsPictureInPictureMediaPlayback = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true

        // JS 桥接：与 macOS 完全同一份注入脚本
        let userScript = WKUserScript(
            source: Bridge.fullInjectJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        cfg.userContentController.addUserScript(userScript)
        for name in Bridge.messageNames {
            cfg.userContentController.add(Bridge.shared, name: name)
        }
        // 转屏取证/握手通道（网页 →「已完全不透明」）：只在上层显式传入时注册
        for (handler, name) in extraHandlers {
            cfg.userContentController.add(handler, name: name)
        }

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = navigationDelegate
        web.uiDelegate = uiDelegate

        // 开屏底色（消除 WKWebView 默认白底）
        web.isOpaque = false
        /* 2026-11-14 用户反馈「转屏时露出一条底色带」：那是 webView 自己的背景。
         *   改成深色 #16181d —— 网页内容是不透明铺满的，这个色只在转屏那一两帧露出来，
         *   深色比浅色主题的奶黄更不刺眼（AM / 网易云在转屏时也是深色底）。 */
        let rotEdge = UIColor(red: 0x16/255.0, green: 0x18/255.0, blue: 0x1d/255.0, alpha: 1.0)
        web.backgroundColor = rotEdge
        if #available(iOS 15.0, *) {
            web.underPageBackgroundColor = rotEdge
        }

        // 网页是桌面布局：铺满、不额外加滚动 inset、不给捏合缩放（否则整个布局会被缩歪）
        /* 2026-11-15 修「全局顶部黑影」（用户截图：状态栏下面一条灰色渐变带，
         *   0.5x 视角下真实屏幕里没有 → 不是网页画的，是原生层）：
         *   iOS 26 起 UIScrollView 默认在上下边缘画 scroll edge effect（背景模糊 + 渐变），
         *   WKWebView 的底色是转屏用的深色 #16181d，被这层模糊一衬就是一条黑影。
         *   我们的网页是全屏固定布局、根本不需要边缘效果，直接关掉。 */
        if #available(iOS 26.0, *) {
            web.scrollView.topEdgeEffect.isHidden = true
            web.scrollView.bottomEdgeEffect.isHidden = true
        }
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.bounces = false
        web.scrollView.minimumZoomScale = 1.0
        web.scrollView.maximumZoomScale = 1.0
        web.allowsBackForwardNavigationGestures = false

        Bridge.shared.webView = web
        return web
    }

/// 找到打进 bundle 的 web/ 目录（project.yml 里以 folder reference 拷贝，落在 bundle 根）
    static func webRootDir() -> URL? {
        if let url = Bundle.main.url(forResource: "web", withExtension: nil) {
            return url
        }
        if let url = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        return nil
    }

    /// 入口页面：iPhone 用手机界面（web/m/index.html），iPad 暂用桌面界面
    static func entryPage() -> String {
        "m/index.html"   // iPad 也用同一套手机版 UI（桌面版太重，且这轮改的全是 m/）
    }

    /// 先渲染同色占位页，再导航到本地 HTTP 服务上的入口页（和 macOS 一样的防白屏流程）
    static func loadLocalUI(into web: WKWebView) {
        let page = entryPage()
        guard let dir = webRootDir(),
              FileManager.default.fileExists(atPath: dir.appendingPathComponent(page).path) else {
            NSLog("❌ 找不到 web/index.html，resourceURL=\(Bundle.main.resourceURL?.path ?? "nil")")
            BootOverlayView.shared.dismiss()
            web.loadHTMLString("""
            <html><body style="margin:0;background:#16181d;color:#e8e8ea;font:16px -apple-system;padding:40px">
            <h2>找不到 UI 资源</h2>
            <p>web/ 没有打进 App bundle。请确认 project.yml 里 ../web 以 folder reference 加入，
            且构建目录里存在 AnniePlayer.app/web/index.html。</p>
            </body></html>
            """, baseURL: nil)
            return
        }

        do {
            let port = try LocalServer.shared.start(rootDir: dir)
            guard let url = URL(string: "http://127.0.0.1:\(port)/\(page)") else {
                NSLog("❌ URL 构造失败，port=\(port)")
                return
            }
            NSLog("本地服务: http://127.0.0.1:\(port)  目录: \(dir.path)")

            // 占位页：立刻渲染，避免导航期间的白屏（与 macOS 相同的做法）
            let isDark = UITraitCollection.current.userInterfaceStyle == .dark
            let bootBg = isDark ? "#16181d" : "#f6f4ef"
            web.loadHTMLString(
                "<!DOCTYPE html><html><head>"
                + "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1,viewport-fit=cover\">"
                + "<style>html,body{margin:0;padding:0;height:100%;background:" + bootBg + ";}</style>"
                + "</head><body></body></html>",
                baseURL: nil)

            // 等占位页渲染一帧后再导航（同步直接 load 可能被 WebKit 合并掉）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                web.load(URLRequest(url: url))
            }
        } catch {
            NSLog("❌ 本地服务启动失败: \(error)")
            BootOverlayView.shared.dismiss()
            web.loadHTMLString("<h1 style='font-family:-apple-system'>本地服务启动失败</h1><p>\(error)</p>",
                               baseURL: nil)
        }
    }
}

#endif  // #if os(iOS)

#if os(iOS)

// MARK: - 一次性清理（0.1.2）

/// 只跑一次的清库：清原生偏好 + 缓存。标记写在 UserDefaults 里，清理后立刻写回。
enum FirstRunWipe {
    static let tag = "0.1.2-wipe2"
    private static let key = "annie.wipeTag"

    static func runIfNeeded() {
        let d = UserDefaults.standard
        if d.string(forKey: key) == tag { return }
        NSLog("[WIPE] 0.1.2 首次启动：清空设置 / 列表 / 主题 / 缓存")

        // ① 原生偏好：音量、自动播放、主题状态、续播、下载设置、各种 UI 标记全在标准域里
        if let bid = Bundle.main.bundleIdentifier {
            d.removePersistentDomain(forName: bid)
        }

        // ② 缓存目录：Documents/缓存（歌词 + 流缓存 + 临时文件），保留下载与曲库
        let fm = FileManager.default
        let cacheRoot = Platform.cacheRootDir()
        if let items = try? fm.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil) {
            for it in items { try? fm.removeItem(at: it) }
        }
        // 封面 / 图片这类系统缓存目录里我们自己的子目录
        if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first,
           let items = try? fm.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil) {
            for it in items where it.lastPathComponent != "Snapshots" {
                try? fm.removeItem(at: it)
            }
        }

        // ③ 列表数据：喜欢 / 歌单 / 曲库索引都在 Application Support/AnnieMac/library.json
        //    （音频文件在 Documents/下载 与用户的音乐文件夹里，不在这里，不会被删）
        let appSup = Platform.appSupportDir()
        for name in ["library.json", "library.json.bak", "library.backup.json", "resume.json"] {
            try? fm.removeItem(at: appSup.appendingPathComponent(name))
        }

        // ④ 写标记（要在清理之后，否则会被 removePersistentDomain 一起抹掉）
        d.set(tag, forKey: key)
        d.set(tag, forKey: "annie.wipeTag.ios")
        d.synchronize()
        NSLog("[WIPE] 完成，标记=\(tag)")
    }
}

// MARK: - 原生液态玻璃底栏（iOS 26+）

/// 2026-11-16 主人验收结论：**要的就是系统这块玻璃**。
///   分层必须正确：内容(网页) → 玻璃(原生 UIGlassEffect) → 图标/文字(UIKit)。
///   之前把玻璃直接叠在网页上，图标被压灰，就是因为图标还在网页层。
///   圆角 26 + continuous（主人确认这个圆角是对的）。
final class IOSGlassTabBar: UIView {

    private let glass = UIVisualEffectView(effect: GlassMaterial.bar())
    /// 2026-11-16 主人要回「滑块」：底栏里再放一块**系统玻璃**做选中滑块，弹簧滑动到当前格
    /* 2026-11-16 定稿（和 AM 一致的两态）：静止 = **纯色半透明填充**（label 色 12%，无高光无折射），
     *   只有按住/拖动那一瞬间才淡入液态玻璃（.clear）做透镜，松手立刻淡出。
     *   滑块拆成「容器 + 填充层 + 玻璃层」。 */
    private let lens = UIView()
    private let lensFill = UIView()
    private let lensGlass = UIVisualEffectView(effect: GlassMaterial.pressed())
    private var lensLeading: NSLayoutConstraint?
    private var lensWidth: NSLayoutConstraint?
    private var lensHeight: NSLayoutConstraint?
    private var isDragging = false
    private var dragBaseInset: CGFloat = 6
    private var buttons: [UIButton] = []
    private let items: [(key: String, symbol: String, title: String)] = [
        ("home", "house", "主页"),
        ("qobuz", "music.note.list", "Qobuz"),
        ("mine", "person.crop.circle", "我的"),
        ("online", "magnifyingglass", "搜索"),
    ]
    var onTap: ((String) -> Void)?

    /// 液态玻璃开关：关掉 → 实底（尺寸/动画不变，只换材质）
    func setFlat(_ flat: Bool) {
        glass.effect = flat ? nil : GlassMaterial.bar()
        glass.backgroundColor = flat ? .secondarySystemBackground : .clear
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.layer.cornerRadius = 26
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        /* 滑块：圆角/尺寸按同心内缩（栏高 52 - 8 = 44，圆角 22） */
        lens.translatesAutoresizingMaskIntoConstraints = false
        lens.layer.cornerRadius = 22
        lens.layer.cornerCurve = .continuous
        lens.clipsToBounds = true
        glass.contentView.addSubview(lens)

        lensFill.backgroundColor = UIColor.label.withAlphaComponent(0.12)
        lensFill.translatesAutoresizingMaskIntoConstraints = false
        lens.addSubview(lensFill)
        lensGlass.alpha = 0
        lensGlass.layer.cornerRadius = 22
        lensGlass.layer.cornerCurve = .continuous
        lensGlass.clipsToBounds = true
        lensGlass.translatesAutoresizingMaskIntoConstraints = false
        lens.addSubview(lensGlass)
        NSLayoutConstraint.activate([
            lensFill.topAnchor.constraint(equalTo: lens.topAnchor),
            lensFill.leadingAnchor.constraint(equalTo: lens.leadingAnchor),
            lensFill.trailingAnchor.constraint(equalTo: lens.trailingAnchor),
            lensFill.bottomAnchor.constraint(equalTo: lens.bottomAnchor),
            lensGlass.topAnchor.constraint(equalTo: lens.topAnchor),
            lensGlass.leadingAnchor.constraint(equalTo: lens.leadingAnchor),
            lensGlass.trailingAnchor.constraint(equalTo: lens.trailingAnchor),
            lensGlass.bottomAnchor.constraint(equalTo: lens.bottomAnchor),
        ])
        lensWidth = lens.widthAnchor.constraint(equalToConstant: 100)
        lensWidth?.isActive = true
        lensLeading = lens.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 6)
        lensLeading?.isActive = true
        lensHeight = lens.heightAnchor.constraint(equalToConstant: 44)
        lensHeight?.isActive = true
        NSLayoutConstraint.activate([
            lens.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
        ])
        /* 2026-11-16 主人要「拖动滑块」：手指在底栏上横向拖动，玻璃滑块 1:1 跟手，
         *   松手按最近一格吸附并切页 —— 和网页那套行为一致，只是改用系统玻璃。 */
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.cancelsTouchesInView = false
        glass.contentView.addGestureRecognizer(pan)
        /* 单点（不拖）走另一套：只做位移，不变宽；点当前这格则原地不动 */
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.require(toFail: pan)
        glass.contentView.addGestureRecognizer(tap)

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
        ])

        for (i, item) in items.enumerated() {
            var cfg = UIButton.Configuration.plain()
            cfg.image = UIImage(systemName: item.symbol)
            /* 2026-11-16 主人反馈「图标和文字太大」→ 图标 19pt→16pt，文字 12→10pt */
            cfg.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
            var title = AttributedString(item.title)
            title.font = UIFont.systemFont(ofSize: 10, weight: .medium)
            cfg.attributedTitle = title
            cfg.imagePlacement = .top
            cfg.imagePadding = 1
            cfg.contentInsets = .init(top: 6, leading: 0, bottom: 6, trailing: 0)
            cfg.baseForegroundColor = UIColor.secondaryLabel
            let b = UIButton(configuration: cfg)
            b.tag = i
            b.addTarget(self, action: #selector(tapped(_:)), for: .touchUpInside)
            stack.addArrangedSubview(b)
            buttons.append(b)
        }
        setActive("mine")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped(_ sender: UIButton) {
        guard sender.tag < items.count else { return }
        let key = items[sender.tag].key
        setActive(key)          // 先动滑块（手感优先），网页回传再校正一次
        onTap?(key)
    }

    /// 单点：直接位移（不放大）；点已选中的格 → 不动
    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        let x = g.location(in: glass.contentView).x
        let cell = bounds.width / CGFloat(max(1, items.count))
        let idx = max(0, min(items.count - 1, Int(x / cell)))
        let key = items[idx].key
        if key == activeKey { return }          // 原地单点：不动
        activeKey = key
        setActive(key)                          // setActive 只做位移（不放大）
        onTap?(key)
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        guard bounds.width > 0 else { return }
        let cell = bounds.width / CGFloat(max(1, items.count))
        let x = g.location(in: glass.contentView).x

        switch g.state {
        case .began:
            /* 2026-11-16 主人：「iOS 这边已经换成官方材质，原本那套设计应该直接删了」——
             *   旧设计 = 按住时整条栏 1.02 放大 + 滑块横向 +8 / 高度 44→50 + 材质切到液态玻璃，
             *   现在底栏本身就是系统玻璃，这套补偿全部删掉：按住只是"抓住滑块"，尺寸材质都不变。 */
            isDragging = true
            lens.layer.removeAllAnimations()
            glass.contentView.layer.removeAllAnimations()
            layoutIfNeeded()
            updateUnderHighlight(at: x, cell: cell)
        case .changed:
            let w = lensWidth?.constant ?? cell
            let half = w / 2
            let lo = dragBaseInset + half
            let hi = bounds.width - dragBaseInset - half
            lensLeading?.constant = min(max(x, lo), hi) - half
            updateUnderHighlight(at: x, cell: cell)
            layoutIfNeeded()
        case .ended, .cancelled, .failed:
            isDragging = false
            /* 松手：只做弹簧吸附，不切材质、不改尺寸（旧设计已删）。 */
            UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.72,
                           initialSpringVelocity: 0.6, options: [.beginFromCurrentState]) {
                self.transform = .identity
            }
            lensWidth?.constant = cell - dragBaseInset * 2
            lensHeight?.constant = 44
            let idx = max(0, min(items.count - 1, Int((x / cell).rounded(.down))))
            let v = g.velocity(in: glass.contentView).x
            lensLeading?.constant = cell * CGFloat(idx) + dragBaseInset
            UIView.animate(withDuration: 0.42, delay: 0,
                           usingSpringWithDamping: 0.72,
                           initialSpringVelocity: min(2.0, abs(v) / 600),
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.layoutIfNeeded()
            }
            let key = items[idx].key
            activeKey = key
            setActive(key)
            onTap?(key)
        default:
            break
        }
    }

    /// 拖动时：滑块压到哪一格，那一格就变高亮（其余回到次要色）
    private func updateUnderHighlight(at x: CGFloat, cell: CGFloat) {
        let idx = max(0, min(items.count - 1, Int(x / cell)))
        for (i, _) in items.enumerated() where i < buttons.count {
            let on = i == idx
            buttons[i].configuration?.baseForegroundColor = on ? (UIColor(named: "AccentRed") ?? .systemRed) : UIColor.label
        }
    }

    private var didLayoutLens = false

    override func layoutSubviews() {
        super.layoutSubviews()
        if !didLayoutLens, bounds.width > 0 {
            didLayoutLens = true
            moveLens(animated: false)
        }
    }


    /// 弹簧滑动滑块（和网页那套同源：带阻尼的 spring，不是线性过渡）
    private func moveLens(animated: Bool) {
        guard bounds.width > 0, let width = buttons.first?.bounds.width, width > 0 else { return }
        let cell = bounds.width / CGFloat(max(1, items.count))
        let inset: CGFloat = 6
        lensWidth?.constant = cell - inset * 2
        let idx = items.firstIndex { $0.key == activeKey } ?? 0
        lensLeading?.constant = cell * CGFloat(idx) + inset
        if animated {
            UIView.animate(withDuration: 0.42, delay: 0,
                           usingSpringWithDamping: 0.72, initialSpringVelocity: 0.9,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.layoutIfNeeded()
            }
        } else {
            layoutIfNeeded()
        }
    }

    private var activeKey: String = "mine"

    /// 网页切页签时同步高亮（网页仍是唯一的真相源）
    func setActive(_ key: String) {
        activeKey = key
        if !isDragging { moveLens(animated: true) }
        for (i, item) in items.enumerated() {
            guard i < buttons.count else { continue }
            let on = item.key == key
            /* 只改前景色：用 isSelected 会让 plain 配置自己画一块系统色高亮（实测是一块蓝底），
             *   那不是我们要的"选中态"，选中态应该由系统玻璃本身呈现。 */
            buttons[i].configuration?.baseForegroundColor = on ? (UIColor(named: "AccentRed") ?? .systemRed) : UIColor.label
        }
    }
}

/// 让平台公共的 Bridge 能拿到 iOS 的原生玻璃底栏（弱引用，避免生命周期纠缠）
final class GlassBarRegistry {
    static let shared = GlassBarRegistry()
    weak var bar: AnyObject?
    weak var player: AnyObject?
    private var playerToBar: NSLayoutConstraint?
    private var playerToSafe: NSLayoutConstraint?

    func attach(tabBar: UIView, player: UIView,
                playerBottomToBar: NSLayoutConstraint,
                playerBottomToSafe: NSLayoutConstraint) {
        self.bar = tabBar
        self.player = player
        self.playerToBar = playerBottomToBar
        self.playerToSafe = playerBottomToSafe
    }

    /// 三种布局：both（底栏+播放条）/ player（只有播放条沉到底）/ none（都收起，播放模式）
    func setMode(_ mode: String) {
        DispatchQueue.main.async {
            let tabHidden = (mode == "none")
            let playerHidden = (mode == "none")
            /* 进场播放模式：底栏要**先让开**（快），否则播放页封面从它下面划过时会"闪一下"；
             *   退出播放模式：慢一点、带弹簧从下方浮上来。 */
            let dur: TimeInterval = (mode == "none") ? 0.16 : 0.42
            let damping: CGFloat = (mode == "none") ? 1.0 : 0.86
            if let b = self.bar as? IOSGlassTabBar {
                b.alpha = 1
                b.isHidden = false
                UIView.animate(withDuration: dur, delay: 0,
                               usingSpringWithDamping: damping, initialSpringVelocity: 0.4,
                               options: [.beginFromCurrentState, .allowUserInteraction]) {
                    b.transform = tabHidden ? CGAffineTransform(translationX: 0, y: 140) : .identity
                    b.alpha = tabHidden ? 0 : 1
                } completion: { _ in
                    b.isHidden = tabHidden
                }
            }
            /* 调试开关：ANNIE_LOG_BARS=1 时把两条栏在动画起点/中途/终点的**呈现层** y 打出来，
             *   用来判断「退出播放模式时它们是从下面升上来，还是从上面掉下来」。 */
            if ProcessInfo.processInfo.environment["ANNIE_LOG_BARS"] == "1" {
                let barView: UIView? = (self.bar as? UIView)
                let plView: UIView? = (self.player as? UIView)
                let winH = Int(barView?.superview?.bounds.height ?? plView?.superview?.bounds.height ?? 0)
                func dump(_ tag: String) {
                    let by = (barView?.layer.presentation() as CALayer?)?.frame.minY ?? -9999
                    let py = (plView?.layer.presentation() as CALayer?)?.frame.minY ?? -9999
                    print("[BARS] \(mode) \(tag) barY=\(Int(by)) playerY=\(Int(py)) winH=\(winH)")
                }
                dump("t0")
                for t in [0.10, 0.25, 0.45] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + t) { dump("t\(t)") }
                }
            }
            guard let p: UIView = self.player as? UIView else { return }
            /* 2026-11-16 修「下拉退出播放模式时播放控件从上往下掉」：
             *   原来 none 模式下两条纵向约束都是 false，Auto Layout 没锚点 → 播放条被丢到 y≈0（屏幕顶），
             *   只是 alpha=0 看不见；退出播放模式时它就从屏幕顶一路落到栏上方。
             *   现在 none 也保留「栏上方」那条约束，只在原位做 transform 下沉 + 淡出，
             *   回来时自然从下面升上来。player 模式（子页面）才切换到贴底那条。 */
            self.playerToBar?.isActive = (mode != "player")
            self.playerToSafe?.isActive = (mode == "player")
            p.alpha = 1
            p.isHidden = false
            UIView.animate(withDuration: dur, delay: 0,
                           usingSpringWithDamping: damping, initialSpringVelocity: 0.4,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                p.transform = playerHidden ? CGAffineTransform(translationX: 0, y: 160) : .identity
                p.alpha = playerHidden ? 0 : 1
                p.superview?.layoutIfNeeded()
            } completion: { _ in
                p.isHidden = playerHidden
            }
        }
    }
    func setActive(_ tab: String) {
        if let b = bar as? IOSGlassTabBar { b.setActive(tab) }
    }
    func setVisible(_ visible: Bool) {
        setMode(visible ? "both" : "none")
    }
}

// MARK: - 原生液态玻璃 mini player（iOS 26+）

/// 2026-11-16：主人要求「劣质玻璃全换成官方这个」。
///   mini player 和底栏一样搬到原生层：系统玻璃 + UIKit 内容，网页只提供数据与动作回调。
final class IOSGlassMiniPlayer: UIView {

    private let glass = UIVisualEffectView(effect: GlassMaterial.bar())
    private let cover = UIImageView()
    private let titleLabel = UILabel()
    private let artistLabel = UILabel()
    private let prevBtn = UIButton(type: .system)
    private let playBtn = UIButton(type: .system)
    private let nextBtn = UIButton(type: .system)

    var onPrev: (() -> Void)?
    var onToggle: (() -> Void)?
    var onNext: (() -> Void)?
    var onOpen: (() -> Void)?

    private var coverToken = 0

    /// 液态玻璃开关：关掉 → 实底（尺寸/动画不变）
    func setFlat(_ flat: Bool) {
        glass.effect = flat ? nil : GlassMaterial.bar()
        glass.backgroundColor = flat ? .secondarySystemBackground : .clear
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.layer.cornerRadius = 24
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: glass.contentView.topAnchor, constant: 8),
            row.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 10),
            row.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -10),
            row.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor, constant: -8),
        ])

        cover.translatesAutoresizingMaskIntoConstraints = false
        cover.layer.cornerRadius = 10
        cover.layer.cornerCurve = .continuous
        cover.clipsToBounds = true
        cover.contentMode = .scaleAspectFill
        cover.backgroundColor = .tertiarySystemFill
        NSLayoutConstraint.activate([
            cover.widthAnchor.constraint(equalToConstant: 46),
            cover.heightAnchor.constraint(equalToConstant: 46),
        ])

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        artistLabel.font = .systemFont(ofSize: 11, weight: .regular)
        artistLabel.textColor = .secondaryLabel
        artistLabel.lineBreakMode = .byTruncatingTail
        let texts = UIStackView(arrangedSubviews: [titleLabel, artistLabel])
        texts.axis = .vertical
        texts.spacing = 1

        for b in [prevBtn, playBtn, nextBtn] {
            b.tintColor = .label
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 40).isActive = true
            b.heightAnchor.constraint(equalToConstant: 40).isActive = true
        }
        prevBtn.setImage(UIImage(systemName: "backward.end.fill"), for: .normal)
        nextBtn.setImage(UIImage(systemName: "forward.end.fill"), for: .normal)
        playBtn.setImage(UIImage(systemName: "play.fill"), for: .normal)
        prevBtn.addTarget(self, action: #selector(tapPrev), for: .touchUpInside)
        playBtn.addTarget(self, action: #selector(tapPlay), for: .touchUpInside)
        nextBtn.addTarget(self, action: #selector(tapNext), for: .touchUpInside)

        row.addArrangedSubview(cover)
        row.addArrangedSubview(texts)
        texts.setContentHuggingPriority(.defaultLow, for: .horizontal)
        row.addArrangedSubview(prevBtn)
        row.addArrangedSubview(playBtn)
        row.addArrangedSubview(nextBtn)

        let tap = UITapGestureRecognizer(target: self, action: #selector(tapBody(_:)))
        glass.contentView.addGestureRecognizer(tap)
        titleLabel.text = "未在播放"
        artistLabel.text = "选一首歌开始"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapPrev() { onPrev?() }
    @objc private func tapPlay() { onToggle?() }
    @objc private func tapNext() { onNext?() }
    @objc private func tapBody(_ g: UITapGestureRecognizer) {
        // 只响应空白区域（按钮自己会吃掉自己的点击）
        let p = g.location(in: glass.contentView)
        for b in [prevBtn, playBtn, nextBtn] where b.frame.insetBy(dx: -6, dy: -6).contains(p) { return }
        onOpen?()
    }

    /// 网页推过来的播放状态
    func update(title: String, artist: String, coverURL: String, playing: Bool) {
        titleLabel.text = title.isEmpty ? "未在播放" : title
        artistLabel.text = artist
        playBtn.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill"), for: .normal)
        guard !coverURL.isEmpty, let url = URL(string: coverURL) else { return }
        coverToken += 1
        let token = coverToken
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self, token == self.coverToken, let data, let img = UIImage(data: data) else { return }
            DispatchQueue.main.async { self.cover.image = img }
        }.resume()
    }
}

/// 原生 mini player 的登记表（Bridge 通过它更新）
final class GlassPlayerRegistry {
    static let shared = GlassPlayerRegistry()
    weak var player: AnyObject?
    func update(_ d: [String: Any]) {
        if let p = player as? IOSGlassMiniPlayer {
            p.update(title: d["title"] as? String ?? "",
                     artist: d["artist"] as? String ?? "",
                     coverURL: d["cover"] as? String ?? "",
                     playing: d["playing"] as? Bool ?? false)
        }
    }
}

// MARK: - 原生液态玻璃「返回」按钮（iOS 26+）

/// 2026-11-16：主人说子页面「顶栏没必要，留个返回按钮就行，带着液态玻璃」。
///   所以顶栏整条去掉，只留一颗圆形系统玻璃返回键，由原生绘制（网页只管显隐与动作）。
@available(iOS 26.0, *)
final class IOSGlassBackButton: UIView {
    /* 2026-11-16 主人：「返回键也去掉玻璃效果」→ 改成一枚扁平的半透明圆钮（无模糊无折射）。 */
    private let bg = UIView()
    private let icon = UIImageView()
    var onTap: (() -> Void)?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        alpha = 0

        bg.backgroundColor = UIColor.label.withAlphaComponent(0.10)
        bg.translatesAutoresizingMaskIntoConstraints = false
        bg.layer.cornerRadius = 20
        bg.layer.cornerCurve = .continuous
        bg.clipsToBounds = true
        addSubview(bg)
        NSLayoutConstraint.activate([
            bg.topAnchor.constraint(equalTo: topAnchor),
            bg.leadingAnchor.constraint(equalTo: leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: trailingAnchor),
            bg.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        icon.image = UIImage(systemName: "chevron.backward",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        icon.tintColor = .label
        icon.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: bg.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        bg.addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func handleTap() { onTap?() }

    func setShown(_ shown: Bool) {
        if shown {
            isHidden = false
            UIView.animate(withDuration: 0.28, delay: 0,
                           usingSpringWithDamping: 0.86, initialSpringVelocity: 0.4,
                           options: [.beginFromCurrentState]) {
                self.alpha = 1
            }
        } else {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState]) {
                self.alpha = 0
            } completion: { _ in
                self.isHidden = true
            }
        }
    }
}

/// 2026-11-16 调试：真实屏幕帧率探针（CADisplayLink 统计帧间隔）。
///   网页侧 rAF 测不出 GPU 卡顿，这个能。启动时带 ANNIE_LOG_FPS=1 才开。
final class FPSProbe {
    static let shared = FPSProbe()
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var frames = 0
    private var sum: CFTimeInterval = 0
    private var worst: CFTimeInterval = 0
    private var t0: CFTimeInterval = 0

    func start() {
        guard link == nil else { return }
        t0 = CACurrentMediaTime()
        link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link?.add(to: .main, forMode: .common)
        NSLog("[FPS] 探针启动")
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = CACurrentMediaTime()
        if last > 0 {
            let dt = now - last
            frames += 1
            sum += dt
            worst = max(worst, dt)
            if now - t0 >= 2.0, frames > 0 {
                NSLog(String(format: "[FPS] frames=%d avg=%.1fms worst=%.1fms",
                             frames, sum / Double(frames) * 1000, worst * 1000))
                frames = 0; sum = 0; worst = 0; t0 = now
            }
        }
        last = now
    }
}

/// 材质工厂（2026-11-16）：同一套控件在 iOS 26+ 用液态玻璃，老系统用「标准材料」。
///   这样 iPad（iPadOS 17 等）也能用同一套原生底栏 / mini player（同样的图标、配色、按压拖动手感），
///   只是材质降级，而不是退回网页那套仿的。
enum GlassMaterial {
    static var hasLiquidGlass: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }
    /// 常态：26+ 液态玻璃；老系统 systemMaterial（半透 + 模糊）
    static func bar() -> UIVisualEffect {
        if #available(iOS 26.0, *) { return UIGlassEffect(style: .regular) }
        return UIBlurEffect(style: .systemMaterial)
    }
    /// 按下/拖动：26+ 更透的 clear 玻璃；老系统更薄的材料
    static func pressed() -> UIVisualEffect {
        if #available(iOS 26.0, *) { return UIGlassEffect(style: .clear) }
        return UIBlurEffect(style: .systemUltraThinMaterial)
    }
}

/// 液态玻璃总开关（2026-11-16 主人：「设置里加个液态玻璃开关，关掉就变成 iOS 以前那种扁平 UI，
///   尺寸和动画不变」）。
///   只切**材质**：玻璃 → 实底；frame、约束、动画参数一律不动。
final class GlassStyle {
    static let shared = GlassStyle()
    var flat = false
    weak var bar: AnyObject?
    weak var player: AnyObject?
    private var searches: [String: AnyObject] = [:]

    func register(bar: AnyObject?) { self.bar = bar }
    func register(player: AnyObject?) { self.player = player }
    func registerSearch(scope: String, field: AnyObject) { searches[scope] = field }

    func apply() {
        guard #available(iOS 26.0, *) else { return }
        (bar as? IOSGlassTabBar)?.setFlat(flat)
        (player as? IOSGlassMiniPlayer)?.setFlat(flat)
        for (_, f) in searches { (f as? IOSGlassSearchField)?.setFlat(flat) }
    }
}

/// 返回键登记表
final class GlassBackRegistry {
    static let shared = GlassBackRegistry()
    weak var button: AnyObject?
    func setShown(_ shown: Bool) {
        if #available(iOS 26.0, *), let b = button as? IOSGlassBackButton { b.setShown(shown) }
    }
}

// MARK: - 原生液态玻璃分段栏（单曲 / 歌手 / 专辑）

/// 分段栏（单曲 / 歌手 / 专辑）—— 2026-11-16 主人改口径：
///   「把单曲歌手专辑的液态玻璃效果去掉，用以前 iOS 那种扁平化 UI」。
///   所以这里**不再用系统玻璃**：轨道 = 一层浅灰填充，选中块 = 实心胶囊 + 细阴影（经典 UISegmentedControl 观感）。
///   按压/拖动只做位移 + 轻微放大，不切材质。位置由网页给，tap/拖动回传索引。
@available(iOS 26.0, *)
final class IOSGlassSegmented: UIView {

    private let track = UIView()
    private let lens = UIView()
    private var buttons: [UIButton] = []
    private var lensLeading: NSLayoutConstraint?
    private var lensWidth: NSLayoutConstraint?
    private var labels: [String] = []
    var onPick: ((Int) -> Void)?
    private var activeIdx = 0
    private var isDragging = false
    var onInteract: (() -> Void)?          // 有交互时告诉网页「别收搜索」之类的（当前用不到）

    init(labels: [String]) {
        super.init(frame: .zero)
        self.labels = labels
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = []
        isHidden = true

        /* 轨道：扁平浅灰（浅色模式=黑 10%，深色模式=白 10%） */
        track.backgroundColor = UIColor.label.withAlphaComponent(0.10)
        track.layer.cornerCurve = .continuous
        track.translatesAutoresizingMaskIntoConstraints = false
        addSubview(track)
        NSLayoutConstraint.activate([
            track.topAnchor.constraint(equalTo: topAnchor),
            track.leadingAnchor.constraint(equalTo: leadingAnchor),
            track.trailingAnchor.constraint(equalTo: trailingAnchor),
            track.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        /* 选中块：实心 + 细阴影（经典扁平分段栏） */
        lens.backgroundColor = .systemBackground
        lens.layer.cornerCurve = .continuous
        lens.layer.shadowColor = UIColor.black.cgColor
        lens.layer.shadowOpacity = 0.10
        lens.layer.shadowRadius = 2.5
        lens.layer.shadowOffset = CGSize(width: 0, height: 1)
        lens.translatesAutoresizingMaskIntoConstraints = false
        addSubview(lens)
        lensWidth = lens.widthAnchor.constraint(equalToConstant: 80)
        lensWidth?.isActive = true
        lensLeading = lens.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4)
        lensLeading?.isActive = true
        NSLayoutConstraint.activate([
            lens.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            lens.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        /* 按住拖动：整条轻微放大 + 选中块跟手；松手弹簧吸附（扁平 UI 不切材质） */
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.cancelsTouchesInView = false
        addGestureRecognizer(pan)
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.require(toFail: pan)
        addGestureRecognizer(tap)

        for (i, t) in labels.enumerated() {
            var cfg = UIButton.Configuration.plain()
            var title = AttributedString(t)
            title.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
            cfg.attributedTitle = title
            cfg.baseForegroundColor = .label
            let b = UIButton(configuration: cfg)
            b.tag = i
            b.addTarget(self, action: #selector(tapped(_:)), for: .touchUpInside)
            stack.addArrangedSubview(b)
            buttons.append(b)
        }
        setActive(0, animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped(_ b: UIButton) {
        activeIdx = b.tag
        setActive(b.tag, animated: true)
        onPick?(b.tag)
    }

    private func cellWidth() -> CGFloat {
        bounds.width / CGFloat(max(1, labels.count))
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        guard bounds.width > 0 else { return }
        let x = g.location(in: self).x
        let idx = max(0, min(labels.count - 1, Int(x / cellWidth())))
        if idx == activeIdx { return }
        activeIdx = idx
        setActive(idx, animated: true)
        onPick?(idx)
    }

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        guard bounds.width > 0 else { return }
        let cell = cellWidth()
        let x = g.location(in: self).x

        switch g.state {
        case .began:
            isDragging = true
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
                self.transform = CGAffineTransform(scaleX: 1.02, y: 1.02)
            }
            lensWidth?.constant = cell - 8 + 8      // 按住：变宽
            moveLens(to: x, cell: cell)
            layoutIfNeeded()
        case .changed:
            moveLens(to: x, cell: cell)
            layoutIfNeeded()
        case .ended, .cancelled, .failed:
            isDragging = false
            UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.72,
                           initialSpringVelocity: 0.6, options: [.beginFromCurrentState]) {
                self.transform = .identity
                self.layoutIfNeeded()
            }
            lensWidth?.constant = cell - 8
            let idx = max(0, min(labels.count - 1, Int((x / cell).rounded(.down))))
            lensLeading?.constant = cell * CGFloat(idx) + 4
            UIView.animate(withDuration: 0.38, delay: 0, usingSpringWithDamping: 0.74,
                           initialSpringVelocity: 0.5,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.layoutIfNeeded()
            }
            if idx != activeIdx {
                activeIdx = idx
                for (i, b) in buttons.enumerated() {
                    b.configuration?.baseForegroundColor = (i == idx) ? .label : .secondaryLabel
                }
                onPick?(idx)
            }
        default:
            break
        }
    }

    private func moveLens(to x: CGFloat, cell: CGFloat) {
        let w = lensWidth?.constant ?? cell
        let half = w / 2
        let lo = 4 + half
        let hi = bounds.width - 4 - half
        lensLeading?.constant = min(max(x, lo), hi) - half
    }

    func setActive(_ idx: Int, animated: Bool) {
        guard bounds.width > 0 else { return }
        let cell = bounds.width / CGFloat(max(1, labels.count))
        lensWidth?.constant = cell - 8
        lensLeading?.constant = cell * CGFloat(idx) + 4
        for (i, b) in buttons.enumerated() {
            b.configuration?.baseForegroundColor = (i == idx) ? .label : .secondaryLabel
        }
        if animated {
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.78,
                           initialSpringVelocity: 0.6, options: [.beginFromCurrentState]) {
                self.layoutIfNeeded()
            }
        } else {
            layoutIfNeeded()
        }
    }

    /* `enter` > 0：从下方 enter 处浮入并淡入（进「在线」且点开搜索时） */
    func place(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, enter: CGFloat = 0) {
        track.layer.cornerRadius = h / 2
        lens.layer.cornerRadius = max(2, (h - 8) / 2)
        let target = CGRect(x: x, y: y, width: w, height: h)
        let wasHidden = isHidden
        if wasHidden && enter > 0 {
            frame = CGRect(x: x, y: y + enter, width: w, height: h)
            layoutIfNeeded()
            isHidden = false
            alpha = 0
            UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.9,
                           initialSpringVelocity: 0.8,
                           options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.frame = target
                self.alpha = 1
            }
            return
        }
        frame = target
        alpha = 1
        isHidden = false
        setNeedsLayout()
    }

    func fadeOut(offset: CGFloat) {
        guard !isHidden else { return }
        var f = frame
        f.origin.y += offset
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseIn, .beginFromCurrentState]) {
            self.frame = f
            self.alpha = 0
        } completion: { _ in
            self.isHidden = true
            self.alpha = 1
        }
    }
}

/// 原生液态玻璃搜索框（iOS 26+）
/// 2026-11-16：网页那条搜索框是 CSS 仿的磨砂，主人要求「劣质的全换成官方的」。
///   这里用系统玻璃做胶囊，真正的输入交给 UITextField；网页那条只留位置（透明），
///   文字双向同步：原生编辑 → `window.__nativeSearchInput(scope, text)`；网页改值 → 原生 setText。
@available(iOS 26.0, *)
final class IOSGlassSearchField: UIView, UITextFieldDelegate {

    /* 2026-11-16 主人改口径（第二版）：「常驻的搜索框做成半透磨砂效果，点击搜索再变成液态玻璃」。
     *   → 静止 = 系统磨砂材质（UIBlurEffect .systemThinMaterial，半透、有模糊、没有液态玻璃的折射/高光）；
     *     聚焦 = 液态玻璃（UIGlassEffect .regular）。两层淡入淡出切换。 */
    private let frost = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
    private let icon = UIImageView()
    private let field = UITextField()
    let scope: String
    var onText: ((String) -> Void)?
    var onReturn: (() -> Void)?
    var onFocus: ((Bool) -> Void)?
    /// 原生最后一次发给网页的文本，避免网页回推同值时反复 set
    private var lastPushed = ""

    init(scope: String) {
        self.scope = scope
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = []
        isHidden = true

        clipsToBounds = true
        layer.cornerCurve = .continuous

        /* 静止态：半透磨砂（iOS 常见材质） */
        frost.layer.cornerRadius = 12
        frost.layer.cornerCurve = .continuous
        frost.clipsToBounds = true
        frost.translatesAutoresizingMaskIntoConstraints = false
        frost.isUserInteractionEnabled = false
        addSubview(frost)
        NSLayoutConstraint.activate([
            frost.topAnchor.constraint(equalTo: topAnchor),
            frost.leadingAnchor.constraint(equalTo: leadingAnchor),
            frost.trailingAnchor.constraint(equalTo: trailingAnchor),
            frost.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        glass.layer.cornerRadius = 12
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        glass.alpha = 0                       // 聚焦才淡入
        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.isUserInteractionEnabled = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        icon.image = UIImage(systemName: "magnifyingglass",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)

        field.font = .systemFont(ofSize: 15)
        field.textColor = .label
        field.tintColor = .systemRed
        field.borderStyle = .none
        field.backgroundColor = .clear
        field.returnKeyType = .search
        field.clearButtonMode = .whileEditing
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.delegate = self
        field.addTarget(self, action: #selector(editingChanged), for: .editingChanged)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func editingChanged() {
        let t = field.text ?? ""
        lastPushed = t
        onText?(t)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        /* 2026-11-16 主人：「搜索完结果之后搜索框也变回扁平 UI」→ 回车上屏即失焦，
         *   搜索框从液态玻璃淡回扁平实底，键盘也一起收。 */
        onReturn?()
        textField.resignFirstResponder()
        return true
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        setFocusedAppearance(true)
        onFocus?(true)
    }
    func textFieldDidEndEditing(_ textField: UITextField) {
        setFocusedAppearance(false)
        onFocus?(false)
    }

    /// 液态玻璃开关：关掉 → 磨砂与玻璃都变实底（尺寸/动画不变）
    func setFlat(_ flat: Bool) {
        isFlat = flat
        if #available(iOS 26.0, *) {
            frost.effect = flat ? nil : UIBlurEffect(style: .systemThinMaterial)
            glass.effect = flat ? nil : UIGlassEffect(style: .regular)
        }
        frost.backgroundColor = flat ? .secondarySystemBackground : .clear
        glass.backgroundColor = flat ? flatFocusedColor : .clear
        setFocusedAppearance(field.isFirstResponder)
    }

    private let flatFocusedColor = UIColor.tertiarySystemFill
    private var isFlat = false

    /// 聚焦 → 切液态玻璃；失焦 → 回到半透磨砂。
    func setFocusedAppearance(_ focused: Bool) {
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState]) {
            self.glass.alpha = focused ? 1 : 0
            self.frost.alpha = focused ? 0 : 1
        }
    }

    func setPlaceholder(_ s: String) {
        field.attributedPlaceholder = NSAttributedString(
            string: s,
            attributes: [.foregroundColor: UIColor.secondaryLabel,
                         .font: UIFont.systemFont(ofSize: 15)])
    }

    /// 网页改的值同步进来（仅在不是用户正在输入的那份时覆盖）
    func setText(_ s: String) {
        if (field.text ?? "") == s { return }
        if field.isFirstResponder && s == lastPushed { return }
        field.text = s
        lastPushed = s
    }

    /// 落位（每个页面各一个实例，切页不位移，所以不再需要动画参数）
    func place(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
        let target = CGRect(x: x, y: y, width: w, height: h)
        /* 2026-11-16 主人：「这圆角不好看，底栏那个好看」→ 跟底栏一样做**胶囊**（半径 = 高度/2 + 连续曲率） */
        layer.cornerRadius = h / 2
        glass.layer.cornerRadius = h / 2
        frost.layer.cornerRadius = h / 2
        let wasHidden = isHidden
        if wasHidden {
            frame = target
            isHidden = false
            alpha = 0
            /* 2026-11-16 主人：「切换界面的时候搜索框和类别栏会卡顿」→
             *   切页期间原生浮层先收起，落位后再淡入（不做位移动画，避免和页面滑动互相追）。 */
            UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState]) {
                self.alpha = 1
            }
            return
        }
        frame = target
    }

    func resign() {
        field.resignFirstResponder()
        setFocusedAppearance(false)
    }

    func debugFocus() {
        setFocusedAppearance(true)
        onFocus?(true)
        _ = field.becomeFirstResponder()
    }

    func debugReturn() {
        _ = textFieldShouldReturn(field)
    }

    /// 调试：外部塞文字并走一遍真正的编辑回调（验证原生→网页那条链路）
    func debugType(_ s: String) {
        field.text = s
        field.sendActions(for: .editingChanged)
    }
}

/// 搜索框登记表（2026-11-16：mine / online **两个独立实例**）
///   搜索框已改成「常驻半透磨砂 + 聚焦液态玻璃」，切页不再重建玻璃，所以不需要共用；
///   共用反而会互相打断（一个 page 的焦点/文字串到另一个 page）。
final class GlassSearchRegistry {
    static let shared = GlassSearchRegistry()
    private var fields: [String: AnyObject] = [:]

    func register(scope: String, field: AnyObject) { fields[scope] = field }

    func place(scope: String, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat,
               placeholder: String?, value: String?) {
        guard #available(iOS 26.0, *), let f = fields[scope] as? IOSGlassSearchField else { return }
        if let p = placeholder { f.setPlaceholder(p) }
        if let v = value { f.setText(v) }
        f.place(x: x, y: y, w: w, h: h)
    }

    func hide(scope: String) {
        guard #available(iOS 26.0, *), let f = fields[scope] as? IOSGlassSearchField else { return }
        f.resign()
        f.isHidden = true
    }

    /// 调试：程序化聚焦（真机没法远程点触摸，用来验证聚焦态外观与分段栏出现）
    func debugFocus(scope: String) {
        guard #available(iOS 26.0, *), let f = fields[scope] as? IOSGlassSearchField else { return }
        f.debugFocus()
    }

    /// 调试：模拟按键盘上的「搜索」
    func debugReturn(scope: String) {
        guard #available(iOS 26.0, *), let f = fields[scope] as? IOSGlassSearchField else { return }
        f.debugReturn()
    }

    func debugType(scope: String, text: String) {
        guard #available(iOS 26.0, *), let f = fields[scope] as? IOSGlassSearchField else { return }
        f.debugType(text)
    }
}

/// 分段栏登记表
final class GlassSegRegistry {
    static let shared = GlassSegRegistry()
    weak var seg: AnyObject?
    func place(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, active: Int, enter: CGFloat = 0) {
        guard #available(iOS 26.0, *), let s = seg as? IOSGlassSegmented else { return }
        s.place(x: x, y: y, w: w, h: h, enter: enter)
        s.setActive(active, animated: false)
    }
    func hide() {
        guard #available(iOS 26.0, *), let s = seg as? IOSGlassSegmented else { return }
        s.isHidden = true
    }
    func fadeOut(offset: CGFloat) {
        guard #available(iOS 26.0, *), let s = seg as? IOSGlassSegmented else { return }
        s.fadeOut(offset: offset)
    }
}

#endif  // #if os(iOS) — iOS 26 液态玻璃 / FirstRunWipe 等宿主专用代码
