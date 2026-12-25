import UIKit
import AVKit
import MelismaBackground
import MediaPlayer

/// 播放页（新版）：纯手动 frame 布局，竖屏/横屏/四态面板 + 形变时的「内容上升」偏移。
/// 数据和交互全部通过属性/回调交给 V1PlayerController。
final class V1PlayerPage: UIView, UIScrollViewDelegate {

    enum Pane: Int { case cover = 0, lyrics = 1, lyricsPure = 2, list = 3 }

    // MARK: - 回调
    var onPrev: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    var onStar: (() -> Void)?
    var onMore: ((UIView) -> Void)?
    var onAirPlay: (() -> Void)?
    var onCollapse: (() -> Void)?
    var onQueue: (() -> Void)?
    var onLyricsTap: (() -> Void)?
    /// 点队列某一行 → 播那一首（索引 = queue 数组下标）
    var onPickQueueIndex: ((Int) -> Void)?
    /// 长按拖拽排序：把「这一首」挪到「那一首」的位置（参数是 queue 数组下标）
    var onReorderQueue: ((Int, Int) -> Void)?
    // 四个模式按钮（AM 定义的语义）：随机 / 三态循环 / 喜好推荐 / 交叉淡入
    var onShuffleTap: (() -> Void)?
    var onRepeatTap: (() -> Void)?
    var onAutoplayTap: (() -> Void)?
    var onCrossfadeTap: (() -> Void)?
    /// 模式按钮状态由控制器维护，页面只负责画
    var isShuffleOn = false { didSet { paintPills() } }
    /// 0 列表循环 / 1 单曲循环 / 2 单次列表（按钮变灰）
    var repeatMode = 0 { didSet { paintPills() } }
    var isAutoplayOn = false { didSet { paintPills() } }
    var isCrossfadeOn = false { didSet { paintPills() } }
    /// 分区副标题里的来源名（「来自×××」）
    var queueSourceName = "播放队列" { didSet { rebuildList() } }
    /// 点封面：封面态 → 歌词态；歌词态的小封面 → 回封面态（AM 行为）
    var onCoverTap: (() -> Void)?
    /// 当前播放项在 queue 里的下标（列表面板用来高亮）
    var currentQueueIndex: Int = -1 { didSet { if oldValue != currentQueueIndex { rebuildList() } } }
    var onSeek: ((Double) -> Void)?
    var onVolume: ((Double) -> Void)?          // 0…1

    // MARK: - 数据
    var songTitle: String = "" { didSet { nameLabel.text = songTitle } }
    var songArtist: String = "" { didSet { artistLabel.text = songArtist; refreshArtistMenu() } }
    var artwork: UIImage? {
        didSet { cover.image = artwork }
    }
    /// 播放页背景只认这一张（点开那一刻的缩略图模糊），之后大图到了也不替换，
    /// 否则会看见背景「换图」的那一下。将来自定义壁纸也走这里。
    var backdrop: UIImage? {
        didSet {
            if let custom = V1CustomBG.playerBackdropImage() {
                fluidBackdrop?.isHidden = true
                bgImage.isHidden = false
                bgImage.image = custom
                applyTone()
                return
            }
            let mode = UserDefaults.standard.string(forKey: "v1.pref.playerbg") ?? "封面模糊"
            if mode == "纯黑" {
                fluidBackdrop?.isHidden = true
                bgImage.isHidden = false
                bgImage.image = nil
                backgroundColor = .black
            } else if mode == "深灰" {
                fluidBackdrop?.isHidden = true
                bgImage.isHidden = false
                bgImage.image = nil
                backgroundColor = UIColor(white: 0.08, alpha: 1)
            } else {
                // 播放页背景：取封面主色 → 压暗 → 模糊渐变（上亮下暗）
                fluidBackdrop?.isHidden = true
                bgImage.isHidden = false
                bgImage.image = backdrop?.v1DominantBlurred()
            }
            applyTone()
        }
    }

    private var fluidBackdrop: FluidBackdropView?
    private func ensureFluidBackdrop() -> FluidBackdropView {
        if let f = fluidBackdrop { return f }
        let f = FluidBackdropView(frame: bounds)
        f.configuration = BackdropConfiguration(saturation: 1.05, dimAmount: 0.45,
                                                shadowLift: 0.0, brightness: 0.85,
                                                blurScale: 1.0, foldIntensity: 0.5)
        f.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        f.isUserInteractionEnabled = false
        insertSubview(f, at: 0)
        fluidBackdrop = f
        return f
    }
    var isPlaying: Bool = false { didSet { paintPlay(); applyPlayStateCoverScale(); fluidBackdrop?.isPlaying = isPlaying } }
    var isStarred: Bool = false { didSet { paintStar() } }
    /// 歌词/列表面板里是滚动视图：此时不要让父级「下拉收起」抢手势，否则歌词滑不动
    var isPaneScrollable: Bool { pane == .lyrics || pane == .lyricsPure || pane == .list }
    var duration: Double = 0 { didSet { paintTime() } }
    var position: Double = 0 { didSet { paintTime() } }
    var lyricLines: [(Double, String)] = [] {
        didSet {
            lyricsView.setLyrics(lyricLines.map { V1LyricLine(time: $0.0, text: $0.1) })
            updateLyrics(time: position, animated: false)
        }
    }
    var queue: [[String: Any]] = [] { didSet { rebuildList() } }
    var pane: Pane = .cover {
        didSet {
            if pane != oldValue {
                if pane == .lyrics { lyricsEnteredAt = CACurrentMediaTime(); armImmersiveTimer() }
                else {
                    immersiveTimer?.invalidate(); immersiveTimer = nil
                    if lyricsImmersive { setLyricsImmersive(false) }
                }
                paneAnimPending = true          // 封面大↔小的非线性缩放+位移过渡
                // 列表面板：沿用上一代设计的上滑淡入（34pt / 0.45s / cubic-bezier(.22,1,.36,1)）
                // 离开列表：把折叠造成的位移/淡出复位，别带给别的面板
                if oldValue == .list {
                    listScroll.contentOffset = .zero
                    listScroll.transform = .identity
                    listScroll.alpha = 1
                    resetListScrollState()
                    setNeedsLayout()
                }
                if pane == .list {
                    listScroll.contentOffset = .zero
                    resetListScrollState()
                    pinTitleLabel.alpha = 0
                    pinSubLabel.alpha = 0
                    // 内容区（队列）从下方 34pt 滑入 + 淡入，与封面的缩放位移同时进行
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.pane == .list else { return }
                        self.layoutIfNeeded()
                        self.listScroll.setContentOffset(.zero, animated: false)   // 每次打开队列都从最顶上开始
                        self.slideInContent(self.listScroll, dy: 34)
                    }
                } else if pane == .lyrics || pane == .lyricsPure {
                    // 歌词从下方 28pt 滑入 + 淡入
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        guard self.pane == .lyrics || self.pane == .lyricsPure else { return }
                        self.layoutIfNeeded()
                        self.slideInContent(self.lyricsView, dy: 28)
                    }
                }
            }
            setNeedsLayout()
        }
    }
    /// 形变用：内容整体下移多少（0 = 到位）
    var riseOffset: CGFloat = 0 { didSet { setNeedsLayout() } }
    /// 形变用：由转场直接指定封面矩形（nil = 用布局算出来的位置）
    var coverMorphRect: CGRect? { didSet { setNeedsLayout() } }
    var coverMorphRadius: CGFloat = 10

    // MARK: - 视图
    private let bgImage = UIImageView()
    private let dim = UIView()
    private let cover = UIImageView()
    private let nameLabel = UILabel()
    private let artistLabel = UILabel()

    // AM-DOWN-65：这两行标题只被根控制器**读取 alpha**（T1′ 里页面文字独立淡入）。
    //   归属迁移（attach/detach + transitionOwnedLabels + 下标记录）随 T1 一并删除：
    //   两个 label 从此常驻本页，布局照旧由 layoutSubviews 负责。
    var transitionTitleLabel: UILabel { nameLabel }
    var transitionArtistLabel: UILabel { artistLabel }
    /// 点歌手名 → 弹“前往专辑 / 前往艺人”小列表
    var onArtistTap: (() -> Void)?
    /// 原生 UIMenu 版（图标 + 副标题）
    var onArtistMenu: (() -> UIMenu?)?
    private let artistMenuButton = UIButton(type: .system)
    @objc private func tapArtistLabel() { onArtistTap?() }
    func refreshArtistMenu() { artistMenuButton.menu = onArtistMenu?() }
    private let star = UIButton(type: .system)
    private let more = UIButton(type: .system)
    private let progressBar = UIView()
    private let progressFill = UIView()
    private let elapsed = UILabel()
    private let remain = UILabel()
    private let prevBtn = UIButton(type: .system)
    private let playBtn = UIButton(type: .system)
    private let nextBtn = UIButton(type: .system)
    private let volume = UIView()
    // 进度条 / 音量条的交互（条本身只有 7pt 高，单独加一层透明热区）
    private let progressHit = UIView()
    /// 系统音量：用 MPVolumeView（公开 API）承载，放在屏幕外，靠它内部的 UISlider 改系统音量
    private let systemVolume = MPVolumeView()
    private var volumeTouched = false
    private var volProbeLogged = false
    private var airplayProbeLogged = false
    private var lastVolumeWrite: CFTimeInterval = 0
    private var systemVolumeSlider: UISlider? {
        // iOS 26/27 的 MPVolumeView 把 slider 藏得深了，不能只找一层子视图
        func find(_ v: UIView) -> UISlider? {
            if let s = v as? UISlider { return s }
            for sub in v.subviews { if let s = find(sub) { return s } }
            return nil
        }
        return find(systemVolume)
    }
    private let volumeHit = UIView()
    // 用「零时长长按」代替 UIPan：UIPan 要手指移动 ~10pt 才进入 began，
    // 滑块会显得迟滞；minimumPressDuration = 0 时按下即 began，跟手最紧。
    private(set) lazy var progressPan: UILongPressGestureRecognizer = {
        let g = UILongPressGestureRecognizer(target: self, action: #selector(handleScrub(_:)))
        g.minimumPressDuration = 0
        g.allowableMovement = .greatestFiniteMagnitude
        return g
    }()
    private(set) lazy var volumePan: UILongPressGestureRecognizer = {
        let g = UILongPressGestureRecognizer(target: self, action: #selector(handleVolume(_:)))
        g.minimumPressDuration = 0
        g.allowableMovement = .greatestFiniteMagnitude
        return g
    }()
    /// 拖动进度时的临时比例（nil = 不在拖动）
    private var scrubRatio: CGFloat?
    /// 音量条显示比例（本页自己的状态；交互后同步给引擎）
    private var volumeRatio: CGFloat = 0.7
    /// 供面板切换后重新居中：由 highlightLyric 记录
    private var currentLyricIndexForScroll = -1
    // MARK: 歌词沉浸态（照搬上一代播放页的规则：进歌词满 3s + 播放中 + 2s 无操作 → 收起控件）
    private var lyricsImmersive = false
    private var appliedFocusPos: Double? = nil
    private var scrollAccum: CGFloat = 0
    private let lyricsClipMask = CALayer()
    /// 面板切换过渡：上一帧的封面框 / 待播动画标志
    private var lastCoverRectForAnim: CGRect = .zero
    private var paneAnimPending = false
    /// 旋转过渡用：上一帧的歌词框与屏幕朝向
    private var lastLyricsFrame: CGRect = .zero
    private var immersiveTimer: Timer?
    private var lyricsEnteredAt: CFTimeInterval = 0
    private let volumeFill = UIView()
    private let volLow = UIImageView()
    private let volHigh = UIImageView()
    private let tools = UIStackView()
    /// 底栏「列表」图标的圆形选中底（AM 列表态）
    private let listSelBg = UIView()
    private let grabber = UIView()
    private let grabberPill = UIView()
    // 歌词 / 列表
    /// 歌词面板：直接复用既有设计（模糊未来句、KTV 进度、换句滚动、点句跳转、羽化边缘）
    private let lyricsView = V1MelismaLyricsView()
    private let lyricsBox = UIScrollView()
    private let lyricsEmpty = UILabel()
    private let lyricsStack = UIStackView()
    private var lyricLabels: [UILabel] = []
    // MARK: 列表模式（对齐 AM 队列面板）
    /// 整个面板（pill + 分区标题 + 行）都由这一个滚动视图承载，折叠/吸顶全部按 contentOffset 算
    private let listScroll = UIScrollView()
    private let pillsRow = UIView()
    private let shufflePill = UIButton(type: .system)
    private let repeatPill = UIButton(type: .system)
    private let autoplayPill = UIButton(type: .system)
    private let crossfadePill = UIButton(type: .system)
    private let secTitleLabel = UILabel()      // 「继续播放」（跟着滚动）
    private let secSubLabel = UILabel()        // 「来自××」
    private let pinTitleLabel = UILabel()      // 折叠后吸在顶部的同一份
    private let pinSubLabel = UILabel()
    private let rowsBox = UIView()          // 行容器（普通 UIView：拖拽排序要自己摆 frame）
    /// 行视图，按显示顺序（与 listRowSongs 一一对应）
    private var rowViews: [UIView] = []
    // 长按拖拽排序
    private var dragRow: UIView?
    private var dragStartIndex = -1
    private var dragLastSlot = -1
    private var dragTouchOffset: CGFloat = 0
    /// 刚拖完的那一下别当成「点歌」
    private var reorderFinishedAt: CFTimeInterval = 0
    private lazy var reorderLongPress: UILongPressGestureRecognizer = {
        let g = UILongPressGestureRecognizer(target: self, action: #selector(handleReorder(_:)))
        g.minimumPressDuration = 0.35
        g.allowableMovement = 10
        return g
    }()
    /// 内容区入场动画期间：别让布局把 alpha 抢回 1
    private var contentEntranceUntil: CFTimeInterval = 0
    /// 行 → queue 下标（点行切歌用）
    private var listRowSongs: [Int] = []
    /// 顶栏折叠进度 0…1
    private var listCollapse: CGFloat = 0
    /// 行容器在内容坐标里的起点 / 分区标题吸顶阈值（布局时写，滚动时读）
    private var listRowsTopInContent: CGFloat = 187
    private var listPinThreshold: CGFloat = 133.7
    private var listPinAlpha: CGFloat = 0
    /// 行在顶栏处的渐隐遮罩（跟着内容走）
    private let rowsFade = CAGradientLayer()

    // MARK: - 初始化
    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .clear

        bgImage.contentMode = .scaleAspectFill
        bgImage.clipsToBounds = true
        bgImage.backgroundColor = .clear   // 封面没到位时别用纯黑打底
        addSubview(bgImage)
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        addSubview(dim)

        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 10
        cover.isUserInteractionEnabled = true
        cover.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapCover)))
        cover.layer.cornerCurve = .continuous
        addSubview(cover)

        nameLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        nameLabel.textColor = .white
        nameLabel.lineBreakMode = .byTruncatingTail
        artistLabel.font = .systemFont(ofSize: 20)
        artistLabel.textColor = UIColor.white.withAlphaComponent(0.62)
        artistLabel.lineBreakMode = .byTruncatingTail
        addSubview(nameLabel); addSubview(artistLabel)
        artistLabel.isUserInteractionEnabled = true
        artistLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapArtistLabel)))
        // 歌手名上盖一层透明按钮 → 原生 UIMenu（带图标 + 副标题的小列表，AM 右键菜单那样子）
        artistMenuButton.backgroundColor = .clear
        artistMenuButton.showsMenuAsPrimaryAction = true
        artistMenuButton.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        artistMenuButton.frame = artistLabel.bounds
        artistLabel.addSubview(artistMenuButton)

        star.setImage(UIImage(systemName: "star", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16.5, weight: .medium)), for: .normal)
        more.setImage(UIImage(systemName: "ellipsis", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16.5, weight: .medium)), for: .normal)
        [star, more].forEach { $0.tintColor = UIColor.white.withAlphaComponent(0.86); addSubview($0) }
        star.addTarget(self, action: #selector(tapStar), for: .touchUpInside)
        more.addTarget(self, action: #selector(tapMore), for: .touchUpInside)

        progressBar.backgroundColor = UIColor.white.withAlphaComponent(0.2)
        progressBar.layer.cornerRadius = 3.5
        progressFill.backgroundColor = UIColor.white.withAlphaComponent(0.62)
        progressFill.layer.cornerRadius = 3.5
        progressBar.addSubview(progressFill)
        addSubview(progressBar)
        // 进度条热区（29pt 高）：点击定位 + 拖动拖动
        progressHit.backgroundColor = .clear
        progressHit.addGestureRecognizer(progressPan)
        addSubview(progressHit)
        // 音量条热区：点击 + 拖动
        systemVolume.showsRouteButton = false
        systemVolume.frame = CGRect(x: -1000, y: -1000, width: 60, height: 30)
        addSubview(systemVolume)
        volumeHit.backgroundColor = .clear
        volumeHit.addGestureRecognizer(volumePan)
        addSubview(volumeHit)

        [elapsed, remain].forEach {
            $0.font = .systemFont(ofSize: 12)
            $0.textColor = UIColor.white.withAlphaComponent(0.42)
            addSubview($0)
        }
        elapsed.textAlignment = .left
        remain.textAlignment = .right     // 对齐 AM：右端贴着进度条右端（原来左对齐，右边空 30pt）
        elapsed.text = "0:00"; remain.text = "-0:00"

        func icon(_ sym: String, _ size: CGFloat) -> UIButton {
            let b = UIButton(type: .system)
            b.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .medium)), for: .normal)
            b.tintColor = .white
            return b
        }
        prevBtn.setImage(icon("backward.fill", 23).image(for: .normal), for: .normal)
        nextBtn.setImage(icon("forward.fill", 23).image(for: .normal), for: .normal)
        playBtn.setImage(icon("pause.fill", 32).image(for: .normal), for: .normal)
        [prevBtn, playBtn, nextBtn].forEach { $0.tintColor = .white; addSubview($0) }
        prevBtn.addTarget(self, action: #selector(tapPrev), for: .touchUpInside)
        playBtn.addTarget(self, action: #selector(tapPlay), for: .touchUpInside)
        nextBtn.addTarget(self, action: #selector(tapNext), for: .touchUpInside)

        volume.backgroundColor = UIColor.white.withAlphaComponent(0.2)
        volume.layer.cornerRadius = 3.5
        volumeFill.backgroundColor = UIColor.white.withAlphaComponent(0.62)
        volumeFill.layer.cornerRadius = 3.5
        volume.addSubview(volumeFill)
        addSubview(volume)
        for (v, sym, sz) in [(volLow, "speaker.fill", CGFloat(10)), (volHigh, "speaker.wave.3.fill", CGFloat(15.5))] {
            v.image = UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: sz, weight: .medium))
            v.tintColor = UIColor.white.withAlphaComponent(0.5)
            v.contentMode = .scaleAspectFit
            addSubview(v)
        }
        volumeFill.frame.size.width = 0

        tools.axis = .horizontal
        tools.distribution = .fillEqually
        let t1 = icon("text.bubble", 16); t1.addTarget(self, action: #selector(tapLyrics), for: .touchUpInside)
        // 隔空播放：原生 AVRoutePickerView（点它弹出音频设备列表）；之前这里是个空回调按钮
        let routePicker = AVRoutePickerView()
        routePicker.tintColor = UIColor.white.withAlphaComponent(0.62)
        routePicker.activeTintColor = .white
        routePicker.prioritizesVideoDevices = false
        let t2: UIView = routePicker
        let t3 = icon("list.bullet", 16); t3.addTarget(self, action: #selector(tapQueue), for: .touchUpInside)
        [t1, t2, t3].forEach { tools.addArrangedSubview($0) }
        listSelBg.backgroundColor = UIColor.white.withAlphaComponent(0.22)
        listSelBg.layer.cornerRadius = 19
        listSelBg.isHidden = true
        listSelBg.isUserInteractionEnabled = false
        addSubview(listSelBg)
        addSubview(tools)

        grabber.isUserInteractionEnabled = true
        grabber.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapGrabber)))
        grabber.backgroundColor = .clear
        // 视觉还是 36×5 的小横条，但整块可点区域是 120×44（小横条直接点很难命中）
        grabberPill.backgroundColor = UIColor.white.withAlphaComponent(0.32)
        grabberPill.layer.cornerRadius = 2
        grabberPill.isUserInteractionEnabled = false
        grabber.addSubview(grabberPill)
        addSubview(grabber)

        lyricsEmpty.text = "暂无歌词"
        lyricsEmpty.font = .systemFont(ofSize: 17)
        lyricsEmpty.textColor = UIColor.white.withAlphaComponent(0.4)
        lyricsEmpty.textAlignment = .center
        lyricsEmpty.numberOfLines = 0
        addSubview(lyricsEmpty)
        lyricsBox.showsVerticalScrollIndicator = false
        lyricsStack.axis = .vertical
        lyricsStack.spacing = 22
        lyricsBox.addSubview(lyricsStack)
        addSubview(lyricsBox)
        lyricsView.translatesAutoresizingMaskIntoConstraints = true
        lyricsView.isHidden = true
        lyricsView.onSeek = { [weak self] t in
            guard let self, self.duration > 0 else { return }
            self.onSeek?(Double(min(1, max(0, t / self.duration))))
        }
        lyricsView.onTapBlank = { [weak self] in self?.toggleLyricsImmersive() }
        lyricsView.onScrollBegan = { [weak self] in
            guard let self else { return }
            guard self.pane == .lyrics || self.pane == .lyricsPure else { return }
            self.immersiveTimer?.invalidate(); self.immersiveTimer = nil
            self.scrollAccum = 0
        }
        lyricsView.onScrollChanged = { [weak self] delta in
            guard let self else { return }
            guard self.pane == .lyrics || self.pane == .lyricsPure else { return }
            self.scrollAccum += delta
            // 普通模式：上拉（delta 为正 → 后面的歌词）= 进沉浸；沉浸：下拉（delta 为负）= 回普通
            // 只改布局，不碰歌词自己的拖动，保证拖动不被打断
            if !self.lyricsImmersive, self.scrollAccum >= 26 {
                self.setLyricsImmersive(true)
                self.scrollAccum = 0
            } else if self.lyricsImmersive, self.scrollAccum <= -26 {
                self.setLyricsImmersive(false)
                self.scrollAccum = 0
            }
        }
        lyricsView.onScrollEnded = { [weak self] in
            guard let self else { return }
            // 松手不退出沉浸（只有下拉才退出）；普通模式松手后重新计时自动进沉浸
            if !self.lyricsImmersive {
                self.lyricsEnteredAt = CACurrentMediaTime()
                self.armImmersiveTimer()
            }
        }
        addSubview(lyricsView)

        setupListPanel()

        paintPlay(); paintStar(); paintTime()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 布局
    func applyCustomBackdropIfNeeded() {
        if let img = V1CustomBG.playerBackdropImage() {
            bgImage.image = img
            applyTone()
        }
    }

    override func layoutSubviews() {
        if let img = V1CustomBG.playerBackdropImage(), bgImage.image !== img {
            bgImage.image = img
        }
        super.layoutSubviews()
        let W = bounds.width, H = bounds.height
        guard W > 0, H > 0 else { return }
        let landscape = W > H
        let dy = riseOffset
        // 安全区顶部（灵动岛机约 59pt）：紧凑顶栏 / 拉手都要用，提到最前面
        let safeTop = window?.safeAreaInsets.top ?? safeAreaInsets.top
        let safeBottom = window?.safeAreaInsets.bottom ?? safeAreaInsets.bottom
        // 控件组：每次布局先复位 transform（帧按未变换状态算），沉浸时再整体下移
        let ctlViews: [UIView] = [progressBar, elapsed, remain, prevBtn, playBtn, nextBtn,
                                  volume, volLow, volHigh, tools, progressHit, volumeHit]
        ctlViews.forEach { $0.transform = .identity }
        // 主题效果不改原本图标颜色：星标 / 更多 / 底栏工具图标保持原来的白色
        star.tintColor = UIColor.white.withAlphaComponent(0.86)
        more.tintColor = UIColor.white.withAlphaComponent(0.86)
        for v in tools.arrangedSubviews {
            if let b = v as? UIButton { b.tintColor = .white }
            else if let rp = v as? AVRoutePickerView { rp.tintColor = UIColor.white.withAlphaComponent(0.62) }
        }
        bgImage.frame = bounds
        dim.frame = bounds

        let coverW = landscape ? W * 0.36 : W - 64      // 竖屏 356pt；横屏 AM 实测 0.36W
        let coverX = landscape ? W * 0.083 : (W - coverW) / 2   // 横屏 AM 实测 0.083W
        let baseCoverY = landscape ? H * 0.0936 : H * 0.111     // 横屏 AM 实测 0.0936H
        let baseCover = CGRect(x: coverX, y: baseCoverY, width: coverW, height: coverW)
        let coverY = baseCoverY + dy

        // 面板：封面态用大封面；歌词/列表态收成「小封面 + 标题/歌手 + 星标/更多」顶栏（AM 的做法）
        let compact = (pane != .cover) && !landscape
        // AM 实测（竖屏歌词态）：小封面 72×72 @ (32, 88)，标题 20pt / 歌手 15pt，
        //   星标 cx 323.3、更多 cx 371.7（与封面态同一水平位置），两者与封面中心对齐
        // AM 队列面板实测：同一位置 72 封面，标题 18pt（字顶 = 封面顶 + 21）、歌手 15pt（+41）
        let listPane = (pane == .list) && !landscape
        // 折叠：内容上滑 80pt 时顶栏整行收走（封面 72 + 间隙 8）
        let collapseDy: CGFloat = listPane ? -Self.listCollapseMax * listCollapse : 0
        let headerBaseY = safeTop + 24 + dy
        let headerY = headerBaseY + collapseDy
        let compactSide: CGFloat = 72
        let compactX: CGFloat = 32

        // 封面：形变期间由转场接管，其余时间用布局位置
        // 注意：这里必须用 bounds + center，不能写 frame ——
        //   本 view 带暂停缩放 transform，写 frame 会被 UIKit 当成「变换后的外框」，
        //   反解出 bounds = frame / scale（实测会变成 487.7pt 的大封面，落位后闪一下）。
        let coverRect: CGRect
        if compact {
            coverRect = CGRect(x: compactX, y: headerY, width: compactSide, height: compactSide)
        } else {
            coverRect = coverMorphRect ?? CGRect(x: coverX, y: coverY, width: coverW, height: coverW)
        }
        cover.bounds = CGRect(origin: .zero, size: coverRect.size)
        cover.center = CGPoint(x: coverRect.midX, y: coverRect.midY)
        cover.layer.cornerRadius = compact ? 12 : 10 / max(0.01, cover.transform.a)

        // 文字列
        let colX = landscape ? W * 0.4986 : coverX      // 横屏 AM 实测：内容列起点 0.4986W（原来 0.52）
        let colW = landscape ? W * 0.42 : coverW
        nameLabel.font = .systemFont(ofSize: (compact && !listPane) ? 20 : (listPane ? 18 : 20), weight: .semibold)
        artistLabel.font = .systemFont(ofSize: compact ? 15 : 20)
        if compact {
            let tx = coverRect.maxX + 13
            // 文字右边界要停在星标左边（星标 30pt，从 colX+colW-78 起，再留 8pt 呼吸）
            let textW = max(80, (colX + colW - 86) - tx)
            if listPane {
                // 18pt 标题：字顶 = 封面顶 + 21；15pt 歌手：字顶 = 封面顶 + 41
                nameLabel.frame = CGRect(x: tx, y: headerY + 17.5, width: textW, height: 22)
                artistLabel.frame = CGRect(x: tx, y: headerY + 38, width: textW, height: 20)
            } else {
                nameLabel.frame = CGRect(x: tx, y: headerY + 13, width: textW, height: 26)
                artistLabel.frame = CGRect(x: tx, y: headerY + 36, width: textW, height: 20)
            }
            let cy = coverRect.midY
            star.frame = CGRect(x: colX + colW - 78, y: cy - 15, width: 30, height: 30)
            more.frame = CGRect(x: colX + colW - 31, y: cy - 15, width: 30, height: 30)
        } else {
            nameLabel.frame = CGRect(x: colX, y: (landscape ? H * 0.13 + dy : baseCoverY + coverW + 42 + dy), width: colW - 70, height: 24)
            artistLabel.frame = CGRect(x: colX, y: (landscape ? nameLabel.frame.maxY + 1 : nameLabel.frame.minY + 25), width: colW - 70, height: 24)
        }
        let blockMid = (nameLabel.frame.midY + artistLabel.frame.midY) / 2
        if !compact {
            star.frame = CGRect(x: colX + colW - 78, y: blockMid - 15, width: 30, height: 30)
            more.frame = CGRect(x: colX + colW - 31, y: blockMid - 15, width: 30, height: 30)
        }

        let progY = (landscape ? H * 0.42 : H * 0.6371) + dy      // 对齐 AM：条顶 581pt
        progressBar.frame = CGRect(x: colX, y: progY, width: colW, height: 7)
        progressFill.frame = CGRect(x: 0, y: 0, width: colW * (scrubRatio ?? fillRatio), height: 7)
        progressHit.frame = CGRect(x: colX, y: progY - 11, width: colW, height: 29)
        elapsed.frame = CGRect(x: colX, y: progY + 17.4, width: 60, height: 15)
        remain.frame = CGRect(x: colX + colW - 60, y: progY + 17.4, width: 60, height: 15)

        let tY = (landscape ? H * 0.58 : H * 0.7495) + dy
        prevBtn.frame = CGRect(x: colX + colW * 0.20 - 30, y: tY - 20, width: 60, height: 40)
        playBtn.frame = CGRect(x: colX + colW * 0.50 - 32, y: tY - 24, width: 64, height: 48)
        nextBtn.frame = CGRect(x: colX + colW * 0.80 - 30, y: tY - 20, width: 60, height: 40)

        let volY = (landscape ? H * 0.76 : H * 0.8490) + dy      // 对齐 AM：条心 782pt、厚 7
        volLow.frame = CGRect(x: colX - 2, y: volY - 1, width: 18, height: 18)
        volHigh.frame = CGRect(x: colX + colW - 26, y: volY - 3, width: 26, height: 22)
        volume.frame = CGRect(x: colX + 25, y: volY + 4.2, width: colW - 59, height: 7)
        if !volProbeLogged {
            volProbeLogged = true
            NSLog("[VOL] sliderFound=\(systemVolumeSlider != nil) subviews=\(systemVolume.subviews.count)")
        }
        if !airplayProbeLogged {
            airplayProbeLogged = true
            var pickerCount = 0
            func walkPickers(_ v: UIView) {
                if v is AVRoutePickerView { pickerCount += 1 }
                v.subviews.forEach(walkPickers)
            }
            walkPickers(self)
            NSLog("[AIRPLAY] pickers=\(pickerCount) userInteraction=\(isUserInteractionEnabled)")
        }
        if !volumeTouched, let sv = systemVolumeSlider { volumeRatio = CGFloat(sv.value) }
        volumeFill.frame = CGRect(x: 0, y: 0, width: (colW - 59) * volumeRatio, height: 7)
        volumeHit.frame = CGRect(x: colX + 25, y: volY - 7, width: colW - 59, height: 29)

        let toolsY = (landscape ? H * 0.86 : H * 0.913 - 19) + dy
        tools.frame = CGRect(x: landscape ? colX + 20 : 37, y: toolsY,
                             width: landscape ? colW - 40 : W - 74, height: 40)

        // 拉手要落在灵动岛下面：用窗口安全区顶部（已在上方取值）
        // 可点区域 120×44，小横条居中；视觉位置仍是「安全区顶部 + 8」
        grabber.frame = CGRect(x: (W - 120) / 2, y: safeTop + 8 + dy - 19.5, width: 120, height: 44)
        grabberPill.frame = CGRect(x: 30, y: 19, width: 60, height: 4)

        // 歌词 / 列表：都占「封面那块区域」，其余 chrome 保持不动（否则进歌词就退不出来了）
        let pure = (pane == .lyricsPure)
        let artRect = CGRect(x: coverX, y: coverY, width: coverW, height: coverW)

        let lyricsVisible = (pane == .lyrics || pure)
        lyricsBox.isHidden = true          // 旧自建歌词堆已停用
        lyricsEmpty.isHidden = true
        lyricsView.isHidden = !lyricsVisible
        if lyricsVisible {
            var visibleH: CGFloat = 0
            if pure {
                lyricsView.frame = CGRect(x: 24, y: safeTop + 60, width: W - 48, height: H - safeTop - 120)
                visibleH = lyricsView.bounds.height
            } else if landscape {
                // 横屏歌词：封面留左，歌词占右列。框常驻「沉浸高度」不变，切换沉浸只改可见裁切 mask，
                // 避免 MelismaKit 的 touchScroll 因 bounds 变化 cancelMotion → 拖动被中断。
                let lTop = artistLabel.frame.maxY + 16
                let tallBottom = H - safeBottom - 16
                let lBottomNormal = toolsY - 24
                lyricsView.frame = CGRect(x: colX, y: lTop, width: colW,
                                          height: max(100, tallBottom - lTop))
                let hN = max(1, lBottomNormal - lTop)
                let hI = max(1, tallBottom - lTop)
                applyLyricFocus(0.32 * hN / hI)
                visibleH = lyricsImmersive ? hI : hN
            } else {
                // 竖屏歌词：顶栏下方起，框常驻到屏幕底部；普通模式只显示到进度条上方（mask 裁切）
                let lTop = headerY + compactSide + 16
                let tallBottom = H - safeBottom - 16
                let lBottomNormal = progY - 8
                lyricsView.frame = CGRect(x: 20, y: lTop, width: W - 40,
                                          height: max(80, tallBottom - lTop))
                let hN = max(1, lBottomNormal - lTop)
                let hI = max(1, tallBottom - lTop)
                applyLyricFocus(0.32 * hN / hI)
                visibleH = lyricsImmersive ? hI : hN
            }
            if lyricsView.layer.mask !== lyricsClipMask {
                lyricsClipMask.backgroundColor = UIColor.black.cgColor
                lyricsView.layer.mask = lyricsClipMask
            }
            let mf = CGRect(x: 0, y: 0, width: lyricsView.bounds.width, height: max(1, visibleH))
            if lyricsClipMask.frame != mf {
                CATransaction.begin()
                CATransaction.setAnimationDuration(0.30)
                lyricsClipMask.frame = mf
                CATransaction.commit()
            }
            // 歌词框常驻到屏幕底部 → 控件压到它上面，普通模式下控件区不被歌词框盖住
            [progressBar, elapsed, remain, prevBtn, playBtn, nextBtn,
             volume, volLow, volHigh, progressHit, volumeHit, tools].forEach { bringSubviewToFront($0) }
            // 转屏：不做自定义帧动画。系统转屏期间 layoutSubviews 会多次进入，
            //   之前那套「先复位到旧框再动画」会把歌词框/alpha 留在中间态 ⇒ 横屏内容区消失。
            //   这里只保证最终状态确定：位置=当前布局算出的目标，alpha=1
            //   （入场动画那 0.45 秒里别抢 alpha，否则位移/淡入会被布局抹掉）
            if CACurrentMediaTime() > contentEntranceUntil { lyricsView.alpha = 1 }
            lastLyricsFrame = lyricsView.frame
        }

        let listVisible = (pane == .list)
        listScroll.isHidden = !listVisible
        if listVisible {
            if landscape {
                // 横屏（对照 AM 横屏队列图）：大封面留左，队列整列放右列（同竖屏那套 pill/分区/行）
                listScroll.transform = .identity
                let pillsTop = H * 0.2738          // AM 实测 115pt / 420
                listScroll.frame = CGRect(x: colX, y: pillsTop, width: colW,
                                          height: max(120, toolsY - 16 - pillsTop))
            } else {
                // 顶边固定（不跟折叠动）：帧高必须是常量，否则「滚动→折叠→帧变高→offset 被夹回」会自锁
                listScroll.frame = CGRect(x: 0, y: headerBaseY, width: W,
                                          height: max(120, progY - 8 - headerBaseY))
            }
            layoutListPanel(width: listScroll.bounds.width, landscape: landscape)
        }

        // 面板可见性：只有封面那层随 pane 切换，其余 chrome 永远在（纯歌词沉浸态除外）
        // 面板切换过渡：封面从旧框「非线性」放大/缩小到新框（cubic-bezier(.22,1,.36,1) / 0.42s），歌词同时淡入
        if paneAnimPending, !lyricsImmersive, !landscape || true {
            paneAnimPending = false
            let from = lastCoverRectForAnim
            let to = coverRect
            if from != .zero, from != to, coverMorphRect == nil {
                cover.bounds = CGRect(origin: .zero, size: from.size)
                cover.center = CGPoint(x: from.midX, y: from.midY)
                let hadLyrics = lyricsView.isHidden == false
                let lyricsTargetAlpha: CGFloat = hadLyrics ? 1 : 0
                if hadLyrics { lyricsView.alpha = 0 }
                let tp = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.22, y: 1.0),
                                                controlPoint2: CGPoint(x: 0.36, y: 1.0))
                let anim = UIViewPropertyAnimator(duration: 0.42, timingParameters: tp)
                nameLabel.alpha = 0.35
                artistLabel.alpha = 0.35
                star.alpha = 0.35
                more.alpha = 0.35
                anim.addAnimations {
                    self.cover.bounds = CGRect(origin: .zero, size: to.size)
                    self.cover.center = CGPoint(x: to.midX, y: to.midY)
                    self.cover.layer.cornerRadius = (self.pane == .cover) ? 10 / max(0.01, self.cover.transform.a) : 12
                    if hadLyrics { self.lyricsView.alpha = lyricsTargetAlpha }
                    self.nameLabel.alpha = 1
                    self.artistLabel.alpha = 1
                    self.star.alpha = 1
                    self.more.alpha = 1
                }
                anim.startAnimation()
                lastCoverRectForAnim = to
            } else {
                lastCoverRectForAnim = to
            }
        } else {
            lastCoverRectForAnim = coverRect
        }
        // 沉浸态（对照 AM）：顶栏（小封面/歌名/歌手/爱心/更多）保留，下方控件区（进度/播放/音量/底栏）整体下移出屏
        cover.isHidden = pure
        let chromeVisible = !pure
        let headerVisible = chromeVisible
        // 横屏歌词 / 横屏列表：AM 图里**没有**进度/时间/传输/音量，只留底栏 → 收起这组控件
        let landscapeLyrics = landscape && pane == .lyrics
        let landscapeList = landscape && pane == .list
        let controlVisible = chromeVisible && !landscapeLyrics && !landscapeList
        [nameLabel, artistLabel, star, more].forEach { $0.isHidden = !headerVisible }
        [progressBar, elapsed, remain, prevBtn, playBtn, nextBtn,
         volume, volLow, volHigh, progressHit, volumeHit].forEach { $0.isHidden = !controlVisible }
        tools.isHidden = !chromeVisible
        grabber.isHidden = pure

        // 列表态：内容一上滑，顶栏这一整行（含小封面）跟着折叠淡出；其它面板恒为 1
        let headerFade: CGFloat = listPane ? max(0, 1 - listCollapse / 0.72) : 1
        if listPane {
            // 列表滚动视图是后加的，盖在小封面上面 → 不置顶的话点小封面会被 listScroll 吃掉
            [cover, nameLabel, artistLabel, star, more].forEach { bringSubviewToFront($0) }
            [nameLabel, artistLabel, star, more, cover].forEach { $0.alpha = headerFade }
        } else if pane != .lyrics && pane != .lyricsPure {
            // 只在「从列表退回来那一次」需要复位；歌词态的字幕透明度归面板动画管，别抢
            [star, more, cover].forEach { $0.alpha = 1 }
            if nameLabel.alpha < 1 { nameLabel.alpha = 1 }
            if artistLabel.alpha < 1 { artistLabel.alpha = 1 }
        }
        // 底栏「列表」图标的圆形选中底（AM：折叠后仍在）
        let cellW = (landscape ? colW - 40 : W - 74) / 3
        let toolsX = landscape ? colX + 20 : 37
        listSelBg.isHidden = !(pane == .list)
        listSelBg.frame = CGRect(x: toolsX + cellW * 2.5 - 19, y: toolsY + 20 - 19, width: 38, height: 38)
        // 沉浸态：控件区整体下移出屏（歌词区向下扩展填满）；退出时回到原位
        if lyricsImmersive {
            for v in ctlViews where !v.isHidden {
                let dist = (H - v.frame.minY) + 60
                v.transform = CGAffineTransform(translationX: 0, y: dist)
            }
        }
    }


    private var fillRatio: CGFloat {
        guard duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, position / duration)))
    }

    // MARK: - 背景明暗 → 文字颜色（AM-DOWN-90）
    /// 深色背景 ⇒ 白字；浅色背景 ⇒ 黑字。页面背景是封面模糊图 + 28% 黑蒙版，与系统主题无关。
    private func applyTone() {
        // 播放页文字常驻白色带阴影（不再按背景明暗自适应变黑）；浅色背景也能看清
        let shadow = UIColor.black.cgColor
        for l in [nameLabel, artistLabel, elapsed, remain] {
            l.textColor = .white
            l.layer.shadowColor = shadow
            l.layer.shadowOpacity = 0.55
            l.layer.shadowRadius = 4
            l.layer.shadowOffset = CGSize(width: 0, height: 1)
            l.layer.masksToBounds = false
        }
        artistLabel.textColor = UIColor.white.withAlphaComponent(0.86)
        elapsed.textColor = UIColor.white.withAlphaComponent(0.6)
        remain.textColor = UIColor.white.withAlphaComponent(0.6)
    }

    // MARK: - 绘制
    private func paintPlay() {
        let sym = isPlaying ? "pause.fill" : "play.fill"
        let size: CGFloat = isPlaying ? 38 : 32     // AM 实测：暂停 30×39.7pt、播放 31.7×35pt
        playBtn.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .medium)), for: .normal)
    }

    // MARK: - 暂停封面缩放（对齐 AM；参数沿用 v0.2.1 原生移植版）
    /// 暂停 → 0.73 / 0.34s / cubic-bezier(.4, 0, .6, 1)
    /// 播放 → 1.00 / 0.52s / cubic-bezier(.16, 1, .3, 1)
    /// AM 实测：封面 1069px → 781px = 0.731，中心不动。
    private static let coverScalePaused: CGFloat = 0.73
    private var coverScaleAnimator: UIViewPropertyAnimator?
    /// 上次应用过的播放态；nil = 还没应用过（首次直接置位，不播动画）
    private var coverScalePlaying: Bool?
    /// 形变进行中封面尺寸由容器里的飞行封面负责，这里必须先关掉
    private(set) var coverScaleEnabled = true

    /// 当前播放态下封面的目标缩放（与"形变中禁用"无关，供容器计算飞行封面的落点）
    var effectiveCoverScale: CGFloat {
        if bounds.width > bounds.height && bounds.width > 0 { return 1 }   // 横屏不缩
        if pane != .cover { return 1 }        // 紧凑顶栏（歌词/列表）：小封面恒 72，不跟着暂停缩小
        return isPlaying ? 1 : Self.coverScalePaused
    }

    /// 转场开始 → false（页面封面此刻是隐藏的，复位到 100% 与飞行封面一致）
    /// 落到完全展开 → true，并把形变期间漏掉的状态变化用动画补上，避免落位那一帧硬跳
    func setCoverScaleEnabled(_ on: Bool, animated: Bool) {
        guard on != coverScaleEnabled else { return }
        coverScaleEnabled = on
        if on {
            // 落位这一帧直接置位：暂停态打开时封面"一出现就是缩好的"，不再落位后再收一下
            applyPlayStateCoverScale(animated: false, force: true)
        } else {
            coverScaleAnimator?.stopAnimation(true)
            cover.transform = .identity
            coverScalePlaying = nil
            paintCoverCornerRadius()
        }
    }

    private func applyPlayStateCoverScale(animated: Bool = true, force: Bool = false) {
        guard coverScaleEnabled else { return }
        let playing = isPlaying
        if !force, coverScalePlaying == playing { return }
        let first = (coverScalePlaying == nil)
        coverScalePlaying = playing
        let isLandscape = bounds.width > bounds.height && bounds.width > 0
        let compactHeader = (pane != .cover) && !isLandscape
        let target: CGFloat = (playing || isLandscape || compactHeader) ? 1 : Self.coverScalePaused
        if !force, abs(cover.transform.a - target) < 0.005, coverScaleAnimator?.isRunning != true { return }
        coverScaleAnimator?.stopAnimation(true)
        let applyBlock: () -> Void = {
            self.cover.transform = CGAffineTransform(scaleX: target, y: target)
            self.paintCoverCornerRadius()     // 视觉圆角保持 10pt（AM 暂停后圆角没有等比缩小）
        }
        guard animated, !(first && !force) else {
            applyBlock()
            return
        }
        let timing = playing
            ? UICubicTimingParameters(controlPoint1: CGPoint(x: 0.16, y: 1.0),
                                      controlPoint2: CGPoint(x: 0.30, y: 1.0))
            : UICubicTimingParameters(controlPoint1: CGPoint(x: 0.40, y: 0.0),
                                      controlPoint2: CGPoint(x: 0.60, y: 1.0))
        let anim = UIViewPropertyAnimator(duration: playing ? 0.52 : 0.34, timingParameters: timing)
        coverScaleAnimator = anim
        anim.addAnimations(applyBlock)
        anim.startAnimation()
    }

    /// 视觉圆角固定 10pt：缩放后视觉半径 = 设定值 × 缩放，所以按 10/scale 反算
    private func paintCoverCornerRadius() {
        let s = max(0.01, cover.transform.a)
        let base: CGFloat = (coverMorphRect != nil) ? coverMorphRadius : 10
        cover.layer.cornerRadius = base / s
    }

    private func paintStar() {
        let sym = isStarred ? "star.fill" : "star"
        star.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16.5, weight: .medium)), for: .normal)
    }

    private func paintTime() {
        elapsed.text = Self.time(position)
        remain.text = "-" + Self.time(max(0, duration - position))
        setNeedsLayout()
    }

    private static func time(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        return String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
    }

    var progressFillRatio: CGFloat { fillRatio }

    // MARK: - 歌词 / 列表内容
    private func rebuildLyrics() {
        lyricsView.setLyrics(lyricLines.map { V1LyricLine(time: $0.0, text: $0.1) })
    }

    // MARK: - 歌词沉浸态
    private func armImmersiveTimer() {
        immersiveTimer?.invalidate(); immersiveTimer = nil
        guard pane == .lyrics || pane == .lyricsPure else { return }
        guard AudioEngine.shared.isPlaying else {
            if lyricsImmersive { setLyricsImmersive(false) }
            return
        }
        let elapsed = CACurrentMediaTime() - lyricsEnteredAt
        let wait = max(0.0, 3.0 - elapsed) + 2.0
        immersiveTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            guard let self, self.pane == .lyrics, AudioEngine.shared.isPlaying else { return }
            self.setLyricsImmersive(true)
        }
    }

    /// 用户碰到歌词（滑动超过阈值）：退出沉浸并重新计时
    private func exitLyricsImmersiveFromTouch() {
        if lyricsImmersive { setLyricsImmersive(false) }
        armImmersiveTimer()
    }

    /// 点歌词空白：手动切换沉浸
    private func toggleLyricsImmersive() {
        setLyricsImmersive(!lyricsImmersive)
        armImmersiveTimer()
    }

    /// 让高亮行在屏幕上的位置不随歌词框高度变化：focusPosition = 原焦点高度 / 新高度
    private func applyLyricFocus(_ p: Double?) {
        if appliedFocusPos == p { return }
        appliedFocusPos = p
        lyricsView.setFocusPosition(p)
    }

    func setLyricsImmersive(_ on: Bool) {
        guard on != lyricsImmersive else { return }
        lyricsImmersive = on
        // 只动布局：顶栏不动；控件区下移/回位，歌词框随之向下扩展/收回
        UIView.animate(withDuration: 0.42, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
    }

    /// 由播放进度驱动歌词（换句滚动 + KTV 进度 + 模糊）
    func updateLyrics(time: Double, animated: Bool = true) {
        lyricsView.update(time: time, animated: animated, playing: isPlaying)
    }

    /// 重新读「歌词延迟」设置并应用到 MelismaKit
    func applyLyricOffset() {
        lyricsView.reloadConfiguration()
    }

    /// 高亮当前行，并把这一句滚到歌词区中间（保留旧接口，内部转给新歌词视图）
    func highlightLyric(index: Int) {
        for (i, l) in lyricLabels.enumerated() {
            let on = (i == index)
            l.font = .systemFont(ofSize: 20, weight: on ? .bold : .regular)
            l.textColor = UIColor.white.withAlphaComponent(on ? 1 : 0.45)
        }
        currentLyricIndexForScroll = index
        guard index >= 0, index < lyricLabels.count, lyricsBox.bounds.height > 1 else { return }
        let label = lyricLabels[index]
        let target = label.frame.midY - lyricsBox.bounds.height / 2
        let maxY = max(0, lyricsBox.contentSize.height - lyricsBox.bounds.height)
        lyricsBox.setContentOffset(CGPoint(x: 0, y: min(max(0, target), maxY)), animated: true)
    }

    // MARK: - 列表模式（AM 队列面板实测值）
    /// AM 队列实测（1260×2736 ÷3）：pill 79×37.7、间距 13.3、y167；分区标题 17pt（字顶 224.7）、
    ///   副标题 15pt（245.3）；行内封面 48、行距 56（168px）、标题 17（字顶 = 封面顶 + 8.7）、歌手 15（+30）、
    ///   右侧拖拽柄三条 20.3×1.5。顶栏折叠行程 = 封面 72 + 间隙 8。
    private static let pillSize = CGSize(width: 79, height: 37.7)
    private static let pillGap: CGFloat = 13.3
    private static let listSide: CGFloat = 32
    private static let listTopInset: CGFloat = 80
    private static let secTitleTop: CGFloat = 133.7
    private static let secSubTop: CGFloat = 154.3
    private static let listRowsTop: CGFloat = 187
    private static let listRowH: CGFloat = 56
    private static let listThumb: CGFloat = 48
    static let listCollapseMax: CGFloat = 80

    private var listPills: [UIButton] { [shufflePill, repeatPill, autoplayPill, crossfadePill] }

    private func setupListPanel() {
        listScroll.showsVerticalScrollIndicator = false
        listScroll.alwaysBounceVertical = true
        listScroll.contentInsetAdjustmentBehavior = .never
        listScroll.delegate = self
        listScroll.isHidden = true
        listScroll.addGestureRecognizer(reorderLongPress)
        addSubview(listScroll)

        for b in listPills {
            b.layer.cornerCurve = .continuous
            b.layer.cornerRadius = Self.pillSize.height / 2
            b.tintColor = .white
            pillsRow.addSubview(b)
        }
        shufflePill.addTarget(self, action: #selector(tapShufflePill), for: .touchUpInside)
        repeatPill.addTarget(self, action: #selector(tapRepeatPill), for: .touchUpInside)
        autoplayPill.addTarget(self, action: #selector(tapAutoplayPill), for: .touchUpInside)
        crossfadePill.addTarget(self, action: #selector(tapCrossfadePill), for: .touchUpInside)
        listScroll.addSubview(pillsRow)

        secTitleLabel.text = "继续播放"
        secTitleLabel.font = .systemFont(ofSize: 17, weight: .bold)
        secTitleLabel.textColor = .white
        pinTitleLabel.text = "继续播放"
        pinTitleLabel.font = .systemFont(ofSize: 17, weight: .bold)
        pinTitleLabel.textColor = .white
        pinTitleLabel.alpha = 0
        for l in [secSubLabel, pinSubLabel] {
            l.font = .systemFont(ofSize: 15)
            l.textColor = UIColor.white.withAlphaComponent(0.55)
            l.lineBreakMode = .byTruncatingTail
        }
        pinSubLabel.alpha = 0
        listScroll.addSubview(secTitleLabel)
        listScroll.addSubview(secSubLabel)
        addSubview(pinTitleLabel)
        addSubview(pinSubLabel)

        listScroll.addSubview(rowsBox)
        rowsFade.colors = [UIColor.clear.cgColor, UIColor.black.cgColor]
        rowsFade.startPoint = CGPoint(x: 0.5, y: 0)
        rowsFade.endPoint = CGPoint(x: 0.5, y: 1)
        rowsBox.layer.mask = rowsFade

        paintPills()
    }

    /// 竖屏内容坐标：pill 前 80pt（折叠的顶栏）；横屏：右列顶部就是 pill，不留空
    private func layoutListPanel(width W: CGFloat, landscape: Bool) {
        let side = landscape ? 0 : Self.listSide
        let rowW = max(80, W - side * 2)
        let pillW = max(36, (rowW - Self.pillGap * 3) / 4)
        let pillsY: CGFloat = landscape ? 0 : Self.listTopInset
        let secY: CGFloat = landscape ? 54 : Self.secTitleTop
        let subY: CGFloat = landscape ? 75 : Self.secSubTop
        let rowsY: CGFloat = landscape ? 107 : Self.listRowsTop
        let frameTop = listScroll.frame.minY

        pillsRow.isHidden = false
        pillsRow.frame = CGRect(x: side, y: pillsY, width: rowW, height: Self.pillSize.height)
        for (i, b) in listPills.enumerated() {
            b.frame = CGRect(x: CGFloat(i) * (pillW + Self.pillGap), y: 0,
                             width: pillW, height: Self.pillSize.height)
        }
        secTitleLabel.isHidden = false
        secSubLabel.isHidden = false
        secTitleLabel.frame = CGRect(x: side, y: secY, width: rowW, height: 22)
        secSubLabel.frame = CGRect(x: side, y: subY, width: rowW, height: 20)
        // 吸顶的那份画在页面坐标系（滚动视图之外）
        pinTitleLabel.isHidden = false
        pinSubLabel.isHidden = false
        pinTitleLabel.frame = CGRect(x: side, y: frameTop, width: rowW, height: 22)
        pinSubLabel.frame = CGRect(x: side, y: frameTop + 20.6, width: rowW, height: 20)

        listRowsTopInContent = rowsY
        listPinThreshold = secY

        let n = CGFloat(rowViews.count)
        rowsBox.frame = CGRect(x: side, y: rowsY, width: rowW, height: max(0, n * Self.listRowH))
        for (i, row) in rowViews.enumerated() {
            row.frame = CGRect(x: 0, y: CGFloat(i) * Self.listRowH, width: rowW, height: Self.listRowH)
            layoutListRow(row, width: rowW)
        }
        listScroll.contentSize = CGSize(width: W, height: rowsY + n * Self.listRowH + 28)
        rowsFade.frame = rowsBox.bounds
        applyListScroll(scheduleLayout: false)
    }

    private func layoutListRow(_ row: UIView, width: CGFloat) {
        if row.tag < 0 {
            row.subviews.first?.frame = CGRect(x: 0, y: 0, width: width, height: Self.listRowH)
            return
        }
        guard row.subviews.count >= 6 else { return }
        let thumbS = Self.listThumb
        let thumbY = (Self.listRowH - thumbS) / 2
        let tx = thumbS + 13
        row.subviews[0].frame = CGRect(x: 0, y: thumbY, width: thumbS, height: thumbS)
        row.subviews[1].frame = CGRect(x: tx, y: thumbY + 1, width: max(40, width - tx - 52), height: 22)
        row.subviews[2].frame = CGRect(x: tx, y: thumbY + 22, width: max(40, width - tx - 52), height: 20)
        let hx = width - 4 - 20.3
        for (i, v) in row.subviews[3...5].enumerated() {
            v.frame = CGRect(x: hx, y: thumbY + 18.7 + CGFloat(i) * 4.85, width: 20.3, height: 1.5)
        }
    }

    private func makeListRow(item: [String: Any], tag: Int) -> UIView {
        let row = UIView()
        row.tag = tag
        row.isUserInteractionEnabled = true
        row.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapQueueRow(_:))))
        let thumb = UIImageView()
        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.layer.cornerRadius = 4
        thumb.layer.cornerCurve = .continuous
        thumb.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        let t = UILabel()
        t.text = (item["title"] as? String) ?? (item["name"] as? String) ?? "未知曲目"
        t.font = .systemFont(ofSize: 17)
        t.textColor = UIColor.white.withAlphaComponent(0.95)
        t.lineBreakMode = .byTruncatingTail
        let a = UILabel()
        a.text = (item["artist"] as? String) ?? (item["singer"] as? String) ?? ""
        a.font = .systemFont(ofSize: 15)
        a.textColor = UIColor.white.withAlphaComponent(0.55)
        a.lineBreakMode = .byTruncatingTail
        [thumb, t, a].forEach { row.addSubview($0) }
        for _ in 0..<3 {
            let line = UIView()
            line.backgroundColor = UIColor.white.withAlphaComponent(0.30)
            line.layer.cornerRadius = 0.75
            row.addSubview(line)
        }
        if let s = (item["cover"] as? String) ?? (item["img"] as? String), let u = URL(string: s) {
            URLSession.shared.dataTask(with: u) { d, _, _ in
                guard let d, let img = UIImage(data: d) else { return }
                DispatchQueue.main.async { thumb.image = img }
            }.resume()
        }
        return row
    }

    /// 列表内容：顶栏已经是当前这首 ⇒ 这里只放「接下来要播的」，与 AM 一致
    private func rebuildList() {
        rowViews.forEach { $0.removeFromSuperview() }
        rowViews.removeAll()
        listRowSongs.removeAll()
        var idxs: [Int] = []
        if queue.count > 1, currentQueueIndex >= 0, currentQueueIndex < queue.count {
            idxs = Array((currentQueueIndex + 1)..<queue.count)
        } else if !queue.isEmpty, currentQueueIndex < 0 {
            idxs = Array(queue.indices)
        }
        for qi in idxs {
            listRowSongs.append(qi)
            let row = makeListRow(item: queue[qi], tag: qi)
            rowViews.append(row)
            rowsBox.addSubview(row)
        }
        if idxs.isEmpty {
            let empty = UILabel()
            empty.text = queue.isEmpty ? "队列里还没有歌" : "已经是队列最后一首"
            empty.font = .systemFont(ofSize: 14)
            empty.textColor = UIColor.white.withAlphaComponent(0.42)
            empty.textAlignment = .center
            let wrap = UIView()
            wrap.tag = -1
            wrap.addSubview(empty)
            rowViews.append(wrap)
            rowsBox.addSubview(wrap)
        }
        secSubLabel.text = "来自\(queueSourceName)"
        pinSubLabel.text = secSubLabel.text
        setNeedsLayout()
    }

    private func paintPills() {
        func paint(_ b: UIButton, _ symbol: String, on: Bool, dim: Bool = false, image: UIImage? = nil) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
            b.setImage(image ?? UIImage(systemName: symbol, withConfiguration: cfg), for: .normal)
            if on {
                b.backgroundColor = UIColor.white.withAlphaComponent(0.62)
                b.tintColor = UIColor(white: 0.06, alpha: 0.86)
            } else {
                b.backgroundColor = UIColor.white.withAlphaComponent(dim ? 0.06 : 0.10)
                b.tintColor = UIColor.white.withAlphaComponent(dim ? 0.34 : 0.92)
            }
        }
        paint(shufflePill, "shuffle", on: isShuffleOn)
        switch repeatMode {
        case 1: paint(repeatPill, "repeat.1", on: true)
        case 2: paint(repeatPill, "repeat", on: false, dim: true)
        default: paint(repeatPill, "repeat", on: true)
        }
        paint(autoplayPill, "infinity", on: isAutoplayOn)
        paint(crossfadePill, "infinity", on: isCrossfadeOn, image: Self.crossfadeIcon())
    }

    /// AM 第 4 个按钮：两个交叠的圆环（左：细描边、淡；右：粗描边实心环）
    ///   实测（横屏 AM 截图 ÷3）：都 Ø13、圆心相距 8.7、左环描边 2.3（约 25% 墨色）、右环描边 4.2（孔 Ø4.7）
    private static func crossfadeIcon() -> UIImage? {
        let d: CGFloat = 13
        let size = CGSize(width: d + 8.7, height: 15)
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            let y = (size.height - d) / 2
            // 左：细描边圆，压在右环下面
            c.setStrokeColor(UIColor(white: 0, alpha: 0.30).cgColor)
            c.setLineWidth(2.3)
            c.strokeEllipse(in: CGRect(x: 1.15, y: y + 1.15, width: d - 2.3, height: d - 2.3))
            // 右：粗描边环（even-odd 挖洞）
            let outer = CGRect(x: 8.7, y: y, width: d, height: d)
            let path = UIBezierPath(ovalIn: outer)
            path.append(UIBezierPath(ovalIn: outer.insetBy(dx: 4.15, dy: 4.15)))
            path.usesEvenOddFillRule = true
            UIColor.black.setFill()
            path.fill()
        }
        return img.withRenderingMode(.alwaysTemplate)
    }

    private func resetListScrollState() {
        listCollapse = 0
        listPinAlpha = 0
        pinTitleLabel.alpha = 0
        pinSubLabel.alpha = 0
        secTitleLabel.alpha = 1
        secSubLabel.alpha = 1
        [nameLabel, artistLabel, star, more, cover].forEach { $0.alpha = 1 }
    }

    /// 内容偏移 → 顶栏折叠（竖屏）/ 分区标题吸顶 / 行的上下边界渐隐
    private func applyListScroll(scheduleLayout: Bool = true) {
        guard pane == .list else { return }
        let off = max(0, listScroll.contentOffset.y)
        let portrait = !(bounds.width > bounds.height)
        if portrait {
            listCollapse = min(1, off / Self.listCollapseMax)
        } else {
            listCollapse = 0
        }
        let pin = min(1, max(0, (off - (listPinThreshold - 12)) / 12))
        listPinAlpha = pin
        pinTitleLabel.alpha = pin
        pinSubLabel.alpha = pin
        secTitleLabel.alpha = 1 - pin
        secSubLabel.alpha = 1 - pin

        // 行：越过吸顶的分区标题就完全隐去，底边在列表下沿淡出
        //   pageY = frameTop - off + rowsTop + local  ⇒  local = pageY - frameTop + off - rowsTop
        let h = max(1, rowsBox.bounds.height)
        let frameTop = listScroll.frame.minY
        let bottomPage = listScroll.frame.maxY - 6
        let localOf: (CGFloat) -> CGFloat = { pageY in
            max(0, min(h, pageY - frameTop + off - self.listRowsTopInContent))
        }
        let a = localOf(frameTop + 40)
        let b = min(h, a + 26)
        let d = localOf(bottomPage)
        let c = max(b, d - 26)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 只有在滚动超过吸顶阈值后才让顶部行淡出；在最顶上时第一行必须完整显示（不要顶部羽化/遮挡）
        if off <= 2 {
            rowsFade.locations = [0, NSNumber(value: Double(c / h)), 1]
            rowsFade.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        } else {
            rowsFade.locations = [0, NSNumber(value: Double(a / h)), NSNumber(value: Double(b / h)),
                                  NSNumber(value: Double(c / h)), 1]
            rowsFade.colors = [UIColor.clear.cgColor, UIColor.clear.cgColor, UIColor.black.cgColor,
                               UIColor.black.cgColor, UIColor.clear.cgColor]
        }
        CATransaction.commit()
        if scheduleLayout { setNeedsLayout() }
    }

    /// 调试用：把列表面板滚到指定偏移（-v1-demolist-scroll=N）
    var listScrollForDemo: UIScrollView? { pane == .list ? listScroll : nil }

    /// 调试用：把列表模式量到的几何写进控制台，用来对 AM 的数值
    func demoDumpFrames() {
        func f(_ r: CGRect) -> String {
            String(format: "(%.1f,%.1f,%.1f,%.1f)", r.origin.x, r.origin.y, r.size.width, r.size.height)
        }
        NSLog("[LM] page=\(f(bounds)) safeTop=\(window?.safeAreaInsets.top ?? -1) pane=\(pane.rawValue) land=\(bounds.width > bounds.height)")
        NSLog("[LM] scroll=\(f(listScroll.frame)) content=\(listScroll.contentSize) offset=\(listScroll.contentOffset.y)")
        NSLog("[LM] pillsRow=\(f(pillsRow.frame))")
        for (i, b) in listPills.enumerated() { NSLog("[LM] pill\(i)=\(f(b.frame))") }
        NSLog("[LM] secTitle=\(f(secTitleLabel.frame)) secSub=\(f(secSubLabel.frame)) pinTitle=\(f(pinTitleLabel.frame))")
        NSLog("[LM] rowsBox=\(f(rowsBox.frame)) rows=\(rowViews.count)")
        for (i, r) in rowViews.prefix(3).enumerated() { NSLog("[LM] row\(i)=\(f(r.frame))") }
        NSLog("[LM] cover=\(f(cover.frame)) name=\(f(nameLabel.frame)) artist=\(f(artistLabel.frame)) star=\(f(star.frame)) more=\(f(more.frame))")
        NSLog("[LM] collapse=\(listCollapse) pin=\(listPinAlpha) a(cover)=\(cover.alpha) a(sec)=\(secTitleLabel.alpha) secF=\(f(secTitleLabel.convert(secTitleLabel.bounds, to: self)))")
        NSLog("[LM] progress=\(f(progressBar.frame)) tools=\(f(tools.frame)) selBg=\(f(listSelBg.frame))")
    }

    // MARK: - 交互
    /// 内容区入场位移：只动 layer.transform（3D 变换不影响 frame），布局照旧写 frame
    private func slideInContent(_ v: UIView, dy: CGFloat) {
        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = CATransform3DMakeTranslation(0, dy, 0)
        anim.toValue = CATransform3DIdentity
        anim.duration = 0.42
        anim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        v.layer.removeAnimation(forKey: "contentSlide")
        v.layer.transform = CATransform3DIdentity
        v.layer.add(anim, forKey: "contentSlide")
        contentEntranceUntil = CACurrentMediaTime() + 0.45
        v.alpha = 0
        UIView.animate(withDuration: 0.42, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            v.alpha = 1
        }
    }

    /// 长按拖拽排序（AM：按住行提起，上下拖到目标位置）
    @objc private func handleReorder(_ g: UILongPressGestureRecognizer) {
        guard pane == .list, !rowViews.isEmpty else { return }
        let p = g.location(in: rowsBox)
        switch g.state {
        case .began:
            guard let idx = rowIndex(at: p), rowViews[idx].tag >= 0 else { return }
            let row = rowViews[idx]
            dragRow = row
            dragStartIndex = idx
            dragLastSlot = idx
            dragTouchOffset = p.y - row.frame.minY
            rowsBox.bringSubviewToFront(row)
            row.layer.shadowColor = UIColor.black.cgColor
            row.layer.shadowOpacity = 0.4
            row.layer.shadowRadius = 12
            row.layer.shadowOffset = CGSize(width: 0, height: 6)
            UIView.animate(withDuration: 0.15) {
                row.transform = CGAffineTransform(scaleX: 1.02, y: 1.02)
            }
            listScroll.isScrollEnabled = false
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .changed:
            guard let row = dragRow else { return }
            let h = Self.listRowH
            let top = min(max(0, p.y - dragTouchOffset), max(0, rowsBox.bounds.height - h))
            row.center = CGPoint(x: row.center.x, y: top + h / 2)
            let slot = min(max(0, Int(((top + h / 2) / h).rounded())), rowViews.count - 1)
            if slot != dragLastSlot { moveVisualRow(to: slot) }
        case .ended, .cancelled:
            guard let row = dragRow else { return }
            listScroll.isScrollEnabled = true
            let to = rowViews.firstIndex { $0 === row } ?? dragStartIndex
            let from = dragStartIndex
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut]) {
                row.transform = .identity
                row.center = CGPoint(x: row.center.x, y: CGFloat(to) * Self.listRowH + Self.listRowH / 2)
            }
            row.layer.shadowOpacity = 0
            dragRow = nil
            dragLastSlot = -1
            dragStartIndex = -1
            reorderFinishedAt = CACurrentMediaTime()
            finishReorder(from: from, to: to)
        default:
            break
        }
    }

    /// 提交排序：把显示第 from 行挪到第 to 行
    private func finishReorder(from: Int, to: Int) {
        guard from >= 0, to >= 0, from != to,
              from < listRowSongs.count, to < listRowSongs.count else { return }
        let a = listRowSongs[from], b = listRowSongs[to]
        guard a != b else { return }
        onReorderQueue?(a, b)
    }

    /// 调试：直接走一遍排序提交（-v1-demoreorder）
    func demoReorder(from: Int, to: Int) {
        guard pane == .list else { return }
        finishReorder(from: from, to: to)
    }

    /// 调试：打印内容区在动画中的实时 transform（presentation layer）
    func demoProbeContent(_ tag: String) {
        func m42(_ v: UIView) -> String {
            let pl = v.layer.presentation() ?? v.layer
            return String(format: "ty=%.1f a=%.2f", pl.transform.m42, pl.opacity)
        }
        NSLog("[LM] probe \(tag) list[\(m42(listScroll))] lyrics[\(m42(lyricsView))] hidden=\(listScroll.isHidden ? 1 : 0)\(lyricsView.isHidden ? 1 : 0)")
    }

    private func rowIndex(at point: CGPoint) -> Int? {
        let idx = Int(floor(point.y / Self.listRowH))
        return (idx >= 0 && idx < rowViews.count) ? idx : nil
    }

    /// 视觉上把被拖的行挪到 slot，其余行动画归位
    private func moveVisualRow(to slot: Int) {
        guard let row = dragRow, let cur = rowViews.firstIndex(where: { $0 === row }) else { return }
        guard slot != cur else { return }
        rowViews.remove(at: cur)
        rowViews.insert(row, at: min(slot, rowViews.count))
        dragLastSlot = slot
        UISelectionFeedbackGenerator().selectionChanged()
        for (i, v) in rowViews.enumerated() where v !== row {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut]) {
                v.center = CGPoint(x: v.center.x, y: CGFloat(i) * Self.listRowH + Self.listRowH / 2)
            }
        }
    }

    @objc private func tapShufflePill() { onShuffleTap?() }
    @objc private func tapRepeatPill() { onRepeatTap?() }
    @objc private func tapAutoplayPill() { onAutoplayTap?() }
    @objc private func tapCrossfadePill() { onCrossfadeTap?() }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === listScroll else { return }
        applyListScroll()
    }
    @objc private func tapGrabber() { onCollapse?() }
    @objc private func tapStar() { onStar?() }
    @objc private func tapMore() { onMore?(more) }

    /// 让播放页「…」直接弹原生菜单（系统形变）
    func setMoreMenu(_ menu: UIMenu?) {
        more.menu = menu
        more.showsMenuAsPrimaryAction = (menu != nil)
    }
    @objc private func tapPrev() { onPrev?() }
    @objc private func tapPlay() { onPlayPause?() }
    @objc private func tapNext() { onNext?() }
    @objc private func tapAirPlayBtn() { onAirPlay?() }
    @objc private func tapQueue() { onQueue?() }
    @objc private func tapCover() { onCoverTap?() }
    @objc private func tapQueueRow(_ g: UITapGestureRecognizer) {
        guard dragRow == nil else { return }                       // 长按拖拽排序时不当作「点歌」
        guard CACurrentMediaTime() - reorderFinishedAt > 0.4 else { return }
        onPickQueueIndex?(g.view?.tag ?? 0)
    }
    @objc private func tapLyrics() { onLyricsTap?() }
    /// 进度条：按下即定位，过程只更新填充，松手才真正 seek
    @objc private func handleScrub(_ g: UILongPressGestureRecognizer) {
        let r = CGFloat(min(1, max(0, g.location(in: progressHit).x / max(1, progressHit.bounds.width))))
        switch g.state {
        case .began, .changed:
            scrubRatio = r
            setNeedsLayout()
        case .ended, .cancelled, .failed:
            scrubRatio = nil
            position = duration * r
            onSeek?(Double(r))
        default:
            break
        }
    }

    /// 音量条：按下即定位；填充先画，系统音量写入做节流
    @objc private func handleVolume(_ g: UILongPressGestureRecognizer) {
        let r = CGFloat(min(1, max(0, g.location(in: volumeHit).x / max(1, volumeHit.bounds.width))))
        switch g.state {
        case .began, .changed:
            setVolumeRatio(r, commit: false)
        case .ended, .cancelled, .failed:
            setVolumeRatio(r, commit: true)
        default:
            break
        }
    }

    private func setVolumeRatio(_ r: CGFloat, commit: Bool) {
        volumeTouched = true
        volumeRatio = min(1, max(0, r))
        // ① 先把填充画上去：纯本地绘制，绝不阻塞，手指到哪条到哪
        volumeFill.frame.size.width = volume.bounds.width * volumeRatio
        // ② 再写系统音量。写系统音量是一次跨进程调用，逐个触摸事件都写会让手感发涩，
        //    所以节流到 ≥50ms 一次，松手时无条件补最后一次。
        guard let sv = systemVolumeSlider else {
            if commit { onVolume?(Double(volumeRatio)) }   // 退化：MPVolumeView 结构变了
            return
        }
        let now = CACurrentMediaTime()
        guard commit || now - lastVolumeWrite >= 0.05 else { return }
        if commit || abs(CGFloat(sv.value) - volumeRatio) > 0.004 {
            lastVolumeWrite = now
            sv.value = Float(volumeRatio)
        }
    }

    /// 形变期间把页面自己的封面藏起来——封面是迷你条那张，会移动到页面上
    var coverHiddenDebug: Bool { cover.isHidden }

    // MARK: Step0-B 诊断（只读）：封面视图的窗口几何，供形变探针记录
    var probeCoverView: UIImageView { cover }
    var probeCoverFrameInWindow: CGRect { cover.convert(cover.bounds, to: nil) }
    /// 背景是否处于「隐藏」状态（只读，供探针记录）
    var probeBackgroundHidden: Bool { bgImage.isHidden }

    // MARK: Step0-C 诊断（只读）
    var probeBGView: UIImageView { bgImage }
    var probeTitleLabel: UILabel { nameLabel }
    var probeArtistLabel: UILabel { artistLabel }
    var probePlayButton: UIButton { playBtn }

    // 形变期间直接把封面从视图树里摘出去（任何布局都复活不了它），结束后原位插回
    private var coverHome: UIView?
    private var coverHomeIndex = 0

    func setCoverHidden(_ hidden: Bool) {
        if hidden {
            guard cover.superview != nil else { cover.isHidden = true; return }
            coverHome = cover.superview
            coverHomeIndex = coverHome?.subviews.firstIndex(of: cover) ?? 0
            cover.removeFromSuperview()
        } else {
            cover.isHidden = false
            if let home = coverHome, cover.superview == nil {
                home.insertSubview(cover, at: min(coverHomeIndex, home.subviews.count))
            }
            coverHome = nil
        }
    }

    /// 形变期间把页面自己的背景藏起来（由盒子那层统一提供，避免出现接缝）
    func setBackgroundHidden(_ hidden: Bool) {
        bgImage.isHidden = hidden
        dim.isHidden = hidden
    }

    /// 转场驱动封面（容器坐标 = 页面坐标，因为页面铺满容器）
    func setCoverMorphRectOverride(_ rect: CGRect?, radius: CGFloat) {
        coverMorphRect = rect
        coverMorphRadius = radius
    }

    /// 供转场取封面位置用
    var coverFrame: CGRect { cover.frame }
    /// 页面封面在另一个坐标系里的矩形（转场终点直接用它，不用另算常量）
    func coverRect(in other: UIView) -> CGRect { convert(cover.frame, to: other) }
    var coverImage: UIImage? { cover.image }
}

extension UIImage {
    /// 取封面平均主色 → 压暗 → 做上亮下暗的柔和渐变（播放页背景）
    func v1DominantBlurred() -> UIImage? {
        guard let cg = cgImage else { return nil }
        let ci = CIImage(cgImage: cg)
        guard let avg = CIFilter(name: "CIAreaAverage",
                                 parameters: [kCIInputImageKey: ci,
                                              kCIInputExtentKey: CIVector(cgRect: ci.extent)])?.outputImage else { return nil }
        let ctx = CIContext()
        var px = [UInt8](repeating: 0, count: 4)
        ctx.render(avg, toBitmap: &px, rowBytes: 4,
                   bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        let r = CGFloat(px[0]) / 255, g = CGFloat(px[1]) / 255, b = CGFloat(px[2]) / 255
        // 取主色本身（不压暗）：顶部就是原主色，底部略深一点点做层次
        let top = UIColor(red: r, green: g, blue: b, alpha: 1)
        let bottom = UIColor(red: r * 0.86, green: g * 0.86, blue: b * 0.86, alpha: 1)
        let size = CGSize(width: 8, height: 128)
        return UIGraphicsImageRenderer(size: size).image { c in
            guard let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: [top.cgColor, bottom.cgColor] as CFArray,
                                        locations: [0, 1]) else { return }
            c.cgContext.drawLinearGradient(grad, start: .zero,
                                           end: CGPoint(x: 0, y: size.height), options: [])
        }
    }

    func v1PageBlurred(radius: CGFloat) -> UIImage? {
        guard let cg = cgImage else { return nil }
        let ci = CIImage(cgImage: cg).clampedToExtent()
        guard let f = CIFilter(name: "CIGaussianBlur") else { return nil }
        f.setValue(ci, forKey: kCIInputImageKey)
        f.setValue(radius, forKey: kCIInputRadiusKey)
        guard let out = f.outputImage else { return nil }
        // 调色（借鉴 Melisma 的做法压在我们自己的模糊图上）：降饱和、压暗、提一点对比
        var graded = out
        if let cc = CIFilter(name: "CIColorControls") {
            cc.setValue(out, forKey: kCIInputImageKey)
            cc.setValue(0.85, forKey: kCIInputSaturationKey)
            cc.setValue(-0.10, forKey: kCIInputBrightnessKey)
            cc.setValue(1.06, forKey: kCIInputContrastKey)
            if let g = cc.outputImage { graded = g }
        }
        let ctx = CIContext()
        guard let result = ctx.createCGImage(graded, from: CIImage(cgImage: cg).extent) else { return nil }
        return UIImage(cgImage: result)
    }
}
