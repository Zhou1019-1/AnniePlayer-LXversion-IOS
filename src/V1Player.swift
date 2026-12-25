#if os(iOS)
// 安妮 V1 · 原生播放页（试验）
//
// 为什么必须是原生（2026-11-17 主人）：
//   「播放页要完美复刻 AM 旋转屏幕的效果，v0 版本是确认过做不到的」
//   · v0 的界面是 WKWebView 画的：网页不参与系统转屏过渡，只能自己补快照 / FLIP，
//     所以永远"像"不了——这是结构问题，不是调参数能解决的。
//   · 这里是原生视图：转屏时系统把我们的视图一起转（viewWillTransition + coordinator），
//     封面、歌名、进度条在同一套动画里连续插值，这就是 AM 那个效果的来源。
//
// 范围：只有播放页（封面 / 歌名歌手 / 进度条 / 上一首-播放-下一首）。
// 音频全部复用既有 AudioEngine，不重写音频层。
//
// 入口：设置 → 开发者 → 打开 V1 原生播放页（转屏试验）→ window.mine.v1Player()

import UIKit
import PhotosUI
import Combine
import MediaPlayer
import AVKit
import WebKit
import CoreImage
import Network
import Darwin

/// 浅色 / 深色双模式的自适应颜色工具（2026-11-27 主题改造）
/// · v1Fill：半透明填充。深色用白色叠加，浅色用黑色叠加，两边都能看出来
/// · 页面文字一律走语义色（.label / .secondaryLabel / .tertiaryLabel / .placeholderText）
extension UIColor {
    static func v1Fill(_ alpha: CGFloat) -> UIColor {
        UIColor { t in
            (t.userInterfaceStyle == .dark ? UIColor.white : UIColor.black).withAlphaComponent(alpha)
        }
    }
}

/// 空白区域不拦截触摸的容器：子视图照常响应，空白处把事件让给下层
/// 只让子视图接收点击的毛玻璃层（否则整屏毛玻璃会吃掉所有触摸）
final class V1PassthroughEffectView: UIVisualEffectView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let v = super.hitTest(point, with: event)
        if v === self || v === contentView { return nil }
        return v
    }
}

final class V1PassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let v = super.hitTest(point, with: event)
        return v === self ? nil : v
    }
}

final class V1PassThroughStack: UIStackView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let v = super.hitTest(point, with: event)
        return v === self ? nil : v
    }
}

final class V1PlayerLauncher {
    static let shared = V1PlayerLauncher()
    private init() {}

    func present() {
        DispatchQueue.main.async {
            guard let root = Self.keyWindow?.rootViewController else { return }
            var top = root
            while let presented = top.presentedViewController { top = presented }
            let vc = V1PlayerController()
            vc.modalPresentationStyle = .fullScreen
            top.present(vc, animated: true)
        }
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
    }
}

// MARK: - 自绘菜单（AM 风格玻璃卡片）
//
// 系统 UIAlertController 的 actionSheet 在 iOS 27 上是"气泡+堆叠胶囊"的观感，
// 和 AM 那种"贴着按钮弹出的圆角玻璃卡片"完全不是一回事（2026-11-18 主人：
// 「菜单的形状很怪异」），所以菜单自己画。

final class V1Menu: UIView {

    struct Row {
        enum Style { case normal, destructive }
        var title: String
        var subtitle: String? = nil
        var value: String? = nil
        var icon: String? = nil
        var style: Style = .normal
        var action: () -> Void
    }

    private let card: UIVisualEffectView = {
        if #available(iOS 26.0, *) {
            return UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        }
        return UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
    }()
    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var rows: [Row] = []
    private var anchorFrame: CGRect = .zero
    private var cardLeading: NSLayoutConstraint!
    private var cardTop: NSLayoutConstraint!
    private var cardBottom: NSLayoutConstraint!
    private var dropDown = false
    private var cardHeight: NSLayoutConstraint!

    static func show(in host: UIView, anchorView: UIView, rows: [Row],
                     dropDown: Bool = false,
                     cover: UIImage? = nil, title: String = "", artist: String = "") {
        guard !rows.isEmpty else { return }
        let menu = V1Menu(rows: rows)
        menu.dropDown = dropDown
        menu.anchorFrame = anchorView.convert(anchorView.bounds, to: host)
        host.addSubview(menu)
        menu.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            menu.topAnchor.constraint(equalTo: host.topAnchor),
            menu.bottomAnchor.constraint(equalTo: host.bottomAnchor),
            menu.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            menu.trailingAnchor.constraint(equalTo: host.trailingAnchor),
        ])
        host.layoutIfNeeded()
        menu.present()
    }

    private init(rows: [Row]) {
        super.init(frame: .zero)
        self.rows = rows
        backgroundColor = .clear

        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        scrollView.showsVerticalScrollIndicator = true
        scrollView.alwaysBounceVertical = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(scrollView)

        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        stack.addArrangedSubview(quickRow())
        for (i, row) in rows.enumerated() {
            if i == 0 { stack.addArrangedSubview(separator()) }
            stack.addArrangedSubview(rowView(row, index: i))
        }

        cardLeading = card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16)
        cardTop = card.topAnchor.constraint(equalTo: topAnchor, constant: 100)
        cardHeight = card.heightAnchor.constraint(equalToConstant: 200)
        NSLayoutConstraint.activate([
            cardLeading, cardTop, cardHeight,
            card.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.60),
            scrollView.topAnchor.constraint(equalTo: card.contentView.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            stack.widthAnchor.constraint(equalTo: scrollView.widthAnchor),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped(_:)))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func separator() -> UIView {
        let box = UIView()
        let line = UIView()
        line.backgroundColor = UIColor.v1Fill(0.14)
        line.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            line.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            line.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            line.heightAnchor.constraint(equalToConstant: 0.5),
            box.heightAnchor.constraint(equalToConstant: 1),
        ])
        return box
    }

    /// 顶部快捷按钮：下载 / 收藏（菜单里也有同名的行，动作一致）
    private func quickRow() -> UIView {
        let items: [(String, String)] = [("arrow.down.circle", "下载"), ("heart", "收藏")]
        let row = UIStackView()
        row.axis = .horizontal
        row.distribution = .fillEqually
        for (i, item) in items.enumerated() {
            let b = UIButton(type: .system)
            var cfg = UIButton.Configuration.plain()
            cfg.image = UIImage(systemName: item.0, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .regular))
            cfg.title = item.1
            cfg.imagePlacement = .top
            cfg.imagePadding = 6
            cfg.baseForegroundColor = .label
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0)
            b.configuration = cfg
            b.tag = 2000 + i
            b.addTarget(self, action: #selector(quickTapped(_:)), for: .touchUpInside)
            row.addArrangedSubview(b)
        }
        return row
    }

    @objc private func quickTapped(_ sender: UIButton) {
        let i = sender.tag - 2000
        dismiss { [weak self] in
            guard let self else { return }
            let keys = ["下载", "收藏"]
            let key = keys[max(0, min(i, keys.count - 1))]
            if let row = self.rows.first(where: { $0.title.contains(key) }) { row.action() }
        }
    }

    private func rowView(_ row: Row, index: Int) -> UIView {
        let container = UIControl()
        container.tag = index
        container.addTarget(self, action: #selector(rowTapped(_:)), for: .touchUpInside)

        let icon = UIImageView()
        icon.contentMode = .scaleAspectFit
        icon.tintColor = row.style == .destructive
            ? UIColor(red: 0.98, green: 0.30, blue: 0.28, alpha: 1) : UIColor.label
        icon.image = row.icon.flatMap {
            UIImage(systemName: $0, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .regular))
        }
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true

        let title = UILabel()
        title.text = row.title
        title.font = .systemFont(ofSize: 17)
        title.textColor = row.style == .destructive
            ? UIColor(red: 0.98, green: 0.30, blue: 0.28, alpha: 1) : .white

        let v = UIStackView(arrangedSubviews: [title])
        v.axis = .vertical
        v.spacing = 2
        if let sub = row.subtitle, !sub.isEmpty {
            let s = UILabel()
            s.text = sub
            s.font = .systemFont(ofSize: 13)
            s.textColor = UIColor.secondaryLabel
            v.addArrangedSubview(s)
        }

        let h = UIStackView(arrangedSubviews: [icon, v])
        h.axis = .horizontal
        h.alignment = .center
        h.spacing = 14
        h.isUserInteractionEnabled = false
        h.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(h)
        NSLayoutConstraint.activate([
            h.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            h.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            h.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            h.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 42),
        ])
        return container
    }

    private func present() {
        let width = bounds.width * 0.60
        let margin: CGFloat = 16
        let need = stack.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height)).height
        let right = min(bounds.width - margin, max(margin + width, anchorFrame.maxX))
        cardLeading.constant = right - width

        if dropDown {
            // 横屏：从按钮下方展开
            if cardBottom != nil { cardBottom.isActive = false }
            cardTop.isActive = false
            cardTop = card.topAnchor.constraint(equalTo: topAnchor, constant: anchorFrame.maxY + 8)
            cardTop.isActive = true
            let available = bounds.height - (anchorFrame.maxY + 8) - margin
            cardHeight.constant = min(min(bounds.height * 0.46, available), max(140, need))
        } else {
            // 竖屏：从按钮上方顶上去
            if cardTop != nil { cardTop.isActive = false }
            if cardBottom != nil { cardBottom.isActive = false }
            cardBottom = card.bottomAnchor.constraint(equalTo: topAnchor, constant: anchorFrame.minY - 8)
            cardBottom.isActive = true
            let available = anchorFrame.minY - 8 - margin
            cardHeight.constant = min(min(bounds.height * 0.46, available), max(140, need))
        }
        layoutIfNeeded()
        card.transform = CGAffineTransform(translationX: 0, y: -8).scaledBy(x: 0.97, y: 0.97)
        card.alpha = 0
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.86,
                       initialSpringVelocity: 0.4, options: [.allowUserInteraction]) {
            self.card.transform = .identity
            self.card.alpha = 1
        }
    }

    private func dismiss(_ completion: (() -> Void)? = nil) {
        UIView.animate(withDuration: 0.14, animations: {
            self.card.alpha = 0
            self.card.transform = CGAffineTransform(translationX: 0, y: -4)
        }, completion: { _ in
            self.removeFromSuperview()
            completion?()
        })
    }

    @objc private func rowTapped(_ sender: UIControl) {
        let row = rows[sender.tag]
        dismiss { row.action() }
    }

    @objc private func backgroundTapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        if card.frame.contains(p) { return }
        dismiss()
    }
}

// MARK: - 艺人页 / 专辑页（参考 v0 版型，列表更轻）

final class V1SongsPageController: UIViewController {
    private let pageTitle: String
    private let pageSubtitle: String
    private let coverImage: UIImage?
    private let keyword: String
    private let onPick: ([String: Any]) -> Void

    private let table = UITableView(frame: .zero, style: .plain)
    private var songs: [[String: Any]] = []
    private let emptyLabel = UILabel()

    init(title: String, subtitle: String, cover: UIImage?, keyword: String,
         onPick: @escaping ([String: Any]) -> Void) {
        self.pageTitle = title
        self.pageSubtitle = subtitle
        self.coverImage = cover
        self.keyword = keyword
        self.onPick = onPick
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let bg = UIImageView(image: coverImage)
        bg.contentMode = .scaleAspectFill
        bg.clipsToBounds = true
        bg.alpha = 0.35
        bg.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bg)
        let dim = UIView()
        dim.backgroundColor = UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor.black.withAlphaComponent(0.55)
                : UIColor.systemBackground.withAlphaComponent(0.78)
        }
        dim.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(dim)

        let back = UIButton(type: .system)
        back.setImage(UIImage(systemName: "chevron.down",
                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)),
                      for: .normal)
        back.tintColor = .label
        back.translatesAutoresizingMaskIntoConstraints = false
        back.addTarget(self, action: #selector(close), for: .touchUpInside)
        view.addSubview(back)

        let cover = UIImageView(image: coverImage)
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 12
        cover.layer.cornerCurve = .continuous
        cover.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cover)

        let title = UILabel()
        title.text = pageTitle
        title.font = .systemFont(ofSize: 26, weight: .bold)
        title.textColor = .label
        title.numberOfLines = 2
        let sub = UILabel()
        sub.text = pageSubtitle
        sub.font = .systemFont(ofSize: 15)
        sub.textColor = UIColor.secondaryLabel
        let textBox = UIStackView(arrangedSubviews: [title, sub])
        textBox.axis = .vertical
        textBox.spacing = 4
        textBox.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textBox)

        table.backgroundColor = .clear
        table.separatorColor = .separator
        table.contentInsetAdjustmentBehavior = .never

        table.dataSource = self
        table.delegate = self
        table.register(UITableViewCell.self, forCellReuseIdentifier: "c")
        // 底部让出「迷你条 + 玻璃底栏」的高度，最近添加的卡片不会被压住
        table.contentInset = UIEdgeInsets(top: 0, left: 0, bottom: 150, right: 0)
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)

        emptyLabel.text = "载入中…"
        emptyLabel.textColor = UIColor.tertiaryLabel
        emptyLabel.font = .systemFont(ofSize: 15)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            bg.topAnchor.constraint(equalTo: view.topAnchor),
            bg.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bg.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dim.topAnchor.constraint(equalTo: view.topAnchor),
            dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            back.widthAnchor.constraint(equalToConstant: 32),
            back.heightAnchor.constraint(equalToConstant: 32),
            cover.topAnchor.constraint(equalTo: back.bottomAnchor, constant: 24),
            cover.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            cover.widthAnchor.constraint(equalToConstant: 140),
            cover.heightAnchor.constraint(equalToConstant: 140),
            textBox.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 16),
            textBox.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
            textBox.centerYAnchor.constraint(equalTo: cover.centerYAnchor),
            table.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 20),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: table.topAnchor, constant: 24),
        ])

        Task { @MainActor in
            let hits = await KugouService.shared.search(keyword: keyword, page: 1, limit: 30)
            self.songs = hits
            self.emptyLabel.text = hits.isEmpty ? "没找到相关歌曲" : ""
            self.table.reloadData()
        }
    }

    @objc private func close() { dismiss(animated: true) }
}

extension V1SongsPageController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { songs.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "c", for: indexPath)
        let s = songs[indexPath.row]
        let title = (s["title"] as? String) ?? (s["name"] as? String) ?? "未知"
        let artist = (s["artist"] as? String) ?? ""
        var cfg = cell.defaultContentConfiguration()
        cfg.text = title
        cfg.textProperties.color = .label
        cfg.textProperties.font = .systemFont(ofSize: 17)
        cfg.secondaryText = artist
        cfg.secondaryTextProperties.color = UIColor.secondaryLabel
        cell.contentConfiguration = cfg
        cell.backgroundColor = .clear
        let bg = UIView()
        bg.backgroundColor = UIColor.v1Fill(0.06)
        cell.selectedBackgroundView = bg
        return cell
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 4 && indexPath.row == 2 {
            let vc = V1ShelfProtoController()
            vc.modalPresentationStyle = .fullScreen
            present(vc, animated: true)
            return
        }
        onPick(songs[indexPath.row])
    }
}

// MARK: - 新骨架（V1Shell，先放在同一文件里避免动 pbxproj）


// MARK: - 迷你播放条

/// 全局「正在播放」状态：播放页写入，迷你条/主页读取
/// 播放页背景来源：优先自定义壁纸，没有就用封面。
/// 背景（page.backdrop / 盒子那张模糊图）和封面（page.artwork）从这里分叉，
/// 所以换壁纸不用碰动画里的任何一行。
/// 没有封面时的占位图：灰底 + 音符（AM 也是这么一块灰的）
enum V1Placeholder {
    private static var cached: UIImage?
    static var cover: UIImage {
        if let c = cached { return c }
        let side: CGFloat = 600
        let img = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { ctx in
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [UIColor(white: 0.30, alpha: 1).cgColor,
                                        UIColor(white: 0.18, alpha: 1).cgColor] as CFArray,
                               locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(g, start: .zero,
                                             end: CGPoint(x: 0, y: side), options: [])
            let cfg = UIImage.SymbolConfiguration(pointSize: side * 0.34, weight: .regular)
            if let note = UIImage(systemName: "music.note", withConfiguration: cfg)?
                .withTintColor(UIColor(white: 1, alpha: 0.55), renderingMode: .alwaysOriginal) {
                note.draw(at: CGPoint(x: (side - note.size.width) / 2,
                                      y: (side - note.size.height) / 2))
            }
        }
        cached = img
        return img
    }
}

final class V1Backdrop {
    static let shared = V1Backdrop()
    private let key = "v1.wallpaper.png"

    var custom: UIImage? {
        didSet {
            if let c = custom, let d = c.pngData() { UserDefaults.standard.set(d, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
    }
    private init() {
        if let d = UserDefaults.standard.data(forKey: key) { custom = UIImage(data: d) }
    }

    /// 播放页背景用哪张图
    func image(cover: UIImage?) -> UIImage? { custom ?? cover }
}

final class V1NowPlaying {
    static let shared = V1NowPlaying()
    var title = ""
    var artist = ""
    var cover: UIImage?
    var isPlaying = false

    /// 播放页注册进来的遥控口：迷你条上的播放/下一首直接控正在放的那一份
    var onTogglePlay: (() -> Void)?
    var onNextTrack: (() -> Void)?

    /// 上一次退出前的播放态（歌 + 进度），下次启动接回来
    var song: [String: Any] = [:]
    var position: Double = 0
    var duration: Double = 0
    /// 上次的播放队列与当前下标（重启后续上整个播放列表）
    var queue: [[String: Any]] = []
    var queueIndex: Int = 0
    private let stateKey = "v1.nowplaying.json"

    private var primingURL: URL?

    /// 切歌时就把封面缩略图拉下来备好。
    /// 播放页背景是封面模糊（放大后看不出清晰度差别），所以缩略图足够；
    /// 这样点开播放页时封面从第一帧就在，不用等大图。
    func primeCover() {
        let s = (song["cover"] as? String) ?? (song["img"] as? String) ?? ""
        guard !s.isEmpty, let u = URL(string: s) else { return }
        if primingURL == u && cover != nil { return }
        primingURL = u
        URLSession.shared.dataTask(with: u) { [weak self] data, _, _ in
            guard let data, let img = UIImage(data: data) else { return }
            DispatchQueue.main.async {
                self?.cover = img
                NotificationCenter.default.post(name: .v1NowPlayingRestored, object: nil)
            }
        }.resume()
    }

    func persistState() {
        let o: [String: Any] = ["song": song, "title": title, "artist": artist,
                                "position": position, "duration": duration,
                                "queue": queue, "index": queueIndex]
        if let d = try? JSONSerialization.data(withJSONObject: o) {
            UserDefaults.standard.set(d, forKey: stateKey)
        }
    }

    private func restoreState() {
        guard let data = UserDefaults.standard.data(forKey: stateKey),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        song = (o["song"] as? [String: Any]) ?? [:]
        title = (o["title"] as? String) ?? ""
        artist = (o["artist"] as? String) ?? (song["singer"] as? String) ?? ""
        position = (o["position"] as? Double) ?? 0
        duration = (o["duration"] as? Double) ?? 0
        queue = (o["queue"] as? [[String: Any]]) ?? []
        queueIndex = (o["index"] as? Int) ?? 0
        // 封面按上次的地址拉一次，迷你条启动就有图
        if let s = (song["cover"] as? String) ?? (song["img"] as? String), let u = URL(string: s) {
            URLSession.shared.dataTask(with: u) { [weak self] data, _, _ in
                guard let data, let img = UIImage(data: data) else { return }
                DispatchQueue.main.async {
                    self?.cover = img
                    NotificationCenter.default.post(name: .v1NowPlayingRestored, object: nil)
                }
            }.resume()
        }
    }

    private let key = "v1.recent.json"
    private(set) var recentSongs: [[String: Any]] = []

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            recentSongs = arr
        }
        // 2026-12-01：旧版本持久化的播放态里 artist 可能是空的（显示「未知歌手」）——
        //   schema 升到 2 时清一次，避免旧脏数据一直挂在迷你条上
        let schemaKey = "v1.np.schema"
        if UserDefaults.standard.integer(forKey: schemaKey) < 2 {
            UserDefaults.standard.removeObject(forKey: stateKey)
            UserDefaults.standard.set(2, forKey: schemaKey)
        }
        restoreState()
    }

    func notePlayed(song: [String: Any], title: String, artist: String) {
        guard !title.isEmpty else { return }
        recentSongs.removeAll { (($0["title"] as? String) ?? ($0["name"] as? String)) == title }
        recentSongs.insert(song, at: 0)
        if recentSongs.count > 40 { recentSongs = Array(recentSongs.prefix(40)) }
        if let data = try? JSONSerialization.data(withJSONObject: recentSongs) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

extension Notification.Name {
    static let v1NowPlayingRestored = Notification.Name("v1NowPlayingRestored")
}

/// AM-DOWN-90：文字跟「背景明暗」走，而不是跟系统主题走死。
///   · 玻璃类背景（迷你条/胶囊）：系统玻璃本身跟随外观 ⇒ 用 trait 判断即等于判断背景；
///   · 图片类背景（播放页封面模糊图）：直接采样图片平均亮度。
enum V1Tone {
    /// 主文字：深色背景白、浅色背景黑
    static func primary(lightBackground: Bool) -> UIColor {
        lightBackground ? UIColor(white: 0, alpha: 1) : UIColor(white: 1, alpha: 1)
    }
    /// 次要文字（歌手名）：深色背景白 60%（原样）、浅色背景黑 85%（保持可读、不发灰）
    static func artist(lightBackground: Bool) -> UIColor {
        lightBackground ? UIColor(white: 0, alpha: 0.85) : UIColor(white: 1, alpha: 0.6)
    }
    /// 玻璃背景是否为浅色
    static func isLightGlass(_ trait: UITraitCollection) -> Bool {
        trait.userInterfaceStyle == .light
    }
    /// 图片背景是否为浅色（1×1 下采样求相对亮度；带一点黑蒙版按比例折减）
    static func isLight(image: UIImage?, dimAlpha: CGFloat = 0) -> Bool {
        guard let cg = image?.cgImage else { return false }
        var px = [UInt8](repeating: 0, count: 4)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1,
                                      bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return false }
        let r = Double(px[0]) / 255, g = Double(px[1]) / 255, b = Double(px[2]) / 255
        let luma = (0.2126 * r + 0.7152 * g + 0.0722 * b) * (1 - Double(dimAlpha))
        return luma > 0.55
    }
}

final class V1MiniPlayer: UIView, UIGestureRecognizerDelegate {

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    /// 点在播放/下一首按钮上不算点条身，避免一次点击同时开播放页
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let pt = touch.location(in: self)
        if playButton.frame.contains(pt) || nextButton.frame.contains(pt) { return false }
        return true
    }

    var onTap: (() -> Void)?
    private let cover = UIImageView()
    private let title = UILabel()
    private let artist = UILabel()
    /// AM-DOWN-42：标题 + 艺人两行共用的垂直 stack（原为 init 内局部变量，提升为属性以便落位动画访问）
    private var texts: UIStackView!
    /// AM-DOWN-48：过渡文字层需要读取 mini 两行文字的位置/内容，并在飞行期隐藏它
    var transitionTextStack: UIStackView { texts }
    private let playButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private var nextWidth: NSLayoutConstraint!
    /// 最低高度（低优先级）：真实高度由宿主决定（系统 bottomAccessory 给的是 48）
    private lazy var minHeight: NSLayoutConstraint = {
        let c = heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        c.priority = .defaultLow
        return c
    }()
    var onPlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    /// 按下/抬起的时机回调：宿主用它暂停布局，避免把放大形变重置掉
    var onPressChange: ((Bool) -> Void)?
    private var pressing = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.cornerCurve = .circular
        clipsToBounds = true

        // 玻璃由外层形变容器统一提供（收起时容器就是这条迷你条），这里不再自带一层

        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 7
        cover.backgroundColor = UIColor(white: 0.5, alpha: 0.25)
        cover.translatesAutoresizingMaskIntoConstraints = false

        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = .label
        artist.font = .systemFont(ofSize: 12)
        // AM-DOWN-90：按**实际背景明暗**给文字上色（不跟系统主题走死）：
        //   深色背景 ⇒ 白（歌手名白 60%，与原来一致）；浅色背景 ⇒ 黑（歌手名黑 85%，
        //   不能用 secondaryLabel 那种 60% 灰——在浅色玻璃上会显得发灰、像没生效）。
        artist.textColor = V1Tone.artist(lightBackground: V1Tone.isLightGlass(traitCollection))
        texts = UIStackView(arrangedSubviews: [title, artist])
        texts.axis = .vertical
        texts.spacing = 1
        texts.translatesAutoresizingMaskIntoConstraints = false

        playButton.setImage(UIImage(systemName: "play.fill"), for: .normal)
        playButton.tintColor = .label
        playButton.translatesAutoresizingMaskIntoConstraints = false
        playButton.addTarget(self, action: #selector(tapPlay), for: .touchUpInside)

        // AM-DOWN-91：与 Apple Music 一致用 forward.fill（两个实心三角）；原来 forward.end.fill 多一条竖条
        nextButton.setImage(UIImage(systemName: "forward.fill"), for: .normal)
        nextButton.tintColor = .label
        nextButton.translatesAutoresizingMaskIntoConstraints = false
        nextButton.addTarget(self, action: #selector(tapNext), for: .touchUpInside)

        addSubview(cover)
        addSubview(texts)
        addSubview(playButton)
        addSubview(nextButton)
        nextWidth = nextButton.widthAnchor.constraint(equalToConstant: 32)
        NSLayoutConstraint.activate([
            minHeight,
            cover.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            cover.centerYAnchor.constraint(equalTo: centerYAnchor),
            cover.widthAnchor.constraint(equalToConstant: 34),
            cover.heightAnchor.constraint(equalToConstant: 34),
            texts.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 10),
            texts.centerYAnchor.constraint(equalTo: centerYAnchor),
            texts.trailingAnchor.constraint(equalTo: playButton.leadingAnchor, constant: -8),
            playButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            playButton.widthAnchor.constraint(equalToConstant: 32),
            playButton.heightAnchor.constraint(equalToConstant: 32),
            playButton.trailingAnchor.constraint(equalTo: nextButton.leadingAnchor, constant: -6),
            nextButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            nextButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            nextWidth,
            nextButton.heightAnchor.constraint(equalToConstant: 32),
        ])

        // 底栏收起（accessory 被并进收起后的药丸）时，下一首要收掉
        if #available(iOS 26.0, *) {
            registerForTraitChanges([UITraitTabAccessoryEnvironment.self]) { (self: V1MiniPlayer, _) in
                self.applyAccessoryEnvironment(self.traitCollection.tabAccessoryEnvironment)
            }
            applyAccessoryEnvironment(traitCollection.tabAccessoryEnvironment)
        }

        // 点条身 = 打开播放页。之前 tapBar 没有挂到任何手势上，
        //   accessory 那条（可见的）点了没反应；容器又因为 alpha=0 不参与 hitTest。
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapBar))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        addGestureRecognizer(tap)

        // 迷你条只负责画内容；触摸和按下反馈挂在外层容器上（长按不做）
    }

    /// 系统在 bottomAccessory 上打的 trait：inline = 已并进收起后的底栏
    @available(iOS 26.0, *)
    private func applyAccessoryEnvironment(_ env: UITabAccessory.Environment) {
        setCollapsed(env == .inline)
    }

    /// AM-DOWN-90：浅色/深色切换时重新给歌手名上色（玻璃跟着外观变，文字必须跟着变）
    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle { applyTextTone() }
    }
    func applyTextTone() {
        artist.textColor = V1Tone.artist(lightBackground: V1Tone.isLightGlass(traitCollection))
    }

    private var collapsed = false
    private func setCollapsed(_ c: Bool) {
        if collapsed == c { return }
        collapsed = c
        nextWidth.constant = c ? 0 : 32
        nextButton.isUserInteractionEnabled = !c
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.nextButton.alpha = c ? 0 : 1
            self.layoutIfNeeded()
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        startPressGrow()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        endPressGrow()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        endPressGrow()
    }

    /// 只有「自绘容器里那条」才有 boxRestRect（宿主给的真实条矩形）。
    /// 系统 accessory 里的这条没有宿主矩形，默认值是 .zero ——
    /// 以前松手会把 accessory 的宿主 frame 拍成 0×0，整条从此再也显示不出来。
    private var hasSizedHost: Bool {
        let r = boxRestRect()
        return r.width > 1 && r.height > 1
    }

    private func startPressGrow() {
        guard !pressing else { return }
        pressing = true
        onPressChange?(true)
        if hasSizedHost, let box = superview {
            let grow = box.frame.insetBy(dx: -box.frame.width * 0.025, dy: -box.frame.height * 0.025)
            UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction, .curveEaseOut]) {
                box.frame = grow
                self.applyInnerSizes()
            }
        } else {
            // accessory 模式：只缩放自己，绝不碰系统托管的宿主视图
            UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction, .curveEaseOut]) {
                self.transform = CGAffineTransform(scaleX: 1.02, y: 1.02)
            }
        }
    }

    private func endPressGrow() {
        guard pressing else { return }
        pressing = false
        if hasSizedHost, let box = superview {
            UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.72,
                           initialSpringVelocity: 0.5, options: [.allowUserInteraction]) {
                box.frame = self.boxRestRect()
                self.applyInnerSizes()
            } completion: { [weak self] _ in self?.onPressChange?(false) }
        } else {
            UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.72,
                           initialSpringVelocity: 0.5, options: [.allowUserInteraction]) {
                self.transform = .identity
            } completion: { [weak self] _ in self?.onPressChange?(false) }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let r = bounds.height / 2
        if abs(layer.cornerRadius - r) > 0.5 { layer.cornerRadius = r }
    }

    required init?(coder: NSCoder) { fatalError() }

    var coverFrameInWindow: CGRect { cover.convert(cover.bounds, to: nil) }
    /// 形变期间把迷你条里那张封面单独藏起来（整条可能还有别的元素要留）
    func setCoverVisible(_ visible: Bool) { cover.alpha = visible ? 1 : 0 }
    var barFrameInWindow: CGRect { convert(bounds, to: nil) }

    /// 转场用：整条的快照。面板长大时它会跟着一起拉伸 —— 这就是「mini 被拉成播放页」
    func snapshotForMorph() -> UIView? {
        guard bounds.width > 1 else { return nil }
        guard let v = snapshotView(afterScreenUpdates: false) else { return nil }
        v.frame = CGRect(origin: .zero, size: bounds.size)
        return v
    }
    var coverImageForTransition: UIImage? { cover.image }
    var coverBounds: CGRect { cover.bounds }
    /// C3：封面视图本身（只读）。校验器要读 image / alpha / contentMode / contentsScale 等，
    /// 并且必须从「封面视图」而不是「mini」做坐标转换。
    var coverView: UIImageView { cover }

    /// AM-DOWN-42：点击收起末段的「文字落位」时间轴。**只控制 texts 这一个 stack 的
    ///   transform 与 alpha**，不触碰 cover / playButton / nextButton / 父级 alpha / 约束。
    ///   位移律：Δy = −K · h（pt），其中 h 由 mini 自身相对父层的位置反推
    ///   （mini.y = (H − barH)·h，故 h = mini.y / (H − barH)），与渲染器同一来源，不复制曲线表。
    ///   文字 alpha：1 − p/0.03 并夹到 0…1。p=0 时严格回到 .identity 且 alpha=1。
    func applyTextLanding(progress p: CGFloat) {
        guard let texts else { return }
        // AM-DOWN-44：终态硬复位——**不读取 mini frame**，p≤0 一律恢复 transform/alpha。
        //   用于中断收尾（t1FinishTapClose）以及正常收起的末帧；与几何状态解耦。
        if p <= 0 {
            texts.transform = .identity
            texts.alpha = 1
            return
        }
        let alpha = max(0, min(1, 1 - p / 0.03))
        let H = superview?.bounds.height ?? 0
        let denom = H - bounds.height
        let h = (denom > 1) ? max(0, min(1, frame.origin.y / denom)) : 0
        let dy = -Self.textLandingK * h          // pt
        texts.alpha = alpha
        texts.transform = (abs(dy) < 0.05) ? .identity : CGAffineTransform(translationX: 0, y: dy)
    }
    /// AM-DOWN-42：落位位移系数（pt）。−275.2 由 AM-DOWN-41 标定：p≈0.03（文字首次可辨、
    ///   距最终位置下方 52 px）时，额外上移 157 px（≈52.4 pt）使起点落在 T1 最后位置附近。
    private static let textLandingK: CGFloat = 275.2

    func refreshFromNowPlaying() {
        let np = V1NowPlaying.shared
        np.primeCover()
        update(cover: np.cover, title: np.title, artist: np.artist, playing: np.isPlaying)
    }

    func update(cover image: UIImage?, title t: String, artist a: String, playing: Bool) {
        cover.image = image ?? V1Placeholder.cover
        title.text = t.isEmpty ? "未在播放" : t
        artist.text = a
        playButton.setImage(UIImage(systemName: playing ? "pause.fill" : "play.fill"), for: .normal)
    }

    /// 宿主（根控制器）提供的静止矩形
    var boxRestRect: () -> CGRect = { .zero }
    /// 把容器的每一层都改成容器当前尺寸——玻璃不跟着变就是这个原因
    fileprivate func applyInnerSizes() {
        guard let box = superview else { return }
        self.frame = box.bounds
        for v in box.subviews where v !== self { v.frame = box.bounds }
    }

    func handlePressForDebug(_ g: UILongPressGestureRecognizer, forcing state: UIGestureRecognizer.State) {
        // 直接用同一套逻辑，只是状态由参数决定
        guard let box = superview else { return }
        let base = box.frame
        let grow = base.insetBy(dx: -base.width * 0.015, dy: -base.height * 0.015)
        if state == .began {
            onPressChange?(true)
            UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction, .curveEaseOut]) {
                box.frame = grow
                self.frame = box.bounds
            }
        } else {
            UIView.animate(withDuration: 0.26, delay: 0, options: [.allowUserInteraction]) {
                box.frame = base
                self.frame = box.bounds
            } completion: { [weak self] _ in self?.onPressChange?(false) }
        }
    }

    /// 调试：模拟一次按下→抬起，用来验证 accessory 模式不会把宿主 frame 拍成 0
    func debugSimulatePress() {
        startPressGrow()
        endPressGrow()
    }

    @objc private func handlePress(_ g: UILongPressGestureRecognizer) {
        // 不去动 transform（对视图设 frame 会把 transform 重置，形变会被布局抹掉），
        //   直接改容器的 frame ——容器变大了，里面那层玻璃自然跟着大。
        guard let box = superview else { return }
        switch g.state {
        case .began:
            onPressChange?(true)
            // 不用 transform：UIVisualEffectView（玻璃）对祖先的 transform 不跟随，会看着「玻璃不动」。
            //   直接改容器的 frame，并把内部每一层的 frame 一起改成新尺寸。
            let grow = box.frame.insetBy(dx: -box.frame.width * 0.025, dy: -box.frame.height * 0.025)
            UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction, .curveEaseOut]) {
                box.frame = grow
                self.applyInnerSizes()
            }
        case .ended, .cancelled, .failed:
            UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.72,
                           initialSpringVelocity: 0.5, options: [.allowUserInteraction]) {
                box.frame = self.boxRestRect()
                self.applyInnerSizes()
            } completion: { [weak self] _ in
                self?.onPressChange?(false)
            }
        default: break
        }
    }

    @objc private func tapBar() { onTap?() }

    /// 0 = 完整迷你条；1 = 小药丸（下一首键收掉，播放键被挤到右边缘）
    func setLittle(_ t: CGFloat) {
        let u = min(1, max(0, t))
        nextWidth.constant = 32 * (1 - u)
        nextButton.alpha = 1 - u
        nextButton.isUserInteractionEnabled = u < 0.5
    }

    @objc private func tapPlay() { barLog("btn PLAY tapped"); onPlayPause?() }
    @objc private func tapNext() { barLog("btn NEXT tapped"); onNext?() }
}

// ─────────────────────────────────────────────────────────────────────────────
// 诊断 C1（2026-11-25）：验证 G2（accessory 玻璃）的背板是否包含播放页内容，
// 以及一层位于「我们内容层最上方、G2 之下」的不透明层能否切断该响应。
//   -v1-c1keepacc            跳过两处 accessory 隐藏（G2 全程可见，层级不变）
//   -v1-c1stim               播放页展开后 0.5 s 起，黑/白交替 1.0 s × 12 半周期
//   -v1-c1shield=white|black t1Wrapper 最上层插全屏不透明盾
// 三个开关全关时：不创建任何视图、不改任何 setHidden、交接块走原分支。
// 约束：不改 G1/G2 的属性与层级、不 bringSubviewToFront、不动 accessory 生命周期、
//       不改手势判定/阈值/动画、不实施 R1。
// ─────────────────────────────────────────────────────────────────────────────
enum V1C1 {
    private static let args = ProcessInfo.processInfo.arguments
    static let keepAcc = args.contains("-v1-c1keepacc")
    static let stim = args.contains("-v1-c1stim")
    static let shieldName: String? = {
        for a in args where a.hasPrefix("-v1-c1shield=") {
            let v = a.replacingOccurrences(of: "-v1-c1shield=", with: "")
            if v == "white" || v == "black" { return v }
        }
        return nil
    }()
    static var shieldColor: UIColor? {
        switch shieldName {
        case "white": return .white
        case "black": return .black
        default: return nil
        }
    }
    static var active: Bool { keepAcc || stim || shieldColor != nil }
}

final class V1C1Harness {
    static let shared = V1C1Harness()
    private weak var wrapper: UIView?
    private weak var player: UIView?
    private weak var root: UIView?
    private var openAction: (() -> Void)?
    private var closeAction: (() -> Void)?
    private var shieldView: UIView?
    private var stimView: UIView?
    private let plannedCycles = 3
    private let halfCycles = 12
    private var cyclesDone = 0
    private var cycleOpen = false
    private var didOpenThisCycle = false
    private var stimStep = 0
    private var rows: [String] = []
    private var tStart: CFTimeInterval = 0
    /// 周期令牌：每次 startCycle 自增；每个异步看门狗在排期时捕获当时的值，
    /// 触发时必须「仍是同一周期」才允许 abort，旧周期的看门狗不能杀掉新周期。
    private var epoch = 0

    private func log(_ msg: String) {
        NSLog("[C1] " + msg)
        if tStart > 0 {
            rows.append(String(format: "{\"t\":%.3f,\"s\":\"%@\"}", CACurrentMediaTime() - tStart, msg.replacingOccurrences(of: "\"", with: "'")))
        }
    }

    /// 由控制器在初始化末尾调用；三个开关全关时立即返回
    func install(root: UIView, wrapper: UIView, player: UIView,
                 open: @escaping () -> Void, close: @escaping () -> Void) {
        guard V1C1.active else { return }
        self.root = root; self.wrapper = wrapper; self.player = player
        self.openAction = open; self.closeAction = close
        if let c = V1C1.shieldColor {
            let v = UIView(frame: wrapper.bounds)
            v.backgroundColor = c
            v.isUserInteractionEnabled = false
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            wrapper.addSubview(v)
            shieldView = v
        }
        if V1C1.stim {
            let v = UIView(frame: .zero)
            v.backgroundColor = .black
            v.isUserInteractionEnabled = false
            player.addSubview(v)
            stimView = v
        }
        tStart = CACurrentMediaTime()
        log("install keepAcc=\(V1C1.keepAcc ? 1 : 0) stim=\(V1C1.stim ? 1 : 0) shield=\(V1C1.shieldName ?? "none") cycles=\(plannedCycles)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.startCycle() }
    }

    private func startCycle() {
        guard V1C1.active, cyclesDone < plannedCycles, !cycleOpen else { return }
        cycleOpen = true; didOpenThisCycle = false; stimStep = 0
        epoch += 1
        let e = epoch
        log("cycle \(cyclesDone + 1)/\(plannedCycles) open")
        openAction?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
            if self.cycleOpen && self.epoch == e && !self.didOpenThisCycle { self.abort("openTimeout") }
        }
    }

    /// 只在 finalizeTransition(at:1.0) 的「完全展开」分支调用
    func pageDidOpen() {
        guard V1C1.active, cycleOpen else { return }
        didOpenThisCycle = true
        let winRect = CGRect(x: 10, y: 773, width: 400, height: 48)
        if let st = stimView, let p = player, let r = root {
            st.frame = p.convert(winRect, from: r)
            let back = p.convert(st.frame, to: r)
            let cover = abs(back.minX - winRect.minX) <= 1 && abs(back.minY - winRect.minY) <= 1
                     && abs(back.width - winRect.width) <= 1 && abs(back.height - winRect.height) <= 1
            log(String(format: "stimRect win=(%.1f,%.1f,%.1f,%.1f) inPlayer=(%.1f,%.1f,%.1f,%.1f) back=(%.1f,%.1f,%.1f,%.1f) cover=%@ parent=%@ shieldParent=%@",
                       winRect.minX, winRect.minY, winRect.width, winRect.height,
                       st.frame.minX, st.frame.minY, st.frame.width, st.frame.height,
                       back.minX, back.minY, back.width, back.height,
                       cover ? "OK" : "BAD",
                       (st.superview === p) ? "player" : "other",
                       (shieldView?.superview === wrapper) ? "wrapper" : "other"))
            if !cover { abort("stimRectBad"); return }
        }
        if V1C1.stim {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.beginStim() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.closeCycle() }
        }
    }

    private func beginStim() {
        guard V1C1.active, cycleOpen else { return }
        let e = epoch
        log("stim start")
        stepStim()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) {
            if self.cycleOpen && self.epoch == e && self.stimStep < 4 { self.abort("stimTimeout") }
        }
    }

    private func stepStim() {
        guard cycleOpen, let st = stimView else { return }
        let white = (stimStep % 2) == 1
        st.backgroundColor = white ? .white : .black
        log("stim step=\(stimStep) v=\(white ? "white" : "black")")
        stimStep += 1
        if stimStep >= halfCycles {
            log("stim done")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.closeCycle() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.stepStim() }
        }
    }

    private func closeCycle() {
        guard cycleOpen else { return }
        let e = epoch
        log("close")
        closeAction?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
            if self.cycleOpen && self.epoch == e { self.abort("closeTimeout") }
        }
    }

    /// 只在 t1FinishTapClose 末尾调用（收起完成的唯一入口）
    func pageDidClose() {
        guard V1C1.active, cycleOpen else { return }
        cycleOpen = false; didOpenThisCycle = false
        cyclesDone += 1
        log("cycle \(cyclesDone)/\(plannedCycles) closed")
        if cyclesDone < plannedCycles {
            // 3.0 s：保证上一轮 finish+1.0…2.0 s 采样窗完全处于静止状态，
            // 不会被下一次展开污染（原 0.8 s 时下一轮展开会落进采样窗内）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.startCycle() }
        } else {
            finish("ok")
        }
    }

    private func abort(_ why: String) {
        log("abort \(why)")
        cycleOpen = false
        finish(why)
    }

    private func finish(_ status: String) {
        guard V1C1.active else { return }
        let name = "v1c1-\(status)-\(Int(Date().timeIntervalSince1970)).jsonl"
        var out = "{\"k\":\"hdr\",\"status\":\"\(status)\",\"keepAcc\":\(V1C1.keepAcc ? 1 : 0),\"stim\":\(V1C1.stim ? 1 : 0),\"shield\":\"\(V1C1.shieldName ?? "none")\",\"cycles\":\(cyclesDone)}\n"
        out += rows.joined(separator: "\n") + "\n"
        let payload = out.data(using: .utf8)
        DispatchQueue.main.async {
            guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                  let d = payload else { return }
            try? d.write(to: dir.appendingPathComponent(name))
            NSLog("[C1] summary written " + name)
        }
    }
}

/// 隐藏音源运行时页的导航代理：只打日志、确认加载完成，不碰主界面
final class V1LxNavDelegate: NSObject, WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        NSLog("[LX] 运行时页面加载完成 \(webView.url?.absoluteString ?? "-")")
        Bridge.shared.webView(webView, didFinish: navigation)
        // 探针：脚本是异步加载的，隔一段时间连问几次，直到 __sourceUrl 就绪
        Self.probe(webView, attempt: 1)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        NSLog("[LX] ❌ 运行时页面加载失败 \(error.localizedDescription)")
    }
}

extension V1LxNavDelegate {
    /// 连问 5 次（1s 间隔）确认音源脚本注册结果
    static func probe(_ webView: WKWebView, attempt: Int) {
        let js = "JSON.stringify({ready: typeof window.__sourceUrl === 'function', "
               + "srcs: (window.__lxSbx||[]).length, errs: (window.__lxSourceErrors||[]).slice(0,3)})"
        webView.evaluateJavaScript(js) { r, e in
            let s = String(describing: r)
            if s.contains("\"ready\":true") {
                NSLog("[LX] ✅ 音源运行时就绪 \(s)")
                // 用户导入的音源是脚本就绪后再异步加载的，隔 4 秒再看一次
                DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                    let js2 = "JSON.stringify({pub: (window.__lxSbx||[]).map(function(x){return x.name}), "
                            + "errs: (window.__lxSourceErrors||[]).slice(0,4)})"
                    webView.evaluateJavaScript(js2) { r2, _ in
                        NSLog("[LX] 导入音源状态 \(String(describing: r2))")
                    }
                }
                return
            }
            NSLog("[LX] 探针#\(attempt) \(s) \(e?.localizedDescription ?? "")")
            guard attempt < 5 else {
                NSLog("[LX] ❌ 音源运行时未就绪（继续按无自定义音源走原生 SDK）")
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                probe(webView, attempt: attempt + 1)
            }
        }
    }
}

/// 隐藏页不需要任何 UI 面板（alert/confirm 直接当取消处理，不让弹窗打断播放）
final class V1LxUIDelegate: NSObject, WKUIDelegate {
    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        NSLog("[LX] 脚本弹窗（已忽略）\(message.prefix(80))")
        completionHandler()
    }
}

/// 系统 bottomAccessory 的宿主：创建、注册、显示/隐藏、几何采集。
/// 诊断开关：强制几何采集失败，用来验证 fallback 分支。
/// 未传 -v1-c3forcefallback 时恒为 false，生产行为完全不变。
private let V1ForceFallbackDiag = ProcessInfo.processInfo.arguments.contains("-v1-c3forcefallback")

/// 只负责这一件事，不碰形变动画。
final class PlayerAccessoryHost: NSObject {
    /// 系统给的宿主视图（accessory 的 contentView）
    private(set) var hostView: UIView?
    private(set) var glass: UIVisualEffectView?
    /// 挂在 accessory 里的迷你条
    let mini = V1MiniPlayer()

    /// 根视图坐标下最后一次采集到的几何（隐藏之后仍可安全使用）
    private(set) var barRect: CGRect?
    private(set) var coverRect: CGRect?
    /// 采集时刻：用来区分「当前有效」和「历史值」
    private(set) var geometryCapturedAt: CFTimeInterval?

    /// 几何是否还是新鲜的（超过 2 秒算历史值；采集失败时不会刷新）
    var geometryIsFresh: Bool {
        guard let t = geometryCapturedAt else { return false }
        return CACurrentMediaTime() - t < 2.0
    }

    var onTap: (() -> Void)?
    var onPlayPause: (() -> Void)?
    var onNext: (() -> Void)?

    var isInstalled: Bool { hostView != nil }
    var isHidden: Bool { hostView?.isHidden ?? true }

    /// 注册到 tab 控制器。只会注册一次，重复调用直接返回。
    func install(on tab: UITabBarController) {
        guard hostView == nil, #available(iOS 26.0, *) else { return }

        let host = UIView()
        host.backgroundColor = .clear

        let glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        glass.frame = host.bounds
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glass.layer.cornerRadius = 24
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        glass.isUserInteractionEnabled = false
        host.addSubview(glass)

        mini.frame = host.bounds
        mini.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mini.onTap = { [weak self] in self?.onTap?() }
        mini.onPlayPause = { [weak self] in self?.onPlayPause?() }
        mini.onNext = { [weak self] in self?.onNext?() }
        host.addSubview(mini)

        tab.setBottomAccessory(UITabAccessory(contentView: host), animated: false)

        hostView = host
        self.glass = glass

        NotificationCenter.default.addObserver(forName: .v1NowPlayingRestored, object: nil, queue: .main) {
            [weak self] _ in self?.mini.refreshFromNowPlaying()
        }
    }

    /// 隐藏前采集真实几何（隐藏后就拿不到了）。
    /// 采不到（未上屏）时保留上一次的值，`geometryIsFresh` 会变成 false，调用方自己决定要不要用历史值。
    func captureGeometry(in rootView: UIView) {
        guard let host = hostView, host.window != nil else { return }
        let r = rootView.convert(host.bounds, from: host)
        guard r.width > 1, r.height > 1 else { return }
        let c = rootView.convert(mini.coverView.bounds, from: mini.coverView)
        guard c.width > 1, c.height > 1 else { return }
        barRect = r
        coverRect = c
        geometryCapturedAt = CACurrentMediaTime()
    }

    /// 采集本次真实几何（失败返回 nil，不覆盖历史值）
    func snapshot(in rootView: UIView) -> V1GeometrySnapshot? {
        if V1ForceFallbackDiag {
            NSLog("[COVER] FORCED fallback (diagnostic): snapshot() returns nil")
            return nil
        }
        guard let host = hostView, host.window != nil else { return nil }
        let r = rootView.convert(host.bounds, from: host)
        let c = rootView.convert(mini.coverView.bounds, from: mini.coverView)
        guard r.width > 1, r.height > 1, c.width > 1, c.height > 1 else { return nil }
        barRect = r
        coverRect = c
        geometryCapturedAt = CACurrentMediaTime()
        return V1GeometrySnapshot(W: rootView.bounds.width, H: rootView.bounds.height,
                                  bar: r, coverStart: c, isFallback: false)
    }

    /// 采集失败时的退路：历史缓存优先，再不行用传进来的兜底条矩形；一律标记 isFallback。
    /// 注意：缓存值与上面的采集同源（已按封面视图转换），公式分支也必须与封面真实位置同一定义
    ///   （mini 里 cover 的 leading = 12、centerY），否则会退回旧的“条左上角”错误。
    func fallbackSnapshot(in rootView: UIView, bar fallbackBar: CGRect) -> V1GeometrySnapshot {
        let W = rootView.bounds.width, H = rootView.bounds.height
        let bar = barRect ?? fallbackBar
        let cover = coverRect ?? CGRect(x: bar.minX + 12, y: bar.midY - 17, width: 34, height: 34)
        NSLog("[M4] geometry fallback used (isFresh=\(geometryIsFresh))")
        return V1GeometrySnapshot(W: W, H: H, bar: bar, coverStart: cover, isFallback: true)
    }

    func setHidden(_ hidden: Bool) { hostView?.isHidden = hidden }
    func refreshContent() { mini.refreshFromNowPlaying() }

    /// 玻璃圆角跟着系统给的高度走
    func updateGlassRadius() {
        guard let h = hostView, h.bounds.height > 1 else { return }
        glass?.layer.cornerRadius = h.bounds.height / 2
    }
}

/// 一次转场用的几何快照（采集时刻的根视图尺寸、条矩形、封面起点）
struct V1GeometrySnapshot {
    var W: CGFloat
    var H: CGFloat
    var bar: CGRect
    var coverStart: CGRect
    /// true = 用的是历史缓存/兜底公式，不是本次采集到的真实几何
    var isFallback: Bool
}

/// CADisplayLink 的弱引用 target，避免 link 强引用控制器。
/// 每次动画都新建一个，并在创建时捕获「本次动画的 generation」：
/// 旧回调即使晚到，带回的也是旧序号，通不过校验，不会碰新动画的状态、也不会触发 finalize。
final class V1WeakLinkTarget: NSObject {
    weak var transition: PlayerTransition?
    /// 启动本次动画时的 generation（由 PlayerTransition 写入，回调原样带回）
    var generation: Int = -1
    @objc func tick(_ link: CADisplayLink) { transition?.tick(link, generation: generation) }
}

/// 转场协调器：状态机 + link 生命周期 + 失败/接管/收尾。
/// 只负责“什么时候把 p 推到哪”，实际画面由宿主闭包应用。
final class PlayerTransition: NSObject {
    enum Phase: String { case idle, opening, open, closing, dragging, settling }
    /// 转场方向：展开走 openP + 展开曲线；收起走 closeQ + V1CloseMath
    enum Direction: String { case open, close }

    private(set) var phase: Phase = .idle
    /// 展开进度：0 = 关闭，1 = 展开（原 progress，语义未变）
    private(set) var openP: CGFloat = 0
    /// 收起进度：0 = 展开，1 = 关闭（只由 V1CloseMath 解释，与展开曲线无关）
    private(set) var closeQ: CGFloat = 0
    /// 当前动画方向；收起结束后保持 .close，直到下一次展开明确切回 .open
    private(set) var direction: Direction = .open
    /// 诊断：给每次转场一个编号，方便对日志
    private(set) var lastLog = ""
    /// 唯一一次性的转场序号：每次启动/停止都自增，旧动画回调据此作废
    private var generation = 0

    // 宿主注入
    var mapProgress: ((CGFloat, CGFloat, CGFloat) -> CGFloat)?   // (linearT, from, to) -> p
    var apply: ((CGFloat) -> Void)?
    /// 收起专用渲染（q ∈ [0,1]），与展开的 apply 完全分开
    var applyClose: ((CGFloat) -> Void)?
    var prepareOpen: (() -> Void)?
    var finalize: ((CGFloat) -> Void)?
    var onPhaseChange: ((Phase) -> Void)?

    private var proxy: V1WeakLinkTarget?
    private var link: CADisplayLink?
    /// 本次动画的端点值（展开方向 = p，收起方向 = q）
    private var animFrom: CGFloat = 0
    private var animTo: CGFloat = 0
    private var startTime: CFTimeInterval = 0
    private var duration: TimeInterval = 0.55
    private var dragStartP: CGFloat = 0

    var isBusy: Bool { phase == .opening || phase == .closing || phase == .settling || phase == .dragging }
    var isOpen: Bool { phase == .open }

    /// 诊断：一行状态，写日志用（只读）
    var statsLine: String {
        String(format: "dir=%@ phase=%@ openP=%.3f closeQ=%.3f gen=%d",
               direction.rawValue, phase.rawValue, openP, closeQ, generation)
    }

    /// 当前转场序号（只读）。给延迟兜底任务做身份校验用：
    /// 旧任务只能对比、不能改写，也不会伪造成「新动画的身份」。
    var currentGeneration: Int { generation }

    /// 某个延迟任务捕获的序号是否仍然是当前这一次转场
    func isCurrent(generation g: Int) -> Bool { g == generation }

    private func setPhase(_ p: Phase) {
        guard phase != p else { return }
        phase = p
        onPhaseChange?(p)
    }

    // MARK: 展开 / 收起 / 拖拽

    func beginOpen(duration: TimeInterval) {
        guard phase == .idle || phase == .open else { return }   // 进行中不重复启动
        if phase == .open { return }
        prepareOpen?()
        openP = 0
        closeQ = 0
        dragStartP = 0
        startAnimation(from: 0, to: 1, duration: duration, phase: .opening, direction: .open)
    }

    /// 按钮收起：独立 q 体系，q 从 0 走到 1。
    /// 不调 prepareOpen、不读展开反解曲线，空间曲线全部由 V1CloseMath 负责。
    func beginClose(duration: TimeInterval) {
        guard phase == .open else { return }
        closeQ = 0
        startAnimation(from: 0, to: 1, duration: duration, phase: .closing, direction: .close)
    }

    /// 手指接管：停掉正在跑的动画，保留当前进度当起点。
    /// C2 隔离：收起走 q 体系，旧手势只懂 p 体系，收起期间暂不允许接管（完整接入留 C5）
    func beginDrag() {
        guard direction == .open else { return }
        stopAnimation()
        if phase == .idle { return }
        dragStartP = openP
        setPhase(.dragging)
    }

    /// 手势期间：由手指唯一控制 p（从接管那一刻的进度开始算）
    func updateDrag(translationY ty: CGFloat, height H: CGFloat) {
        guard phase == .dragging else { return }
        let p = dragStartP - max(0, ty) / max(1, H)
        openP = max(0, min(1, p))
        apply?(openP)
    }

    /// 松手：按距离/速度决定落在 0 还是 1（旧手势路径，仍是 p 体系，C5 再换成 q）
    func endDrag(translationY ty: CGFloat, velocityY vy: CGFloat, height H: CGFloat, closedThreshold: CGFloat = 0.2) {
        guard phase == .dragging else { return }
        let dragged = min(1, max(0, ty) / max(1, H))
        if dragged > closedThreshold || vy > 1200 {
            let remain = max(0.12, 0.55 * openP)
            startAnimation(from: openP, to: 0, duration: remain, phase: .closing, direction: .open)
        } else {
            let remain = max(0.12, 0.55 * (1 - openP))
            startAnimation(from: openP, to: 1, duration: remain, phase: .settling, direction: .open)
            settlingToOpen = true
        }
    }

    private var settlingToOpen = false

    // MARK: 驱动

    private func startAnimation(from: CGFloat, to: CGFloat, duration: TimeInterval,
                                phase newPhase: Phase, direction newDirection: Direction) {
        stopAnimation()                     // 先停旧 link（generation 自增一次）
        direction = newDirection
        animFrom = from
        animTo = to
        if newDirection == .open { openP = from }   // 收起方向不碰 openP
        generation += 1
        let gen = generation
        self.duration = max(0.01, duration)
        startTime = CACurrentMediaTime()
        settlingToOpen = (newDirection == .open && to >= 0.999)
        setPhase(newPhase)

        let proxy = V1WeakLinkTarget()
        proxy.transition = self
        proxy.generation = gen             // 本次动画的序号，回调必须原样带回
        self.proxy = proxy
        let link = CADisplayLink(target: proxy, selector: #selector(V1WeakLinkTarget.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopAnimation() {
        link?.invalidate()
        link = nil
        proxy = nil
        generation += 1          // 让任何在途回调作废
    }

    /// 每帧：先验身份（generation + link 都必须是本次动画的），旧回调只能退出
    func tick(_ link: CADisplayLink, generation gen: Int) {
        guard gen == generation, link === self.link else { return }
        let raw = CGFloat(min(1, max(0, (CACurrentMediaTime() - startTime) / duration)))
        switch direction {
        case .close:
            closeQ = raw                       // 线性时间；空间曲线由 V1CloseMath 解释
            applyClose?(raw)
        case .open:
            let p = mapProgress?(raw, animFrom, animTo) ?? (animFrom + (animTo - animFrom) * raw)
            openP = p
            apply?(p)
        }
        if raw >= 1 {
            finish(generation: gen)
        }
    }

    private func finish(generation gen: Int) {
        guard gen == generation else { return }      // 旧动画的 finish 一律不执行
        stopAnimation()
        switch direction {
        case .close:
            closeQ = 1
            applyClose?(1)                           // 显式收尾，q=1 精确落到 bar rect
            openP = 0                                // 关闭终态：展开进度归 0
            setPhase(.idle)
            finalize?(0)                             // 仍走原来的 finalizeTransition(at: 0)
        case .open:
            openP = animTo
            apply?(animTo)
            if animTo >= 0.999 { setPhase(.open) } else { setPhase(.idle) }
            finalize?(animTo)
        }
    }

    /// 控制器销毁 / 页面离场时兜底
    func cancel() {
        stopAnimation()
        setPhase(.idle)
    }
}

// MARK: - C1：收起动画纯计算层（不接 UI、不启动 link）

/// 一次收起用到的几何输入（全部在根视图坐标）
struct V1CloseGeometry {
    var W: CGFloat
    var H: CGFloat
    var bar: CGRect
    var coverStart: CGRect
    var screenScale: CGFloat
    /// 展开态页面封面的实际缩放（暂停 0.73 / 播放 1）—— 收起要从这个尺寸起步，否则首帧会跳
    var coverOpenScale: CGFloat = 1
}

/// q 对应的收起状态（纯数据）
struct V1CloseState {
    var q: CGFloat
    var panelFrame: CGRect
    var panelRadius: CGFloat
    var contentAlpha: CGFloat
    var contentOffsetY: CGFloat
    var coverFrame: CGRect
    var coverRadius: CGFloat
    var barContentAlpha: CGFloat
    var glassAlpha: CGFloat
}

/// 收起动画的全部纯计算（无 UI、无状态、无时间依赖）
enum V1CloseMath {
    /// 矩形合法性：四条边与宽高都必须是有限值且宽高 > 0
    static func isValid(_ r: CGRect) -> Bool {
        r.origin.x.isFinite && r.origin.y.isFinite && r.width.isFinite && r.height.isFinite
            && r.width > 0 && r.height > 0
            && r.maxX.isFinite && r.maxY.isFinite
    }

    /// bar 的退化策略：非法 → 贴底的 48pt 条（W/H 也非法时退化为 .zero）
    static func safeBar(_ bar: CGRect, W: CGFloat, H: CGFloat) -> CGRect {
        if isValid(bar) { return bar }
        guard W > 0, H > 0 else { return .zero }
        let h = min(48, H)
        return CGRect(x: 0, y: H - h, width: W, height: h)
    }

    /// coverStart 的退化策略：非法 → 用播放页封面位置（保证有限、不跳位）
    static func safeCoverStart(_ cover: CGRect, W: CGFloat, H: CGFloat) -> CGRect {
        if isValid(cover) { return cover }
        guard W > 0, H > 0 else { return .zero }
        // 对齐 AM：页面封面 = W-64（见 V1PlayerPage 布局），退化值必须同步
        let cw = (W > H) ? 0.36 * W : (W - 64)
        return CGRect(x: (W - cw) / 2, y: 0.111 * H, width: cw, height: cw)
    }

    /// q 归一化：NaN/Inf 一律安全落地
    static func clampQ(_ q: CGFloat) -> CGFloat {
        if q.isNaN { return 0 }
        if q == .infinity { return 1 }
        if q == -.infinity { return 0 }
        return min(1, max(0, q))
    }

    /// 位移进度 d(q)：0→0.90（q=0.78）→1.00（q=1），分段 C¹ 连续
    static func travel(_ q: CGFloat) -> CGFloat {
        let x = clampQ(q)
        if x <= 0.78 {
            let t = x / 0.78
            let e = 1 - pow(1 - t, 3)          // easeOutCubic
            return 0.90 * e
        }
        let t = (x - 0.78) / 0.22
        let s = t * t * (3 - 2 * t)            // smoothstep
        return 0.90 + 0.10 * s
    }

    /// 自动收起时长：max(0.12, 0.45 × (1-q))
    static func closeDuration(from q: CGFloat) -> TimeInterval {
        let x = clampQ(q)
        return max(0.12, 0.45 * (1 - x))
    }

    /// 回弹时长：max(0.12, 0.35 × q)
    static func bounceDuration(from q: CGFloat) -> TimeInterval {
        let x = clampQ(q)
        return max(0.12, 0.35 * x)
    }

    /// 圆角：q/0.70 之前从 28（或更小）过渡到胶囊，之后锁定
    static func radius(q: CGFloat, panel: CGRect) -> CGFloat {
        // 零尺寸/非法尺寸：直接 0，保证 radius ≤ min(w,h)/2 且有限
        guard panel.width.isFinite, panel.height.isFinite, panel.width > 0, panel.height > 0 else { return 0 }
        let barH = max(0.001, panel.height)
        let k = min(1, max(0, clampQ(q) / 0.70))
        let capsule = barH / 2
        let start = min(28, capsule)
        let r = start + (capsule - start) * k
        // 严格上界：不允许用 0.001 地板把极小矩形的上限抬高
        return min(r, min(panel.width, panel.height) / 2)
    }

    /// 主入口：给定 q 与几何，算出完整的收起状态
    static func state(q: CGFloat, geo: V1CloseGeometry) -> V1CloseState {
        let x = clampQ(q)
        let d = travel(x)
        let W = geo.W.isFinite ? max(0, geo.W) : 0
        let H = geo.H.isFinite ? max(0, geo.H) : 0
        let bar = safeBar(geo.bar, W: W, H: H)
        let left = 0 + (bar.minX - 0) * d
        let right = W + (bar.maxX - W) * d
        let top = 0 + (bar.minY - 0) * d
        let bottom = H + (bar.maxY - H) * d
        var panel = CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
        if x >= 0.9995 { panel = bar }            // q=1 精确落点
        let radius = radius(q: x, panel: panel)

        // 内容区：q 0.05→0.70 下移并淡出
        let contentK = min(1, max(0, (x - 0.05) / 0.65))
        let contentAlpha = 1 - contentK
        let contentOffsetY = (H * 0.55) * contentK

        // 封面：q 0→0.78 到终点，之后冻结在终点
        let cK = min(1, max(0, x / 0.78))
        let ce = 1 - pow(1 - cK, 3)
        let pcw: CGFloat = (W > H) ? 0.36 * W : (W - 64)     // 对齐 AM：封面 W-64
        let pcwScaled = pcw * geo.coverOpenScale              // 暂停态起始尺寸更小
        let pageCover = CGRect(x: (W - pcwScaled) / 2, y: 0.111 * H + (pcw - pcwScaled) / 2,
                              width: pcwScaled, height: pcwScaled)
        let s = safeCoverStart(geo.coverStart, W: W, H: H)
        let coverFrame = CGRect(
            x: pageCover.minX + (s.minX - pageCover.minX) * ce,
            y: pageCover.minY + (s.minY - pageCover.minY) * ce,
            width: pageCover.width + (s.width - pageCover.width) * ce,
            height: pageCover.height + (s.height - pageCover.height) * ce)
        let coverRadius = 7 + (10 - 7) * (1 - ce)

        // 条内文字：q 0.82→0.97 淡入
        let barK = min(1, max(0, (x - 0.82) / 0.15))

        // 玻璃：C1 阶段不实现真实玻璃交接，先给常量占位，C4 再接 accessory 对齐
        // （原写法 `1 - glassK * 0` 恒等于 1，glassK 是死变量）
        let glassAlpha: CGFloat = 1

        return V1CloseState(q: x, panelFrame: panel, panelRadius: radius,
                            contentAlpha: contentAlpha, contentOffsetY: contentOffsetY,
                            coverFrame: coverFrame, coverRadius: coverRadius,
                            barContentAlpha: barK, glassAlpha: glassAlpha)
    }
}

/// C1 纯计算自检：把方案要求的用例全部跑一遍，输出可读文本
enum V1CloseMathSelfTest {
    static func run() -> String {
        var lines: [String] = []
        let geo = V1CloseGeometry(W: 420, H: 912,
                                  bar: CGRect(x: 21, y: 773, width: 378, height: 48),
                                  coverStart: CGRect(x: 21, y: 773, width: 34, height: 34),
                                  screenScale: 3)
        func f(_ v: CGFloat, _ n: Int = 3) -> String { String(format: "%.\(n)f", Double(v)) }
        func check(_ name: String, _ cond: Bool, _ detail: String) {
            lines.append("\(cond ? "PASS" : "FAIL") | \(name) | \(detail)")
        }

        // q 归一化
        check("q=-1", V1CloseMath.clampQ(-1) == 0, "clamp=\(f(V1CloseMath.clampQ(-1)))")
        check("q=2", V1CloseMath.clampQ(2) == 1, "clamp=\(f(V1CloseMath.clampQ(2)))")
        check("q=NaN", V1CloseMath.clampQ(.nan) == 0, "clamp=\(f(V1CloseMath.clampQ(.nan)))")
        check("q=+Inf", V1CloseMath.clampQ(.infinity) == 1, "clamp=\(f(V1CloseMath.clampQ(.infinity)))")
        check("q=-Inf", V1CloseMath.clampQ(-.infinity) == 0, "clamp=\(f(V1CloseMath.clampQ(-.infinity)))")

        // 位移曲线
        check("d(0)=0", abs(V1CloseMath.travel(0)) < 1e-6, "d=\(f(V1CloseMath.travel(0)))")
        let d078 = V1CloseMath.travel(0.78)
        check("d(0.78)=0.90", abs(d078 - 0.90) < 1e-4, "d=\(f(d078, 4))")
        check("d(1)=1", abs(V1CloseMath.travel(1) - 1) < 1e-6, "d=\(f(V1CloseMath.travel(1), 4))")
        let eps: CGFloat = 0.0005
        let dL = V1CloseMath.travel(0.78 - eps), dR = V1CloseMath.travel(0.78 + eps)
        check("q=0.78 连续", abs(dL - dR) < 2e-3, "左=\(f(dL, 4)) 右=\(f(dR, 4))")

        // 面板几何
        let s0 = V1CloseMath.state(q: 0, geo: geo)
        let s1 = V1CloseMath.state(q: 1, geo: geo)
        let s2 = V1CloseMath.state(q: 0.2, geo: geo)
        check("q=0 面板=全屏", abs(s0.panelFrame.minX) < 0.01 && abs(s0.panelFrame.minY) < 0.01
              && abs(s0.panelFrame.width - 420) < 0.01 && abs(s0.panelFrame.height - 912) < 0.01,
              "rect=\(s0.panelFrame)")
        check("q=1 面板=bar", abs(s1.panelFrame.minX - geo.bar.minX) < 0.01
              && abs(s1.panelFrame.minY - geo.bar.minY) < 0.01
              && abs(s1.panelFrame.width - geo.bar.width) < 0.01
              && abs(s1.panelFrame.height - geo.bar.height) < 0.01, "rect=\(s1.panelFrame)")
        check("q=0.2 中间值", s2.panelFrame.height < 912 && s2.panelFrame.height > 48,
              "h=\(f(s2.panelFrame.height, 1)) d=\(f(V1CloseMath.travel(0.2), 3))")


        // 封面
        check("封面 q=0 在页面位置", abs(s0.coverFrame.minX - 0.08 * 420) < 0.01, "x=\(f(s0.coverFrame.minX))")
        check("封面 q=0.78 到终点", abs(V1CloseMath.state(q: 0.78, geo: geo).coverFrame.minX - geo.coverStart.minX) < 0.5,
              "x=\(f(V1CloseMath.state(q: 0.78, geo: geo).coverFrame.minX)) 目标=\(f(geo.coverStart.minX))")
        check("封面 q=1 冻结", abs(V1CloseMath.state(q: 1, geo: geo).coverFrame.minY - geo.coverStart.minY) < 0.01,
              "y=\(f(V1CloseMath.state(q: 1, geo: geo).coverFrame.minY))")

        // 接管连续性：q 相同 → 状态相同
        let a = V1CloseMath.state(q: 0.42, geo: geo)
        let b = V1CloseMath.state(q: 0.42, geo: geo)
        check("接管连续（同 q 同状态）", a.panelFrame == b.panelFrame && abs(a.coverFrame.minX - b.coverFrame.minX) < 1e-6,
              "panel差=0 cover差=0")

        // 时长
        let cd = V1CloseMath.closeDuration(from: 0.3)
        let bd = V1CloseMath.bounceDuration(from: 0.5)
        check("自动收起时长", abs(cd - 0.45 * 0.7) < 1e-6, "0.3→\(f(CGFloat(cd), 3))s")
        check("自动收起时长下限", abs(V1CloseMath.closeDuration(from: 0.99) - 0.12) < 1e-6, "\(f(CGFloat(V1CloseMath.closeDuration(from: 0.99)), 3))s")
        check("回弹时长", abs(bd - 0.35 * 0.5) < 1e-6, "0.5→\(f(CGFloat(bd), 3))s")
        check("回弹时长下限", abs(V1CloseMath.bounceDuration(from: 0.1) - 0.12) < 1e-6, "\(f(CGFloat(V1CloseMath.bounceDuration(from: 0.1)), 3))s")

        // H=0 / 除零
        let zero = V1CloseGeometry(W: 0, H: 0, bar: .zero, coverStart: .zero, screenScale: 3)
        let sz = V1CloseMath.state(q: 0.5, geo: zero)
        check("H=0 不崩", sz.panelFrame.width.isFinite && sz.panelFrame.height.isFinite,
              "rect=\(sz.panelFrame)")
        let nanGeo = V1CloseGeometry(W: .nan, H: .nan, bar: .zero, coverStart: .zero, screenScale: 3)
        let sn = V1CloseMath.state(q: 0.5, geo: nanGeo)
        check("W/H=NaN 安全", sn.panelFrame.width.isFinite, "w=\(f(sn.panelFrame.width))")

        // 一阶导数连续性：h=1e-5、容差 1e-4（左/右前向差分，另附中心差分辅助）
        let dh: CGFloat = 1e-5
        let y078 = V1CloseMath.travel(0.78)
        let dLd = (y078 - V1CloseMath.travel(0.78 - dh)) / dh          // 左导数
        let dRd = (V1CloseMath.travel(0.78 + dh) - y078) / dh          // 右导数
        let dCd = (V1CloseMath.travel(0.78 + dh) - V1CloseMath.travel(0.78 - dh)) / (2 * dh) // 中心（辅助）
        check("0.78 左导≤1e-4", abs(dLd) <= 1e-4, "D-=\(String(format: "%.9f", Double(dLd)))")
        check("0.78 右导≤1e-4", abs(dRd) <= 1e-4, "D+=\(String(format: "%.9f", Double(dRd)))")
        check("0.78 导数差≤1e-4", abs(dLd - dRd) <= 1e-4,
              "D-=\(String(format: "%.9f", Double(dLd))) D+=\(String(format: "%.9f", Double(dRd))) 差=\(String(format: "%.9f", Double(dLd - dRd)))")
        check("0.78 中心差分辅助", abs(dCd) <= 1e-4, "Dc=\(String(format: "%.9f", Double(dCd)))")

        // 零尺寸圆角
        check("零尺寸圆角=0", V1CloseMath.radius(q: 1, panel: .zero) == 0, "r=\(f(V1CloseMath.radius(q: 1, panel: .zero)))")
        check("极窄圆角合法", V1CloseMath.radius(q: 1, panel: CGRect(x: 0, y: 0, width: 3, height: 2)) <= 1.0,
              "r=\(f(V1CloseMath.radius(q: 1, panel: CGRect(x: 0, y: 0, width: 3, height: 2))))")
        check("零宽圆角=0", V1CloseMath.radius(q: 0.5, panel: CGRect(x: 0, y: 0, width: 0, height: 20)) == 0, "r=0")
        check("零高圆角=0", V1CloseMath.radius(q: 0.5, panel: CGRect(x: 0, y: 0, width: 20, height: 0)) == 0, "r=0")
        check("NaN 宽圆角=0", V1CloseMath.radius(q: 0.5, panel: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 20)) == 0, "r=0")

        // 极小尺寸圆角：0 ≤ r ≤ min(w,h)/2，且正常尺寸曲线不变
        let tinyCases: [(CGFloat, CGFloat, CGFloat)] = [
            (0.001, 0.001, 0.0005),   // 期望正好等于上限
            (0.001, 1.0, 0.0005),
            (0.01, 0.02, 0.005),
            (3.0, 2.0, 1.0),
            (378.0, 48.0, 24.0)
        ]
        for (w, h, expectCap) in tinyCases {
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            let r = V1CloseMath.radius(q: 1, panel: rect)
            let cap = min(w, h) / 2
            check("圆角有限 \(w)x\(h)", r.isFinite, "r=\(String(format: "%.6f", Double(r)))")
            check("圆角≥0 \(w)x\(h)", r >= 0, "r=\(String(format: "%.6f", Double(r)))")
            check("圆角≤上限 \(w)x\(h)", r <= cap + 1e-9,
                  "r=\(String(format: "%.6f", Double(r))) 上限=\(String(format: "%.6f", Double(cap)))")
            check("圆角符合预期 \(w)x\(h)", abs(r - expectCap) <= 1e-9,
                  "r=\(String(format: "%.6f", Double(r))) 期望=\(String(format: "%.6f", Double(expectCap)))")
        }
        // 正常尺寸不得因防御被改变：q=0 时圆角仍是 28（min(28, 胶囊)）
        check("正常尺寸 q=0 圆角=24", abs(V1CloseMath.radius(q: 0, panel: CGRect(x: 0, y: 0, width: 378, height: 48)) - 24) <= 1e-9,
              "r=\(String(format: "%.3f", Double(V1CloseMath.radius(q: 0, panel: CGRect(x: 0, y: 0, width: 378, height: 48)))))")
        check("正常尺寸 q=0.35 圆角=24", abs(V1CloseMath.radius(q: 0.35, panel: CGRect(x: 0, y: 0, width: 378, height: 48)) - 24) <= 1e-9,
              "r=\(String(format: "%.3f", Double(V1CloseMath.radius(q: 0.35, panel: CGRect(x: 0, y: 0, width: 378, height: 48)))))")

        // 非法 bar
        let badBar = V1CloseGeometry(W: 420, H: 912,
                                     bar: CGRect(x: CGFloat.nan, y: 0, width: 378, height: 48),
                                     coverStart: CGRect(x: 21, y: 773, width: 34, height: 34), screenScale: 3)
        let sb = V1CloseMath.state(q: 1, geo: badBar)
        check("非法 bar 有限", sb.panelFrame.minX.isFinite && sb.panelFrame.width.isFinite,
              "rect=\(sb.panelFrame)")
        let negBar = V1CloseGeometry(W: 420, H: 912,
                                     bar: CGRect(x: 0, y: 0, width: 0, height: 0),
                                     coverStart: CGRect(x: 21, y: 773, width: 34, height: 34), screenScale: 3)
        let snb = V1CloseMath.state(q: 1, geo: negBar)
        check("零尺寸 bar 有退化值", snb.panelFrame.width > 0 && snb.panelFrame.height > 0,
              "rect=\(snb.panelFrame)")

        // 非法 coverStart
        let badCover = V1CloseGeometry(W: 420, H: 912,
                                       bar: CGRect(x: 21, y: 773, width: 378, height: 48),
                                       coverStart: CGRect(x: CGFloat.infinity, y: 773, width: 34, height: 34), screenScale: 3)
        let sc = V1CloseMath.state(q: 1, geo: badCover)
        check("非法 coverStart 有限", sc.coverFrame.minX.isFinite && sc.coverFrame.width.isFinite,
              "rect=\(sc.coverFrame)")

        // 全量输出有限性（5 个 q × 4 个字段的 CGRect/CGFloat）
        var allFinite = true
        for q in [CGFloat(0), 0.2, 0.5, 0.78, 1] as [CGFloat] {
            let st = V1CloseMath.state(q: q, geo: geo)
            allFinite = allFinite
                && st.panelFrame.minX.isFinite && st.panelFrame.minY.isFinite
                && st.panelFrame.width.isFinite && st.panelFrame.height.isFinite
                && st.coverFrame.minX.isFinite && st.coverFrame.minY.isFinite
                && st.coverFrame.width.isFinite && st.coverFrame.height.isFinite
                && st.panelRadius.isFinite && st.coverRadius.isFinite
                && st.contentAlpha.isFinite && st.contentOffsetY.isFinite && st.barContentAlpha.isFinite
        }
        check("全量输出有限", allFinite, "5 个 q 的 CGRect/CGFloat 全部 isFinite")

        // generation
        let tok = V1TransitionToken()
        let g1 = tok.begin()
        let g2 = tok.begin()
        check("generation 旧回调失效", tok.isStale(g1) && !tok.isStale(g2), "g1=\(g1) g2=\(g2)")

        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - C3：封面所有权交接（校验器只读，不修改任何 UI）

/// 本次收起里，封面由谁持有
enum V1CoverOwner: String {
    case flying      // 飞行封面（morphCover）—— q < 0.92 或接管失败
    case container   // 容器条内封面 —— 接管成功后到 q=1
}

/// 七项前置条件中单项的结果
struct V1CoverCheck {
    var idx: Int
    var name: String
    var ok: Bool
    var detail: String
}

/// C3 封面接管校验器：只读，绝不修改任何视图。
/// 七项判定严格按 V2.2 §1；坐标一律在根视图下比较。
enum V1CoverHandoffValidator {
    /// 容器封面与飞行封面在根视图下的四条边差（用于日志与第 7 项判定）
    static func edgeDeltas(_ a: CGRect, _ b: CGRect) -> (dx: CGFloat, dy: CGFloat) {
        let dx = max(abs(a.minX - b.minX), abs(a.maxX - b.maxX))
        let dy = max(abs(a.minY - b.minY), abs(a.maxY - b.maxY))
        return (dx, dy)
    }

    static func validate(player: V1Player,
                         mini: V1MiniPlayer,
                         containerCover: UIImageView,
                         flyingCover: UIImageView,
                         root: UIView) -> [V1CoverCheck] {
        var out: [V1CoverCheck] = []
        let f = { (v: CGFloat) in String(format: "%.2f", Double(v)) }

        // ① 图像已就绪且是同一个 UIImage 实例
        let ci = containerCover.image
        let fi = flyingCover.image
        let sameInstance = (ci != nil) && (fi != nil) && (ci === fi)
        out.append(V1CoverCheck(idx: 1, name: "image-same-instance", ok: sameInstance,
                                detail: "container=\(ci == nil ? "nil" : "ok") flying=\(fi == nil ? "nil" : "ok") same=\(sameInstance)"))

        // ② 容器与条都可见且不透明
        let visible = !player.isHidden && player.alpha >= 0.999
            && !mini.isHidden && mini.alpha >= 0.999
        out.append(V1CoverCheck(idx: 2, name: "container-visible", ok: visible,
                                detail: "playerHidden=\(player.isHidden ? 1 : 0) playerA=\(f(player.alpha)) miniHidden=\(mini.isHidden ? 1 : 0) miniA=\(f(mini.alpha))"))

        // ③ 无残留形变
        let noTransform = player.transform.isIdentity && mini.transform.isIdentity
        out.append(V1CoverCheck(idx: 3, name: "no-transform", ok: noTransform,
                                detail: "playerIdentity=\(player.transform.isIdentity) miniIdentity=\(mini.transform.isIdentity)"))

        // ④ 容器封面自身可见
        let coverVisible = !containerCover.isHidden && containerCover.alpha >= 0.999
        out.append(V1CoverCheck(idx: 4, name: "cover-visible", ok: coverVisible,
                                detail: "coverHidden=\(containerCover.isHidden ? 1 : 0) coverA=\(f(containerCover.alpha))"))

        // ⑤ 未被裁掉：容器内包含封面；容器自身裁切打开且边界合法
        let inMini = mini.bounds.contains(containerCover.frame)
        let coverInPlayer = player.convert(containerCover.bounds, from: containerCover)
        let inPlayer = player.bounds.contains(coverInPlayer)
        let clipOK = player.clipsToBounds && player.bounds.width > 1 && player.bounds.height > 1
        out.append(V1CoverCheck(idx: 5, name: "not-clipped", ok: inMini && inPlayer && clipOK,
                                detail: "inMini=\(inMini) inPlayer=\(inPlayer) playerClip=\(player.clipsToBounds)"))

        // ⑥ 渲染参数一致
        let modeOK = containerCover.contentMode == .scaleAspectFill
        let clipProp = containerCover.clipsToBounds
        let radiusOK = abs(containerCover.layer.cornerRadius - 7) <= 0.5
        let scaleDelta = abs(containerCover.layer.contentsScale - flyingCover.layer.contentsScale)
        let scaleOK = scaleDelta <= 0.01
        out.append(V1CoverCheck(idx: 6, name: "render-params", ok: modeOK && clipProp && radiusOK && scaleOK,
                                detail: "mode=\(modeOK) clip=\(clipProp) r=\(f(containerCover.layer.cornerRadius)) scaleΔ=\(String(format: "%.3f", Double(scaleDelta)))"))

        // ⑦ 根视图下四边对齐（≤0.5pt）
        let fr = root.convert(flyingCover.bounds, from: flyingCover)
        let cr = root.convert(containerCover.bounds, from: containerCover)
        let d = edgeDeltas(fr, cr)
        let aligned = d.dx <= 0.5 && d.dy <= 0.5
        out.append(V1CoverCheck(idx: 7, name: "root-aligned", ok: aligned,
                                detail: "fly=\(f(fr.minX)),\(f(fr.minY)),\(f(fr.width)),\(f(fr.height)) box=\(f(cr.minX)),\(f(cr.minY)),\(f(cr.width)),\(f(cr.height)) dx=\(f(d.dx)) dy=\(f(d.dy))"))

        return out
    }
}

/// C3 校验器自检：在离屏宿主里造一组「几何完全对齐」的合成视图，
/// 先验证七项全绿，再逐项注入故障验证「只有对应那一项变红」。
/// 不接触真实转场、不上屏，用来证明校验逻辑本身正确（与真机几何问题分开看）。
enum V1CoverHandoffSelfTest {
    static func run() -> String {
        var lines: [String] = []
        func record(_ name: String, _ ok: Bool, _ detail: String = "") {
            lines.append("\(ok ? "PASS" : "FAIL") | \(name)" + (detail.isEmpty ? "" : " | \(detail)"))
        }

        let host = UIView(frame: CGRect(x: -4000, y: -4000, width: 420, height: 912))
        let player = V1Player(frame: CGRect(x: 20, y: 700, width: 380, height: 90))
        let mini = V1MiniPlayer(frame: CGRect(origin: .zero, size: player.bounds.size))
        player.addSubview(mini)
        host.addSubview(player)
        let flying = UIImageView()
        host.addSubview(flying)

        let img = UIGraphicsImageRenderer(size: CGSize(width: 34, height: 34)).image { c in
            UIColor(white: 0.5, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: 34, height: 34))
        }
        let otherImg = UIGraphicsImageRenderer(size: CGSize(width: 34, height: 34)).image { c in
            UIColor(white: 0.2, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: 34, height: 34))
        }

        mini.coverView.image = img
        flying.image = img
        mini.setCoverVisible(true)
        player.alpha = 1; player.isHidden = false
        mini.alpha = 1; mini.isHidden = false
        player.clipsToBounds = true
        flying.contentMode = .scaleAspectFill
        flying.clipsToBounds = true
        flying.layer.cornerRadius = 7

        player.layoutIfNeeded(); mini.layoutIfNeeded()
        let coverRect = host.convert(mini.coverView.bounds, from: mini.coverView)
        flying.frame = coverRect
        let s: CGFloat = host.traitCollection.displayScale >= 0.01
            ? host.traitCollection.displayScale : UIScreen.main.scale
        flying.layer.contentsScale = s
        mini.coverView.layer.contentsScale = s

        func validate() -> [V1CoverCheck] {
            V1CoverHandoffValidator.validate(player: player, mini: mini,
                                             containerCover: mini.coverView,
                                             flyingCover: flying, root: host)
        }

        // 基线：七项应当全绿
        let base = validate()
        for r in base { record("基线 #\(r.idx) \(r.name)", r.ok, r.detail) }
        record("基线 七项全绿", base.allSatisfy { $0.ok }, "ok=\(base.filter { $0.ok }.count)/7")

        // 逐项注入。expected 是"允许变红"的集合：
        //   transform 会改变根视图下的有效矩形，所以 #3 注入时 #5/#7 也会跟着红——这是正确行为。
        func inject(_ idx: Int, _ name: String, expected: Set<Int>? = nil,
                    apply: () -> Void, restore: () -> Void) {
            let want = expected ?? [idx]
            apply()
            let res = validate()
            let red = Set(res.filter { !$0.ok }.map { $0.idx })
            let target = res.first { $0.idx == idx }
            record("注入 #\(idx) \(name)", red == want,
                   "变红=\(red.sorted()) 期望=\(want.sorted()) detail=\(target?.detail ?? "-")")
            restore()
        }

        inject(1, "image 实例不同", apply: { flying.image = otherImg }, restore: { flying.image = img })
        inject(2, "mini.alpha=0.5", apply: { mini.alpha = 0.5 }, restore: { mini.alpha = 1 })
        inject(3, "mini.transform 非 identity", expected: [3, 5, 7],
               apply: { mini.transform = CGAffineTransform(scaleX: 1.1, y: 1.1) },
               restore: { mini.transform = .identity })
        inject(4, "容器封面不可见", apply: { mini.setCoverVisible(false) },
               restore: { mini.setCoverVisible(true) })
        inject(5, "容器不裁切", apply: { player.clipsToBounds = false },
               restore: { player.clipsToBounds = true })
        inject(6, "contentsScale 差 0.5", apply: { flying.layer.contentsScale = s + 0.5 },
               restore: { flying.layer.contentsScale = s })
        inject(7, "根视图四边差 3pt", apply: { flying.frame = coverRect.offsetBy(dx: 3, dy: 0) },
               restore: { flying.frame = coverRect })

        // 收尾：全绿仍然成立
        let after = validate()
        record("恢复后 七项全绿", after.allSatisfy { $0.ok }, "")

        player.removeFromSuperview()
        flying.removeFromSuperview()

        return lines.joined(separator: "\n") + "\n"
    }
}

/// 纯计算用的转场序号（C1 只验证“旧回调失效”的语义，不接 link）
final class V1TransitionToken {
    private(set) var current = 0
    /// 新转场开始：返回新序号
    func begin() -> Int { current += 1; return current }
    /// 旧序号是否已失效
    func isStale(_ token: Int) -> Bool { token != current }
}

/// 某个进度 p 对应的完整形变状态。纯数据，不碰任何 UIView。
struct V1MorphState {
    var p: CGFloat = 0
    var boxFrame: CGRect = .zero
    var boxRadius: CGFloat = 0
    var miniFrame: CGRect = .zero
    var miniAlpha: CGFloat = 1
    var miniOnTop: Bool = false
    var surfaceAlpha: CGFloat = 0
    var dimAlpha: CGFloat = 0
    var glassAlpha: CGFloat = 0
    var glassClearAlpha: CGFloat = 0
    var pageFrame: CGRect = .zero
    var pageAlpha: CGFloat = 0
    var coverFrame: CGRect = .zero
    var coverRadius: CGFloat = 0
    var coverHidden: Bool = true
    var coverOnTop: Bool = false
}

// MARK: - 根容器（库页 + 迷你条）

/// 形变容器。收起时它就是迷你条本身，所以触摸、按下反馈都挂在它身上，
/// 而不是挂在内层那个内容视图上（那样玻璃和内容会是两个元素）。
final class V1Player: UIView {
    var onTouchDown: (() -> Void)?
    var onTouchUp: (() -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        onTouchDown?()
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        onTouchUp?()
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        onTouchUp?()
    }
}

/// P1′：只透传子视图的容器——自己不参与命中，因此不会吞掉下层（标签栏 / 搜索气泡）的触摸。
/// hitTest 必须先取 super 的真实命中结果，只有「命中的是它自己」时才返回 nil。
private final class T1PassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

/// t1Pan 的开闸器：只在「已展开 / 正在展开」时允许手势开始。
/// 刻意不实现 shouldRecognizeSimultaneouslyWith ⇒ 与 delegate == nil 时的默认互斥行为一致，
/// 也不会激活 V1RootController 上那条恒 true 的既有规则（它当前只对 self 生效）。
private final class T1PanGate: NSObject, UIGestureRecognizerDelegate {
    weak var owner: V1RootController?
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let o = owner else { return false }
        return o.t1PhaseAllowsPan
    }
}

/// CADisplayLink 的弱代理：link 强持有 proxy，proxy 只弱持有控制器（断环）。
/// 携带事务序号，旧事务的迟到回调会被拒绝。
private final class T1LinkProxy: NSObject {
    weak var owner: V1RootController?
    var seq: UInt64 = 0
    @objc func tick(_ link: CADisplayLink) {
        guard let owner else { link.invalidate(); return }
        owner.t1StepTapClose(link, seq: seq)
    }
}

final class V1RootController: UITabBarController, UIGestureRecognizerDelegate {

    deinit {
        t1TapLink?.invalidate()
        t1TapWatchdog?.invalidate()
    }


    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    /// 只有播放页完全展开时允许转横屏；主页/列表一律竖屏
    private var playerFullyOpen: Bool {
        guard let c = playerChild, !c.view.isHidden else { return false }
        return morphP >= 0.999
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        playerFullyOpen ? .all : .portrait
    }
    override var shouldAutorotate: Bool { playerFullyOpen }

    private let mini = V1MiniPlayer()
    /// 播放页只造一次：再点迷你条是「接着放」，不能重头搜歌
    private var playerVC: V1PlayerController?
    private var zoomTransition: V1ZoomTransition?
    private let bottomBar = V1BottomBar()
    /// 实验：挂在系统 bottom accessory 上的迷你条
    /// 系统 bottomAccessory 的宿主（创建/显隐/几何采集都归它）
    private let accessory = PlayerAccessoryHost()
    private let qobuzVC = V1QobuzController()
    private var qobuzTabRef: AnyObject?
    /// 主页的导航容器（调试口/深链用）
    private weak var homeNavRef: UINavigationController?

    // MARK: - 洛雪音源运行时（隐藏 WKWebView，2026-12-04）

    /// 原生播放页解析地址走 SourceAPI → window.__sourceUrl，那是网页里的东西
    /// （洛雪音源脚本必须在 WKWebView 沙箱里跑）。原生根控制器不加载网页 UI，
    /// 所以在根视图里挂一个 1pt 的隐藏页，只跑音源运行时：内置音源 + 用户在
    /// 设置里导入的音源。
    private var lxRuntimeWeb: WKWebView?
    private let lxRuntimeNav = V1LxNavDelegate()

    /// 转场协调器：状态机 + CADisplayLink + 收尾，唯一改进度的地方
    private lazy var transition: PlayerTransition = {
        let t = PlayerTransition()
        t.mapProgress = { [weak self] raw, from, to in self?.morphProgress(raw: raw, from: from, to: to) ?? raw }
        t.apply = { [weak self] p in
            guard let self else { return }
            self.applyMorph(p)
            self.updateTransitionText(p)      // AM-DOWN-48：展开 p 0→1、收起 p 1→0，同一条轨迹
        }
        t.applyClose = { [weak self] q in self?.applyCloseFrame(q) }
        t.prepareOpen = { [weak self] in self?.prepareOpenContent() }
        t.finalize = { [weak self] end in self?.finalizeTransition(at: end) }
        t.onPhaseChange = { [weak self] ph in
            self?.morphBusy = (ph != .idle && ph != .open)
            if ph == .open { self?.flushProbe(tag: "open-settled") }
            // 暂停封面缩放：只有完全展开后才由页面自己缩放；形变中交给飞行封面（避免落位跳一帧）
            self?.playerChild?.page.setCoverScaleEnabled(ph == .open, animated: true)
        }
        return t
    }()
    // MARK: - Step0-B 形变探针（只在 -v1-morphprobe 时记录，不改任何动画行为）
    private var probeOn: Bool {
        ProcessInfo.processInfo.arguments.contains("-v1-morphprobe")
    }
    private var probeLines: [String] = []
    private var probeStart: CFTimeInterval = 0

    // MARK: - Step0-C：交接复核探针（只读）
    private func rootRect(_ v: UIView, presentation: Bool) -> CGRect {
        let inSuper: CGRect?
        if presentation {
            if let pl = v.layer.presentation() {
                inSuper = v.layer.superlayer.map { layer in
                    let f = pl.frame
                    return v.superview?.layer.convert(f, from: layer) ?? f
                }
            } else { inSuper = nil }
        } else { inSuper = nil }
        let rect = inSuper ?? v.frame
        let sup = v.superview ?? v
        return view.convert(rect, from: sup)
    }

    private func dumpHandoff(_ tag: String) {
        guard probeOn else { return }
        guard let child = playerChild else { NSLog("[HANDOFF] %@ no-child", tag); return }
        let page = child.page
        let fly = morphCover
        let art = page.probeCoverView
        func desc(_ v: UIView, _ p: UIImageView?) -> String {
            let m = rootRect(v, presentation: false)
            let pr = rootRect(v, presentation: true)
            let b = v.bounds
            let t = v.transform
            let a = v.layer.anchorPoint
            var extra = ""
            if let iv = p, let img = iv.image {
                extra = String(format: " img=%.0fx%.0f", img.size.width, img.size.height)
            }
            return String(format: "frame=(%.1f,%.1f,%.1f,%.1f) pres=(%.1f,%.1f,%.1f,%.1f) bounds=(%.1f,%.1f) t=(%.2f,%.2f) anc=(%.2f,%.2f) r=%.1f hidden=%d a=%.2f%@",
                          m.minX, m.minY, m.width, m.height,
                          pr.minX, pr.minY, pr.width, pr.height,
                          b.width, b.height, t.a, t.d, a.x, a.y,
                          v.layer.cornerRadius, v.isHidden ? 1 : 0, v.alpha, extra)
        }
        let title = page.probeTitleLabel, artist = page.probeArtistLabel, play = page.probePlayButton
        let bg = page.probeBGView
        NSLog("[HANDOFF] %@ p=%.4f phase=%@", tag, morphP, transition.phase.rawValue)
        NSLog("[HANDOFF] %@ FLY  %@", tag, desc(fly, fly))
        NSLog("[HANDOFF] %@ ART  %@", tag, desc(art, art))
        NSLog("[HANDOFF] %@ pageAlpha=%.2f bgHidden=%d bgView=%@ surf(hid=%d a=%.2f) dim(a=%.2f) player(alpha=%.2f hid=%d)",
              tag, child.view.alpha, page.probeBackgroundHidden ? 1 : 0, desc(bg, bg),
              morphSurface.isHidden ? 1 : 0, morphSurface.alpha, morphDim.alpha,
              player.alpha, player.isHidden ? 1 : 0)
        NSLog("[HANDOFF] %@ TEXT title=%@ a=%.2f | artist=%@ a=%.2f | play=%@ a=%.2f",
              tag,
              String(format: "(%.1f,%.1f,%.1f,%.1f)", rootRect(title, presentation: false).minX,
                     rootRect(title, presentation: false).minY,
                     rootRect(title, presentation: false).width,
                     rootRect(title, presentation: false).height), title.alpha,
              String(format: "(%.1f,%.1f,%.1f,%.1f)", rootRect(artist, presentation: false).minX,
                     rootRect(artist, presentation: false).minY,
                     rootRect(artist, presentation: false).width,
                     rootRect(artist, presentation: false).height), artist.alpha,
              String(format: "(%.1f,%.1f,%.1f,%.1f)", rootRect(play, presentation: false).minX,
                     rootRect(play, presentation: false).minY,
                     rootRect(play, presentation: false).width,
                     rootRect(play, presentation: false).height), play.alpha)
    }

    private func recordProbe(_ p: CGFloat, child: V1PlayerController) {
        guard probeOn else { return }
        if probeStart == 0 { probeStart = CACurrentMediaTime() }
        let t = CACurrentMediaTime() - probeStart
        let page = child.page
        let coverPage = page.probeCoverView
        let art = page.probeCoverFrameInWindow
        let img = coverPage.image
        let imgSize = img?.size ?? .zero
        let mode = coverPage.contentMode.rawValue
        // aspectFill 下图片实际可见内容区域（换算到窗口坐标）
        var visible = art
        if imgSize.width > 0, art.width > 0, art.height > 0, mode == UIView.ContentMode.scaleAspectFill.rawValue {
            let s = max(art.width / imgSize.width, art.height / imgSize.height)
            let w = imgSize.width * s, h = imgSize.height * s
            visible = CGRect(x: art.midX - w / 2, y: art.midY - h / 2, width: w, height: h)
        }
        let line = String(
            format: "[PROBE] t=%.3f p=%.4f | box=(%.1f,%.1f,%.1f,%.1f) r=%.1f alpha=%.2f hid=%d | "
                + "fly=(%.1f,%.1f,%.1f,%.1f) r=%.1f mode=%d hid=%d | "
                + "art=(%.1f,%.1f,%.1f,%.1f) r=%.1f mode=%d hid=%d img=%.0fx%.0f vis=(%.1f,%.1f,%.1f,%.1f) | "
                + "alpha page=%.3f surface=%.3f dim=%.3f glass=%.3f | "
                + "text=(%.1f,%.1f,%.1f,%.1f) a=%.3f | pageView=(%.1f,%.1f,%.1f,%.1f) a=%.3f bgHidden=%d",
            t, Double(p),
            player.frame.minX, player.frame.minY, player.frame.width, player.frame.height,
            Double(player.layer.cornerRadius), Double(player.alpha), player.isHidden ? 1 : 0,
            morphCover.frame.minX, morphCover.frame.minY, morphCover.frame.width, morphCover.frame.height,
            Double(morphCover.layer.cornerRadius), morphCover.contentMode.rawValue,
            morphCover.isHidden ? 1 : 0,
            art.minX, art.minY, art.width, art.height,
            Double(coverPage.layer.cornerRadius), mode,
            coverPage.isHidden ? 1 : 0,
            imgSize.width, imgSize.height,
            visible.minX, visible.minY, visible.width, visible.height,
            Double(child.view.alpha), Double(morphSurface.alpha), Double(morphDim.alpha),
            Double(morphGlass?.alpha ?? -1),
            mini.frame.minX, mini.frame.minY, mini.frame.width, mini.frame.height, Double(mini.alpha),
            child.view.frame.minX, child.view.frame.minY, child.view.frame.width, child.view.frame.height,
            Double(child.view.alpha), page.probeBackgroundHidden ? 1 : 0)
        probeLines.append(line)
        if probeLines.count > 600 { probeLines.removeFirst(probeLines.count - 600) }
    }

    private func flushProbe(tag: String) {
        guard probeOn, !probeLines.isEmpty else { return }
        NSLog("[PROBE] ==== %@ frames=%d ====", tag, probeLines.count)
        for line in probeLines { NSLog("%@", line) }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = dir.appendingPathComponent("morphprobe.log")
        try? probeLines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        NSLog("[PROBE] wrote %@", url.path)
        probeLines.removeAll()
    }

    /// 本次转场使用的几何快照
    private var transitionSnapshot: V1GeometrySnapshot?
    /// 收起时重新采集的几何（不覆盖 opening 快照）
    private var closingSnapshot: V1GeometrySnapshot?
    /// C2：收起动画全程只读的几何（由 closingSnapshot 派生，动画期间冻结）
    private var closingGeometry: V1CloseGeometry?
    // MARK: C3 封面所有权（跨帧状态，closePlayer 起手重置）
    /// 本次收起里封面由谁持有；applyClose 每帧按它写 isHidden
    private var coverOwner: V1CoverOwner = .flying
    /// 已经尝试接管几次（同一转场上限 3）
    private var coverHandoffAttempts = 0
    /// 三次都失败：不再尝试，等 C4 处理
    private var coverHandoffGaveUp = false
    /// 本次收起的转场序号（接管重试的身份凭证）
    private var coverHandoffGeneration = -1
    /// 本帧是否已经判定过 give-up（避免每帧重复打日志）
    private var coverHandoffGiveUpLogged = false
    // MARK: C4.1 玻璃交叉进度 + 诊断采样
    /// 玻璃交叉窗口（q 起止）。写死，不做启动参数；生产收起时长恒为 0.45s（closeDuration(from:0)）
    private let c4GlassStart: CGFloat = 0.80
    private let c4GlassEnd: CGFloat = 0.94
    /// 诊断：本次收起的逐帧入口采样（仅 -v1-p0 时收集，只在内存）
    private var c4Samples: [(t: CFTimeInterval, q: CGFloat)] = []
    private var c4LastQ: CGFloat = 0
    private var c4FinishT: CFTimeInterval?
    private var c4FlushScheduled = false
    /// 诊断：是否正处于某一次 applyCloseFrame 调用内部（重入闸，不被任何动画逻辑读取）
    private var c4InFrame = false
    /// 是否已经打过“闸门未开、正在等待”的日志（每次转场只打一次）
    private var coverHandoffWaitLogged = false
    /// 上一次尝试时的 q（同一帧的重放不得重复消耗尝试）
    private var coverHandoffLastAttemptQ: CGFloat = -1
    /// 收起过程中是否用 closingSnapshot
    private var usingClosingGeometry = false
    /// 收起交接期间：飞行封面必须一直可见，直到 accessory 真正接管
    private var holdCoverVisible = false
    private var hudLabel: UILabel?
    private var hudLink: CADisplayLink?
    /// 最近一次 little 起点的墙钟时间（用来算“收到哪了”）
    private var hudLittleStart: CFTimeInterval = 0
    private let searchBubble = UIButton(type: .system)

    // MARK: - P1′ T1：独立整页平移（第一阶段：只建结构与路径，不标定参数）

    /// 平移包装层：容纳 player 与 morphCover，拖动/交接期只移动它，不动内部几何。
    private let t1Wrapper = T1PassThroughView()
    /// 后方 App 页面遮罩（根视图、wrapper 之下）
    private let t1Dim = UIView()
    private var t1Pan: UIPanGestureRecognizer?
    private var t1Active = false
    private var t1OffsetY: CGFloat = 0
    private var t1StartSize: CGSize = .zero
    private var t1BounceLink: CADisplayLink?
    private var t1BounceFrom: CGFloat = 0
    private var t1BounceStart: CFTimeInterval = 0
    private let t1BounceDuration: TimeInterval = 0.42   // 真机反馈「回弹太慢」，由 0.65 改小
    private var t1HandoffLink: CADisplayLink?
    private var t1HandoffFrom: CGFloat = 0

    /// 待标定参数：全部 provisional，禁止当作已验证值
    private var t1DMinRatio: CGFloat = 0.385      // provisional：区间 (0.334H, 0.436H]
    /// 速度闸 1200 pt/s：与冻结路径 `endDrag` 里既有的 `vy > 1200` 同一量纲与同一数值，
    /// 不是新拍的常数。AM 的 v_min 至今 UNKNOWN，所以这里只能叫「工程取值」。
    private var t1VMin: CGFloat? = 1200
    /// 消抖臂：位移不足 40 pt 的快速抖动不算「甩」，避免误判成 B1。
    private var t1DArm: CGFloat = 40

    private func t1Fmt(_ v: CGFloat) -> String { String(format: "%.1f", Double(v)) }
    private func t1Log(_ s: String) { NSLog("[T1] " + s); c2Write("[T1] " + s) }

    /// 建 wrapper 与遮罩（只做一次）
    private func t1SetupWrapper() {
        guard t1Wrapper.superview == nil else { return }
        t1Wrapper.backgroundColor = .clear
        t1Wrapper.clipsToBounds = false
        t1Wrapper.isUserInteractionEnabled = true
        t1Wrapper.frame = view.bounds
        view.addSubview(t1Wrapper)

        t1Dim.backgroundColor = .black
        t1Dim.alpha = 0
        t1Dim.isUserInteractionEnabled = false
        t1Dim.frame = view.bounds
        view.insertSubview(t1Dim, belowSubview: t1Wrapper)
    }

    /// 布局维护：wrapper 尺寸、层级、旋转取消
    private func t1Layout() {
        guard t1Wrapper.superview === view else { return }
        let sizeChanged = abs(view.bounds.width - t1StartSize.width) > 1
            || abs(view.bounds.height - t1StartSize.height) > 1
        if sizeChanged, t1Active {
            t1Log("cancel-rotation offset=\(t1Fmt(t1OffsetY)) size=\(Int(view.bounds.width))x\(Int(view.bounds.height))")
            t1Reset(reason: "rotation")
        } else if sizeChanged, t1BounceLink != nil {
            // M1：回弹期间尺寸变化必须终止回弹，否则会用旧振幅/旧 H 继续写偏移
            t1Log("cancel-rotation-bounce from=\(t1Fmt(t1BounceFrom)) size=\(Int(view.bounds.width))x\(Int(view.bounds.height))")
            t1Reset(reason: "rotation-bounce")
        } else if sizeChanged, t1TapActive {
            t1Log("cancel-rotation-tap-close")
            t1FinishTapClose(reason: "rotation")
        } else if sizeChanged, t1HandoffLink != nil {
            // 交接期尺寸变化：放弃残余偏移，交给既有 q 渲染继续
            t1StopLinks()
            t1OffsetY = 0
            t1ApplyOffset()
            t1Log("cancel-rotation-in-handoff")
        }
        if player.alpha > 0.01 {
            // 仅当播放页可见（展开/收起中）才争夺层级；收起态（alpha≈0）完全不调整，
            // 避免盖住后加入的浮层（例如底部搜索框）
            if searchBubble.superview === view, !searchBubble.isHidden {
                // searchBubble 可见：wrapper 必须让到它下面，且只在顺序真的不对时才调整
                if let wi = view.subviews.firstIndex(of: t1Wrapper),
                   let si = view.subviews.firstIndex(of: searchBubble), wi > si {
                    view.insertSubview(t1Wrapper, belowSubview: searchBubble)
                }
            } else if view.subviews.last !== t1Wrapper {
                view.bringSubviewToFront(t1Wrapper)
            }
        }
        if t1Dim.superview === view { view.insertSubview(t1Dim, belowSubview: t1Wrapper) }
        t1Wrapper.frame = CGRect(x: 0, y: t1OffsetY, width: view.bounds.width, height: view.bounds.height)
        t1Dim.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: view.bounds.height)
    }

    /// 「有交互在跑」：拖拽中 / 回弹中 / p 收起进行中。
    /// 只有这三种状态才允许遮罩按曲线出现；其余时刻遮罩必须为 0。
    private var t1VisualBusy: Bool { t1Active || t1BounceLink != nil || t1TapActive }

    /// 终态视觉复位：**唯一入口**。仅在确认没有交互在跑时把遮罩清回 0。
    /// 不得在拖拽/回弹/过渡未完成时调用（由 t1VisualBusy 守住）。
    private func t1ResetVisualToIdle(reason: String) {
        guard !t1VisualBusy else {
            t1Log("dim-reset skipped reason=\(reason) busy=1 active=\(t1Active ? 1 : 0) bounce=\(t1BounceLink != nil ? 1 : 0) pclose=\(t1TapActive ? 1 : 0)")
            return
        }
        if t1Dim.alpha != 0 {
            t1Dim.alpha = 0
            t1Log("dim-reset reason=\(reason)")
        }
    }

    /// 把当前偏移写进 wrapper 与遮罩
    private func t1ApplyOffset() {
        t1Wrapper.frame = CGRect(x: 0, y: t1OffsetY, width: view.bounds.width, height: view.bounds.height)
        // 终态（没有任何交互在跑）时遮罩恒为 0；off=0 时 t1DimAlpha 会返回 0.39（那是「页面盖住时」
        // 的取值），若放任它写下去，下拉/提交/回弹结束后整屏会残留 39% 黑遮罩，底栏玻璃采样被压暗。
        t1Dim.alpha = t1VisualBusy ? t1DimAlpha(for: t1OffsetY) : 0
        // 下拉时播放页要变成一张圆角卡片：偏移 0 时是 0（满屏直角才是对的），
        //   拉出 40 pt 内长到 55——55 与展开/点击收起在中间段的锁定值完全一致（真机对数后定的）。
        //   真机反馈「下拉的时候并没有圆角」：P1′ 改成整页刚性平移后，这条半径就没人写了。
        let r = min(55, 55 * min(1, max(0, t1OffsetY) / 40))
        if player.layer.cornerRadius != r {
            player.layer.cornerRadius = r
            player.layer.cornerCurve = .continuous
        }
    }

    /// 后方压暗：**拉得越深越亮**（0.39 → 0），方向已按真机反馈修正。
    /// AM 参考读数：页面还盖着大半时后方最暗（≈0.39），拉到约 0.58H 后方完全恢复。
    private func t1DimAlpha(for ty: CGFloat) -> CGFloat {
        let H = max(1, view.bounds.height)
        let lo = 0.08 * H          // 起手这段几乎被页面盖住，保持最暗
        let hi = 0.58 * H          // 拉到此处完全不加暗
        let k = max(0, min(1, (ty - lo) / max(1, hi - lo)))
        return 0.39 * (1 - k)
    }

    /// 独立手势：整页平移（替代旧的 morph 进度手势）
    @objc private func t1HandlePan(_ g: UIPanGestureRecognizer) {
        guard playerChild != nil else { return }
        if view.bounds.width > view.bounds.height { return }      // 横屏不接
        let H = max(1, view.bounds.height)
        switch g.state {
        case .began:
            guard transition.phase == .open else {
                t1Log("ignore-began phase=\(transition.phase.rawValue)")
                return
            }
            t1StopLinks()
            t1Active = true
            t1StartSize = view.bounds.size
            t1OffsetY = 0
            t1ApplyOffset()
            t1Log("B-begin H=\(t1Fmt(H))")
        case .changed:
            guard t1Active else { return }
            t1OffsetY = max(0, g.translation(in: view).y)
            t1ApplyOffset()
        case .ended:
            guard t1Active else { return }
            let d = max(0, g.translation(in: view).y)
            let v = g.velocity(in: view).y
            let (commit, branch) = t1Decide(d: d, v: v, h: H)
            t1Log("B-release d=\(t1Fmt(d)) v=\(t1Fmt(v)) speedClass=\(t1SpeedClass(v)) provisionalDMin=\(t1Fmt(t1DMinRatio)) branch=\(branch) commit=\(commit ? 1 : 0) dMinPx=\(t1Fmt(t1DMinRatio * H)) vMin=\(t1VMin == nil ? "nil(disabled)" : t1Fmt(t1VMin!)) dArm=\(t1Fmt(t1DArm))")
            if commit { t1Commit(branch: branch, d: d, v: v) } else { t1StartBounce() }
        case .cancelled, .failed:
            guard t1Active else { return }
            t1Log("B-cancel state=\(g.state == .cancelled ? "cancelled" : "failed")")
            t1StartBounce()
        default:
            break
        }
    }

    /// 速度分类：v_min 未标定时一律 unknown（不得冒称 fast / slow）
    private func t1SpeedClass(_ v: CGFloat) -> String {
        guard let vmin = t1VMin else { return "unknown" }
        return v >= vmin ? "fast" : "slow"
    }

    /// 判定：B1（速度分支，v_min=nil 时不可达）优先，其次距离分支，否则 B3
    /// 注意：v_min 未标定时距离分支只能报 `B2-distance-provisional`，
    ///      不允许写成 `B2-slow`——「距离满足」不等于「慢速」。
    private func t1Decide(d: CGFloat, v: CGFloat, h: CGFloat) -> (Bool, String) {
        if v < 0 { return (false, "B3-up") }
        if let vmin = t1VMin, d >= t1DArm, v >= vmin { return (true, "B1-fast") }
        if d >= t1DMinRatio * h {
            if t1VMin == nil { return (true, "B2-distance-provisional") }
            return (true, "B2-slow")
        }
        return (false, "B3-short")
    }

    /// 提交：改走与点击收起**同一条 p 渲染器**（不再进 q 路径）。
    /// 原因：q 路径的 `V1CloseMath.travel` 在 q=0.78 两侧斜率都为 0，面板会中途停住再重启
    ///   （真机反馈「下拉收起会卡一下」，数值定位见 records/AM-DOWN-01-验收-20261124/56-…）。
    /// 时长：距离分支沿用原来 q 路径的那一档（`closeDuration(from:0)` = 0.45 s，真机反馈「改太快了」后回退）；
    ///       速度分支（B1 快甩）用较短的 0.26 s，甩出去本来就该脆一点。
    /// wrapper 偏移在 p 收起期间按「面板剩余高度」衰减，保证提交瞬间与拖拽画面连续。
    private func t1Commit(branch: String, d: CGFloat, v: CGFloat) {
        t1Active = false
        t1StopLinks()
        t1HandoffFrom = d
        let dur: TimeInterval = branch == "B1-fast" ? 0.26 : V1CloseMath.closeDuration(from: 0)
        t1Log("commit-close branch=\(branch) ty=\(t1Fmt(d)) v=\(t1Fmt(v)) renderer=p D=\(t1Fmt(dur * 1000))ms")
        t1StartPClose(duration: dur, handoffFrom: d, tag: "B-commit-close")
    }

    @objc private func t1StepHandoff(_ link: CADisplayLink) {
        guard transition.phase == .closing else {
            t1StopLinks()
            t1OffsetY = 0
            t1ApplyOffset()
            t1Log("handoff-end phase=\(transition.phase.rawValue)")
            return
        }
        let q = transition.closeQ
        // κ = travel(0.97)：C3 首次可触发点处残余归零（公式推导值，非真机验证）
        let kappa = max(0.0001, V1CloseMath.travel(0.97))
        let p = max(0, min(1, V1CloseMath.travel(q) / kappa))
        t1OffsetY = t1HandoffFrom * (1 - p)
        if t1OffsetY < 0.05 { t1OffsetY = 0 }
        t1ApplyOffset()
        if t1OffsetY == 0 {
            t1StopLinks()
            t1Log("handoff-zero q=\(t1Fmt(q * 100))%")
        }
    }

    /// B3 回弹
    private func t1StartBounce() {
        t1Active = false
        t1StopLinks()
        t1BounceFrom = t1OffsetY
        t1BounceStart = CACurrentMediaTime()
        t1Log("bounce-begin from=\(t1Fmt(t1BounceFrom))")
        let link = CADisplayLink(target: self, selector: #selector(t1StepBounce(_:)))
        link.add(to: .main, forMode: .common)
        t1BounceLink = link
    }

    @objc private func t1StepBounce(_ link: CADisplayLink) {
        // A 路径若在手势中途启动，回弹立刻让位
        guard transition.phase == .open else {
            t1StopLinks()
            t1OffsetY = 0
            t1ApplyOffset()
            t1Log("bounce-abort phase=\(transition.phase.rawValue)")
            return
        }
        let raw = CGFloat(min(1, max(0, (CACurrentMediaTime() - t1BounceStart) / t1BounceDuration)))
        let e = 1 - pow(1 - raw, 3)
        t1OffsetY = t1BounceFrom * (1 - e)
        if t1OffsetY < 0.05 { t1OffsetY = 0 }
        t1ApplyOffset()
        if raw >= 1 {
            t1OffsetY = 0
            t1ApplyOffset()
            t1StopLinks()
            t1ResetVisualToIdle(reason: "bounce-end")
            t1Log("bounce-end")
        }
    }

    private func t1StopLinks() {
        t1BounceLink?.invalidate(); t1BounceLink = nil
        t1HandoffLink?.invalidate(); t1HandoffLink = nil
    }

    // MARK: - T1 收起（p 渲染器：点击收起 + 手势提交共用，0.40s 起）

    private var t1TapLink: CADisplayLink?
    private var t1TapProxy: T1LinkProxy?
    private var t1TapWatchdog: Timer?
    private var t1TapStart: CFTimeInterval = 0
    /// A 路径（点击收起）时长。2026-11-24 真机反馈「很快/太快」，由 0.30 调到 0.40。
    private var t1TapDuration: TimeInterval = 0.40
    /// 本次 p 收起实际使用时长（手势提交按已拖距离缩短）——由 t1StartPClose 写入
    private var t1PCurrentDuration: TimeInterval = 0.40
    /// 手势提交时 wrapper 的起始偏移：p 收起期间按同一进度衰减到 0（0 = 纯点击收起）
    private var t1PCloseFrom: CGFloat = 0
    /// 收尾交接是否已经开始做淡入（避免重复触发）
    private var t1HandoffFadeStarted = false
    /// AM-DOWN-37：收尾交接「胶囊已提前上屏」标记。
    ///   只用于防止提前显示逻辑重复执行，**不承担 accessory 生命周期管理职责**；
    ///   每次点击收起重置（见 t1StartPClose）。
    private var t1AccPreShown = false

    // MARK: - E1-v2 临时诊断（实验代码，验完整段删除，不属于产品逻辑）
    /// 启动参数 `-v1-e1v2=<mode>`；为空时下面所有代码都不生效
    private(set) var e1v2Mode: String? = ProcessInfo.processInfo.arguments
        .first(where: { $0.hasPrefix("-v1-e1v2=") })?
        .replacingOccurrences(of: "-v1-e1v2=", with: "")
    private let e1Marker = UIView()
    private var e1MetricsTimer: Timer?
    private var e1RunIndex = 0
    /// true = 关闭 v11 的交接处理（玻璃归零 + 交叉），复现「同帧硬切」对照组
    fileprivate var e1NoHandoff = false
    private var t1TapActive = false          // 事务是否进行中（收尾资格的唯一依据）
    private var t1TapSeq: UInt64 = 0         // 单调递增的事务序号
    private var t1TapRunningSeq: UInt64 = 0  // 当前事务序号
    private var t1PanGate: T1PanGate?

    /// 手势开闸判据（给 T1PanGate 用）：收起态不许开始手势；若还有未收尾的点击事务，先收尾。
    fileprivate var t1PhaseAllowsPan: Bool {
        if t1TapActive {
            t1FinishTapClose(reason: "interaction")
            return false
        }
        return transition.phase == .open || transition.phase == .opening
    }

    /// A：点击/拉手收起改走「手势收起」同一套 p 渲染器。
    /// 只调用既有 API（beginCoverFlight / beginDrag / updateDrag / cancel / finalizeTransition），
    /// 不修改任何冻结函数。时长由自有 display link 精确控制。
    private func t1TapClose() {
        guard playerChild != nil, transition.phase == .open else {
            t1Log("A-tap-close ignored phase=\(transition.phase.rawValue)")
            return
        }
        if t1TapActive {                       // 事务未结束：先收完，避免叠加
            t1FinishTapClose(reason: "retap")
            return
        }
        t1StartPClose(duration: t1TapDuration, handoffFrom: 0, tag: "A-tap-close")
    }

    /// p 收起的唯一启动入口：点击收起与下拉提交共用。
    /// - duration: 本次动画时长
    /// - handoffFrom: 手势提交时 wrapper 的当前偏移（点击收起传 0）
    private func t1StartPClose(duration: TimeInterval, handoffFrom: CGFloat, tag: String) {
        guard playerChild != nil, transition.phase == .open else {
            t1Log("\(tag) ignored phase=\(transition.phase.rawValue)")
            return
        }
        if t1TapActive {
            t1FinishTapClose(reason: "retap")
            return
        }

        playerChild?.page.setBackgroundHidden(true)
        closingSnapshot = accessory.snapshot(in: view) ?? accessory.fallbackSnapshot(in: view, bar: fallbackBarRect())
        usingClosingGeometry = true
        holdCoverVisible = true
        t1PCloseFrom = max(0, handoffFrom)
        beginCoverFlight()                                   // 单封面起手（与手势路径一致）
        transition.beginDrag()                               // phase → .dragging，dragStartP = openP = 1
        guard transition.phase == .dragging else {
            holdCoverVisible = false
            t1PCloseFrom = 0
            t1OffsetY = 0
            t1ApplyOffset()
            t1Log("\(tag) aborted: beginDrag failed")
            return
        }

        t1PCurrentDuration = max(0.12, duration)
        t1HandoffFadeStarted = false
        t1AccPreShown = false                 // AM-DOWN-37：每轮收起重置提前显示标记
        accessory.hostView?.alpha = 1
        // AM-DOWN-75：每轮收起起始把胶囊内容恢复为可见（防上一轮中断遗留 alpha=0）。
        //   此刻 host 仍是隐藏的（open 时 setHidden(true)，要到 u≥0.68 才上屏），所以不会提前显示。
        accessory.mini.alpha = 1
        // 临时诊断（定位末尾变色用）：mini 到底挂在 accessory 里还是自绘面板里、宿主在哪
        let parentName: String = (mini.superview === accessory.hostView) ? "accessory"
            : (mini.superview === player ? "player" : "other")
        let chainNames = mini.superview.map { String(describing: type(of: $0)) } ?? "nil"
        t1Log("diag miniParent=\(parentName) parentType=\(chainNames) accHidden=\(accessory.isHidden ? 1 : 0) hostWin=\(accessory.hostView?.window != nil ? 1 : 0) hostA=\(t1Fmt(accessory.hostView?.alpha ?? -1)) playerA=\(t1Fmt(player.alpha))")
        t1TapSeq &+= 1
        t1TapRunningSeq = t1TapSeq
        t1TapActive = true
        t1TapStart = CACurrentMediaTime()

        let proxy = T1LinkProxy()
        proxy.owner = self
        proxy.seq = t1TapSeq
        let link = CADisplayLink(target: proxy, selector: #selector(T1LinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        t1TapProxy = proxy
        t1TapLink = link

        // 看门狗：正常完成时立刻 invalidate，永不触发；只兜「link 不再回调但主线程仍活」
        let seq = t1TapSeq
        let wdTimeout = t1PCurrentDuration + 0.25
        let wd = Timer(timeInterval: wdTimeout, repeats: false) { [weak self] _ in
            self?.t1FinishTapClose(reason: "watchdog", expectedSeq: seq)
        }
        RunLoop.main.add(wd, forMode: .common)               // 覆盖 default / tracking / modalPanel
        t1TapWatchdog = wd
        t1Log("\(tag) begin seq=\(seq) D=\(t1Fmt(t1PCurrentDuration * 1000))ms from=\(t1Fmt(t1PCloseFrom))")
    }

    fileprivate func t1StepTapClose(_ link: CADisplayLink, seq: UInt64) {
        guard t1TapActive, seq == t1TapRunningSeq else { link.invalidate(); return }
        let H = max(1, view.bounds.height)
        let u = CGFloat(min(1, max(0, (CACurrentMediaTime() - t1TapStart) / t1PCurrentDuration)))
        let p = morphProgress(raw: u, from: 1, to: 0)        // 复用既有进度形状
        transition.updateDrag(translationY: H * (1 - p), height: H)
        // AM-DOWN-42 的逐帧文字落位已停用（改由 AM-DOWN-48 过渡层统一驱动）：
        //   mini.applyTextLanding(progress: p)
        // 手势提交起点：wrapper 偏移按「面板剩余高度比例」衰减，保证提交瞬间与拖拽画面连续。
        //   不能用 p 本身（p 在头 20 ms 就掉 74%，会让整页先往上一跳）；
        //   morphHeight(p) == 1 - morphHeight(raw)，天然与盒子高度同一条曲线：
        //   raw=0 时保持全部偏移（= 拖拽现场），raw=1 时归零（= 精确落 bar）。
        if t1PCloseFrom > 0 {
            t1OffsetY = t1PCloseFrom * morphHeight(p)
            if t1OffsetY < 0.05 { t1OffsetY = 0 }
            t1ApplyOffset()
            t1Dim.alpha = t1DimAlpha(for: t1PCloseFrom) * morphHeight(p)   // 方案1：提交收起期间按面板剩余遮挡衰减，避免越收越暗
            // 圆角：p 渲染器的 makeMorphState 在 p≈1 时给的是 0（屏内直角），
            //   而 q 路径从 28 起、随面板缩小长到胶囊。真机反馈「下拉收起没有圆角了」即此处。
            //   makeMorphState 属冻结区，不能改公式 ⇒ 改在它写完之后覆盖（同一 runloop，不会画出中间帧）。
            //   曲线与 q 路径的 radius() 同形：按「面板剩余高度」从 28 长到 min(w,h)/2。
            let box = player.bounds
            if box.width > 1, box.height > 1 {
                let barH = max(1, barRectInRoot().height)
                let capsule = min(box.width, box.height) / 2
                let k = max(0, min(1, 1 - (box.height - barH) / max(1, H - barH)))
                let start = min(55, capsule)   // 55：与拖拽阶段、与 makeMorphState 的锁定值对齐
                player.layer.cornerRadius = min(start + (capsule - start) * k, capsule)
                player.layer.cornerCurve = .continuous
            }
        }
        // 交接交叉淡入：系统的 bottom accessory 一露出来就比自绘面板暗约 5/255（真机录屏实测），
        //   直接 setHidden(false) 会「啪」一下变暗。这里在最后 15% 时间里先把 accessory 以 alpha 0 挂上，
        //   再淡到 1——它盖在面板上方，等于用 70 ms 把材质差揉平（面板此时已与 bar 几何重合）。
        // ── 收尾交接（真机录屏逐帧标定，别随手改）────────────────────────────
        // 实测证据（17:52 录屏）：系统 accessory 是**盖在**自绘面板上方的系统 chrome。
        //   · 面板还在时把它挂上 → 它的玻璃采样到「面板的玻璃」= 双层玻璃 ⇒ 底栏被抬亮到 71.8；
        //   · 面板撤掉后它采样到深色主页 ⇒ 回到 49.6，于是 0.617s 处出现 −21 的断崖；
        //   · 完全不预热则在切换那一帧玻璃还没采到背景 ⇒ 34 一帧，随后 3 帧爬回 49.6。
        // 所以顺序必须是：先撤自绘面板的玻璃（消掉双层）→ 再交叉换人 → 面板整体淡出。
        // AM-DOWN-37：在 G1 淡出之前把系统胶囊提前上屏（只做显示 + 内容就绪，无 alpha 渐变）。
        //   目的：G1 让面板玻璃归零时，面板变透明 ⇒ 露出下方的系统胶囊，而不是露出「空」的一帧。
        //   时点 u≥0.68：几何早在 u≈0.5 就位，留 4 帧左右给系统完成上屏与玻璃采样。
        if !e1NoHandoff, u >= 0.68 {
            if !t1AccPreShown {
                t1AccPreShown = true
                accessory.hostView?.alpha = 1     // 常量写 1，不做动画
                accessory.setHidden(false)
                accessory.refreshContent()
                // AM-DOWN-75：玻璃照常上屏，内容先不上屏 —— 否则会与 T1′ 的原始 mini 内容重影
                //   （272–360 ms 两套文字 alpha 都是 1、垂直只差 4.35→0.64 pt）。
                accessory.mini.alpha = 0
                t1Log("acc-pre-show u=\(t1Fmt(u * 100))%")
            }
            // AM-DOWN-70：胶囊首次上屏的同一帧起，把面板玻璃每帧覆盖为 0（本帧 apply() 已写过 st.glassAlpha），
            //   消除 u∈[0.68,0.85) 的双玻璃重叠。u≥0.85 的 G1 ramp 是乘法（0×k 仍为 0），不会写回。
            morphGlass?.alpha = 0
        }
        if !e1NoHandoff, u >= 0.85 {
            let k = CGFloat(min(1, max(0, (u - 0.85) / 0.05)))     // 0.85→0.90：面板玻璃归零
            morphGlass?.alpha = (morphGlass?.alpha ?? 0) * (1 - k)
        }
        if !e1NoHandoff, u >= 0.90, !t1HandoffFadeStarted {
            t1HandoffFadeStarted = true
            if V1C1.keepAcc, !accessory.isHidden {
                // C1 诊断：accessory 全程未隐藏，这里仍必须让面板退出，否则两套内容叠着无法判读
                // AM-DOWN-84（已真机验证，5/5 无重影）：胶囊内容在交接帧**一次到位**（不淡入）。
                //   AM-DOWN-75 原来把它写进 50ms 动画里 0→1，与面板 1→0 同时半透明，按 over 合成
                //   总覆盖 = a+b−ab，中点只剩 0.75 ⇒ 末段 3 帧文字/图标亮度凹陷 −5.5%~−5.9%
                //   （AM-DOWN-78/82b/83 逐帧实测）。改成「出现在 u≥0.90、且出现即不透明」后：
                //   标题/图标不再下凹（实测 5 次全部 ≥0.979），代价是交接帧 3 帧约 +4% 整体变亮
                //   与副标题瞬时抬亮 ~+24%（AM-DOWN-82c/D4 实测）。这是已确认的取舍，勿随手改回。
                self.accessory.mini.alpha = 1     // 内容一次到位，不参与 50ms 淡变
                UIView.animate(withDuration: 0.05, delay: 0, options: [.curveLinear]) {
                    self.player.alpha = 0
                }
                t1Log("handoff-crossfade(c1keepacc) u=\(t1Fmt(u * 100))%")
            } else {
                // B 原型（诊断）：G2 不再 50ms 淡入——隐藏期就把 host 备成不透明，
                //   交接帧 setHidden(false) 一次到位，与 G1 归零同帧，消除"无玻璃"空窗。
                accessory.hostView?.alpha = 1
                accessory.setHidden(false)
                accessory.refreshContent()
                // AM-DOWN-84（已真机验证，5/5 无重影）：胶囊内容在交接帧**一次到位**（不淡入）。
                //   AM-DOWN-75 原来把它写进 50ms 动画里 0→1，与面板 1→0 同时半透明，按 over 合成
                //   总覆盖 = a+b−ab，中点只剩 0.75 ⇒ 末段 3 帧文字/图标亮度凹陷 −5.5%~−5.9%
                //   （AM-DOWN-78/82b/83 逐帧实测）。改成「出现在 u≥0.90、且出现即不透明」后：
                //   标题/图标不再下凹（实测 5 次全部 ≥0.979），代价是交接帧 3 帧约 +4% 整体变亮
                //   与副标题瞬时抬亮 ~+24%（AM-DOWN-82c/D4 实测）。这是已确认的取舍，勿随手改回。
                self.accessory.mini.alpha = 1     // 内容一次到位，不参与 50ms 淡变
                UIView.animate(withDuration: 0.05, delay: 0, options: [.curveLinear]) {
                    self.player.alpha = 0
                }
                t1Log("handoff-crossfade u=\(t1Fmt(u * 100))%")
            }
        }
        guard u >= 1 else { return }
        t1FinishTapClose(reason: "normal", expectedSeq: seq)
    }

    /// 唯一收尾入口：所有正常/异常出口都调它；幂等。
    /// expectedSeq 非空时校验事务号，旧事务的迟到回调（Timer/link）一律拒绝。
    private func t1FinishTapClose(reason: String, expectedSeq: UInt64? = nil) {
        guard t1TapActive else { return }                    // 先过幂等闸门
        if let e = expectedSeq, e != t1TapRunningSeq {
            t1Log("A-tap-close stale finish ignored seq=\(e) now=\(t1TapRunningSeq) reason=\(reason)")
            return
        }
        t1TapActive = false                                  // 先落旗，任何重入立即返回
        let H = max(1, view.bounds.height)
        switch transition.phase {
        case .dragging:
            transition.updateDrag(translationY: H, height: H) // p = 0：末帧精确落 bar
            transition.cancel()                               // 停内部 link、phase → .idle
            finalizeTransition(at: 0)                         // 唯一 finalize 调用点
        case .closing:
            break                                            // 有人接管收起：让既有 q 收尾跑完
        case .opening, .open:
            holdCoverVisible = false                         // 被展开顶替：交还封面状态，不 finalize
        case .idle, .settling:
            break                                            // 已是收起态/回弹中：只清事务
        }
        // 手势提交遗留的 wrapper 偏移必须清零，否则下一次展开会带着旧偏移
        if t1OffsetY != 0 || t1PCloseFrom != 0 {
            t1OffsetY = 0
            t1PCloseFrom = 0
            t1ApplyOffset()
        }
        accessory.hostView?.alpha = 1
        t1HandoffFadeStarted = false
        t1StopTapLink()
        t1StopWatchdog()
        resetTransitionText()                // AM-DOWN-48：收尾统一复位（内部仍调用 applyTextLanding(0)）
        // AM-DOWN-75：中断安全网（正常完成 / 旋转中断 / retap 都经本函数）——胶囊内容必定可见
        accessory.mini.alpha = 1
        t1ResetVisualToIdle(reason: "pclose-finish")
        t1Log("A-tap-close finish reason=\(reason) seq=\(t1TapRunningSeq) phase=\(transition.phase.rawValue)")
        V1C1Harness.shared.pageDidClose()   // C1 诊断：收起完成的唯一入口
    }

    private func t1StopTapLink() {
        t1TapLink?.invalidate(); t1TapLink = nil
        t1TapProxy = nil
    }

    // MARK: - E1-v2 实验实现（v2：绝对时间锚点 + 迟到中止 + 曲目记录）
    // 无 -v1-e1v2 参数时，本段所有函数都不会被调用。

    private var e1v2Anchor: CFTimeInterval = 0
    /// 稳态窗口（相对各阶段实际 enter）：+0.35s ～ +1.30s
    /// 取 1.30 而不是 1.50 的 1.45，是为了在「入口最大迟到 120ms」时仍留有 80ms 余量
    private let e1v2SteadyStart: CFTimeInterval = 0.35
    private let e1v2SteadyEnd: CFTimeInterval = 1.30
    /// 稳态窗口结束后至少还要留出的余量（不足则判 INVALID）
    private let e1v2SteadyMargin: CFTimeInterval = 0.05
    /// 上一个阶段的退出实际时刻，用于检测阶段重叠
    private var e1v2LastExitAt: CFTimeInterval = 0
    private var e1v2Invalid = false
    private var e1v2InvalidReason = ""
    private var e1v2PhaseEnterAt: [String: CFTimeInterval] = [:]
    private var e1v2PlanLog: [String] = []
    private var e1v2Executed: [String] = []
    private var e1v2Skipped: [String] = []
    private var e1v2Finished = false
    private var e1v2TrackRef = ""

    // MARK: P1-a（2026-11-27）诊断排程改造：单一 250ms ticker + 短跳补齐
    // 背景：原实现把所有相位在 t≈0 一次性挂成绝对 deadline（DispatchQueue.main.asyncAfter）。
    //   实测这些 deadline 的实际触发落在 [planned, planned×1.05] 窗口内（AM-DOWN-20），
    //   90s 处窗口宽达 4.5s，而每个工况只停 1.5s ⇒ 一次唤醒把一批已过期相位连续执行，
    //   工况停留被压成 0，A/B/C 全部失效。这里只改诊断排程，不涉及任何产品逻辑。
    //   · 相位只入队，不再自己挂延时；
    //   · 每拍最多推进一个「目标时刻」；同一 offset 的成对事件在研究上本来就是同一瞬间，允许同拍连续执行；
    //   · 迟到通过 e1v2Slip 传导给后续相位 ⇒ 实际停留 = 计划停留（从实际 enter 起算）；
    //   · 即将到期的队首用 ≤250ms 短跳补齐，避免 250ms 量化误差，保住原有 120ms 迟到判据。
    private struct E1Phase {
        let seq: UInt64
        let name: String
        let offset: Double
        let body: () -> Void
    }
    private var e1v2Queue: [E1Phase] = []
    private var e1v2Seq: UInt64 = 0
    private var e1v2Slip: CFTimeInterval = 0        // 累积迟到（传导给后续相位）
    private var e1v2LastTickAt: CFTimeInterval = 0   // 上一拍时刻（判漏拍）
    private var e1v2ShortHopSeq: UInt64 = 0          // 当前有效短跳对应的 seq（0 = 无）
    private var e1v2ShortHop: DispatchWorkItem?
    private var e1v2LastFiredSeq: UInt64 = 0         // 上一次**成功**派发的事件的 seq；0 = 尚无（seq 从 1 起，故 0 是安全的"空"哨兵）
    private var e1v2TickBusy = false                 // 重入保护

    private func e1v2Rel(_ t: CFTimeInterval) -> String { String(format: "%.3f", t - e1v2Anchor) }

    private func e1v2Log(_ line: String) {
        NSLog("[E1] " + line)
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let d = (line + "\n").data(using: .utf8) else { return }
        let u = dir.appendingPathComponent("e1v2.txt")
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: u) }
    }

    /// 排程入口（P1-a）：只入队，绝对时刻由 e1v2Tick 统一推进，不再自己挂延时。
    private func e1v2At(_ name: String, offset: Double, _ body: @escaping () -> Void) {
        if e1v2Invalid {
            e1v2Skipped.append(name)
            e1v2Log("skip ph=\(name) offset=\(String(format: "%.3f", offset)) (INVALID)")
            e1v2FinishIfNeeded()
            return
        }
        // 已正常收尾后，任何意外到期的回调一律直接退出：不重写 summary、不重启实验动作
        if e1v2Finished {
            e1v2Log("skip-finished ph=\(name) offset=\(String(format: "%.3f", offset))")
            return
        }
        e1v2Seq &+= 1
        e1v2PlanLog.append("\(name)@\(String(format: "%.3f", offset))")
        e1v2Queue.append(E1Phase(seq: e1v2Seq, name: name, offset: offset, body: body))
        // 稳定排序：offset 升序；同 offset 保持入队顺序（同一时刻的 exit 先于下一个 enter）
        e1v2Queue.sort { ($0.offset, $0.seq) < ($1.offset, $1.seq) }
    }

    /// 统一失败出口：标记 INVALID、写日志、终止套件（幂等）
    private func e1v2Fail(_ reason: String) {
        e1v2CancelShortHop()
        guard !e1v2Invalid else { return }
        e1v2Invalid = true
        e1v2InvalidReason = reason
        e1v2Log("INVALID reason=\(reason)")
        e1v2FinishIfNeeded()
    }

    /// 取消当前短跳（未触发的作废；已触发的由自身 seq 校验退出）
    private func e1v2CancelShortHop() {
        e1v2ShortHop?.cancel()
        e1v2ShortHop = nil
        e1v2ShortHopSeq = 0
    }

    /// 250ms 驱动：每拍推进一个「目标时刻」，即将到期的队首用短跳补齐
    private func e1v2Tick() {
        guard !e1v2TickBusy else { return }                 // 重入保护
        e1v2TickBusy = true
        defer { e1v2TickBusy = false }

        guard !e1v2Invalid, !e1v2Finished else { e1v2CancelShortHop(); return }

        let tickNow = CACurrentMediaTime()
        if e1v2LastTickAt > 0, tickNow - e1v2LastTickAt > 0.5 {
            e1v2Fail("missed-tick gap=\(String(format: "%.3f", tickNow - e1v2LastTickAt))s")
            return
        }
        e1v2LastTickAt = tickNow

        var firedThisTick = 0
        while !e1v2Invalid, !e1v2Finished, let head = e1v2Queue.first {
            let now = CACurrentMediaTime()                   // 每轮重取，保证重叠判据用的是真实时刻
            let target = e1v2Anchor + head.offset + e1v2Slip
            let remain = target - now
            if remain > 0.25 { e1v2CancelShortHop(); return }        // 还早：留给后续拍
            if remain > 0 {                                          // 到期在即：短跳补齐
                armShortHop(seq: head.seq, delay: remain)
                return
            }
            if now - target > 0.25 {                                 // 积压：本应上一拍就执行
                e1v2Fail("backlog ph=\(head.name) late=\(String(format: "%.1f", (now - target) * 1000))ms")
                return
            }
            if firedThisTick >= 6 {                                  // 同一拍连续执行上限（防爆冲）
                e1v2Fail("burst-guard ph=\(head.name) fired=\(firedThisTick)")
                return
            }
            fire(head, planned: target)
            firedThisTick += 1
        }
    }

    /// 为队首挂一个 ≤250ms 的短跳；同一事件最多只有一个有效短跳
    private func armShortHop(seq: UInt64, delay: CFTimeInterval) {
        if e1v2ShortHopSeq == seq, e1v2ShortHop != nil { return }   // 已有该事件的有效短跳，不重复挂
        e1v2CancelShortHop()
        e1v2ShortHopSeq = seq
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard !self.e1v2Invalid, !self.e1v2Finished else { return }        // 套件结束/失败：静默退出
            guard self.e1v2ShortHopSeq == seq else { return }                  // 旧短跳：静默退出
            self.e1v2ShortHop = nil
            self.e1v2ShortHopSeq = 0
            guard let head = self.e1v2Queue.first, head.seq == seq else { return }   // 队列已变：静默退出
            let now = CACurrentMediaTime()
            let target = self.e1v2Anchor + head.offset + self.e1v2Slip
            if now - target > 0.25 {
                self.e1v2Fail("backlog ph=\(head.name) late=\(String(format: "%.1f", (now - target) * 1000))ms")
                return
            }
            self.fire(head, planned: target)
        }
        e1v2ShortHop = item
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: item)
    }

    /// 执行一个事件：顺序、去重、迟到、重叠四道判据全部在这里统一收口
    private func fire(_ phase: E1Phase, planned: CFTimeInterval) {
        guard !e1v2Invalid, !e1v2Finished else { return }
        // ① 真·重复派发：该 seq **已经成功派发过** ⇒ 一律 INVALID，不静默吞掉。
        //    只比较"当前事件"与"上一次成功派发的事件"是否同一 seq，不做任何跨事件的 seq 大小比较
        //    （terminate 最先入队 seq=1、最后执行，用大小比较会被误判，见 AM-DOWN-26 首跑）。
        guard phase.seq != e1v2LastFiredSeq else {
            e1v2Fail("duplicate-dispatch ph=\(phase.name) seq=\(phase.seq)")
            return
        }
        // ② 陈旧回调（短跳与拍同时到、或事件已被别的路径派发后又被调用）：静默退出，不算错误
        guard let head = e1v2Queue.first, head.seq == phase.seq else { return }
        e1v2CancelShortHop()
        let actual = CACurrentMediaTime()
        let lateMS = (actual - planned) * 1000
        // 迟到判据：无论来自 ticker 还是短跳，一律走同一条检查，不设旁路
        if lateMS > 120 {
            e1v2Invalid = true
            e1v2InvalidReason = "late>120ms ph=\(phase.name) planned=\(String(format: "%.3f", phase.offset))s actual=\(e1v2Rel(actual))s late=\(String(format: "%.1f", lateMS))ms"
            e1v2Log("late ph=\(phase.name) planned=\(String(format: "%.3f", phase.offset))s actual=\(e1v2Rel(actual))s late=\(String(format: "%.1f", lateMS))ms")
            e1v2Log("INVALID reason=\(e1v2InvalidReason)")
            e1v2FinishIfNeeded()
            return
        }
        if e1v2LastExitAt > 0, actual < e1v2LastExitAt {
            e1v2Invalid = true
            e1v2InvalidReason = "overlap ph=\(phase.name) actual=\(e1v2Rel(actual))s lastExit=\(e1v2Rel(e1v2LastExitAt))s"
            e1v2Log("overlap ph=\(phase.name) actual=\(e1v2Rel(actual))s lastExit=\(e1v2Rel(e1v2LastExitAt))s")
            e1v2Log("INVALID reason=\(e1v2InvalidReason)")
            e1v2FinishIfNeeded()
            return
        }
        e1v2Queue.removeFirst()             // 真正的派发点：此后该事件不再在队列中
        e1v2LastFiredSeq = phase.seq        // 只有成功派发后才记录（INVALID 路径已在其上方 return）
        e1v2Slip += (actual - planned)     // 迟到传导给后续相位 ⇒ 停留从实际 enter 起算
        e1v2Log("enter ph=\(phase.name) at=\(e1v2Rel(actual))s late=\(String(format: "%.1f", lateMS))ms")
        e1v2PhaseEnterAt[phase.name] = actual
        e1v2Executed.append(phase.name)
        phase.body()
    }

    /// 阶段退出记录：给出实际持续时间（与 enter 的实际时刻相减）
    /// - checkSteady: 是否执行「稳态窗口必须完整落在停留区间内」的判定。
    ///   A/B/C 等稳态工况保持 true（默认）；D 段的动态硬切相位设计上只有 0.3s / 1.1s，
    ///   装不下 +0.35…+1.30s 的稳态窗口，因此在这些 exit 上明确传 false，
    ///   只关闭这**一条**判据（迟到/顺序/重叠/漏拍/积压/重复执行全部照旧）。
    private func e1v2Exit(_ name: String, offset: Double, checkSteady: Bool = true) {
        e1v2At(name + "/exit", offset: offset) { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            self.e1v2LastExitAt = now
            guard let enter = self.e1v2PhaseEnterAt[name] else {
                self.e1v2Log("exit ph=\(name) missing-enter")
                return
            }
            let dur = now - enter
            // 稳态窗口 [enter+0.35, enter+1.30] 必须完整落在 [enter, exit] 内，且末尾留 50ms 余量
            let need = self.e1v2SteadyEnd + self.e1v2SteadyMargin
            let ok = checkSteady ? (dur >= need) : true
            self.e1v2Log("exit ph=\(name) at=\(self.e1v2Rel(now))s dur=\(String(format: "%.3f", dur))s steady=+\(String(format: "%.2f", self.e1v2SteadyStart))..+\(String(format: "%.2f", self.e1v2SteadyEnd)) need=\(String(format: "%.2f", need)) ok=\(ok ? 1 : 0)")
            if !ok {
                self.e1v2Invalid = true
                self.e1v2InvalidReason = "steady-window-overrun ph=\(name) dur=\(String(format: "%.3f", dur))s need=\(String(format: "%.3f", need))s"
                self.e1v2Log("INVALID reason=\(self.e1v2InvalidReason)")
                self.e1v2FinishIfNeeded()
            }
        }
    }

    private func e1v2SetupIfNeeded() {
        guard let mode = e1v2Mode, !mode.isEmpty else { return }
        e1v2Anchor = CACurrentMediaTime()
        // 阶段标记点：正常 10×10；最后 10 秒放大成 24×24 并转白，作为「马上开始」的提示
        e1Marker.frame = CGRect(x: 4, y: 60, width: 10, height: 10)
        e1Marker.layer.cornerRadius = 5
        e1Marker.backgroundColor = .magenta
        view.addSubview(e1Marker)
        view.bringSubviewToFront(e1Marker)
        if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("e1v2.txt"))
        }
        let np = V1NowPlaying.shared
        let coverSize = np.cover.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "nil"
        e1v2Log("start mode=\(mode) anchorSet=1 tab=installed:\(accessory.isInstalled) hidden:\(accessory.isHidden ? 1 : 0)")
        e1v2Log("track title=\(np.title) artist=\(np.artist) cover=\(coverSize) coverAvailable=\(np.cover != nil ? 1 : 0) playing=\(np.isPlaying ? 1 : 0)")
        e1v2Log("sampling rect=(21,773,378,48)pt @3x steadyWindow=+0.35..+1.30s(相对各阶段实际 enter) margin=0.05s")
        e1v2StartMetrics()
        switch mode {
        case "metrics": e1v2ScheduleMetricsOnly()
        case "suite":   e1v2ScheduleSuiteV2()
        default:        e1v2Log("unknown mode=\(mode)")
        }
    }

    /// 0.25s 一次：录 tabBar / safeArea / accessory / 命中
    private func e1v2StartMetrics() {
        // P1-a：同一个 250ms 定时器既驱动排程又采样；先推进状态机，再采样，
        //   保证每一条 m t=… 采到的都是「相位已生效」之后的画面。
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.e1v2Tick()
            self.e1v2Sample()
        }
        RunLoop.main.add(t, forMode: .common)
        e1MetricsTimer = t
    }

    private func e1v2Sample() {
        let tb = tabBar
        let sa = view.safeAreaInsets
        let host = accessory.hostView
        let hostFrame = host.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)),\(Int($0.frame.width)),\(Int($0.frame.height))" } ?? "nil"
        var env = "n/a"
        if #available(iOS 26.0, *) { env = String(describing: traitCollection.tabAccessoryEnvironment) }
        var hits: [String] = []
        let pts: [(String, CGPoint)] = [
            ("tab0", CGPoint(x: view.bounds.width * 0.125, y: tb.frame.midY)),
            ("tab1", CGPoint(x: view.bounds.width * 0.375, y: tb.frame.midY)),
            ("tab2", CGPoint(x: view.bounds.width * 0.625, y: tb.frame.midY)),
            ("tab3", CGPoint(x: view.bounds.width * 0.875, y: tb.frame.midY)),
            ("bar",  CGPoint(x: barRectInRoot().midX, y: barRectInRoot().midY))
        ]
        for (name, pt) in pts {
            let v = view.hitTest(pt, with: nil)
            hits.append("\(name)=\(v.map { String(describing: type(of: $0)) } ?? "nil")")
        }
        e1v2Log("m t=\(e1v2Rel(CACurrentMediaTime())) tabFrame=\(Int(tb.frame.minX)),\(Int(tb.frame.minY)),\(Int(tb.frame.width)),\(Int(tb.frame.height)) tabBounds=\(Int(tb.bounds.width))x\(Int(tb.bounds.height)) safe=\(String(format: "%.1f,%.1f,%.1f,%.1f", sa.top, sa.left, sa.bottom, sa.right)) accHidden=\(accessory.isHidden ? 1 : 0) host=\(hostFrame) playerA=\(String(format: "%.2f", player.alpha)) phase=\(transition.phase.rawValue) hits=[\(hits.joined(separator: " "))]")
    }

    /// 终止收尾：**不经过 e1v2At**，因此 INVALID 后仍一定会执行
    private func e1v2FinishIfNeeded() {
        if e1v2Finished { return }
        e1v2Finished = true
        e1MetricsTimer?.invalidate(); e1MetricsTimer = nil
        e1v2CancelShortHop()          // P1-a：结束即取消短跳
        e1v2Queue.removeAll()         // P1-a：清空待执行队列，避免影响下一次运行
        e1NoHandoff = false                                  // 无论走哪条路径都恢复实验开关
        let valid = !e1v2Invalid
        e1v2Log("summary valid=\(valid ? 1 : 0) reason=\(e1v2InvalidReason.isEmpty ? "none" : e1v2InvalidReason)")
        e1v2Log("executed=\(e1v2Executed.joined(separator: ","))")
        e1v2Log("skipped=\(e1v2Skipped.joined(separator: ","))")
        e1v2Log("plan=\(e1v2PlanLog.joined(separator: ","))")
        e1v2Log("suite DONE")
        e1v2Marker(.white, size: 24)
    }

    /// 终止排程：与实验阶段解耦，保证 summary 不会被 INVALID 吞掉
    /// P1-a：兜底终止也走同一队列，避免绝对 deadline 在长延时下的尾部滞后；
    ///   该事件用独立名字 "terminate"，不参与任何工况的 enter/exit 判定。
    private func e1v2ScheduleTerminator(offset: Double) {
        e1v2At("terminate", offset: offset) { [weak self] in
            self?.e1v2FinishIfNeeded()
        }
    }

    private func e1v2TrackStamp() -> String {
        let np = V1NowPlaying.shared
        let cover = np.cover.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "nil"
        return "title=\(np.title)|artist=\(np.artist)|cover=\(cover)|avail=\(np.cover != nil ? 1 : 0)"
    }

    /// 曲目一致性核验：首个样本作为基准，后续每次比对；不一致即 INVALID
    private func e1v2CheckTrack(_ whereName: String) {
        let now = e1v2TrackStamp()
        if e1v2TrackRef.isEmpty {
            e1v2TrackRef = now
            e1v2Log("track-ref at=\(whereName) [\(now)]")
            return
        }
        if now != e1v2TrackRef {
            e1v2Invalid = true
            e1v2InvalidReason = "track-changed at=\(whereName) ref=[\(e1v2TrackRef)] now=[\(now)]"
            e1v2Log("INVALID reason=\(e1v2InvalidReason)")
            e1v2FinishIfNeeded()
        } else {
            e1v2Log("track-ok at=\(whereName) [\(now)]")
        }
    }

    private func e1v2Marker(_ c: UIColor, size: CGFloat = 10) {
        e1Marker.frame = CGRect(x: 4, y: 60, width: size, height: size)
        e1Marker.layer.cornerRadius = size / 2
        e1Marker.backgroundColor = c
    }

    private func e1v2ScheduleMetricsOnly() {
        e1v2At("metrics/hide", offset: 2.0) { [weak self] in
            guard let self else { return }
            self.e1v2Marker(.orange)
            self.accessory.setHidden(true)
        }
        e1v2Exit("metrics/hide", offset: 4.0)
        e1v2At("metrics/show", offset: 4.0) { [weak self] in
            guard let self else { return }
            self.e1v2Marker(.cyan)
            self.accessory.setHidden(false)
        }
        e1v2Exit("metrics/show", offset: 6.0)
    }

    /// v2 suite：预热 90s（最后 10s 白色 24×24 提示）→ A/B/C 各 5 轮（每段 1.5s，轮间 0.3s）→ D 同帧硬切 5 次
    private func e1v2ScheduleSuiteV2() {
        let warm: Double = 90.0
        let phaseLen: Double = 1.5
        let gap: Double = 0.3                 // A→B / B→C / C→下一轮 A 都是 0.3s
        let round = phaseLen * 3 + gap * 3    // 4.5 + 0.9 = 5.4s
        let dBase = warm + round * 5 + 0.6    // 90 + 27 + 0.6 = 117.6
        let endAt = dBase + 5 * 2.6 + 0.6     // 131.2
        e1v2Log("plan warmup=\(warm)s hintAt=\(warm - 10)s phases=A/B/C x5 len=\(phaseLen)s gap=\(gap)s round=\(round)s dBase=\(dBase)s end=\(endAt)s")
        e1v2ScheduleTerminator(offset: endAt)          // 兜底收尾，永远执行

        // 预热提示（最后 10s 白点 24×24）
        e1v2At("hint", offset: max(0, warm - 10)) { [weak self] in
            guard let self else { return }
            self.e1v2Marker(.white, size: 24)
        }
        e1v2Exit("hint", offset: warm)

        // A/B/C ×5；C 退出与下一轮 A 入口之间留满 gap
        for k in 0..<5 {
            let base = warm + Double(k) * round
            e1v2At("A\(k)", offset: base) { [weak self] in
                guard let self else { return }
                self.e1v2CheckTrack("A\(k)")
                if self.e1v2Invalid { return }
                self.e1v2Marker(.magenta)
                self.layoutBar(p: 0); self.player.alpha = 1; self.accessory.setHidden(true)
            }
            e1v2Exit("A\(k)", offset: base + phaseLen)
            e1v2At("B\(k)", offset: base + phaseLen + gap) { [weak self] in
                guard let self else { return }
                self.e1v2Marker(.cyan)
                self.player.alpha = 0; self.accessory.setHidden(false)
            }
            e1v2Exit("B\(k)", offset: base + phaseLen * 2 + gap)
            e1v2At("C\(k)", offset: base + phaseLen * 2 + gap * 2) { [weak self] in
                guard let self else { return }
                self.e1v2Marker(.yellow)
                self.layoutBar(p: 0); self.player.alpha = 1; self.accessory.setHidden(false)
            }
            e1v2Exit("C\(k)", offset: base + phaseLen * 3 + gap * 2)   // = base+5.1，下一轮 A 在 base+5.4
        }

        // 复位（进入 D 段之前）
        e1v2At("D/restore", offset: dBase - 0.6) { [weak self] in
            guard let self else { return }
            self.e1v2Marker(.gray)
            self.player.alpha = 0; self.accessory.setHidden(false); self.layoutBar(p: 0)
        }
        // D/restore 实际停留 0.3s（dBase-0.6 → dBase-0.3），装不下稳态窗口 ⇒ 只在这一个 exit 关闭稳态判据
        e1v2Exit("D/restore", offset: dBase - 0.3, checkSteady: false)   // 退出后留 0.3s，再到 D0/G

        // D：同帧硬切 5 次。e1NoHandoff 只在 D 段首个回调里打开
        for i in 0..<5 {
            let b = dBase + Double(i) * 2.6
            e1v2At("D\(i)/G", offset: b) { [weak self] in
                guard let self else { return }
                if i == 0 {
                    self.e1v2CheckTrack("D0/G")
                    if self.e1v2Invalid { return }
                    self.e1NoHandoff = true
                    self.e1v2Log("switch e1NoHandoff=1 at=D0/G")
                }
                self.e1v2Marker(.green)
                self.e1v2Log("D\(i) G open")
                self.openNowPlaying()
            }
            e1v2At("D\(i)/R", offset: b + 1.2) { [weak self] in
                guard let self else { return }
                self.e1v2Marker(.red)
                self.e1v2Log("D\(i) R close")
                self.t1TapClose()
            }
            // D{i}/R 实际停留 1.1s（b+1.2 → b+2.3），装不下稳态窗口 ⇒ 只在这一个 exit 关闭稳态判据
            e1v2Exit("D\(i)/R", offset: b + 2.3, checkSteady: false)
        }
    }

    private func t1StopWatchdog() {
        t1TapWatchdog?.invalidate(); t1TapWatchdog = nil
    }

    /// 幂等复位：拖动中取消 / 旋转 / 异常 / 视图消失都走这里
    private func t1Reset(reason: String) {
        t1StopLinks()
        t1Active = false
        resetTransitionText()                 // AM-DOWN-50：拖拽/回弹中断时清掉过渡文字层，避免失驱动残留
        t1OffsetY = 0
        t1Wrapper.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: view.bounds.height)
        t1Dim.alpha = 0
        t1Log("reset reason=\(reason)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        // 调试：-v1-light / -v1-dark 强制外观，方便核对图标黑白
        if ProcessInfo.processInfo.arguments.contains("-v1-light") {
            UserDefaults.standard.set("浅色", forKey: "v1.pref.appearance")
            DispatchQueue.main.async { [weak self] in
                self?.view.window?.overrideUserInterfaceStyle = .light
            }
        } else if ProcessInfo.processInfo.arguments.contains("-v1-dark") {
            UserDefaults.standard.set("深色", forKey: "v1.pref.appearance")
            DispatchQueue.main.async { [weak self] in
                self?.view.window?.overrideUserInterfaceStyle = .dark
            }
        }

        view.backgroundColor = .clear
        rebuildGlobalBackground()
        NotificationCenter.default.addObserver(forName: .v1BackgroundChanged, object: nil, queue: .main) {
            [weak self] _ in self?.rebuildGlobalBackground()
        }
        // 2026-12-04：主页二选一（V1Layout.isV2 默认新版陈列；关掉回退旧版，旧代码未删）
        let homeShelf = V1ShelfProtoController()
        homeShelf.asHomePage = true
        let home: UIViewController = V1Layout.isV2 ? homeShelf : V1HomeController()

        // 2026-12-01：主页/搜索包一层导航容器：歌手页/专辑页用 push（右侧滑入），不再 modal
        let homeNav = V1ThresholdNav(rootViewController: home)
        homeNav.setNavigationBarHidden(true, animated: false)
        let homeItem = UITabBarItem(title: "主页", image: UIImage(systemName: "house.fill"), selectedImage: nil)
        home.tabBarItem = homeItem
        homeNav.tabBarItem = homeItem
        homeNavRef = homeNav

        let mine = V1LibraryController()
        let mineNav = V1ThresholdNav(rootViewController: mine)
        mineNav.setNavigationBarHidden(true, animated: false)
        let mineItem = UITabBarItem(title: "资料库", image: UIImage(systemName: "person.crop.square"), selectedImage: nil)
        mine.tabBarItem = mineItem
        mineNav.tabBarItem = mineItem

        let search = V1SearchController()
        search.tabBarItem = UITabBarItem(title: "搜索", image: UIImage(systemName: "magnifyingglass"), selectedImage: nil)

        // 2026-12-01：第四页「广播」换成「Qobuz」（用户要求；顺序 主页 / Qobuz / 我的 / 搜索）
        //   4 个 tab 同时让系统底栏按 4 格撑开（3 个 tab 时系统会 hug 成 275，太窄）
        let qobuz = V1QobuzController()
        qobuz.tabBarItem = UITabBarItem(title: "Qobuz",
                                        image: UIImage(systemName: "music.note.list"),
                                        selectedImage: nil)

        // littleplayer：页面往上滚 → 容器收成小药丸沉到底栏；滚回顶部 → 还原
        if let h = home as? V1ShelfProtoController { h.onScroll = { [weak self] y in self?.handlePageScroll(y) } }
        else if let h = home as? V1HomeController { h.onScroll = { [weak self] y in self?.handlePageScroll(y) } }
        mine.onScroll = { [weak self] y in self?.handlePageScroll(y) }

        if #available(iOS 18.0, *) {
            // 用 UITab + UISearchTab：后者就是「dedicated search tab」，
            //   收起态系统会单独画一个搜索圆（HIG: Tab bars → iOS 一节）
            // 主页内容包进 homeNav（之前这里直接给 home、把 homeNav 闲置了）：
            // 这样主页卡片点开的详情是 push 进主页 tab 的导航栈，底栏 + 迷你条（在 V1RootController 最上层）
            // 留在它们上面，不会被详情页盖住；也能支持从主页 push 歌手页/专辑页等。
            let homeTab = UITab(title: "主页", image: UIImage(systemName: "house.fill"),
                                identifier: "home") { _ in homeNav }
            let mineTab = UITab(title: "资料库", image: UIImage(systemName: "person.crop.square"),
                                identifier: "mine") { _ in mineNav }
            // 搜索 tab：UISearchTab 的"专用搜索"内容模型要求内容为导航容器 + UISearchController，
            //   否则系统不把它当作可滚动 tab 内容，底栏 onScrollDown 最小化不会触发（主页/我的能收、搜索页不收）。
            let searchNav = V1ThresholdNav(rootViewController: search)
            let searchTab = UISearchTab { _ in searchNav }
            if #available(iOS 26.0, *) { searchTab.automaticallyActivatesSearch = false }
            let newNav = V1ThresholdNav(rootViewController: V1DiscoverController())
            newNav.setNavigationBarHidden(true, animated: false)
            let newTab = UITab(title: "新发现", image: UIImage(systemName: "square.grid.2x2"),
                               identifier: "new") { _ in newNav }
            let logged = (QobuzService.shared.status()["loggedIn"] as? Bool) ?? false
            let qobuzTab = UITab(title: "Qobuz", image: UIImage(systemName: "music.note.list"),
                                 identifier: "qobuz") { _ in self.qobuzVC }
            self.qobuzTabRef = qobuzTab
            self.tabs = logged ? [homeTab, qobuzTab, newTab, mineTab, searchTab]
                               : [homeTab, newTab, mineTab, searchTab]
        } else {
            let logged = (QobuzService.shared.status()["loggedIn"] as? Bool) ?? false
            let base: [UIViewController] = [home,
                                    V1ThresholdNav(rootViewController: V1DiscoverController()),
                                    mineNav,
                                    V1ThresholdNav(rootViewController: search)]
            self.viewControllers = logged ? [home, qobuzVC] + base.dropFirst() : base
        }
        NotificationCenter.default.addObserver(forName: .v1QobuzAuthChanged, object: nil, queue: .main) {
            [weak self] _ in self?.rebuildTabsForQobuz()
        }
        // 调试口：V1_OPEN_ARTIST=名字 / V1_OPEN_ALBUM=名字 —— 启动直接打开歌手页/专辑页
        let env = ProcessInfo.processInfo.environment
        if env["V1_MENU_P4"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                let demo = V1MenuP4Demo()
                demo.modalPresentationStyle = .fullScreen
                self.present(demo, animated: false)
            }
        }
        if env["V1_MENU_P3"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                let demo = V1MenuP3Demo()
                demo.modalPresentationStyle = .fullScreen
                self.present(demo, animated: false)
            }
        }
        if env["V1_TEST_TOGGLE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
                self?.mini.onPlayPause?()      // 模拟点迷你条的播放键，验证图标是否立刻切换
            }
        }
        if env["V1_TEST_NEXT"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                self?.mini.onNext?()           // 验证切歌时迷你条信息是否立刻更新
            }
        }
        if let q = env["V1_OPEN_ARTIST"], !q.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.debugOpenArtist(q) }
        }
        if let q = env["V1_OPEN_ALBUM"], !q.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.debugOpenAlbum(q) }
        }
        // 调试口：V1_TAB_INDEX=1 启动直接落在 Qobuz 页（模拟器验收用）
        if let s = ProcessInfo.processInfo.environment["V1_TAB_INDEX"], let i = Int(s),
           i >= 0, i < (viewControllers?.count ?? 4) {
            selectedIndex = i
        }
        // 系统标签栏 + bottomAccessory（自绘底栏在这套 SDK 下会把容器搞白，先回退）
        if #available(iOS 26.0, *) { tabBarMinimizeBehavior = .onScrollDown }
        tabBar.itemPositioning = .fill
        mini.translatesAutoresizingMaskIntoConstraints = false
        mini.onTap = { [weak self] in self?.openNowPlaying() }
        // AM-DOWN-91：以前 playerVC 还是 nil 时，播放键会去"打开播放页"、下一首什么都不做
        //   ⇒ 用户感觉迷你条按钮不可交互。改成：按需建播放页并按条上的意图执行（不弹页）。
        mini.onPlayPause = { [weak self] in self?.barTogglePlay() }
        mini.onNext = { [weak self] in self?.barNext() }
        mini.onPressChange = { [weak self] down in self?.boxPressing = down }
        mini.boxRestRect = { [weak self] in self?.barRectInRoot() ?? .zero }
        // 迷你条改为「根视图里的自绘浮层」：不再挂在系统标签栏 accessory 上，
        // 这样它和播放页处在同一棵视图树里，展开时可以是同一个元素。
        // 迷你条直接住进形变容器内部：全程只有这一个视图，
        //   收起 = 缩回它自己，展开 = 它长大，不存在两个视图交接（也就没有缝隙）。
        mini.translatesAutoresizingMaskIntoConstraints = true
        mini.autoresizingMask = []
        setupMorphLayers()
        t1SetupWrapper()                    // P1′：独立平移包装层 + 后方遮罩
        t1Wrapper.addSubview(player)        // P1′：原 view.addSubview(player)，改挂包装层内
        player.addSubview(mini)

        // 迷你条交给系统的 bottom accessory，由系统负责「收起时并进底栏」
        if #available(iOS 26.0, *) {
            accessory.onTap = { [weak self] in self?.openNowPlaying() }
            accessory.onPlayPause = { [weak self] in self?.barTogglePlay() }
            accessory.onNext = { [weak self] in self?.barNext() }
            accessory.install(on: self)
            accessory.refreshContent()
            player.alpha = 0        // 常态由系统的 accessory 显示，自绘容器只在形变时出现
        }
        layoutBar(p: 0)
        mini.refreshFromNowPlaying()
        // 诊断 C1：三个开关全关时 install 立即返回，不建视图、不排程
        V1C1Harness.shared.install(root: view, wrapper: t1Wrapper, player: player,
                                   open: { [weak self] in self?.openNowPlaying() },
                                   close: { [weak self] in self?.t1TapClose() })
        e1v2SetupIfNeeded()          // E1-v2 实验入口（无启动参数时为空操作）
        startLxRuntime()             // 隐藏页：让导入的洛雪音源脚本在原生播放里也能用
        V1AudioFeatureStore.shared.analyzeMissing()   // 本地音频特征分析（后台增量）
        if ProcessInfo.processInfo.arguments.contains("-v1-qobuzlogin") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                let vc = V1QobuzLoginSheet()
                vc.modalPresentationStyle = .pageSheet
                if let sheet = vc.sheetPresentationController {
                    sheet.detents = [.medium(), .large()]
                    sheet.prefersGrabberVisible = true
                    sheet.preferredCornerRadius = 24
                }
                self?.present(vc, animated: false)
            }
        }
        // 调试：直接从资料库第一张歌单打开规范展开页（验证纯主色底 + 内嵌封面），不用手点
        if ProcessInfo.processInfo.arguments.contains("-v1-opendetail") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                let all = LibraryStore.shared.playlistsFull()
                let pl = all.first { (($0["count"] as? Int) ?? 0) > 0 && !(($0["cover"] as? String) ?? "").isEmpty }
                    ?? all.first { (($0["count"] as? Int) ?? 0) > 0 }
                    ?? all.first
                guard let self, let pl else { return }
                var it = ShelfItem()
                it.kind = .playlist
                it.id = (pl["id"] as? String) ?? ""
                it.title = (pl["name"] as? String) ?? ""
                it.subtitle = "\((pl["count"] as? Int) ?? 0) 首"
                it.artwork = (pl["cover"] as? String) ?? ""
                let songs = (pl["songs"] as? [[String: Any]]) ?? []
                let vc = V1PlaylistDetailController(item: it, tracks: songs)
                let nav = V1TransparentNav(rootViewController: vc)
                nav.modalPresentationStyle = .fullScreen
                self.present(nav, animated: false)
            }
        }
        // 调试：走真实卡片形变（mask 从卡片矩形长到全屏），配 -v1-slowzoom 可截中间帧
        if ProcessInfo.processInfo.arguments.contains("-v1-zoomprobe") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                let all = LibraryStore.shared.playlistsFull()
                let pl = all.first { (($0["count"] as? Int) ?? 0) > 0 && !(($0["cover"] as? String) ?? "").isEmpty } ?? all.first
                guard let pl else { return }
                var it = ShelfItem()
                it.kind = .playlist
                it.id = (pl["id"] as? String) ?? ""
                it.title = (pl["name"] as? String) ?? ""
                it.artwork = (pl["cover"] as? String) ?? ""
                let vc = V1PlaylistDetailController(item: it, tracks: (pl["songs"] as? [[String: Any]]) ?? [])
                let host = UIViewController()
                host.view.backgroundColor = .clear
                let nav = V1TransparentNav(rootViewController: host)
                nav.pushViewController(vc, animated: false)
                let origin = CGRect(x: 16, y: 300, width: 174, height: 214)
                let zoom = V1CardZoomDelegate(presentingFrame: origin, corner: ShelfToken.radiusLarge)
                nav.transitioningDelegate = zoom
                nav.modalPresentationStyle = .custom
                objc_setAssociatedObject(nav, "zoom", zoom, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                self.present(nav, animated: true)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-shelflab") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                let vc = V1ShelfProtoController()
                vc.modalPresentationStyle = .fullScreen
                self?.present(vc, animated: false)
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.t1FinishTapClose(reason: "background")     // 进后台：立刻收尾，不依赖 timer 存活
        }
        NotificationCenter.default.addObserver(forName: .v1NowPlayingRestored, object: nil, queue: .main) {
            [weak self] _ in self?.mini.refreshFromNowPlaying()
        }

        // 收起态右侧的搜索圆：系统的最小化底栏不会自带（SDK 里没有 search role）
        var bubbleCfg = UIButton.Configuration.plain()
        bubbleCfg.image = UIImage(systemName: "magnifyingglass",
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        bubbleCfg.baseForegroundColor = .label
        searchBubble.configuration = bubbleCfg
        searchBubble.backgroundColor = UIColor.v1Fill(0.16)
        searchBubble.layer.cornerRadius = 26
        searchBubble.alpha = 0
        searchBubble.isHidden = true
        searchBubble.translatesAutoresizingMaskIntoConstraints = false
        searchBubble.addTarget(self, action: #selector(tapSearchBubble), for: .touchUpInside)
        view.addSubview(searchBubble)
        NSLayoutConstraint.activate([
            searchBubble.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            searchBubble.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6),
            searchBubble.widthAnchor.constraint(equalToConstant: 52),
            searchBubble.heightAnchor.constraint(equalToConstant: 52),
        ])
        view.backgroundColor = UIColor.systemBackground

        // 标签栏配色：深色玻璃 + 白色选中
        let ap = UITabBarAppearance()
        ap.configureWithDefaultBackground()
        for item in [ap.stackedLayoutAppearance, ap.inlineLayoutAppearance, ap.compactInlineLayoutAppearance] {
            item.normal.iconColor = UIColor.secondaryLabel
            item.normal.titleTextAttributes = [.foregroundColor: UIColor.secondaryLabel]
            item.selected.iconColor = .label
            item.selected.titleTextAttributes = [.foregroundColor: UIColor.label]
        }
        tabBar.standardAppearance = ap
        tabBar.scrollEdgeAppearance = ap
        tabBar.tintColor = .label
        applyFestiveTint()
        NotificationCenter.default.addObserver(self, selector: #selector(onFestiveChanged),
                                               name: V1FestiveEffect.changedNotification, object: nil)
    }

    @objc private func onFestiveChanged() {
        DispatchQueue.main.async { self.applyFestiveTint() }
    }

    /// 节日效果开启时，底栏选中图标/文字变红（跨年彩带为金色）
    private func applyFestiveTint() {
        // 主题效果只做背景/粒子，不改原本的图标配色（保持白/黑原色）
        let sel: UIColor = .label
        let ap = UITabBarAppearance()
        ap.configureWithDefaultBackground()
        for item in [ap.stackedLayoutAppearance, ap.inlineLayoutAppearance, ap.compactInlineLayoutAppearance] {
            item.normal.iconColor = UIColor.secondaryLabel
            item.normal.titleTextAttributes = [.foregroundColor: UIColor.secondaryLabel]
            item.selected.iconColor = sel
            item.selected.titleTextAttributes = [.foregroundColor: sel]
        }
        tabBar.standardAppearance = ap
        tabBar.scrollEdgeAppearance = ap
        tabBar.tintColor = sel
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        mini.refreshFromNowPlaying()
    }

    /// 起一个隐藏的洛雪音源运行时页（只在原生根控制器下需要；网页壳模式自带页面）
    private func openArtistDemoIfNeeded() {
        guard let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-artistpage=") }) else { return }
        let name = a.replacingOccurrences(of: "-v1-artistpage=", with: "")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                let rows = await KugouService.shared.searchArtists(keyword: name)
                guard let hit = rows.first, let id = hit["id"] as? String, !id.isEmpty else { return }
                let vc = V1ArtistController(artistId: id, name: (hit["name"] as? String) ?? name,
                                            pic: (hit["pic"] as? String) ?? "")
                let nav = V1ThresholdNav(rootViewController: vc)
                nav.setNavigationBarHidden(false, animated: false)
                nav.modalPresentationStyle = .fullScreen
                self.present(nav, animated: false)
            }
        }
    }

    /// 质检用：-v1-catdemo=<分类名> 直接打开分类页（截图对 AM 用）
    private func runCategoryDemoIfNeeded() {
        guard let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-catdemo=") }) else { return }
        let kw = a.replacingOccurrences(of: "-v1-catdemo=", with: "")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            let vc = V1CategoryController(title: kw, keyword: kw)
            let nav = V1ThresholdNav(rootViewController: vc)
            nav.setNavigationBarHidden(true, animated: false)
            nav.modalPresentationStyle = .fullScreen
            self.present(nav, animated: true)
        }
    }

    private func runSearchDemoIfNeeded() {
        guard let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-searchdemo=") }) else { return }
        let kw = a.replacingOccurrences(of: "-v1-searchdemo=", with: "")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self else { return }
            // tab 体系在 iOS 18+ 用 UITab，直接 pop 一个搜索页最稳
            let vc = V1SearchController()
            let nav = V1ThresholdNav(rootViewController: vc)
            nav.setNavigationBarHidden(true, animated: false)
            nav.modalPresentationStyle = .fullScreen
            self.present(nav, animated: false) {
                vc.runSearch(keyword: kw)
            }
        }
    }

    private func startLxRuntime() {
        if let web = Bridge.shared.webView, web.url?.absoluteString.contains("lx-only") != true {
            // 已经有真正的网页 UI 在跑 → 它自己就带音源运行时，不用再起一个
            NSLog("[LX] 已有网页层，跳过隐藏运行时")
            return
        }
        guard lxRuntimeWeb == nil else { return }
        guard let dir = IOSWebViewFactory.webRootDir() else {
            NSLog("[LX] ❌ 找不到 web 目录，音源脚本无法运行")
            return
        }
        let page = "m/lx-only.html"
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(page).path) else {
            NSLog("[LX] ❌ 缺少 \(page)")
            return
        }
        do {
            let port = try LocalServer.shared.start(rootDir: dir)
            guard let url = URL(string: "http://127.0.0.1:\(port)/\(page)") else { return }
            let web = IOSWebViewFactory.make(uiDelegate: V1LxUIDelegate(), navigationDelegate: lxRuntimeNav)
            web.isOpaque = false
            web.backgroundColor = .clear
            web.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
            web.alpha = 0.01                 // 不可见但保持渲染，JS 才不会被挂起
            web.isUserInteractionEnabled = false
            view.addSubview(web)             // 放进视图树：否则 WKWebView 的 JS 定时器会被节流
            view.sendSubviewToBack(web)
            lxRuntimeWeb = web
            Bridge.shared.webView = web
            web.load(URLRequest(url: url))
            NSLog("[LX] 音源运行时启动 \(url.absoluteString)")
        } catch {
            NSLog("[LX] ❌ 本地服务启动失败: \(error)")
        }
    }

    private var expandedBarHeight: CGFloat = 0
    private var expandedBarY: CGFloat = 0
    private var watchTimer: Timer?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        watchTimer?.invalidate()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            self?.syncSearchBubble()
        }
        freezeIfRequested()
        runSearchDemoIfNeeded()
        runCategoryDemoIfNeeded()
        openArtistDemoIfNeeded()
        if ProcessInfo.processInfo.arguments.contains("-v1-demopress") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let fake = UILongPressGestureRecognizer()
                self.mini.handlePressForDebug(fake, forcing: .began)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    self.mini.handlePressForDebug(fake, forcing: .ended)
                }
            }
        }
        // 调试：模拟「展开完成后下拉 35% 松手」，用来验证手势关闭路径的收尾
        if ProcessInfo.processInfo.arguments.contains("-v1-demopressacc") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.accessory.mini.debugSimulatePress()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.logTransition("after-simulated-press")
                }
            }
        }
        // C2 诊断：每次带 -v1-p0 启动都清空 c2.txt，保证一次启动一份数据
        if p0On, let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("c2.txt"))
        }
        // C2 诊断：模拟「点播放页顶部拉手」——走的是和真手指完全相同的 onCollapse 回调。
        //   连点两次（相隔 60ms），顺带验证「快速重复点击不会启动重复动画」
        if ProcessInfo.processInfo.arguments.contains("-v1-demograbber") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                self.playerChild?.page.onCollapse?()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.06) {
                self.playerChild?.page.onCollapse?()
                self.logTransition("after-double-grabber-tap")
            }
        }
        // P0.4 诊断：收起真正结束后等 N 秒再展开，专测 0.25 秒兜底块的身份校验
        //   N 用 -v1-reopen-after=<秒> 指定（默认 0.10）
        let reopenDelay: TimeInterval = {
            if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-reopen-after=") }),
               let v = Double(a.replacingOccurrences(of: "-v1-reopen-after=", with: "")) { return v }
            return 0.10
        }()
        if ProcessInfo.processInfo.arguments.contains("-v1-demoreopen") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.closePlayer() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.01) {
                self.whenCloseSettled {
                    self.logTransition("reopen-settled")
                    DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay) { self.openNowPlaying() }
                    // 展开全程取样：0.02 / 0.10 / 0.20 / 0.30 / 0.45 / 1.20 秒
                    for dt in [0.02, 0.10, 0.20, 0.30, 0.45, 1.20] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay + dt) {
                            self.logTransition(String(format: "reopen+%.2f", dt))
                        }
                    }
                }
            }
        }
        // 随机开/关往返（-v1-demoshuffle）：验证关掉随机能恢复歌单顺序
        if ProcessInfo.processInfo.arguments.contains("-v1-demoshuffle") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.6) {
                self.playerChild?.demoResetShuffleForTest(false)
                NSLog("[LM] before     \(self.playerChild?.queueTitlesForDebug.joined(separator: "|") ?? "-")")
                self.playerChild?.demoToggleShuffleForTest()
                NSLog("[LM] shuffle-on \(self.playerChild?.shuffleFlagForDebug == true ? "on" : "off") \(self.playerChild?.queueTitlesForDebug.joined(separator: "|") ?? "-")")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.playerChild?.demoToggleShuffleForTest()
                    NSLog("[LM] shuffle-off \(self.playerChild?.shuffleFlagForDebug == true ? "on" : "off") \(self.playerChild?.queueTitlesForDebug.joined(separator: "|") ?? "-")")
                }
            }
        }
        // 排序演示（-v1-demoreorder）：列表态下把第 0 行挪到第 2 行
        if ProcessInfo.processInfo.arguments.contains("-v1-demoreorder") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                self.playerChild?.page.demoReorder(from: 0, to: 2)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    let pc = self.playerChild
                    NSLog("[LM] demoreorder done rows=\(pc?.queueTitlesForDebug.joined(separator: "|") ?? "-")")
                }
            }
        }
        // 设置页截图 / 音源导入取证
        if ProcessInfo.processInfo.arguments.contains("-v1-demosettings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                let vc = V1SettingsController()
                vc.modalPresentationStyle = .fullScreen
                self.present(vc, animated: false)
                NSLog("[SET] presented")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { vc.demoScrollToSourceSection() }
            }
        }
        if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-demoimportsrc=") }) {
            let url = String(a.replacingOccurrences(of: "-v1-demoimportsrc=", with: ""))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                Task {
                    let r = await SourceStore.shared.importURL([["url": url]])
                    NSLog("[SRC] import result: \(r)")
                }
            }
        }
        // 音源脚本解析取证（-v1-demolxresolve=provider:songmid:hash:歌名:歌手）
        if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-demolxresolve=") }) {
            let parts = String(a.replacingOccurrences(of: "-v1-demolxresolve=", with: ""))
                .components(separatedBy: "|")
            DispatchQueue.main.asyncAfter(deadline: .now() + 9.0) {
                var info: [String: Any] = [:]
                if parts.count > 0 { info["source"] = parts[0] }
                if parts.count > 1 { info["songmid"] = parts[1] }
                if parts.count > 2 { info["hash"] = parts[2] }
                if parts.count > 3 { info["name"] = parts[3] }
                if parts.count > 4 { info["singer"] = parts[4] }
                info["quality"] = "320k"
                let t0 = Date()
                Task {
                    let r = await SourceAPI.shared.songURL(args: [info])
                    NSLog("[LX] resolve \(String(describing: r)) 耗时 \(String(format: "%.2f", Date().timeIntervalSince(t0)))s")
                }
            }
        }
        // 音源脚本端到端取证（-v1-demolxe2e）：真实搜一首歌 → 用它的信息让音源脚本解析 → 打出地址
        if ProcessInfo.processInfo.arguments.contains("-v1-demolxe2e") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 9.0) {
                Task {
                    let rows = await KugouService.shared.search(keyword: "晴天 周杰伦", page: 1, limit: 3)
                    NSLog("[LX] e2e 搜索结果 \(rows.count) 条")
                    guard let first = rows.first else { NSLog("[LX] e2e 没搜到歌"); return }
                    NSLog("[LX] e2e 用第一首: \(first["name"] ?? "-") / \(first["singer"] ?? "-") hash=\(first["hash"] ?? "-")")
                    var info = first
                    info["source"] = "kg"
                    info["quality"] = "320k"
                    let t0 = Date()
                    let r = await SourceAPI.shared.songURL(args: [info])
                    let sec = String(format: "%.2f", Date().timeIntervalSince(t0))
                    if let d = r as? [String: Any], let u = d["url"] as? String, !u.isEmpty {
                        NSLog("[LX] e2e ✅ 拿到地址 \(u.prefix(70))… 耗时 \(sec)s")
                    } else {
                        NSLog("[LX] e2e ❌ 没拿到地址 \(String(describing: r)) 耗时 \(sec)s")
                    }
                }
            }
        }
        // 网页层音源加载状态取证（-v1-demolxstatus）
        if ProcessInfo.processInfo.arguments.contains("-v1-demolxstatus") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) {
                let js = "JSON.stringify({n:(window.__lxSources||[]).map(function(s){return {name:s.name,ok:!!s.ok,err:s.error||''}}),e:window.__lxSourceErrors||[]})"
                Bridge.shared.webView?.evaluateJavaScript(js) { r, e in
                    NSLog("[LX] status: \(String(describing: r)) err=\(String(describing: e))")
                }
            }
        }
        // 本地 .js 导入取证（-v1-demoimportfile=/path/x.js）：走和文件选择器同一条 importPath
        if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-demoimportfile=") }) {
            let p = String(a.replacingOccurrences(of: "-v1-demoimportfile=", with: ""))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                let r = SourceStore.shared.importPath(p)
                NSLog("[SRC] local import result: \(r)")
            }
        }
        // 续推链路取证（-v1-demorecappend）：队列缩到 2 首后走 ∞ 追加
        if ProcessInfo.processInfo.arguments.contains("-v1-demorecappend") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.5) {
                self.playerChild?.demoAppendTest()
            }
        }
        // 推荐批次取证（-v1-demorec）：需要先 -v1-demolist 塞队列
        if ProcessInfo.processInfo.arguments.contains("-v1-demorec") {
            NSLog("[REC] hook seen")
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                NSLog("[REC] hook fire child=\(self.playerChild == nil ? "nil" : "ok")")
                self.playerChild?.demoRecommendations()
            }
        }
        // 切模式过渡取证（-v1-demopane）：封面 → 歌词 → 列表 依次切，每 1.4 秒一次
        if ProcessInfo.processInfo.arguments.contains("-v1-demopane") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            let steps: [(TimeInterval, V1PlayerPage.Pane)] = [(2.6, .lyrics), (4.4, .list), (6.2, .cover)]
            for (t, pane) in steps {
                DispatchQueue.main.asyncAfter(deadline: .now() + t) {
                    self.playerChild?.setPane(pane)
                    self.playerChild?.view.setNeedsLayout()
                    NSLog("[LM] demopane -> \(pane.rawValue)")
                    for dt in [0.06, 0.16, 0.30, 0.55] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + dt) {
                            self.playerChild?.page.demoProbeContent("\(pane.rawValue)+\(dt)")
                        }
                    }
                }
            }
        }
        // 队列级交叉淡入测试（-v1-demoxfadequeue）：真正走 load → 预取 → 快到结尾淡入下一首
        if ProcessInfo.processInfo.arguments.contains("-v1-demoxfadequeue"),
           let a = ProcessInfo.processInfo.environment["XF_A"],
           let b = ProcessInfo.processInfo.environment["XF_B"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                self.playerChild?.demoCrossfadeQueue(a, b)
            }
            for i in 1...14 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 * Double(i)) {
                    let e = AudioEngine.shared
                    NSLog("[LM] xfq +\(Int(2*i))s playing=\(e.isPlaying) t=\(String(format: "%.2f", e.currentTime)) dur=\(String(format: "%.1f", e.duration)) title=\(self.playerChild?.titleForDebug ?? "-")")
                }
            }
        }
        // 交叉淡入冒烟测试（-v1-demoxfade，配合 SIMCTL_CHILD_XF_A / XF_B 两个本地文件）
        if ProcessInfo.processInfo.arguments.contains("-v1-demoxfade"),
           let a = ProcessInfo.processInfo.environment["XF_A"],
           let b = ProcessInfo.processInfo.environment["XF_B"] {
            var tries = 0
            func startFirst() {
                tries += 1
                NSLog("[LM] xfade test A=\(a) try=\(tries)")
                AudioEngine.shared.play(path: a)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    let e = AudioEngine.shared
                    if e.isPlaying || tries >= 5 { runFade(e) } else { startFirst() }
                }
            }
            func runFade(_ e: AudioEngine) {
                if true {
                    NSLog("[LM] xfade before: playing=\(e.isPlaying) t=\(String(format: "%.2f", e.currentTime)) dur=\(String(format: "%.1f", e.duration))")
                    let ok = AudioEngine.shared.playCrossfade(path: b, startAt: 0, seconds: 3)
                    NSLog("[LM] xfade start ok=\(ok)")
                    for i in 1...6 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6 * Double(i)) {
                            let e = AudioEngine.shared
                            NSLog("[LM] xfade +\(String(format: "%.1f", 0.6 * Double(i)))s playing=\(e.isPlaying) t=\(String(format: "%.2f", e.currentTime)) dur=\(String(format: "%.1f", e.duration)) path=\(e.currentPath.suffix(14))")
                        }
                    }
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { startFirst() }
        }
        // 列表模式截图核对（-v1-demolist）：展开播放页 → 塞一个假队列 → 切到列表态。
        //   纯本地数据、不联网不播歌，只为了在真机/模拟器上量 AM 那套尺寸。
        if ProcessInfo.processInfo.arguments.contains("-v1-demolist") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { self.playerChild?.demoSeedList() }
            if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-demolist-scroll=") }),
               let v = Double(a.replacingOccurrences(of: "-v1-demolist-scroll=", with: "")) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.playerChild?.demoScrollList(to: CGFloat(v)) }
            }
        }
        // P0.4 诊断：正常收起、不重开，验证 0.25 秒兜底仍然照常执行
        if ProcessInfo.processInfo.arguments.contains("-v1-demoafter") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.closePlayer() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.01) {
                self.whenCloseSettled {
                    self.logTransition("after-close-settled")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.logTransition("after-close+0.05") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.60) { self.logTransition("after-close+0.60") }
                }
            }
        }
        // P0.4 诊断：展开→收起→快重开→再收起→再展开，验证旧任务不污染后续任何一次转场
        if ProcessInfo.processInfo.arguments.contains("-v1-democycle") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.closePlayer() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.01) {
                self.whenCloseSettled {
                    self.logTransition("cycle-1-settled")
                    DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay) { self.openNowPlaying() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay + 0.30) { self.logTransition("cycle-2-during-open") }
                    DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay + 0.90) { self.closePlayer() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay + 0.91) {
                        self.whenCloseSettled {
                            self.logTransition("cycle-3-settled")
                            DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay) { self.openNowPlaying() }
                            DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay + 0.30) { self.logTransition("cycle-4-during-open") }
                            DispatchQueue.main.asyncAfter(deadline: .now() + reopenDelay + 1.40) { self.logTransition("cycle-done") }
                        }
                    }
                }
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-demoquick") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { self.closePlayer() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { self.p0Rects("after-quick-close") }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-demotap") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.accessory.mini.onTap?()
                self.p0Rects("after-tap")
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-demodrag") {
            let H = max(1, view.bounds.height)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) {
                self.transition.beginDrag()
                self.transition.updateDrag(translationY: H * 0.35, height: H)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.9) {
                self.transition.endDrag(translationY: H * 0.35, velocityY: 900, height: H)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) {
                self.p0Rects("after-drag-close"); self.p0Shot("E-after-drag")
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-democollapse") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.openNowPlaying() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { self.closePlayer() }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-c1test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                let out = V1CloseMathSelfTest.run()
                if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                    try? out.data(using: .utf8)?.write(to: dir.appendingPathComponent("c1test.txt"))
                }
                NSLog("[C1TEST] " + (out.replacingOccurrences(of: "\n", with: " | ")))
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-c3test") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                let out = V1CoverHandoffSelfTest.run()
                if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                    try? out.data(using: .utf8)?.write(to: dir.appendingPathComponent("c3test.txt"))
                }
                for line in out.split(separator: "\n") { NSLog("[C3TEST] \(line)") }
            }
        }
        // C3 诊断：接管成功后人为触发一次布局重放，验证状态幂等
        if ProcessInfo.processInfo.arguments.contains("-v1-c3replay") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.3) {
                self.logCoverState("before-replay")
                self.view.setNeedsLayout()
                self.view.layoutIfNeeded()
                self.logCoverState("after-replay")
                self.logTransition("c3-after-replay")
            }
        }
        // C3 诊断：收起结束后再喂一次 q=1 的重复回调
        if ProcessInfo.processInfo.arguments.contains("-v1-c3dup") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.9) {
                self.applyCloseFrame(1)
                self.logTransition("c3-after-dup-q1")
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-demoopen") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.openNowPlaying() }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-dump") {
            // 只在几何变化时写一行，这样什么时候滚都能留下痕迹
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            var lastTB = CGRect.zero, lastP = CGRect.zero, lastSubs = ""
            var tick = 0
            // 0.01 秒采一次（100Hz），只在有变化时落盘，能看出系统底栏的收回曲线
            Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
                tick += 1
                if tick > 30000 { return }
                let tb = self.tabBar.frame, p = self.player.frame
                // 系统底栏内部子视图一变就记（底栏自己的 frame 是不变的）
                let subsSig = self.tabBar.subviews.map { "\(type(of: $0))\($0.frame)" }.joined(separator: "|")
                if subsSig != lastSubs {
                    lastSubs = subsSig
                    let line0 = String(format: "%.3f TABSUB ", Date().timeIntervalSince1970) + self.tabBar.subviews.map { v -> String in
                        let f = v.frame
                        let sx = v.transform.a, sy = v.transform.d
                        let pres = v.layer.presentation()
                        let psx = pres?.transform.m11 ?? 0, psy = pres?.transform.m22 ?? 0
                        return "\(type(of: v))[\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))]a=\(String(format: "%.2f", v.alpha))h=\(v.isHidden ? 1 : 0)s=\(String(format: "%.2f", sx))/\(String(format: "%.2f", sy))p=\(String(format: "%.2f", psx))/\(String(format: "%.2f", psy))"
                    }.joined(separator: " ") + "\n"
                    if let dir, let td = line0.data(using: .utf8) {
                        let u = dir.appendingPathComponent("tabsub.txt")
                        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(td); try? h.close() }
                        else { try? td.write(to: u) }
                    }
                }
                if tb == lastTB && p == lastP { return }
                lastTB = tb; lastP = p
                let line = String(format: "%.3f tabBar=%.1f,%.1f,%.1f,%.1f bar=%.1f,%.1f,%.1f,%.1f player=%.1f,%.1f,%.1f,%.1f littleT=%.2f\n",
                                  Date().timeIntervalSince1970,
                                  tb.minX, tb.minY, tb.width, tb.height,
                                  self.barRectInRoot().minX, self.barRectInRoot().minY, self.barRectInRoot().width, self.barRectInRoot().height,
                                  p.minX, p.minY, p.width, p.height, self.littleT)
                // 顺手把系统底栏内部子视图的 frame 也记下来，看它是怎么「收」的
                let subs = self.tabBar.subviews.map { v -> String in
                    let f = v.frame
                    return "\(type(of: v))[\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height))]"
                }.joined(separator: " ")
                let tabLine = String(format: "%.3f TABSUB ", Date().timeIntervalSince1970) + subs + "\n"
                if let dir, let td = tabLine.data(using: .utf8) {
                    let u = dir.appendingPathComponent("tabsub.txt")
                    if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(td); try? h.close() }
                    else { try? td.write(to: u) }
                }
                if let dir, let d = line.data(using: .utf8) {
                    let u = dir.appendingPathComponent("dump.txt")
                    if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(d); try? h.close() }
                    else { try? d.write(to: u) }
                }
            }
        }
        if let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-little=") }),
           let v = Double(arg.replacingOccurrences(of: "-v1-little=", with: "")) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.littleT = CGFloat(v)
                self.applyLittle(CGFloat(v))
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-demolittle") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.setLittleCollapsed(true) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { self.setLittleCollapsed(false) }
        }
        // 调试：自动滚动一次（下 → 停 → 上），用来观察底栏收起 / littleplayer，不用手指
        if ProcessInfo.processInfo.arguments.contains("-v1-hud") { setupHUD() }
        if ProcessInfo.processInfo.arguments.contains("-v1-demoscroll") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.demoScroll(to: 420) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { self.demoScroll(to: 0) }
        }
    }

    /// 实时测量框：把页面偏移、胶囊几何、系统底栏内部子视图的 frame/alpha/scale 显示在屏幕上
    private func setupHUD() {
        let l = UILabel()
        l.numberOfLines = 0
        l.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        l.textColor = UIColor(red: 0.4, green: 1, blue: 0.4, alpha: 1)
        l.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        l.layer.cornerRadius = 6
        l.clipsToBounds = true
        l.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
            l.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 4),
            l.widthAnchor.constraint(equalToConstant: 408),
        ])
        hudLabel = l
        let link = CADisplayLink(target: self, selector: #selector(stepHUD))
        link.add(to: .main, forMode: .common)
        hudLink = link
    }

    private var hudHistory: [String] = []
    private var hudLastSig = ""
    private var hudT0: CFTimeInterval = 0

    @objc private func stepHUD() {
        guard let l = hudLabel else { return }
        let pf = player.frame
        // 底栏四个内部视图：只取 x 和宽，压缩成一行
        var tb: [String] = []
        for v in tabBar.subviews.prefix(4) {
            let pp = v.layer.presentation()
            let w = (pp?.bounds.width ?? 0) * (pp?.transform.m11 ?? 0)
            let x = (pp?.position.x ?? 0) - w / 2
            tb.append("\(Int(x))x\(Int(w))")
        }
        let now = CACurrentMediaTime()
        if hudT0 == 0 { hudT0 = now }
        let sig = String(format: "y=%.0f lt=%.2f c=%.0f,%.0f,%.0f,%.0f", lastPageY, littleT, pf.minX, pf.minY, pf.width, pf.height)
        if sig != hudLastSig {
            hudLastSig = sig
            hudHistory.append(String(format: "+%.0fms ", (now - hudT0) * 1000) + sig)
            if hudHistory.count > 8 { hudHistory.removeFirst() }
        }
        // 底栏收起时系统的安全区/内容内边距可能会变——这是唯一能读到的“系统状态”
        func findScroll(_ v: UIView) -> UIScrollView? {
            if let sv = v as? UIScrollView { return sv }
            for sub in v.subviews { if let sv = findScroll(sub) { return sv } }
            return nil
        }
        var insetTxt = "-"
        if let vc = selectedViewController, let sv = findScroll(vc.view) {
            insetTxt = String(format: "inset=%.0f sa=%.0f", sv.adjustedContentInset.bottom, sv.safeAreaInsets.bottom)
        }
        let head = String(format: "pageY=%.0f littleT=%.2f caps=%.0f,%.0f,%.0fx%.0f  ", lastPageY, littleT, pf.minX, pf.minY, pf.width, pf.height) + insetTxt
        l.text = head + "\ntb " + tb.joined(separator: " ") + "\n" + hudHistory.joined(separator: "\n")
    }

    /// 把当前页第一个滚动视图滚到指定 offset（带系统动画，能触发底栏自动收起）
    private func demoScroll(to y: CGFloat) {
        func findScroll(_ v: UIView) -> UIScrollView? {
            if let s = v as? UIScrollView { return s }
            for sub in v.subviews { if let s = findScroll(sub) { return s } }
            return nil
        }
        guard let vc = selectedViewController, let s = findScroll(vc.view) else { return }
        UIView.animate(withDuration: 0.9, delay: 0, options: [.curveEaseInOut]) {
            s.contentOffset = CGPoint(x: s.contentOffset.x, y: y)
        }
    }

    /// 调试：`-v1-freeze=<0..1>` 把形变定格在某个进度，方便逐帧截图核对
    private func freezeIfRequested() {
        guard let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-freeze=") }),
              let v = Double(arg.replacingOccurrences(of: "-v1-freeze=", with: "")) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            let vc = self.ensurePlayerChild()
            vc.prepareForOpen()
            vc.view.isHidden = false
            let c = self.mini.coverImageForTransition ?? vc.page.artwork
                ?? V1NowPlaying.shared.cover ?? V1Placeholder.cover
            vc.page.artwork = c
            let bg = V1Backdrop.shared.image(cover: c)
            vc.page.backdrop = bg
            self.morphSurface.image = bg?.v1DominantBlurred()
            self.mini.alpha = 0
            vc.page.setBackgroundHidden(true)
            self.applyMorph(0)
            self.view.layoutIfNeeded()
            self.beginCoverFlight()
            let frozenP = CGFloat(min(1, max(0, v)))
            self.applyMorph(frozenP)
            // AM-DOWN-66：冻结帧必须走与生产同一条内容驱动，否则 mini 会停在原地、页面标题 alpha 失真
            //   （本函数只有带 -v1-freeze= 启动参数才会执行，生产路径不受影响）
            self.updateTransitionText(frozenP)
            self.morphBusy = true
            self.view.layoutIfNeeded()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        t1Layout()                          // P1′：wrapper 尺寸/层级维护 + 旋转取消
        // 页面背景现在由盒子这一层永久提供，所以尺寸变化（转横屏）必须重摆，否则背景会留边
        // C2：收起期间必须重放「收起状态」。展开的 applyMorph 会把面板拉回全屏，
        //      而 C2 收起按规范不写 morphP（morphP 保持 1 到终态），所以这里要先分流。
        // 转屏：几何快照里存的是「展开那一刻」的屏幕尺寸，applyMorph 会优先用快照的 W/H，
        //   所以转屏后仍按旧竖屏尺寸重摆 —— 表现为面板只占屏幕一条竖列、右边露出主页。
        //   完全展开时把快照的 W/H 换成当前 bounds（p=1 时 mini 条矩形不参与 box 计算）。
        if (morphP > 0.999 || morphBusy), let snap = transitionSnapshot,
           abs(snap.W - view.bounds.width) > 0.5 || abs(snap.H - view.bounds.height) > 0.5 {
            var refreshed = snap
            refreshed.W = view.bounds.width
            refreshed.H = view.bounds.height
            transitionSnapshot = refreshed
            t1Log("refresh-snapshot-for-rotation W=\(Int(refreshed.W)) H=\(Int(refreshed.H))")
        }
        if transition.direction == .close, transition.phase == .closing {
            applyCloseFrame(transition.closeQ)
        } else if morphP > 0.001 || morphBusy {
            applyMorph(morphP)
            // 展开态重排（转屏）：apply() 会把飞行封面重新设为可见，
            //   但完全展开时它已经交接给页面封面了，重排后必须再藏回去，否则横屏出现两个封面。
            if morphP > 0.999, !morphBusy, !holdCoverVisible { morphCover.isHidden = true }
            // AM-DOWN-72（S2）：apply() 每帧把 morphGlass.alpha 写成 st.glassAlpha，
            //   若本帧布局回调在 tick 之后执行，就会把 AM-DOWN-70 的抑制覆盖掉。
            //   仅当「点击收起进行中 且 胶囊已预显示」时，在这里把玻璃抑制为 0，
            //   保证布局回调之后该帧最终值仍为 0（展开路径与非点击收起路径不会命中）。
            if t1TapActive, t1AccPreShown { morphGlass?.alpha = 0 }
        } else {
            layoutBar(p: 0); keepLittleTracking()   // 收起态：容器尺寸跟着标签栏走（含底栏收成小药丸时）
        }
        // accessory 那层玻璃的圆角跟系统给的高度走
        accessory.updateGlassRadius()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        t1FinishTapClose(reason: "disappear")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        watchTimer?.invalidate(); watchTimer = nil
    }

    /// 判定底栏是否被系统收起：高度变小或位置下移都算
    func showSearchBubble(_ show: Bool) {
        if show == !searchBubble.isHidden { return }
        searchBubble.isHidden = !show
        searchBubble.alpha = show ? 1 : 0
        if show { view.bringSubviewToFront(searchBubble) }
    }

    private func syncSearchBubble() {
        let f = tabBar.frame
        if expandedBarHeight == 0, f.height > 20 { expandedBarHeight = f.height; expandedBarY = f.minY }
        guard expandedBarHeight > 0 else { return }
        _ = f
    }

    @objc private func tapSearchBubble() {
        selectedIndex = 3        // 2026-12-01：四页签后搜索在第 3 位（主页/Qobuz/我的/搜索）
        showSearchField()
    }

    /// 2026-12-01：主页「常听艺人」点一下 → 切到搜索页并搜这个艺人
    /// 调试：按名字打开歌手页
    func rebuildGlobalBackground() {
        view.viewWithTag(9201)?.removeFromSuperview()
        view.viewWithTag(9202)?.removeFromSuperview()
        if let c = V1CustomBG.color {
            let v = UIView()
            v.backgroundColor = c
            v.tag = 9201
            let host: UIView = view.window ?? view!
            v.frame = host.bounds
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.insertSubview(v, at: 0)
            view.window?.backgroundColor = c
            return
        }
        guard let bg = V1CustomBG.pageImage() else { return }
        let bgView = UIImageView(image: bg.v1PageBlurred(radius: 12))
        bgView.frame = view.bounds
        bgView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        bgView.tag = 9201
        let host: UIView = view.window ?? view!
        bgView.frame = host.bounds
        host.insertSubview(bgView, at: 0)
        let dim = UIView()
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        dim.frame = view.bounds
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.tag = 9202
        view.insertSubview(dim, aboveSubview: bgView)
    }

    func rebuildTabsForQobuz() {
        let logged = (QobuzService.shared.status()["loggedIn"] as? Bool) ?? false
        if #available(iOS 18.0, *) {
            var list = self.tabs
            list.removeAll { $0.identifier == "qobuz" }
            if logged, let q = qobuzTabRef as? UITab {
                list.insert(q, at: min(1, list.count))
            }
            self.tabs = list
            if logged, let q = qobuzTabRef as? UITab,
               let idx = self.tabs.firstIndex(where: { $0.identifier == "qobuz" }) {
                self.selectedTab = self.tabs[idx]
            }
        } else {
            var vcs = self.viewControllers ?? []
            vcs.removeAll { $0 === qobuzVC }
            if logged { vcs.insert(qobuzVC, at: min(1, vcs.count)) }
            self.viewControllers = vcs
            if logged { self.selectedIndex = min(1, vcs.count - 1) }
        }
    }

    private func debugOpenArtist(_ name: String) {
        Task {
            let list = await KugouService.shared.searchArtists(keyword: name)
            await MainActor.run {
                guard let a = list.first else { return }
                let vc = V1ArtistController(artistId: (a["id"] as? String) ?? "", name: name)
                self.homeNavRef?.pushViewController(vc, animated: false)
            }
        }
    }

    /// 调试：按名字打开专辑页
    private func debugOpenAlbum(_ name: String) {
        Task {
            let list = await KugouService.shared.searchAlbums(keyword: name)
            await MainActor.run {
                guard let a = list.first else { return }
                let aid = (a["id"] as? String) ?? ""
                let vc = V1AlbumController(albumId: aid, name: name,
                                           artist: (a["artist"] as? String) ?? "")
                self.homeNavRef?.pushViewController(vc, animated: false)
            }
        }
    }

    func openSearch(keyword: String) {
        selectedIndex = 3
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.findSearchController()?.runSearch(keyword: keyword)
        }
    }

    /// 在 tab 树里找搜索页（搜索 tab 已包在 UINavigationController 里）
    private func findSearchController() -> V1SearchController? {
        func walk(_ vc: UIViewController) -> V1SearchController? {
            if let s = vc as? V1SearchController { return s }
            if let nav = vc as? UINavigationController {
                for c in nav.viewControllers { if let s = walk(c) { return s } }
            }
            for c in vc.children { if let s = walk(c) { return s } }
            return nil
        }
        for c in viewControllers ?? [] { if let s = walk(c) { return s } }
        return nil
    }

    /// 点搜索圆 → 展开成底部搜索框（AM 那种形变）
    private func showSearchField() {
        guard presentedViewController == nil else { return }
        let field = V1BottomSearchField()
        field.onSubmit = { [weak self] kw in
            guard let self else { return }
            if let search = self.findSearchController() {
                search.runSearch(keyword: kw)
            }
        }
        field.onClose = { [field] in field.removeFromSuperview() }
        view.addSubview(field)
        field.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            field.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            field.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -6),
            field.heightAnchor.constraint(equalToConstant: 52),
        ])
        field.expand()
    }

    private func ensurePlayer() -> V1PlayerController {
        if let p = playerVC { return p }
        let p = V1PlayerController()
        p.onPlaybackChanged = { [weak self] in self?.mini.refreshFromNowPlaying() }
        V1NowPlaying.shared.onTogglePlay = { [weak p] in p?.togglePlayback() }
        V1NowPlaying.shared.onNextTrack = { [weak p] in p?.playNextTrack() }
        playerVC = p
        return p
    }

    // MARK: - 播放页（子控制器 + 同一棵视图树里的形变）

    private let player = V1Player()
    /// 玻璃材质强度：1 = 系统默认（奶白），0.78 ≈ AM 那种半透膜
    private var V1GlassStrength: CGFloat = 0.78
    private var morphDim = UIView()
    private var morphGlass: UIVisualEffectView?
    private var morphGlassClear: UIVisualEffectView?
    private let morphSurface = UIImageView()
    private let morphCover = UIImageView()

    // MARK: AM-DOWN-65（T1′）：mini 原始内容随玻璃顶部飞行
    //   T1（页面 label 迁移）已整体退场：删除 T1FlightSave / t1FlightActive / t1FlightSave /
    //   txLayer / txTitle / txArtist —— 飞行主体改为**原始 mini 实例本身**（player 的子视图 mini）。
    private var morphP: CGFloat = 0
    private var playerChild: V1PlayerController?
    private var morphBusy = false
    /// 切歌背景跟随（SEARCH-04 切歌背景不更新）：形变进行中收到的封面先存这里，落位后再写，
    ///   避免动画中途「换图」。用独立标志区分「没有待处理」与「待处理为 nil（无封面）」。
    private var pendingTrackCover: UIImage?
    private var hasPendingTrackCover = false
    /// 迷你条被按下放大中：这期间不改它的 frame，形变才不会被布局重置
    private var boxPressing = false

    /// 形变容器的三层：封面模糊背景 / 28% 压暗 / 玻璃。
    /// 在 viewDidLoad 里建好，因为收起状态它就是迷你条本身，不能等到第一次打开才建。
    private func setupMorphLayers() {
        player.clipsToBounds = true
        player.backgroundColor = .clear

        morphSurface.contentMode = .scaleAspectFill
        morphSurface.clipsToBounds = true
        morphSurface.backgroundColor = .clear
        player.addSubview(morphSurface)

        morphDim.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        morphDim.isUserInteractionEnabled = false
        player.addSubview(morphDim)

        let glass: UIVisualEffectView
        if #available(iOS 26.0, *) {
            let ge = UIGlassEffect(style: .regular)
            glass = UIVisualEffectView(effect: ge)
        } else {
            glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
        }
        glass.isUserInteractionEnabled = false
        player.addSubview(glass)
        morphGlass = glass

        // 只用一层玻璃：清透那层已删除（双层叠在一起会像「玻璃上又压了一个迷你条」）

        // 触摸/菜单都挂在容器上：容器就是迷你条，玻璃和内容是一个元素
        player.onTouchDown = { [weak self] in self?.growBox(true) }
        player.onTouchUp = { [weak self] in self?.growBox(false) }
        player.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapBarBox)))
    }

    /// 诊断：把转场 + accessory 的实际状态打一行日志（只读，不改行为）
    private func logTransition(_ tag: String) {
        let host = accessory.hostView
        let hostFrame = host.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)),\(Int($0.frame.width)),\(Int($0.frame.height))" } ?? "nil"
        let panel = "\(Int(player.frame.minX)),\(Int(player.frame.minY)),\(Int(player.frame.width)),\(Int(player.frame.height))"
        let barR = barRectInRoot()
        let bar = "\(Int(barR.minX)),\(Int(barR.minY)),\(Int(barR.width)),\(Int(barR.height))"
        let line = String(format: "[T] %@ %@ p=%.2f panel=%@ bar=%@ accHidden=%@ host=%@ win=%@ miniHidden=%@ miniA=%.2f playerA=%.2f",
                          tag, transition.statsLine, morphP, panel, bar,
                          accessory.isHidden ? "1" : "0", hostFrame,
                          (host?.window != nil) ? "1" : "0",
                          accessory.mini.isHidden ? "1" : "0",
                          accessory.mini.alpha, player.alpha)
        NSLog(line)
        c2Write(line)
    }

    /// 打开前先量一次系统 accessory 的真实几何（隐藏之后就拿不到了）
    private func captureAccessoryGeometry() {
        accessory.captureGeometry(in: view)
    }

    /// 迷你条的静止矩形（根视图坐标）：优先用系统 accessory 的**新鲜**几何；
    /// 过期历史值只在“容器不可见、无视觉影响”的场景使用（布局兜底），否则回退旧算法。
    private func barRectInRoot() -> CGRect {
        if let r = accessory.barRect { return r }
        return fallbackBarRect()
    }

    /// accessory 拿不到时的兜底（旧算法）
    private func fallbackBarRect() -> CGRect {
        let h: CGFloat = 56
        let bottom = min(tabBar.frame.minY, view.bounds.height) - 8
        // 和主页「常听艺人」卡片的宽度对齐：左右各留 20
        let w = max(0, view.bounds.width - 40)
        return CGRect(x: 20, y: bottom - h, width: w, height: h)
    }

    /// 收起态（p≈0）：容器就是迷你条本身
    private func layoutBar(p: CGFloat) {
        if littleT > 0.001 && !boxPressing { applyLittle(littleT); return }
        if boxPressing {
            // 放大期间只把内部各层跟随容器尺寸，不动容器本身
            morphSurface.frame = player.bounds
            morphDim.frame = player.bounds
            morphGlass?.frame = player.bounds
            mini.frame = player.bounds
            return
        }
        let bar = barRectInRoot()
        if p <= 0.0005 {
            player.frame = bar
            player.layer.cornerRadius = bar.height / 2
            mini.frame = CGRect(origin: .zero, size: bar.size)
            // 静止态各层归位：只有磨砂玻璃可见（frame 也要摆，否则启动时玻璃是 0 尺寸 = 看不见）
            morphSurface.frame = player.bounds
            morphDim.frame = player.bounds
            morphGlass?.frame = player.bounds
            morphGlass?.alpha = 1
            morphGlassClear?.alpha = 0
            morphDim.alpha = 0
            morphSurface.alpha = 0
            mini.alpha = 1
        }
        view.bringSubviewToFront(player)     // 容器要压住标签页内容，否则条被首页卡片盖住
    }

    /// 按下放大 / 抬起回弹：改容器 frame，并把每一层同步成新尺寸
    private func growBox(_ down: Bool) {
        guard morphP <= 0.0005 else { return }
        boxPressing = down
        let rest = barRectInRoot()
        let target = down
            ? rest.insetBy(dx: -rest.width * 0.025, dy: -rest.height * 0.025)
            : rest
        let apply = {
            self.player.frame = target
            self.applyInnerFrames()
        }
        if down {
            UIView.animate(withDuration: 0.16, delay: 0, options: [.allowUserInteraction, .curveEaseOut], animations: apply)
        } else {
            UIView.animate(withDuration: 0.26, delay: 0, usingSpringWithDamping: 0.72,
                           initialSpringVelocity: 0.5, options: [.allowUserInteraction], animations: apply)
        }
    }

    /// 容器的每一层都跟随容器尺寸（玻璃尤其重要，它是 UIVisualEffectView，不跟 transform）
    private func applyInnerFrames() {
        morphSurface.frame = player.bounds
        morphDim.frame = player.bounds
        morphGlass?.frame = player.bounds
        mini.frame = player.bounds
    }

    @objc private func tapBarBox() {
        if morphP <= 0.0005 { openNowPlaying() }
    }

    // MARK: - littleplayer（miniplayer 收成小药丸，沉进底栏）

    /// 0 = miniplayer（全宽条），1 = littleplayer（小药丸）
    private var littleT: CGFloat = 0
    private var littleLink: CADisplayLink?
    private var littleStartTime: CFTimeInterval = 0
    private var littleFrom: CGFloat = 0
    private var littleTo: CGFloat = 0
    private var littleDuration: CFTimeInterval = 0.20
    /// 收起用 ease-out（起手就动），还原用 smoothstep
    private var littleEaseOut = true
    /// 小药丸的静止矩形：宽度只够封面 + 歌名
    private func littleRestRect() -> CGRect {
        // AM 实测：收起后药丸宽 ≈ 230pt（屏幕宽 55%）、高 44pt
        let w = view.bounds.width * 0.55
        let h: CGFloat = 44
        // 系统收起后的底栏那一排在真机上量到中线 860pt（tabBar.frame.midY 是 870.5，系统收起时 frame 不变），
        // 所以这里按「midY - 10.5」对齐；数值来自 2026-11-20 真机截图实测。
        let midY = tabBar.frame.midY - 10.5
        return CGRect(x: (view.bounds.width - w) / 2, y: midY - h / 2, width: w, height: h)
    }

    private func smooth(_ u: CGFloat) -> CGFloat { u * u * (3 - 2 * u) }

    /// 三段：①往右收（下一首键先被裁掉）②平移到屏幕中心 ③下移沉进底栏
    private func applyLittle(_ t: CGFloat) {
        guard morphP <= 0.0005, !morphBusy else { return }
        littleT = min(1, max(0, t))
        let bar = barRectInRoot()
        let end = littleRestRect()
        // 尺寸先收、位置后落：大部分时间胶囊还在底栏上方，避免和系统底栏叠成一坨；
        // 等系统底栏收得差不多了，胶囊最后再沉进那一排。还原是反过来（先抬起来再放大）。
        let sizeS = min(1, littleT / 0.60)
        let posS = max(0, (littleT - 0.55) / 0.45)
        let w = bar.width + (end.width - bar.width) * sizeS
        let h = bar.height + (end.height - bar.height) * sizeS
        let x = (view.bounds.width - w) / 2
        let y = bar.minY + (end.minY - bar.minY) * posS
        player.frame = CGRect(x: x, y: y, width: w, height: h)
        player.layer.cornerRadius = h / 2
        // 内容按新宽度重排（标题截断、播放键被挤到右边缘），同时收掉下一首键
        mini.frame = player.bounds
        mini.setLittle(littleT)
        morphSurface.frame = player.bounds
        morphDim.frame = player.bounds
        morphGlass?.frame = player.bounds
    }

    /// HUD 用的页面偏移
    private var lastPageY: CGFloat = 0

    /// 页面滚动：滑过一小段距离才触发（像 AM 那样先判断“滑到一定距离”）
    private func handlePageScroll(_ y: CGFloat) {
        lastPageY = y
        if accessory.isInstalled { return }   // 上了 accessory 之后，收缩由系统负责
        guard morphP <= 0.0005, !morphBusy else { return }
        // 实测：系统底栏在 pageY≈63 开始收（慢滚量的），属于状态切换，不是跟手
        let trigger: CGFloat = 63
        if y >= trigger, littleT < 0.999 {
            setLittleCollapsed(true)
        } else if y < trigger - 30, littleT > 0.001 {   // 滑回去到 33 以下才还原
            setLittleCollapsed(false)
        }
    }

    private func setLittleCollapsed(_ collapsed: Bool, animated: Bool = true) {
        let target: CGFloat = collapsed ? 1 : 0
        if abs(littleT - target) < 0.001 { return }
        littleLink?.invalidate(); littleLink = nil
        guard animated else { littleT = target; applyLittle(target); return }
        littleFrom = littleT
        littleTo = target
        littleEaseOut = collapsed
        littleStartTime = CACurrentMediaTime()
        hudLittleStart = littleStartTime
        littleDuration = collapsed ? 0.20 : 0.24   // 不走全局慢放，速度才有参照
        let link = CADisplayLink(target: self, selector: #selector(stepLittle(_:)))
        link.add(to: .main, forMode: .common)
        littleLink = link
    }

    @objc private func stepLittle(_ link: CADisplayLink) {
        let u = min(1, (CACurrentMediaTime() - littleStartTime) / littleDuration)
        littleT = littleFrom + (littleTo - littleFrom) * CGFloat(u)
        applyLittle(littleT)
        // 收着的时候保持跟随（系统底栏自己在动），完全展开后停掉
        if u >= 1 && littleT <= 0.0001 {
            link.invalidate(); littleLink = nil
        }
    }

    /// little 状态下如果系统底栏还在动，也要跟着走
    private func keepLittleTracking() {
        if littleLink == nil && littleT > 0.0001 {
            littleStartTime = CACurrentMediaTime() - littleDuration
            littleFrom = littleT; littleTo = littleT
            let link = CADisplayLink(target: self, selector: #selector(stepLittle(_:)))
            link.add(to: .main, forMode: .common)
            littleLink = link
        }
    }

    private func ensurePlayerChild() -> V1PlayerController {
        if let p = playerChild { return p }
        let p = V1PlayerController()
        // 2026-12-01：这条路径以前没接 onPlaybackChanged —— 从歌手页/迷你条起播时
        //   迷你条的 ▶/❚❚ 不会跟着变（openNowPlaying 那条路径才接了）
        p.onPlaybackChanged = { [weak self] in
            self?.mini.refreshFromNowPlaying()
            self?.accessory.refreshContent()
        }
        addChild(p)
        p.view.frame = view.bounds
        p.view.autoresizingMask = []
        p.view.isHidden = true
        view.addSubview(p.view)
        p.didMove(toParent: self)

        player.addSubview(p.view)     // 页面在盒子里，被盒子裁切

        // 唯一的那张封面：从迷你条缩略图移动到播放页封面位置
        morphCover.contentMode = .scaleAspectFill
        morphCover.clipsToBounds = true
        morphCover.layer.cornerRadius = 8
        morphCover.layer.cornerCurve = .continuous
        t1Wrapper.addSubview(morphCover)     // P1′：飞行封面随整页一起平移（否则交接首帧会跳）

        // AM-DOWN-65：T1 的过渡文字层（txLayer/txTitle/txArtist）已删除——
        //   飞行主体是 player 里那个原始 mini，不再需要额外的文字载体。

        // 下拉收起 / 点一下拉手收起
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePlayerPan(_:)))
        p.view.addGestureRecognizer(pan)
        // P1′：旧手势（morph 进度条）停用，改挂独立整页平移手势
        pan.isEnabled = false
        let t1 = UIPanGestureRecognizer(target: self, action: #selector(t1HandlePan(_:)))
        t1.maximumNumberOfTouches = 1
        let gate = T1PanGate()                 // 独立 delegate：不动既有 simultaneous 规则
        gate.owner = self
        t1.delegate = gate
        t1PanGate = gate
        p.view.addGestureRecognizer(t1)
        t1Pan = t1
        // 进度条/音量条的横向拖动优先于「下拉收起」，否则在条上起手会被父级 pan 抢走
        if let pg = playerChild?.page {
            t1.require(toFail: pg.progressPan)
            t1.require(toFail: pg.volumePan)
        }
        p.page.onCollapse = { [weak self] in self?.t1TapClose() }        // P1′：点击收起改走 p 渲染器（0.30s）
        // SEARCH-04 切歌背景不更新：新封面到手就同步背景（与 prepareOpenContent 同一条表达式）
        p.onArtworkChanged = { [weak self] image in self?.applyTrackBackdrop(cover: image) }

        playerChild = p
        return p
    }

    // P0.5 临时诊断（-v1-p0，验完删）
    private var p0On: Bool { ProcessInfo.processInfo.arguments.contains("-v1-p0") }
    private func p0Doc(_ n: String) -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent(n)
    }
    /// C2 诊断落盘（-v1-p0 时启用）：真机 syslog 抓不到时用文件取证
    private func c2Write(_ line: String) {
        guard p0On, let u = p0Doc("c2.txt"), let d = (line + "\n").data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(d); try? h.close() }
        else { try? d.write(to: u) }
    }
    private func p0Rects(_ tag: String) {
        guard p0On else { return }
        let bar = barRectInRoot()
        let acc = accessory.hostView.map { view.convert($0.bounds, from: $0) } ?? .zero
        let accCover = view.convert(accessory.mini.coverBounds, from: accessory.mini)
        let fly = view.convert(morphCover.bounds, from: morphCover)
        let txt = "[\(tag)] bar=\(bar) acc=\(acc) accCover=\(accCover) box=\(player.frame) fly=\(fly) p=\(morphP) playerA=\(player.alpha) accHidden=\(accessory.isHidden)\n"
        if let u = p0Doc("p05.txt"), let d = txt.data(using: .utf8) {
            if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(d); try? h.close() } else { try? d.write(to: u) }
        }
    }
    private func p0Shot(_ n: String) {
        guard p0On else { return }
        let img = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        if let u = p0Doc("p05-\(n).png"), let d = img.pngData() { try? d.write(to: u) }
    }

    /// AM-DOWN-91：迷你条 / 胶囊上的播放键——按需创建播放页（不弹页），然后真正播放/暂停。
    private func barTogglePlay() {
        ensurePlayerChild().toggleFromBar()
    }
    /// AM-DOWN-91：迷你条上的下一首——按需创建播放页，再切歌（队列只有一首时用最近播放兜底）。
    private func barNext() {
        ensurePlayerChild().nextFromBar()
    }

    // MARK: 手机遥控（局域网被遥控，V1RemoteServer 调用）
    func remotePlayPause() { barTogglePlay() }
    func remoteNextTrack() { barNext() }
    func remotePrevTrack() { ensurePlayerChild().remotePrevTrack() }
    func remotePlayPath(_ p: String) {
        let tracks = (LibraryStore.shared.librarySnapshot()["tracks"] as? [[String: Any]]) ?? []
        guard let t = tracks.first(where: { (($0["path"] as? String) ?? "") == p }) else {
            V1Toast.show("资料库里找不到这首歌")
            return
        }
        let norm = V1SongNorm.norm(t)
        V1PendingSong.shared.song = norm
        V1PendingSong.shared.queue = [norm]
        playPendingInBackground()
    }

    /// 2026-12-01：只起播、不弹播放页（从歌手页/专辑页点歌时用；用户要求留在原页面）
    /// 插播：把歌插到当前播放的下一首
    func insertNext(song: [String: Any]) {
        ensurePlayerChild().insertNextSong(V1SongNorm.norm(song))
        V1Toast.show("已插播到下一首")
    }

    func appendPlaybackQueue(_ songs: [[String: Any]]) {
        playerChild?.appendQueueSongs(songs)
    }

    func playPendingInBackground() {
        let child = ensurePlayerChild()
        child.prepareForOpen()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.mini.refreshFromNowPlaying()
        }
    }

    /// 硬规则：打开任何页面之前，先把播放页收起（播放页是唯一压在玻璃之上的页面）
    func ensurePlayerCollapsedForNavigation() {
        if playerChild != nil, morphP > 0.02 {
            closePlayer()
        }
    }

    /// 硬规则：玻璃（底栏 / 迷你条 / 顶栏按钮）永远在内容页之上，且始终可交互
    func bringGlassChromeToFront() {
        view.bringSubviewToFront(player)
        view.bringSubviewToFront(tabBar)
    }

    func openNowPlaying() {
        guard transition.phase == .idle || transition.phase == .open else { return }
        guard transition.phase != .open else { return }

        logTransition("open-begin")
        // 打开时一律回到 opening 几何，别沿用上一轮收起的临时状态
        usingClosingGeometry = false
        holdCoverVisible = false
        closingSnapshot = nil
        // 几何：优先本次真实采集；采不到才用带 fallback 标记的历史值
        transitionSnapshot = accessory.snapshot(in: view) ?? accessory.fallbackSnapshot(in: view, bar: fallbackBarRect())

        // 交接：accessory 让位给形变容器（C1 诊断 -v1-c1keepacc 时跳过）
        if !V1C1.keepAcc { accessory.setHidden(true) }
        player.alpha = 1

        // 从小药丸打开：先还原成整条，封面起点才对
        littleLink?.invalidate(); littleLink = nil
        if littleT > 0.001 { littleT = 0; layoutBar(p: 0) }
        mini.transform = .identity
        player.transform = .identity
        boxPressing = false

        transition.beginOpen(duration: morphDurationOverride ?? 0.5)
        logTransition("open-after-begin")

        // 看门狗：只兜「一直停在 opening」的情况。
        //   注意不能写成 phase != .open——那样会把正在收起的动画误判成失败并打断，
        //   结果就是收起结束后入口反而没了。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            if self.transition.phase == .opening && self.accessory.isHidden {
                self.logTransition("watchdog-fire")
            NSLog("[M4] watchdog: open did not settle, restoring accessory")
                self.accessory.setHidden(false)
                self.player.alpha = 0
                self.morphP = 0
                self.transition.cancel()
                self.layoutBar(p: 0)
                self.resetTransitionText()    // AM-DOWN-50：展开失败时清掉过渡文字层
            }
        }

        // 失败保护：动画没真正起来，就把入口还回去，不能永久藏掉迷你条
        if transition.phase != .opening && transition.phase != .open {
            NSLog("[M4] openNowPlaying aborted, restoring accessory")
            accessory.setHidden(false)
            player.alpha = 0
            morphP = 0
            layoutBar(p: 0)
            resetTransitionText()             // AM-DOWN-50：展开未起来时清掉过渡文字层
        }
    }

    func closePlayer() {
        guard playerChild != nil else { return }
        // C2：收起只允许从 .open 起手。进行中重复点击直接忽略，
        //   避免第二次点击中途重采几何、重建 closingGeometry
        guard transition.phase == .open else {
            let line = "[C2] close ignored phase=\(transition.phase.rawValue) \(transition.statsLine)"
            NSLog(line)
            c2Write(line)
            return
        }
        logTransition("close-begin")
        // 收起几何：在任何显隐/布局变化之前采集，整段动画只读这一份
        if V1ForceFallbackDiag {
            // 诊断：先把当前真实几何写进历史缓存，模拟“本次采集失败、退到历史值”的真实场景；
            //   否则连 bar 都只能用公式条，测的就不是封面坐标而是整条几何。
            accessory.captureGeometry(in: view)
        }
        let snap = closeSnapshotForClose()
        if snap.isFallback {
            // 诊断：确认 fallback 的封面矩形没退回“条左上角”
            let real = view.convert(accessory.mini.coverView.bounds, from: accessory.mini.coverView)
            let dx = abs(snap.coverStart.minX - real.minX)
            let dy = abs(snap.coverStart.minY - real.minY)
            let dw = abs(snap.coverStart.maxX - real.maxX)
            let dh = abs(snap.coverStart.maxY - real.maxY)
            let line = String(format: "[COVER] FORCED-fallback coverStart=(%.2f,%.2f,%.2f,%.2f) realAccessoryCover=(%.2f,%.2f,%.2f,%.2f) d=(%.3f,%.3f,%.3f,%.3f) forced=%@",
                              snap.coverStart.minX, snap.coverStart.minY, snap.coverStart.width, snap.coverStart.height,
                              real.minX, real.minY, real.width, real.height, dx, dy, dw, dh,
                              V1ForceFallbackDiag ? "1" : "0")
            NSLog(line); c2Write(line)
        }
        closingSnapshot = snap
        closingGeometry = V1CloseGeometry(W: snap.W, H: snap.H, bar: snap.bar,
                                          coverStart: snap.coverStart,
                                          screenScale: view.traitCollection.displayScale,
                                          coverOpenScale: playerChild?.page.effectiveCoverScale ?? 1)
        // 终点断言：q=1 的面板必须精确等于 bar（纯计算，和后续动画无关）
        if let geo = closingGeometry {
            let end = V1CloseMath.state(q: 1, geo: geo).panelFrame
            let err = abs(end.minX - snap.bar.minX) + abs(end.minY - snap.bar.minY)
                + abs(end.width - snap.bar.width) + abs(end.height - snap.bar.height)
            let assertLine = String(format: "[C2] q=1 assert panel=%.2f,%.2f,%.2f,%.2f bar=%.2f,%.2f,%.2f,%.2f err=%.4f fallback=%@",
                                    end.minX, end.minY, end.width, end.height,
                                    snap.bar.minX, snap.bar.minY, snap.bar.width, snap.bar.height,
                                    err, snap.isFallback ? "1" : "0")
            NSLog(assertLine)
            c2Write(assertLine)
        }
        closeLogMark = 0
        usingClosingGeometry = true
        holdCoverVisible = true
        // VIS-01 修复：按钮收起也必须进入「飞行封面」模式。
        // 手势路径在 handlePlayerPan(.began) 里会调 beginCoverFlight()，把页面自带封面藏起来；
        // 按钮路径此前没有这一步，导致 page.cover（固定尺寸、清晰）与 morphCover（飞行）同时可见 = 双封面。
        beginCoverFlight()
        let closeDur: TimeInterval = {
            if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-closedur=") }),
               let v = Double(a.replacingOccurrences(of: "-v1-closedur=", with: "")) { return v }
            return V1CloseMath.closeDuration(from: 0)
        }()
        transition.beginClose(duration: closeDur)
        resetCoverHandoffState()           // C3：本次转场的封面状态（必须在 beginClose 之后，序号才含 +2）
        c4ResetFrames()                    // C4.1 诊断：只保留本次收起的数据
        logTransition("close-after-begin")
    }

    /// C2：收起几何的唯一来源。
    /// 优先级：① 本次真实采集 ② 打开时采集、且根视图尺寸仍匹配的快照 ③ 公式兜底。
    /// 过期（尺寸不符）或非法的快照一律不采用，避免 q=1 落到错误的 bar 上。
    private func closeSnapshotForClose() -> V1GeometrySnapshot {
        if let s = accessory.snapshot(in: view),
           V1CloseMath.isValid(s.bar), V1CloseMath.isValid(s.coverStart),
           abs(s.W - view.bounds.width) < 1, abs(s.H - view.bounds.height) < 1 {
            return s
        }
        if !V1ForceFallbackDiag,
           let t = transitionSnapshot,
           abs(t.W - view.bounds.width) < 1, abs(t.H - view.bounds.height) < 1,
           V1CloseMath.isValid(t.bar), V1CloseMath.isValid(t.coverStart) {
            NSLog("[C2] close geometry: opening snapshot reused")
            return t
        }
        NSLog("[C2] close geometry: formula fallback")
        return accessory.fallbackSnapshot(in: view, bar: fallbackBarRect())
    }

    /// 诊断：等收起真正结束（closeQ==1 且 idle）再回调。
    /// 不用固定时长估算——真实收尾会被掉帧拖长，固定时长会让「快重开」测不到点上。
    private func whenCloseSettled(_ body: @escaping () -> Void) {
        if transition.phase == .idle, transition.closeQ >= 0.999 {
            body()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.whenCloseSettled(body)
        }
    }

    /// 打开前的播放页准备（原 openNowPlaying 里的那段，行为不变）
    private func prepareOpenContent() {
        let vc = ensurePlayerChild()
        vc.prepareForOpen()
        vc.view.isHidden = false
        V1NowPlaying.shared.primeCover()
        let openingCover = V1NowPlaying.shared.cover
            ?? mini.coverImageForTransition
            ?? vc.page.artwork
            ?? V1Placeholder.cover
        vc.page.artwork = openingCover
        applyPlayerBackdrop(cover: openingCover, forceSurface: true)
        vc.page.setBackgroundHidden(true)
        // Step1：展开期间页面自身封面必须隐藏，只让 morphCover 显示飞行封面
        //   （否则页面封面会带着暂停态 0.73 与父层缩放提前露出来，交接帧再突变）
        vc.page.setCoverHidden(true)
        vc.page.setCoverScaleEnabled(false, animated: false)

        applyMorph(0)
        view.layoutIfNeeded()
        p0Rects("open-morph0"); p0Shot("B-after")
        beginCoverFlight()
    }

    // MARK: - 播放页背景来源（自定义照片 / 纯色 / 封面模糊）
    /// 与 `V1PlayerPage.backdrop` 的 didSet **同一优先级**，两边口径必须一致：
    ///   ① 自定义照片（原图，不模糊） ② 纯黑/深灰 ③ 默认：封面模糊
    private func playerBackdropSource(cover: UIImage?)
        -> (image: UIImage?, color: UIColor?, isCustom: Bool) {
        if let custom = V1CustomBG.playerBackdropImage() { return (custom, nil, true) }
        let mode = UserDefaults.standard.string(forKey: "v1.pref.playerbg") ?? "封面模糊"
        if mode == "纯黑" { return (nil, .black, false) }
        if mode == "深灰" { return (nil, UIColor(white: 0.08, alpha: 1), false) }
        return (V1Backdrop.shared.image(cover: cover), nil, false)
    }

    /// 把播放页背景同时写进「页面」和「根层可见图层（morphSurface）」。
    ///   展开态真正可见的是 morphSurface（apply() 每帧强制隐藏页面自己的背景），
    ///   而 morphSurface 之前只认 V1Backdrop —— 这就是设置里选了照片却不生效的原因。
    private func applyPlayerBackdrop(cover: UIImage?, forceSurface: Bool) {
        guard let child = playerChild else { return }
        let src = playerBackdropSource(cover: cover)
        child.page.backdrop = src.image
        if let color = src.color {
            morphSurface.image = nil
            morphSurface.backgroundColor = color
            return
        }
        morphSurface.backgroundColor = .clear
        guard forceSurface || morphP > 0.0005 else { return }
        // 自定义照片按原图显示（与页面口径一致）；默认路径仍是封面模糊
        morphSurface.image = src.isCustom ? src.image : src.image?.v1DominantBlurred()
    }

    // MARK: - 切歌背景跟随（SEARCH-04：切歌时背景不更新）
    /// 新封面到手：形变进行中就排队，落位后再写（动画中途换图会看见一下跳）。
    private func applyTrackBackdrop(cover: UIImage?) {
        guard playerChild != nil else { return }
        if morphBusy {
            pendingTrackCover = cover
            hasPendingTrackCover = true
            return
        }
        commitTrackBackdrop(cover: cover)
    }

    /// 写入背景：**逐字照抄 prepareOpenContent 的两条表达式**，不引入第二套算法。
    ///   · page.backdrop didSet 内部做一次模糊 + applyTone()（文字明暗跟随背景）；
    ///   · morphSurface 是展开态真正可见的那层（apply() 每帧强制隐藏页面自己的背景）。
    private func commitTrackBackdrop(cover: UIImage?) {
        // 完全收起时根层不可见，下次打开会由 prepareOpenContent 重算，省掉一次模糊
        applyPlayerBackdrop(cover: cover, forceSurface: false)
    }

    /// 形变收尾时把排队中的封面写进去
    private func flushPendingTrackBackdrop() {
        guard hasPendingTrackCover else { return }
        hasPendingTrackCover = false
        let cover = pendingTrackCover
        pendingTrackCover = nil
        commitTrackBackdrop(cover: cover)
    }

    /// 时间 → 进度：展开线性，收起用 coverage 反解（与原来的 morphTick 完全一致）
    private func morphProgress(raw: CGFloat, from: CGFloat, to: CGFloat) -> CGFloat {
        let t = 1 - pow(1 - raw, V1MorphEaseOut)
        if to >= from {
            return from + (to - from) * t
        } else {
            let cov = 1 - morphHeight(t)
            let pc = inverseMorphHeight(cov)
            return to + (from - to) * pc
        }
    }

    /// 唯一的收尾入口：按钮关、拉手关、手势关都走这里
    /// iOS 16+：`supportedInterfaceOrientations` 随播放页状态动态变化后必须显式通知系统，
    ///   否则系统仍按缓存的旧 mask（.portrait）拒绝旋转 —— 表现为「播放页展不开横屏」。
    private func refreshOrientationGate() {
        if #available(iOS 16.0, *) { setNeedsUpdateOfSupportedInterfaceOrientations() }
    }

    private func finalizeTransition(at end: CGFloat) {
        dumpHandoff("before-finalize")
        if end >= 0.999 {
            // 完全展开：accessory 保持隐藏，飞行封面让位给页面封面
            // Step1 顺序：①先让页面封面的最终 transform 落定（暂停态 0.73，尊重设计）
            //   ②把封面放回页面并强制布局，让它的几何=最终几何
            //   ③确认几何与飞行封面终点一致后，同一事务内显示页面封面 + 隐藏飞行封面
            // 关掉隐式动画：否则页面封面会从旧几何（356@32,101）动画到 259.9，露出一帧大封面
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerChild?.page.setCoverScaleEnabled(true, animated: false)
            playerChild?.page.setCoverHidden(false)
            view.layoutIfNeeded()
            // 页面内部可能给封面挂了动画（重排/缩放），这里直接落定，避免露出一帧 356 的大封面
            playerChild?.page.probeCoverView.layer.removeAllAnimations()
            CATransaction.commit()
            if let child = playerChild {
                let pageRect = child.page.probeCoverFrameInWindow
                let flyRect = view.convert(morphCover.bounds, from: morphCover)
                NSLog("[HANDOFF-FIX] page=%@ fly=%@ match=%d",
                      NSCoder.string(for: pageRect), NSCoder.string(for: flyRect),
                      abs(pageRect.minX - flyRect.minX) < 1 && abs(pageRect.minY - flyRect.minY) < 1
                        && abs(pageRect.width - flyRect.width) < 1 ? 1 : 0)
            }
            player.alpha = 1
            if !V1C1.keepAcc { accessory.setHidden(true) }
            holdCoverVisible = false
            morphCover.isHidden = true
            usingClosingGeometry = false
            view.layoutIfNeeded()
            flushPendingTrackBackdrop()        // 展开期间收到的切歌请求在这里落位
            refreshOrientationGate()           // 完全展开 → 允许横屏，通知系统重算 mask
            V1C1Harness.shared.pageDidOpen()   // C1 诊断：仅在此分支（end>=0.999）
            dumpHandoff("after-finalize")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.dumpHandoff("settle-50ms")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.dumpHandoff("stable")
            }
            return
        }

        logTransition("finalize(0)-begin")
        morphP = 0
        refreshOrientationGate()               // 已收起 → 回到竖屏锁，通知系统重算 mask
        playerChild?.page.setCoverHidden(false)
        playerChild?.view?.isHidden = true
        mini.setCoverVisible(true)
        mini.alpha = 1
        mini.refreshFromNowPlaying()
        accessory.refreshContent()
        p0Rects("close-before-handoff"); p0ShotRaw("D1-before-handoff")

        // ① 让系统 accessory 显示并排好版
        accessory.setHidden(false)
        view.layoutIfNeeded()
        accessory.hostView?.superview?.layoutIfNeeded()

        // ② 同一个 runloop 内立刻撤掉容器（留到下一轮会出现「两层玻璃叠一帧」= 白闪）
        player.alpha = 0
        holdCoverVisible = false
        morphCover.isHidden = true
        p0Rects("close-after-handoff"); p0ShotRaw("D2-after-handoff")
        logTransition("finalize(0)-done")

        // ③ 兜底：0.25 秒后再确认入口可见。
        //    P0.4：安排任务时捕获本次收起的转场序号；执行时序号必须仍然是同一次转场。
        //    期间若已经开始新的展开/收起，这个任务就是过期的 —— 只允许退出，不许再动界面，
        //    否则会把新展开中已经隐藏的 accessory 强行放出来（双层 MiniPlayer = R5）。
        let fallbackGeneration = transition.currentGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            guard self.transition.isCurrent(generation: fallbackGeneration) else {
                let line = "[P0.4] post-close fallback skipped: stale gen=\(fallbackGeneration) now=\(self.transition.currentGeneration) phase=\(self.transition.phase.rawValue)"
                NSLog(line); self.c2Write(line)
                return
            }
            guard self.transition.phase != .opening else {
                let line = "[P0.4] post-close fallback skipped: new open in flight gen=\(fallbackGeneration)"
                NSLog(line); self.c2Write(line)
                return
            }
            let line = "[P0.4] post-close fallback run gen=\(fallbackGeneration) accHidden=\(self.accessory.isHidden ? 1 : 0)"
            NSLog(line); self.c2Write(line)
            if self.accessory.isHidden {
                NSLog("[M4] post-close: accessory still hidden, forcing visible")
                self.accessory.setHidden(false)
            }
            self.usingClosingGeometry = false
        }
    }

    /// 不强制刷新屏幕的快照：用来检查真实的交接中间帧（有没有空白/缺图）
    private func p0ShotRaw(_ n: String) {
        guard p0On else { return }
        let img = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
        }
        if let u = p0Doc("p0-\(n).png"), let d = img.pngData() { try? d.write(to: u) }
    }

    /// 封面交接：页面封面当占位先藏起来，由「移动的那一张」负责飞
    private func beginCoverFlight() {
        guard let c = playerChild else { return }
        // 用「迷你条现在那张封面」作为起点图：播放页的 artwork 在首次打开时可能还没加载出来，
        //   直接取页面封面会导致封面瞬间消失
        morphCover.image = mini.coverImageForTransition ?? c.page.artwork
        if morphCover.image == nil { morphCover.image = V1NowPlaying.shared.cover }
        morphCover.isHidden = false
        view.bringSubviewToFront(morphCover)
        mini.setCoverVisible(false)
        c.page.setCoverHidden(true)
    }

    @objc private func handlePlayerPan(_ g: UIPanGestureRecognizer) {
        guard playerChild != nil else { return }
        if view.bounds.width > view.bounds.height { return }   // 横屏禁止下拉
        let H = max(1, view.bounds.height)
        switch g.state {
        case .began:
            // C2 安全隔离：按钮收起走 q 体系，旧手势只懂 p 体系，收起期间禁止接管
            // （接管会拿 openP/1 当起点，瞬间跳回展开位置；完整 q 手势接入留 C5）
            guard transition.direction == .open else { return }
            // 动画进行中也允许接管：停掉 link，保留当前进度
            playerChild?.page.setBackgroundHidden(true)
            closingSnapshot = accessory.snapshot(in: view) ?? accessory.fallbackSnapshot(in: view, bar: fallbackBarRect())
            usingClosingGeometry = true
            holdCoverVisible = true
            transition.beginDrag()
            if transition.phase == .dragging { beginCoverFlight() }
        case .changed:
            transition.updateDrag(translationY: g.translation(in: view).y, height: H)
        case .ended, .cancelled:
            transition.endDrag(translationY: g.translation(in: view).y,
                               velocityY: g.velocity(in: view).y, height: H)
        default: break
        }
    }

    private func piecewise(_ x: CGFloat, _ pts: [(CGFloat, CGFloat)]) -> CGFloat { return smooth(x, pts) }

    /// 单调三次插值（Fritsch–Carlson）：速度连续、不会过冲。
    /// 分段线性在每个节点会有速度突变（观感就是「抖一下」），所以这里换成平滑曲线。
    /// 背景不透明度：0.5 处恰好 0.1（一半时间只走到一成），之后陡升，末端收平。
    /// 两段在 0.5 处数值与斜率都相等（f'=0.4），不会打顿。
    /// 播放页背景不透明度：从 AM 录屏里用「主页粉色被压掉的趋势」拟合出来的实测曲线
    /// （每帧把画面和「点按前主页」「最终播放页」做最小二乘，解出混合比例）。
    /// 背景显影在 p_end = 0.242 内完成，之后恒为 1（SEARCH-04 P1 交接方案）。
    /// 形状 = smoothstep(p / 0.242)；p≥0.242 与 p=1 的值均为 1，终态与冻结基线一致。
    private func surfaceAlpha(_ p: CGFloat) -> CGFloat {
        let x = max(0, min(1, p / 0.242))
        return x * x * (3 - 2 * x)
    }

    private func smooth(_ x: CGFloat, _ pts: [(CGFloat, CGFloat)]) -> CGFloat {
        let n = pts.count
        if n == 0 { return 0 }
        if n == 1 { return pts[0].1 }
        if x <= pts[0].0 { return pts[0].1 }
        if x >= pts[n-1].0 { return pts[n-1].1 }
        var d = [CGFloat](repeating: 0, count: n-1)
        for i in 0..<(n-1) {
            let dx = pts[i+1].0 - pts[i].0
            d[i] = dx == 0 ? 0 : (pts[i+1].1 - pts[i].1) / dx
        }
        var m = [CGFloat](repeating: 0, count: n)
        m[0] = d[0]; m[n-1] = d[n-2]
        for i in 1..<(n-1) {
            if d[i-1] * d[i] <= 0 { m[i] = 0 }
            else { m[i] = (d[i-1] + d[i]) / 2 }
        }
        for i in 0..<(n-1) {
            if d[i] == 0 { m[i] = 0; m[i+1] = 0; continue }
            let a = m[i] / d[i], b = m[i+1] / d[i]
            let s = a*a + b*b
            if s > 9 {
                let t = 3 / s.squareRoot()
                m[i] = t * a * d[i]
                m[i+1] = t * b * d[i]
            }
        }
        var k = 0
        while k < n-1 && x > pts[k+1].0 { k += 1 }
        let x0 = pts[k].0, x1 = pts[k+1].0
        let y0 = pts[k].1, y1 = pts[k+1].1
        let h = x1 - x0
        let t = (x - x0) / h
        let t2 = t*t, t3 = t2*t
        let h00 = 2*t3 - 3*t2 + 1
        let h10 = t3 - 2*t2 + t
        let h01 = -2*t3 + 3*t2
        let h11 = t3 - t2
        return h00*y0 + h10*h*m[k] + h01*y1 + h11*h*m[k+1]
    }

    private func piecewiseLinear(_ x: CGFloat, _ pts: [(CGFloat, CGFloat)]) -> CGFloat {
        if pts.isEmpty { return 0 }
        if x <= pts[0].0 { return pts[0].1 }
        for i in 1..<pts.count {
            let (x0, y0) = pts[i-1], (x1, y1) = pts[i]
            if x <= x1 { return y0 + (y1 - y0) * ((x - x0) / max(0.0001, x1 - x0)) }
        }
        return pts[pts.count-1].1
    }

    // MARK: AM-DOWN-65（T1′）每帧文字/顶部内容驱动
    //   目标：原始 miniPlayer 的 title/artist/play/next 作为**原始 mini 内容**，
    //         随玻璃顶部一起向上飞走并消失；播放页自己的 title/artist 独立淡入。
    //   原则：几何与 alpha 全部是**方向无关标量 h** 的纯函数
    //         ⇒ 展开(p 0→1)、收起(p 1→0)、手势中断反向共用同一状态，可逆。
    //   明确不做：不迁移页面 label（T1 已退场）、不缩放字号、不新建容器/控件、不动封面（仍由 morphCover 飞）。
    private func updateTransitionText(_: CGFloat) {   // p 不参与：h 由实时几何算，两方向同一式
        guard let child = playerChild else { return }
        let page = child.page

        // ① 归一化标量 h = (panelH − barH) / (H − barH)
        //    panelH 取容器实时高度：两种方向都经由本函数，所以 h 只需要这一处定义。
        let bar = barRectInRoot()
        let H = max(1, view.bounds.height)
        let barH = max(1, bar.height)
        let panelH = player.bounds.height
        let h = max(0, min(1, (panelH - barH) / max(1, H - barH)))

        // ② 轨迹（AM-DOWN-62）：宽度/高度恒定 ⇒ 不缩放、不重排，只改原点。
        //    终点 safeTop + 34：页面拉手底边 = safeTop + 32.5（V1PlayerPage.swift:274），再留 1.5pt。
        //    起手 h=0 时 rootTop = bar.minY、x = 0，与 layoutBar(p:0) 写下的矩形逐点重合。
        let safeTop = view.window?.safeAreaInsets.top ?? view.safeAreaInsets.top
        let terminalTop = safeTop + 34
        // AM-DOWN-87（几何锚定）：胶囊一旦接管可见容器（t1AccPreShown，u≥0.68），容器可见顶就恒为
        //   bar.minY（系统胶囊顶）。此时把用于轨迹的 h 视为 0 ⇒ rootTop = bar.minY，
        //   文字随之固定在「胶囊可见顶 + 7 pt」（7 pt 由 texts.centerY 的内边距保证）。
        //   只影响位置；h 仍按原样用于 mini.alpha / 层级 / 页面文字曲线（下方代码未改）。
        //   ⚠️ 必须同时判 t1TapActive：t1AccPreShown 只在下一轮 t1StartPClose 才复位，
        //   收起结束后它仍是 true；若只用它，紧接着的「展开」会把内容钉死在条里（破坏 T1′ 飞出）。
        //   t1TapActive 仅在收起事务期间为真（2499 置真 / 2619 收尾置假）⇒ 展开恒为 false。
        let hEff = (t1TapActive && t1AccPreShown) ? CGFloat(0) : h
        // AM-DOWN-88（贴住可见顶）：收起方向让内容**贴着容器可见顶**运动 —— 面板阶段可见顶就是
        //   盒子顶 boxTop = bar.minY·(1 − hEff)，文字在 mini 内垂直居中 ⇒ 文字顶 = rootTop + 7 pt。
        //   于是整个可见期间「文字顶 − 可见顶」恒为 7 pt（不再有 60–90 pt 的初值再收敛）。
        //   展开方向（t1TapActive == false）完全保持 T1′ 原轨迹（bar.minY + (terminalTop−bar.minY)·h）。
        let rootTop = t1TapActive
            ? bar.minY * (1 - hEff)
            : bar.minY + (terminalTop - bar.minY) * hEff
        let wo = t1Wrapper.frame.origin
        mini.frame = CGRect(x: (player.bounds.width - bar.width) / 2,
                            y: rootTop - wo.y - player.frame.minY,
                            width: bar.width,
                            height: barH)

        // ③ alpha（AM-DOWN-64 A′）：start 由页面自身 pageAlpha 曲线反算，不硬编码 0.4717。
        //    makeMorphState 里 st.pageAlpha = min(1, max(0, (p − 0.03) / 0.10))
        //    ⇒ 页面完全不透明的那个 p = 0.03 + 0.10，对应 h = morphHeight(p) 就是窗口起点。
        //    这样「交叉窗口内 pageViewAlpha ≡ 1」是恒等式而非巧合。
        let pageAlphaFullP: CGFloat = 0.03 + 0.10
        let start = morphHeight(pageAlphaFullP)
        let end: CGFloat = 0.90
        let x = max(0, min(1, (h - start) / max(0.0001, end - start)))
        let g = x * x * (3 - 2 * x)              // smoothstep：两端斜率为 0，值域 0…1
        let miniAlpha = 1 - g
        mini.alpha = miniAlpha

        // ④ 层级：player 子序本来是 … glass → mini → playerVC.view，页面在 mini 之上。
        //    内容可见期间必须置顶，否则被页面盖住 → 整段飞行看不见；
        //    退出后（alpha≈0）放回页面之下，恢复原层级。
        if miniAlpha > 0.001 {
            if player.subviews.last !== mini { player.bringSubviewToFront(mini) }
        } else if (player.subviews.firstIndex(of: mini) ?? 0)
                    > (player.subviews.firstIndex(of: child.view) ?? Int.max) {
            player.insertSubview(mini, belowSubview: child.view)
        }

        // ⑤ 播放页文字：自身 alpha = g；真正上屏的可见度还要再乘页面视图自身 alpha
        //    （展开 st.pageAlpha / 收起同一条曲线，均在 4591 定义）。两者都不改。
        page.transitionTitleLabel.alpha = g
        page.transitionArtistLabel.alpha = g
    }

    /// AM-DOWN-48：收尾/中断复位——隐藏过渡层并恢复两套原文字的 alpha
    /// AM-DOWN-65：T1 的迁回/清账已删除（不再有所有权迁移），本函数的复位职责不变：
    ///   把 mini 文字 alpha 与落位终态复位。四个调用点保持原样（2628 / 3080 / 4012 / 4023）。
    private func resetTransitionText() {
        mini.transitionTextStack.alpha = 1
        mini.applyTextLanding(progress: 0)   // 保留 AM-DOWN-42/44 的终态复位（非活动代码路径仍有效）
    }

    /// 计算：给定进度 p，算出完整形变状态。纯函数（只读 view.bounds / 条矩形 / 封面矩形）
    private func makeMorphState(_ progress: CGFloat) -> V1MorphState {
        var st = V1MorphState()
        let p = max(0, min(1, progress))
        st.p = p
        let snap = usingClosingGeometry ? (closingSnapshot ?? transitionSnapshot) : transitionSnapshot
        let W = snap?.W ?? view.bounds.width
        let H = snap?.H ?? view.bounds.height
        let bar = snap?.bar ?? barRectInRoot()

        // 盒子
        let hRatio = morphHeight(p)
        let wRatio = piecewise(p, [(0, 0), (0.04, 0.55), (0.14, 0.80), (0.26, 0.94), (0.46, 0.97), (1, 1)])
        let boxH = bar.height + (H - bar.height) * hRatio
        let boxW = bar.width + (W - bar.width) * wRatio
        let bottom = bar.maxY + (H - bar.maxY) * hRatio
        st.boxFrame = CGRect(x: (W - boxW) / 2, y: bottom - boxH, width: boxW, height: boxH)

        // 迷你条内容贴在容器底部，随进度淡出
        st.miniFrame = CGRect(x: 0, y: boxH - bar.height, width: boxW, height: bar.height)
        // 条内容只在与条尺寸接近的最后 6% 内出现（放大会在还很大的面板里显形）
        let miniRamp: CGFloat = 0.06
        st.miniAlpha = max(0, min(1, 1 - p / miniRamp))
        st.miniOnTop = p < miniRamp

        // 圆角：胶囊 → 28..55 → 0
        let rCapsule = min(boxH, boxW) / 2
        let rK = max(0, min(1, p / 0.10))
        let rGrow = min(rCapsule, 28 + (55 - 28) * (rK * rK * (3 - 2 * rK)))
        let rTail = max(0, min(1, (p - 0.90) / 0.10))
        let rTailS = rTail * rTail * (3 - 2 * rTail)
        st.boxRadius = rGrow * (1 - rTailS)

        // 背景 / 压暗 / 玻璃
        st.surfaceAlpha = surfaceAlpha(p)
        st.dimAlpha = 0.28 * surfaceAlpha(p)
        // 玻璃与背景在同一窗口内同步交接（SEARCH-04 P1 交接方案）。
        //   glassAlpha = 1 − smoothstep(p / 0.242)：p=0 时为 1（贴合迷你条），p≥0.242 为 0（终态与基线一致）。
        let handoverX = max(0, min(1, p / 0.242))
        let handoverS = handoverX * handoverX * (3 - 2 * handoverX)
        st.glassAlpha = 1 - handoverS
        st.glassClearAlpha = 0

        // 播放页在盒子坐标系里上移 + 开头淡入
        let rise = piecewise(p, [(0, 0.62), (0.10, 0.42), (0.20, 0.30), (0.30, 0.22),
                                 (0.52, 0.10), (0.75, 0.03), (1, 0)])
        st.pageFrame = CGRect(x: -st.boxFrame.minX, y: -st.boxFrame.minY + H * rise, width: W, height: H)
        st.pageAlpha = min(1, max(0, (p - 0.03) / 0.10))

        // 封面：幂次衰减解析曲线
        let kPower: CGFloat = 4.4
        let decay = pow(max(0, 1 - p), kPower)
        // 起点优先用系统封面的真实矩形；只有在从未采集到的情况下才回退到旧公式
        let startC = snap?.coverStart ?? accessory.coverRect
            ?? CGRect(x: bar.minX + 12, y: bar.midY - 17, width: 34, height: 34)
        // 对齐 AM：页面封面已从 0.84W 改成 W-64（356pt），飞行封面的终点必须同步；
        //   另外暂停态打开时页面封面是缩小的（0.73），飞行封面也要落到同一个尺寸上，
        //   否则落位那一帧会从 356 硬跳到 260。中心保持不变。
        // 页面封面的横/纵布局在两套公式下位置不同（竖屏居中、横屏靠左 0.095W），
        //   飞行封面必须落在同一个中心，否则横屏会出现「两个封面」（页面一个、飞行一个错位）。
        let isLandscape = W > H
        let pageCoverW: CGFloat = isLandscape ? 0.36 * W : (W - 64)
        let pageCoverX: CGFloat = isLandscape ? 0.095 * W : (W - pageCoverW) / 2
        let pageCoverY: CGFloat = isLandscape ? 0.117 * H : 0.111 * H
        let coverScaleNow = playerChild?.page.effectiveCoverScale ?? 1
        let coverSide = pageCoverW * coverScaleNow
        let target = CGRect(x: pageCoverX + (pageCoverW - coverSide) / 2,
                            y: pageCoverY + (pageCoverW - coverSide) / 2,
                            width: coverSide, height: coverSide)
        let cw = target.width + (startC.width - target.width) * decay
        let cx = target.minX + (startC.minX - target.minX) * decay
        let cy = target.minY + (startC.minY - target.minY) * decay
        if p <= 0.0005 {
            st.coverFrame = startC
        } else if p >= 0.9995 {
            st.coverFrame = target
        } else {
            st.coverFrame = CGRect(x: cx, y: cy, width: cw, height: cw)
        }
        st.coverRadius = 7 + (10 - 7) * min(1, max(0, p))
        st.coverHidden = p <= 0.0005
        return st
    }

    /// 应用：把状态写进 UIKit。顺序和原来完全一致（层级顺序会影响观感）
    private func apply(_ st: V1MorphState, to child: V1PlayerController) {
        // 每一帧都强制：没完全展开就绝不允许播放页自己那层不透明背景出现
        child.page.setBackgroundHidden(true)
        morphP = st.p

        player.frame = st.boxFrame
        view.bringSubviewToFront(player)
        // AM-DOWN-65：mini 的几何/alpha/层级改由 updateTransitionText 独占驱动
        //   （makeMorphState 仍会算出 miniFrame/miniAlpha/miniOnTop 三个字段，冻结区不改，此处不再消费）
        player.isHidden = false
        player.isUserInteractionEnabled = true
        player.layer.cornerRadius = st.boxRadius
        player.layer.cornerCurve = .continuous

        morphSurface.frame = player.bounds
        morphDim.frame = player.bounds
        morphDim.alpha = st.dimAlpha
        morphGlass?.frame = player.bounds
        morphGlassClear?.frame = player.bounds
        morphSurface.alpha = st.surfaceAlpha

        morphGlass?.alpha = st.glassAlpha
        morphGlassClear?.alpha = st.glassClearAlpha
        morphGlass?.layer.cornerRadius = st.boxRadius
        morphGlass?.layer.cornerCurve = .continuous
        morphGlass?.clipsToBounds = true
        morphGlassClear?.layer.cornerRadius = st.boxRadius
        morphGlassClear?.layer.cornerCurve = .continuous
        morphGlassClear?.clipsToBounds = true

        child.view.frame = st.pageFrame
        child.view.alpha = st.pageAlpha

        morphCover.frame = st.coverFrame
        morphCover.layer.cornerRadius = st.coverRadius
        // 收起交接期间不允许提前隐藏：等 accessory 真正接管后再由 finalize 关掉
        morphCover.isHidden = st.coverHidden && !holdCoverVisible
        if view.subviews.last !== morphCover { view.bringSubviewToFront(morphCover) }
        recordProbe(st.p, child: child)
    }

    private func applyMorph(_ progress: CGFloat) {
        guard let child = playerChild else { return }
        apply(makeMorphState(progress), to: child)
    }

    // MARK: - C2：独立收起渲染（不碰展开曲线、不碰 morphP、不碰玻璃层）

    /// 收起每帧入口：几何在 closePlayer 起手时冻结，这里只读，绝不重新采集
    private func applyCloseFrame(_ q: CGFloat) {
        guard let child = playerChild, let geo = closingGeometry else { return }
        // C4.1：只认最外层调用采样；重入（例如 C3 接管里的 mini.layoutIfNeeded 触发的布局重放）
        //   不采样、不调度落盘，保证样本只对应真实 tick 的入口。
        let outermost = !c4InFrame
        if outermost { c4InFrame = true }
        defer { if outermost { c4InFrame = false } }
        if outermost { c4RecordFrame(q) }

        let st = V1CloseMath.state(q: q, geo: geo)
        applyClose(st, to: child)
        logCloseSample(st, bar: geo.bar)
        noteCloseCoverFrame(q)            // C3：q≥0.92 触发封面接管 / q=1 判定放弃
        // 诊断：在 q≈0.5 处强制刷新屏幕后截图，用来核对收起中间帧真的画出来了
        if !midCloseShotDone, q >= 0.5,
           ProcessInfo.processInfo.arguments.contains("-v1-shotmid") {
            midCloseShotDone = true
            p0Shot("mid-close")
        }
        c3ShotIfNeeded(q)
    }
    private var midCloseShotDone = false

    /// 把 V1CloseState 写进 UIKit。顺序与展开的 apply 保持一致的层级关系。
    private func applyClose(_ st: V1CloseState, to child: V1PlayerController) {
        // 收起全程都不允许播放页自己的不透明背景翻出来
        child.page.setBackgroundHidden(true)

        player.frame = st.panelFrame
        player.layer.cornerRadius = st.panelRadius
        player.layer.cornerCurve = .continuous
        player.isHidden = false
        player.isUserInteractionEnabled = true
        view.bringSubviewToFront(player)

        // C4.1：收起最后一段把「模糊封面底 + 28% 压暗」交叉成「玻璃」，
        //   让末帧与 accessory 同材质。g 是 q 的纯函数（写死窗口），不新增状态机。
        //   注意：不使用 V1CloseState.glassAlpha（C1 的常量占位 1），那会让玻璃第一帧就显形。
        let g = c4GlassProgress(st.q)
        morphSurface.frame = player.bounds
        morphDim.frame = player.bounds
        morphDim.alpha = 0.28 * (1 - g)
        morphGlass?.frame = player.bounds
        morphSurface.alpha = 1 - g
        morphGlass?.alpha = g
        morphGlass?.layer.cornerRadius = st.panelRadius

        // 播放页：尺寸保持根视图大小（和展开一致），靠面板裁切；内容按 q 下移 + 淡出
        let W = closingGeometry?.W ?? view.bounds.width
        let H = closingGeometry?.H ?? view.bounds.height
        child.view.frame = CGRect(x: -st.panelFrame.minX,
                                  y: -st.panelFrame.minY + st.contentOffsetY,
                                  width: W, height: H)
        child.view.alpha = st.contentAlpha

        // 条内容：q 0.82→0.97 淡入
        mini.frame = player.bounds
        mini.alpha = st.barContentAlpha

        // 封面：q 0.78 落到条封面位置并冻结。
        // C3：可见性由 coverOwner 决定。转场结束后（phase != .closing）不再改可见性，
        //   防止迟到的重复 q=1 回调把已经交给 accessory 的封面又复活（不动 applyCloseFrame 的入口行为）。
        morphCover.frame = st.coverFrame
        morphCover.layer.cornerRadius = st.coverRadius
        if transition.phase == .closing {
            morphCover.isHidden = (coverOwner == .container && !accessory.isHidden)
        }
        if view.subviews.last !== morphCover { view.bringSubviewToFront(morphCover) }
    }

    // MARK: - C3：封面所有权交接

    /// 显示比例：不写死 3.0
    private var coverScale: CGFloat {
        let s = view.traitCollection.displayScale
        return s < 0.01 ? UIScreen.main.scale : s
    }

    private func c3Log(_ line: String) {
        NSLog(line)
        c2Write(line)
    }

    /// 关闭起手时重置本次转场的封面状态（在 beginClose 之后调用，拿到含 +2 的序号）
    private func resetCoverHandoffState() {
        coverOwner = .flying
        coverHandoffAttempts = 0
        coverHandoffGaveUp = false
        coverHandoffGiveUpLogged = false
        coverHandoffWaitLogged = false
        coverHandoffLastAttemptQ = -1
        coverHandoffGeneration = transition.currentGeneration
        let s = coverScale
        morphCover.layer.contentsScale = s
        mini.coverView.layer.contentsScale = s
        c3Log(String(format: "[COVER] reset gen=%d scale=%.3f owner=flying", coverHandoffGeneration, Double(s)))
    }

    /// 每帧的封面状态机：q≥0.92 启动一次重试阶梯；q=1 时若仍未接管则判定放弃
    private func noteCloseCoverFrame(_ q: CGFloat) {
        guard coverOwner == .flying, !coverHandoffGaveUp else { return }
        let isFinal = q >= 0.9995

        // 闸门：q≥0.92 之后进入等待；只有真实容器状态到位（条内容 alpha 已满）才消耗尝试，
        //   不满足就打一行等待日志、不浪费次数。这直接对应 B2：mini.alpha 是 C1 的 0.82→0.97
        //   淡入，q=0.92 处只有 0.667，硬判必失败。
        if q >= 0.92, mini.alpha >= 0.999 {
            let remaining = 3 - coverHandoffAttempts
            // 给 q=1 的同步收尾留一次：q<1 时最多用掉 2 次，保证最后一帧还有一次机会
            // 同一帧的布局重放会用同一个 q 再进来一次 → 必须跳过，否则一次重放就白烧一条命
            if remaining > 0, (isFinal || remaining > 1), q > coverHandoffLastAttemptQ + 5e-4 {
                coverHandoffLastAttemptQ = q
                runCoverHandoffAttempt(coverHandoffAttempts + 1, q: q)
            }
        } else if q >= 0.92, !coverHandoffWaitLogged {
            coverHandoffWaitLogged = true
            c3Log(String(format: "[COVER] waiting: q=%.3f miniA=%.3f (需要 ≥0.999 才尝试) gen=%d",
                         Double(q), Double(mini.alpha), coverHandoffGeneration))
        }

        // q=1：上面的尝试已经跑过；仍失败才放弃，绝不“先 give-up 再尝试”
        if isFinal, coverOwner == .flying, !coverHandoffGiveUpLogged {
            coverHandoffGiveUpLogged = true
            coverHandoffGaveUp = true
            c3Log("[COVER] give-up, flying cover retained after \(coverHandoffAttempts) attempt(s) \(transition.statsLine)")
        }
    }

    /// 一次接管尝试：准备 → 校验 → 切换/回滚，全部在同一个同步段内完成
    private func runCoverHandoffAttempt(_ n: Int, q: CGFloat) {
        // 只读身份校验（用的是现有 transition.generation，没有第二套计数器）。
        // 本版重试已改为逐帧驱动、无任何异步任务，这道检查是防御性的，不参与调度。
        guard transition.isCurrent(generation: coverHandoffGeneration) else {
            c3Log("[COVER] attempt \(n) dropped: stale gen=\(coverHandoffGeneration) now=\(transition.currentGeneration)")
            return
        }
        guard transition.phase == .closing else { return }
        guard coverOwner == .flying, !coverHandoffGaveUp else { return }
        coverHandoffAttempts = n

        // ① 准备：显示容器封面 + 统一 contentsScale + 把 mini 的布局落到当前面板尺寸。
        //   最后一步必须做：applyClose 只改了 mini.frame，封面子视图的 frame 还是上一帧布局的结果，
        //   不立刻布局就会拿旧位置去比第 7 项（实测 q=1 时差 0.67~3.0pt）。
        //   这里只驱动布局，不修改任何封面几何。
        let s = coverScale
        mini.setCoverVisible(true)
        mini.coverView.layer.contentsScale = s
        morphCover.layer.contentsScale = s
        mini.layoutIfNeeded()

        // ② 只读校验
        var results = V1CoverHandoffValidator.validate(player: player,
                                                       mini: mini,
                                                       containerCover: mini.coverView,
                                                       flyingCover: morphCover,
                                                       root: view)
        if let forced = c3ForcedFailIndex, forced >= 1, forced <= 7 {
            for i in results.indices where results[i].idx == forced {
                results[i].ok = false
                results[i].detail += " [forced-fail]"
            }
        }
        let failed = results.filter { !$0.ok }

        // ③ 判定：同一同步段内切换或回滚，中间状态不会被单独渲染
        if failed.isEmpty {
            // 诊断：本次成功尝试的七项完整结果（逐项，只读）
            for r in results {
                c3Log("[COVER] check #\(r.idx) \(r.name) ok=\(r.ok ? 1 : 0) \(r.detail)")
            }
            let flyRect = view.convert(morphCover.bounds, from: morphCover)
            let boxRect = view.convert(mini.coverView.bounds, from: mini.coverView)
            c3Log(String(format: "[COVER] success-ctx owner=%@->container miniA=%.3f scaleFly=%.3f scaleBox=%.3f flyRect=(%.2f,%.2f,%.2f,%.2f) boxRect=(%.2f,%.2f,%.2f,%.2f) q=%.4f attempt=%d",
                         coverOwner.rawValue, mini.alpha,
                         morphCover.layer.contentsScale, mini.coverView.layer.contentsScale,
                         flyRect.minX, flyRect.minY, flyRect.width, flyRect.height,
                         boxRect.minX, boxRect.minY, boxRect.width, boxRect.height,
                         Double(q), n))
            coverOwner = .container
            // P2b：此处不再隐藏飞行封面；由 finalizeTransition 收起分支在 accessory 显示后同帧隐藏（否则约 1 帧空窗）
            logCoverState("after-handoff")
            c3Log(String(format: "[COVER] handoff success attempt=%d q=%.3f miniA=%.3f scale=%.3f fly=(%.1f,%.1f,%.1f,%.1f) box≈ coverStart (%.1f,%.1f,%.1f,%.1f) gen=%d",
                         n, Double(q), Double(mini.alpha), Double(s),
                         morphCover.frame.minX, morphCover.frame.minY, morphCover.frame.width, morphCover.frame.height,
                         closingSnapshot?.coverStart.minX ?? 0, closingSnapshot?.coverStart.minY ?? 0,
                         closingSnapshot?.coverStart.width ?? 0, closingSnapshot?.coverStart.height ?? 0,
                         coverHandoffGeneration))
        } else {
            mini.setCoverVisible(false)          // 回滚
            coverOwner = .flying
            let brief = failed.map { "#\($0.idx) \($0.name) [\($0.detail)]" }.joined(separator: " | ")
            c3Log(String(format: "[COVER] attempt %d failed: q=%.3f miniA=%.3f ", n, Double(q), Double(mini.alpha)) + brief)
        }
    }

    /// 诊断：一行只读状态（归属 / 可见性 / 尝试数 / 两张封面根视图矩形 / alpha）
    private func logCoverState(_ tag: String) {
        let fly = view.convert(morphCover.bounds, from: morphCover)
        let box = view.convert(mini.coverView.bounds, from: mini.coverView)
        let f = { (v: CGFloat) in String(format: "%.2f", Double(v)) }
        c3Log("[COVER] state \(tag) owner=\(coverOwner.rawValue)"
              + " flyHidden=\(morphCover.isHidden ? 1 : 0) boxHidden=\(mini.coverView.isHidden ? 1 : 0)"
              + " boxAlpha=\(f(mini.coverView.alpha)) attempts=\(coverHandoffAttempts) miniA=\(f(mini.alpha))"
              + " flyRect=(\(f(fly.minX)),\(f(fly.minY)),\(f(fly.width)),\(f(fly.height)))"
              + " boxRect=(\(f(box.minX)),\(f(box.minY)),\(f(box.width)),\(f(box.height)))"
              + " gen=\(coverHandoffGeneration) \(transition.statsLine)")
    }

    // MARK: - C4.1：玻璃交叉进度 + 诊断采样

    /// 玻璃交叉进度：0 = 模糊封面底主导，1 = 玻璃主导。q 的纯函数，两端 C¹ 连续。
    private func c4GlassProgress(_ q: CGFloat) -> CGFloat {
        let span = max(0.0001, c4GlassEnd - c4GlassStart)
        let t = min(1, max(0, (q - c4GlassStart) / span))
        return t * t * (3 - 2 * t)
    }

    /// 诊断：清空本次收起的采样（closePlayer 起手与落盘后各调用一次）
    private func c4ResetFrames() {
        c4Samples.removeAll(keepingCapacity: true)
        c4LastQ = 0
        c4FinishT = nil
        c4FlushScheduled = false
        c4InFrame = false
    }

    /// 诊断：入口采样（只写内存，绝不在这里做文件 I/O）。
    /// q == 1 只能来自 tick 的 clamp：第一次是 tick 的 applyClose?(1)（记 t_finish），
    /// 第二次是 finish() 内的 applyClose?(1)（确认 finish 已执行后才调度落盘）。
    private func c4RecordFrame(_ q: CGFloat) {
        guard p0On else { return }
        let t = CACurrentMediaTime()
        if q >= 1 {
            if c4FinishT == nil {
                c4FinishT = t
            } else if !c4FlushScheduled {
                c4FlushScheduled = true
                DispatchQueue.main.async { [weak self] in self?.c4FlushFrames() }
            }
            return
        }
        guard q > c4LastQ + 1e-9 else { return }   // 布局重放重复同一 q → 丢弃
        c4LastQ = q
        c4Samples.append((t: t, q: q))
    }

    /// 诊断：收起结束后一次性落盘（交接帧提交之后的下一个 runloop）
    private func c4FlushFrames() {
        defer { c4ResetFrames() }
        guard p0On, let finish = c4FinishT, c4Samples.count >= 2 else { return }
        let n = c4Samples.count
        let last = c4Samples[n - 1]
        let prev = c4Samples[n - 2]
        c2Write(String(format: "[C4] frames n=%d q_prev=%.5f q_last=%.5f x=%.4f dPrev=%.2fms dFinal=%.2fms",
                       n, Double(prev.q), Double(last.q), Double(1 - last.q),
                       Double((last.t - prev.t) * 1000), Double((finish - last.t) * 1000)))
        for s in c4Samples.suffix(5) {
            c2Write(String(format: "[C4] frame t=%.4f q=%.5f", s.t, Double(s.q)))
        }
    }

    /// 诊断：按 q 定点截图（-v1-c3shot=0.20,0.40,0.60,0.78,0.90）
    private static var c3ShotTargets: [CGFloat]? = nil
    private var c3ShotDone: Set<CGFloat> = []

    private func c3ShotIfNeeded(_ q: CGFloat) {
        guard p0On else { return }
        if Self.c3ShotTargets == nil {
            guard let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-c3shot=") }) else {
                Self.c3ShotTargets = []
                return
            }
            let vals = a.replacingOccurrences(of: "-v1-c3shot=", with: "")
                .split(separator: ",").compactMap { Double($0) }.map { CGFloat($0) }
            Self.c3ShotTargets = vals
        }
        guard let targets = Self.c3ShotTargets else { return }
        for t in targets where q + 1e-6 >= t && !c3ShotDone.contains(t) {
            c3ShotDone.insert(t)
            p0Shot(String(format: "c3-q%.2f", Double(t)))
        }
    }

    /// 测试注入：强制第 N 项校验失败（只影响日志与判定，不改校验器）
    private var c3ForcedFailIndex: Int? {
        guard let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-c3fail=") }),
              let v = Int(a.replacingOccurrences(of: "-v1-c3fail=", with: "")) else { return nil }
        return v
    }

    /// C2：在 q = 0 / 0.25 / 0.5 / 0.75 / 1 各落一行几何日志（收起基线数据来源）
    private static let closeLogMarks: [CGFloat] = [0, 0.25, 0.5, 0.75, 1]
    private var closeLogMark = 0

    private func logCloseSample(_ st: V1CloseState, bar: CGRect) {
        let marks = Self.closeLogMarks
        while closeLogMark < marks.count, st.q + 1e-6 >= marks[closeLogMark] {
            let err = abs(st.panelFrame.minX - bar.minX) + abs(st.panelFrame.minY - bar.minY)
                + abs(st.panelFrame.width - bar.width) + abs(st.panelFrame.height - bar.height)
            let line = String(format: "[C2] sample q=%.2f panel=%.1f,%.1f,%.1f,%.1f bar=%.1f,%.1f,%.1f,%.1f err=%.3f rad=%.2f pageA=%.2f %@",
                              st.q, st.panelFrame.minX, st.panelFrame.minY, st.panelFrame.width, st.panelFrame.height,
                              bar.minX, bar.minY, bar.width, bar.height, err, st.panelRadius,
                              st.contentAlpha, transition.statsLine)
            NSLog(line)
            c2Write(line)
            closeLogMark += 1
        }
    }

    /// 调试：`-v1-morphdur=4` 把展开动画拉长，方便截图逐帧核对
    /// 时间→进度的 ease-out 指数：1 = 线性，2 ≈ 起手就有速度，末端收平
    private let V1MorphEaseOut: CGFloat = 1.0     // 1 = 线性，即 AM 实测时间轴（盒子按录屏量出来的节奏走）

    /// 面板高度曲线（AM 录屏逐帧实测，p = t/0.55）。展开和收回都靠这一条描述形状。
    private let morphHeightTable: [(CGFloat, CGFloat)] =
        [(0, 0), (0.03, 0.19), (0.06, 0.26), (0.09, 0.355),
         (0.12, 0.445), (0.15, 0.525), (0.18, 0.61), (0.21, 0.675),
         (0.24, 0.735), (0.27, 0.79), (0.30, 0.835), (0.335, 0.87),
         (0.365, 0.90), (0.395, 0.92), (0.455, 0.94), (0.576, 0.983),
         (0.667, 0.993), (0.79, 0.998), (1, 1.0)]

    private func morphHeight(_ p: CGFloat) -> CGFloat { piecewise(p, morphHeightTable) }

    /// 高度曲线的反函数（单调，二分就够准）：给一个覆盖率，返回对应的 p
    private func inverseMorphHeight(_ y: CGFloat) -> CGFloat {
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<26 {
            let mid = (lo + hi) / 2
            if morphHeight(mid) < y { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }
    private var morphDurationOverride: TimeInterval? {
        guard let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-morphdur=") }),
              let v = Double(a.replacingOccurrences(of: "-v1-morphdur=", with: "")) else { return nil }
        return v
    }
    /// 全局动画放慢倍数（调试用）：1 = 正常。改这个数就能把展开/收起/卡片整体调慢。
    private var morphSpeed: Double {
        if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-slowmo=") }),
           let v = Double(a.replacingOccurrences(of: "-v1-slowmo=", with: "")), v > 0 {
            return v
        }
        return V1SlowMotion
    }
    private let V1SlowMotion: Double = 1.0


}

/// 占位页：每个 tab 一个独立 VC（后面各自替换成真实页面）
final class V1PlaceholderController: UIViewController {
    private let pageTitle: String
    private let symbol: String
    private let showsSettings: Bool

    init(title: String, symbol: String, showsSettings: Bool = false) {
        self.pageTitle = title
        self.symbol = symbol
        self.showsSettings = showsSettings
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.systemBackground
        let icon = UIImageView(image: UIImage(systemName: symbol,
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 34, weight: .regular)))
        icon.tintColor = UIColor.tertiaryLabel
        let label = UILabel()
        label.text = pageTitle
        label.font = .systemFont(ofSize: 34, weight: .bold)
        label.textColor = .label
        let hint = UILabel()
        hint.text = "占位页：按钮和骨架已就位，内容后面填"
        hint.font = .systemFont(ofSize: 14)
        hint.textColor = UIColor.secondaryLabel
        let box = UIStackView(arrangedSubviews: [icon, label, hint])
        box.axis = .vertical
        box.spacing = 10
        box.alignment = .leading
        box.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(box)
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24),
            box.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            box.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
        ])

        if showsSettings {
            // 「我的」右上角设置入口：走导航 push（也支持弹 sheet，见 V1SettingsController）
            navigationItem.rightBarButtonItem = UIBarButtonItem(
                image: UIImage(systemName: "gearshape"),
                style: .plain, target: self, action: #selector(openSettings))
        }
    }

    @objc private func openSettings() {
        let s = V1SettingsController()
        navigationController?.pushViewController(s, animated: true)
    }
}

/// 设置页（占位）：分组列表，后面逐项接
/// 设置里的「音质偏好」→ DownloadQueue 的 quality 参数（320k / flac / 自动→320k）
func v1QualityPref() -> String {
    switch UserDefaults.standard.string(forKey: "v1.pref.quality") ?? "320k" {
    case "无损": return "flac"
    case "自动": return "320k"
    default: return "320k"
    }
}

final class V1SettingsController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private let backBtn = V1GlassBackButton()
    private let titleLabel = UILabel()

    private let qualityKey = "v1.pref.quality"
    private let lyricsKey = "v1.pref.lyrics"
    private let autoplayKey = "v1.pref.autoplay"
    private let appearanceKey = "v1.pref.appearance"

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)

        titleLabel.text = "设置"
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.textColor = .label
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)
        backBtn.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(backBtn)
        V1Nav.enableEdgeSwipe(self)
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.contentInset.bottom = 120
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            backBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            backBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            backBtn.widthAnchor.constraint(equalToConstant: 40),
            backBtn.heightAnchor.constraint(equalToConstant: 40),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            titleLabel.topAnchor.constraint(equalTo: backBtn.bottomAnchor, constant: 8),
            table.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadSourceItems()
        table.reloadData()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if ProcessInfo.processInfo.arguments.contains("-v1-demosettings") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.demoScrollToSourceSection() }
        }
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }

    /// 已导入的音源（SourceStore 的索引快照）
    private var sourceItems: [[String: Any]] = []

    /// 调试：滚到最底的音源分区（截图用）
    func demoScrollToSourceSection() {
        table.layoutIfNeeded()
        table.reloadData()
        table.layoutIfNeeded()
        let ip = IndexPath(row: 0, section: 5)
        table.scrollToRow(at: ip, at: .top, animated: false)
        NSLog("[SET] scroll size=\(table.contentSize) off=\(table.contentOffset) sections=\(sections.count) src=\(sourceItems.count) row=\(self.tableView(table, numberOfRowsInSection: 5))")
    }

    private func loadSourceItems() {
        sourceItems = SourceStore.shared.list()
    }

    private var platformAccounts: [(key: String, name: String)] {
        [("wy", "网易云音乐"), ("tx", "QQ音乐"), ("kw", "酷我音乐"), ("kg", "酷狗音乐")]
    }

    private var sections: [String] { ["播放", "下载", "外观", "数据", "关于", "音源", "账号"] }

    func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 4
        case 1: return 9
        case 2: return 4
        case 3: return 6
        case 4: return 6                              // 版本 / 开源许可 / 更新日志 / 设备标识 / 遥控电脑·安卓 / 手机遥控（被遥控）
        case 5: return 2 + sourceItems.count          // 导入本地 / 在线导入 / 已导入音源
        case 6: return platformAccounts.count         // 网易云 / QQ / 酷我 / 酷狗 账号
        default: return 2
        }
    }
    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { sections[section] }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        cell.backgroundColor = UIColor.secondarySystemGroupedBackground
        let d = UserDefaults.standard
        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            cell.textLabel?.text = "音质偏好"
            cell.detailTextLabel?.text = d.string(forKey: qualityKey) ?? "320k"
        case (0, 1):
            cell.textLabel?.text = "歌词显示"
            let sw = UISwitch()
            sw.isOn = d.object(forKey: lyricsKey) as? Bool ?? true
            sw.addTarget(self, action: #selector(toggleLyrics(_:)), for: .valueChanged)
            cell.accessoryView = sw
        case (0, 2):
            cell.textLabel?.text = "自动播放下一首"
            let sw = UISwitch()
            sw.isOn = d.object(forKey: autoplayKey) as? Bool ?? true
            sw.addTarget(self, action: #selector(toggleAutoplay(_:)), for: .valueChanged)
            cell.accessoryView = sw
        case (0, 3):
            cell.textLabel?.text = "后台播放"
            cell.detailTextLabel?.text = "独占（保证上岛）"
            let sw = UISwitch()
            sw.isOn = (d.object(forKey: AudioEngine.mixOthersKey) as? Bool) ?? false
            sw.addTarget(self, action: #selector(toggleBackgroundMix(_:)), for: .valueChanged)
            cell.accessoryView = sw
        case (1, 0):
            cell.textLabel?.text = "同时下载数"
            cell.detailTextLabel?.text = "\(d.object(forKey: "v1.dl.concurrency") as? Int ?? 3)"
        case (1, let row) where row >= 1:
            let titles = ["", "文件名格式", "嵌入封面", "嵌入歌词", "旁挂 .lrc", "歌词编码", "跳过已存在", "校验文件头", "锁定音质"]
            let keys = ["", "fileNameFmt", "embedCover", "embedLrc", "saveLrcFile", "lrcEncoding", "skipExisting", "verifyHeader", "lockQuality"]
            cell.textLabel?.text = titles[row]
            let snaps = DownloadSettings.shared.snapshot()
            if row == 1 {
                let f = (snaps["fileNameFmt"] as? String) ?? "artist-name"
                cell.detailTextLabel?.text = f == "artist-name" ? "歌手-歌名" : (f == "name-artist" ? "歌名-歌手" : "歌名")
            } else if row == 5 {
                let e = (snaps["lrcEncoding"] as? String) ?? "utf8"
                cell.detailTextLabel?.text = e == "gbk" ? "GBK" : "UTF-8"
            } else {
                let sw = UISwitch()
                sw.isOn = (snaps[keys[row]] as? Bool) ?? true
                sw.tag = row
                sw.addTarget(self, action: #selector(toggleDownloadSetting(_:)), for: .valueChanged)
                cell.accessoryView = sw
            }
        case (2, 0):
            cell.textLabel?.text = "主页背景"
            if V1CustomBG.hasPageBG { cell.detailTextLabel?.text = "图片" }
            else if V1CustomBG.color != nil { cell.detailTextLabel?.text = "纯色" }
            else { cell.detailTextLabel?.text = "默认" }
        case (2, 1):
            cell.textLabel?.text = "播放页背景"
            cell.detailTextLabel?.text = V1CustomBG.hasPlayerBG ? "图片" : "默认（封面模糊）"
        case (2, 2):
            cell.textLabel?.text = "外观"
            cell.detailTextLabel?.text = d.string(forKey: appearanceKey) ?? "深色"
        case (2, 3):
            cell.textLabel?.text = "节日效果"
            let nm = V1FestiveEffect.displayName(V1FestiveEffect.current)
            cell.detailTextLabel?.text = V1FestiveEffect.isManual ? nm : "自动 · " + nm
        case (3, 0):
            cell.textLabel?.text = "下载位置"
            cell.detailTextLabel?.text = "点击查看"
        case (3, 1):
            cell.textLabel?.text = "存储空间"
            cell.detailTextLabel?.text = "点击统计"
        case (3, 2):
            cell.textLabel?.text = "清除缓存"
            cell.detailTextLabel?.text = "流缓存/图片/网络"
        case (3, 3):
            cell.textLabel?.text = "清空资料库"
            cell.textLabel?.textColor = .systemRed
            cell.detailTextLabel?.text = "歌曲/收藏/歌单/下载"
        case (3, 4):
            cell.textLabel?.text = "流缓存"
            let st = (StreamCache.shared.stats() as? [String: Any]) ?? [:]
            let bytes = (st["bytes"] as? Int64) ?? 0
            let cnt = (st["count"] as? Int) ?? 0
            let mb = Double(bytes) / 1048576.0
            cell.detailTextLabel?.text = cnt == 0 ? "0 首" : String(format: "%d 首 · %.1f MB", cnt, mb)
        case (3, 5):
            cell.textLabel?.text = "缓存上限"
            let st = (StreamCache.shared.stats() as? [String: Any]) ?? [:]
            let maxBytes = (st["maxBytes"] as? Int64) ?? 0
            cell.detailTextLabel?.text = "\(maxBytes / 1048576) MB"
        case (5, 0):
            cell.textLabel?.text = "导入音源脚本…"
            cell.detailTextLabel?.text = "选 .js"
            cell.accessoryType = .disclosureIndicator
        case (5, 1):
            cell.textLabel?.text = "在线导入音源…"
            cell.detailTextLabel?.text = "粘贴链接"
            cell.accessoryType = .disclosureIndicator
        case (5, let row) where row >= 2:
            let it = sourceItems[row - 2]
            let name = (it["name"] as? String) ?? "音源"
            let ver = (it["version"] as? String) ?? ""
            let on = (it["enabled"] as? Bool) ?? true
            let verText = ver.isEmpty ? "" : (ver.lowercased().hasPrefix("v") ? " \(ver)" : " v\(ver)")
            cell.textLabel?.text = name + verText
            let sw = UISwitch()
            sw.isOn = on
            sw.tag = row - 2
            sw.addTarget(self, action: #selector(toggleSource(_:)), for: .valueChanged)
            cell.accessoryView = sw
            cell.detailTextLabel?.text = on ? "" : "已停用"
        case (6, let r):
            let acc = platformAccounts[r]
            cell.textLabel?.text = acc.name
            let saved = (d.dictionary(forKey: "v1.accounts") as? [String: String])?[acc.key] ?? ""
            // 不只看有没有存东西：要看到真正的登录态 cookie 才算已登录
            var loggedIn = false
            if !saved.isEmpty {
                switch acc.key {
                case "wy": loggedIn = saved.contains("MUSIC_U=")
                case "tx": loggedIn = saved.contains("qm_keyst=")
                default:   loggedIn = saved.range(of: "token=", options: .caseInsensitive) != nil
                    || saved.range(of: "uid=", options: .caseInsensitive) != nil
                }
            }
            cell.detailTextLabel?.text = loggedIn ? "已登录" : "未登录"
            cell.accessoryType = .disclosureIndicator
        default:
            if indexPath.row == 0 {
                cell.textLabel?.text = "版本"
                let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
                let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
                cell.detailTextLabel?.text = "\(v) (\(b))"
            } else if indexPath.row == 1 {
                cell.textLabel?.text = "开源许可"
            } else if indexPath.row == 2 {
                cell.textLabel?.text = "更新日志"
                cell.accessoryType = .disclosureIndicator
                let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
                cell.detailTextLabel?.text = "v\(v)"
            } else if indexPath.row == 3 {
                cell.textLabel?.text = "设备标识"
                let id = V1iOSUpdater.deviceID
                cell.detailTextLabel?.text = String(id.prefix(8)) + "…"
            } else if indexPath.row == 4 {
                cell.textLabel?.text = "遥控电脑 / 安卓"
                cell.detailTextLabel?.text = "填地址+配对码"
                cell.accessoryType = .disclosureIndicator
            } else {
                cell.textLabel?.text = "手机遥控（被遥控）"
                cell.detailTextLabel?.text = V1RemoteServer.shared.enabled ? "开 · 码 \(V1RemoteServer.shared.code)" : "关"
                cell.accessoryType = .disclosureIndicator
            }
        }
        return cell
    }

    private func promptPlatformLogin(_ row: Int) {
        let acc = platformAccounts[row]
        let saved = (UserDefaults.standard.dictionary(forKey: "v1.accounts") as? [String: String])?[acc.key] ?? ""
        var looksIn = false
        if !saved.isEmpty {
            if acc.key == "wy" { looksIn = saved.contains("MUSIC_U=") }
            else if acc.key == "tx" { looksIn = saved.contains("qm_keyst=") }
            else { looksIn = saved.range(of: "token=", options: .caseInsensitive) != nil
                || saved.range(of: "uid=", options: .caseInsensitive) != nil }
        }
        let a = UIAlertController(title: acc.name, message: looksIn ? "已登录（本机保存了凭据）" : "未登录",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "网页登录（推荐）", style: .default) { [weak self] _ in
            self?.openPlatformWebLogin(acc)
        })
        a.addAction(UIAlertAction(title: "粘贴 Cookie / Token（高级）", style: .default) { [weak self] _ in
            self?.promptPlatformCookie(acc, saved: saved)
        })
        if !saved.isEmpty {
            a.addAction(UIAlertAction(title: "退出登录", style: .destructive) { [weak self] _ in
                var dict = (UserDefaults.standard.dictionary(forKey: "v1.accounts") as? [String: String]) ?? [:]
                dict.removeValue(forKey: acc.key)
                UserDefaults.standard.set(dict, forKey: "v1.accounts")
                self?.table.reloadData()
                V1Toast.show("已退出\(acc.name)")
            })
        }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(a, animated: true)
    }

    private func openPlatformWebLogin(_ acc: (key: String, name: String)) {
        let url: String
        let domain: String
        let cookieName: String
        switch acc.key {
        case "wy": url = "https://music.163.com/#/login"; domain = "music.163.com"; cookieName = "MUSIC_U"
        case "tx": url = "https://y.qq.com/"; domain = "qq.com"; cookieName = "qm_keyst"
        case "kw": url = "https://www.kuwo.cn/"; domain = "kuwo.cn"; cookieName = ""
        default:   url = "https://www.kugou.com/"; domain = "kugou.com"; cookieName = ""
        }
        guard let u = URL(string: url) else { return }
        let vc = V1PlatformWebLoginController(key: acc.key, name: acc.name, url: u,
                                               domain: domain, cookieName: cookieName)
        vc.onSaved = { [weak self] in self?.table.reloadData() }
        let nav = UINavigationController(rootViewController: vc)
        nav.modalPresentationStyle = .pageSheet
        present(nav, animated: true)
    }

    private func promptPlatformCookie(_ acc: (key: String, name: String), saved: String) {
        let a = UIAlertController(title: "登录\(acc.name)",
                                  message: "粘贴 \(acc.name) 的 Cookie 或 Token（只保存在本机，用于个性化推荐）。留空保存 = 退出登录。",
                                  preferredStyle: .alert)
        a.addTextField { tf in
            tf.placeholder = "Cookie / Token"
            tf.text = saved
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
        }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        a.addAction(UIAlertAction(title: "保存", style: .default) { [weak self] _ in
            let v = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var dict = (UserDefaults.standard.dictionary(forKey: "v1.accounts") as? [String: String]) ?? [:]
            if v.isEmpty { dict.removeValue(forKey: acc.key) } else { dict[acc.key] = v }
            UserDefaults.standard.set(dict, forKey: "v1.accounts")
            self?.table.reloadData()
            V1Toast.show(v.isEmpty ? "已退出\(acc.name)" : "已保存\(acc.name)账号凭据")
        })
        present(a, animated: true)
    }

    /// 手机遥控（iOS 被遥控）：开/关、看地址+配对码、重置配对码
    private func remoteServerMenu() {
        let sv = V1RemoteServer.shared
        if !sv.enabled {
            let info = sv.setEnabled(true)
            let urls = (info["urls"] as? [String]) ?? []
            let msg = "同一 Wi-Fi 下，用手机/电脑浏览器打开下面地址，输入 6 位配对码：\n\n" + sv.code
                + "\n\n" + (urls.isEmpty ? "没有取到局域网地址（确认已连上 Wi-Fi）" : urls.joined(separator: "\n"))
            let a = UIAlertController(title: "手机遥控已开启", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "好", style: .cancel))
            present(a, animated: true)
        } else {
            let info = sv.info()
            let urls = (info["urls"] as? [String]) ?? []
            let msg = "配对码 \(sv.code)\n" + (urls.isEmpty ? "没有取到局域网地址" : urls.joined(separator: "\n"))
            let a = UIAlertController(title: "手机遥控（局域网）", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "关闭", style: .destructive) { [weak self] _ in
                _ = sv.setEnabled(false)
                self?.table.reloadData()
            })
            a.addAction(UIAlertAction(title: "重置配对码", style: .default) { [weak self] _ in
                _ = sv.regenCode()
                self?.table.reloadData()
            })
            a.addAction(UIAlertAction(title: "取消", style: .cancel))
            present(a, animated: true)
        }
        table.reloadData()
    }

    /// iOS 当遥控器：打开 Windows/安卓上「设置 → 手机遥控」提供的 /remote 页面（填地址 + 配对码）
    private func openRemoteDeviceControl() {
        let a = UIAlertController(title: "遥控电脑 / 安卓",
                                  message: "填电脑或安卓上「设置 → 手机遥控」显示的地址和 6 位配对码（同一个 Wi-Fi）。",
                                  preferredStyle: .alert)
        a.addTextField { tf in
            tf.placeholder = "地址 IP:端口（如 192.168.3.101:52718）"
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
            tf.keyboardType = .URL
        }
        a.addTextField { tf in
            tf.placeholder = "配对码（6 位）"
            tf.keyboardType = .numberPad
        }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        a.addAction(UIAlertAction(title: "连接", style: .default) { [weak self] _ in
            var addr = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let code = (a.textFields?.last?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !addr.isEmpty, !code.isEmpty else { V1Toast.show("地址和配对码都要填"); return }
            if !addr.lowercased().hasPrefix("http") { addr = "http://" + addr }
            if !addr.contains("/remote") { addr += "/remote" }
            guard let u = URL(string: addr + "?code=" + code) else { V1Toast.show("地址格式不对"); return }
            let vc = V1RemoteControlWebController(url: u, title: "遥控")
            let nav = UINavigationController(rootViewController: vc)
            nav.modalPresentationStyle = .pageSheet
            self?.present(nav, animated: true)
        })
        present(a, animated: true)
    }

    @objc private func toggleBackgroundMix(_ sw: UISwitch) {
        // 系统规则：音频会话带 .mixWithOthers 的 App 不会被识别为「正在播放」，
        // 灵动岛 / 锁屏媒体卡片会消失。要上岛只能保持独占，所以这里不再允许开启混音。
        sw.isOn = false
        UserDefaults.standard.set(false, forKey: AudioEngine.mixOthersKey)
        AudioEngine.shared.reapplyBackgroundMix()
        V1Toast.show("混音会关掉灵动岛，已保持独占")
    }

    @objc private func toggleDownloadSetting(_ sw: UISwitch) {
        let keys = ["", "fileNameFmt", "embedCover", "embedLrc", "saveLrcFile", "lrcEncoding", "skipExisting", "verifyHeader", "lockQuality"]
        guard sw.tag >= 1, sw.tag < keys.count else { return }
        _ = DownloadSettings.shared.update([keys[sw.tag]: sw.isOn])
        table.reloadData()
    }

    @objc private func toggleSource(_ sw: UISwitch) {
        guard sw.tag >= 0, sw.tag < sourceItems.count else { return }
        let id = (sourceItems[sw.tag]["id"] as? String) ?? ""
        guard !id.isEmpty else { return }
        _ = SourceStore.shared.setEnabled([["id": id, "enabled": sw.isOn]])
        loadSourceItems()
        table.reloadData()
        reloadWebPlayerSources()
        V1Toast.show(sw.isOn ? "音源已启用" : "音源已停用")
    }

    /// 导入/启停之后重载一次网页层，让 lx-boot 重新读音源清单（它在启动时读一次）
    private func reloadWebPlayerSources() {
        Bridge.shared.webView?.evaluateJavaScript("try{location.reload()}catch(e){}") { _, _ in }
    }

    private func importSourceLocal() {
        Task { @MainActor in
            let r = await SourceStore.shared.importLocal()
            handleSourceImportResult(r)
        }
    }

    private func importSourceURL() {
        let a = UIAlertController(title: "在线导入音源", message: "粘贴洛雪音源脚本的 http/https 链接", preferredStyle: .alert)
        a.addTextField { tf in
            tf.placeholder = "https://…/xxx.js"
            tf.autocapitalizationType = .none
            tf.autocorrectionType = .no
        }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        a.addAction(UIAlertAction(title: "导入", style: .default) { [weak self, weak a] _ in
            let url = (a?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty else { return }
            Task { @MainActor in
                let r = await SourceStore.shared.importURL([["url": url]])
                self?.handleSourceImportResult(r)
            }
        })
        present(a, animated: true)
    }

    private func handleSourceImportResult(_ r: [String: Any]) {
        if (r["canceled"] as? Bool) == true { loadSourceItems(); table.reloadData(); return }
        if let err = r["error"] as? String, !err.isEmpty {
            V1Toast.show("导入失败：" + err)
            return
        }
        let src = (r["source"] as? [String: Any]) ?? [:]
        let name = (src["name"] as? String) ?? "音源"
        let replaced = (r["replaced"] as? Bool) ?? false
        loadSourceItems()
        table.reloadData()
        reloadWebPlayerSources()
        V1Toast.show((replaced ? "已替换音源「" : "已导入音源「") + name + "」，已启用")
    }

    @objc private func toggleShelfLayout(_ sw: UISwitch) {
        V1Layout.isV2 = sw.isOn
        V1Toast.show(sw.isOn ? "已切到新版陈列（重启 App 生效）" : "已切回旧版界面（重启 App 生效）")
    }

    @objc private func toggleLyrics(_ sw: UISwitch) { UserDefaults.standard.set(sw.isOn, forKey: lyricsKey) }
    @objc private func toggleAutoplay(_ sw: UISwitch) { UserDefaults.standard.set(sw.isOn, forKey: autoplayKey) }


    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath)
        -> UISwipeActionsConfiguration? {
        guard indexPath.section == 5, indexPath.row >= 2, indexPath.row - 2 < sourceItems.count else { return nil }
        let it = sourceItems[indexPath.row - 2]
        let name = (it["name"] as? String) ?? "音源"
        let del = UIContextualAction(style: .destructive, title: "删除") { [weak self] _, _, done in
            guard let self else { done(false); return }
            let id = (it["id"] as? String) ?? ""
            if !id.isEmpty { _ = SourceStore.shared.remove([["id": id]]) }
            self.loadSourceItems()
            tableView.reloadData()
            self.reloadWebPlayerSources()
            V1Toast.show("已删除音源「" + name + "」")
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [del])
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let d = UserDefaults.standard
        if indexPath.section == 6 {
            promptPlatformLogin(indexPath.row)
            return
        }
        if indexPath.section == 0 && indexPath.row == 0 {
            let a = UIAlertController(title: "音质偏好",
                                      message: "只影响下载：选「无损」而音源没有无损时，会自动降为 320k 再下；播放始终自动取可用直链（优先 320k）。",
                                      preferredStyle: .actionSheet)
            for q in ["320k", "无损", "自动"] {
                a.addAction(UIAlertAction(title: q, style: .default) { _ in
                    d.set(q, forKey: self.qualityKey); tableView.reloadData()
                })
            }
            a.addAction(UIAlertAction(title: "取消", style: .cancel))
            presentSheet(a, from: tableView, at: indexPath)
        } else if indexPath.section == 1 {
            if indexPath.row == 1 {
                let cur = (DownloadSettings.shared.snapshot()["fileNameFmt"] as? String) ?? "artist-name"
                let a = UIAlertController(title: "文件名格式", message: nil, preferredStyle: .actionSheet)
                for (v, t) in [("artist-name", "歌手-歌名"), ("name-artist", "歌名-歌手"), ("name", "歌名")] {
                    a.addAction(UIAlertAction(title: t, style: .default) { _ in
                        _ = DownloadSettings.shared.update(["fileNameFmt": v])
                        tableView.reloadData()
                    })
                }
                a.title = "文件名格式（当前：" + (cur == "artist-name" ? "歌手-歌名" : cur == "name-artist" ? "歌名-歌手" : "歌名") + "）"
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
            } else if indexPath.row == 5 {
                let cur = (DownloadSettings.shared.snapshot()["lrcEncoding"] as? String) ?? "utf8"
                let a = UIAlertController(title: "歌词编码（当前：\(cur == "gbk" ? "GBK" : "UTF-8")）", message: nil, preferredStyle: .actionSheet)
                for (v, t) in [("utf8", "UTF-8"), ("gbk", "GBK")] {
                    a.addAction(UIAlertAction(title: t, style: .default) { _ in
                        _ = DownloadSettings.shared.update(["lrcEncoding": v])
                        tableView.reloadData()
                    })
                }
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
            } else if indexPath.row == 0 {
                let a = UIAlertController(title: "同时下载数", message: nil, preferredStyle: .actionSheet)
                for n in 1...5 {
                    a.addAction(UIAlertAction(title: "\(n)", style: .default) { _ in
                        d.set(n, forKey: "v1.dl.concurrency")
                        DownloadQueue.shared.setConcurrency(n)
                        tableView.reloadData()
                    })
                }
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
            }
        } else if indexPath.section == 2 {
            if indexPath.row == 2 {
                let cur = d.string(forKey: self.appearanceKey) ?? "深色"
                let a = UIAlertController(title: "外观", message: nil, preferredStyle: .actionSheet)
                for v in ["浅色", "深色", "跟随系统"] {
                    a.addAction(UIAlertAction(title: v, style: .default) { _ in
                        d.set(v, forKey: self.appearanceKey)
                        self.applyAppearance(v)
                        tableView.reloadData()
                    })
                }
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
                _ = cur
            } else if indexPath.row == 0 {
                let a = UIAlertController(title: "主页背景", message: nil, preferredStyle: .actionSheet)
                a.addAction(UIAlertAction(title: "选择相册照片", style: .default) { _ in self.pickImage(forPlayer: false) })
                a.addAction(UIAlertAction(title: "选择文件", style: .default) { _ in self.pickFile() })
                a.addAction(UIAlertAction(title: "纯色", style: .default) { _ in self.pickColor() })
                a.addAction(UIAlertAction(title: "移除背景", style: .destructive) { _ in
                    UserDefaults.standard.removeObject(forKey: "v1.bg.colorHex")
                    try? FileManager.default.removeItem(at: V1CustomBG.pageURL!)
                    NotificationCenter.default.post(name: .v1BackgroundChanged, object: nil)
                    V1Toast.show("已移除背景")
                    tableView.reloadData()
                })
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
            } else if indexPath.row == 3 {
                let curKey = V1FestiveEffect.isManual ? V1FestiveEffect.current : "__auto__"
                let a = UIAlertController(title: "节日效果",
                                          message: "自动 = 按远程配置里的主题日期自动开启（圣诞飘雪 / 跨年烟花 / 新春灯笼）；手动选择只在本机覆盖",
                                          preferredStyle: .actionSheet)
                let opts: [(String, String)] = [("__auto__", "自动（按日期）"), ("", "关闭"), ("snow", "圣诞 · 飘雪"), ("fireworks", "跨年 · 烟花"), ("lanterns", "新春 · 灯笼金粉"), ("bokeh", "梦幻 · 光斑")]
                for (v, t) in opts {
                    a.addAction(UIAlertAction(title: (v == curKey ? "✓ " : "") + t, style: .default) { _ in
                        if v == "__auto__" { UserDefaults.standard.removeObject(forKey: V1FestiveEffect.key) }
                        else { UserDefaults.standard.set(v, forKey: V1FestiveEffect.key) }
                        V1FestiveEffect.shared.apply()
                        tableView.reloadData()
                    })
                }
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
            } else {
                let a = UIAlertController(title: "播放页背景", message: nil, preferredStyle: .actionSheet)
                a.addAction(UIAlertAction(title: "选择相册照片", style: .default) { _ in self.pickImage(forPlayer: true) })
                a.addAction(UIAlertAction(title: "选择文件", style: .default) { _ in self.pickFileForPlayer() })
                a.addAction(UIAlertAction(title: "恢复默认（封面模糊）", style: .destructive) { _ in
                    if let u = V1CustomBG.playerURL { try? FileManager.default.removeItem(at: u) }
                    V1Toast.show("已恢复默认背景")
                    tableView.reloadData()
                })
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
            }
        } else if indexPath.section == 5 {
            if indexPath.row == 0 { importSourceLocal() }
            else if indexPath.row == 1 { importSourceURL() }
        } else if indexPath.section == 3 {
            if indexPath.row == 0 {
                let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Downloads")
                let a = UIAlertController(title: "下载位置", message: dir.path, preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "在文件中打开", style: .default) { _ in
                    Task { await Platform.openInFilesApp(dir) }
                })
                a.addAction(UIAlertAction(title: "复制路径", style: .default) { _ in
                    UIPasteboard.general.string = dir.path
                    V1Toast.show("已复制")
                })
                a.addAction(UIAlertAction(title: "好", style: .cancel))
                present(a, animated: true)
            } else if indexPath.row == 1 {
                let size = Self.directorySize(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
                let used = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
                let a = UIAlertController(title: "存储空间",
                                          message: "Documents 占用：\(used)", preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "好", style: .cancel))
                present(a, animated: true)
            } else if indexPath.row == 2 {
                URLCache.shared.removeAllCachedResponses()
                _ = StreamCache.shared.clear()
                V1RecStore.shared.clearEvents()
                UserDefaults.standard.removeObject(forKey: "v1.recent.open.v1")
                UserDefaults.standard.removeObject(forKey: "v1.search.recents.v2")
                V1Toast.show("已清除缓存（含最近播放/搜索记录）")
            } else if indexPath.row == 3 {
                let a = UIAlertController(title: "清空资料库？",
                                          message: "会删除本机全部歌曲、已下载文件（含歌词/封面）、收藏和歌单，无法恢复。",
                                          preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "清空", style: .destructive) { [weak self] _ in
                    LibraryStore.shared.clearAllLibrary()
                    _ = DownloadQueue.shared.clear()
                    V1Toast.show("资料库已清空")
                    self?.table.reloadData()
                })
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                present(a, animated: true)
            } else if indexPath.row == 4 {
                let st = (StreamCache.shared.stats() as? [String: Any]) ?? [:]
                let bytes = (st["bytes"] as? Int64) ?? 0
                let cnt = (st["count"] as? Int) ?? 0
                let a = UIAlertController(title: "流缓存",
                                          message: "目录：\((st["dir"] as? String) ?? "-")\n\(cnt) 个文件 · \(String(format: "%.1f", Double(bytes) / 1048576.0)) MB",
                                          preferredStyle: .actionSheet)
                a.addAction(UIAlertAction(title: "清空流缓存", style: .destructive) { _ in
                    _ = StreamCache.shared.clear()
                    V1Toast.show("流缓存已清空")
                    tableView.reloadData()
                })
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
            } else {
                let cur = (((StreamCache.shared.stats() as? [String: Any])?["maxBytes"] as? Int64) ?? 0) / 1048576
                let a = UIAlertController(title: "缓存上限", message: "当前 \(cur) MB", preferredStyle: .actionSheet)
                for mb in [512, 1024, 2048, 4096] {
                    a.addAction(UIAlertAction(title: "\(mb) MB", style: .default) { _ in
                        _ = StreamCache.shared.setCfg(args: [["maxMB": mb]])
                        V1Toast.show("缓存上限已设为 \(mb) MB")
                        tableView.reloadData()
                    })
                }
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                presentSheet(a, from: tableView, at: indexPath)
            }
        } else if indexPath.section == 4, indexPath.row == 0 {
            checkiOSUpdate()
        } else if indexPath.section == 4, indexPath.row == 5 {
            remoteServerMenu()
        } else if indexPath.section == 4, indexPath.row == 4 {
            openRemoteDeviceControl()
        } else if indexPath.section == 4, indexPath.row == 3 {
            let id = V1iOSUpdater.deviceID
            UIPasteboard.general.string = id
            V1Toast.show("设备标识已复制到剪贴板")
        } else if indexPath.section == 4, indexPath.row == 2 {
            let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
            let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
            let msg = """
            版本 \(v) (\(b))

            • 歌单详情：顶部下拉展开搜索框（跟手纵向长高）、上滑跟手折叠、点开官方玻璃搜索页
            • 歌单下载：按钮变终止 + 外圈进度环；每首歌行内有自己的下载进度环
            • 点播放不再重建整张歌曲列表
            • 修复“已下载歌曲”页只显示 1 首
            • 播放页新增「睡眠定时」（15/30/60/90 分钟）
            • 设置里的「音质偏好」接入下载音质（无损→flac）
            """
            let a = UIAlertController(title: "更新日志", message: msg, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "好", style: .cancel))
            present(a, animated: true)
        } else {
            V1Toast.show(indexPath.row == 0 ? "当前已是最新版本" : "开源许可：见项目仓库")
        }
    }

    /// 检查更新（设置→关于→版本）：新版本弹窗，用户自选更新方式
    private func checkiOSUpdate() {
        V1iOSUpdater.shared.check(from: self, silent: false)
    }

    private func presentSheet(_ a: UIAlertController, from table: UITableView, at ip: IndexPath) {
        if let p = a.popoverPresentationController {
            p.sourceView = table
            p.sourceRect = table.rectForRow(at: ip)
        }
        present(a, animated: true)
    }

    static func directorySize(_ url: URL) -> UInt64 {
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var total: UInt64 = 0
        while let f = e?.nextObject() as? URL {
            if let v = try? f.resourceValues(forKeys: [.fileSizeKey]), let s = v.fileSize { total += UInt64(s) }
        }
        return total
    }

    static func applyTint(_ color: UIColor) {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for w in ws.windows { w.tintColor = color }
        }
    }

    func pickFile() {
        pickFileFlag = false
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: true)
        p.delegate = self
        present(p, animated: true)
    }

    func pickFileForPlayer() {
        pickFileFlag = true
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: true)
        p.delegate = self
        present(p, animated: true)
    }

    func pickColor() {
        let colors: [(String, String)] = [("深黑", "#111111"), ("深灰", "#2C2C2E"),
                                          ("海蓝", "#123A5A"), ("墨绿", "#123A2A"),
                                          ("酒红", "#3A1220"), ("暖棕", "#3A2A12")]
        let a = UIAlertController(title: "纯色背景", message: nil, preferredStyle: .actionSheet)
        for (n, hex) in colors {
            a.addAction(UIAlertAction(title: n, style: .default) { _ in
                UserDefaults.standard.set(hex, forKey: "v1.bg.colorHex")
                NotificationCenter.default.post(name: .v1BackgroundChanged, object: nil)
                V1Toast.show("背景色已更新")
            })
        }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(a, animated: true)
    }

    private func applyAppearance(_ v: String) {
        let style: UIUserInterfaceStyle = v == "浅色" ? .light : (v == "跟随系统" ? .unspecified : .dark)
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for w in ws.windows { w.overrideUserInterfaceStyle = style }
        }
    }
}

final class V1HomeController: UIViewController, UIScrollViewDelegate {
    var onScroll: ((CGFloat) -> Void)?

    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private var buildGen = 0
    private var reloading = false
    /// 「为你推荐」跨启动缓存（当天有效）：进主页先秒出，再后台刷新
    private var recCache: [[String: Any]] = []
    private weak var recRow: UIView?
    /// 曲库快照短缓存：每次回主页都读 library.json 会卡一下
    private var libCache: [[String: Any]] = []
    private var libCacheAt = Date.distantPast
    static var artistPicCache: [String: String] = [:]

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = V1CustomBG.hasBackground ? .clear : UIColor.systemBackground


        scroll.alwaysBounceVertical = true
        scroll.delegate = self
        scroll.showsVerticalScrollIndicator = false
        let rc = UIRefreshControl()
        rc.tintColor = .white
        rc.addTarget(self, action: #selector(pullRefresh), for: .valueChanged)
        scroll.refreshControl = rc
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)

        stack.axis = .vertical
        stack.spacing = 26
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        loadRecCache()
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -140),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        applyCustomBackground()
    }


    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        onScroll?(scrollView.contentOffset.y)
    }

    // MARK: - 数据（本地口味 + 在线推荐；不联网也能看）
    private var recent: [[String: Any]] { V1NowPlaying.shared.recentSongs }

    private func libraryTracks() -> [[String: Any]] {
        if Date().timeIntervalSince(libCacheAt) < 8, !libCache.isEmpty { return libCache }
        libCache = LibraryStore.shared.tracksSnapshot()
        libCacheAt = Date()
        return libCache
    }

    private func loadRecCache() {
        let key = "v1.home.recs"
        guard let d = UserDefaults.standard.data(forKey: key),
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
        recCache = arr
    }

    private func saveRecCache(_ songs: [[String: Any]]) {
        recCache = songs
        if let d = try? JSONSerialization.data(withJSONObject: songs) {
            UserDefaults.standard.set(d, forKey: "v1.home.recs")
        }
    }

    private func favoriteSet() -> Set<String> { Set(LibraryStore.shared.favorites()) }

    /// 听懂口味的「种子艺人」：最近播放 + 收藏曲目里出现最多的歌手
    private func tasteArtists(limit: Int = 3) -> [String] {
        var w: [String: Int] = [:]
        for s in recent {
            let a = (s["artist"] as? String) ?? ""
            if !a.isEmpty { w[a] = (w[a] ?? 0) + 2 }
        }
        let fav = favoriteSet()
        for t in libraryTracks() where fav.contains((t["path"] as? String) ?? "") {
            let a = (t["artist"] as? String) ?? ""
            if !a.isEmpty { w[a] = (w[a] ?? 0) + 3 }
        }
        return w.sorted { $0.value > $1.value }.prefix(limit).map { $0.key }
    }

    private func daySeed() -> Int {
        let c = Calendar.current
        let d = c.ordinality(of: .day, in: .year, for: Date()) ?? 1
        return d
    }

    private func dailyMix() -> [[String: Any]] {
        let blocked = Set(UserDefaults.standard.stringArray(forKey: "v1.rec.blockedArtists") ?? [])
        let tracks = libraryTracks().filter {
            let a = (($0["artist"] as? String) ?? ($0["singer"] as? String) ?? "")
            return !blocked.contains(a)
        }
        guard !tracks.isEmpty else { return [] }
        let fav = favoriteSet()
        var list = tracks.filter { fav.contains(($0["path"] as? String) ?? "") }
        let rest = tracks.filter { !fav.contains(($0["path"] as? String) ?? "") }
        var rotated = rest
        if !rest.isEmpty {
            let off = daySeed() % rest.count
            rotated = Array(rest[off...]) + Array(rest[..<off])
        }
        list.append(contentsOf: rotated)
        return Array(list.prefix(20))
    }

    private func recentlyAdded() -> [[String: Any]] {
        libraryTracks()
            .sorted { (($0["addedAt"] as? Int) ?? 0) > (($1["addedAt"] as? Int) ?? 0) }
            .prefix(10).map { $0 }
    }

    /// 在线推荐：用口味艺人去酷狗搜，合并去重；这是「大数据推送」的第一版（纯本地画像，不上传）
    private func onlineRecommendations(completion: @escaping ([[String: Any]]) -> Void) {
        let blocked = Set(UserDefaults.standard.stringArray(forKey: "v1.rec.blockedArtists") ?? [])
        let seed = UserDefaults.standard.integer(forKey: "v1.home.seed")
        var seeds = tasteArtists(limit: 5).filter { !blocked.contains($0) }
        if seeds.isEmpty { seeds = ["华语流行", "经典老歌", "民谣"] }
        seeds = Array(seeds.shuffled().prefix(4))
        // 已经听过的标题不再推
        var history = Set(UserDefaults.standard.stringArray(forKey: "v1.rec.history") ?? [])
        let recentTitles = Set(V1NowPlaying.shared.recentSongs.compactMap {
            (($0["title"] as? String) ?? ($0["name"] as? String))?.lowercased()
        })
        Task {
            var buckets: [[[String: Any]]] = []
            var seen = Set<String>()
            for (i, a) in seeds.enumerated() {
                let page = 1 + ((seed + i) % 3)
                let songs = await KugouService.shared.search(keyword: a, page: page, limit: 12)
                var bucket: [[String: Any]] = []
                for var sg in songs {
                    let title = ((sg["title"] as? String) ?? (sg["name"] as? String) ?? "")
                    let tl = title.lowercased()
                    let artistRaw = ((sg["artist"] as? String) ?? (sg["singer"] as? String) ?? "")
                    let key = tl + "|" + artistRaw.lowercased()
                    if tl.isEmpty || seen.contains(key) || blocked.contains(artistRaw) { continue }
                    if recentTitles.contains(tl) { continue }
                    if history.contains(tl) { continue }
                    seen.insert(key)
                    sg["kind"] = "歌曲"
                    if sg["provider"] == nil { sg["provider"] = "kg" }
                    bucket.append(sg)
                }
                if !bucket.isEmpty { buckets.append(bucket.shuffled()) }
            }
            // 按桶轮询，保证不同歌手交替出现
            var merged: [[String: Any]] = []
            var idx = 0
            while merged.count < 30 {
                var added = false
                for b in buckets where idx < b.count {
                    merged.append(b[idx])
                    added = true
                    if merged.count >= 30 { break }
                }
                if !added { break }
                idx += 1
            }
            for m in merged.prefix(30) {
                if let t = (m["title"] as? String) ?? (m["name"] as? String) { history.insert(t.lowercased()) }
            }
            let arr = Array(history).suffix(120)
            UserDefaults.standard.set(Array(arr), forKey: "v1.rec.history")
            DispatchQueue.main.async { completion(merged) }
        }
    }

    // MARK: - 组装
    @objc private func pullRefresh() {
        let seed = UserDefaults.standard.integer(forKey: "v1.home.seed") + 1
        UserDefaults.standard.set(seed, forKey: "v1.home.seed")
        recCache = []
        reload()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            self.scroll.refreshControl?.endRefreshing()
        }
    }

    private func albumRow(_ albums: [[String: Any]]) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 10
        let head = UILabel()
        head.text = "专辑推荐"
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .label
        box.addArrangedSubview(padded(head))
        let row = V1SnapScrollView()
        row.step = 140 + 12
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 12
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        for a in albums {
            let card = UIControl()
            card.translatesAutoresizingMaskIntoConstraints = false
            let cover = UIImageView()
            cover.backgroundColor = UIColor.v1Fill(0.08)
            cover.layer.cornerRadius = 8
            cover.clipsToBounds = true
            cover.contentMode = .scaleAspectFill
            cover.translatesAutoresizingMaskIntoConstraints = false
            var pic = (a["pic"] as? String) ?? ""
            if pic.isEmpty {
                let aid = (a["id"] as? String) ?? ""
                if !aid.isEmpty { pic = "https://imge.kugou.com/stdmusic/240/\(aid).jpg" }
            }
            V1ImageCache.shared.load(pic, into: cover)
            let t = UILabel()
            t.text = (a["name"] as? String) ?? ""
            t.font = .systemFont(ofSize: 13, weight: .medium)
            t.textColor = .label
            t.lineBreakMode = .byTruncatingTail
            t.translatesAutoresizingMaskIntoConstraints = false
            let sub = UILabel()
            sub.text = (a["artist"] as? String) ?? ""
            sub.font = .systemFont(ofSize: 11)
            sub.textColor = .secondaryLabel
            sub.lineBreakMode = .byTruncatingTail
            sub.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(cover); card.addSubview(t); card.addSubview(sub)
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(equalToConstant: 140),
                cover.topAnchor.constraint(equalTo: card.topAnchor),
                cover.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                cover.widthAnchor.constraint(equalToConstant: 140),
                cover.heightAnchor.constraint(equalToConstant: 140),
                t.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 6),
                t.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                t.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                sub.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 1),
                sub.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                sub.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            ])
            card.addAction(UIAction { [weak self, weak cover] _ in
                guard let self else { return }
                let vc = V1AlbumController(albumId: (a["id"] as? String) ?? "",
                                           name: (a["name"] as? String) ?? "",
                                           artist: (a["artist"] as? String) ?? "")
                self.presentRightToLeft(vc, source: { [weak cover] in cover })
            }, for: .touchUpInside)
            inner.addArrangedSubview(card)
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 178),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        box.addArrangedSubview(row)
        return box
    }

    private func editorialRow(_ artist: String) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 10
        let head = UILabel()
        head.text = "专属精选推荐"
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .label
        box.addArrangedSubview(padded(head))

        let row = V1SnapScrollView()
        row.step = 262 + 12
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 12
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)

        let card = UIControl()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.layer.cornerRadius = 14
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.backgroundColor = UIColor.v1Fill(0.08)

        let bg = UIImageView()
        bg.contentMode = .scaleAspectFill
        bg.clipsToBounds = true
        bg.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(bg)
        let shade = UIView()
        shade.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        shade.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(shade)

        let title = UILabel()
        title.text = artist + " 与类似艺人"
        title.font = .systemFont(ofSize: 20, weight: .bold)
        title.textColor = .white
        title.numberOfLines = 2
        title.translatesAutoresizingMaskIntoConstraints = false
        let sub = UILabel()
        sub.text = "电台 · 根据喜好持续推荐"
        sub.font = .systemFont(ofSize: 12)
        sub.textColor = UIColor.white.withAlphaComponent(0.8)
        sub.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(title); card.addSubview(sub)
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: 262),
            card.heightAnchor.constraint(equalToConstant: 312),
            bg.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            bg.topAnchor.constraint(equalTo: card.topAnchor),
            bg.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            shade.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            shade.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            shade.topAnchor.constraint(equalTo: card.topAnchor),
            shade.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            title.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            title.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            title.bottomAnchor.constraint(equalTo: sub.topAnchor, constant: -2),
            sub.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            sub.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            sub.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        ])
        card.addAction(UIAction { [weak self] _ in self?.startRadio(seed: artist) }, for: .touchUpInside)
        inner.addArrangedSubview(card)

        // 个人漫游：同尺寸大卡片
        let radio = UIControl()
        radio.translatesAutoresizingMaskIntoConstraints = false
        radio.layer.cornerRadius = 14
        radio.layer.cornerCurve = .continuous
        radio.clipsToBounds = true
        let rg = CAGradientLayer()
        rg.colors = [UIColor(red: 0.16, green: 0.35, blue: 0.55, alpha: 1).cgColor,
                     UIColor(red: 0.06, green: 0.12, blue: 0.20, alpha: 1).cgColor]
        rg.startPoint = CGPoint(x: 0.1, y: 0)
        rg.endPoint = CGPoint(x: 1, y: 1)
        rg.frame = CGRect(x: 0, y: 0, width: 262, height: 312)
        radio.layer.addSublayer(rg)
        let ri = UIImageView(image: UIImage(systemName: "dot.radiowaves.left.and.right"))
        ri.tintColor = UIColor.white.withAlphaComponent(0.85)
        ri.translatesAutoresizingMaskIntoConstraints = false
        let rt = UILabel()
        rt.text = "个人漫游"
        rt.font = .systemFont(ofSize: 22, weight: .bold)
        rt.textColor = .white
        rt.translatesAutoresizingMaskIntoConstraints = false
        let rs = UILabel()
        rs.text = "只按你的喜欢和减少推荐持续推歌"
        rs.font = .systemFont(ofSize: 12)
        rs.textColor = UIColor.white.withAlphaComponent(0.8)
        rs.numberOfLines = 2
        rs.translatesAutoresizingMaskIntoConstraints = false
        radio.addSubview(ri); radio.addSubview(rt); radio.addSubview(rs)
        NSLayoutConstraint.activate([
            radio.widthAnchor.constraint(equalToConstant: 262),
            radio.heightAnchor.constraint(equalToConstant: 312),
            ri.centerXAnchor.constraint(equalTo: radio.centerXAnchor),
            ri.centerYAnchor.constraint(equalTo: radio.centerYAnchor, constant: -40),
            ri.widthAnchor.constraint(equalToConstant: 56),
            ri.heightAnchor.constraint(equalToConstant: 56),
            rt.leadingAnchor.constraint(equalTo: radio.leadingAnchor, constant: 16),
            rt.trailingAnchor.constraint(equalTo: radio.trailingAnchor, constant: -16),
            rt.bottomAnchor.constraint(equalTo: rs.topAnchor, constant: -2),
            rs.leadingAnchor.constraint(equalTo: radio.leadingAnchor, constant: 16),
            rs.trailingAnchor.constraint(equalTo: radio.trailingAnchor, constant: -16),
            rs.bottomAnchor.constraint(equalTo: radio.bottomAnchor, constant: -14),
        ])
        radio.addAction(UIAction { [weak self] _ in self?.startRadio() }, for: .touchUpInside)
        inner.addArrangedSubview(radio)

        // 载入艺人图作背景（盘缓存优先）
        Task { @MainActor in
            let disk = UserDefaults.standard.dictionary(forKey: "v1.artistPicDisk") as? [String: String] ?? [:]
            if let p = disk[artist], !p.isEmpty {
                V1ImageCache.shared.load(p, into: bg)
            } else {
                let list = await KugouService.shared.searchArtists(keyword: artist)
                if let p = list.first?["pic"] as? String, !p.isEmpty {
                    var d = disk; d[artist] = p
                    UserDefaults.standard.set(d, forKey: "v1.artistPicDisk")
                    V1ImageCache.shared.load(p, into: bg)
                }
            }
        }

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 312),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        box.addArrangedSubview(row)
        return box
    }

    private func radioCard() -> UIView {
        let card = UIControl()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = UIColor.v1Fill(0.08)
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        let icon = UIImageView(image: UIImage(systemName: "dot.radiowaves.left.and.right"))
        icon.tintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        let t = UILabel()
        t.text = "个人漫游"
        t.font = .systemFont(ofSize: 18, weight: .semibold)
        t.textColor = .white
        let sub = UILabel()
        sub.text = "按你的喜欢和减少推荐，持续推歌"
        sub.font = .systemFont(ofSize: 12)
        sub.textColor = UIColor.white.withAlphaComponent(0.55)
        let texts = UIStackView(arrangedSubviews: [t, sub])
        texts.axis = .vertical
        texts.spacing = 2
        texts.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(icon)
        card.addSubview(texts)
        NSLayoutConstraint.activate([
            card.heightAnchor.constraint(equalToConstant: 76),
            icon.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            texts.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            texts.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            texts.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -16),
        ])
        card.addAction(UIAction { [weak self] _ in self?.startRadio() }, for: .touchUpInside)
        return card
    }

    private func startRadio(seed: String? = nil) {
        let blocked = Set(UserDefaults.standard.stringArray(forKey: "v1.rec.blockedArtists") ?? [])
        var seeds = (seed.map { [$0] } ?? tasteArtists(limit: 3)).filter { !blocked.contains($0) }
        guard !seeds.isEmpty else { V1Toast.show("还没有足够的口味数据"); return }
        Task { @MainActor in
            var merged: [[String: Any]] = []
            var seen = Set<String>()
            // 电台慢的主因：原来 for 循环串行搜每个种子艺人（3 次网络往返相加）。
            //   改成并发：耗时从「三次之和」压到「最慢的一次」。
            let seedResults: [(String, [[String: Any]])] = await withTaskGroup(
                of: (String, [[String: Any]]).self) { group in
                for a in seeds {
                    group.addTask {
                        let songs = await KugouService.shared.search(keyword: a, page: 1, limit: 20)
                        return (a, songs)
                    }
                }
                var out: [(String, [[String: Any]])] = []
                for await r in group { out.append(r) }
                return out
            }
            for (_, songs) in seedResults {
                for var sg in songs {
                    let title = ((sg["title"] as? String) ?? (sg["name"] as? String) ?? "").lowercased()
                    let artist = ((sg["artist"] as? String) ?? (sg["singer"] as? String) ?? "")
                    guard !title.isEmpty, !blocked.contains(artist) else { continue }
                    let key = title + "|" + artist.lowercased()
                    if seen.contains(key) { continue }
                    seen.insert(key)
                    sg["kind"] = "歌曲"
                    if sg["provider"] == nil { sg["provider"] = "kg" }
                    merged.append(sg)
                }
            }
            guard !merged.isEmpty else { V1Toast.show("没有取到可推的歌"); return }
            let queue = Array(merged.shuffled().prefix(20)).map(V1SongNorm.norm)
            V1PendingSong.shared.song = queue[0]
            V1PendingSong.shared.queue = queue
            V1Nav.rootTab(from: self)?.playPendingInBackground()
            V1Toast.show("个人漫游已开始")
        }
    }

    private func reload() {
        guard !reloading else { return }
        reloading = true
        buildGen += 1
        let gen = buildGen
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let h = UILabel()
        h.text = "主页"
        h.font = .systemFont(ofSize: 34, weight: .bold)
        h.textColor = .label
        let qz = V1GlassIconButton(symbol: "music.note.list")
        qz.translatesAutoresizingMaskIntoConstraints = false
        qz.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let logged = (QobuzService.shared.status()["loggedIn"] as? Bool) ?? false
            let root = self.tabBarController as? V1RootController
            if logged {
                root?.rebuildTabsForQobuz()
                if #available(iOS 18.0, *), let idx = root?.tabs.firstIndex(where: { $0.identifier == "qobuz" }) {
                    root?.selectedTab = root?.tabs[idx]
                }
                return
            }
            let login = V1QobuzLoginController()
            let nav = V1ThresholdNav(rootViewController: login)
            nav.setNavigationBarHidden(true, animated: false)
            nav.modalPresentationStyle = .pageSheet
            login.onLoggedIn = {
                NotificationCenter.default.post(name: .v1QobuzAuthChanged, object: nil)
                nav.dismiss(animated: true)
            }
            self.present(nav, animated: true)
        }, for: .touchUpInside)
        let headRow = UIStackView(arrangedSubviews: [h, qz])
        headRow.axis = .horizontal
        headRow.alignment = .center
        headRow.distribution = .equalSpacing
        stack.addArrangedSubview(padded(headRow))
        NSLayoutConstraint.activate([
            qz.widthAnchor.constraint(equalToConstant: 40),
            qz.heightAnchor.constraint(equalToConstant: 40),
        ])
        if let topArtist = tasteArtists(limit: 1).first {
            stack.addArrangedSubview(editorialRow(topArtist))
        }

        let recentSongs = recent
        if !recentSongs.isEmpty {
            stack.addArrangedSubview(songRow(title: "最近播放", songs: recentSongs, onHeaderTap: { [weak self] in
                guard let self else { return }
                self.presentRightToLeft(V1RecentSongsController(songs: recentSongs.map(V1SongNorm.norm)))
            }))
        }

        let daily = dailyMix()
        if !daily.isEmpty {
            stack.addArrangedSubview(songRow(title: "每日推荐", songs: daily, subtitle: "按你的收藏和最近在听挑的"))
        }

        if let seed0 = tasteArtists(limit: 1).first {
            Task { @MainActor in
                let albums = await KugouService.shared.searchAlbums(keyword: seed0, page: 1, limit: 10)
                guard !albums.isEmpty, self.buildGen == gen else { return }
                self.stack.addArrangedSubview(self.albumRow(albums))
            }
        }
        let localPLs = LibraryStore.shared.playlists()
        var localRow: UIView?
        if !localPLs.isEmpty {
            let r = playlistRow(Array(localPLs.shuffled().prefix(6)), online: false)
            r.tag = 880
            localRow = r
            stack.addArrangedSubview(r)
        }
        // 歌单行改用网易云标签歌单（不再按关键词搜）
        Task { @MainActor in
            let tags = ["流行", "华语", "民谣", "摇滚"]
            var specials: [[String: Any]] = []
            var seenIds = Set<String>()
            for tag in tags {
                let part = await V1NetEaseService.shared.playlists(cat: tag, limit: 6)
                for x in part {
                    let id = (x["id"] as? String) ?? ""
                    if id.isEmpty || seenIds.contains(id) { continue }
                    seenIds.insert(id)
                    specials.append(x)
                }
            }
            guard !specials.isEmpty, self.buildGen == gen else { return }
            let row = self.playlistRow(Array(specials.prefix(12)), online: true)
            let idx = localRow.flatMap { self.stack.arrangedSubviews.firstIndex(of: $0) }
                ?? min(2, self.stack.arrangedSubviews.count)
            self.stack.insertArrangedSubview(row, at: idx)
        }

        let artists = tasteArtists()
        if !artists.isEmpty {
            stack.addArrangedSubview(artistRow(artists))
        }

        let added = recentlyAdded()
        if !added.isEmpty {
            stack.addArrangedSubview(songRow(title: "最近添加", songs: added))
        }

        if recCache.isEmpty {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.color = .white
            spinner.tag = 992
            spinner.startAnimating()
            stack.addArrangedSubview(padded(spinner))
        }
        // 缓存过的推荐先秒出（不然后进主页要等网络才有这一行）
        if !recCache.isEmpty {
            let row = songRow(title: "为你推荐", songs: recCache, subtitle: "根据你的口味从在线曲库挑的")
            row.tag = 991
            recRow = row
            stack.insertArrangedSubview(row, at: min(2, stack.arrangedSubviews.count))
        }

        /* 在线推荐（后台刷新；慢不影响首页其他块） */
        onlineRecommendations { [weak self] songs in
            guard let self else { return }
            guard self.buildGen == gen else { self.reloading = false; return }
            self.reloading = false
            guard !songs.isEmpty else { return }
            self.saveRecCache(songs)
            self.stack.arrangedSubviews.first { $0.tag == 992 }?.removeFromSuperview()
            if let old = self.recRow { old.removeFromSuperview() }
            let row = self.songRow(title: "为你推荐", songs: songs, subtitle: "根据你的口味从在线曲库挑的")
            row.tag = 991
            self.recRow = row
            self.stack.insertArrangedSubview(row, at: min(2, self.stack.arrangedSubviews.count))
        }
    }

    // MARK: - 行
    private func songRow(title: String, songs: [[String: Any]], subtitle: String? = nil,
                         onHeaderTap: (() -> Void)? = nil) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 10

        let head = UILabel()
        head.text = title
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .label
        var headRow: [UIView] = [head]
        if let onHeaderTap {
            let chev = UIImageView(image: UIImage(systemName: "chevron.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)))
            chev.tintColor = UIColor.label.withAlphaComponent(0.4)
            let tap = UIControl()
            tap.addSubview(head); tap.addSubview(chev)
            head.translatesAutoresizingMaskIntoConstraints = false
            chev.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                head.leadingAnchor.constraint(equalTo: tap.leadingAnchor),
                head.topAnchor.constraint(equalTo: tap.topAnchor),
                head.bottomAnchor.constraint(equalTo: tap.bottomAnchor),
                chev.leadingAnchor.constraint(equalTo: head.trailingAnchor, constant: 6),
                chev.centerYAnchor.constraint(equalTo: head.centerYAnchor),
                chev.trailingAnchor.constraint(lessThanOrEqualTo: tap.trailingAnchor),
            ])
            tap.addAction(UIAction { _ in onHeaderTap() }, for: .touchUpInside)
            headRow = [tap]
        }
        if let sub = subtitle {
            let s = UILabel()
            s.text = sub
            s.font = .systemFont(ofSize: 12)
            s.textColor = .secondaryLabel
            let line = UIStackView(arrangedSubviews: [head, s])
            line.axis = .horizontal
            line.alignment = .firstBaseline
            line.spacing = 8
            box.addArrangedSubview(padded(line))
        } else {
            box.addArrangedSubview(padded(headRow[0]))
        }

        let row = V1SnapScrollView()
        row.step = 140 + 12
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 12
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        for song in songs.prefix(12) {
            inner.addArrangedSubview(songCard(song))
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 182),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        box.addArrangedSubview(row)
        return box
    }

    private func artistRow(_ artists: [String]) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 10
        let head = UILabel()
        head.text = "常听艺人"
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .label
        box.addArrangedSubview(padded(head))

        let row = V1SnapScrollView()
        row.step = 96 + 16
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 16
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        for a in artists {
            inner.addArrangedSubview(artistCard(a))
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 112),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        box.addArrangedSubview(row)
        return box
    }

    private func songCard(_ song: [String: Any]) -> UIView {
        let card = UIControl()
        card.translatesAutoresizingMaskIntoConstraints = false
        let cover = UIImageView()
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 10
        cover.layer.cornerCurve = .continuous
        cover.backgroundColor = UIColor.v1Fill(0.08)
        cover.translatesAutoresizingMaskIntoConstraints = false
        let t = UILabel()
        t.text = (song["title"] as? String) ?? (song["name"] as? String) ?? ""
        t.font = .systemFont(ofSize: 13, weight: .medium)
        t.textColor = .label
        t.lineBreakMode = .byTruncatingTail
        t.translatesAutoresizingMaskIntoConstraints = false
        let a = UILabel()
        a.text = (song["artist"] as? String) ?? ""
        a.font = .systemFont(ofSize: 11)
        a.textColor = .secondaryLabel
        a.lineBreakMode = .byTruncatingTail
        a.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cover)
        card.addSubview(t)
        card.addSubview(a)

        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: 140),
            cover.topAnchor.constraint(equalTo: card.topAnchor),
            cover.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            cover.heightAnchor.constraint(equalToConstant: 140),
            t.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 6),
            t.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            t.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            a.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 1),
            a.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            a.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
        let coverURL = (song["cover"] as? String) ?? (song["img"] as? String) ?? ""
        if let u = URL(string: coverURL) {
            URLSession.shared.dataTask(with: u) { data, _, _ in
                guard let data, let img = UIImage(data: data) else { return }
                DispatchQueue.main.async { cover.image = img }
            }.resume()
        } else {
            /* 本地曲目常常没有封面：用统一的灰底音符占位（不要系统符号的蓝色大图） */
            cover.image = V1Placeholder.cover
            cover.contentMode = .scaleAspectFill
        }
        card.addAction(UIAction { [weak self] _ in self?.play(song) }, for: .touchUpInside)
        return card
    }

    private func artistCard(_ name: String) -> UIView {
        let card = UIControl()
        card.translatesAutoresizingMaskIntoConstraints = false
        let circle = UIImageView()
        circle.backgroundColor = UIColor.v1Fill(0.08)
        circle.layer.cornerRadius = 42
        circle.clipsToBounds = true
        circle.contentMode = .scaleAspectFill
        circle.translatesAutoresizingMaskIntoConstraints = false
        let initial = UILabel()
        initial.text = String(name.prefix(1))
        initial.font = .systemFont(ofSize: 28, weight: .bold)
        initial.textColor = .secondaryLabel
        initial.textAlignment = .center
        initial.translatesAutoresizingMaskIntoConstraints = false
        circle.addSubview(initial)
        NSLayoutConstraint.activate([
            initial.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            initial.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
        ])
        // 异步补头像（带内存缓存）
        Task { @MainActor in
            if let cached = V1HomeController.artistPicCache[name] {
                V1ImageCache.shared.load(cached, into: circle) { initial.isHidden = circle.image != nil }
                return
            }
            let disk = UserDefaults.standard.dictionary(forKey: "v1.artistPicDisk") as? [String: String] ?? [:]
            if let pic = disk[name], !pic.isEmpty {
                V1HomeController.artistPicCache[name] = pic
                V1ImageCache.shared.load(pic, into: circle) { initial.isHidden = circle.image != nil }
                return
            }
            let list = await KugouService.shared.searchArtists(keyword: name)
            if let pic = list.first?["pic"] as? String, !pic.isEmpty {
                V1HomeController.artistPicCache[name] = pic
                var d = disk; d[name] = pic
                UserDefaults.standard.set(d, forKey: "v1.artistPicDisk")
                V1ImageCache.shared.load(pic, into: circle) { initial.isHidden = circle.image != nil }
            }
        }
        let label = UILabel()
        label.text = name
        label.font = .systemFont(ofSize: 12)
        label.textColor = .label
        label.textAlignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(circle)
        card.addSubview(label)
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: 96),
            circle.topAnchor.constraint(equalTo: card.topAnchor),
            circle.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            circle.widthAnchor.constraint(equalToConstant: 84),
            circle.heightAnchor.constraint(equalToConstant: 84),
            label.topAnchor.constraint(equalTo: circle.bottomAnchor, constant: 6),
            label.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        ])
        card.addAction(UIAction { [weak self, weak card] _ in self?.openArtist(name, source: card) }, for: .touchUpInside)
        return card
    }

    /// 主页「常听艺人」只有名字：先按名字查出 singerid，再开歌手页
    private func openArtist(_ name: String, source: UIView? = nil) {
        Task {
            let list = await KugouService.shared.searchArtists(keyword: name)
            await MainActor.run {
                guard let a = list.first else { return }
                let vc = V1ArtistController(artistId: (a["id"] as? String) ?? "", name: name,
                                            pic: (a["pic"] as? String) ?? "")
                // 歌手页：普通 push
                self.presentRightToLeft(vc)
            }
        }
    }

    private func play(_ song: [String: Any]) {
        var d = song
        if d["provider"] == nil { d["provider"] = "kg" }
        V1PendingSong.shared.song = V1SongNorm.norm(d)
        V1PendingSong.shared.queue = [V1SongNorm.norm(d)]
        // 主页点歌不打开播放页
        (tabBarController as? V1RootController)?.playPendingInBackground()
    }

    private func padded(_ v: UIView) -> UIView {
        let box = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            v.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -20),
            v.topAnchor.constraint(equalTo: box.topAnchor),
            v.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }
}

final class V1LibraryController: UIViewController, UIViewControllerTransitioningDelegate, UITableViewDataSource, UITableViewDelegate {
    var onScroll: ((CGFloat) -> Void)?

    private let table = UITableView(frame: .zero, style: .plain)
    private let titleLabel = UILabel()
    private let plusBtn = UIButton(type: .system)
    private let selectBtn = UIButton(type: .system)
    private let confirmBtn = UIButton(type: .system)
    private let gearBtn = UIButton(type: .system)
    private let checkBg = UIVisualEffectView()
    private let checkIcon = UIImageView()
    private var pillWidth: NSLayoutConstraint?
    private var recentSnap: UIView?
    private var playlists: [[String: Any]] = []
    private var selecting = false
    private var topPill: UIView?
    private var orderKeys: [String] = []
    private var hidden = Set<String>()
    private var didAutoOpenPlaylists = false
    private var didAutoOpenCategory = false
    private var didDebugOpenCard = false
    private var pendingLibraryReload = false

    /// 资料库首页的数据刷新（歌单列表 + 最近添加网格）
    private func reloadLibraryData() {
        playlists = LibraryStore.shared.playlists()
        table.reloadData()
    }

    private var libraryReloadScheduled = false
    private var libraryReloadGeneration = 0

    /// 有新的打开动作开始时调用：作废还没执行的资料库刷新，也把「待刷新」清掉——
    /// 之后转场结束的 viewDidAppear 也不会再补刷一遍。否则它会赶在新 push 前一刻 reloadData，
    /// 把系统 zoom 的来源卡片拆掉/换新 → 来源取不到 → 退回旧打开。
    private func cancelScheduledLibraryReload() {
        libraryReloadGeneration &+= 1
        libraryReloadScheduled = false
        pendingLibraryReload = false
    }

    /// 转场（含 system zoom 收起、以及被打断后仍在转场中的情况）没结束前绝不重建表格：
    /// 重建会把系统 zoom 要用的来源封面换掉，出现封面透明度变化 / 页面漂移 / 旧打开。
    /// 有转场就走 transitionCoordinator，等动画结束且本页仍是栈顶、确实没转场了才刷；否则留到下次回到本页再刷。
    private func scheduleLibraryReload() {
        guard !libraryReloadScheduled else { return }
        guard let coordinator = navigationController?.transitionCoordinator ?? transitionCoordinator else {
            guard navigationController?.topViewController === self, navigationController?.transitionCoordinator == nil else {
                pendingLibraryReload = true
                return
            }
            reloadLibraryData()
            return
        }
        libraryReloadScheduled = true
        let gen = libraryReloadGeneration
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            guard gen == self.libraryReloadGeneration else { return }   // 期间又开始了新打开：刷新作废、待之后再做
            self.libraryReloadScheduled = false
            guard self.navigationController?.topViewController === self,
                  self.navigationController?.transitionCoordinator == nil,
                  self.transitionCoordinator == nil else {
                self.pendingLibraryReload = true
                return
            }
            self.reloadLibraryData()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if pendingLibraryReload {
            pendingLibraryReload = false
            scheduleLibraryReload()
        }
        // 诊断探针：-v1-librepeat 按次序打开/收起最近添加卡片 3 次（验证重复收起来源）
        // 只起一条链：开一次 → 等详情页 -v1-autoback 收起 → 再开下一次
        if ProcessInfo.processInfo.arguments.contains("-v1-librepeat"), !libRepeatStarted {
            libRepeatStarted = true
            libRepeatCycle(3)
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-fastcycle"), !fastCycleStarted {
            startFastCycle()
        }
    }
    private var libRepeatStarted = false
    private var libRepeatCount = 0
    private var fastReopenCount = 0
    private var fastCycleStarted = false
    private var fastCycleStep = 0

    /// 诊断探针：-v1-fastcycle 每 0.28s 交替开/收最近添加卡片（快速连点压力测试）
    private func startFastCycle() {
        guard !fastCycleStarted else { return }
        fastCycleStarted = true
        fastCycleStep = 0
        func step() {
            guard fastCycleStarted, fastCycleStep < 8 else { return }
            fastCycleStep += 1
            let n = fastCycleStep
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28 * Double(n)) { [weak self] in
                guard let self else { return }
                if n % 2 == 1 {
                    let idx = self.recentCardTargets.firstIndex { !$0.3.isEmpty }
                        ?? self.recentCardTargets.firstIndex { !$0.2.isEmpty } ?? 0
                    if idx < self.recentCardTargets.count {
                        self.view.layoutIfNeeded()
                        NSLog("[FASTCYCLE] open \(n) top=\(self.navigationController?.topViewController === self) tc=\(self.navigationController?.transitionCoordinator != nil)")
                        self.openRecentCard(idx, from: self.view.viewWithTag(100 + idx))
                    }
                } else {
                    let top = self.navigationController?.topViewController
                    NSLog("[FASTCYCLE] pop \(n) top=\(type(of: top as Any)) tc=\(self.navigationController?.transitionCoordinator != nil)")
                    self.navigationController?.popViewController(animated: true)
                }
                step()
            }
        }
        step()
    }

    private func libRepeatCycle(_ left: Int) {
        guard left > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            guard self.navigationController?.topViewController === self else {
                self.libRepeatCycle(left)
                return
            }
            self.view.layoutIfNeeded()
            let idx = self.recentCardTargets.firstIndex { !$0.3.isEmpty }
                ?? self.recentCardTargets.firstIndex { !$0.2.isEmpty } ?? 0
            guard idx < self.recentCardTargets.count else { return }
            self.libRepeatCount += 1
            NSLog("[LIBREPEAT] open \(self.libRepeatCount) idx=\(idx) targets=\(self.recentCardTargets.count)")
            self.openRecentCard(idx, from: self.view.viewWithTag(100 + idx))
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                self?.libRepeatCycle(left - 1)
            }
        }
    }

    private let sections: [(key: String, title: String, icon: String)] = [
        ("playlists", "播放列表", "music.note.list"),
        ("artists", "艺人", "music.mic"),
        ("albums", "专辑", "square.stack"),
        ("songs", "歌曲", "music.note"),
        ("downloaded", "已下载", "arrow.down.circle"),
    ]

    func scrollViewDidScroll(_ scrollView: UIScrollView) { onScroll?(scrollView.contentOffset.y) }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)

        titleLabel.text = "资料库"
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.textColor = .label
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)

        plusBtn.setImage(UIImage(systemName: "text.badge.plus",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        selectBtn.setImage(UIImage(systemName: "checklist",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        plusBtn.tintColor = .label
        selectBtn.tintColor = .label
        plusBtn.addTarget(self, action: #selector(createPlaylist), for: .touchUpInside)
        selectBtn.addTarget(self, action: #selector(toggleSelecting), for: .touchUpInside)
        confirmBtn.addTarget(self, action: #selector(confirmSelecting), for: .touchUpInside)
        confirmBtn.isHidden = true
        confirmBtn.setImage(UIImage(systemName: "checkmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .bold)), for: .normal)
        confirmBtn.tintColor = .white
        confirmBtn.backgroundColor = .systemBlue
        confirmBtn.layer.cornerRadius = 20
        confirmBtn.layer.cornerCurve = .continuous

        let pill = UIView()
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.clipsToBounds = true
        pill.layer.cornerRadius = 22
        pill.layer.cornerCurve = .continuous
        let pillGlass = UIVisualEffectView()
        if #available(iOS 26.0, *) {
            pillGlass.effect = UIGlassEffect(style: .regular)
        } else {
            pillGlass.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        }
        pillGlass.isUserInteractionEnabled = false
        pillGlass.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(pillGlass)
        let pillTap = UITapGestureRecognizer(target: self, action: #selector(tapPill))
        pill.addGestureRecognizer(pillTap)
        view.addSubview(pill)
        self.topPill = pill

        gearBtn.setImage(UIImage(systemName: "gearshape",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)), for: .normal)
        gearBtn.tintColor = .label
        gearBtn.addTarget(self, action: #selector(openSettings), for: .touchUpInside)
        for b in [selectBtn, plusBtn, gearBtn] {
            b.translatesAutoresizingMaskIntoConstraints = false
            pill.addSubview(b)
        }

        if #available(iOS 26.0, *) {
            let ge = UIGlassEffect(style: .regular)
            ge.tintColor = .systemBlue
            checkBg.effect = ge
        } else {
            checkBg.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
            checkBg.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.85)
        }
        checkBg.layer.cornerRadius = 22
        checkBg.clipsToBounds = true
        checkBg.alpha = 0
        checkBg.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(checkBg)
        checkIcon.image = UIImage(systemName: "checkmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .bold))
        checkIcon.tintColor = .white
        checkIcon.alpha = 0
        checkIcon.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(checkIcon)
        confirmBtn.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(confirmBtn)

        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = .separator
        table.separatorInset = UIEdgeInsets(top: 0, left: 56, bottom: 0, right: 20)
        table.rowHeight = 56
        if #available(iOS 15.0, *) { table.sectionHeaderTopPadding = 0 }
        table.contentInset.bottom = 140
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)

        NSLayoutConstraint.activate([
            // 和 AM 实测对齐：标题顶边固定 76pt（与右上角按钮同一行，AM 就是这样）
            titleLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 76),
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            pill.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            pill.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            { let c = pill.widthAnchor.constraint(equalToConstant: 132); self.pillWidth = c; return c }(),
            pill.heightAnchor.constraint(equalToConstant: 44),
            pillGlass.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            pillGlass.trailingAnchor.constraint(equalTo: pill.trailingAnchor),
            pillGlass.topAnchor.constraint(equalTo: pill.topAnchor),
            pillGlass.bottomAnchor.constraint(equalTo: pill.bottomAnchor),
            plusBtn.leadingAnchor.constraint(equalTo: pill.leadingAnchor),
            plusBtn.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            plusBtn.widthAnchor.constraint(equalToConstant: 44),
            plusBtn.heightAnchor.constraint(equalToConstant: 44),
            selectBtn.leadingAnchor.constraint(equalTo: plusBtn.trailingAnchor),
            selectBtn.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            selectBtn.widthAnchor.constraint(equalToConstant: 44),
            selectBtn.heightAnchor.constraint(equalToConstant: 44),
            gearBtn.leadingAnchor.constraint(equalTo: selectBtn.trailingAnchor),
            gearBtn.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            gearBtn.widthAnchor.constraint(equalToConstant: 44),
            gearBtn.heightAnchor.constraint(equalToConstant: 44),
            checkBg.centerXAnchor.constraint(equalTo: pill.centerXAnchor),
            checkBg.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
            checkBg.widthAnchor.constraint(equalToConstant: 44),
            checkBg.heightAnchor.constraint(equalToConstant: 44),
            checkIcon.centerXAnchor.constraint(equalTo: checkBg.centerXAnchor),
            checkIcon.centerYAnchor.constraint(equalTo: checkBg.centerYAnchor),
            confirmBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            confirmBtn.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            confirmBtn.widthAnchor.constraint(equalToConstant: 40),
            confirmBtn.heightAnchor.constraint(equalToConstant: 40),
            table.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        // 按钮全部走系统导航栏；标题是文字，放在内容顶部（与按钮同一行的左侧）
        titleLabel.isHidden = false
        topPill?.isHidden = true
        confirmBtn.isHidden = true

        if let saved = UserDefaults.standard.stringArray(forKey: "v1.lib.hidden") {
            hidden = Set(saved)
        }
        orderKeys = UserDefaults.standard.stringArray(forKey: "v1.lib.order") ?? sections.map { $0.key }
        for k in sections.map({ $0.key }) where !orderKeys.contains(k) { orderKeys.append(k) }
    }


    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if ProcessInfo.processInfo.arguments.contains("-v1-openlibcard"), !didDebugOpenCard {
            didDebugOpenCard = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.view.layoutIfNeeded()
                guard let self else { return }
                let forced = ProcessInfo.processInfo.environment["V1_CARD_INDEX"].flatMap { Int($0) }
                let idx = forced ?? self.recentCardTargets.firstIndex { !$0.3.isEmpty && !$0.2.isEmpty }
                    ?? self.recentCardTargets.firstIndex { !$0.3.isEmpty } ?? 0
                // 带上卡片当 zoom 来源（和真实点击一致）
                let card = self.view.viewWithTag(100 + idx)
                self.openRecentCard(idx, from: card)
            }
        }
        // 子页面会显示系统导航栏；回资料库必须藏起来，否则两套顶栏叠一起
        // 没有顶栏：只有左上角/右上角按钮（系统按钮），标题在内容里
        if let bar = navigationController?.navigationBar {
            let ap = UINavigationBarAppearance()
            ap.configureWithTransparentBackground()
            bar.standardAppearance = ap
            bar.scrollEdgeAppearance = ap
            bar.compactAppearance = ap
            bar.prefersLargeTitles = false
            bar.tintColor = .label
        }
        navigationController?.setNavigationBarHidden(false, animated: false)
        navigationItem.title = ""
        refreshNavItems()
        view.backgroundColor = V1CustomBG.hasBackground ? .clear : UIColor.systemBackground
        // 从子页返回时不能在这里重建网格：系统 zoom 收起要用原来的卡片封面当来源，
        // 重建表格会换掉那张图 → 来源找不到，变成原地收起。等返回动画结束（viewDidAppear）再刷新。
        if navigationController?.transitionCoordinator != nil {
            pendingLibraryReload = true
        } else {
            reloadLibraryData()
        }
        // 诊断探针：-v1-reopenfast 收起开始后 0.25s（转场还没完）立刻再点一次最近添加卡片
        if ProcessInfo.processInfo.arguments.contains("-v1-reopenfast"), fastReopenCount < 2 {
            fastReopenCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                let idx = self.recentCardTargets.firstIndex { !$0.3.isEmpty } ?? 0
                guard idx < self.recentCardTargets.count else { return }
                NSLog("[REOPENFAST] open \(self.fastReopenCount) topSelf=\(self.navigationController?.topViewController === self) tc=\(self.navigationController?.transitionCoordinator != nil)")
                self.openRecentCard(idx, from: self.view.viewWithTag(100 + idx))
            }
        }
        if !didAutoOpenPlaylists, ProcessInfo.processInfo.arguments.contains("-v1-openplaylists") {
            didAutoOpenPlaylists = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self else { return }
                let cell = self.table.cellForRow(at: IndexPath(row: 0, section: 0))
                self.presentRightToLeft(V1LibraryPlaylistsController(), from: self,
                                        source: { [weak cell] in cell })
            }
        }
        // 诊断探针：直接打开资料库分项页（只为截图核对）
        if !didAutoOpenCategory {
            let args = ProcessInfo.processInfo.arguments
            let wanted: String? = args.contains("-v1-openartists") ? "artists"
                : args.contains("-v1-openalbums") ? "albums"
                : args.contains("-v1-opensongs") ? "songs"
                : args.contains("-v1-opendownloads") ? "downloaded" : nil
            if let wanted {
                didAutoOpenCategory = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self else { return }
                    let vc: UIViewController = wanted == "artists" ? V1LibraryArtistsController()
                        : wanted == "albums" ? V1LibraryAlbumsController()
                        : wanted == "songs" ? V1LibrarySongsController()
                        : V1LibraryDownloadsController()
                    self.presentRightToLeft(vc, from: self)
                }
            }
        }
        if ProcessInfo.processInfo.environment["V1_LIB_MULTI"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if !self.selecting { self.toggleSelecting() }
            }
        }
    }

    private var visibleSections: [(key: String, title: String, icon: String)] {
        let base = selecting ? sections : sections.filter { !hidden.contains($0.key) }
        return base.sorted {
            (orderKeys.firstIndex(of: $0.key) ?? 99) < (orderKeys.firstIndex(of: $1.key) ?? 99)
        }
    }

    @objc private func createPlaylist() { promptCreatePlaylist() }

    /// 创建播放列表：弹「新建播放列表」面板（封面 + 标题 + 相册/文件导入），系统 sheet 弹出
    private func promptCreatePlaylist() {
        let vc = V1CreatePlaylistController()
        vc.modalPresentationStyle = .pageSheet
        if let sheet = vc.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = false
        }
        vc.onCreated = { [weak self] in
            guard let self else { return }
            self.playlists = LibraryStore.shared.playlists()
            self.table.reloadData()
        }
        present(vc, animated: true)
    }

    /// 外部导入：弹窗输入链接（目前支持酷狗歌单 / 专辑）
    private func promptImportLink() {
        let a = UIAlertController(title: "外部导入",
                                  message: "粘贴酷狗歌单或专辑的分享链接",
                                  preferredStyle: .alert)
        a.addTextField { tf in
            tf.placeholder = "https://…"
            tf.autocapitalizationType = .none
            tf.keyboardType = .URL
        }
        a.addAction(UIAlertAction(title: "导入", style: .default) { [weak self] _ in
            guard let self else { return }
            let text = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            self.importLink(text)
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(a, animated: true)
    }

    /// 解析酷狗链接：歌单（special/single/<id>、specialid=）或专辑（album/<id>、albumid=）
    private func importLink(_ text: String) {
        func firstMatch(_ pattern: String) -> String? {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let m = re.firstMatch(in: text, range: range), m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
        // 自家分享链接：直接本地还原，不走网络
        if let decoded = V1PlaylistShare.decode(text), !decoded.songs.isEmpty {
            let (name, songs) = (decoded.name, decoded.songs)
            let r = LibraryStore.shared.addPlaylist(remoteId: name, name: name, songs: songs)
            self.playlists = LibraryStore.shared.playlists()
            self.table.reloadData()
            let ok = UIAlertController(title: "已导入",
                                       message: "\(name) · \(r.added) 首",
                                       preferredStyle: .alert)
            ok.addAction(UIAlertAction(title: "好", style: .default))
            self.present(ok, animated: true)
            return
        }

        let specialId = firstMatch(#"(?:special/single/|specialid=)(\d+)"#)
        let albumId = specialId == nil ? firstMatch(#"(?:album/|albumid/)(\d+)"#) : nil

        guard specialId != nil || albumId != nil else {
            let bad = UIAlertController(title: "无法识别这个链接",
                                        message: "支持两种：①安妮自己的导入链接（annie://insert…，好友发给你的那种）；②酷狗歌单 / 专辑链接（含 special/single 或 album 的那一串）。",
                                        preferredStyle: .alert)
            bad.addAction(UIAlertAction(title: "好", style: .default))
            present(bad, animated: true)
            return
        }

        Task { @MainActor in
            var name = "导入的歌单"
            var songs: [[String: Any]] = []
            var cover = ""
            if let sid = specialId {
                songs = await KugouService.shared.specialSongs(id: sid, limit: 200)
            } else if let aid = albumId {
                let d = await KugouService.shared.albumFull(id: aid)
                songs = (d["songs"] as? [[String: Any]]) ?? []
                name = (d["name"] as? String) ?? (d["albumName"] as? String) ?? name
                cover = (d["pic"] as? String) ?? (d["imgurl"] as? String) ?? ""
            }
            guard !songs.isEmpty else {
                let bad = UIAlertController(title: "没有取到歌曲",
                                            message: "链接能识别，但这个歌单/专辑取不到曲目（可能已下架或需要登录）。",
                                            preferredStyle: .alert)
                bad.addAction(UIAlertAction(title: "好", style: .default))
                self.present(bad, animated: true)
                return
            }
            let norm = songs.map { V1SongNorm.norm($0) }
            let r = LibraryStore.shared.addPlaylist(remoteId: specialId ?? albumId ?? name,
                                                    name: name, songs: norm, cover: cover)
            NSLog("[import] \(name) added=\(r.added) existed=\(r.existed)")
            self.playlists = LibraryStore.shared.playlists()
            self.table.reloadData()
            let ok = UIAlertController(title: "已导入",
                                       message: "\(name) · \(r.added) 首",
                                       preferredStyle: .alert)
            ok.addAction(UIAlertAction(title: "好", style: .default))
            self.present(ok, animated: true)
        }
    }

    /// 弹层从「右上角那排系统按钮」长出来。
    /// 以前锚的是自绘的 `plusBtn`（早就隐藏了，frame 是陈旧的/在屏外），
    /// 结果是面板从屏幕中间/边缘随机位置撑开，看起来像系统那种玻璃展开。
    private func barButtonAnchor() -> CGRect {
        guard let bar = navigationController?.navigationBar else {
            return CGRect(x: view.bounds.width - 56, y: view.safeAreaInsets.top + 6, width: 44, height: 44)
        }
        let local = CGRect(x: bar.bounds.width - 56,
                           y: max(0, (bar.bounds.height - 44) / 2),
                           width: 44, height: 44)
        return bar.convert(local, to: view)
    }

    func animationController(forPresented presented: UIViewController,
                             presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        V1GrowAnimator(from: barButtonAnchor(), presenting: true)
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        V1GrowAnimator(from: barButtonAnchor(), presenting: false)
    }

    /// 资料库全集：本地曲库 + 所有播放列表里的歌曲/路径（去重）
    private func allLibrarySongs() -> [[String: Any]] {
        var out = LibraryStore.shared.tracksSnapshot()
        var byPath: [String: [String: Any]] = [:]
        var seenPaths = Set<String>()
        for t in out {
            if let p = t["path"] as? String, !p.isEmpty { byPath[p] = t; seenPaths.insert(p) }
        }
        var seenIds = Set<String>()
        for t in out { seenIds.insert(Bridge.songIdentity(t)) }
        for pl in LibraryStore.shared.playlists() {
            for s in (pl["songs"] as? [[String: Any]]) ?? [] {
                let sid = Bridge.songIdentity(s)
                if !sid.isEmpty, seenIds.contains(sid) { continue }
                seenIds.insert(sid)
                out.append(s)
            }
            for p in (pl["paths"] as? [String]) ?? [] {
                if seenPaths.contains(p) { continue }
                if let t = byPath[p] { out.append(t); seenPaths.insert(p) }
            }
        }
        return out
    }

    @objc private func tapPill() {
        if selecting { confirmSelecting() }
    }

    @objc private func handleDrag(_ g: UIPanGestureRecognizer) {
        guard let handle = g.view, let cell = handle.superview as? UITableViewCell,
              let from = table.indexPath(for: cell), from.section == 0 else { return }
        switch g.state {
        case .changed:
            let pt = g.location(in: table)
            guard let to = table.indexPathForRow(at: pt), to.section == 0, to.row != from.row else { return }
            var keys = orderKeys
            let vis = visibleSections
            guard from.row < vis.count, to.row < vis.count,
                  let fi = keys.firstIndex(of: vis[from.row].key),
                  let ti = keys.firstIndex(of: vis[to.row].key) else { return }
            keys.remove(at: fi)
            keys.insert(vis[from.row].key, at: ti)
            orderKeys = keys
            table.beginUpdates()
            table.moveRow(at: from, to: to)
            table.endUpdates()
        case .ended, .cancelled:
            UserDefaults.standard.set(orderKeys, forKey: "v1.lib.order")
        default: break
        }
    }

    @objc private func openSettings() {
        presentRightToLeft(V1SettingsController(), from: self)
    }

    /// 齿轮（设置）单独一颗，和「选择/加号」之间留 12pt（AM 式：⋯ 单独一枚）
    private func gearSeparated(_ gear: UIBarButtonItem, _ sel: UIBarButtonItem,
                               _ plus: UIBarButtonItem) -> [UIBarButtonItem] {
        let spacer = UIBarButtonItem(barButtonSystemItem: .fixedSpace, target: nil, action: nil)
        spacer.width = 12
        return [gear, spacer, sel, plus]
    }

    /// 每个按钮的动作和原来一样：加歌单 / 选择 / 设置
    private func refreshNavItems(animated: Bool = false) {
        if selecting {
            // 系统 bar button（官方玻璃），图标是勾，不画任何自绘玻璃
            let done = UIBarButtonItem(image: UIImage(systemName: "checkmark"),
                                       style: .plain, target: self,
                                       action: #selector(confirmSelecting))
            navigationItem.setRightBarButtonItems([done], animated: animated)
            return
        }
        // 三颗系统按钮：齿轮(设置) / 选择 / 加号(新建播放列表)
        let gear = UIBarButtonItem(image: UIImage(systemName: "gearshape"), style: .plain,
                                   target: self, action: #selector(openSettings))
        let plus = UIBarButtonItem(image: UIImage(systemName: "text.badge.plus"), style: .plain,
                                   target: nil, action: nil)
        plus.menu = UIMenu(children: [
            UIAction(title: "创建播放列表", image: UIImage(systemName: "music.note.list")) { [weak self] _ in
                self?.promptCreatePlaylist()
            },
            UIAction(title: "导入歌曲文件", image: UIImage(systemName: "square.and.arrow.down")) { [weak self] _ in
                Task { @MainActor in
                    let r = await LibraryScanner.shared.importFilesAndScan()
                    let n = (r["imported"] as? Int) ?? 0
                    V1Toast.show(n > 0 ? "已导入 \(n) 首歌曲" : "没有导入新歌曲")
                    self?.reloadLibraryData()
                }
            },
            UIAction(title: "外部导入", image: UIImage(systemName: "link")) { [weak self] _ in
                self?.promptImportLink()
            },
        ])
        let sel = UIBarButtonItem(image: UIImage(systemName: selecting ? "checkmark" : "checklist"),
                                  style: .plain, target: self, action: #selector(toggleSelecting))
        navigationItem.setRightBarButtonItems(gearSeparated(gear, sel, plus), animated: animated)
    }

    @objc private func toggleSelecting() {
        // 系统动画：三颗按钮收起成一颗玻璃勾（官方过渡，不自绘）
        navigationItem.setRightBarButtonItems([UIBarButtonItem(image: UIImage(systemName: "checkmark"),
                                                               style: .plain, target: self,
                                                               action: #selector(confirmSelecting))],
                                              animated: true)
        table.layoutIfNeeded()
        let vis = visibleSections
        // 「最近添加」：表头 + 卡片统一一起淡出（不依赖是否有可见 cell）
        let recentHeader = table.headerView(forSection: 1)
        let recentCells = table.visibleCells.filter { table.indexPath(for: $0)?.section == 1 }
        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut]) {
            recentHeader?.alpha = 0
            for c in recentCells { c.alpha = 0 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        }
        // 先动画（还在普通态），再提交多选状态
        for cell in table.visibleCells {
            guard let ip = table.indexPath(for: cell) else { continue }
            if ip.section == 1 {
                cell.layer.zPosition = -1
                continue
            }
            let on = ip.row < vis.count && !hidden.contains(vis[ip.row].key)
            let c = makePickCircle(on: on)
            c.frame = CGRect(x: -32, y: (cell.bounds.height - 22) / 2, width: 22, height: 22)
            c.tag = 7777
            cell.addSubview(c)

            let chev = cell.viewWithTag(9999)
            chev?.alpha = 1
            let handle = UIImageView(image: UIImage(systemName: "line.3.horizontal",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)))
            handle.tag = 8888
            handle.tintColor = UIColor.white.withAlphaComponent(0.35)
            handle.frame = CGRect(x: cell.bounds.width + 24, y: 18, width: 24, height: 20)
            handle.alpha = 0
            cell.addSubview(handle)

            UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
                c.frame.origin.x = 16
                for v in cell.contentView.subviews where v.tag != 7777 {
                    v.transform = CGAffineTransform(translationX: 28, y: 0)
                }
                chev?.alpha = 0
                handle.frame.origin.x = cell.bounds.width - 44
                handle.alpha = 1
            }
        }
        for b in [plusBtn, selectBtn, gearBtn] {
            b.isUserInteractionEnabled = false
            UIView.animate(withDuration: 0.12) { b.alpha = 0 }
        }
        UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.86,
                       initialSpringVelocity: 0.2) {
            self.pillWidth?.constant = 44
            self.view.layoutIfNeeded()
            self.checkBg.alpha = 1
            self.checkIcon.alpha = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            self.selecting = true
            self.table.reloadData()
            self.refreshNavItems()
            for cell in self.table.visibleCells {
                for v in cell.contentView.subviews where v.tag != 7777 { v.transform = .identity }
                cell.viewWithTag(7777)?.removeFromSuperview()
                cell.viewWithTag(8888)?.removeFromSuperview()
            }
            self.table.reloadData()
        }
    }

    /// 点勾立刻展开三颗按钮（不等行动画）
    private func expandNavItemsAnimated() {
        let gear = UIBarButtonItem(image: UIImage(systemName: "gearshape"), style: .plain,
                                   target: self, action: #selector(openSettings))
        let plus = UIBarButtonItem(image: UIImage(systemName: "text.badge.plus"), style: .plain,
                                   target: self, action: #selector(createPlaylist))
        let sel = UIBarButtonItem(image: UIImage(systemName: "checklist"), style: .plain,
                                  target: self, action: #selector(toggleSelecting))
        navigationItem.setRightBarButtonItems(gearSeparated(gear, sel, plus), animated: true)
    }

    @objc private func confirmSelecting() {
        expandNavItemsAnimated()
        for cell in table.visibleCells {
            guard table.indexPath(for: cell)?.section == 0 else { continue }
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseIn]) {
                for v in cell.contentView.subviews where v.tag != 7777 {
                    v.transform = CGAffineTransform(translationX: -28, y: 0)
                }
                if let c = cell.viewWithTag(7777) {
                    c.frame.origin.x = -32
                    c.alpha = 0
                }
                cell.viewWithTag(8888)?.frame.origin.x = cell.bounds.width + 20
                cell.viewWithTag(8888)?.alpha = 0
                cell.viewWithTag(9999)?.alpha = 1
            }
        }
        UIView.animate(withDuration: 0.44, delay: 0, usingSpringWithDamping: 0.88,
                       initialSpringVelocity: 0.15) {
            self.pillWidth?.constant = 132
            self.view.layoutIfNeeded()
            self.checkBg.alpha = 0
            self.checkIcon.alpha = 0
            for b in [self.plusBtn, self.selectBtn, self.gearBtn] {
                b.alpha = 1
                b.isUserInteractionEnabled = true
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            self.selecting = false
            self.refreshNavItems(animated: true)
            for cell in self.table.visibleCells {
                    for v in cell.contentView.subviews { v.transform = .identity }
                cell.viewWithTag(7777)?.removeFromSuperview()
            }
            self.table.reloadData()
            UserDefaults.standard.set(Array(self.hidden), forKey: "v1.lib.hidden")
            // 最近添加渐渐显现
            self.view.layoutIfNeeded()
            self.view.layoutIfNeeded()
            let hv = self.table.headerView(forSection: 1)
            for cell in self.table.visibleCells where self.table.indexPath(for: cell)?.section == 1 {
                cell.alpha = 0
                hv?.alpha = 0
                UIView.animate(withDuration: 0.16) {
                    cell.alpha = 1
                    hv?.alpha = 1
                }
            }
        }
    }

    private func makePickCircle(on: Bool) -> UIView {
        let c = UIView()
        c.layer.cornerRadius = 11
        c.layer.borderWidth = 1.2
        c.layer.borderColor = UIColor.white.withAlphaComponent(0.5).cgColor
        if on {
            c.backgroundColor = .white
            let tick = UIImageView(image: UIImage(systemName: "checkmark"))
            tick.tintColor = .black
            tick.frame = CGRect(x: 4, y: 4, width: 14, height: 14)
            c.addSubview(tick)
        }
        return c
    }

    // MARK: 表格
    // 分区数恒定 2：用高度收拢来实现「收起」，增删分区会触发 UIKit 断言
    func numberOfSections(in tableView: UITableView) -> Int { 2 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if section == 0 { return visibleSections.count }
        if selecting { return 0 }
        return 1   // 最近添加（网格）
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        if indexPath.section == 1 && selecting { return 0 }
        if !selecting && indexPath.section == 1 {
            let side = (view.bounds.width - 32 - 12) / 2
            return side * 2 + 188
        }
        return 50   // 对齐 AM：分区行高 50
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        0
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard false else { return nil }
        let box = UIView()
        let l = UILabel()
        l.text = "最近添加"
        l.font = .systemFont(ofSize: 20, weight: .bold)
        l.textColor = .label
        l.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            l.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        return box
    }

    func tableView(_ tableView: UITableView, willDisplayHeaderView view: UIView, forSection section: Int) {
        if let h = view as? UITableViewHeaderFooterView {
            h.textLabel?.textColor = .label
            h.textLabel?.font = .systemFont(ofSize: 20, weight: .bold)
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if !selecting && indexPath.section == 1 {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.backgroundColor = .clear
            cell.selectionStyle = .none
            cell.contentView.addSubview(recentGrid())
            return cell
        }
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        cell.selectionStyle = .none
        cell.shouldIndentWhileEditing = false
        let s = visibleSections[indexPath.row]

        let shift: CGFloat = selecting ? 28 : 0
        if selecting {
            let on = !hidden.contains(s.key)
            let circle = UIView(frame: CGRect(x: 16, y: 14, width: 22, height: 22))
            circle.tag = 7777
            circle.layer.cornerRadius = 11
            circle.layer.borderWidth = 1.2
            circle.layer.borderColor = UIColor.secondaryLabel.cgColor
            if on {
                circle.backgroundColor = .white
                let tick = UIImageView(image: UIImage(systemName: "checkmark"))
                tick.tintColor = .black
                tick.frame = CGRect(x: 4, y: 4, width: 14, height: 14)
                circle.addSubview(tick)
            }
            cell.contentView.addSubview(circle)
        }

        let icon = UIImageView(image: UIImage(systemName: s.icon,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)))
        icon.tintColor = .label
        icon.frame = CGRect(x: 18 + shift, y: 13, width: 24, height: 24)
        cell.contentView.addSubview(icon)

        let label = UILabel(frame: CGRect(x: 56 + shift, y: 0, width: view.bounds.width - 100 - shift, height: 50))
        label.text = s.title
        label.font = .systemFont(ofSize: 17)
        label.textColor = .label
        cell.contentView.addSubview(label)

        let chevron = UIImageView(image: UIImage(systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
        chevron.tag = 9999
        chevron.tintColor = UIColor.secondaryLabel
        chevron.frame = CGRect(x: view.bounds.width - 34, y: 21, width: 14, height: 14)
        chevron.alpha = selecting ? 0 : 1
        cell.addSubview(chevron)
        if selecting {
            let handle = UIImageView(image: UIImage(systemName: "line.3.horizontal",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)))
            handle.tag = 8888
            handle.isUserInteractionEnabled = true
            handle.tintColor = UIColor.white.withAlphaComponent(0.35)
            handle.frame = CGRect(x: view.bounds.width - 44, y: 18, width: 24, height: 20)
            cell.addSubview(handle)
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
            handle.addGestureRecognizer(pan)
        }
        return cell
    }

    /// 最近添加小卡片的目标数据（标题/副标题/封面/曲目）
    private var recentCardTargets: [(String, String, String, [[String: Any]])] = []

    @objc private func tapRecentCard(_ g: UITapGestureRecognizer) {
        guard let tag = g.view?.tag, tag >= 100 else { return }
        NSLog("[OPENRECENT] tap tag=\(tag) state=\(g.state.rawValue)")
        openRecentCard(tag - 100, from: g.view)
    }

    /// 小卡片 → 规范展开页：纯主色铺满 + 内嵌封面 + 直接列歌
    func openRecentCard(_ i: Int, from card: UIView? = nil) {
        NSLog("[OPENRECENT] call i=\(i) card=\(card != nil) onTop=\(navigationController?.topViewController === self)")
        guard i >= 0, i < recentCardTargets.count else { return }
        cancelScheduledLibraryReload()
        let c = recentCardTargets[i]
        var it = ShelfItem()
        it.kind = .playlist
        // 用歌单真实 id（favorites 那张卡固定用 lib:favorites）
        let realId = i == 0 ? "lib:favorites"
            : (LibraryStore.shared.playlistsFull().first { (($0["name"] as? String) ?? "") == c.0 }?["id"] as? String ?? c.0)
        it.id = realId
        it.title = c.0
        it.subtitle = c.1
        it.artwork = c.2
        let vc = V1PlaylistDetailController(item: it, tracks: c.3, favorites: i == 0)
        if let card {
            let hit = V1MorphCoverRect.largestImage(in: card)
            if hit.rect != .zero {
                let src = V1PendingMorph.Source(card: card.convert(card.bounds, to: nil), cover: hit.rect,
                                                image: hit.image, identity: "\(it.id)|\(it.artwork)")
                V1PendingMorph.set(src)
                vc.morphSource = src
                vc.pullCollapseRect = hit.rect
            }
        }
        if card != nil, ProcessInfo.processInfo.environment["V1_PLAIN"] != "1" {
            // 来源按当前网格里的卡片动态找（不是写死一个 UIImageView）：
            // 转场被打断、表格刷新后卡片换了实例也还能找到正确的封面
            let idx = i
            V1NativeZoom.attach(to: vc, source: { [weak self, weak card] in
                let current = V1ZoomSources.shared.view(for: "recent:\(idx)")
                    ?? self?.view.viewWithTag(100 + idx) ?? card
                guard let current else { return nil }
                return V1MorphCoverRect.largestImageView(in: current) ?? current
            })
        }
        (tabBarController as? V1RootController)?.ensurePlayerCollapsedForNavigation()
        NSLog("[OPENRECENT] push detail tc=\(navigationController?.transitionCoordinator != nil)")
        navigationController?.pushViewController(vc, animated: true)
        navigationController?.setNavigationBarHidden(false, animated: false)
        (tabBarController as? V1RootController)?.bringGlassChromeToFront()
    }

    private func recentGrid() -> UIView {
        let side = (view.bounds.width - 32 - 12) / 2
        let box = UIView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: side * 2 + 172))
        // 「最近添加」和卡片在同一个视图里，才能作为整体淡出/收起
        let title = UILabel(frame: CGRect(x: 24, y: 16, width: view.bounds.width - 40, height: 30))
        title.text = "最近添加"
        title.font = .systemFont(ofSize: 21, weight: .bold)
        title.textColor = .label
        box.addSubview(title)

        let fav = LibraryStore.shared.favoriteSongs()
        // 小卡片也能点开：第一张 = 我喜欢的歌曲，后面 = 资料库歌单（带曲目，供展开页直接用）
        var cards: [(String, String, String, [[String: Any]])] =
            [("我喜欢", "\(fav.count) 首", "__star__", fav)]
        let full = LibraryStore.shared.playlistsFull()
        for pl in playlists.prefix(3) {
            let name = (pl["name"] as? String) ?? "歌单"
            let songs = full.first { (($0["name"] as? String) ?? "") == name }?["songs"] as? [[String: Any]] ?? []
            cards.append((name,
                          "\( (pl["count"] as? Int) ?? 0 ) 首",
                          (pl["cover"] as? String) ?? "",
                          songs))
        }
        recentCardTargets = cards.prefix(4).map { ($0.0, $0.1, $0.2, $0.3) }
        for (i, c) in cards.prefix(4).enumerated() {
            let col = i % 2, row = i / 2
            let x = 16 + CGFloat(col) * (side + 12)
            let y = 56 + CGFloat(row) * (side + 56)
            let card = UIView(frame: CGRect(x: x, y: y, width: side, height: side + 48))
            V1ZoomSources.shared.register(card, for: "recent:\(i)")
            let cover = UIImageView(frame: CGRect(x: 0, y: 0, width: side, height: side))
            cover.backgroundColor = .secondarySystemFill
            cover.layer.cornerRadius = 10
            cover.clipsToBounds = true
            cover.contentMode = .scaleAspectFill
            // 封面：本地文件 / 远程 URL 都走缓存；空封面/失败显示歌单语义占位
            let icon = UIImageView()
            icon.contentMode = .center
            icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 30, weight: .regular)
            icon.frame = cover.bounds
            icon.tintColor = UIColor.secondaryLabel.withAlphaComponent(0.5)
            cover.addSubview(icon)
            if c.2 == "__star__" {
                // 「我喜欢」卡片：和详情页、播放列表里的「我喜欢」用同一张自绘封面（粉底红心）
                icon.isHidden = true
                V1ArtworkBinder.bind(.favorites, imageView: cover, placeholder: icon)
            } else {
                V1ArtworkBinder.bind(V1Artwork.resolve(c.2, placeholder: .playlist),
                                     imageView: cover, placeholder: icon,
                                     placeholderKind: .playlist,
                                     placeholderTint: UIColor.secondaryLabel.withAlphaComponent(0.5))
            }
            let name = UILabel(frame: CGRect(x: 0, y: side + 6, width: side, height: 20))
            name.text = c.0
            name.font = .systemFont(ofSize: 15, weight: .medium)
            name.textColor = .label
            name.lineBreakMode = .byTruncatingTail
            let sub = UILabel(frame: CGRect(x: 0, y: side + 26, width: side, height: 16))
            sub.text = c.1
            sub.font = .systemFont(ofSize: 12)
            sub.textColor = .secondaryLabel
            card.addSubview(cover); card.addSubview(name); card.addSubview(sub)
            // 原生卡片自带阴影，封面底下不再自己铺一层
            card.isUserInteractionEnabled = true
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapRecentCard(_:)))
            card.addGestureRecognizer(tap)
            card.tag = 100 + i
            box.addSubview(card)
        }
        return box
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 0 else { return }
        let s = visibleSections[indexPath.row]
        if selecting {
            if hidden.contains(s.key) { hidden.remove(s.key) } else { hidden.insert(s.key) }
                return
        }
        let cell = tableView.cellForRow(at: indexPath)
        let source: (() -> UIView?)? = { [weak cell] in cell }
        cancelScheduledLibraryReload()
        // 资料库分类行：普通切入（从右侧滑入），不做 zoom 展开
        switch s.key {
        case "playlists":
            presentRightToLeft(V1LibraryPlaylistsController(), from: self)
        case "artists":
            presentRightToLeft(V1LibraryArtistsController(), from: self)
        case "albums":
            presentRightToLeft(V1LibraryAlbumsController(), from: self)
        case "songs":
            presentRightToLeft(V1LibrarySongsController(), from: self)
        case "downloaded":
            presentRightToLeft(V1LibraryDownloadsController(), from: self)
        default: break
        }
    }
}

/// 资料库 · 播放列表页（系统导航栏：官方玻璃 + 官方菜单，+ / 筛选 / ⋯ 三个菜单）
/// 下拉露出的搜索框（AM 式）：滚到顶部再往下拉 → 展开；往上滚 → 收起。
/// 由宿主页面在 scrollViewDidScroll 里调 `update(_:)`，查询词变化走 `onQuery`。
final class V1PullSearchBar: NSObject, UISearchBarDelegate {
    let bar = UISearchBar()
    private var heightConstraint: NSLayoutConstraint?
    private(set) var expanded = false
    var onQuery: ((String) -> Void)?
    var onToggle: ((Bool) -> Void)?
    private let collapsedHeight: CGFloat = 0
    private let expandedHeight: CGFloat = 52

    /// 收起时隐藏，展开时淡入
    private var container: UIView
    init(container: UIView, heightConstraint: NSLayoutConstraint?) {
        self.container = container
        self.heightConstraint = heightConstraint
        super.init()
        bar.placeholder = "搜索"
        bar.searchBarStyle = .minimal
        bar.backgroundImage = UIImage()
        bar.delegate = self
        bar.showsCancelButton = false
        bar.tintColor = .label
        bar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            bar.topAnchor.constraint(equalTo: container.topAnchor),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        container.clipsToBounds = true
        container.alpha = 0
    }

    func setExpanded(_ on: Bool, animated: Bool = true) {
        guard on != expanded else { return }
        expanded = on
        let apply = {
            self.heightConstraint?.constant = on ? self.expandedHeight : self.collapsedHeight
            self.container.alpha = on ? 1 : 0
            self.container.superview?.layoutIfNeeded()
        }
        if animated { UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) { apply() } }
        else { apply() }
        onToggle?(on)
        if !on { bar.resignFirstResponder() }
    }

    /// 每帧调用：下拉过顶展开、上滚收起
    func update(_ sv: UIScrollView) {
        let y = sv.contentOffset.y + sv.adjustedContentInset.top
        if !expanded, y < -70 { setExpanded(true) }
        else if expanded, y > 80, !bar.isFirstResponder { setExpanded(false) }
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        onQuery?(searchText)
    }
    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }
}

final class V1LibraryPlaylistsController: UIViewController, UITableViewDataSource, UITableViewDelegate,
                                          UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    /// 从「已下载 → 播放列表」进来时只显示整张都已下载的歌单（对应 FrontAM 的 downloadedPlaylists）
    private let initialDownloadOnly: Bool
    init(downloadOnly: Bool = false) {
        self.initialDownloadOnly = downloadOnly
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private let table = UITableView(frame: .zero, style: .plain)
    private var rows: [[String: Any]] = []
    private var sortMode = "名称"
    private var gridMode = false
    private var gridView: UICollectionView?
    private var favCount = 0
    /// 筛选：喜爱 / 下载（可同时开；都关 = 所有播放列表）
    private var query = ""
    private var searchPalette: V1PullSearchBar?
    private var listHeader: UIView?
    private var searchBoxView: UIView?
    private var filterFav = false
    private var filterDown = false
    private var addItem: UIBarButtonItem?
    private var filterItem: UIBarButtonItem?
    private var moreItem: UIBarButtonItem?

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(false, animated: false)
        let ap = UINavigationBarAppearance()
        ap.configureWithTransparentBackground()
        ap.titleTextAttributes = [.foregroundColor: UIColor.label]
        ap.largeTitleTextAttributes = [.foregroundColor: UIColor.label]
        navigationController?.navigationBar.standardAppearance = ap
        navigationController?.navigationBar.scrollEdgeAppearance = ap
        navigationController?.navigationBar.compactAppearance = ap
        navigationController?.navigationBar.tintColor = .label
        navigationController?.navigationBar.prefersLargeTitles = false

        navigationItem.title = ""
        navigationController?.navigationBar.prefersLargeTitles = false
        navigationItem.hidesBackButton = true
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "chevron.backward"),
            style: .plain, target: self, action: #selector(goBack))

        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"),
                                   style: .plain, target: nil, action: nil)
        let filter = UIBarButtonItem(image: UIImage(systemName: "line.3.horizontal.decrease"),
                                     style: .plain, target: nil, action: nil)
        let add = UIBarButtonItem(image: UIImage(systemName: "plus"),
                                  style: .plain, target: nil, action: nil)
        // AM 的做法：＋/☰ 在一枚胶囊里，⋯ 单独一个圆，中间留 12pt
        let spacer = UIBarButtonItem(barButtonSystemItem: .fixedSpace, target: nil, action: nil)
        spacer.width = 12
        navigationItem.rightBarButtonItems = [more, spacer, filter, add]
        moreItem = more; filterItem = filter; addItem = add

        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = UIColor.label.withAlphaComponent(0.12)
        // 标题属于内容，不属于顶栏
        let header = UIView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 56))
        let title = UILabel(frame: CGRect(x: 20, y: 6, width: view.bounds.width - 40, height: 41))
        title.text = "播放列表"
        title.font = .systemFont(ofSize: 34, weight: .bold)
        title.textColor = .label
        header.addSubview(title)
        // 下拉露出的搜索框（AM 式）：放在表头里，高度先给 0
        let searchBox = UIView(frame: .zero)
        searchBox.clipsToBounds = true
        searchBox.alpha = 0
        let searchH = NSLayoutConstraint(item: searchBox, attribute: .height,
                                         relatedBy: .equal, toItem: nil, attribute: .notAnAttribute,
                                         multiplier: 1, constant: 0)
        searchBox.addConstraint(searchH)
        header.addSubview(searchBox)
        self.searchPalette = V1PullSearchBar(container: searchBox, heightConstraint: searchH)
        self.searchPalette?.onQuery = { [weak self] q in
            guard let self else { return }
            self.query = q
            self.reload()
        }
        self.listHeader = header
        self.searchBoxView = searchBox
        self.searchPalette?.onToggle = { [weak self] on in
            guard let self, let header = self.listHeader, let box = self.searchBoxView else { return }
            let maxW = self.view.bounds.width
            let h: CGFloat = on ? 52 : 0
            box.frame = CGRect(x: 0, y: 56, width: maxW, height: h)
            header.frame = CGRect(x: 0, y: 0, width: maxW, height: 56 + h)
            self.table.tableHeaderView = header      // 重新挂载才会按新高度布局
            if !on {
                self.query = ""
                self.searchPalette?.bar.text = ""
                self.reload()
            }
        }
        table.tableHeaderView = header
        table.contentInsetAdjustmentBehavior = .never
        table.contentInsetAdjustmentBehavior = .never
        view.addSubview(table)

        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = 22
        layout.minimumInteritemSpacing = 12
        layout.sectionInset = UIEdgeInsets(top: 6, left: 20, bottom: 140, right: 20)
        let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.contentInsetAdjustmentBehavior = .never
        cv.dataSource = self
        cv.delegate = self
        cv.register(PlaylistGridCell.self, forCellWithReuseIdentifier: "plgrid")
        cv.register(PlaylistGridHeader.self,
                    forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                    withReuseIdentifier: "plgridhead")
        cv.isHidden = true
        view.addSubview(cv)
        gridView = cv
        // 诊断探针：-v1-grid 直接以网格模式启动（只为截图核对，不影响正常使用）
        if ProcessInfo.processInfo.arguments.contains("-v1-grid") { gridMode = true }
        if initialDownloadOnly {
            filterDown = true
            gridMode = true     // FrontAM 的 downloadedPlaylists 是网格
        }
        reload()
        buildMenus()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 返回时不带动画地恢复导航栏（和 zoom 收起同时做会看着像页面在漂）
        navigationController?.setNavigationBarHidden(false, animated: false)
    }

    private var didDebugAutoGridItem = false
    private var didDebugAutoListItem = false
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 诊断探针：-v1-listitem 自动点列表里第一张真实歌单（验证列表行普通 push → 详情）
        if !didDebugAutoListItem, ProcessInfo.processInfo.arguments.contains("-v1-listitem"), !gridMode {
            didDebugAutoListItem = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self else { return }
                let total = self.rows.count + self.plOffset
                guard total > 0 else { return }
                let target = self.plOffset < total ? self.plOffset : 0
                NSLog("[LISTITEM] row=\(target) rows=\(self.rows.count) offset=\(self.plOffset)")
                self.tableView(self.table, didSelectRowAt: IndexPath(row: target, section: 0))
            }
        }
        // 诊断探针：-v1-griditem 自动点第一张网格卡（验证卡片→详情→返回的 zoom 来源）
        guard gridMode, !didDebugAutoGridItem,
              ProcessInfo.processInfo.arguments.contains("-v1-griditem"),
              let cv = gridView, cv.numberOfItems(inSection: 0) > 0 else { return }
        didDebugAutoGridItem = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self, weak cv] in
            guard let self, let cv else { return }
            self.collectionView(cv, didSelectItemAt: IndexPath(item: 0, section: 0))
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 用导航栏真实底边，避免大标题残留把内容推到很下面
        let barBottom = navigationController.map { nav -> CGFloat in
            let f = nav.navigationBar.convert(nav.navigationBar.bounds, to: view)
            return f.maxY
        } ?? (view.safeAreaInsets.top + 44)
        // 标题要紧贴按钮行下方：表格整体上移 14，抵消导航栏与字体的内边距
        let y = max(barBottom, view.safeAreaInsets.top + 44) - 46
        table.frame = CGRect(x: 0, y: y, width: view.bounds.width, height: view.bounds.height - y)
        gridView?.frame = table.frame
    }

    private var filtering: Bool { filterFav || filterDown }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        searchPalette?.update(scrollView)
    }

    private func reload() {
        var list = LibraryStore.shared.playlists()
        func name(_ d: [String: Any]) -> String { (d["name"] as? String) ?? "" }
        // 名称：本地化 A-Z（大小写不敏感、数字按数值、中文按拼音）
        switch sortMode {
        case "名称":
            list.sort { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
        case "添加日期":
            list.reverse()                       // 库里是插入顺序，倒过来 = 新 → 旧
        case "上次播放日期":
            let rec = V1RecentOpen.shared.items(limit: 50)
            var ts: [String: Double] = [:]
            for e in rec { ts[e.id] = e.ts }
            list.sort { (ts[(($0["id"] as? String) ?? "")] ?? 0) > (ts[(($1["id"] as? String) ?? "")] ?? 0) }
        default:
            break
        }
        if filtering {
            let full = LibraryStore.shared.playlistsFull()
            let likedIDs = Set(LibraryStore.shared.favoriteSongs().map { Bridge.songIdentity($0) })
            list = list.filter { pl in
                let pname = name(pl)
                let songs = full.first { (($0["name"] as? String) ?? "") == pname }?["songs"] as? [[String: Any]] ?? []
                guard !songs.isEmpty else { return false }
                // 整张歌单的每一首都在「我喜欢」里 = 属于喜爱
                if filterFav && songs.allSatisfy({ likedIDs.contains(Bridge.songIdentity($0)) }) { return true }
                // 整张歌单的每一首都已下载 = 属于下载
                if filterDown && songs.allSatisfy({ LibraryStore.shared.meta(for: $0).downloaded }) { return true }
                return false
            }
        }
        if !query.isEmpty {
            list = list.filter { (($0["name"] as? String) ?? "").localizedCaseInsensitiveContains(query) }
        }
        rows = list
        favCount = LibraryStore.shared.favoriteSongs().count
        table.reloadData()
        gridView?.reloadData()
        table.isHidden = gridMode
        gridView?.isHidden = !gridMode
        view.setNeedsLayout()
        updateFilterIcon()
    }

    /// 筛选开启时 ☰ 变成蓝色实心圆（对齐参考图）
    private func updateFilterIcon() {
        let on = filtering
        filterItem?.image = UIImage(systemName: on ? "line.3.horizontal.decrease.circle.fill"
                                                  : "line.3.horizontal.decrease")
        filterItem?.tintColor = on ? .systemBlue : nil
    }

    private func buildMenus() {
        addItem?.menu = UIMenu(children: [
            UIAction(title: "新建播放列表", image: UIImage(systemName: "music.note.list")) { [weak self] _ in
                self?.createPlaylist()
            },
            UIAction(title: "创建新文件夹", image: UIImage(systemName: "folder.badge.plus")) { _ in },
        ])
        func sortAction(_ t: String) -> UIAction {
            // 选中的打勾 + 副标题（名称是 A-Z，日期类用「新→旧」）
            // 「更新日期」「播放列表类型」库里没有对应字段 → 置灰并标"暂无数据"，别让它看起来像坏了
            let unsupported = (t == "更新日期" || t == "播放列表类型")
            if unsupported {
                return UIAction(title: t, subtitle: "暂无数据", attributes: .disabled) { _ in }
            }
            let sub = (t == sortMode) ? (t == "名称" ? "A-Z" : "新 → 旧") : ""
            return UIAction(title: t, subtitle: sub, state: t == sortMode ? .on : .off) { [weak self] _ in
                self?.sortMode = t
                self?.reload()
                self?.buildMenus()
            }
        }
        // 筛选（可多选）：默认「所有播放列表」勾选；勾了喜爱/下载后「所有播放列表」自动不勾
        let favOn = filterFav, downOn = filterDown
        filterItem?.menu = UIMenu(children: [
            UIAction(title: "所有播放列表", image: UIImage(systemName: "music.note.list"),
                     state: (favOn || downOn) ? .off : .on) { [weak self] _ in
                guard let self else { return }
                self.filterFav = false
                self.filterDown = false
                self.reload()
                self.buildMenus()
            },
            UIAction(title: "喜爱", image: UIImage(systemName: "star"), state: favOn ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.filterFav.toggle()
                self.reload()
                self.buildMenus()
            },
            UIAction(title: "下载", image: UIImage(systemName: "arrow.down.circle"), state: downOn ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.filterDown.toggle()
                self.reload()
                self.buildMenus()
            },
        ])
        moreItem?.menu = UIMenu(children: [
            UIMenu(title: "显示方式", options: .displayInline, children: [
                UIAction(title: "网格", state: gridMode ? .on : .off) { [weak self] _ in
                    guard let self else { return }
                    self.gridMode = true
                    self.reload()
                    self.buildMenus()
                },
                UIAction(title: "列表", state: gridMode ? .off : .on) { [weak self] _ in
                    guard let self else { return }
                    self.gridMode = false
                    self.reload()
                    self.buildMenus()
                },
            ]),
            UIMenu(title: "排序", options: .displayInline, children: [
                sortAction("名称"), sortAction("添加日期"), sortAction("上次播放日期"),
                sortAction("更新日期"), sortAction("播放列表类型"),
            ]),
        ])
    }

    private func createPlaylist() {
        let a = UIAlertController(title: "新建播放列表", message: nil, preferredStyle: .alert)
        a.addTextField { $0.placeholder = "名称" }
        a.addAction(UIAlertAction(title: "创建", style: .default) { [weak self] _ in
            let name = a.textFields?.first?.text ?? ""
            guard !name.isEmpty else { return }
            _ = LibraryStore.shared.playlistCreate(name)
            self?.reload()
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(a, animated: true)
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }

    /// 筛选时只留对应的虚拟条：勾了「喜爱」才显示「我喜欢」那一行
    private var showFavRow: Bool { !filtering || filterFav }
    private var plOffset: Int { showFavRow ? 1 : 0 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count + plOffset }
    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat { 72 }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = PlaylistRowCell()
        if showFavRow && indexPath.row < plOffset {
            cell.configure(title: "我喜欢", subtitle: "\(favCount) 首", cover: "", isFav: true)
            V1ZoomSources.shared.register(cell, for: "plrow:lib:favorites")
        } else {
            guard indexPath.row >= plOffset else { return cell }
            let pl = rows[indexPath.row - plOffset]
            cell.configure(title: (pl["name"] as? String) ?? "",
                           subtitle: "\((pl["count"] as? Int) ?? 0) 首",
                           cover: (pl["cover"] as? String) ?? "", isFav: false)
            V1ZoomSources.shared.register(cell, for: "plrow:\(pl["id"] as? String ?? "")")
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if showFavRow && indexPath.row < plOffset {
            let fav = LibraryStore.shared.favoriteSongs()
            var it = ShelfItem()
            it.kind = .playlist
            it.id = "lib:favorites"
            it.title = "我喜欢"
            it.subtitle = "\(fav.count) 首"
            it.artwork = fav.first.flatMap { ($0["cover"] as? String) } ?? ""
            let vc = V1PlaylistDetailController(item: it, tracks: fav, favorites: true)
            // 列表行：普通切入
            (tabBarController as? V1RootController)?.ensurePlayerCollapsedForNavigation()
            navigationController?.pushViewController(vc, animated: true)
            navigationController?.setNavigationBarHidden(false, animated: false)
            (tabBarController as? V1RootController)?.bringGlassChromeToFront()
            return
        }
        guard indexPath.row >= plOffset else { return }
        let pl = rows[indexPath.row - plOffset]
        let name = (pl["name"] as? String) ?? ""
        let full = LibraryStore.shared.playlistsFull().first { ($0["name"] as? String) == name }
        let songs = full?["songs"] as? [[String: Any]] ?? []
        // 和资料库小卡片同一条路：push 进导航栈 + 纯主色展开页（不再用纯文字列表页）
        var it = ShelfItem()
        it.kind = .playlist
        it.id = (pl["id"] as? String) ?? name
        it.title = name
        it.subtitle = "\((pl["count"] as? Int) ?? songs.count) 首"
        it.artwork = (full?["cover"] as? String) ?? ""
        let vc = V1PlaylistDetailController(item: it, tracks: songs)
        if let cell = tableView.cellForRow(at: indexPath) as? PlaylistRowCell {
            vc.presetCover = cell.coverImageForMorph
        }
        // 列表行：普通切入（不做 zoom 展开，也不装旧的行形变动画）
        (tabBarController as? V1RootController)?.ensurePlayerCollapsedForNavigation()
        navigationController?.pushViewController(vc, animated: true)
        navigationController?.setNavigationBarHidden(false, animated: false)
        (tabBarController as? V1RootController)?.bringGlassChromeToFront()
    }
}

/// 播放列表行：封面 + 标题 + 首数
final class PlaylistRowCell: UITableViewCell {
    private let cover = UIImageView()
    private let placeholder = UIImageView()
    private let title = UILabel()
    private let sub = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        cover.layer.cornerRadius = 8
        cover.layer.cornerCurve = .continuous
        cover.clipsToBounds = true
        cover.backgroundColor = UIColor.secondarySystemFill
        contentView.addSubview(cover)
        placeholder.contentMode = .center
        placeholder.tintColor = .secondaryLabel
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        contentView.addSubview(placeholder)
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        title.textColor = .label
        contentView.addSubview(title)
        sub.font = .systemFont(ofSize: 13)
        sub.textColor = .secondaryLabel
        contentView.addSubview(sub)
        accessoryType = .disclosureIndicator
    }
    required init?(coder: NSCoder) { fatalError() }

    /// 形变转场用：当前封面图 + 它在窗口里的位置
    var coverImageForMorph: UIImage? { cover.image }
    var coverFrameInWindow: CGRect { cover.convert(cover.bounds, to: nil) }
    /// 系统 zoom 转场的来源视图
    var zoomSource: UIView { cover }

    func configure(title t: String, subtitle s: String, cover path: String, isFav: Bool) {
        title.text = t
        sub.text = s
        if isFav {
            // 图标按封面尺寸等比（0.34），和网格、详情页 Hero 同一比例
            V1ArtworkBinder.bind(.favorites, imageView: cover, placeholder: placeholder)
        } else {
            cover.contentMode = .scaleAspectFill
            cover.tintColor = nil
            cover.backgroundColor = UIColor.secondarySystemFill
            V1ArtworkBinder.bind(V1Artwork.resolve(path, placeholder: .playlist),
                                 imageView: cover, placeholder: placeholder,
                                 placeholderKind: .playlist)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cover.frame = CGRect(x: 16, y: 10, width: 52, height: 52)
        placeholder.frame = cover.frame
        let x = cover.frame.maxX + 12
        let w = bounds.width - x - 40
        title.frame = CGRect(x: x, y: 14, width: w, height: 22)
        sub.frame = CGRect(x: x, y: 38, width: w, height: 18)
    }
}

final class V1ZoomTransition: NSObject, UIViewControllerAnimatedTransitioning,
                              UIViewControllerTransitioningDelegate,
                              UIViewControllerInteractiveTransitioning {
    var isPresenting = true
    /// 这次收起是不是手指拖出来的；只有为真时 UIKit 才走可中断的交互转场
    var isInteractive = false

    var sourceFrame: CGRect = .zero
    var coverImage: UIImage?
    /// 转场开始前重新问一次迷你条的位置/封面（底栏可能被滚动或收起过）
    var refreshSource: (() -> Void)?

    /// 收起过程的状态：手指拖动和普通关闭共用同一套
    /// 打开：迷你播放器整体延展成播放页（页面从迷你条的宽度/底部位置长出来）
    /// 收起：页面跟着手指往下走，过了 20% 封面开始脱离页面飞向迷你条，100% 正好归位
    private struct Morph {
        let ctx: UIViewControllerContextTransitioning
        /// 真播放页：从头到尾就摆在最终位置，不移动、不追赶
        let page: UIView
        let player: V1PlayerController
        /// 自己画的假迷你条：形状/底色/圆角全部跟进度走
        let fake: UIView
        let surface: UIImageView
        let glass: UIVisualEffectView
        let miniCover: CGRect
        let pageCover: CGRect
        let barRect: CGRect
        let screenRect: CGRect
        let presenting: Bool
    }
    private var morph: Morph?
    private(set) var morphProgress: CGFloat = 0

    var sourceBarFrame: CGRect = .zero
    var sourceBarSnapshot: (() -> UIView?)?
    var setSourceHidden: ((Bool) -> Void)?

    func animationController(forPresented presented: UIViewController,
                             presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        isPresenting = true
        return self
    }

    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        isPresenting = false
        refreshSource?()
        return self
    }

    func interactionControllerForDismissal(using animator: UIViewControllerAnimatedTransitioning)
        -> UIViewControllerInteractiveTransitioning? {
        isInteractive ? self : nil
    }

    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { 0.9 }

    // MARK: - 交互式收起

    func startInteractiveTransition(_ ctx: UIViewControllerContextTransitioning) {
        _ = setupMorph(ctx, presenting: false)
    }

    func updateInteractiveTransition(_ percentComplete: CGFloat) {
        applyMorph(1 - percentComplete)
    }

    func finishInteractiveTransition() { animateMorph(to: 0, duration: 0.5) }
    func cancelInteractiveTransition() { animateMorph(to: 1, duration: 0.45) }

    // MARK: - 形变：只有一个进度

    @discardableResult
    private func setupMorph(_ ctx: UIViewControllerContextTransitioning, presenting: Bool) -> Bool {
        let container = ctx.containerView
        let page: UIView
        let player: V1PlayerController
        if presenting {
            guard let to = ctx.view(forKey: .to),
                  let p = ctx.viewController(forKey: .to) as? V1PlayerController
            else { ctx.completeTransition(false); return false }
            page = to; player = p
        } else {
            guard let from = ctx.view(forKey: .from),
                  let p = ctx.viewController(forKey: .from) as? V1PlayerController
            else { ctx.completeTransition(false); return false }
            page = from; player = p
        }

        var bar = sourceBarFrame
        if bar == .zero {
            bar = CGRect(x: 12, y: container.bounds.height - 96,
                         width: container.bounds.width - 24, height: 56)
        }

        // 真播放页：塞进盒子内部（被盒子裁切），形变时整页从盒子下方升起
        setSourceHidden?(true)          // 真实迷你条立刻退场，由盒子顶替
        page.backgroundColor = .clear
        page.autoresizingMask = []          // 关掉自动拉伸，页面 frame 由转场精确控制
        player.page.setBackgroundHidden(true)
        page.frame = container.bounds

        // 盒子：玻璃 + 封面模糊背景 + 里面的播放页
        let fake = UIView(frame: bar)
        fake.clipsToBounds = true
        fake.layer.cornerRadius = 18
        fake.backgroundColor = .clear
        container.addSubview(fake)

        // 容器就是一块 box，里面两层：
        //   第 1 层（底）：播放器背景（封面模糊图）
        //   第 2 层（上）：液态玻璃，接近贴满时淡出，只剩背景
        let surface = UIImageView()
        surface.contentMode = .scaleAspectFill
        surface.clipsToBounds = true
        surface.backgroundColor = UIColor(white: 0.10, alpha: 1)
        surface.image = player.backdropImage
        surface.frame = CGRect(origin: .zero, size: bar.size)
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        fake.addSubview(surface)

        let fakeGlass: UIVisualEffectView
        if #available(iOS 26.0, *) {
            fakeGlass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        } else {
            fakeGlass = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        }
        fakeGlass.frame = fake.bounds
        fakeGlass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        fakeGlass.isUserInteractionEnabled = false
        fake.addSubview(fakeGlass)     // 页面不在这里：它在容器里，用 mask 裁切

        var pageCover = player.coverRect(in: container)
        if pageCover == .zero {
            let w = container.bounds.width * 0.84
            pageCover = CGRect(x: (container.bounds.width - w) / 2,
                               y: container.bounds.height * 0.111, width: w, height: w)
        }

        morph = Morph(ctx: ctx, page: page, player: player, fake: fake,
                      surface: surface, glass: fakeGlass,
                      miniCover: sourceFrame, pageCover: pageCover,
                      barRect: bar, screenRect: container.bounds, presenting: presenting)
        applyMorph(presenting ? 0 : 1)
        // 关键：先把起始状态真的排一遍，否则动画块同步执行时会直接从「终态」起跑
        page.setNeedsLayout()
        page.layoutIfNeeded()
        return true
    }

    /// p = 0 迷你条，p = 1 完整播放页。所有层都由这一个值驱动
    /// 分段线性插值
    private func piecewise(_ x: CGFloat, _ pts: [(CGFloat, CGFloat)]) -> CGFloat { return smooth(x, pts) }

    /// 单调三次插值（Fritsch–Carlson）：速度连续、不会过冲。
    /// 分段线性在每个节点会有速度突变（观感就是「抖一下」），所以这里换成平滑曲线。
    private func smooth(_ x: CGFloat, _ pts: [(CGFloat, CGFloat)]) -> CGFloat {
        let n = pts.count
        if n == 0 { return 0 }
        if n == 1 { return pts[0].1 }
        if x <= pts[0].0 { return pts[0].1 }
        if x >= pts[n-1].0 { return pts[n-1].1 }
        var d = [CGFloat](repeating: 0, count: n-1)
        for i in 0..<(n-1) {
            let dx = pts[i+1].0 - pts[i].0
            d[i] = dx == 0 ? 0 : (pts[i+1].1 - pts[i].1) / dx
        }
        var m = [CGFloat](repeating: 0, count: n)
        m[0] = d[0]; m[n-1] = d[n-2]
        for i in 1..<(n-1) {
            if d[i-1] * d[i] <= 0 { m[i] = 0 }
            else { m[i] = (d[i-1] + d[i]) / 2 }
        }
        for i in 0..<(n-1) {
            if d[i] == 0 { m[i] = 0; m[i+1] = 0; continue }
            let a = m[i] / d[i], b = m[i+1] / d[i]
            let s = a*a + b*b
            if s > 9 {
                let t = 3 / s.squareRoot()
                m[i] = t * a * d[i]
                m[i+1] = t * b * d[i]
            }
        }
        var k = 0
        while k < n-1 && x > pts[k+1].0 { k += 1 }
        let x0 = pts[k].0, x1 = pts[k+1].0
        let y0 = pts[k].1, y1 = pts[k+1].1
        let h = x1 - x0
        let t = (x - x0) / h
        let t2 = t*t, t3 = t2*t
        let h00 = 2*t3 - 3*t2 + 1
        let h10 = t3 - 2*t2 + t
        let h01 = -2*t3 + 3*t2
        let h11 = t3 - t2
        return h00*y0 + h10*h*m[k] + h01*y1 + h11*h*m[k+1]
    }

    private func piecewiseLinear(_ x: CGFloat, _ pts: [(CGFloat, CGFloat)]) -> CGFloat {
        if pts.isEmpty { return 0 }
        if x <= pts[0].0 { return pts[0].1 }
        for i in 1..<pts.count {
            let (x0, y0) = pts[i-1], (x1, y1) = pts[i]
            if x <= x1 {
                let t = (x - x0) / max(0.0001, x1 - x0)
                return y0 + (y1 - y0) * t
            }
        }
        return pts[pts.count-1].1
    }

    /// 所有曲线都来自 AM 240fps 录屏实测

    /// p=0 迷你条 → p=1 完整播放页。曲线全部来自 AM 240fps 实测。
    private func applyMorph(_ progress: CGFloat) {
        guard let m = morph else { return }
        let p = max(0, min(1, progress))
        morphProgress = p
        let W = m.screenRect.width, H = m.screenRect.height

        // ① 盒子：高度/宽度（含 97% 平台期 + 最后跳满）
        // 高度：AM 录屏逐帧实测（60fps，点按后量面板顶边，p=t/0.55）
        let hRatio = piecewise(p, [(0, 0), (0.03, 0.19), (0.06, 0.26), (0.09, 0.355),
                                   (0.12, 0.445), (0.15, 0.525), (0.18, 0.61), (0.21, 0.675),
                                   (0.24, 0.735), (0.27, 0.79), (0.30, 0.835), (0.335, 0.87),
                                   (0.365, 0.90), (0.395, 0.92), (0.455, 0.94), (0.576, 0.983),
                                   (0.667, 0.993), (0.79, 0.998), (1, 1.0)])
        let wRatio = piecewise(p, [(0, 0), (0.04, 0.55), (0.14, 0.80), (0.26, 0.94), (0.46, 0.97), (1, 1)])
        let bar = m.barRect
        // 盒子底边从「迷你条底边」开始，最后才落到屏幕底边
        let boxH = bar.height + (H - bar.height) * hRatio
        let boxW = bar.width + (W - bar.width) * wRatio
        let bottom = bar.maxY + (H - bar.maxY) * hRatio
        let boxRect = CGRect(x: (W - boxW) / 2, y: bottom - boxH, width: boxW, height: boxH)
        m.fake.frame = boxRect
        m.fake.layer.cornerRadius = p > 0.985 ? 0 : (24 + 31 * min(1, p / 0.06))

        // ② 面板实体化：封面模糊背景按实测亮度接管，玻璃后段退场
        m.surface.alpha = piecewise(p, [(0, 0.35), (0.10, 0.60), (0.21, 0.76), (0.31, 0.86),
                                        (0.42, 0.92), (0.52, 0.95), (0.83, 0.97), (1, 1.0)])
        m.glass.alpha = piecewise(p, [(0, 1), (0.31, 0.85), (0.52, 0.5), (0.75, 0.2), (0.96, 0)])

        // ③ 封面：从迷你条缩略图长成播放页封面（左侧 8%，顶边跟着盒子）
        let coverRatio = piecewise(p, [(0, 40 / W), (0.10, 0.34), (0.20, 0.54), (0.30, 0.70),
                                       (0.45, 0.78), (0.60, 0.82), (0.80, 0.84), (1, 0.84)])
        let cw = W * coverRatio
        let miniX = bar.minX + 8
        let miniY = bar.midY - cw / 2
        let attachedY = boxRect.minY + 48
        let pageY = H * 0.111
        let settle = min(1, max(0, (p - 0.35) / 0.45))
        let settleS = settle * settle * (3 - 2 * settle)
        let kk = min(1, max(0, p / 0.10))
        let kkS = kk * kk * (3 - 2 * kk)
        let cx = miniX + (W * 0.08 - miniX) * kkS
        let cyBase = miniY + (attachedY - miniY) * kkS
        let cy = cyBase + (pageY - cyBase) * settleS
        m.player.page.setCoverMorphRectOverride(CGRect(x: cx, y: cy, width: cw, height: cw),
                                               radius: 8 + 2 * min(1, p))

        // ④ 页面内容：从盒子还没露出来的下方非线性上移
        let rise = piecewise(p, [(0, 0.62), (0.10, 0.42), (0.20, 0.30), (0.30, 0.22),
                                 (0.52, 0.10), (0.75, 0.03), (1, 0)])
        // 用 mask 把页面裁成盒子的形状（页面始终铺满容器，frame 不动）
        if let mask = m.page.layer.mask as? CAShapeLayer {
            let path = UIBezierPath(roundedRect: boxRect, cornerRadius: m.fake.layer.cornerRadius)
            mask.path = path.cgPath
            mask.fillColor = UIColor.black.cgColor
        }
        m.player.page.riseOffset = H * rise
        m.page.alpha = 1

        // ⑤ 迷你条那行：贴在盒子顶边，前段退场
    }

    private func animateMorph(to end: CGFloat, duration: TimeInterval) {
        guard let m = morph else { return }
        let remain = abs(end - morphProgress)
        UIView.animate(withDuration: max(0.25, duration * remain), delay: 0,
                       options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.applyMorph(end)
        } completion: { _ in
            self.applyMorph(end)
            self.finishMorph()
        }
        morphProgress = end
    }

    private func finishMorph() {
        guard let m = morph else { return }
        morph = nil
        m.fake.removeFromSuperview()

        m.page.alpha = 1
        m.page.transform = .identity
        m.page.frame = m.ctx.containerView.bounds
        m.page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        setSourceHidden?(false)
        m.page.layer.mask = nil
        m.player.page.setBackgroundHidden(false)
        m.player.page.setCoverMorphRectOverride(nil, radius: 10)
        m.player.page.riseOffset = 0
        m.page.removeFromSuperview()
        m.page.frame = m.ctx.containerView.bounds
        m.page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        m.ctx.containerView.addSubview(m.page)
        m.player.setBackdropHidden(false)
        m.player.restoreChromeAlpha()
        setSourceHidden?(false)
        if m.presenting {
            m.ctx.completeTransition(true)
        } else if morphProgress > 0.5 {
            if isInteractive { m.ctx.cancelInteractiveTransition() }
            m.ctx.completeTransition(false)
        } else {
            m.page.removeFromSuperview()
            if isInteractive { m.ctx.finishInteractiveTransition() }
            m.ctx.completeTransition(true)
        }
        isInteractive = false
        morphProgress = 0
    }

    private func targetRect(in container: UIView) -> CGRect {
        let w = container.bounds.width * 0.84
        let h = w
        let x = (container.bounds.width - w) / 2
        let y = container.bounds.height * 0.111
        return CGRect(x: x, y: y, width: w, height: h)
    }

    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        if isPresenting {
            guard setupMorph(ctx, presenting: true) else { return }
            animateMorph(to: 1, duration: 0.55)
        } else {
            guard setupMorph(ctx, presenting: false) else { return }
            animateMorph(to: 0, duration: 0.5)
        }
    }
}

// MARK: - 搜索页

/// 从搜索页选中的歌，播放页启动时优先播放它
final class V1PendingSong {
    static let shared = V1PendingSong()
    var song: [String: Any]?
    /// 2026-12-01：可选队列（Qobuz 专辑/歌单点一首 → 整张连播）
    var queue: [[String: Any]]?
}

final class V1SearchController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    // MARK: 控件
    private let titleLabel = UILabel()
    private let bar = UIView()
    /// 官方 Liquid Glass（UIGlassEffect）。不再叠加自绘的实心层/淡白层 ——
    ///   直接用它本来的样子，才是 AM 那个材质。
    private let barGlass = UIVisualEffectView(effect: UIVisualEffect())
    private let magnifier = UIImageView(image: UIImage(systemName: "magnifyingglass",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)))
    private let field = UITextField()
    private let closeBtn = UIButton(type: .system)
    private let closeCircle = UIView()
    /// SEARCH-03 迁移：C3 原生玻璃分类栏
    /// （系统玻璃底板 + 系统 liquid lens + 分段文字；整体放大由 wrapper 上的自定义 transform 提供）
    private let scopeBar = V1GlassScopeBar()
    /// 唯一选中状态源：只由 scopeBar.onCommit 写入
    private var scopeIndex = 0
    private let table = UITableView(frame: .zero, style: .plain)

    // MARK: 分类网格（SEARCH-02）
    private let categories: [(title: String, color: UIColor, asset: String)] = [
        ("C-Pop",           UIColor(red: 1.00, green: 0.18, blue: 0.33, alpha: 1), "cat_cpop"),
        ("国际流行",         UIColor(red: 1.00, green: 0.22, blue: 0.37, alpha: 1), "cat_intlpop"),
        ("另类音乐",         UIColor(red: 0.78, green: 0.70, blue: 0.00, alpha: 1), "cat_alt"),
        ("国语流行",         UIColor(red: 1.00, green: 0.29, blue: 0.39, alpha: 1), "cat_mandopop"),
        ("K-Pop",           UIColor(red: 1.00, green: 0.18, blue: 0.39, alpha: 1), "cat_kpop"),
        ("粤语流行",         UIColor(red: 1.00, green: 0.35, blue: 0.43, alpha: 1), "cat_cantopop"),
        ("嘻哈/说唱",        UIColor(red: 0.29, green: 0.36, blue: 0.84, alpha: 1), "cat_hiphop"),
        ("Apple Music 独家", UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1), "cat_exclusive"),
        ("R&B",             UIColor(red: 0.48, green: 0.35, blue: 0.97, alpha: 1), "cat_rnb"),
        ("睡觉",             UIColor(red: 0.29, green: 0.23, blue: 0.55, alpha: 1), "cat_sleep"),
        ("爵士乐",           UIColor(red: 0.20, green: 0.62, blue: 0.86, alpha: 1), "cat_jazz"),
        ("影视原声",         UIColor(red: 0.64, green: 0.42, blue: 0.90, alpha: 1), "cat_soundtrack"),
        ("排行榜",           UIColor(red: 0.62, green: 0.58, blue: 0.10, alpha: 1), "cat_charts"),
        ("怀旧",             UIColor(red: 0.74, green: 0.32, blue: 0.66, alpha: 1), "cat_throwback"),
        ("假期",             UIColor(red: 0.25, green: 0.72, blue: 0.80, alpha: 1), "cat_holiday"),
        ("运动",             UIColor(red: 0.40, green: 0.62, blue: 0.24, alpha: 1), "cat_workout"),
        ("乡村音乐",         UIColor(red: 0.90, green: 0.55, blue: 0.20, alpha: 1), "cat_country"),
        ("摇滚",             UIColor(red: 0.86, green: 0.30, blue: 0.24, alpha: 1), "cat_rock"),
        ("愉快",             UIColor(red: 0.95, green: 0.62, blue: 0.18, alpha: 1), "cat_happy"),
        ("通勤",             UIColor(red: 0.20, green: 0.56, blue: 0.52, alpha: 1), "cat_commute"),
        ("户外",             UIColor(red: 0.30, green: 0.60, blue: 0.28, alpha: 1), "cat_outdoor"),
        ("周末时光",         UIColor(red: 0.60, green: 0.32, blue: 0.62, alpha: 1), "cat_weekend"),
        ("舞曲",             UIColor(red: 0.24, green: 0.72, blue: 0.52, alpha: 1), "cat_dance"),
        ("励志",             UIColor(red: 0.72, green: 0.20, blue: 0.28, alpha: 1), "cat_motivation"),
        ("工作",             UIColor(red: 0.22, green: 0.52, blue: 0.42, alpha: 1), "cat_work"),
        ("古典音乐",         UIColor(red: 0.56, green: 0.42, blue: 0.86, alpha: 1), "cat_classical"),
        ("减压",             UIColor(red: 0.20, green: 0.52, blue: 0.56, alpha: 1), "cat_chill"),
        ("空间音频",         UIColor(red: 0.86, green: 0.25, blue: 0.30, alpha: 1), "cat_spatial"),
        ("健身",             UIColor(red: 0.66, green: 0.68, blue: 0.16, alpha: 1), "cat_fitness"),
        ("DJ 混音",          UIColor(red: 0.34, green: 0.58, blue: 0.40, alpha: 1), "cat_djmix"),
        ("电子",             UIColor(red: 0.30, green: 0.66, blue: 0.54, alpha: 1), "cat_electronic"),
        ("J-Pop",           UIColor(red: 0.90, green: 0.36, blue: 0.52, alpha: 1), "cat_jpop"),
        ("日本动漫音乐",     UIColor(red: 0.56, green: 0.44, blue: 0.92, alpha: 1), "cat_anime"),
        ("亲子",             UIColor(red: 0.36, green: 0.68, blue: 0.36, alpha: 1), "cat_kids"),
        ("蓝调",             UIColor(red: 0.30, green: 0.50, blue: 0.82, alpha: 1), "cat_blues"),
        ("年代之声",         UIColor(red: 0.72, green: 0.54, blue: 0.22, alpha: 1), "cat_decades"),
        ("2010 年代",        UIColor(red: 0.86, green: 0.68, blue: 0.16, alpha: 1), "cat_2010s"),
        ("2000 年代",        UIColor(red: 0.86, green: 0.68, blue: 0.16, alpha: 1), "cat_2000s"),
        ("90 年代",          UIColor(red: 0.86, green: 0.68, blue: 0.16, alpha: 1), "cat_90s"),
        ("80 年代",          UIColor(red: 0.86, green: 0.68, blue: 0.16, alpha: 1), "cat_80s"),
        ("70 年代",          UIColor(red: 0.86, green: 0.68, blue: 0.16, alpha: 1), "cat_70s"),
        ("音乐视频",         UIColor(red: 0.34, green: 0.42, blue: 0.84, alpha: 1), "cat_mv"),
        ("2026 年度音乐回忆", UIColor(red: 0.60, green: 0.50, blue: 0.92, alpha: 1), "cat_replay"),
        ("打游戏",           UIColor(red: 0.86, green: 0.46, blue: 0.48, alpha: 1), "cat_gaming"),
        ("拉丁音乐",         UIColor(red: 0.86, green: 0.36, blue: 0.50, alpha: 1), "cat_latin"),
        ("不插电",           UIColor(red: 0.28, green: 0.52, blue: 0.72, alpha: 1), "cat_acoustic"),
        ("就餐与下厨",       UIColor(red: 0.62, green: 0.42, blue: 0.20, alpha: 1), "cat_dining"),
        ("创作与制作",       UIColor(red: 0.58, green: 0.42, blue: 0.16, alpha: 1), "cat_production"),
        ("派对",             UIColor(red: 0.70, green: 0.30, blue: 0.62, alpha: 1), "cat_party"),
        ("家庭",             UIColor(red: 0.30, green: 0.62, blue: 0.36, alpha: 1), "cat_family"),
        ("独立音乐",         UIColor(red: 0.28, green: 0.66, blue: 0.62, alpha: 1), "cat_indie"),
    ]
    private let grid: UICollectionView = {
        let l = UICollectionViewFlowLayout()
        l.minimumInteritemSpacing = 12
        l.minimumLineSpacing = 12
        l.sectionInset = UIEdgeInsets(top: 16, left: 20, bottom: 24, right: 20)
        let v = UICollectionView(frame: .zero, collectionViewLayout: l)
        v.backgroundColor = .clear
        v.alwaysBounceVertical = true
        v.showsVerticalScrollIndicator = false
        // SEARCH-02：.always ⇒ 系统把「标签栏 + 底部安全区」自动加进 contentInset；
        //   我们在下面再叠 56pt 让出迷你条（48+8），两者相加不会重复计算
        v.contentInsetAdjustmentBehavior = .always
        return v
    }()

    // MARK: 状态
    private var active = false
    private var barTop: NSLayoutConstraint!
    private var titleTop: NSLayoutConstraint!
    private var barTrailing: NSLayoutConstraint!
    private var results: [[String: Any]] = []
    private var recents: [[String: Any]] = []
    private var searchTask: Task<Void, Never>?
    private static let recentsKey = "v1.search.recents.v2"
    private static let recentsLimit = 8

    private var showingRecents: Bool {
        active && (field.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    // MARK: - 生命周期

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.backgroundColor = V1CustomBG.hasBackground ? .clear : UIColor.systemBackground
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.systemBackground
        // 自绘标题/搜索框，不用系统导航栏（否则内容整体被下推约 44pt）
        navigationController?.setNavigationBarHidden(true, animated: false)
        loadRecents()
        setupTitle()
        setupBar()
        setupScope()
        setupTable()
        setupGrid()
        layoutAll()
        view.bringSubviewToFront(scopeBar)       // 保证叠在 table / grid 之上
        table.isHidden = true          // 首页只看分类网格；输入态才显示列表
    }

    private func setupTitle() {
        titleLabel.text = "搜索"
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.textColor = .label
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)
    }

    private func setupBar() {
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)

        // 搜索框 = 一块官方 Liquid Glass 胶囊，不加任何自绘填充层。
        //   之前叠了「实心层 + 6% 淡白」，深色下填充被从 31 抬到 48。
        barGlass.layer.cornerRadius = 22
        barGlass.layer.cornerCurve = .continuous
        barGlass.clipsToBounds = true
        barGlass.translatesAutoresizingMaskIntoConstraints = false
        if #available(iOS 26.0, *) {
            barGlass.effect = UIGlassEffect(style: .regular)
        } else {
            barGlass.effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        bar.addSubview(barGlass)

        bar.layer.borderWidth = 0.5
        bar.layer.borderColor = UIColor.separator.cgColor
        bar.layer.cornerRadius = 22
        bar.layer.cornerCurve = .continuous

        magnifier.tintColor = .label
        magnifier.contentMode = .scaleAspectFit
        magnifier.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(magnifier)

        field.textColor = .label
        field.tintColor = .label
        field.font = .systemFont(ofSize: 17)
        field.attributedPlaceholder = NSAttributedString(
            string: "艺人、歌曲、歌词以及更多内容",
            attributes: [.foregroundColor: UIColor.placeholderText])
        field.delegate = self
        field.addTarget(self, action: #selector(fieldBeganEditing), for: .editingDidBegin)
        field.addTarget(self, action: #selector(fieldChanged), for: .editingChanged)
        field.returnKeyType = .search
        field.translatesAutoresizingMaskIntoConstraints = false
        // SEARCH-02：系统清除按钮只清空文字，不退出输入态（与右侧 ✕ 退出搜索互不干扰）
        field.clearButtonMode = .whileEditing
        bar.addSubview(field)

        let sym = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        // M3：取消圆自带玻璃底层 + 细描边（不再只依赖系统 glass 按钮的默认外观）。
        //   按钮本体退化成"透明图片按钮"，避免与底层玻璃叠成两层玻璃。
        let cancelGlass: UIVisualEffectView
        if #available(iOS 26.0, *) {
            cancelGlass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        } else {
            cancelGlass = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
        }
        cancelGlass.isUserInteractionEnabled = false
        cancelGlass.layer.cornerRadius = 22
        cancelGlass.layer.cornerCurve = .continuous
        cancelGlass.clipsToBounds = true
        cancelGlass.translatesAutoresizingMaskIntoConstraints = false
        closeCircle.addSubview(cancelGlass)
        closeCircle.clipsToBounds = true
        closeCircle.layer.cornerRadius = 22
        closeCircle.layer.cornerCurve = .continuous
        closeCircle.layer.borderWidth = 0.75
        closeCircle.layer.borderColor = UIColor.separator.cgColor
        NSLayoutConstraint.activate([
            cancelGlass.topAnchor.constraint(equalTo: closeCircle.topAnchor),
            cancelGlass.bottomAnchor.constraint(equalTo: closeCircle.bottomAnchor),
            cancelGlass.leadingAnchor.constraint(equalTo: closeCircle.leadingAnchor),
            cancelGlass.trailingAnchor.constraint(equalTo: closeCircle.trailingAnchor),
        ])
        var plainCfg = UIButton.Configuration.plain()
        plainCfg.image = UIImage(systemName: "xmark", withConfiguration: sym)
        plainCfg.baseForegroundColor = .label
        closeBtn.configuration = plainCfg
        closeBtn.addTarget(self, action: #selector(tapClose), for: .touchUpInside)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        // SEARCH-03 修正：容器交互曾被禁用 ⇒ hitTest 直接返回 nil，内部 ✕ 永远收不到点击。
        //   玻璃层 cancelGlass 已是 isUserInteractionEnabled = false，不会拦触摸。
        closeCircle.isUserInteractionEnabled = true
        closeCircle.alpha = 0
        closeCircle.translatesAutoresizingMaskIntoConstraints = false
        closeCircle.addSubview(closeBtn)
        view.addSubview(closeCircle)

        NSLayoutConstraint.activate([
            barGlass.topAnchor.constraint(equalTo: bar.topAnchor),
            barGlass.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            barGlass.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            barGlass.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 44),
            magnifier.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            magnifier.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            magnifier.widthAnchor.constraint(equalToConstant: 20),
            magnifier.heightAnchor.constraint(equalToConstant: 20),
            field.leadingAnchor.constraint(equalTo: magnifier.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
            field.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            // SEARCH-04：AM 的取消圆直径 = 搜索框高度 = 44pt，右边距 20，与框间隙 11
            closeCircle.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 11),
            closeCircle.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            closeCircle.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            closeCircle.widthAnchor.constraint(equalToConstant: 44),
            closeCircle.heightAnchor.constraint(equalToConstant: 44),
            closeBtn.centerXAnchor.constraint(equalTo: closeCircle.centerXAnchor),
            closeBtn.centerYAnchor.constraint(equalTo: closeCircle.centerYAnchor),
            // 命中矩形与 44×44 玻璃圆面等大，圆内任意点都可点
            closeBtn.widthAnchor.constraint(equalToConstant: 44),
            closeBtn.heightAnchor.constraint(equalToConstant: 44),
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(beginSearch))
        tap.cancelsTouchesInView = false
        bar.addGestureRecognizer(tap)
    }

    private func setupScope() {
        // SEARCH-03 迁移：玻璃底板 / liquid lens / 分段文字同属 scopeBar 一个控件
        scopeBar.onCommit = { [weak self] idx in
            guard let self else { return }
            guard idx != self.scopeIndex else { return }
            self.scopeIndex = idx       // 先落唯一状态源
            self.scopeChanged()         // 再触发一次搜索（最多一次）
        }
        scopeBar.alpha = 0
        scopeBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scopeBar)
    }

    private func setupTable() {
        table.backgroundColor = .clear
        table.separatorColor = .separator
        table.dataSource = self
        table.delegate = self
        table.keyboardDismissMode = .onDrag
        // SEARCH-02 修订①：底部再让出迷你条（胶囊 48 + 间距 8）。
        //   contentInsetAdjustmentBehavior 保持默认 .automatic ⇒ 系统把标签栏 + 底部安全区
        //   自动加进 adjustedContentInset，这 56pt 是叠加在它之上的，不与系统避让重复。
        table.contentInset.bottom = 56
        table.scrollIndicatorInsets.bottom = 56
        // SEARCH-04：对齐 AM 列表 —— 行高 76、封面 56（上下各留 10）、文本左 88 起
        table.rowHeight = 76
        table.separatorInset = UIEdgeInsets(top: 0, left: 88, bottom: 0, right: 0)
        // iOS 15+ 默认会在首个 section header 上加约 22pt 预处理留白，AM 没有
        table.sectionHeaderTopPadding = 0
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
    }

    private func setupGrid() {
        grid.dataSource = self
        grid.delegate = self
        grid.register(V1CategoryCell.self, forCellWithReuseIdentifier: V1CategoryCell.reuseID)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.contentInset.bottom = 56          // 底部让出迷你条（48）+ 间距
        grid.scrollIndicatorInsets.bottom = 56
        view.insertSubview(grid, belowSubview: bar)
    }

    private func layoutAll() {
        titleTop = titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8)
        barTop = bar.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12)
        barTrailing = bar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20)
        NSLayoutConstraint.activate([
            titleTop,
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            barTop,
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            barTrailing,
            scopeBar.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 14),
            scopeBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            scopeBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            scopeBar.heightAnchor.constraint(equalToConstant: 36),
            table.topAnchor.constraint(equalTo: scopeBar.bottomAnchor, constant: 8),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // SEARCH-02：列表底部跟随键盘（收起时 = 屏幕底部），不再手算安全区
            table.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            grid.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 16),
            grid.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if active { endSearch() }
    }

    // MARK: - 进入 / 退出搜索
    /// 焦点落进输入框时也要进入搜索态（点击往往直接落在 UITextField 上，
    ///   容器上的 tap 手势收不到这次触摸 —— 必须由这个代理回调兜住）
    func textFieldDidBeginEditing(_ textField: UITextField) {
        if !active { beginSearch() }
    }

    @objc private func fieldBeganEditing() {
        if !active { beginSearch() }
    }

    @objc private func beginSearch() {
        guard !active else { return }
        guard isViewLoaded else { loadViewIfNeeded(); return }
        active = true
        field.becomeFirstResponder()
        loadRecents()
        table.reloadData()               // 进搜索态必须先刷新：否则表里还是空结果，最近搜索不显示
        titleTop.constant = -60          // 标题移出屏幕，搜索框随之上移到顶部（比状态栏低约 4pt）
        barTrailing.constant = -75       // 右侧让出 44pt 关闭圆 + 20 右边距 + 11 间隙
        table.isHidden = false           // SEARCH-02：输入态显示列表（与网格互斥）
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.grid.alpha = 0
            self.grid.transform = CGAffineTransform(translationX: 0, y: 8)
            self.grid.isUserInteractionEnabled = false
            self.titleLabel.alpha = 0
            self.closeCircle.alpha = 1
            self.scopeBar.alpha = 1
            self.bar.layer.borderWidth = 0.75
            self.view.layoutIfNeeded()
        }
    }

    @objc private func tapClose() {
        endSearch()
    }

    private func endSearch() {
        active = false
        field.resignFirstResponder()
        field.text = ""
        results = []
        titleTop.constant = 8
        barTrailing.constant = -20       // 静态态搜索框占满宽度
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.grid.alpha = 1
            self.grid.transform = .identity
            self.grid.isUserInteractionEnabled = true
            self.table.isHidden = true      // 两态互斥：回首页时列表必须收掉，不留残留
            self.titleLabel.alpha = 1
            self.closeCircle.alpha = 0
            self.scopeBar.alpha = 0
            self.bar.layer.borderWidth = 0.5
            self.view.layoutIfNeeded()
        }
    }

    // MARK: - 输入
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        runSearchNow(textField.text ?? "")
        return true
    }

    @objc private func fieldChanged() {
        if !active { beginSearch() }
        let kw = (field.text ?? "").trimmingCharacters(in: .whitespaces)
        if kw.isEmpty {
            results = []
            table.reloadData()
            return
        }
        runSearchNow(kw)
    }

    @objc private func scopeChanged() {
        let kw = (field.text ?? "").trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { table.reloadData(); return }
        runSearchNow(kw)
    }

    private func runSearchNow(_ raw: String) {
        let kw = raw.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        searchTask?.cancel()
        searchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled { return }
            await self.performSearch(kw)
        }
    }

    @MainActor
    private func performSearch(_ kw: String) async {
        if scopeIndex == 1 {
            let all = LibraryStore.shared.tracksSnapshot()
            let lower = kw.lowercased()
            results = all.filter { t in
                let title = ((t["title"] as? String) ?? (t["name"] as? String) ?? "").lowercased()
                let artist = ((t["artist"] as? String) ?? "").lowercased()
                let album = ((t["album"] as? String) ?? "").lowercased()
                return title.contains(lower) || artist.contains(lower) || album.contains(lower)
            }
        } else {
            let songs = await KugouService.shared.search(keyword: kw, page: 1, limit: 24)
            let artists = await KugouService.shared.searchArtists(keyword: kw)
            if Task.isCancelled { return }
            var merged: [[String: Any]] = []
            // 歌曲在前；艺人只取最像的 2 个（之前一堆「情敌周杰伦」这种噪声艺人把歌曲全顶下去了）
            for var sg in songs {
                sg["kind"] = "歌曲"
                merged.append(sg)
            }
            let exact = artists.filter { (($0["name"] as? String) ?? "") == kw }
            for a in (exact + artists.filter { (($0["name"] as? String) ?? "") != kw }).prefix(2) {
                var m = a
                m["kind"] = "艺人"
                merged.append(m)
            }
            results = merged
            remember(kw, from: songs.first ?? [:])
        }
        table.reloadData()
    }

    /// 外部入口（底部搜索框提交）：进入搜索态并立即搜索
    func runSearch(keyword kw: String) {
        let k = kw.trimmingCharacters(in: .whitespaces)
        guard !k.isEmpty else { return }
        loadViewIfNeeded()          // 视图没加载就调 beginSearch 会撞空约束（真死过）
        beginSearch()
        field.text = k
        runSearchNow(k)
    }

    // MARK: - 最近搜索
    private func loadRecents() {
        guard let data = UserDefaults.standard.data(forKey: Self.recentsKey),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { recents = []; return }
        recents = arr
    }

    private func saveRecents() {
        if let data = try? JSONSerialization.data(withJSONObject: recents) {
            UserDefaults.standard.set(data, forKey: Self.recentsKey)
        }
    }

    private func remember(_ kw: String, from song: [String: Any]) {
        let entry: [String: Any] = [
            "kw": kw,
            "type": "歌曲",
            "title": (song["title"] as? String) ?? (song["name"] as? String) ?? kw,
            "artist": (song["artist"] as? String) ?? "",
            "cover": (song["cover"] as? String) ?? "",
        ]
        var list = recents.filter { (($0["kw"] as? String) ?? "") != kw }
        list.insert(entry, at: 0)
        if list.count > Self.recentsLimit { list = Array(list.prefix(Self.recentsLimit)) }
        recents = list
        saveRecents()
    }

    @objc private func clearRecents() {
        recents = []
        saveRecents()
    }

    // MARK: - 表格
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        showingRecents ? recents.count : results.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        // SEARCH-04：改用自绘单元格，才能把封面锁成 56×56 正方形并留出上下 10pt
        //   （系统 .subtitle 单元格把 imageView 拉成整行高，相邻封面会贴在一起）
        let cell = V1SearchRowCell(style: .default, reuseIdentifier: nil)

        if showingRecents {
            let r = recents[indexPath.row]
            cell.titleLabel.text = (r["title"] as? String) ?? (r["kw"] as? String) ?? ""
            let type = (r["type"] as? String) ?? "搜索"
            let artist = (r["artist"] as? String) ?? ""
            cell.detailLabel.text = artist.isEmpty ? type : "\(type) · \(artist)"
            cell.cover.layer.cornerRadius = 8
            cell.cover.image = UIImage(systemName: "clock.arrow.circlepath")
            if let s = r["cover"] as? String, let u = URL(string: s) {
                URLSession.shared.dataTask(with: u) { data, _, _ in
                    guard let data, let img = UIImage(data: data) else { return }
                    DispatchQueue.main.async { cell.cover.image = img }
                }.resume()
            }
            return cell
        }

        let item = results[indexPath.row]
        let kind = (item["kind"] as? String) ?? "歌曲"
        cell.titleLabel.text = (item["title"] as? String) ?? (item["name"] as? String) ?? "未知"
        if kind == "艺人" {
            cell.detailLabel.text = "艺人"
            cell.cover.layer.cornerRadius = 28      // AM 艺人行是正圆
            if let s = item["pic"] as? String, let u = URL(string: s) {
                URLSession.shared.dataTask(with: u) { data, _, _ in
                    guard let data, let img = UIImage(data: data) else { return }
                    DispatchQueue.main.async { cell.cover.image = img }
                }.resume()
            } else {
                cell.cover.image = UIImage(systemName: "person.crop.circle")
            }
        } else {
            let artist = (item["artist"] as? String) ?? ""
            let album = (item["album"] as? String) ?? ""
            cell.detailLabel.text = album.isEmpty ? artist : "\(artist) · \(album)"
            cell.cover.layer.cornerRadius = 8
            cell.setMenu(V1SongContextMenu.menu(for: item, host: self))
            if let s = item["cover"] as? String, let u = URL(string: s) {
                URLSession.shared.dataTask(with: u) { data, _, _ in
                    guard let data, let img = UIImage(data: data) else { return }
                    DispatchQueue.main.async { cell.cover.image = img }
                }.resume()
            } else {
                cell.cover.image = UIImage(systemName: "music.note")
            }
        }
        return cell
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath)
        -> UISwipeActionsConfiguration? {
        guard !showingRecents, indexPath.row < results.count else { return nil }
        let item = results[indexPath.row]
        let albumId = (item["albumId"] as? String) ?? ""
        guard !albumId.isEmpty else { return nil }
        let act = UIContextualAction(style: .normal, title: "专辑") { [weak self] _, _, done in
            let vc = V1AlbumController(albumId: albumId,
                                       name: (item["album"] as? String) ?? "",
                                       artist: (item["artist"] as? String) ?? "")
            V1NativeZoom.push(vc, on: self?.navigationController, source: nil)
            done(true)
        }
        act.backgroundColor = .systemBlue
        return UISwipeActionsConfiguration(actions: [act])
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        // SEARCH-04：AM 的表头区从标题到分隔线约 32.7pt，取 52 高（18pt 字体居中后下方约 18pt）
        showingRecents && !recents.isEmpty ? 52 : 0
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard showingRecents, !recents.isEmpty else { return nil }
        let box = UIView()
        let label = UILabel()
        label.text = "最近搜索"
        label.textColor = .label
        label.font = .systemFont(ofSize: 18, weight: .bold)
        label.translatesAutoresizingMaskIntoConstraints = false
        let clear = UIButton(type: .system)
        clear.setTitle("清除", for: .normal)
        clear.setTitleColor(UIColor.systemRed, for: .normal)
        clear.addTarget(self, action: #selector(clearRecents), for: .touchUpInside)
        clear.translatesAutoresizingMaskIntoConstraints = false
        // SEARCH-04：AM 在表头下方有一条从左侧 20 通到屏幕右缘的细线（安妮原先完全缺失）
        let hair = UIView()
        hair.backgroundColor = .separator
        hair.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        box.addSubview(clear)
        box.addSubview(hair)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            clear.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -20),
            clear.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            hair.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            hair.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            hair.bottomAnchor.constraint(equalTo: box.bottomAnchor),
            hair.heightAnchor.constraint(equalToConstant: 1.0 / UIScreen.main.scale),
        ])
        return box
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if showingRecents {
            let kw = (recents[indexPath.row]["kw"] as? String) ?? ""
            field.text = kw
            runSearchNow(kw)
            return
        }
        guard indexPath.row < results.count else { return }
        let item = results[indexPath.row]
        if (item["kind"] as? String) == "艺人" {
            let vc = V1ArtistController(artistId: (item["id"] as? String) ?? "",
                                        name: (item["title"] as? String) ?? (item["name"] as? String) ?? "",
                                        pic: (item["pic"] as? String) ?? "")
            V1NativeZoom.push(vc, on: navigationController, source: nil)
            return
        }
        V1PendingSong.shared.song = item
        V1PendingSong.shared.queue = [item]
        // 用户明确要求：搜索里点歌只播放，不打开播放页
        (tabBarController as? V1RootController)?.playPendingInBackground()
    }
}

// MARK: - 搜索页分段栏（SEARCH-03）

/// 自绘双分段栏。
/// · A 层 `pillSolid`：静止态实色胶囊（深色黑 65% / 浅色黑 7.5%），**不是玻璃**。
/// · B 层 `pillLens`：横向拖动正式成立后才出现的官方交互玻璃透镜（放大 1.18×宽 / 1.41×高）。
/// · 几何全部由 bounds 现算，不写死轨道宽度或屏幕坐标。
final class V1ScopeControl: UIView, UIGestureRecognizerDelegate {

    /// 提议切换：点击或拖动松手确定目标时调用一次。controller 在这里写唯一状态源。
    var onCommit: ((Int) -> Void)?

    private let pillSolid = UIView()
    private let pillLens = UIVisualEffectView(effect: UIVisualEffect())
    private let labels = [UILabel(), UILabel()]

    // —— 校准常量（AM 参考视频 0f453ba4…，1pt = 3px）——
    /// 轨道描边几何厚度 = 2 physical px = 0.6667 pt（外缘到内缘）
    private let edge: CGFloat = 2.0 / 3.0
    /// 胶囊在所属半段内的单侧水平内缩
    private let gInset: CGFloat = 4.175
    /// 胶囊单侧垂直内缩
    private let vInset: CGFloat = 4.675
    /// G3 位移门：横向位移超过 4pt 才算拖动
    private let deadZone: CGFloat = 4
    /// 速度投影时间常数
    private let kProj: CGFloat = 0.18
    /// 拖动透镜相对静止胶囊的放大倍数（视频实测 214.3/181.65、39.6/27.95）
    private let lensScaleW: CGFloat = 1.18
    private let lensScaleH: CGFloat = 1.41

    // —— 状态 ——
    /// 渲染索引；只能经 setIndex 改（数据源是 controller 的 scopeIndex）
    private(set) var index = 0
    /// 视觉连续位置 0..1（0 = 左段，1 = 右段）
    private var progress: CGFloat = 0
    private var isDragging = false
    private var lensOn = false
    private var dragStartProgress: CGFloat = 0
    private var dragStartTranslation: CGFloat = 0
    private var positionAnimator: UIViewPropertyAnimator?
    private var lensAnimator: UIViewPropertyAnimator?
    /// 显式动画状态标记（不依赖动画时序推断）
    private var positionAnimating = false
    private var lensAnimating = false
    /// 上一次布局尺寸，用于判断"布局是否真的变了"
    private var lastLayoutSize: CGSize = .zero

    // MARK: - 初始化

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        // A 层：实色胶囊（两种外观都是"压暗"，与 AM 一致）
        pillSolid.backgroundColor = UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(white: 0.0, alpha: 0.65)     // 深色：胶囊比轨道更暗
                : UIColor(white: 0.0, alpha: 0.075)    // 浅色：轻微压暗
        }
        pillSolid.layer.cornerCurve = .continuous
        pillSolid.isUserInteractionEnabled = false
        addSubview(pillSolid)

        // B 层：官方交互玻璃透镜
        if #available(iOS 26.0, *) {
            let ge = UIGlassEffect(style: .regular)
            ge.isInteractive = true
            pillLens.effect = ge
        } else {
            pillLens.effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        pillLens.alpha = 0
        pillLens.layer.cornerCurve = .continuous
        pillLens.clipsToBounds = true
        // 玻璃层不得阻断 pan / 抢点击，也不挂任何手势
        pillLens.isUserInteractionEnabled = false
        addSubview(pillLens)

        let titles = ["在线", "我的"]
        for (i, lb) in labels.enumerated() {
            lb.text = titles[i]
            lb.font = .systemFont(ofSize: 15)
            lb.textAlignment = .center
            lb.textColor = .label
            lb.isUserInteractionEnabled = false
            addSubview(lb)
        }
        updateLabelColors()

        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)

        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 几何（全部由 bounds 现算）

    private struct Metrics {
        var travel: CGFloat      // 两个静止胶囊中心之间的距离
        var pillW: CGFloat       // 静止胶囊宽度
        var pillH: CGFloat       // 静止胶囊高度
        var inset: CGFloat       // 轨道外缘到胶囊外缘
        var leftCenterX: CGFloat // 左静止位中心 x
    }

    private var metrics: Metrics {
        let W = bounds.width
        let H = bounds.height
        let content = max(0, W - 2 * edge)
        let travel = content / 2
        let pillW = max(0, travel - 2 * gInset)
        let pillH = max(0, H - 2 * vInset)
        return Metrics(travel: travel,
                       pillW: pillW,
                       pillH: pillH,
                       inset: edge + gInset,
                       leftCenterX: edge + travel / 2)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let sizeChanged = (lastLayoutSize != bounds.size)
        lastLayoutSize = bounds.size

        let m = metrics
        pillSolid.bounds = CGRect(x: 0, y: 0, width: m.pillW, height: m.pillH)
        pillSolid.layer.cornerRadius = m.pillH / 2
        labels[0].frame = CGRect(x: edge, y: 0, width: m.travel, height: bounds.height)
        labels[1].frame = CGRect(x: edge + m.travel, y: 0, width: m.travel, height: bounds.height)

        // —— 透镜尺寸：动画中不打断，仅在静止态按当前状态设定 ——
        if lensAnimating {
            if sizeChanged { restartLensFromCurrentVisual() }
        } else {
            applyLensSize(scaleW: lensOn ? lensScaleW : 1, scaleH: lensOn ? lensScaleH : 1)
        }

        // —— 胶囊位置 ——
        if isDragging {
            // 拖动中：progress 就是手指位置，model 与视觉本就一致
            applyProgress(progress)
        } else if positionAnimating {
            // 位置动画进行中：绝不用目标 progress 覆盖正在显示的 presentation 位置
            if sizeChanged {
                // 布局真的变了才需要重算终点；从当前视觉位置续接，不跳变
                restartPositionFromCurrentVisual()
            }
        } else {
            // 静止：按当前索引对应的位置落位
            applyProgress(progress)
        }
    }

    /// 从当前视觉位置续接位置动画（布局变化 / 动画中断时用）
    private func restartPositionFromCurrentVisual() {
        let visual = currentProgress()          // 必须在停动画之前读
        positionAnimator?.stopAnimation(true)
        positionAnimator = nil
        positionAnimating = false
        applyProgress(visual)                    // 视觉位置同步回 model
        startPositionAnimation(to: index)
    }

    /// 从当前视觉状态续接透镜动画（布局变化 / 动画中断时用）
    private func restartLensFromCurrentVisual() {
        let v = currentLensVisual()              // 必须在停动画之前读
        lensAnimator?.stopAnimation(true)
        lensAnimator = nil
        lensAnimating = false
        applyLensVisual(v)                       // 视觉状态同步回 model
        startLensAnimation(toLens: lensOn)
    }

    private func applyLensSize(scaleW: CGFloat, scaleH: CGFloat) {
        let m = metrics
        let w = m.pillW * scaleW
        let h = m.pillH * scaleH
        pillLens.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        pillLens.layer.cornerRadius = h / 2
    }

    /// 唯一的视觉位置写入口（只动视觉，不碰 index）
    private func applyProgress(_ p: CGFloat) {
        guard bounds.width > 0 else { return }
        let clamped = min(max(p, 0), 1)
        progress = clamped
        let m = metrics
        let cx = m.leftCenterX + clamped * m.travel
        pillSolid.center = CGPoint(x: cx, y: bounds.height / 2)
        pillLens.center = CGPoint(x: cx, y: bounds.height / 2)
    }

    /// 从动画当前值取连续位置（presentation → 无动画时回退 model）
    private func currentProgress() -> CGFloat {
        let m = metrics
        guard m.travel > 0 else { return CGFloat(index) }
        if let pres = pillSolid.layer.presentation() {
            return min(max((pres.position.x - m.leftCenterX) / m.travel, 0), 1)
        }
        return progress
    }

    // MARK: - 对外：程序化设置

    func setIndex(_ idx: Int, animated: Bool) {
        index = idx
        updateLabelColors()

        // 1) 先读当前视觉位置（必须在停动画之前）
        let visual = currentProgress()
        // 2) 停旧动画
        positionAnimator?.stopAnimation(true)
        positionAnimator = nil
        positionAnimating = false
        // 3) 把视觉位置写回 model，避免跳变
        applyProgress(visual)

        guard animated else { applyProgress(CGFloat(idx)); return }
        // 4) 从该位置启动新动画
        startPositionAnimation(to: idx)
    }

    /// 位置吸附动画的唯一启动点：从 model 当前位置动画到目标索引
    private func startPositionAnimation(to idx: Int) {
        positionAnimator?.stopAnimation(true)
        positionAnimator = nil
        positionAnimating = true
        let anim = UIViewPropertyAnimator(duration: 0.28, dampingRatio: 0.86) { [weak self] in
            self?.applyProgress(CGFloat(idx))
        }
        anim.addCompletion { [weak self] _ in
            guard let self else { return }
            self.positionAnimator = nil
            self.positionAnimating = false
        }
        anim.startAnimation()
        positionAnimator = anim
    }

    private func updateLabelColors() {
        for (i, lb) in labels.enumerated() {
            if i == index {
                lb.textColor = .label
            } else {
                lb.textColor = UIColor { t in
                    t.userInterfaceStyle == .dark ? .label : .secondaryLabel
                }
            }
        }
    }

    // MARK: - 层切换

    private func enterLens() {
        lensOn = true
        startLensAnimation(toLens: true)
    }

    private func exitLens(duration: Double = 0.20) {
        lensOn = false
        startLensAnimation(toLens: false, duration: duration)
    }

    /// 透镜动画承接的值：alpha 与尺寸都取 presentation 的当前值
    private struct LensVisual {
        var solidAlpha: CGFloat
        var lensAlpha: CGFloat
        var lensW: CGFloat
        var lensH: CGFloat
    }

    private func currentLensVisual() -> LensVisual {
        let solidPres = pillSolid.layer.presentation()
        let lensPres = pillLens.layer.presentation()
        return LensVisual(
            solidAlpha: CGFloat(solidPres?.opacity ?? Float(pillSolid.alpha)),
            lensAlpha: CGFloat(lensPres?.opacity ?? Float(pillLens.alpha)),
            lensW: lensPres?.bounds.width ?? pillLens.bounds.width,
            lensH: lensPres?.bounds.height ?? pillLens.bounds.height
        )
    }

    private func applyLensVisual(_ v: LensVisual) {
        pillSolid.alpha = v.solidAlpha
        pillLens.alpha = v.lensAlpha
        guard v.lensW > 0, v.lensH > 0 else { return }
        pillLens.bounds = CGRect(x: 0, y: 0, width: v.lensW, height: v.lensH)
        pillLens.layer.cornerRadius = v.lensH / 2
    }

    /// 透镜动画的唯一启动点：读视觉值 → 停旧动画 → 同步 model → 从当前视觉起动画
    private func startLensAnimation(toLens: Bool, duration: Double = 0.16) {
        // 1) 读当前视觉状态
        let v = currentLensVisual()
        // 2) 停旧动画
        lensAnimator?.stopAnimation(true)
        lensAnimator = nil
        lensAnimating = false
        // 3) 同步到 model
        applyLensVisual(v)
        // 4) 从当前视觉起新动画
        lensAnimating = true
        let targetSolidAlpha: CGFloat = toLens ? 0 : 1
        let targetLensAlpha: CGFloat = toLens ? 1 : 0
        let scaleW = toLens ? lensScaleW : 1
        let scaleH = toLens ? lensScaleH : 1
        let anim = UIViewPropertyAnimator(duration: duration, curve: .easeOut) { [weak self] in
            guard let self else { return }
            self.pillLens.alpha = targetLensAlpha
            self.pillSolid.alpha = targetSolidAlpha
            self.applyLensSize(scaleW: scaleW, scaleH: scaleH)
        }
        anim.addCompletion { [weak self] _ in
            guard let self else { return }
            self.lensAnimator = nil
            self.lensAnimating = false
        }
        anim.startAnimation()
        lensAnimator = anim
    }

    // MARK: - 手势

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer else { return true }
        let v = pan.velocity(in: self)
        // G2：横向占优才接管，竖向让位给列表滚动
        guard abs(v.x) > abs(v.y) else { return false }
        // G1：起点必须落在当前胶囊内
        return pillSolid.frame.contains(pan.location(in: self))
    }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        // 普通点击：不进入 isDragging，不显示 B 层
        guard !isDragging, bounds.width > 0 else { return }
        let x = g.location(in: self).x
        commit(x > bounds.width / 2 ? 1 : 0)
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        let m = metrics
        guard m.travel > 0 else { return }

        switch g.state {
        case .changed:
            let dx = g.translation(in: self).x
            if !isDragging {
                // G3：越过位移门才正式进入拖动
                guard abs(dx) > deadZone else { break }
                // 动画中断接管：先读 presentation 值，再停动画，再同步 model
                let visual = currentProgress()
                positionAnimator?.stopAnimation(true)
                positionAnimator = nil
                applyProgress(visual)
                dragStartProgress = visual
                dragStartTranslation = dx
                isDragging = true
                enterLens()
            }
            let delta = (dx - dragStartTranslation) / m.travel
            applyProgress(dragStartProgress + delta)

        case .ended:
            guard isDragging else { break }
            isDragging = false
            let p = currentProgress()
            let vx = g.velocity(in: self).x
            let target = snapTarget(p: p, vx: vx, travel: m.travel)
            exitLens()
            commit(target)

        case .cancelled, .failed:
            guard isDragging else { break }
            isDragging = false
            cancelDrag()

        default:
            break
        }
    }

    /// 松手吸附判定：速度投影，严格大于 0.5 才取右段；正中无速度落左
    private func snapTarget(p: CGFloat, vx: CGFloat, travel: CGFloat) -> Int {
        guard travel > 0 else { return index }
        let projected = min(max(p + vx * kProj / travel, 0), 1)
        return projected > 0.5 ? 1 : 0
    }

    /// 成功确定目标：只有索引真的变了才回调一次
    private func commit(_ target: Int) {
        let changed = target != index
        if changed { onCommit?(target) }
        setIndex(target, animated: true)
    }

    /// 取消/失败：状态不变、位置回滚、B 层缩回、不回调
    private func cancelDrag() {
        exitLens()
        // 从当前视觉位置回滚到静止位（不读 presentation 会跳变）
        let visual = currentProgress()
        positionAnimator?.stopAnimation(true)
        positionAnimator = nil
        positionAnimating = false
        applyProgress(visual)
        positionAnimating = true
        let anim = UIViewPropertyAnimator(duration: 0.20, curve: .easeOut) { [weak self] in
            guard let self else { return }
            self.applyProgress(CGFloat(self.index))
        }
        anim.addCompletion { [weak self] _ in
            guard let self else { return }
            self.positionAnimator = nil
            self.positionAnimating = false
        }
        anim.startAnimation()
        positionAnimator = anim
    }
}

// MARK: - 搜索列表行（SEARCH-04）

/// 对齐 AM 的列表行：封面 56×56（左 20，垂直居中），文本左 88，标题 17，副标题 13。
/// 用固定约束而不是系统 .subtitle 布局 —— 后者会把封面拉成整行高，导致相邻封面贴死。
final class V1SearchRowCell: UITableViewCell {
    let cover = UIImageView()
    let titleLabel = UILabel()
    let detailLabel = UILabel()
    private let moreBtn = UIButton(type: .system)

    /// 搜索结果行右侧的「⋯」菜单（和歌单页/分类页统一用 V1SongContextMenu）
    func setMenu(_ menu: UIMenu?) {
        moreBtn.menu = menu
        moreBtn.isHidden = menu == nil
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear

        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 8
        cover.layer.cornerCurve = .continuous
        cover.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(cover)

        titleLabel.font = .systemFont(ofSize: 17)
        titleLabel.textColor = .label
        detailLabel.font = .systemFont(ofSize: 13)
        detailLabel.textColor = .secondaryLabel

        let stack = UIStackView(arrangedSubviews: [titleLabel, detailLabel])
        stack.axis = .vertical
        stack.spacing = 1
        stack.alignment = .leading
        stack.isUserInteractionEnabled = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        moreBtn.setImage(UIImage(systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        moreBtn.tintColor = .secondaryLabel
        moreBtn.showsMenuAsPrimaryAction = true
        moreBtn.isHidden = true
        moreBtn.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(moreBtn)

        NSLayoutConstraint.activate([
            cover.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            cover.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            cover.widthAnchor.constraint(equalToConstant: 56),
            cover.heightAnchor.constraint(equalToConstant: 56),
            stack.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: moreBtn.leadingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            moreBtn.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            moreBtn.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            moreBtn.widthAnchor.constraint(equalToConstant: 36),
            moreBtn.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 分类卡片（SEARCH-02）

/// 两列分类卡片：图片 + 主色叠加 + 左下白字。素材缺失时用程序化渐变兜底（保证布局可审）。
final class V1CategoryCell: UICollectionViewCell {
    static let reuseID = "V1CategoryCell"

    private let imageView = UIImageView()
    private let tint = UIView()
    private let scrim = UIView()
    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.clipsToBounds = true
        contentView.layer.cornerRadius = 15
        contentView.layer.cornerCurve = .continuous
        contentView.backgroundColor = .secondarySystemBackground

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)

        tint.isUserInteractionEnabled = false
        tint.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(tint)

        scrim.isUserInteractionEnabled = false
        scrim.backgroundColor = UIColor.black.withAlphaComponent(0.22)
        scrim.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(scrim)

        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(label)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: contentView.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            tint.topAnchor.constraint(equalTo: contentView.topAnchor),
            tint.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            tint.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            tint.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scrim.topAnchor.constraint(equalTo: contentView.topAnchor),
            scrim.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            scrim.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scrim.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            label.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            label.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, color: UIColor, asset: String) {
        label.text = title
        tint.backgroundColor = color.withAlphaComponent(0.40)
        imageView.image = UIImage(named: asset) ?? Self.fallback(color: color)
    }

    /// 素材未到位时的兜底：主色 → 深色的斜向渐变（不是纯色矩形）
    private static func fallback(color: UIColor) -> UIImage {
        let size = CGSize(width: 366, height: 208)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let cg = ctx.cgContext
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            let dark = UIColor(red: r * 0.35, green: g * 0.35, blue: b * 0.55, alpha: 1).cgColor
            let light = color.cgColor
            let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: [light, dark] as CFArray, locations: [0, 1])!
            cg.drawLinearGradient(grad, start: .zero,
                                  end: CGPoint(x: size.width, y: size.height), options: [])
            // 一点高光，避免死板
            cg.setFillColor(UIColor.white.withAlphaComponent(0.10).cgColor)
            cg.fillEllipse(in: CGRect(x: size.width * 0.55, y: -size.height * 0.2,
                                      width: size.width * 0.7, height: size.height * 0.9))
        }
    }
}

extension V1SearchController: UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        categories.count
    }

    func collectionView(_ collectionView: UICollectionView,
                        cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: V1CategoryCell.reuseID,
                                                      for: indexPath) as! V1CategoryCell
        let c = categories[indexPath.item]
        cell.configure(title: c.title, color: c.color, asset: c.asset)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        let usable = collectionView.bounds.width - 40 - 12   // 左右 20 + 列间距 12
        return CGSize(width: max(120, usable / 2), height: 104)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        let c = categories[indexPath.item]
        let vc = V1CategoryController(title: c.title, keyword: c.title)
        navigationController?.preferredTransition = nil
        V1NativeZoom.push(vc, on: navigationController, source: nil)
    }
}

// MARK: - 自绘底栏（展开 / 收起两态，AM 那种「两块同时出现」）

final class V1RadioController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.systemBackground
        let t = UILabel()
        t.text = "广播"
        t.font = .systemFont(ofSize: 34, weight: .bold)
        t.textColor = .label
        t.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(t)
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            t.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
        ])
    }
}

final class V1BottomBar: UIView {
    enum Mode { case expanded, minimized }

    var onSelectTab: ((Int) -> Void)?
    var onSearch: (() -> Void)?
    var onPlayPause: (() -> Void)?

    private let glass = UIVisualEffectView()
    private let tabsRow = UIStackView()
    private var tabButtons: [UIButton] = []
    private let miniCapsule = UIView()
    private let miniCover = UIImageView()
    private let miniTitle = UILabel()
    private let miniArtist = UILabel()
    private let miniPlay = UIButton(type: .system)
    private let searchCircle = UIButton(type: .system)
    private let tabPill = UIView()
    private let tabPillIcon = UIImageView()

    private(set) var mode: Mode = .expanded
    private var selected = 0
    private let symbols = ["house.fill", "person.crop.square", "magnifyingglass"]

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        if #available(iOS 26.0, *) {
            glass.effect = UIGlassEffect(style: .regular)
        } else {
            glass.effect = UIBlurEffect(style: .systemChromeMaterialDark)
        }
        glass.layer.cornerRadius = 24
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)

        // 展开态：三个 tab
        tabsRow.axis = .horizontal
        tabsRow.distribution = .fillEqually
        tabsRow.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(tabsRow)
        for (i, sym) in symbols.enumerated() {
            let b = UIButton(type: .system)
            var cfg = UIButton.Configuration.plain()
            cfg.image = UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18))
            cfg.title = ["主页", "我的", "搜索"][i]
            cfg.imagePlacement = .top
            cfg.imagePadding = 4
            cfg.baseForegroundColor = .label
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)
            cfg.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 10, weight: .medium)
                return out
            }
            b.configuration = cfg
            b.tag = i
            b.addTarget(self, action: #selector(tapTab(_:)), for: .touchUpInside)
            tabsRow.addArrangedSubview(b)
            tabButtons.append(b)
        }

        // 收起态：左侧原形图标 + 迷你胶囊 + 搜索圆
        tabPill.backgroundColor = UIColor.v1Fill(0.12)
        tabPill.layer.cornerRadius = 26
        tabPill.isHidden = true
        tabPill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tabPill)
        tabPillIcon.tintColor = .label
        tabPillIcon.contentMode = .scaleAspectFit
        tabPillIcon.translatesAutoresizingMaskIntoConstraints = false
        tabPill.addSubview(tabPillIcon)

        miniCapsule.backgroundColor = UIColor.v1Fill(0.12)
        miniCapsule.layer.cornerRadius = 26
        miniCapsule.layer.cornerCurve = .continuous
        miniCapsule.isHidden = true
        miniCapsule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(miniCapsule)
        for v in [miniCover, miniTitle, miniArtist, miniPlay] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            miniCapsule.addSubview(v)
        }
        miniCover.contentMode = .scaleAspectFill
        miniCover.clipsToBounds = true
        miniCover.layer.cornerRadius = 8
        miniCover.backgroundColor = UIColor.v1Fill(0.15)
        miniTitle.font = .systemFont(ofSize: 13, weight: .semibold)
        miniTitle.textColor = .label
        miniArtist.font = .systemFont(ofSize: 11)
        miniArtist.textColor = UIColor.secondaryLabel
        miniPlay.tintColor = .label
        miniPlay.addTarget(self, action: #selector(tapPlayPause), for: .touchUpInside)

        searchCircle.backgroundColor = UIColor.v1Fill(0.12)
        searchCircle.layer.cornerRadius = 26
        searchCircle.isHidden = true
        searchCircle.tintColor = .label
        searchCircle.setImage(UIImage(systemName: "magnifyingglass",
                                      withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)),
                              for: .normal)
        searchCircle.addTarget(self, action: #selector(tapSearch), for: .touchUpInside)
        searchCircle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(searchCircle)

        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            tabsRow.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            tabsRow.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            tabsRow.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            tabsRow.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),

            tabPill.leadingAnchor.constraint(equalTo: leadingAnchor),
            tabPill.bottomAnchor.constraint(equalTo: bottomAnchor),
            tabPill.widthAnchor.constraint(equalToConstant: 52),
            tabPill.heightAnchor.constraint(equalToConstant: 52),
            tabPillIcon.centerXAnchor.constraint(equalTo: tabPill.centerXAnchor),
            tabPillIcon.centerYAnchor.constraint(equalTo: tabPill.centerYAnchor),
            tabPillIcon.widthAnchor.constraint(equalToConstant: 22),
            tabPillIcon.heightAnchor.constraint(equalToConstant: 22),

            miniCapsule.leadingAnchor.constraint(equalTo: tabPill.trailingAnchor, constant: 8),
            miniCapsule.trailingAnchor.constraint(equalTo: searchCircle.leadingAnchor, constant: -8),
            miniCapsule.bottomAnchor.constraint(equalTo: bottomAnchor),
            miniCapsule.heightAnchor.constraint(equalToConstant: 52),
            miniCover.leadingAnchor.constraint(equalTo: miniCapsule.leadingAnchor, constant: 6),
            miniCover.centerYAnchor.constraint(equalTo: miniCapsule.centerYAnchor),
            miniCover.widthAnchor.constraint(equalToConstant: 40),
            miniCover.heightAnchor.constraint(equalToConstant: 40),
            miniTitle.leadingAnchor.constraint(equalTo: miniCover.trailingAnchor, constant: 10),
            miniTitle.topAnchor.constraint(equalTo: miniCapsule.topAnchor, constant: 10),
            miniTitle.trailingAnchor.constraint(equalTo: miniPlay.leadingAnchor, constant: -6),
            miniArtist.leadingAnchor.constraint(equalTo: miniTitle.leadingAnchor),
            miniArtist.topAnchor.constraint(equalTo: miniTitle.bottomAnchor, constant: 1),
            miniArtist.trailingAnchor.constraint(equalTo: miniTitle.trailingAnchor),
            miniPlay.trailingAnchor.constraint(equalTo: miniCapsule.trailingAnchor, constant: -10),
            miniPlay.centerYAnchor.constraint(equalTo: miniCapsule.centerYAnchor),
            miniPlay.widthAnchor.constraint(equalToConstant: 32),
            miniPlay.heightAnchor.constraint(equalToConstant: 32),

            searchCircle.trailingAnchor.constraint(equalTo: trailingAnchor),
            searchCircle.bottomAnchor.constraint(equalTo: bottomAnchor),
            searchCircle.widthAnchor.constraint(equalToConstant: 52),
            searchCircle.heightAnchor.constraint(equalToConstant: 52),
        ])
        updateTabAppearance()
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        let np = V1NowPlaying.shared
        miniCover.image = np.cover
        miniTitle.text = np.title.isEmpty ? "未在播放" : np.title
        miniArtist.text = np.artist
        miniPlay.setImage(UIImage(systemName: np.isPlaying ? "pause.fill" : "play.fill"), for: .normal)
        tabPillIcon.image = UIImage(systemName: symbols[selected])
    }

    func setSelected(_ i: Int) {
        selected = i
        updateTabAppearance()
        refresh()
    }

    private func updateTabAppearance() {
        for (idx, b) in tabButtons.enumerated() {
            b.configuration?.baseForegroundColor = idx == selected ? .label : UIColor.secondaryLabel
        }
    }

    func setMode(_ m: Mode, animated: Bool) {
        guard m != mode else { return }
        mode = m
        let expand = (m == .expanded)
        let work = {
            self.tabsRow.isHidden = !expand
            self.glass.isHidden = !expand
            self.tabPill.isHidden = expand
            self.miniCapsule.isHidden = expand
            self.searchCircle.isHidden = expand
            self.setNeedsLayout()
        }
        if animated {
            UIView.transition(with: self, duration: 0.32, options: [.transitionCrossDissolve], animations: work)
        } else { work() }
    }

    @objc private func tapTab(_ sender: UIButton) { onSelectTab?(sender.tag) }
    @objc private func tapSearch() { onSearch?() }
    @objc private func tapPlayPause() { onPlayPause?() }
}
#endif

// MARK: - 底部搜索框（从搜索圆展开）

final class V1BottomSearchField: UIView, UITextFieldDelegate {
    var onSubmit: ((String) -> Void)?
    var onClose: (() -> Void)?

    private let blur = UIVisualEffectView()
    private let field = UITextField()
    private let close = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        if #available(iOS 26.0, *) { blur.effect = UIGlassEffect(style: .regular) }
        else { blur.effect = UIBlurEffect(style: .systemChromeMaterialDark) }
        blur.layer.cornerRadius = 26
        blur.layer.cornerCurve = .continuous
        blur.clipsToBounds = true
        blur.translatesAutoresizingMaskIntoConstraints = false
        addSubview(blur)

        field.placeholder = "搜索歌曲、艺人、专辑"
        field.textColor = .label
        field.tintColor = .label
        field.returnKeyType = .search
        field.delegate = self
        field.attributedPlaceholder = NSAttributedString(string: "搜索歌曲、艺人、专辑",
                                                         attributes: [.foregroundColor: UIColor.placeholderText])
        field.translatesAutoresizingMaskIntoConstraints = false
        blur.contentView.addSubview(field)

        close.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
        close.tintColor = UIColor.secondaryLabel
        close.translatesAutoresizingMaskIntoConstraints = false
        close.addTarget(self, action: #selector(tapClose), for: .touchUpInside)
        blur.contentView.addSubview(close)

        NSLayoutConstraint.activate([
            blur.topAnchor.constraint(equalTo: topAnchor),
            blur.bottomAnchor.constraint(equalTo: bottomAnchor),
            blur.leadingAnchor.constraint(equalTo: leadingAnchor),
            blur.trailingAnchor.constraint(equalTo: trailingAnchor),
            field.leadingAnchor.constraint(equalTo: blur.contentView.leadingAnchor, constant: 18),
            field.centerYAnchor.constraint(equalTo: blur.contentView.centerYAnchor),
            field.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -8),
            close.trailingAnchor.constraint(equalTo: blur.contentView.trailingAnchor, constant: -14),
            close.centerYAnchor.constraint(equalTo: blur.contentView.centerYAnchor),
            close.widthAnchor.constraint(equalToConstant: 24),
            close.heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func expand() {
        alpha = 0
        transform = CGAffineTransform(scaleX: 0.6, y: 0.9)
        layoutIfNeeded()
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut]) {
            self.alpha = 1
            self.transform = .identity
        } completion: { _ in
            self.field.becomeFirstResponder()
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        onSubmit?(textField.text ?? "")
        textField.resignFirstResponder()
        return true
    }

    @objc private func tapClose() {
        field.resignFirstResponder()
        UIView.animate(withDuration: 0.2, animations: {
            self.alpha = 0
            self.transform = CGAffineTransform(scaleX: 0.6, y: 0.9)
        }, completion: { _ in self.onClose?() })
    }
}

// MARK: - SEARCH-03 迁移：C3 原生玻璃分类栏

/// 原生玻璃分类栏（C3 冻结实现）
///
/// 层级（真机层级导出已验证）：
///   self ─ wrapper（普通 UIView，**transform 作用点**）
///          └─ UIVisualEffectView(UIGlassContainerEffect)
///               ├─ 底板玻璃 UIVisualEffectView(UIGlassEffect .regular, isInteractive)
///               └─ UISegmentedControl（系统 liquid lens + 分段文字；分段底图 alpha=0）
///
/// C3 冻结参数（不在此处调参）：整体放大 1.050 / easeInOut / 按压 0.20s / 松手 0.24s
///
/// 关键约束（都是踩过的坑，勿改）：
/// 1. transform 必须打在 wrapper 上：打在 UIVisualEffectView 上会被渲染层忽略（model 1.056 / 呈现层 1.0000）；
///    打在 SwiftUI 托管的宿主 view 上会被布局重设 frame，导致右倾。
/// 2. 分段控件「隐藏底板」依赖子视图顺序，必须做结构校验；结构不符时**不隐藏**并保留原生底板（功能不受影响）。
final class V1GlassScopeBar: UIView, UIGestureRecognizerDelegate {

    /// 选中项变化回调（唯一状态源由 controller 维护）
    var onCommit: ((Int) -> Void)?

    private let wrapper = UIView()
    private let container = UIVisualEffectView(effect: UIVisualEffect())
    private let trackGlass = UIVisualEffectView(effect: UIVisualEffect())
    private let seg = UISegmentedControl(items: ["在线", "我的"])

    /// C3 冻结参数
    private let peakScale: CGFloat = 1.050
    private let pressDuration: Double = 0.20
    private let releaseDuration: Double = 0.24

    private var pressed = false
    private static let cornerRadius: CGFloat = 18

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        build()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 构建

    private func build() {
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        addSubview(wrapper)

        if #available(iOS 26.0, *) {
            container.effect = UIGlassContainerEffect()
        } else {
            container.effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        container.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(container)

        // 底板玻璃：官方材质，尺寸完全由约束决定
        applyGlassAppearance()
        trackGlass.layer.cornerRadius = Self.cornerRadius
        trackGlass.layer.cornerCurve = .continuous
        trackGlass.clipsToBounds = true
        trackGlass.isUserInteractionEnabled = false      // 触摸全部交给分段控件
        trackGlass.translatesAutoresizingMaskIntoConstraints = false
        container.contentView.addSubview(trackGlass)

        // 系统分段控件：提供 liquid lens 与分段文字
        seg.selectedSegmentIndex = 0
        seg.addTarget(self, action: #selector(onSegmentChanged), for: .valueChanged)
        seg.selectedSegmentTintColor = UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(white: 0.0, alpha: 0.60)      // 深色：黑色半透滑块
                : UIColor(white: 0.45, alpha: 0.16)     // 浅色：灰色半透滑块（对齐 AM 差值 19）
        }
        let textColor = UIColor { t in
            t.userInterfaceStyle == .dark ? .white : .black
        }
        let attrs: [NSAttributedString.Key: Any] = [
            .foregroundColor: textColor,
            .font: UIFont.systemFont(ofSize: 15)
        ]
        seg.setTitleTextAttributes(attrs, for: .selected)
        seg.setTitleTextAttributes(attrs, for: .normal)
        seg.translatesAutoresizingMaskIntoConstraints = false
        container.contentView.addSubview(seg)

        NSLayoutConstraint.activate([
            wrapper.leadingAnchor.constraint(equalTo: leadingAnchor),
            wrapper.trailingAnchor.constraint(equalTo: trailingAnchor),
            wrapper.topAnchor.constraint(equalTo: topAnchor),
            wrapper.bottomAnchor.constraint(equalTo: bottomAnchor),

            container.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            container.topAnchor.constraint(equalTo: wrapper.topAnchor),
            container.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),

            trackGlass.leadingAnchor.constraint(equalTo: container.contentView.leadingAnchor),
            trackGlass.trailingAnchor.constraint(equalTo: container.contentView.trailingAnchor),
            trackGlass.topAnchor.constraint(equalTo: container.contentView.topAnchor),
            trackGlass.bottomAnchor.constraint(equalTo: container.contentView.bottomAnchor),

            // SEARCH-04：分段控件四边内缩 2pt —— 系统 lens 自身再内缩 2pt，
            //   合计 4pt，与 AM 实测内缩 4.7pt/滑块 28pt 对齐（玻璃底板本身不动）
            seg.leadingAnchor.constraint(equalTo: container.contentView.leadingAnchor, constant: 2),
            seg.trailingAnchor.constraint(equalTo: container.contentView.trailingAnchor, constant: -2),
            seg.topAnchor.constraint(equalTo: container.contentView.topAnchor, constant: 2),
            seg.bottomAnchor.constraint(equalTo: container.contentView.bottomAnchor, constant: -2),
        ])

        // 按压状态：0 时长长按，只读状态、不改系统手势行为
        let press = UILongPressGestureRecognizer(target: self, action: #selector(onPress(_:)))
        press.minimumPressDuration = 0
        press.allowableMovement = .greatestFiniteMagnitude
        press.cancelsTouchesInView = false
        press.delegate = self
        addGestureRecognizer(press)

        // 隐藏分段底图（结构校验，失败则保留原生底板）
        DispatchQueue.main.async { [weak self] in
            self?.hideSegmentBackgroundsIfStructureMatches()
        }
    }

    /// 系统会在布局/外观变化后重刷自己的底，单次清不生效 ⇒ 每次布局都压一遍（幂等、无副作用）
    override func layoutSubviews() {
        super.layoutSubviews()
        hideSystemChrome()
    }

    private func hideSystemChrome() {
        let kids = seg.subviews
        if kids.count >= 3, kids[1] is UIImageView, kids[2] is UIImageView {
            kids[1].alpha = 0
            kids[2].alpha = 0
            kids[0].backgroundColor = .clear
        }
        seg.backgroundColor = .clear
        container.backgroundColor = .clear
        container.contentView.backgroundColor = .clear
    }

    /// SEARCH-04：浅色外观用官方 `.clear` 玻璃样式（更接近 AM 的近白底板），深色用 `.regular`
    private func applyGlassAppearance() {
        guard #available(iOS 26.0, *) else { return }
        let isDark = traitCollection.userInterfaceStyle == .dark
        let ge = UIGlassEffect(style: isDark ? .regular : .clear)
        ge.isInteractive = true
        trackGlass.effect = ge
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if previous?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            applyGlassAppearance()
        }
    }

    /// 隐藏系统分段控件的两块分段底图，只保留 liquid lens 与文字。
    ///
    /// 说明：这里只用「子视图顺序 + 公开类 UIImageView」做判断，**不依赖任何私有类名或私有 API**；
    /// 若 iOS 版本改变导致结构不符，则跳过隐藏——结果是底板变回系统默认外观，交互与功能不受影响。
    private func hideSegmentBackgroundsIfStructureMatches() {
        let kids = seg.subviews
        guard kids.count >= 3,
              kids[1] is UIImageView,
              kids[2] is UIImageView,
              kids[1] !== kids[2] else {
            return
        }
        kids[1].alpha = 0
        kids[2].alpha = 0
        // SEARCH-04：控件自身容器（subviews[0]）可能画一层底色；
        //   分段控件四边内缩 2pt 后这层会露出来 ⇒ 出现「玻璃 + 容器底 + 滑块」三层。
        //   这里只清背景色（不动命中/布局），结构不符时同样跳过。
        kids[0].backgroundColor = .clear
        seg.backgroundColor = .clear
    }

    // MARK: - 状态

    /// 外部同步选中项（数据源仍是 controller 的 scopeIndex）
    func setIndex(_ idx: Int) {
        guard idx >= 0, idx < seg.numberOfSegments, seg.selectedSegmentIndex != idx else { return }
        seg.selectedSegmentIndex = idx
    }

    var index: Int { seg.selectedSegmentIndex }

    @objc private func onSegmentChanged() {
        onCommit?(seg.selectedSegmentIndex)
    }

    @objc private func onPress(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began: setPressed(true)
        case .ended, .cancelled, .failed: setPressed(false)
        default: break
        }
    }

    /// 整体几何放大（自定义 transform，作用在 wrapper 上；材质与 lens 仍是系统原生）
    private func setPressed(_ p: Bool) {
        guard p != pressed else { return }
        pressed = p
        let target = p ? CGAffineTransform(scaleX: peakScale, y: peakScale) : .identity
        UIView.animate(withDuration: p ? pressDuration : releaseDuration,
                       delay: 0,
                       options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.wrapper.transform = target
        }
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

// MARK: - Qobuz 页（2026-12-01：替换原来的占位「广播」页）
//
// 设计对齐 AM：顶部大标题「Qobuz」+ 右上角登录小胶囊；
// 搜索 Qobuz 官方 API（专辑 / 单曲 / 歌单），点进专辑/歌单看曲目，直接播放/下载。
// 登录走 QobuzService（直连 qobuz.com），密码不落盘；下载完成后自动进资料库。
final class V1QobuzController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {

    private let titleLabel = UILabel()
    private let loginBtn = UIButton(type: .system)
    private let searchBar = UIView()
    private let searchGlass = UIVisualEffectView()
    private let magnifier = UIImageView(image: UIImage(systemName: "magnifyingglass",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)))
    private let field = UITextField()
    private let scope = UISegmentedControl(items: ["专辑", "单曲", "歌单"])
    private let table = UITableView(frame: .zero, style: .plain)
    private let hint = UILabel()

    private var st: [String: Any] = [:]
    private var rows: [[String: Any]] = []
    private var queueTracks: [[String: Any]] = []
    private var inDetail = false
    private var detailTitle = ""
    private var detailCover = ""
    private var busy = false
    private var query = ""
    private var loadTask: Task<Void, Never>?
    private var didAutoDemo = false

    private var loggedIn: Bool {
        guard (st["loggedIn"] as? Bool) == true else { return false }
        return (st["hasSavedCreds"] as? Bool) == true
    }
    private var userName: String { (st["userName"] as? String) ?? "" }

    // MARK: - 生命周期
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        setupTitle()
        setupLoginButton()
        setupSearch()
        setupTable()
        setupHint()
        refreshStatus()
        // 启动时静默尝试从官方 web 包提取 app_id/app_secret（写死的那组可能会失效）
        Task { @MainActor in
            let ok = await QobuzService.shared.refreshAppCredentialsFromWeb()
            barLog("[QZ] auto app credentials ok=\(ok)")
            self.refreshStatus()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 调试口：V1_QZ_LOGIN=1 时自动弹登录卡（真机/模拟器验收用）
        if ProcessInfo.processInfo.environment["V1_QZ_LOGIN"] == "1", !didAutoDemo {
            didAutoDemo = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.showLogin() }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-qzdiag"), !didAutoDemo {
            didAutoDemo = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                Task {
                    let d = await QobuzService.shared.diagnostics()
                    let js = (try? JSONSerialization.data(withJSONObject: d, options: .sortedKeys))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    barLog("[QZDIAG] " + js)
                }
            }
        }
    }

    // MARK: - 顶部
    private func setupTitle() {
        titleLabel.text = "Qobuz"
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.textColor = .label
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 16),
        ])
    }

    private func setupLoginButton() {
        var cfg = UIButton.Configuration.gray()
        cfg.cornerStyle = .capsule
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14)
        cfg.baseForegroundColor = .label
        cfg.attributedTitle = AttributedString("登录")
        loginBtn.configuration = cfg
        loginBtn.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        loginBtn.translatesAutoresizingMaskIntoConstraints = false
        loginBtn.addTarget(self, action: #selector(tapLogin), for: .touchUpInside)
        view.addSubview(loginBtn)
        NSLayoutConstraint.activate([
            loginBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            loginBtn.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
        ])
    }

    private func setupSearch() {
        searchBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(searchBar)

        searchGlass.layer.cornerRadius = 22
        searchGlass.layer.cornerCurve = .continuous
        searchGlass.clipsToBounds = true
        if #available(iOS 26.0, *) {
            searchGlass.effect = UIGlassEffect(style: .regular)
        } else {
            searchGlass.effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        searchGlass.translatesAutoresizingMaskIntoConstraints = false
        searchBar.addSubview(searchGlass)

        searchBar.layer.borderWidth = 0.5
        searchBar.layer.borderColor = UIColor.separator.cgColor
        searchBar.layer.cornerRadius = 22
        searchBar.layer.cornerCurve = .continuous

        magnifier.tintColor = .label
        magnifier.contentMode = .scaleAspectFit
        magnifier.translatesAutoresizingMaskIntoConstraints = false
        searchBar.addSubview(magnifier)

        field.textColor = .label
        field.tintColor = .label
        field.font = .systemFont(ofSize: 17)
        field.attributedPlaceholder = NSAttributedString(
            string: "歌手、专辑、歌单",
            attributes: [.foregroundColor: UIColor.secondaryLabel])
        field.returnKeyType = .search
        field.delegate = self
        field.autocorrectionType = .no
        field.translatesAutoresizingMaskIntoConstraints = false
        searchBar.addSubview(field)

        scope.selectedSegmentIndex = 0
        scope.addTarget(self, action: #selector(scopeChanged), for: .valueChanged)
        scope.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scope)

        NSLayoutConstraint.activate([
            searchBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            searchBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            searchBar.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 14),
            searchBar.heightAnchor.constraint(equalToConstant: 44),
            searchGlass.leadingAnchor.constraint(equalTo: searchBar.leadingAnchor),
            searchGlass.trailingAnchor.constraint(equalTo: searchBar.trailingAnchor),
            searchGlass.topAnchor.constraint(equalTo: searchBar.topAnchor),
            searchGlass.bottomAnchor.constraint(equalTo: searchBar.bottomAnchor),
            magnifier.leadingAnchor.constraint(equalTo: searchBar.leadingAnchor, constant: 14),
            magnifier.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),
            magnifier.widthAnchor.constraint(equalToConstant: 19),
            magnifier.heightAnchor.constraint(equalToConstant: 19),
            field.leadingAnchor.constraint(equalTo: magnifier.trailingAnchor, constant: 8),
            field.trailingAnchor.constraint(equalTo: searchBar.trailingAnchor, constant: -12),
            field.centerYAnchor.constraint(equalTo: searchBar.centerYAnchor),

            scope.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            scope.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            scope.topAnchor.constraint(equalTo: searchBar.bottomAnchor, constant: 10),
            scope.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    private func setupTable() {
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorInset = UIEdgeInsets(top: 0, left: 88, bottom: 0, right: 20)
        table.rowHeight = 76
        table.keyboardDismissMode = .onDrag
        table.contentInsetAdjustmentBehavior = .automatic
        table.contentInset.bottom = 96
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: scope.bottomAnchor, constant: 6),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func setupHint() {
        hint.numberOfLines = 0
        hint.textAlignment = .center
        hint.font = .systemFont(ofSize: 14)
        hint.textColor = .secondaryLabel
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            hint.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
            hint.centerYAnchor.constraint(equalTo: table.centerYAnchor, constant: -40),
        ])
    }

    // MARK: - 账号
    private func refreshStatus() {
        st = QobuzService.shared.status()
        paintLogin()
        if !loggedIn && !busy && !inDetail {
            hint.text = "登录你的 Qobuz 账号后，可以搜索专辑 / 单曲 / 歌单，播放最高 24bit/192kHz FLAC，下载后自动进资料库。"
        } else if loggedIn && rows.isEmpty && query.isEmpty {
            loadHomeIfNeeded()
        }
    }

    private var qzHomeLoaded = false
    /// 登录后自动加载「我的歌单 + 收藏专辑」，让 Qobuz 页不是空白
    private func loadHomeIfNeeded() {
        guard loggedIn, !qzHomeLoaded, rows.isEmpty, !busy, query.isEmpty else { return }
        qzHomeLoaded = true
        busy = true
        hint.text = "加载中…"
        Task { @MainActor in
            let pls = await QobuzService.shared.userPlaylists()
            let favs = await QobuzService.shared.favorites("album")
            self.busy = false
            var out: [[String: Any]] = []
            for p in pls {
                out.append(["kind": "playlist", "id": String(describing: p["id"] ?? ""),
                            "title": (p["name"] as? String) ?? "未知歌单",
                            "sub": "我的歌单 · \(((p["tracks_count"] as? Int) ?? 0)) 首",
                            "cover": self.coverOf(p)])
            }
            for a in favs {
                out.append(["kind": "album", "id": String(describing: a["id"] ?? ""),
                            "title": (a["title"] as? String) ?? "未知专辑",
                            "sub": "我的收藏 · \(self.artistOf(a))",
                            "cover": self.coverOf(a)])
            }
            self.rows = out
            self.table.reloadData()
            self.hint.text = out.isEmpty ? "没加载到 Qobuz 歌单/收藏（可能需要重新登录）" : ""
        }
    }

    private func paintLogin() {
        var cfg = loginBtn.configuration ?? .gray()
        cfg.cornerStyle = .capsule
        cfg.attributedTitle = AttributedString(loggedIn ? (userName.isEmpty ? "Qobuz" : userName) : "登录")
        loginBtn.configuration = cfg
    }

    @objc private func tapLogin() {
        if loggedIn { showAccount() } else { showLogin() }
    }

    private func showLogin() {
        let vc = V1QobuzLoginSheet()
        vc.modalPresentationStyle = .pageSheet
        if let sheet = vc.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 24
        }
        vc.onLoggedIn = { [weak self] in
            guard let self else { return }
            self.qzHomeLoaded = false
            self.refreshStatus()
            self.hint.text = ""
            if !self.query.isEmpty { self.runSearch(self.query) }
            else { self.loadHomeIfNeeded() }
        }
        present(vc, animated: true)
    }

    private func showAccount() {
        let sub = (st["subscription"] as? String) ?? "—"
        let alert = UIAlertController(title: "Qobuz 账号",
                                      message: "用户名：\(userName.isEmpty ? "—" : userName)\n订阅：\(sub)",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "退出登录", style: .destructive) { [weak self] _ in
            _ = QobuzService.shared.logout()
            NotificationCenter.default.post(name: .v1QobuzAuthChanged, object: nil)
            self?.refreshStatus()
            self?.rows = []; self?.queueTracks = []; self?.inDetail = false
            self?.table.reloadData()
        })
        present(alert, animated: true)
    }

    // MARK: - 搜索
    @objc private func scopeChanged() {
        if !query.isEmpty { runSearch(query) }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        let q = (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        runSearch(q)
        return true
    }

    private func runSearch(_ q: String) {
        guard loggedIn else {
            hint.text = "还没登录 Qobuz。登录你自己的账号后才能搜索和播放（最高 24bit/192kHz FLAC）。"
            return
        }
        query = q
        loadTask?.cancel()
        busy = true
        inDetail = false
        hint.text = "搜索中…"
        let seg = scope.selectedSegmentIndex
        loadTask = Task { [weak self] in
            let r = await QobuzService.shared.search(["query": q, "limit": 30])
            await MainActor.run {
                guard let self, let r = r as? [String: Any] else { return }
                self.busy = false
                self.applySearch(r, seg: seg)
            }
        }
    }

    private func applySearch(_ r: [String: Any], seg: Int) {
        if seg == 0 {
            let items = (r["albums"] as? [[String: Any]]) ?? []
            rows = items.map { a in
                ["kind": "album", "id": String(describing: a["id"] ?? ""),
                 "title": (a["title"] as? String) ?? "未知专辑",
                 "sub": "\(artistOf(a)) · \(((a["tracks_count"] as? Int) ?? 0)) 首",
                 "cover": coverOf(a)]
            }
            if rows.isEmpty { hint.text = "没搜到专辑。换个关键词，或确认账号所在地区有没有这张。" }
            else { hint.text = "" }
        } else if seg == 1 {
            let items = (r["tracks"] as? [[String: Any]]) ?? []
            queueTracks = items.map { t in
                ["kind": "track",
                 "trackId": String(describing: t["id"] ?? ""),
                 "title": (t["title"] as? String) ?? "未知曲目",
                 "artist": artistOf(t),
                 "album": ((t["album"] as? [String: Any])?["title"] as? String) ?? "",
                 "cover": coverOf(t),
                 "duration": (t["duration"] as? Double) ?? 0]
            }
            rows = queueTracks.enumerated().map { i, t in
                ["kind": "searchTrack", "row": i,
                 "title": t["title"] ?? "", "sub": "\(t["artist"] ?? "") · \(fmtTime(t["duration"] as? Double ?? 0))",
                 "cover": t["cover"] ?? ""]
            }
            if rows.isEmpty { hint.text = "没搜到单曲。换个关键词，或切到「专辑」再试。" }
            else { hint.text = "" }
        } else {
            let items = (r["playlists"] as? [[String: Any]]) ?? []
            rows = items.map { p in
                ["kind": "playlist", "id": String(describing: p["id"] ?? ""),
                 "title": (p["name"] as? String) ?? "未知歌单",
                 "sub": "\(artistOf(p)) · \(((p["tracks_count"] as? Int) ?? 0)) 首",
                 "cover": coverOf(p)]
            }
            if rows.isEmpty { hint.text = "没搜到歌单。换个关键词试试。" }
            else { hint.text = "" }
        }
    }

    // MARK: - 详情
    private func openDetail(kind: String, id: String) {
        guard !id.isEmpty, id != "nil" else { return }
        busy = true
        hint.text = "正在打开…"
        loadTask = Task { [weak self] in
            let r: Any
            if kind == "album" {
                r = await QobuzService.shared.albumGet(["albumId": id])
            } else {
                r = await QobuzService.shared.playlistGet(["playlistId": id])
            }
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                guard let info = r as? [String: Any], (info["ok"] as? Bool) != false else {
                    self.hint.text = "打不开这个\(kind == "album" ? "专辑" : "歌单")"
                    self.table.reloadData()
                    return
                }
                let items = ((info["tracks"] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
                self.detailTitle = (info["title"] as? String) ?? (info["name"] as? String) ?? ""
                self.detailCover = self.coverOf(info)
                self.queueTracks = items.map { t in
                    ["kind": "track",
                     "trackId": String(describing: t["id"] ?? ""),
                     "title": (t["title"] as? String) ?? "未知曲目",
                     "artist": self.artistOf(t),
                     "album": self.detailTitle,
                     "cover": self.coverOf(t).isEmpty ? self.detailCover : self.coverOf(t),
                     "duration": (t["duration"] as? Double) ?? 0]
                }
                self.rows = self.queueTracks.enumerated().map { i, t in
                    ["kind": "detailTrack", "row": i,
                     "title": t["title"] ?? "",
                     "sub": "\(t["artist"] ?? "") · \(self.fmtTime(t["duration"] as? Double ?? 0))",
                     "cover": t["cover"] ?? ""]
                }
                self.inDetail = true
                self.hint.text = self.rows.isEmpty ? "这个\(kind == "album" ? "专辑" : "歌单")没有可播曲目" : ""
                self.table.reloadData()
            }
        }
    }

    // MARK: - 播放 / 下载
    private func playTracks(_ items: [[String: Any]], index i: Int) {
        guard !items.isEmpty else { return }
        let idx = max(0, min(items.count - 1, i))
        var queue: [[String: Any]] = items.map { t in
            var d: [String: Any] = [
                "provider": "qobuz",
                "trackId": t["trackId"] ?? "",
                "title": t["title"] ?? "",
                "artist": t["artist"] ?? "",
                "album": t["album"] ?? "",
                "cover": t["cover"] ?? "",
            ]
            if let dur = t["duration"] as? Double { d["duration"] = dur }
            return d
        }
        if queue.isEmpty { return }
        V1PendingSong.shared.song = queue[idx]
        V1PendingSong.shared.queue = queue
        (tabBarController as? V1RootController)?.openNowPlaying()
    }

    private func downloadTracks(_ items: [[String: Any]]) {
        guard loggedIn else { showLogin(); return }
        guard !items.isEmpty else { return }
        let payload: [[String: Any]] = items.map { t in
            ["id": t["trackId"] ?? "",
             "title": t["title"] ?? "",
             "performer": ["name": t["artist"] ?? ""],
             "albumTitle": t["album"] ?? "",
             "duration": t["duration"] ?? 0]
        }
        let alert = UIAlertController(title: "Qobuz 下载", message: "开始下载 \(payload.count) 首…", preferredStyle: .alert)
        present(alert, animated: true)
        Task { [weak self] in
            let r = await QobuzService.shared.download(["items": payload, "quality": 4])
            await MainActor.run {
                alert.dismiss(animated: true) {
                    guard let self else { return }
                    let done = (r["done"] as? Int) ?? 0
                    let skip = (r["skip"] as? Int) ?? 0
                    let fail = (r["fail"] as? Int) ?? 0
                    let msg = "成功 \(done) · 跳过 \(skip) · 失败 \(fail)"
                    let a = UIAlertController(title: "下载结束", message: msg, preferredStyle: .alert)
                    a.addAction(UIAlertAction(title: "好", style: .default))
                    self.present(a, animated: true)
                }
            }
        }
    }

    // MARK: - 表格
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = V1SearchRowCell(style: .default, reuseIdentifier: nil)
        let r = rows[indexPath.row]
        cell.titleLabel.text = (r["title"] as? String) ?? ""
        cell.detailLabel.text = (r["sub"] as? String) ?? ""
        cell.cover.layer.cornerRadius = 8
        if let s = r["cover"] as? String, let u = URL(string: s) {
            cell.cover.image = UIImage(systemName: "music.note")
            URLSession.shared.dataTask(with: u) { data, _, _ in
                guard let data, let img = UIImage(data: data) else { return }
                DispatchQueue.main.async { cell.cover.image = img }
            }.resume()
        } else {
            cell.cover.image = UIImage(systemName: "music.note")
        }
        return cell
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.row < rows.count else { return }
        let r = rows[indexPath.row]
        switch (r["kind"] as? String) ?? "" {
        case "album": openDetail(kind: "album", id: (r["id"] as? String) ?? "")
        case "playlist": openDetail(kind: "playlist", id: (r["id"] as? String) ?? "")
        case "searchTrack": playTracks(queueTracks, index: (r["row"] as? Int) ?? 0)
        case "detailTrack": playTracks(queueTracks, index: (r["row"] as? Int) ?? 0)
        default: break
        }
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath)
        -> UISwipeActionsConfiguration? {
        guard indexPath.row < rows.count else { return nil }
        let r = rows[indexPath.row]
        let kind = (r["kind"] as? String) ?? ""
        guard kind == "searchTrack" || kind == "detailTrack" else { return nil }
        let act = UIContextualAction(style: .normal, title: "下载") { [weak self] _, _, done in
            guard let self else { done(false); return }
            if kind == "searchTrack" && !self.query.isEmpty {
                /* 单曲搜索结果与详情共用 queueTracks */
            }
            self.downloadTracks(self.queueTracks)
            done(true)
        }
        act.backgroundColor = .systemBlue
        return UISwipeActionsConfiguration(actions: [act])
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard inDetail else { return nil }
        let box = UIView()
        box.backgroundColor = .systemBackground
        let back = UIButton(type: .system)
        back.setTitle("‹ 搜索结果", for: .normal)
        back.titleLabel?.font = .systemFont(ofSize: 14)
        back.addTarget(self, action: #selector(backToResults), for: .touchUpInside)
        back.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(back)

        let cover = UIImageView()
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 8
        cover.backgroundColor = .secondarySystemBackground
        cover.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(cover)
        if let u = URL(string: detailCover) {
            URLSession.shared.dataTask(with: u) { data, _, _ in
                guard let data, let img = UIImage(data: data) else { return }
                DispatchQueue.main.async { cover.image = img }
            }.resume()
        }

        let title = UILabel()
        title.text = detailTitle
        title.font = .systemFont(ofSize: 18, weight: .bold)
        title.numberOfLines = 2
        title.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(title)

        let dl = UIButton(type: .system)
        dl.setTitle("下载全部", for: .normal)
        dl.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        dl.addTarget(self, action: #selector(downloadAll), for: .touchUpInside)
        dl.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(dl)

        NSLayoutConstraint.activate([
            back.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            back.topAnchor.constraint(equalTo: box.topAnchor, constant: 4),
            cover.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            cover.topAnchor.constraint(equalTo: back.bottomAnchor, constant: 8),
            cover.widthAnchor.constraint(equalToConstant: 88),
            cover.heightAnchor.constraint(equalToConstant: 88),
            title.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 12),
            title.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -20),
            title.topAnchor.constraint(equalTo: cover.topAnchor, constant: 4),
            dl.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            dl.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),
            box.heightAnchor.constraint(equalToConstant: 132),
        ])
        return box
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        inDetail ? 132 : 0
    }

    @objc private func backToResults() {
        inDetail = false
        queueTracks = []
    }

    @objc private func downloadAll() { downloadTracks(queueTracks) }

    // MARK: - 工具
    private func fmtTime(_ sec: Double) -> String {
        let s = max(0, Int(sec.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func coverOf(_ o: [String: Any]) -> String {
        if let s = o["cover"] as? String, !s.isEmpty { return s }
        if let im = o["image"] as? [String: Any] {
            if let s = im["large"] as? String { return s }
            if let s = im["small"] as? String { return s }
            if let s = im["thumbnail"] as? String { return s }
        }
        if let arr = o["images"] as? [[String: Any]], let im = arr.first {
            if let s = im["large"] as? String { return s }
            if let s = im["thumbnail"] as? String { return s }
        }
        if let t = o["tracks"] as? [String: Any], let arr = t["items"] as? [[String: Any]] {
            for x in arr { let c = coverOf(x); if !c.isEmpty { return c } }
        }
        return ""
    }

    private func artistOf(_ o: [String: Any]) -> String {
        if let p = o["performer"] as? [String: Any], let n = p["name"] as? String { return n }
        if let a = o["artist"] as? [String: Any], let n = a["name"] as? String { return n }
        if let a = o["artist"] as? String, !a.isEmpty { return a }
        if let owner = o["owner"] as? [String: Any] {
            if let n = owner["display_name"] as? String { return n }
            if let n = owner["name"] as? String { return n }
        }
        return ""
    }
}

// MARK: - Qobuz 登录卡片（App Store 登录那种：遮罩 + 居中圆角卡片）
final class V1QobuzLoginController: UIViewController {
    var onLoggedIn: (() -> Void)?

    private let dim = UIView()
    private let card = UIView()
    private let email = UITextField()
    private let password = UITextField()
    private let errLabel = UILabel()
    private let goBtn = UIButton(type: .system)
    private var busy = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        dim.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        dim.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(dim)
        let tap = UITapGestureRecognizer(target: self, action: #selector(close))
        dim.addGestureRecognizer(tap)

        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        let title = UILabel()
        title.text = "登录 Qobuz"
        title.font = .systemFont(ofSize: 20, weight: .bold)
        title.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(title)

        let closeBtn = UIButton(type: .system)
        closeBtn.setImage(UIImage(systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)), for: .normal)
        closeBtn.tintColor = .secondaryLabel
        closeBtn.backgroundColor = UIColor.tertiarySystemFill
        closeBtn.layer.cornerRadius = 15
        closeBtn.addTarget(self, action: #selector(close), for: .touchUpInside)
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(closeBtn)

        let sub = UILabel()
        sub.text = "用你自己的 Qobuz 账号。邮箱和密码只发给 qobuz.com，不经过任何第三方。"
        sub.font = .systemFont(ofSize: 13)
        sub.textColor = .secondaryLabel
        sub.numberOfLines = 0
        sub.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(sub)

        configureField(email, placeholder: "邮箱", secure: false)
        email.keyboardType = .emailAddress
        email.textContentType = .username
        email.autocapitalizationType = .none
        card.addSubview(email)

        configureField(password, placeholder: "密码", secure: true)
        password.textContentType = .password
        card.addSubview(password)

        errLabel.font = .systemFont(ofSize: 12)
        errLabel.textColor = .systemRed
        errLabel.numberOfLines = 0
        errLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(errLabel)

        goBtn.setTitle("登录", for: .normal)
        goBtn.titleLabel?.font = .systemFont(ofSize: 16, weight: .bold)
        goBtn.setTitleColor(.white, for: .normal)
        goBtn.backgroundColor = UIColor(red: 0.98, green: 0.18, blue: 0.34, alpha: 1)
        goBtn.layer.cornerRadius = 12
        goBtn.addTarget(self, action: #selector(submit), for: .touchUpInside)
        goBtn.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(goBtn)

        let forgot = UIButton(type: .system)
        forgot.setTitle("忘记密码？去 Qobuz 网页", for: .normal)
        forgot.titleLabel?.font = .systemFont(ofSize: 12)
        forgot.setTitleColor(.tertiaryLabel, for: .normal)
        forgot.addTarget(self, action: #selector(openForgot), for: .touchUpInside)
        forgot.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(forgot)

        NSLayoutConstraint.activate([
            dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dim.topAnchor.constraint(equalTo: view.topAnchor),
            dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            card.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 360),

            title.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            title.topAnchor.constraint(equalTo: card.topAnchor, constant: 18),
            closeBtn.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            closeBtn.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 30),
            closeBtn.heightAnchor.constraint(equalToConstant: 30),

            sub.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            sub.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            sub.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 6),

            email.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
            email.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18),
            email.topAnchor.constraint(equalTo: sub.bottomAnchor, constant: 14),
            email.heightAnchor.constraint(equalToConstant: 46),

            password.leadingAnchor.constraint(equalTo: email.leadingAnchor),
            password.trailingAnchor.constraint(equalTo: email.trailingAnchor),
            password.topAnchor.constraint(equalTo: email.bottomAnchor, constant: 10),
            password.heightAnchor.constraint(equalToConstant: 46),

            errLabel.leadingAnchor.constraint(equalTo: email.leadingAnchor),
            errLabel.trailingAnchor.constraint(equalTo: email.trailingAnchor),
            errLabel.topAnchor.constraint(equalTo: password.bottomAnchor, constant: 8),

            goBtn.leadingAnchor.constraint(equalTo: email.leadingAnchor),
            goBtn.trailingAnchor.constraint(equalTo: email.trailingAnchor),
            goBtn.topAnchor.constraint(equalTo: errLabel.bottomAnchor, constant: 12),
            goBtn.heightAnchor.constraint(equalToConstant: 46),

            forgot.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            forgot.topAnchor.constraint(equalTo: goBtn.bottomAnchor, constant: 12),
            forgot.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 调试口：V1_QZ_FAKE=1 → 自动填一组假账号提交，验证登录失败提示（不进真实凭据）
        if ProcessInfo.processInfo.environment["V1_QZ_FAKE"] == "1" {
            email.text = "v1-test@example.com"
            password.text = "not-a-real-password"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, !self.busy else { return }
                self.submit()
            }
        }
    }

    private func configureField(_ f: UITextField, placeholder: String, secure: Bool) {
        f.placeholder = placeholder
        f.isSecureTextEntry = secure
        f.font = .systemFont(ofSize: 15)
        f.backgroundColor = .tertiarySystemFill
        f.layer.cornerRadius = 11
        f.layer.cornerCurve = .continuous
        let pad = UIView(frame: CGRect(x: 0, y: 0, width: 12, height: 1))
        f.leftView = pad
        f.leftViewMode = .always
        f.translatesAutoresizingMaskIntoConstraints = false
        f.autocorrectionType = .no
    }

    @objc private func close() {
        if isBeingDismissed { return }
        dismiss(animated: true)
    }

    @objc private func openForgot() {
        if let u = URL(string: "https://www.qobuz.com/signin") { UIApplication.shared.open(u) }
    }

    @objc private func submit() {
        guard !busy else { return }
        let e = (email.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let p = password.text ?? ""
        guard !e.isEmpty, !p.isEmpty else { show("邮箱和密码都要填"); return }
        busy = true
        goBtn.setTitle("登录中…", for: .normal)
        goBtn.isEnabled = false
        Task { [weak self] in
            let r = await QobuzService.shared.login(["email": e, "password": p])
            await MainActor.run {
                guard let self else { return }
                self.busy = false
                self.goBtn.setTitle("登录", for: .normal)
                self.goBtn.isEnabled = true
                if (r["loggedIn"] as? Bool) == true {
                    self.onLoggedIn?()
                    self.dismiss(animated: true)
                } else {
                    self.show((r["error"] as? String) ?? "登录失败（检查账号密码，或换网络/代理）")
                }
            }
        }
    }

    private func show(_ msg: String) {
        errLabel.text = msg
        view.layoutIfNeeded()
    }
}

// MARK: - 歌手页 / 专辑页（2026-12-01）
//
// 从搜索结果、主页「常听艺人」、搜索行左滑进；数据走 KugouService 的
// singerInfo/singerSongs/singerAlbums/albumFull；点歌直接进 V1 播放页（带队列）。

enum V1SongNorm {
    /// 酷狗/其它源字段名不一致：统一成播放器认识的 title/artist/album/cover
    static func norm(_ s: [String: Any]) -> [String: Any] {
        var d = s
        if (d["title"] as? String)?.isEmpty != false { d["title"] = d["name"] ?? "" }
        if (d["artist"] as? String)?.isEmpty != false { d["artist"] = d["singer"] ?? "" }
        if (d["album"] as? String)?.isEmpty != false { d["album"] = d["albumName"] ?? "" }
        if (d["cover"] as? String)?.isEmpty != false { d["cover"] = d["img"] ?? "" }
        if d["provider"] == nil { d["provider"] = "kg" }
        return d
    }
}

final class V1ArtistController: UIViewController, V1ZoomAlignmentTarget {
    private let artistId: String
    private let artistName: String

    func v1ZoomAlignmentRect(in root: UIView) -> CGRect? {
        guard let t = hero.zoomTarget(in: root) else { return nil }
        return V1ZoomAlignment.visibleRect(t.rect, from: t.view, in: root)
    }
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let hero = V1ArtistHero()
    private let backBtn = V1GlassBackButton()
    private let cache = V1ImageCache.shared

    private var info: [String: Any] = [:]
    private var songs: [[String: Any]] = []
    private var albums: [[String: Any]] = []
    private var tint: UIColor = UIColor(white: 0.12, alpha: 1)
    private var loaded = false
    private var latestAlbum: [String: Any]?
    private var moreBtn: UIButton?
    private var rowAnchor: UIButton?
    private var initialPic: String = ""
    private var navMoreItem: UIBarButtonItem?
    static var artistCache: [String: [String: Any]] = [:]

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    init(artistId: String, name: String, pic: String = "") {
        self.artistId = artistId
        self.artistName = name
        self.initialPic = pic
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = tint
        navigationController?.setNavigationBarHidden(true, animated: false)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never   // 头图要顶到状态栏下面（AM 是整屏）
        view.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = 26
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -140),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        // 右上角：导航栏 BarButtonItem（系统 bar 玻璃 → 菜单形变，AM 同款）
        if let nav = navigationController {
            let ap = UINavigationBarAppearance()
            ap.configureWithTransparentBackground()
            nav.navigationBar.standardAppearance = ap
            nav.navigationBar.scrollEdgeAppearance = ap
            nav.navigationBar.tintColor = .white
            nav.setNavigationBarHidden(false, animated: false)
        }
        backBtn.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(backBtn)
        NSLayoutConstraint.activate([
            backBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            backBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            backBtn.widthAnchor.constraint(equalToConstant: 40),
            backBtn.heightAnchor.constraint(equalToConstant: 40),
        ])
        backBtn.isHidden = (navigationController?.viewControllers.count ?? 1) > 1
        let shareItem = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"),
                                        style: .plain, target: self, action: #selector(shareArtist))
        let moreItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis"),
                                       style: .plain, target: nil, action: nil)
        moreItem.menu = artistMenu()
        self.navMoreItem = moreItem
        navigationItem.rightBarButtonItems = [moreItem, shareItem]
        // 系统导航栏的返回键保留（这是正确的那一个）；自绘的 backBtn 只在被 present 成根页（没有系统返回键）时才显示
        if !initialPic.isEmpty {
            info["pic"] = initialPic
            build()          // 先用搜索结果的头像占位，网络数据回来再重建
        }
        loadData()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // push 进栈时用系统导航栏返回键（正确的那一个）；present 成根页时没有系统返回键，才显示自绘 backBtn
        backBtn.isHidden = (navigationController?.viewControllers.count ?? 1) > 1
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let nav = navigationController {
            NSLog("[ARTIST] appear barHidden=\(nav.isNavigationBarHidden) count=\(nav.viewControllers.count) popEnabled=\(nav.interactivePopGestureRecognizer?.isEnabled ?? false)")
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-backprobe") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, let nav = self.navigationController else { return }
                NSLog("[BACKPROBE] stack=\(nav.viewControllers.map { String(describing: type(of: $0)) })")
                nav.popViewController(animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    NSLog("[BACKPROBE] after pop stack=\(nav.viewControllers.map { String(describing: type(of: $0)) }) top=\(String(describing: nav.topViewController.map { type(of: $0) }))")
                }
            }
        }
    }


    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }

    private func loadData() {
        guard !loaded, !artistId.isEmpty else { return }
        if let cached = V1ArtistController.artistCache[artistId] {
            info = cached
            songs = (cached["songs"] as? [[String: Any]]) ?? []
            albums = (cached["albums"] as? [[String: Any]]) ?? []
            applyColor()
            build()
        }
        Task { [weak self] in
            let d = await KugouService.shared.artistFull(id: self?.artistId ?? "", name: self?.artistName ?? "")
            await MainActor.run {
                guard let self else { return }
                self.loaded = true
                self.info = d
                V1ArtistController.artistCache[self.artistId] = d
                self.songs = (d["songs"] as? [[String: Any]]) ?? []
                self.albums = (d["albums"] as? [[String: Any]]) ?? []
                self.applyColor()
                self.build()
                let env2 = ProcessInfo.processInfo.environment
                if env2["V1_LIQUID_OPEN"] == "1", let s0 = self.songs.first {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        let anchor = (self.rowAnchor?.window != nil ? self.rowAnchor : self.moreBtn)
                        if let anchor { self.songMenu(s0, index: 0, anchor: anchor) }
                    }
                }
                if env2["V1_LIQUID_STRESS"] == "1", let anchor = self.moreBtn {
                    V1LiquidMenuStress.run(host: self.view, anchor: anchor,
                                           hostVC: self)
                }
                if ProcessInfo.processInfo.environment["V1_OPEN_PICKER"] == "1", let s0 = self.songs.first {
                    let pc = V1PlaylistPickerController(song: V1SongNorm.norm(s0))
                    self.present(pc, animated: false)
                }
                if ProcessInfo.processInfo.environment["V1_OPEN_SONGS"] == "1", !self.songs.isEmpty {
                    let vc = V1ArtistSongsController(songs: self.songs, title: "歌曲排行",
                                                     tint: self.tint, artistName: self.artistName)
                    self.navigationController?.pushViewController(vc, animated: false)
                }
                if ProcessInfo.processInfo.environment["V1_ARTIST_PLAY"] == "1", !self.songs.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self else { return }
                        self.play(self.songs, index: 0)
                    }
                }
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        guard w > 1 else { return }
        let target = w * 1.2
        if abs(hero.frame.height - target) > 1 {
            hero.frame = CGRect(x: 0, y: 0, width: w, height: target)
            hero.setNeedsLayout()
        }
    }

    /// 用歌手头像的主色铺底（AM 的做法）
    private func applyColor() {
        let pic = (info["pic"] as? String) ?? ""
        guard let u = URL(string: pic) else { return }
        V1ColorExtractor.color(for: u) { [weak self] color in
            guard let self, let color else { return }
            self.tint = color
            self.view.backgroundColor = color
            self.hero.gradientColor = color
            self.build()
            self.setNeedsStatusBarAppearanceUpdate()
        }
    }

    private func build() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        let pic = (info["pic"] as? String) ?? ""
        let name = (info["name"] as? String) ?? artistName
        let w = UIScreen.main.bounds.width
        hero.frame = CGRect(x: 0, y: 0, width: w, height: w * 1.2)
        hero.configure(imageURL: pic, title: name)
        hero.gradientColor = tint
        hero.onPlay = { [weak self] in
            guard let self, !self.songs.isEmpty else { return }
            self.play(self.songs, index: 0)
        }
        hero.onInfo = { [weak self] in
            guard let self else { return }
            let desc = (self.info["desc"] as? String) ?? "暂无简介"
            let a = UIAlertController(title: name, message: desc, preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "好", style: .default))
            self.present(a, animated: true)
        }
        hero.onStar = { [weak self] in
            guard let self else { return }
            let key = "v1.artist.star." + self.artistId
            let on = !UserDefaults.standard.bool(forKey: key)
            UserDefaults.standard.set(on, forKey: key)
            self.hero.isStarred = on
        }
        hero.isStarred = UserDefaults.standard.bool(forKey: "v1.artist.star." + artistId)
        // UIStackView 不吃 frame：给头图套一个固定高度的容器（宽度撑满、高度=屏宽）
        let heroBox = UIView()
        hero.translatesAutoresizingMaskIntoConstraints = false
        heroBox.addSubview(hero)
        NSLayoutConstraint.activate([
            hero.leadingAnchor.constraint(equalTo: heroBox.leadingAnchor),
            hero.trailingAnchor.constraint(equalTo: heroBox.trailingAnchor),
            hero.topAnchor.constraint(equalTo: heroBox.topAnchor),
            hero.bottomAnchor.constraint(equalTo: heroBox.bottomAnchor),
            heroBox.heightAnchor.constraint(equalToConstant: w * 1.2),
        ])
        // 头图和「最新发行」卡之间只有约 8pt（AM 的卡顶在 513pt 左右）
        var topParts: [UIView] = [heroBox]
        if let latest = latestRelease() {
            topParts.append(latestCard(latest))
        }
        let topBox = UIStackView(arrangedSubviews: topParts)
        topBox.axis = .vertical
        topBox.spacing = 8
        stack.addArrangedSubview(topBox)
        navMoreItem?.menu = artistMenu()

        // 歌曲排行：AM 手机端是纵向 5 首；点标题/箭头进完整排行
        if !songs.isEmpty {
            let head = sectionHeader("歌曲排行", chevron: true) { [weak self] src in
                guard let self else { return }
                let vc = V1ArtistSongsController(songs: self.songs, title: "歌曲排行",
                                                 tint: self.tint, artistName: name)
                V1NativeZoom.push(vc, on: self.navigationController, source: nil)
            }
            stack.addArrangedSubview(sectionBox(head, topSongsList()))
        }

        // 专辑：一行 10 个
        let albumList = Array(albums.prefix(10))
        if !albumList.isEmpty {
            let head = sectionHeader("专辑", chevron: true) { [weak self] src in
                guard let self else { return }
                let vc = V1ArtistCollectionController(albums: albumList, title: "专辑",
                                                      tint: self.tint, artistName: name)
                V1NativeZoom.push(vc, on: self.navigationController, source: nil)
            }
            stack.addArrangedSubview(sectionBox(head, cardRow(albumList)))
        }

        // 单曲与 EP：歌曲数 ≤ 3 的专辑（没有就整段隐藏）
        let eps = Array(albums.filter { (($0["songCount"] as? Int) ?? 99) <= 3 }.prefix(10))
        if !eps.isEmpty {
            let head = sectionHeader("单曲与 EP", chevron: true) { [weak self] src in
                guard let self else { return }
                let vc = V1ArtistCollectionController(albums: eps, title: "单曲与 EP",
                                                      tint: self.tint, artistName: name)
                V1NativeZoom.push(vc, on: self.navigationController, source: nil)
            }
            stack.addArrangedSubview(sectionBox(head, cardRow(eps)))
        }
    }

    private func artistMenu() -> UIMenu {
        func act(_ t: String, _ i: String, _ h: @escaping () -> Void) -> UIAction {
            UIAction(title: t, image: UIImage(systemName: i)) { _ in h() }
        }
        let key = "v1.artist.fav." + artistId
        // 状态双源合一：旧的 UserDefaults 标记 + 新的资料库「喜爱」都算数，
        // 这样页面上的加号（写资料库）和菜单里的添加/删除不会各记一套
        let fav = UserDefaults.standard.bool(forKey: key)
            || LibraryStore.shared.containsFavoriteItem(kind: "artist", id: artistId)
        let blockKey = "v1.rec.blockedArtists"
        let blocked = Set(UserDefaults.standard.stringArray(forKey: blockKey) ?? [])
        let menu = UIMenu(children: [
            act(fav ? "取消喜爱" : "喜爱", fav ? "star.slash" : "star") { [weak self] in
                guard let self else { return }
                UserDefaults.standard.set(!fav, forKey: key)
                _ = LibraryStore.shared.toggleFavoriteItem(kind: "artist", id: self.artistId,
                                                           title: (self.info["name"] as? String) ?? self.artistName,
                                                           subtitle: "艺人", artwork: (self.info["pic"] as? String) ?? "")
                self.navMoreItem?.menu = self.artistMenu()
            },
            act("分享", "square.and.arrow.up") { [weak self] in self?.shareArtist() },
            act("减少推荐", "hand.thumbsdown") { [weak self] in
                guard let self else { return }
                var b = blocked
                b.insert(self.artistName)
                UserDefaults.standard.set(Array(b), forKey: blockKey)
                V1Toast.show("将减少推荐「\(self.artistName)」")
            },
        ])
        return menu
    }

    @objc private func shareArtist() {
        let name = (info["name"] as? String) ?? artistName
        let vc = UIActivityViewController(activityItems: ["\(name) - 安妮播放器"], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = view
        present(vc, animated: true)
    }

    @objc private func moreArtist() {
        let a = UIAlertController(title: (info["name"] as? String) ?? artistName,
                                  message: nil, preferredStyle: .actionSheet)
        a.addAction(UIAlertAction(title: "播放全部", style: .default) { [weak self] _ in
            guard let self, !self.songs.isEmpty else { return }
            self.play(self.songs, index: 0)
        })
        a.addAction(UIAlertAction(title: "刷新", style: .default) { [weak self] _ in
            self?.loaded = false
            self?.loadData()
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let p = a.popoverPresentationController {
            p.sourceView = view
            p.sourceRect = CGRect(x: view.bounds.width - 60, y: 120, width: 1, height: 1)
        }
        present(a, animated: true)
    }

    /// 最新发行：按发行日期挑最近的一张
    private func latestRelease() -> [String: Any]? {
        let withDate = albums.compactMap { a -> ([String: Any], String)? in
            guard let d = a["date"] as? String, !d.isEmpty else { return nil }
            return (a, d)
        }
        latestAlbum = withDate.sorted { $0.1 > $1.1 }.first?.0
        return latestAlbum
    }

    private func latestCard(_ a: [String: Any]) -> UIView {
        let box = UIControl()
        box.backgroundColor = UIColor.white.withAlphaComponent(0.08)
        box.layer.cornerRadius = 16
        box.layer.cornerCurve = .continuous
        box.translatesAutoresizingMaskIntoConstraints = false

        let cover = UIImageView()
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 8
        cover.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        cover.image = V1Placeholder.cover
        cover.translatesAutoresizingMaskIntoConstraints = false
        cache.load((a["pic"] as? String) ?? "", into: cover)

        let date = UILabel()
        date.text = (a["date"] as? String).map { V1ArtistController.cnDate($0) } ?? ""
        date.font = .systemFont(ofSize: 13)
        date.textColor = UIColor.white.withAlphaComponent(0.65)
        let title = UILabel()
        title.text = (a["name"] as? String) ?? ""
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .white
        title.numberOfLines = 2
        let count = UILabel()
        let n = (a["songCount"] as? Int) ?? 0
        count.text = n > 0 ? "\(n) 首歌曲" : ""
        count.font = .systemFont(ofSize: 12)
        count.textColor = UIColor.white.withAlphaComponent(0.55)

        let add = UIButton(type: .system)
        add.setImage(UIImage(systemName: "plus",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        add.tintColor = .white
        add.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        add.layer.cornerRadius = 16
        add.addAction(UIAction { [weak self, weak cover] _ in self?.tapLatestAdd(source: cover) }, for: .touchUpInside)

        // AM：专辑名在上，日期/曲目数在下；之前日期被放到最上面，读起来像两条不同信息
        let n2 = (a["songCount"] as? Int) ?? 0
        let d = (a["date"] as? String).map { V1ArtistController.cnDate($0) } ?? ""
        date.text = [d, n2 > 0 ? "\(n2) 首歌曲" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
        count.text = ""
        let texts = UIStackView(arrangedSubviews: [title, date])
        texts.axis = .vertical
        texts.spacing = 3
        texts.translatesAutoresizingMaskIntoConstraints = false

        box.addSubview(cover)
        box.addSubview(texts)
        box.addSubview(add)
        add.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 112),
            cover.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            cover.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            cover.widthAnchor.constraint(equalToConstant: 92),
            cover.heightAnchor.constraint(equalToConstant: 92),
            texts.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 12),
            texts.trailingAnchor.constraint(equalTo: add.leadingAnchor, constant: -8),
            texts.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            add.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            add.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            add.widthAnchor.constraint(equalToConstant: 32),
            add.heightAnchor.constraint(equalToConstant: 32),
        ])
        box.addAction(UIAction { [weak self, weak cover] _ in
            guard let self else { return }
            let vc = V1AlbumController(albumId: (a["id"] as? String) ?? "",
                                       name: (a["name"] as? String) ?? "",
                                       artist: (a["artist"] as? String) ?? "")
            V1NativeZoom.push(vc, on: self.navigationController, source: { [weak cover] in cover })
        }, for: .touchUpInside)
        return padded(box)
    }

    private func tapLatestAdd(source: UIView? = nil) {
        guard let a = latestAlbum else { return }
        let vc = V1AlbumController(albumId: (a["id"] as? String) ?? "",
                                   name: (a["name"] as? String) ?? "",
                                   artist: (a["artist"] as? String) ?? "")
        V1NativeZoom.push(vc, on: navigationController, source: { [weak source] in source })
    }

    /// AM 手机端的歌曲排行：横向分页，3 列 × 每列 5 首（左右滑动）；点行播放、点「…」出菜单
    private func topSongsList() -> UIView {
        let row = UIScrollView()
        row.isPagingEnabled = true
        row.showsHorizontalScrollIndicator = false
        row.alwaysBounceHorizontal = true
        row.delaysContentTouches = true          // 滑动优先，滑动时取消行点击 → 不误触播放
        row.canCancelContentTouches = true
        row.isDirectionalLockEnabled = true
        row.translatesAutoresizingMaskIntoConstraints = false

        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 0
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)

        let pageW = max(1, view.bounds.width)
        for c in 0..<3 {
            let col = UIStackView()
            col.axis = .vertical
            col.spacing = 0
            col.translatesAutoresizingMaskIntoConstraints = false
            col.widthAnchor.constraint(equalToConstant: pageW).isActive = true
            for r in 0..<5 {
                let idx = c * 5 + r
                guard idx < songs.count else { break }
                col.addArrangedSubview(fullRow(songs[idx], index: idx, separator: true))
            }
            inner.addArrangedSubview(col)
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 5 * 68),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        return row
    }

    private func fullRow(_ s: [String: Any], index: Int, separator: Bool) -> UIView {
        let wrap = UIView()
        let control = UIControl()
        control.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(control)

        let cover = UIImageView()
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 6
        cover.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        cover.image = V1Placeholder.cover
        cover.translatesAutoresizingMaskIntoConstraints = false
        var coverURL = (s["cover"] as? String) ?? (s["img"] as? String) ?? ""
        if coverURL.isEmpty {
            let aid = (s["albumId"] as? String) ?? ""
            if !aid.isEmpty && aid != "0" { coverURL = "https://imge.kugou.com/stdmusic/240/\(aid).jpg" }
        }
        cache.load(coverURL, into: cover)

        let t = UILabel()
        t.text = (s["title"] as? String) ?? (s["name"] as? String) ?? ""
        t.font = .systemFont(ofSize: 16)
        t.textColor = .white
        t.lineBreakMode = .byTruncatingTail
        let sub = UILabel()
        sub.text = (s["albumName"] as? String) ?? (s["album"] as? String) ?? ""
        sub.font = .systemFont(ofSize: 13)
        sub.textColor = UIColor.white.withAlphaComponent(0.6)
        sub.lineBreakMode = .byTruncatingTail
        let texts = UIStackView(arrangedSubviews: [t, sub])
        texts.axis = .vertical
        texts.spacing = 2
        texts.translatesAutoresizingMaskIntoConstraints = false

        let more = UIButton(type: .system)
        more.setImage(UIImage(systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        more.tintColor = UIColor.white.withAlphaComponent(0.65)
        more.translatesAutoresizingMaskIntoConstraints = false
        if index == 0 { self.rowAnchor = more }
        more.menu = musicMenu(for: s, index: index)
        more.showsMenuAsPrimaryAction = true

        control.addSubview(cover)
        control.addSubview(texts)
        control.addSubview(more)
        NSLayoutConstraint.activate([
            control.heightAnchor.constraint(equalToConstant: 68),
            control.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 20),
            control.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -12),
            control.topAnchor.constraint(equalTo: wrap.topAnchor),
            cover.leadingAnchor.constraint(equalTo: control.leadingAnchor),
            cover.centerYAnchor.constraint(equalTo: control.centerYAnchor),
            cover.widthAnchor.constraint(equalToConstant: 48),
            cover.heightAnchor.constraint(equalToConstant: 48),
            texts.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 12),
            texts.trailingAnchor.constraint(equalTo: more.leadingAnchor, constant: -8),
            texts.centerYAnchor.constraint(equalTo: control.centerYAnchor),
            more.trailingAnchor.constraint(equalTo: control.trailingAnchor),
            more.centerYAnchor.constraint(equalTo: control.centerYAnchor),
            more.widthAnchor.constraint(equalToConstant: 36),
            more.heightAnchor.constraint(equalToConstant: 36),
        ])
        control.addAction(UIAction { [weak self] _ in self?.play(self?.songs ?? [], index: index) },
                          for: .touchUpInside)
        if separator {
            let line = UIView()
            line.backgroundColor = UIColor.white.withAlphaComponent(0.12)
            line.translatesAutoresizingMaskIntoConstraints = false
            wrap.addSubview(line)
            NSLayoutConstraint.activate([
                line.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 88),
                line.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -12),
                line.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
                line.heightAnchor.constraint(equalToConstant: 0.5),
                wrap.heightAnchor.constraint(equalToConstant: 68),
            ])
        } else {
            wrap.heightAnchor.constraint(equalToConstant: 68).isActive = true
        }
        return wrap
    }

    private func songMenu(_ s: [String: Any], index: Int, anchor: UIView) {
        let norm = V1SongNorm.norm(s)
        V1LiquidMenu.present(
            host: view, anchor: anchor,
            quick: [
                .init(icon: "arrow.down.circle", title: "下载", destructive: false) { [weak self] in
                    guard let self else { return }
                    let r = DownloadQueue.shared.add([["provider": norm["provider"] ?? "kg",
                                                       "quality": v1QualityPref(), "song": norm]])
                    V1Toast.show(((r["added"] as? Int) ?? 0) > 0 ? "已加入下载队列" : "已在下载队列里")
                },
                .init(icon: "text.insert", title: "插播", destructive: false) { [weak self] in
                    guard let self else { return }
                    V1Nav.rootTab(from: self)?.insertNext(song: norm)
                },
                .init(icon: "text.badge.plus", title: "添加到播放列表", destructive: false) { [weak self] in
                    guard let self else { return }
                    self.present(V1PlaylistPickerController(song: norm), animated: true)
                },
            ],
            rows: [
                .init(icon: "pin", title: "置顶歌曲", destructive: false) { [weak self] in
                    guard let self, index < self.songs.count else { return }
                    let song = self.songs.remove(at: index)
                    self.songs.insert(song, at: 0)
                    self.build()
                    V1Toast.show("已置顶")
                },
                .init(icon: "info.circle", title: "查看制作人员", destructive: false) { [weak self] in
                    guard let self else { return }
                    let a = UIAlertController(title: "制作人员",
                                              message: "歌曲：\(norm["title"] ?? "")\n歌手：\(norm["artist"] ?? "")\n专辑：\(norm["album"] ?? "")\n来源：酷狗音乐",
                                              preferredStyle: .alert)
                    a.addAction(UIAlertAction(title: "好", style: .default))
                    self.present(a, animated: true)
                },
            ],
            danger: []
        )
    }

    private func musicMenu(for raw: [String: Any], index: Int) -> UIMenu {
        let norm = V1SongNorm.norm(raw)
        func act(_ t: String, _ i: String, _ destructive: Bool = false, _ h: @escaping () -> Void) -> UIAction {
            UIAction(title: t, image: UIImage(systemName: i),
                     attributes: destructive ? .destructive : []) { _ in h() }
        }
        let quick = UIMenu(title: "", options: .displayInline, children: [
            act("下载", "arrow.down.circle") { [weak self] in
                guard let self else { return }
                let r = DownloadQueue.shared.add([["provider": norm["provider"] ?? "kg", "quality": v1QualityPref(), "song": norm]])
                V1Toast.show(((r["added"] as? Int) ?? 0) > 0 ? "已加入下载队列" : "已在下载队列里")
            },
            act("插播", "text.insert") { [weak self] in
                guard let self else { return }
                V1Nav.rootTab(from: self)?.insertNext(song: norm)
            },
            act("添加到播放列表", "text.badge.plus") { [weak self] in
                guard let self else { return }
                self.present(V1PlaylistPickerController(song: norm), animated: true)
            },
            act("添加到我喜欢", "heart") {
                _ = LibraryStore.shared.toggleFavorite(["song": norm])
                V1Toast.show("已添加到我喜欢")
            },
        ])
        let main = UIMenu(title: "", options: .displayInline, children: [
            act("置顶歌曲", "pin") { [weak self] in
                guard let self, index < self.songs.count else { return }
                let song = self.songs.remove(at: index)
                self.songs.insert(song, at: 0)
                self.build()
                V1Toast.show("已置顶")
            },
            act("查看制作人员", "info.circle") { [weak self] in
                guard let self else { return }
                let a = UIAlertController(title: "制作人员",
                                          message: "歌曲：\(norm["title"] ?? "")\n歌手：\(norm["artist"] ?? "")\n专辑：\(norm["album"] ?? "")\n来源：酷狗音乐",
                                          preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "好", style: .default))
                self.present(a, animated: true)
            },
        ])
        let menu = UIMenu(children: [quick, main])
        if #available(iOS 16.0, *) { menu.preferredElementSize = .medium }
        return menu
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        V1LiquidMenu.flush()
    }

    private func padded(_ v: UIView) -> UIView {
        let box = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            v.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -20),
            v.topAnchor.constraint(equalTo: box.topAnchor),
            v.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        return box
    }

    static func cnDate(_ d: String) -> String {
        let parts = d.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let day = Int(parts[2]) else { return d }
        return "\(y)年\(m)月\(day)日"
    }

    /// 标题 + 内容贴在一起（不让外层 26pt 间距把行推到 AM 那么远）
    private func sectionBox(_ head: UIView, _ content: UIView) -> UIView {
        let box = UIStackView(arrangedSubviews: [head, content])
        box.axis = .vertical
        box.spacing = 0
        return box
    }

    private func sectionHeader(_ title: String, chevron: Bool,
                               onTap: ((UIView) -> Void)? = nil) -> UIView {
        let control = UIControl()
        let l = UILabel()
        l.text = title
        l.font = .systemFont(ofSize: 22, weight: .bold)
        l.textColor = .white
        l.translatesAutoresizingMaskIntoConstraints = false
        control.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: control.leadingAnchor, constant: 20),
            l.centerYAnchor.constraint(equalTo: control.centerYAnchor),
            control.heightAnchor.constraint(equalToConstant: 40),
        ])
        if chevron {
            let ch = UIImageView(image: UIImage(systemName: "chevron.right",
                                                withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)))
            ch.tintColor = UIColor.white.withAlphaComponent(0.55)
            ch.translatesAutoresizingMaskIntoConstraints = false
            control.addSubview(ch)
            NSLayoutConstraint.activate([
                ch.leadingAnchor.constraint(equalTo: l.trailingAnchor, constant: 6),
                ch.centerYAnchor.constraint(equalTo: l.centerYAnchor),
            ])
        }
        if let onTap {
            control.addAction(UIAction { [weak control] _ in
                guard let control else { return }
                onTap(control)
            }, for: .touchUpInside)
        }
        return control
    }

    /// 3 列 × 5 首的横滑区
    private func songColumns() -> UIView {
        let row = UIScrollView()
        row.showsHorizontalScrollIndicator = false
        row.translatesAutoresizingMaskIntoConstraints = false
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 18
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)

        let colW = view.bounds.width - 64
        for c in 0..<3 {
            let col = UIStackView()
            col.axis = .vertical
            col.spacing = 2
            col.translatesAutoresizingMaskIntoConstraints = false
            col.widthAnchor.constraint(equalToConstant: colW).isActive = true
            for r in 0..<5 {
                let idx = c * 5 + r
                guard idx < songs.count else { break }
                col.addArrangedSubview(songRow(songs[idx], index: idx))
            }
            inner.addArrangedSubview(col)
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 5 * 58),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        return row
    }

    private func songRow(_ s: [String: Any], index: Int) -> UIView {
        let control = UIControl()
        let cover = UIImageView()
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 6
        cover.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        cover.image = V1Placeholder.cover
        cover.translatesAutoresizingMaskIntoConstraints = false
        var coverURL = (s["cover"] as? String) ?? (s["img"] as? String) ?? ""
        if coverURL.isEmpty {
            let aid = (s["albumId"] as? String) ?? ""
            if !aid.isEmpty && aid != "0" {
                coverURL = "https://imge.kugou.com/stdmusic/240/\(aid).jpg"
            }
        }
        cache.load(coverURL, into: cover)

        let t = UILabel()
        t.text = (s["title"] as? String) ?? (s["name"] as? String) ?? ""
        t.font = .systemFont(ofSize: 15)
        t.textColor = .white
        t.lineBreakMode = .byTruncatingTail
        let a = UILabel()
        let singer = (s["artist"] as? String) ?? (s["singername"] as? String)
            ?? (s["singer"] as? String) ?? ""
        let alb = (s["albumName"] as? String) ?? (s["album"] as? String) ?? ""
        a.text = singer.isEmpty || singer == artistName
            ? (alb.isEmpty ? "单曲" : alb) : "\(singer) · \(alb)"
        a.font = .systemFont(ofSize: 12)
        a.textColor = UIColor.white.withAlphaComponent(0.6)
        a.lineBreakMode = .byTruncatingTail
        let texts = UIStackView(arrangedSubviews: [t, a])
        texts.axis = .vertical
        texts.spacing = 1
        texts.translatesAutoresizingMaskIntoConstraints = false

        control.addSubview(cover)
        control.addSubview(texts)
        NSLayoutConstraint.activate([
            control.heightAnchor.constraint(equalToConstant: 58),
            cover.leadingAnchor.constraint(equalTo: control.leadingAnchor),
            cover.centerYAnchor.constraint(equalTo: control.centerYAnchor),
            cover.widthAnchor.constraint(equalToConstant: 44),
            cover.heightAnchor.constraint(equalToConstant: 44),
            texts.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 10),
            texts.trailingAnchor.constraint(equalTo: control.trailingAnchor, constant: -10),
            texts.centerYAnchor.constraint(equalTo: control.centerYAnchor),
        ])
        control.addAction(UIAction { [weak self] _ in self?.play(self?.songs ?? [], index: index) },
                          for: .touchUpInside)
        return control
    }

    /// 专辑卡横排（一行 10 个）
    private func cardRow(_ list: [[String: Any]]) -> UIView {
        let row = UIScrollView()
        row.showsHorizontalScrollIndicator = false
        row.translatesAutoresizingMaskIntoConstraints = false
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 12
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        for a in list {
            let card = UIControl()
            let cover = UIImageView()
            cover.contentMode = .scaleAspectFill
            cover.clipsToBounds = true
            cover.layer.cornerRadius = 10
            cover.backgroundColor = UIColor.white.withAlphaComponent(0.12)
            cover.image = V1Placeholder.cover
            cover.translatesAutoresizingMaskIntoConstraints = false
            cache.load((a["pic"] as? String) ?? "", into: cover)
            let t = UILabel()
            t.text = (a["name"] as? String) ?? ""
            t.font = .systemFont(ofSize: 13, weight: .medium)
            t.textColor = .white
            t.lineBreakMode = .byTruncatingTail
            let d = UILabel()
            d.text = (a["date"] as? String) ?? ""
            d.font = .systemFont(ofSize: 11)
            d.textColor = UIColor.white.withAlphaComponent(0.55)
            t.translatesAutoresizingMaskIntoConstraints = false
            d.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(cover)
            card.addSubview(t)
            card.addSubview(d)
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(equalToConstant: 132),
                cover.topAnchor.constraint(equalTo: card.topAnchor),
                cover.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                cover.widthAnchor.constraint(equalToConstant: 132),
                cover.heightAnchor.constraint(equalToConstant: 132),
                t.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 6),
                t.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                t.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                d.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 1),
                d.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                d.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            ])
            card.addAction(UIAction { [weak self, weak cover] _ in
                guard let self else { return }
                let vc = V1AlbumController(albumId: (a["id"] as? String) ?? "",
                                           name: (a["name"] as? String) ?? "",
                                           artist: (a["artist"] as? String) ?? "")
                V1NativeZoom.push(vc, on: self.navigationController, source: { [weak cover] in cover })
            }, for: .touchUpInside)
            inner.addArrangedSubview(card)
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 184),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        return row
    }

    private func play(_ songs: [[String: Any]], index: Int) {
        guard !songs.isEmpty else { return }
        let i = max(0, min(songs.count - 1, index))
        let norm = songs.map(V1SongNorm.norm)
        V1PendingSong.shared.song = norm[i]
        V1PendingSong.shared.queue = norm
        // 要求：不打开播放页，留在歌手页；只让迷你条起播
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }
}

/// 完整「歌曲排行」列表（点歌手页的标题/箭头进）
final class V1ArtistSongsController: UIViewController {
    private var songs: [[String: Any]]
    private let pageTitle: String
    private let tint: UIColor
    private let artistName: String
    private let table = UITableView(frame: .zero, style: .plain)
    private let backBtn = V1GlassBackButton()
    private let cache = V1ImageCache.shared

    init(songs: [[String: Any]], title: String, tint: UIColor, artistName: String) {
        self.songs = songs
        self.pageTitle = title
        self.tint = tint
        self.artistName = artistName
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground          // 排行页不用歌手主色，AM 是纯黑
        navigationController?.setNavigationBarHidden(true, animated: false)
        table.dataSource = self
        table.delegate = self
        table.separatorStyle = .singleLine
        table.separatorColor = UIColor.white.withAlphaComponent(0.12)
        table.separatorInset = UIEdgeInsets(top: 0, left: 88, bottom: 0, right: 20)
        table.rowHeight = 86
        table.backgroundColor = .clear
        table.contentInsetAdjustmentBehavior = .automatic
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        backBtn.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(backBtn)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            backBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            backBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            backBtn.widthAnchor.constraint(equalToConstant: 40),
            backBtn.heightAnchor.constraint(equalToConstant: 40),
        ])
        table.contentInset.bottom = 140
        let head = UILabel()
        head.text = pageTitle
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .white
        head.textAlignment = .center
        head.frame = CGRect(x: 64, y: 8, width: view.bounds.width - 128, height: 40)
        let box = UIView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 56))
        box.addSubview(head)
        table.tableHeaderView = box
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }
}

extension V1ArtistSongsController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { songs.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = V1SearchRowCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        cell.contentView.backgroundColor = .clear
        let s = songs[indexPath.row]
        cell.titleLabel.text = (s["title"] as? String) ?? (s["name"] as? String) ?? ""
        cell.titleLabel.textColor = .white
        cell.detailLabel.text = (s["albumName"] as? String) ?? ""
        cell.detailLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        cell.cover.image = V1Placeholder.cover
        var coverURL = (s["cover"] as? String) ?? (s["img"] as? String) ?? ""
        if coverURL.isEmpty {
            let aid = (s["albumId"] as? String) ?? ""
            if !aid.isEmpty && aid != "0" { coverURL = "https://imge.kugou.com/stdmusic/240/\(aid).jpg" }
        }
        cache.load(coverURL, into: cell.cover)

        let more = UIButton(type: .system)
        more.setImage(UIImage(systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        more.tintColor = UIColor.white.withAlphaComponent(0.6)
        more.translatesAutoresizingMaskIntoConstraints = false
        more.menu = musicMenu(index: indexPath.row)
        more.showsMenuAsPrimaryAction = true
        cell.contentView.addSubview(more)
        NSLayoutConstraint.activate([
            more.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -12),
            more.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
            more.widthAnchor.constraint(equalToConstant: 36),
            more.heightAnchor.constraint(equalToConstant: 36),
        ])
        return cell
    }

    private func presentLiquidMenu(anchor: UIView, index: Int) {
        guard index < songs.count else { return }
        let norm = V1SongNorm.norm(songs[index])
        let quick: [V1LiquidMenu.Item] = [
            .init(icon: "arrow.down.circle", title: "下载", destructive: false) { [weak self] in
                self?.download(norm)
            },
            .init(icon: "text.insert", title: "插播", destructive: false) { [weak self] in
                guard let self else { return }
                V1Nav.rootTab(from: self)?.insertNext(song: norm)
            },
            .init(icon: "text.badge.plus", title: "添加到播放列表", destructive: false) { [weak self] in
                self?.addToPlaylist(norm)
            },
        ]
        let rows: [V1LiquidMenu.Item] = [
            .init(icon: "pin", title: "置顶歌曲", destructive: false) { [weak self] in
                guard let self, index < self.songs.count else { return }
                let song = self.songs.remove(at: index)
                self.songs.insert(song, at: 0)
                self.table.reloadData()
                V1Toast.show("已置顶")
            },
            .init(icon: "info.circle", title: "查看制作人员", destructive: false) { [weak self] in
                self?.showCredits(norm)
            },
        ]
        var danger: [V1LiquidMenu.Item] = []
        if let path = norm["path"] as? String, !path.isEmpty {
            danger.append(.init(icon: "trash", title: "从资料库删除", destructive: true) { [weak self] in
                self?.removeFromLibrary(norm)
            })
        }
        V1LiquidMenu.present(host: view, anchor: anchor, quick: quick, rows: rows, danger: danger)
    }

    private func musicMenu(index: Int) -> UIMenu {
        guard index < songs.count else { return UIMenu() }
        let norm = V1SongNorm.norm(songs[index])
        func act(_ t: String, _ i: String, _ destructive: Bool = false, _ h: @escaping () -> Void) -> UIAction {
            UIAction(title: t, image: UIImage(systemName: i),
                     attributes: destructive ? .destructive : []) { _ in h() }
        }
        let quick = UIMenu(title: "", options: .displayInline, children: [
            act("下载", "arrow.down.circle") { [weak self] in self?.download(norm) },
            act("插播", "text.insert") { [weak self] in
                guard let self else { return }
                V1Nav.rootTab(from: self)?.insertNext(song: norm)
            },
            act("添加到播放列表", "text.badge.plus") { [weak self] in self?.addToPlaylist(norm) },
            act("添加到我喜欢", "heart") {
                _ = LibraryStore.shared.toggleFavorite(["song": norm])
                V1Toast.show("已添加到我喜欢")
            },
        ])
        var mainItems: [UIMenuElement] = [
            act("置顶歌曲", "pin") { [weak self] in
                guard let self, index < self.songs.count else { return }
                let song = self.songs.remove(at: index)
                self.songs.insert(song, at: 0)
                self.table.reloadData()
                V1Toast.show("已置顶")
            },
            act("查看制作人员", "info.circle") { [weak self] in self?.showCredits(norm) },
        ]
        if let path = norm["path"] as? String, !path.isEmpty {
            mainItems.append(act("从资料库删除", "trash", true) { [weak self] in
                self?.removeFromLibrary(norm)
            })
        }
        let main = UIMenu(title: "", options: .displayInline, children: mainItems)
        let menu = UIMenu(children: [quick, main])
        if #available(iOS 16.0, *) { menu.preferredElementSize = .medium }
        return menu
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        V1LiquidMenu.flush()
    }

    private func presentSongMenu(anchor: UIView, index: Int) {
        guard index < songs.count else { return }
        let s = songs[index]
        let norm = V1SongNorm.norm(s)
        var items: [V1SongMenu.Item] = []
        items.append(.init(icon: "arrow.down.circle", title: "下载", destructive: false) { [weak self] in
            self?.download(norm)
        })
        items.append(.init(icon: "pin", title: "置顶歌曲", destructive: false) { [weak self] in
            guard let self else { return }
            let song = self.songs.remove(at: index)
            self.songs.insert(song, at: 0)
            self.table.reloadData()
            V1Toast.show("已置顶")
        })
        items.append(.init(icon: "text.insert", title: "插播", destructive: false) { [weak self] in
            guard let self else { return }
            V1Nav.rootTab(from: self)?.insertNext(song: norm)
        })
        items.append(.init(icon: "info.circle", title: "查看制作人员", destructive: false) { [weak self] in
            self?.showCredits(norm)
        })
        items.append(.init(icon: "text.badge.plus", title: "添加到播放列表", destructive: false) { [weak self] in
            self?.addToPlaylist(norm)
        })
        if !norm.isEmpty {
            items.append(.init(icon: "trash", title: "从资料库删除", destructive: true) { [weak self] in
                self?.removeFromLibrary(norm)
            })
        }
        V1SongMenu.show(anchor: anchor, items: items)
    }

    private func download(_ song: [String: Any]) {
        let r = DownloadQueue.shared.add([["provider": song["provider"] ?? "kg",
                                           "quality": v1QualityPref(), "song": song]])
        let added = (r["added"] as? Int) ?? 0
        V1Toast.show(added > 0 ? "已加入下载队列" : "已在下载队列里")
    }

    private func addToPlaylist(_ song: [String: Any]) {
        present(V1PlaylistPickerController(song: song), animated: true)
    }

    private func showCredits(_ song: [String: Any]) {
        let title = (song["title"] as? String) ?? ""
        let artist = (song["artist"] as? String) ?? ""
        let album = (song["album"] as? String) ?? ""
        let a = UIAlertController(title: "制作人员", message: "歌曲：\(title)\n歌手：\(artist)\n专辑：\(album)\n来源：酷狗音乐", preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "好", style: .default))
        present(a, animated: true)
    }

    private func removeFromLibrary(_ song: [String: Any]) {
        let path = (song["path"] as? String) ?? ""
        guard !path.isEmpty else {
            V1Toast.show("这首歌不在资料库（在线曲目）")
            return
        }
        // R4：删除前必须确认
        let a = UIAlertController(title: nil,
                                  message: "确定要从资料库移除这首歌曲吗？下载的文件不会被删除。",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "从资料库删除", style: .destructive) { _ in
            LibraryStore.shared.removeTrack(path: path)
            V1Toast.show("已从资料库移除（文件未删除）")
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        // 等菜单收起动效走完再弹，避免和菜单形变抢动画
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            self?.present(a, animated: true)
        }
    }

    private func play(_ songs: [[String: Any]], index: Int) {
        guard !songs.isEmpty else { return }
        let i = max(0, min(songs.count - 1, index))
        let norm = songs.map(V1SongNorm.norm)
        V1PendingSong.shared.song = norm[i]
        V1PendingSong.shared.queue = norm
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let songs = self.songs.map(V1SongNorm.norm)
        let index = indexPath.row
        V1PendingSong.shared.song = songs[index]
        V1PendingSong.shared.queue = songs
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }
}

/// 主色提取（2026-12-20）：改用 FrontAM 的加权主色（CIKMeans 8 簇取权重最大），
/// 主色缓存独立于图片缓存；能从缓存文件名反解哈希时直接查表，不再重算。
final class V1ColorExtractor {
    /// 歌手页/详情页的压暗底色（异步）
    static func color(for url: URL, completion: @escaping (UIColor?) -> Void) {
        let raw = url.absoluteString
        let key = V1ArtworkPalette.cacheKey(forRaw: raw)
        if let cached = V1ArtworkPalette.shared.cachedDark(for: key) { completion(cached); return }
        V1ArtworkLoader.shared.loadImage(for: raw, pixels: 256) { image in
            guard let image, let color = V1ArtworkPalette.darkColor(from: image) else { completion(nil); return }
            V1ArtworkPalette.shared.store(dark: color, for: key)
            completion(color)
        }
    }

    /// 展开页规范（2026-12-09）：纯主色铺满全屏用的颜色 —— 比 `color(for:)` 亮一档、更去饱和
    static func pageTint(for url: URL, completion: @escaping (UIColor?) -> Void) {
        let raw = url.absoluteString
        let key = V1ArtworkPalette.cacheKey(forRaw: raw)
        if let cached = V1ArtworkPalette.shared.cachedTint(for: key) { completion(cached); return }
        V1ArtworkLoader.shared.loadImage(for: raw, pixels: 256) { image in
            guard let image, let color = V1ArtworkPalette.pageTint(from: image) else { completion(nil); return }
            V1ArtworkPalette.shared.store(tint: color, for: key)
            completion(color)
        }
    }

    /// 直接从已经加载好的封面图算页面主色；`cacheKey` 传封面串可复用主色缓存
    static func pageTint(image: UIImage, cacheKey: String? = nil) -> UIColor? {
        if let cacheKey {
            let key = V1ArtworkPalette.cacheKey(forRaw: cacheKey)
            if let cached = V1ArtworkPalette.shared.cachedTint(for: key) { return cached }
            guard let color = V1ArtworkPalette.pageTint(from: image) else { return nil }
            V1ArtworkPalette.shared.store(tint: color, for: key)
            return color
        }
        return V1ArtworkPalette.pageTint(from: image)
    }
}

/// AM 歌手页头图：整屏大图 + 底部渐变到主色 + 标题 + i/播放/星
final class V1ArtistHero: UIView {
    var onPlay: (() -> Void)?
    var onInfo: (() -> Void)?
    var onStar: (() -> Void)?
    var gradientColor: UIColor = UIColor(white: 0.12, alpha: 1) { didSet { setNeedsLayout() } }

    private let image = UIImageView()
    private let gradient = CAGradientLayer()
    private let titleLabel = UILabel()
    private let infoBtn = UIButton(type: .system)
    private let playBtn = UIButton(type: .system)
    private let starBtn = UIButton(type: .system)
    private let playIcon = UIImageView()

    var isStarred = false { didSet { updateStar() } }

    /// 系统 zoom：艺人页返回时缩回到头图区域（返回矩形 + 作为裁剪链起点的视图）
    func zoomTarget(in root: UIView) -> (rect: CGRect, view: UIView)? {
        guard window != nil else { return nil }
        return (convert(bounds, to: root), self)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .clear
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        addSubview(image)
        layer.addSublayer(gradient)

        titleLabel.font = .systemFont(ofSize: 38, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        addSubview(titleLabel)

        infoBtn.tintColor = .white
        infoBtn.setImage(UIImage(systemName: "info",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        infoBtn.backgroundColor = UIColor.white.withAlphaComponent(0.22)
        infoBtn.addTarget(self, action: #selector(tapInfo), for: .touchUpInside)

        playBtn.backgroundColor = .white
        playBtn.addTarget(self, action: #selector(tapPlay), for: .touchUpInside)
        playIcon.image = UIImage(systemName: "play.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .semibold))
        playIcon.tintColor = .black
        playIcon.translatesAutoresizingMaskIntoConstraints = false
        playBtn.addSubview(playIcon)
        NSLayoutConstraint.activate([
            playIcon.centerXAnchor.constraint(equalTo: playBtn.centerXAnchor, constant: 2),
            playIcon.centerYAnchor.constraint(equalTo: playBtn.centerYAnchor),
        ])

        starBtn.tintColor = .white
        starBtn.backgroundColor = UIColor.white.withAlphaComponent(0.22)
        starBtn.addTarget(self, action: #selector(tapStar), for: .touchUpInside)

        addSubview(infoBtn)
        addSubview(playBtn)
        addSubview(starBtn)
        updateStar()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        image.frame = bounds
        gradient.frame = bounds
        gradient.colors = [UIColor.clear.cgColor,
                           gradientColor.withAlphaComponent(0.72).cgColor,
                           gradientColor.cgColor]
        gradient.locations = [0.60, 0.86, 1.0]
        let W = bounds.width
        // AM：标题在按钮上方约 8pt；按钮行中心距底 51pt
        titleLabel.frame = CGRect(x: 24, y: bounds.height - 164, width: W - 48, height: 96)
        let playD: CGFloat = 72
        let cy = bounds.height - 47
        playBtn.frame = CGRect(x: (W - playD) / 2, y: cy - playD / 2, width: playD, height: playD)
        playBtn.layer.cornerRadius = playD / 2
        let side: CGFloat = 40
        infoBtn.frame = CGRect(x: playBtn.frame.minX - 24 - side, y: cy - side / 2, width: side, height: side)
        infoBtn.layer.cornerRadius = side / 2
        starBtn.frame = CGRect(x: playBtn.frame.maxX + 24, y: cy - side / 2, width: side, height: side)
        starBtn.layer.cornerRadius = side / 2
    }

    func configure(imageURL: String, title: String) {
        titleLabel.text = title
        image.image = V1Placeholder.cover
        V1ImageCache.shared.load(imageURL, into: image)
        setNeedsLayout()
    }

    func fadeForScroll(_ y: CGFloat) {
        let p = min(1, max(0, y / 240))
        titleLabel.alpha = 1
        infoBtn.alpha = 1 - p * 0.9
        starBtn.alpha = 1 - p * 0.9
        image.alpha = 1 - p * 0.55
    }

    private func updateStar() {
        let name = isStarred ? "star.fill" : "star"
        starBtn.setImage(UIImage(systemName: name,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        starBtn.tintColor = isStarred ? .systemYellow : .white
    }

    @objc private func tapPlay() { onPlay?() }
    @objc private func tapInfo() { onInfo?() }
    @objc private func tapStar() { onStar?() }
}

/// 轻量提示（底部浮出一条，1.4s 消失）
enum V1Toast {
    /// 2026-12-08 主人要求：任何操作都不要在屏幕上弹一行小字（太丑）。
    /// 保留 API 供现有调用点使用，但不再显示任何东西。
    static func show(_ msg: String) { return }

    static func showLegacy(_ msg: String) {
        guard let win = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first?.windows.first else { return }
        let l = UILabel()
        l.text = msg
        l.font = .systemFont(ofSize: 13)
        l.textColor = .white
        l.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        l.layer.cornerRadius = 14
        l.clipsToBounds = true
        l.textAlignment = .center
        l.numberOfLines = 0
        l.alpha = 0
        l.translatesAutoresizingMaskIntoConstraints = false
        win.addSubview(l)
        NSLayoutConstraint.activate([
            l.centerXAnchor.constraint(equalTo: win.centerXAnchor),
            l.bottomAnchor.constraint(equalTo: win.safeAreaLayoutGuide.bottomAnchor, constant: -120),
            l.widthAnchor.constraint(lessThanOrEqualToConstant: win.bounds.width - 80),
            l.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        UIView.animate(withDuration: 0.18) { l.alpha = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            UIView.animate(withDuration: 0.25, animations: { l.alpha = 0 }) { _ in l.removeFromSuperview() }
        }
    }
}

/// 玻璃圆图标按钮（分享 / 更多）
final class V1GlassIconButton: UIButton {
    init(symbol: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        var cfg = UIButton.Configuration.plain()
        cfg.cornerStyle = .capsule
        cfg.baseForegroundColor = .white
        cfg.image = UIImage(systemName: symbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        cfg.background.backgroundColor = .clear
        configuration = cfg
        let glassView = UIVisualEffectView()
        if #available(iOS 26.0, *) {
            let ge = UIGlassEffect(style: .regular)                // 官方液态玻璃
            ge.isInteractive = true                                // 官方按压缩放动效
            glassView.effect = ge
        } else {
            glassView.effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        glassView.isUserInteractionEnabled = false
        glassView.layer.cornerRadius = 20
        glassView.layer.cornerCurve = .continuous
        glassView.clipsToBounds = true
        glassView.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(glassView, at: 0)
        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// 悬浮玻璃返回键
final class V1GlassBackButton: UIButton {
    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        var cfg = UIButton.Configuration.plain()
        cfg.cornerStyle = .capsule
        cfg.baseForegroundColor = .label
        cfg.image = UIImage(systemName: "chevron.left",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        cfg.background.backgroundColor = .clear
        configuration = cfg
        let glassView = UIVisualEffectView()
        if #available(iOS 26.0, *) {
            let ge = UIGlassEffect(style: .regular)
            ge.isInteractive = true
            glassView.effect = ge
        } else {
            glassView.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        }
        glassView.isUserInteractionEnabled = false
        glassView.layer.cornerRadius = 20
        glassView.layer.cornerCurve = .continuous
        glassView.clipsToBounds = true
        glassView.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(glassView, at: 0)
        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

final class V1GlassEllipsisButton: UIButton {
    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        var cfg = UIButton.Configuration.plain()
        cfg.cornerStyle = .capsule
        cfg.baseForegroundColor = .label
        cfg.image = UIImage(systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold))
        cfg.background.backgroundColor = .clear
        configuration = cfg
        let glassView = UIVisualEffectView()
        if #available(iOS 26.0, *) {
            let ge = UIGlassEffect(style: .regular)
            ge.isInteractive = true
            glassView.effect = ge
        } else {
            glassView.effect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        glassView.isUserInteractionEnabled = false
        glassView.layer.cornerRadius = 20
        glassView.layer.cornerCurve = .continuous
        glassView.clipsToBounds = true
        glassView.translatesAutoresizingMaskIntoConstraints = false
        insertSubview(glassView, at: 0)
        NSLayoutConstraint.activate([
            glassView.leadingAnchor.constraint(equalTo: leadingAnchor),
            glassView.trailingAnchor.constraint(equalTo: trailingAnchor),
            glassView.topAnchor.constraint(equalTo: topAnchor),
            glassView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// 专辑页头图：模糊封面底 + 方图 + 标题 + 副标题 + 播放全部
final class V1HeroHeader: UIView {
    var onPlayAll: (() -> Void)?
    var showPlayAll = false

    private let bg = UIImageView()
    private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
    private let dim = UIView()
    private let image = UIImageView()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let detailLabel = UILabel()
    private let playAll = UIButton(type: .system)
    private let stack = UIStackView()
    private var imageWidth: NSLayoutConstraint!
    private var imageHeight: NSLayoutConstraint!
    private var headerHeight: CGFloat = 380

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = UIColor(white: 0.10, alpha: 1)
        bg.contentMode = .scaleAspectFill
        bg.clipsToBounds = true
        bg.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bg)
        blur.translatesAutoresizingMaskIntoConstraints = false
        addSubview(blur)
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.30)
        dim.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dim)

        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        image.layer.cornerRadius = 10
        image.layer.cornerCurve = .continuous
        image.layer.borderWidth = 0.5
        image.layer.borderColor = UIColor.white.withAlphaComponent(0.25).cgColor
        image.translatesAutoresizingMaskIntoConstraints = false
        image.isHidden = true

        titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        subLabel.font = .systemFont(ofSize: 14)
        subLabel.textColor = UIColor.white.withAlphaComponent(0.85)
        subLabel.textAlignment = .center
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = UIColor.white.withAlphaComponent(0.65)
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 2

        var cfg = UIButton.Configuration.gray()
        cfg.cornerStyle = .capsule
        cfg.baseForegroundColor = .white
        cfg.background.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 18, bottom: 8, trailing: 18)
        playAll.configuration = cfg
        playAll.setTitle("播放全部", for: .normal)
        playAll.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        playAll.addTarget(self, action: #selector(tapPlayAll), for: .touchUpInside)
        playAll.isHidden = true

        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(image)
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(subLabel)
        stack.addArrangedSubview(detailLabel)
        stack.addArrangedSubview(playAll)
        addSubview(stack)

        imageWidth = image.widthAnchor.constraint(equalToConstant: 160)
        imageHeight = image.heightAnchor.constraint(equalToConstant: 160)
        NSLayoutConstraint.activate([
            bg.leadingAnchor.constraint(equalTo: leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: trailingAnchor),
            bg.topAnchor.constraint(equalTo: topAnchor),
            bg.bottomAnchor.constraint(equalTo: bottomAnchor),
            blur.leadingAnchor.constraint(equalTo: leadingAnchor),
            blur.trailingAnchor.constraint(equalTo: trailingAnchor),
            blur.topAnchor.constraint(equalTo: topAnchor),
            blur.bottomAnchor.constraint(equalTo: bottomAnchor),
            dim.leadingAnchor.constraint(equalTo: leadingAnchor),
            dim.trailingAnchor.constraint(equalTo: trailingAnchor),
            dim.topAnchor.constraint(equalTo: topAnchor),
            dim.bottomAnchor.constraint(equalTo: bottomAnchor),
            imageWidth, imageHeight,
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            subLabel.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            subLabel.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            detailLabel.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            playAll.heightAnchor.constraint(equalToConstant: 38),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapPlayAll() { onPlayAll?() }

    /// 系统 zoom：专辑页返回时缩回到封面方图（没图就退回整页）
    func zoomTarget(in root: UIView) -> (rect: CGRect, view: UIView)? {
        guard window != nil, !image.isHidden, image.bounds.width > 1 else { return nil }
        return (image.convert(image.bounds, to: root), image)
    }

    func configure(backgroundURL: String, roundImageURL: String, title: String,
                   subtitle: String, detail: String, height: CGFloat) {
        headerHeight = height
        imageWidth.constant = 160
        imageHeight.constant = 160
        titleLabel.text = title
        subLabel.text = subtitle
        detailLabel.text = detail
        detailLabel.isHidden = detail.isEmpty
        playAll.isHidden = !showPlayAll
        image.isHidden = roundImageURL.isEmpty
        if !roundImageURL.isEmpty { V1ImageCache.shared.load(roundImageURL, into: image) }
        if !backgroundURL.isEmpty { V1ImageCache.shared.load(backgroundURL, into: bg) }
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: headerHeight) }
    override func sizeThatFits(_ size: CGSize) -> CGSize { CGSize(width: size.width, height: headerHeight) }
}

/// 专辑 / 单曲与 EP 的完整列表页（模仿「歌曲排行」页的样式）
final class V1ArtistCollectionController: UIViewController {
    private let albums: [[String: Any]]
    private let pageTitle: String
    private let tint: UIColor
    private let artistName: String
    private let table = UITableView(frame: .zero, style: .plain)
    private let backBtn = V1GlassBackButton()
    private let cache = V1ImageCache.shared

    init(albums: [[String: Any]], title: String, tint: UIColor, artistName: String) {
        self.albums = albums
        self.pageTitle = title
        self.tint = tint
        self.artistName = artistName
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        table.dataSource = self
        table.delegate = self
        table.separatorStyle = .singleLine
        table.separatorColor = UIColor.white.withAlphaComponent(0.12)
        table.separatorInset = UIEdgeInsets(top: 0, left: 88, bottom: 0, right: 20)
        table.rowHeight = 86
        table.backgroundColor = .clear
        table.contentInsetAdjustmentBehavior = .automatic
        table.contentInset.bottom = 140
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        backBtn.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(backBtn)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            backBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            backBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            backBtn.widthAnchor.constraint(equalToConstant: 40),
            backBtn.heightAnchor.constraint(equalToConstant: 40),
        ])
        let head = UILabel()
        head.text = pageTitle
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .white
        head.textAlignment = .center
        head.frame = CGRect(x: 64, y: 8, width: view.bounds.width - 128, height: 40)
        let box = UIView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 56))
        box.addSubview(head)
        table.tableHeaderView = box
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }
}

extension V1ArtistCollectionController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { albums.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = V1SearchRowCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        cell.contentView.backgroundColor = .clear
        let a = albums[indexPath.row]
        cell.titleLabel.text = (a["name"] as? String) ?? ""
        cell.titleLabel.textColor = .white
        var sub = (a["date"] as? String) ?? ""
        if let n = a["songCount"] as? Int, n > 0 { sub += (sub.isEmpty ? "" : " · ") + "\(n) 首" }
        cell.detailLabel.text = sub
        cell.detailLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        cell.cover.image = V1Placeholder.cover
        cache.load((a["pic"] as? String) ?? "", into: cell.cover)
        return cell
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let a = albums[indexPath.row]
        let vc = V1AlbumController(albumId: (a["id"] as? String) ?? "",
                                   name: (a["name"] as? String) ?? "",
                                   artist: (a["artist"] as? String) ?? "")
        V1NativeZoom.push(vc, on: navigationController, source: nil)
    }
}

final class V1AlbumController: UIViewController, V1ZoomAlignmentTarget {
    private let albumId: String
    private let albumName: String
    private let artistName: String
    private let table = UITableView(frame: .zero, style: .plain)
    private let header = V1HeroHeader()
    private let cache = V1ImageCache.shared

    func v1ZoomAlignmentRect(in root: UIView) -> CGRect? {
        guard let t = header.zoomTarget(in: root) else { return nil }
        return V1ZoomAlignment.visibleRect(t.rect, from: t.view, in: root)
    }

    private var info: [String: Any] = [:]
    private var songs: [[String: Any]] = []

    init(albumId: String, name: String, artist: String) {
        self.albumId = albumId
        self.albumName = name
        self.artistName = artist
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        table.dataSource = self
        table.delegate = self
        table.separatorStyle = .none
        table.rowHeight = 58
        table.backgroundColor = .systemBackground
        table.contentInsetAdjustmentBehavior = .never
        table.contentInset.bottom = 140
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.topAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        let back = V1GlassBackButton()
        back.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(back)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.widthAnchor.constraint(equalToConstant: 40),
            back.heightAnchor.constraint(equalToConstant: 40),
        ])
        // 头图先挂上（数据没回来前是 380 高空位）：系统 zoom 展开/缩回时有对齐目标
        header.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 380)
        table.tableHeaderView = header
        loadData()
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }

    private func loadData() {
        guard !albumId.isEmpty else { return }
        Task { [weak self] in
            let d = await KugouService.shared.albumFull(id: self?.albumId ?? "")
            await MainActor.run {
                guard let self else { return }
                self.info = d
                self.songs = (d["songs"] as? [[String: Any]]) ?? []
                self.applyHeader()
                self.table.reloadData()
            }
        }
    }

    private func applyHeader() {
        let pic = (info["pic"] as? String) ?? ""
        let date = (info["date"] as? String) ?? ""
        let sub = [date, "\(songs.count) 首"].filter { !$0.isEmpty }.joined(separator: " · ")
        header.showPlayAll = true        // 必须在 configure 之前：它决定头像尺寸（方图 160 / 圆图 96）
        header.configure(backgroundURL: pic,
                         roundImageURL: pic,
                         title: (info["name"] as? String) ?? albumName,
                         subtitle: (info["artist"] as? String) ?? artistName,
                         detail: sub,
                         height: 380)
        header.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 380)
        header.onPlayAll = { [weak self] in
            guard let self, !self.songs.isEmpty else { return }
            self.play(self.songs, index: 0)
        }
        table.tableHeaderView = header
    }

    private func play(_ songs: [[String: Any]], index: Int) {
        guard !songs.isEmpty else { return }
        let i = max(0, min(songs.count - 1, index))
        let norm = songs.map(V1SongNorm.norm)
        V1PendingSong.shared.song = norm[i]
        V1PendingSong.shared.queue = norm
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }
}

extension V1AlbumController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { songs.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = V1TrackNumCell(style: .default, reuseIdentifier: nil)
        let s = songs[indexPath.row]
        cell.configure(index: indexPath.row + 1,
                       title: (s["title"] as? String) ?? (s["name"] as? String) ?? "",
                       artist: (s["artist"] as? String) ?? "")
        return cell
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        play(songs, index: indexPath.row)
    }
}

/// AM 风格头部：背景 = 图片模糊 + 暗化，中间圆图/方图 + 标题 + 副标题 + 可选「播放全部」
/// 专辑横排（歌手页里用）
final class V1AlbumGridCell: UITableViewCell {
    private let row = UIScrollView()
    private let inner = UIStackView()
    private var onPick: (([String: Any]) -> Void)?
    private let cache = V1ImageCache.shared

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        row.showsHorizontalScrollIndicator = false
        row.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(row)
        inner.axis = .horizontal
        inner.spacing = 12
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            row.topAnchor.constraint(equalTo: contentView.topAnchor),
            row.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ albums: [[String: Any]], onPick: @escaping ([String: Any]) -> Void) {
        self.onPick = onPick
        inner.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for a in albums.prefix(20) {
            let card = UIControl()
            card.translatesAutoresizingMaskIntoConstraints = false
            let cover = UIImageView()
            cover.contentMode = .scaleAspectFill
            cover.clipsToBounds = true
            cover.layer.cornerRadius = 10
            cover.backgroundColor = UIColor.v1Fill(0.08)
            cover.image = V1Placeholder.cover
            cover.translatesAutoresizingMaskIntoConstraints = false
            cache.load((a["pic"] as? String) ?? "", into: cover)
            let t = UILabel()
            t.text = (a["name"] as? String) ?? ""
            t.font = .systemFont(ofSize: 13, weight: .medium)
            t.lineBreakMode = .byTruncatingTail
            let d = UILabel()
            d.text = (a["date"] as? String) ?? ""
            d.font = .systemFont(ofSize: 11)
            d.textColor = .secondaryLabel
            t.translatesAutoresizingMaskIntoConstraints = false
            d.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(cover)
            card.addSubview(t)
            card.addSubview(d)
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(equalToConstant: 132),
                cover.topAnchor.constraint(equalTo: card.topAnchor),
                cover.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                cover.widthAnchor.constraint(equalToConstant: 132),
                cover.heightAnchor.constraint(equalToConstant: 132),
                t.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 6),
                t.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                t.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                d.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 1),
                d.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                d.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            ])
            card.addAction(UIAction { [weak self] _ in self?.onPick?(a) }, for: .touchUpInside)
            inner.addArrangedSubview(card)
        }
    }
}

/// 专辑曲目行（序号 + 歌名 + 歌手）
final class V1TrackNumCell: UITableViewCell {
    private let num = UILabel()
    private let t = UILabel()
    private let a = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        num.font = .systemFont(ofSize: 12)
        num.textColor = .secondaryLabel
        num.textAlignment = .center
        num.translatesAutoresizingMaskIntoConstraints = false
        t.font = .systemFont(ofSize: 16)
        t.textColor = .label
        t.lineBreakMode = .byTruncatingTail
        a.font = .systemFont(ofSize: 12)
        a.textColor = .secondaryLabel
        a.lineBreakMode = .byTruncatingTail
        let texts = UIStackView(arrangedSubviews: [t, a])
        texts.axis = .vertical
        texts.spacing = 1
        texts.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(num)
        contentView.addSubview(texts)
        NSLayoutConstraint.activate([
            num.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            num.widthAnchor.constraint(equalToConstant: 24),
            num.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            texts.leadingAnchor.constraint(equalTo: num.trailingAnchor, constant: 8),
            texts.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20),
            texts.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(index: Int, title: String, artist: String) {
        num.text = "\(index)"
        t.text = title
        a.text = artist
        a.isHidden = artist.isEmpty
    }
}

/// 小图片缓存（2026-12-20）：改走 V1ArtworkLoader —— 64px 对齐的像素档、按档缓存、同档请求合并、
/// 下采样解码、远程封面落盘（SHA256 命名）；每次加载发令牌，旧请求的结果不会落到已复用的视图上。
final class V1ImageCache {
    static let shared = V1ImageCache()
    private init() {}

    func load(_ urlString: String, into iv: UIImageView, completion: (() -> Void)? = nil) {
        let raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { completion?(); return }
        let pixels = V1ArtworkLoader.pixels(for: iv)
        if let image = V1ArtworkLoader.shared.cachedImage(for: raw, pixels: pixels) {
            iv.image = image
            completion?()
            return
        }
        let token = V1ArtworkBinder.nextToken(for: iv)
        V1ArtworkLoader.shared.loadImage(for: raw, pixels: pixels) { [weak iv] image in
            guard let iv, V1ArtworkBinder.token(for: iv) == token else { return }
            if let image { iv.image = image }
            completion?()
        }
    }
}

enum V1Nav {
    /// R1：左缘右滑返回 + 防误触（起手必须在屏幕左缘、位移 ≥90pt、速度 ≥450pt/s）
    /// 和 `ShelfHeroCard.installEdgeBack` 同一套阈值；页内滚动/滑选不会误退。
    private static var edgeBackKey: UInt8 = 0
    static func installEdgeBack(on vc: UIViewController, handler: @escaping () -> Void) {
        // 系统自带的 pop 手势也认左缘：两个同时开会退两页，这里统一关掉系统那个，只留本项目这套阈值
        vc.navigationController?.interactivePopGestureRecognizer?.isEnabled = false
        let g = UIScreenEdgePanGestureRecognizer(target: EdgeBackProxy.shared, action: #selector(EdgeBackProxy.handle(_:)))
        g.edges = .left
        g.cancelsTouchesInView = false
        vc.view.addGestureRecognizer(g)
        EdgeBackProxy.shared.handlers[ObjectIdentifier(g)] = handler
        objc_setAssociatedObject(vc, &edgeBackKey, g, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// 历史接口，现在**什么都不做**。
    /// 以前是靠系统 `interactivePopGestureRecognizer` 做右滑返回，但 V1ThresholdNav 已经装了
    /// 带阈值的左缘手势；两边同时生效就会「一次滑动退两页」。留着函数名只为兼容旧调用点。
    static func enableEdgeSwipe(_ vc: UIViewController) {}

    /// 从任意内层 VC 往上找根 tab 控制器（弹层里也能拿到，用来开播放页）
    static func rootTab(from vc: UIViewController) -> V1RootController? {
        var cur: UIViewController? = vc
        var guardCount = 0
        while let c = cur, guardCount < 12 {
            if let t = c as? V1RootController { return t }
            cur = c.presentingViewController
            guardCount += 1
        }
        return (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
            .windows.first?.rootViewController as? V1RootController
    }
}

/// 导航层统一协调：先转发页面自己的 delegate（列表行的 V1CardGrowAnimator 不变），
/// 页面不接时才消费一次性来源登记，用 V1MorphTransition（四边几何）。
final class V1NavMorphCoordinator: NSObject, UINavigationControllerDelegate {
    weak var forward: UINavigationControllerDelegate?

    func navigationController(_ nav: UINavigationController,
                              animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController,
                              to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        // iOS 18+：详情页装了系统 zoom 转场（preferredTransition），不再走手写几何
        if #available(iOS 18.0, *) {
            if operation == .push, toVC.preferredTransition != nil { NSLog(" [ZOOM] coordinator bypass push"); return nil }
            if operation == .pop, fromVC.preferredTransition != nil { NSLog(" [ZOOM] coordinator bypass pop"); return nil }
        }
        if let c = forward?.navigationController?(nav, animationControllerFor: operation, from: fromVC, to: toVC) {
            V1PendingMorph.clear()
            return c
        }
        switch operation {
        case .push:
            guard toVC is V1PlaylistDetailController, let src = V1PendingMorph.take(), src.isUsable else { return nil }
            NSLog(" [MORPH] push→四边几何 origin=\(NSCoder.string(for: src.card)) cover=\(NSCoder.string(for: src.cover)) id=\(src.identity)")
            return V1MorphTransition(direction: .presenting, source: src)
        case .pop:
            guard let from = fromVC as? V1PlaylistDetailController,
                  let src = (from as? V1MorphSourceHolder)?.morphSource, src.isUsable else { return nil }
            NSLog(" [MORPH] pop→四边几何 cover=\(NSCoder.string(for: src.cover)) id=\(src.identity)")
            var t = V1MorphTransition.Timing()
            t.duration = 0.30
            return V1MorphTransition(direction: .dismissing, source: src, timing: t)
        default:
            return nil
        }
    }

    func navigationController(_ nav: UINavigationController, willShow vc: UIViewController, animated: Bool) {
        forward?.navigationController?(nav, willShow: vc, animated: animated)
    }
    func navigationController(_ nav: UINavigationController, didShow vc: UIViewController, animated: Bool) {
        forward?.navigationController?(nav, didShow: vc, animated: animated)
        // 栈顶变化后重新判定系统 pop 手势是否可用（zoom 页放开，其它页照旧关掉）
        (nav as? V1ThresholdNav)?.refreshSystemPopGesture()
    }
}

protocol V1MorphSourceHolder: AnyObject {
    var morphSource: V1PendingMorph.Source? { get set }
}

/// 栈内页面可以自己接管「右滑返回」（比如卡片展开页要整层收起而不是 pop）
protocol V1BackSwipeHandling: AnyObject {
    /// animated = false 时表示「页面已经被手势拖出屏幕了，别再播第二次转场」
    func handleBackSwipe(animated: Bool)
}

/// R1 统一实现：导航栈级装一个带阈值的左缘右滑手势，**栈里所有页面自动生效**。
/// 阈值与 `ShelfHeroCard.installEdgeBack` 一致：左缘起手 + 水平位移 ≥90pt + 水平速度 ≥450pt/s。
/// 系统自带 pop 手势一律关掉，避免两个手势同时触发退两页。
class V1ThresholdNav: UINavigationController, UIGestureRecognizerDelegate {
    private let morphCoordinator = V1NavMorphCoordinator()

    override weak var delegate: UINavigationControllerDelegate? {
        get { super.delegate === morphCoordinator ? morphCoordinator.forward : super.delegate }
        set {
            if newValue === morphCoordinator { super.delegate = newValue; return }
            morphCoordinator.forward = newValue
            if super.delegate !== morphCoordinator { super.delegate = morphCoordinator }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        lockSystemPopGesture()
        if super.delegate !== morphCoordinator { super.delegate = morphCoordinator }
    }

    /// 栈顶是否由页面自己的 `V1PullCollapse` 接管返回（没有装 zoom 的普通歌单详情页）
    private var topHandlesPullCollapse: Bool {
        guard let d = topViewController as? V1PlaylistDetailController else { return false }
        return !V1NativeZoom.isZoomPage(d) && !d.zoomManaged
    }
    /// 详情页顶部下拉要留给搜索框展开：zoom 详情页的系统交互式返回是 _UIParallaxTransitionPanGestureRecognizer（下拉就会缩回卡片），
    /// 会抢走下拉；这类页面上 sys pop 也一并关掉（页面在 viewDidAppear 里还会再关一次挂在它 view 上的三个 zoom 手势）。
    private var topIsSearchDetail: Bool {
        topViewController is V1PlaylistDetailController
    }

    /// 普通 push 页面放开系统交互式返回（跟手拖动、可中途推回取消），iOS 18+ 的 zoom 页面照旧交给系统 zoom；
    /// 只有上面这类自己装了跟手收起手势的页面关掉系统 pop，避免同一次左缘滑动被两套手势抢。
    private func lockSystemPopGesture() {
        guard let sys = interactivePopGestureRecognizer else { return }
        sys.isEnabled = viewControllers.count > 1
        sys.delegate = self
        NSLog("[POPGESTURE] top=\(String(describing: topViewController.map { type(of: $0) })) count=\(viewControllers.count) sys=\(sys.isEnabled) pullSelfHandled=\(topHandlesPullCollapse) searchDetail=\(topIsSearchDetail)")
    }

    /// 栈顶变化后重新判定（由 V1NavMorphCoordinator 在 didShow 里调用）
    func refreshSystemPopGesture() { lockSystemPopGesture() }

    override func pushViewController(_ viewController: UIViewController, animated: Bool) {
        super.pushViewController(viewController, animated: animated)
        lockSystemPopGesture()
    }

    override func setViewControllers(_ viewControllers: [UIViewController], animated: Bool) {
        super.setViewControllers(viewControllers, animated: animated)
        lockSystemPopGesture()
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === interactivePopGestureRecognizer {
            // UIKit 在 push/setViewControllers 时会把系统 pop 手势重新打开：这里按栈顶再把关一次
            guard viewControllers.count > 1 else { return false }
            // zoom 详情页的系统交互返回（parallax pan）恢复：右滑收起随时可用；
            // 顶部向下拉则只在搜索框已展开（抽屉开着）时才算“收起详情页”，
            // 抽屉没开时把下拉让给 scrollView → 搜索框纵向展开。
            if let d = topViewController as? V1PlaylistDetailController, V1NativeZoom.isZoomPage(d),
               let pan = g as? UIPanGestureRecognizer {
                let t = pan.translation(in: view)
                if t.y > abs(t.x), !d.searchDrawerOpenForGesture { return false }
            }
            return true
        }
        return true
    }

    /// 系统返回手势不和页内滚动/横向滑选同时识别（跟 UIKit 原生行为一致，避免从边缘拖动时
    /// 页面和列表一起动）；页面里自己的手势之间照旧允许同时。
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        if g === interactivePopGestureRecognizer || other === interactivePopGestureRecognizer { return false }
        return true
    }
}

/// 边缘返回手势的转发代理（一个单例收所有页面的手势，避免每个 VC 各自写 selector）
final class EdgeBackProxy: NSObject {
    static let shared = EdgeBackProxy()
    var handlers: [ObjectIdentifier: () -> Void] = [:]
    private var maxDx: [ObjectIdentifier: CGFloat] = [:]

    @objc func handle(_ g: UIScreenEdgePanGestureRecognizer) {
        let key = ObjectIdentifier(g)
        let t = g.translation(in: g.view)
        switch g.state {
        case .began:
            maxDx[key] = 0
        case .changed:
            maxDx[key] = max(maxDx[key] ?? 0, t.x)
        case .ended:
            let v = g.velocity(in: g.view)
            let pulledBack = (maxDx[key] ?? 0) - t.x > 30
            let pass = t.x > 90 && v.x > 450 && abs(t.y) < t.x && !pulledBack
            NSLog("[edge] dx=\(Int(t.x)) vx=\(Int(v.x)) dy=\(Int(t.y)) pass=\(pass)")
            if pass { handlers[key]?() }
            handlers[key] = nil
            maxDx[key] = nil
        case .cancelled, .failed:
            handlers[key] = nil
            maxDx[key] = nil
        default:
            break
        }
    }
}

// MARK: - 歌曲「…」菜单（2026-12-01：官方液态玻璃，贴着按钮弹出）
final class V1SongMenu: UIView {
    private let panel = UIVisualEffectView()
    private let stack = UIStackView()
    private weak var anchor: UIView?
    private let onClose: (() -> Void)?

    private init(anchor: UIView, onClose: (() -> Void)?) {
        self.anchor = anchor
        self.onClose = onClose
        super.init(frame: .zero)
        backgroundColor = .clear
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(dismissSelf)))

        if #available(iOS 26.0, *) {
            panel.effect = UIGlassEffect(style: .regular)
        } else {
            panel.effect = UIBlurEffect(style: .systemThickMaterialDark)
        }
        panel.layer.cornerRadius = 24
        panel.layer.cornerCurve = .continuous
        panel.clipsToBounds = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)

        let scroll = UIScrollView()
        scroll.showsVerticalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -16),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    struct Item { let icon: String; let title: String; let destructive: Bool; let action: () -> Void }

    static func show(anchor: UIView, items: [Item], onClose: (() -> Void)? = nil) {
        guard let win = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first?.windows.first else { return }
        let menu = V1SongMenu(anchor: anchor, onClose: onClose)
        menu.frame = win.bounds
        win.addSubview(menu)

        for (i, it) in items.enumerated() {
            if i > 0 {
                let line = UIView()
                line.backgroundColor = UIColor.white.withAlphaComponent(0.12)
                line.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
                menu.stack.addArrangedSubview(line)
            }
            let row = UIButton(type: .system)
            var cfg = UIButton.Configuration.plain()
            if !it.icon.isEmpty {
                cfg.image = UIImage(systemName: it.icon,
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
                cfg.imagePadding = 14
            }
            cfg.baseForegroundColor = it.destructive ? .systemRed : .white
            cfg.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
            var title = AttributedString(it.title)
            title.font = .systemFont(ofSize: 17)
            cfg.attributedTitle = title
            row.configuration = cfg
            row.contentHorizontalAlignment = .leading
            row.addAction(UIAction { [weak menu] _ in
                menu?.dismissSelf()
                it.action()
            }, for: .touchUpInside)
            row.heightAnchor.constraint(equalToConstant: 52).isActive = true
            menu.stack.addArrangedSubview(row)
        }

        menu.layoutIfNeeded()
        menu.layoutIfNeeded()
        let a = anchor.convert(anchor.bounds, to: win)
        let w = min(320, win.bounds.width - 32)
        var x = a.midX - w / 2
        x = max(16, min(win.bounds.width - w - 16, x))
        let topInset = win.safeAreaInsets.top + 8
        let bottomInset = win.safeAreaInsets.bottom + 8
        let maxH = win.bounds.height - topInset - bottomInset
        let idealH = menu.stack.systemLayoutSizeFitting(
            CGSize(width: w - 16, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel).height + 16
        let h = min(idealH, maxH)
        var y = a.minY - h - 8
        if y < topInset { y = min(a.maxY + 8, win.bounds.height - h - bottomInset) }
        y = max(topInset, y)
        menu.panel.frame = CGRect(x: x, y: y, width: w, height: h)
        menu.panel.autoresizingMask = [.flexibleWidth]
        anchor.alpha = 0
        menu.panel.alpha = 0
        UIView.animate(withDuration: 0.18) { menu.panel.alpha = 1 }
    }

    @objc private func dismissSelf() {
        UIView.animate(withDuration: 0.12, animations: { self.panel.alpha = 0 }) { _ in
            self.anchor?.alpha = 1
            self.removeFromSuperview()
            self.onClose?()
        }
    }
}

// MARK: - 添加到播放列表（AM 样式，从下往上弹）
final class V1PlaylistPickerController: UIViewController, UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate {
    private let song: [String: Any]
    private var playlists: [[String: Any]] = []
    private var shown: [[String: Any]] = []
    private var selected = Set<String>()
    private var multi = false
    private var sortMode = 0          // 0 名称 1 添加日期 2 上次播放 3 更新日期 4 类型
    private let searchText = ""

    private let table = UITableView(frame: .zero, style: .plain)
    private let titleLabel = UILabel()
    private let closeBtn = V1GlassIconButton(symbol: "xmark")
    private let sortBtn = V1GlassIconButton(symbol: "arrow.up.arrow.down")
    private let confirmBtn = V1GlassIconButton(symbol: "checkmark")
    private let searchField = UITextField()
    private let plusBtn = V1GlassIconButton(symbol: "plus")
    private let multiBtn = V1GlassIconButton(symbol: "checklist")
    private var closeLeading: NSLayoutConstraint!
    private var closeTrailing: NSLayoutConstraint!
    private var searchTopNormal: NSLayoutConstraint!
    private var searchTopFocus: NSLayoutConstraint!
    private var searchTrailNormal: NSLayoutConstraint!
    private var searchTrailFocus: NSLayoutConstraint!
    private var searchFocused = false

    init(song: [String: Any]) {
        self.song = V1SongNorm.norm(song)
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        if let sheet = sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = false
            sheet.preferredCornerRadius = 20
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = UIColor(white: 0.07, alpha: 1)
        view.clipsToBounds = true

        titleLabel.text = "添加到播放列表"
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)

        closeBtn.addTarget(self, action: #selector(close), for: .touchUpInside)
        sortBtn.addTarget(self, action: #selector(showSortMenu(_:)), for: .touchUpInside)
        confirmBtn.addTarget(self, action: #selector(confirmMulti), for: .touchUpInside)
        confirmBtn.isHidden = true
        confirmBtn.configuration?.baseBackgroundColor = .systemBlue
        for b in [closeBtn, sortBtn, confirmBtn] {
            b.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(b)
        }

        searchField.attributedPlaceholder = NSAttributedString(
            string: "在播放列表中查找",
            attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.45)])
        searchField.textColor = .white
        searchField.font = .systemFont(ofSize: 16)
        searchField.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        searchField.layer.cornerRadius = 12
        searchField.layer.cornerCurve = .continuous
        searchField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 1))
        searchField.leftViewMode = .always
        searchField.clearButtonMode = .whileEditing
        searchField.returnKeyType = .search
        searchField.addTarget(self, action: #selector(searchChanged), for: .editingChanged)
        searchField.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(searchField)

        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = UIColor.white.withAlphaComponent(0.10)
        table.separatorInset = UIEdgeInsets(top: 0, left: 84, bottom: 0, right: 20)
        table.rowHeight = 84
        table.contentInset.bottom = 100
        table.keyboardDismissMode = .onDrag
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)

        plusBtn.addTarget(self, action: #selector(createPlaylist), for: .touchUpInside)
        multiBtn.addTarget(self, action: #selector(toggleMulti), for: .touchUpInside)
        for b in [plusBtn, multiBtn] {
            b.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(b)
        }

        NSLayoutConstraint.activate([
            closeBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            closeBtn.widthAnchor.constraint(equalToConstant: 40),
            closeBtn.heightAnchor.constraint(equalToConstant: 40),
            sortBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            sortBtn.centerYAnchor.constraint(equalTo: closeBtn.centerYAnchor),
            sortBtn.widthAnchor.constraint(equalToConstant: 40),
            sortBtn.heightAnchor.constraint(equalToConstant: 40),
            confirmBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            confirmBtn.centerYAnchor.constraint(equalTo: closeBtn.centerYAnchor),
            confirmBtn.widthAnchor.constraint(equalToConstant: 40),
            confirmBtn.heightAnchor.constraint(equalToConstant: 40),
            titleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: closeBtn.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: closeBtn.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -64),

            searchField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            searchField.heightAnchor.constraint(equalToConstant: 44),

            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            plusBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            plusBtn.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            plusBtn.widthAnchor.constraint(equalToConstant: 44),
            plusBtn.heightAnchor.constraint(equalToConstant: 44),
            multiBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            multiBtn.centerYAnchor.constraint(equalTo: plusBtn.centerYAnchor),
            multiBtn.widthAnchor.constraint(equalToConstant: 44),
            multiBtn.heightAnchor.constraint(equalToConstant: 44),
        ])
        closeLeading = closeBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16)
        closeTrailing = closeBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -56)
        searchTopNormal = searchField.topAnchor.constraint(equalTo: closeBtn.bottomAnchor, constant: 12)
        searchTopFocus = searchField.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10)
        searchTrailNormal = searchField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16)
        searchTrailFocus = searchField.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -8)
        closeLeading.isActive = true
        searchTopNormal.isActive = true
        searchTrailNormal.isActive = true
        searchField.delegate = self
        refresh()
        if ProcessInfo.processInfo.environment["V1_PICKER_FOCUS"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.searchField.becomeFirstResponder()
            }
        }
    }

    // 搜索框动效：聚焦时升到顶栏、关闭键移到右侧（同搜索页的搜索框）
    func textFieldDidBeginEditing(_ textField: UITextField) {
        guard !searchFocused else { return }
        searchFocused = true
        titleLabel.alpha = 0
        sortBtn.alpha = 0
        closeLeading.isActive = false
        closeTrailing.isActive = true
        searchTopNormal.isActive = false
        searchTopFocus.isActive = true
        searchTrailNormal.isActive = false
        searchTrailFocus.isActive = true
        UIView.animate(withDuration: 0.22) { self.view.layoutIfNeeded() }
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        guard searchFocused else { return }
        searchFocused = false
        closeTrailing.isActive = false
        closeLeading.isActive = true
        searchTopFocus.isActive = false
        searchTopNormal.isActive = true
        searchTrailFocus.isActive = false
        searchTrailNormal.isActive = true
        UIView.animate(withDuration: 0.22) {
            self.titleLabel.alpha = 1
            self.sortBtn.alpha = 1
            self.view.layoutIfNeeded()
        }
    }

    private func refresh() {
        playlists = LibraryStore.shared.playlists()
        let kw = searchField.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var list = playlists
        if !kw.isEmpty { list = list.filter { (($0["name"] as? String) ?? "").localizedCaseInsensitiveContains(kw) } }
        switch sortMode {
        case 0: list.sort { (($0["name"] as? String) ?? "") < (($1["name"] as? String) ?? "") }
        case 1: break
        case 2: break
        case 3: break
        case 4: list.sort { (($0["count"] as? Int) ?? 0) > (($1["count"] as? Int) ?? 0) }
        default: break
        }
        shown = list
        updateHeader()
    }

    private func updateHeader() {
        if multi {
            titleLabel.text = "添加到 \(max(1, selected.count)) 个播放列表"
            sortBtn.isHidden = true
            confirmBtn.isHidden = false
            multiBtn.configuration?.image = UIImage(systemName: "xmark",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        } else {
            titleLabel.text = "添加到播放列表"
            sortBtn.isHidden = false
            confirmBtn.isHidden = true
            multiBtn.configuration?.image = UIImage(systemName: "checklist",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        }
    }

    @objc private func close() { dismiss(animated: true) }

    @objc private func toggleMulti() {
        if multi {
            multi = false
            selected.removeAll()
        } else {
            multi = true
        }
        updateHeader()
    }

    @objc private func confirmMulti() {
        guard !selected.isEmpty else { return }
        for id in selected {
            _ = LibraryStore.shared.playlistAddMixed(plId: id, paths: [], songs: [song])
        }
        V1Toast.show("已添加到 \(selected.count) 个播放列表")
        dismiss(animated: true)
    }

    @objc private func createPlaylist() {
        let a = UIAlertController(title: "新建播放列表", message: nil, preferredStyle: .alert)
        a.addTextField { $0.placeholder = "名称" }
        a.addAction(UIAlertAction(title: "创建", style: .default) { [weak self] _ in
            guard let self else { return }
            let name = (a.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            let pls = LibraryStore.shared.playlistCreate(name)
            if let id = pls.first?["id"] as? String {
                _ = LibraryStore.shared.playlistAddMixed(plId: id, paths: [], songs: [self.song])
                V1Toast.show("已创建并加入「\(name)」")
                self.dismiss(animated: true)
            }
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(a, animated: true)
    }

    @objc private func showSortMenu(_ sender: UIButton) {
        let opts = ["名称", "添加日期", "上次播放日期", "更新日期", "播放列表类型"]
        var items: [V1SongMenu.Item] = []
        for (i, t) in opts.enumerated() {
            items.append(.init(icon: i == sortMode ? "checkmark" : "",
                               title: t, destructive: false) { [weak self] in
                guard let self else { return }
                self.sortMode = i
                self.refresh()
            })
        }
        V1SongMenu.show(anchor: sender, items: items)
    }

    // MARK: 表格
    func numberOfSections(in tableView: UITableView) -> Int { 2 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if shown.isEmpty { return 0 }
        return section == 0 ? min(3, shown.count) : shown.count
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat { shown.isEmpty ? 0 : 44 }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard !shown.isEmpty else { return nil }
        let box = UIView()
        let l = UILabel()
        l.text = section == 0 ? "最近播放" : "所有播放列表"
        l.font = .systemFont(ofSize: 20, weight: .bold)
        l.textColor = .white
        l.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            l.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
        ])
        return box
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        cell.selectionStyle = .none
        let p = shown[indexPath.row]
        let name = (p["name"] as? String) ?? "歌单"
        let cover = (p["cover"] as? String) ?? ""
        let coverView = UIImageView(frame: CGRect(x: multi ? 52 : 20, y: 12, width: 60, height: 60))
        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = 10
        coverView.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        coverView.image = UIImage(contentsOfFile: cover) ?? V1Placeholder.cover
        cell.contentView.addSubview(coverView)

        let label = UILabel(frame: CGRect(x: (multi ? 52 : 20) + 72, y: 0, width: view.bounds.width - 120, height: 84))
        label.text = name
        label.font = .systemFont(ofSize: 17)
        label.textColor = .white
        cell.contentView.addSubview(label)

        if multi {
            let circle = UIView(frame: CGRect(x: 20, y: 30, width: 22, height: 22))
            circle.layer.cornerRadius = 11
            circle.layer.borderWidth = 1.2
            circle.layer.borderColor = UIColor.white.withAlphaComponent(0.5).cgColor
            if selected.contains((p["id"] as? String) ?? "") {
                circle.backgroundColor = .white
                let tick = UIImageView(image: UIImage(systemName: "checkmark"))
                tick.tintColor = .black
                tick.frame = CGRect(x: 4, y: 4, width: 14, height: 14)
                circle.addSubview(tick)
            }
            cell.contentView.addSubview(circle)
        }
        return cell
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let p = shown[indexPath.row]
        let id = (p["id"] as? String) ?? ""
        if multi {
            if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
                updateHeader()
            return
        }
        _ = LibraryStore.shared.playlistAddMixed(plId: id, paths: [], songs: [song])
        V1Toast.show("已添加到「\((p["name"] as? String) ?? "歌单")」")
        dismiss(animated: true)
    }

    @objc private func searchChanged() { refresh() }
}

// MARK: - 新建播放列表（AM 样式：封面 1:1 + 标题 + 相机/相册/文件）
/// 歌单分享：编码成 annie://import?d=... 的链接（只认歌名+歌手，不冒充任何平台）
/// 对方在「资料库 + → 外部导入」里粘贴这条链接即可还原。
/// 歌单分享：跨端统一的 `annie://import?d=<base64url(JSON)>` 链接。
/// 规范见 `annie-v1/records/歌单分享格式-规范.md`（任何语言的端都能照这个实现）。
enum V1PlaylistShare {
    static let version = 1
    /// 单条链接的软上限（按字符）：超过就别硬塞，拆成多条或走文件
    static let softLimit = 32000

    /// 编码。JSON 结构（键都很短，为了压长度）：
    /// { "v":1, "n":"歌单名", "c":"封面URL(可省)",
    ///   "s":[ ["歌名","歌手","专辑(可省)","hash/平台id(可省)"] ] }
    static func link(name: String, songs: [[String: Any]], cover: String = "") -> String {
        var list: [[String]] = []
        for s in songs {
            let title = (s["title"] as? String) ?? (s["name"] as? String) ?? ""
            guard !title.isEmpty else { continue }
            let artist = V1RecNorm.artist((s["artist"] as? String) ?? "")
            let album = (s["album"] as? String) ?? (s["albumName"] as? String) ?? ""
            let hid = Bridge.songIdentity(s)
            var row = [title, artist]
            if !album.isEmpty || !hid.isEmpty { row.append(album) }
            if !hid.isEmpty { row.append(hid) }
            list.append(row)
        }
        guard !list.isEmpty else { return "" }
        var obj: [String: Any] = ["v": version, "n": name, "s": list]
        if !cover.isEmpty { obj["c"] = cover }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return "" }
        return "annie://import?d=" + b64urlEncode(data)
    }

    /// 解析。宽松：容忍首尾空白/换行、缺 v、多余字段；老格式（无 v、只有 [名,歌手]）也认。
    static func decode(_ text: String) -> (name: String, songs: [[String: Any]], cover: String)? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.contains("annie://"), let r = t.range(of: "d=", options: .backwards) else { return nil }
        var payload = String(t[r.upperBound...])
        // 只保留 base64url 字符（防止后面粘了中文/空格）
        payload = payload.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "=" }
        guard let data = b64urlDecode(payload),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = obj["n"] as? String,
              let list = obj["s"] as? [[String]] else { return nil }
        let songs: [[String: Any]] = list.compactMap { row in
            guard row.count >= 1, !row[0].isEmpty else { return nil }
            var d: [String: Any] = ["title": row[0]]
            if row.count > 1, !row[1].isEmpty { d["artist"] = row[1] }
            if row.count > 2, !row[2].isEmpty { d["album"] = row[2] }
            return d
        }
        return (name, songs, (obj["c"] as? String) ?? "")
    }

    static func b64urlEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func b64urlDecode(_ s: String) -> Data? {
        var b64 = s.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        return Data(base64Encoded: b64)
    }
}

final class V1CreatePlaylistController: UIViewController, UITextFieldDelegate,
    UIImagePickerControllerDelegate, UINavigationControllerDelegate, PHPickerViewControllerDelegate,
    UIDocumentPickerDelegate {
    private let closeBtn = V1GlassIconButton(symbol: "xmark")
    private let doneBtn = V1GlassIconButton(symbol: "checkmark")
    private let titleLabel = UILabel()
    private let coverBtn = UIButton(type: .custom)
    private let coverView = UIImageView()
    private let field = UITextField()
    private let underline = UIView()
    private var coverImage: UIImage?
    /// 创建完成后通知调用方（刷新资料库列表）
    var onCreated: (() -> Void)?

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        // 旧材质深色底（主人要求保留这一版，不要玻璃）
        view.backgroundColor = UIColor(white: 0.07, alpha: 1)

        titleLabel.text = "新建播放列表"
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)

        closeBtn.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        doneBtn.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)
        doneBtn.configuration?.baseBackgroundColor = .systemBlue
        doneBtn.isEnabled = false
        for b in [closeBtn, doneBtn] {
            b.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(b)
        }

        coverView.backgroundColor = UIColor.white.withAlphaComponent(0.08)
        coverView.layer.cornerRadius = 12
        coverView.layer.cornerCurve = .continuous
        coverView.clipsToBounds = true
        coverView.isUserInteractionEnabled = false
        coverView.translatesAutoresizingMaskIntoConstraints = false
        // 占位：白色圆 + 照片图标
        let circle = UIView()
        circle.backgroundColor = .white
        circle.layer.cornerRadius = 28
        circle.translatesAutoresizingMaskIntoConstraints = false
        let icon = UIImageView(image: UIImage(systemName: "photo",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)))
        icon.tintColor = UIColor(white: 0.25, alpha: 1)
        icon.translatesAutoresizingMaskIntoConstraints = false
        circle.addSubview(icon)
        coverView.addSubview(circle)
        NSLayoutConstraint.activate([
            circle.centerXAnchor.constraint(equalTo: coverView.centerXAnchor),
            circle.centerYAnchor.constraint(equalTo: coverView.centerYAnchor),
            circle.widthAnchor.constraint(equalToConstant: 56),
            circle.heightAnchor.constraint(equalToConstant: 56),
            icon.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
        ])
        view.addSubview(coverView)

        coverBtn.addTarget(self, action: #selector(coverTapped), for: .touchUpInside)
        coverBtn.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(coverBtn)

        field.attributedPlaceholder = NSAttributedString(
            string: "播放列表标题",
            attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.35),
                         .font: UIFont.systemFont(ofSize: 22, weight: .semibold)])
        field.textColor = .white
        field.font = .systemFont(ofSize: 22, weight: .semibold)
        field.textAlignment = .center
        field.returnKeyType = .done
        field.delegate = self
        field.addTarget(self, action: #selector(textChanged), for: .editingChanged)
        field.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(field)

        underline.backgroundColor = UIColor.white.withAlphaComponent(0.25)
        underline.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(underline)

        let W = view.bounds.width
        let side = min(320, W - 120)
        NSLayoutConstraint.activate([
            closeBtn.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            closeBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
            closeBtn.widthAnchor.constraint(equalToConstant: 40),
            closeBtn.heightAnchor.constraint(equalToConstant: 40),
            doneBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            doneBtn.centerYAnchor.constraint(equalTo: closeBtn.centerYAnchor),
            doneBtn.widthAnchor.constraint(equalToConstant: 40),
            doneBtn.heightAnchor.constraint(equalToConstant: 40),
            titleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: closeBtn.centerYAnchor),

            coverView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            coverView.topAnchor.constraint(equalTo: closeBtn.bottomAnchor, constant: 64),
            coverView.widthAnchor.constraint(equalToConstant: side),
            coverView.heightAnchor.constraint(equalToConstant: side),
            coverBtn.leadingAnchor.constraint(equalTo: coverView.leadingAnchor),
            coverBtn.trailingAnchor.constraint(equalTo: coverView.trailingAnchor),
            coverBtn.topAnchor.constraint(equalTo: coverView.topAnchor),
            coverBtn.bottomAnchor.constraint(equalTo: coverView.bottomAnchor),

            field.topAnchor.constraint(equalTo: coverView.bottomAnchor, constant: 64),
            field.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 48),
            field.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -48),
            field.heightAnchor.constraint(equalToConstant: 40),
            underline.topAnchor.constraint(equalTo: field.bottomAnchor, constant: 4),
            underline.leadingAnchor.constraint(equalTo: field.leadingAnchor),
            underline.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            underline.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    @objc private func textChanged() {
        let has = !(field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        doneBtn.isEnabled = has
        doneBtn.configuration?.baseBackgroundColor = has ? .systemBlue : UIColor.white.withAlphaComponent(0.2)
    }

    @objc private func closeTapped() { dismiss(animated: true) }

    @objc private func coverTapped() {
        var items: [UIMenuElement] = []
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            items.append(UIAction(title: "拍照", image: UIImage(systemName: "camera")) { [weak self] _ in
                let p = UIImagePickerController()
                p.sourceType = .camera
                p.delegate = self
                self?.present(p, animated: true)
            })
        }
        items.append(UIAction(title: "选取照片", image: UIImage(systemName: "photo.on.rectangle")) { [weak self] _ in
            var cfg = PHPickerConfiguration()
            cfg.filter = .images
            cfg.selectionLimit = 1
            let p = PHPickerViewController(configuration: cfg)
            p.delegate = self
            self?.present(p, animated: true)
        })
        items.append(UIAction(title: "选取文件", image: UIImage(systemName: "folder")) { [weak self] _ in
            let p = UIDocumentPickerViewController(forOpeningContentTypes: [.image], asCopy: true)
            p.delegate = self
            self?.present(p, animated: true)
        })
        let menu = UIMenu(children: items)
        coverBtn.menu = menu
        coverBtn.showsMenuAsPrimaryAction = true
    }

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        if let img = info[.originalImage] as? UIImage { setCover(img) }
        picker.dismiss(animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let r = results.first else { return }
        r.itemProvider.loadObject(ofClass: UIImage.self) { [weak self] obj, _ in
            guard let img = obj as? UIImage else { return }
            DispatchQueue.main.async { self?.setCover(img) }
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let u = urls.first, let img = UIImage(contentsOfFile: u.path) else { return }
        setCover(img)
    }

    private func setCover(_ img: UIImage) {
        let square = img.v1_squareCropped()
        coverImage = square
        coverView.image = square
        coverView.contentMode = .scaleAspectFill
        coverView.subviews.forEach { $0.isHidden = true }
    }

    @objc private func doneTapped() {
        let name = (field.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let created = LibraryStore.shared.playlistCreate(name)
        guard let pl = created.first, let id = pl["id"] as? String else {
            V1Toast.show("创建失败")
            return
        }
        if let img = coverImage, let path = V1CoverStore.save(img) {
            _ = LibraryStore.shared.playlistSetCover(plId: id, cover: path)
        }
        dismiss(animated: true) { self.onCreated?() }
    }
}

/// 封面落盘（1:1 PNG）
enum V1CoverStore {
    static func save(_ image: UIImage) -> String? {
        guard let data = image.pngData() else { return nil }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AnnieMac/covers", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(UUID().uuidString + ".png")
        do { try data.write(to: url); return url.path } catch { return nil }
    }
}

extension UIImage {
    /// 中心裁 1:1（播放列表封面）
    func v1_squareCropped() -> UIImage {
        let side = min(size.width, size.height)
        let rect = CGRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
        guard let cg = cgImage?.cropping(to: CGRect(x: rect.origin.x * scale, y: rect.origin.y * scale,
                                                   width: side * scale, height: side * scale)) else { return self }
        return UIImage(cgImage: cg, scale: scale, orientation: imageOrientation)
    }
}

// MARK: - SONG-MENU-P2（2026-12-03）：正式液态玻璃菜单
//  形变：40×40 → 250×宽（高随内容，最大 433），右 20 / 顶 57；圆角 20→24。
//  曲线：0.50s 内到 90% 约 0.31s（ease-out 2.4 次幂 + 轻微过冲），收起 0.41s ease-in。
final class V1LiquidMenu: NSObject {
    struct Item { let icon: String; let title: String; let destructive: Bool; let action: () -> Void }

    private enum Phase { case closed, presenting, presented, dismissing }

    static var current: V1LiquidMenu?

    private let host: UIView
    private let anchor: UIView
    private let quick: [Item]
    private let rows: [Item]
    private let danger: [Item]

    private let overlay = UIView()
    private let panel = UIVisualEffectView()
    private let contentHost = UIView()
    private var link: CADisplayLink?
    private var phase: Phase = .closed
    private var t0: CFTimeInterval = 0
    private var startRect: CGRect = .zero
    private var targetRect: CGRect = .zero
    private var duration: CFTimeInterval = 0.5
    private var closing = false
    private let onClose: (() -> Void)?

    private init(host: UIView, anchor: UIView, quick: [Item], rows: [Item], danger: [Item], onClose: (() -> Void)?) {
        self.host = host
        self.anchor = anchor
        self.quick = quick
        self.rows = rows
        self.danger = danger
        self.onClose = onClose
        super.init()
    }

    static func present(host: UIView, anchor: UIView,
                        quick: [Item], rows: [Item], danger: [Item],
                        onClose: (() -> Void)? = nil) {
        if let cur = current, cur.phase == .presenting || cur.phase == .presented { return }
        let m = V1LiquidMenu(host: host, anchor: anchor, quick: quick, rows: rows, danger: danger, onClose: onClose)
        current = m
        m.setup()
    }

    private func setup() {
        guard let winGlass = host.window else { return }
        overlay.frame = host.bounds
        overlay.tag = 0x6C71
        overlay.backgroundColor = .clear
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapOutside)))
        host.addSubview(overlay)

        if #available(iOS 26.0, *) {
            panel.effect = UIGlassEffect(style: .regular)
        } else {
            panel.effect = UIBlurEffect(style: .systemThinMaterialDark)
        }
        panel.layer.cornerRadius = 20
        panel.layer.cornerCurve = .continuous
        panel.clipsToBounds = true
        overlay.addSubview(panel)

        contentHost.alpha = 0
        panel.contentView.addSubview(contentHost)
        buildContent()

        let a = anchor.convert(anchor.bounds, to: host)
        let w: CGFloat = 250
        let contentH = measuredHeight()
        let h = min(433, contentH)
        startRect = a

        // 位置跟着按钮走：右边缘对齐按钮右缘，优先出现在按钮下方；
        // 下方放不下就翻到上方；再夹进安全区。
        let safeTop = host.safeAreaInsets.top + 8
        let safeBottom = host.bounds.height - host.safeAreaInsets.bottom - 8
        var x = a.maxX - w
        x = max(12, min(host.bounds.width - w - 12, x))

        if a.minY < 120 {
            // 顶栏按钮：按参考视频固定 顶 57 / 右 20
            x = host.bounds.width - 20 - w
            targetRect = CGRect(x: x, y: 57, width: w, height: h)
        } else {
            // 行内按钮：贴在按钮上方（放不下再落到下方）
            var y = a.minY - h - 8
            if y < safeTop { y = a.maxY + 8 }
            y = max(safeTop, min(y, safeBottom - h))
            targetRect = CGRect(x: x, y: y, width: w, height: h)
        }
        if ProcessInfo.processInfo.environment["V1_LIQUID_DEBUG"] == "1" {
            let line = "anchor=\(a) host=\(host.bounds) target=\(targetRect)\n"
            if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
               let d = line.data(using: .utf8) {
                let u = dir.appendingPathComponent("menu_debug.txt")
                if let fh = try? FileHandle(forWritingTo: u) { fh.seekToEndOfFile(); fh.write(d); try? fh.close() }
                else { try? d.write(to: u) }
            }
        }
        contentHost.frame = CGRect(origin: .zero, size: targetRect.size)
        anchor.alpha = 0
        _ = winGlass
        phase = .presenting
        animate(open: true)
    }

    private func buildContent() {
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: contentHost.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: contentHost.bottomAnchor, constant: -8),
        ])

        if !quick.isEmpty {
            let q = UIStackView()
            q.axis = .horizontal
            q.distribution = .fillEqually
            q.translatesAutoresizingMaskIntoConstraints = false
            for it in quick {
                let col = UIStackView()
                col.axis = .vertical
                col.alignment = .center
                col.spacing = 6
                let iv = UIImageView(image: UIImage(systemName: it.icon,
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .regular)))
                iv.tintColor = .white
                let l = UILabel()
                l.text = it.title
                l.font = .systemFont(ofSize: 12)
                l.textColor = .white
                col.addArrangedSubview(iv)
                col.addArrangedSubview(l)
                let btn = UIControl()
                btn.addAction(UIAction { [weak self] _ in
                    self?.dismissThen(it.action)
                }, for: .touchUpInside)
                btn.addSubview(col)
                col.isUserInteractionEnabled = false
                col.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    col.centerXAnchor.constraint(equalTo: btn.centerXAnchor),
                    col.centerYAnchor.constraint(equalTo: btn.centerYAnchor),
                ])
                q.addArrangedSubview(btn)
            }
            q.heightAnchor.constraint(equalToConstant: 64).isActive = true
            stack.addArrangedSubview(q)
            stack.addArrangedSubview(divider())
        }

        for it in rows { stack.addArrangedSubview(rowView(it)) }
        if !danger.isEmpty {
            stack.addArrangedSubview(divider())
            for it in danger { stack.addArrangedSubview(rowView(it)) }
        }
    }

    private func divider() -> UIView {
        let v = UIView()
        v.backgroundColor = UIColor.white.withAlphaComponent(0.16)
        v.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        return v
    }

    private func rowView(_ it: Item) -> UIView {
        let btn = UIControl()
        let iv = UIImageView(image: UIImage(systemName: it.icon,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)))
        iv.tintColor = it.destructive ? .systemRed : .white
        iv.translatesAutoresizingMaskIntoConstraints = false
        let l = UILabel()
        l.text = it.title
        l.font = .systemFont(ofSize: 16)
        l.textColor = it.destructive ? .systemRed : .white
        l.translatesAutoresizingMaskIntoConstraints = false
        btn.addSubview(iv)
        btn.addSubview(l)
        NSLayoutConstraint.activate([
            btn.heightAnchor.constraint(equalToConstant: 44),
            iv.leadingAnchor.constraint(equalTo: btn.leadingAnchor, constant: 12),
            iv.centerYAnchor.constraint(equalTo: btn.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 24),
            l.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 12),
            l.centerYAnchor.constraint(equalTo: btn.centerYAnchor),
            l.trailingAnchor.constraint(lessThanOrEqualTo: btn.trailingAnchor, constant: -12),
        ])
        btn.addAction(UIAction { [weak self] _ in
            self?.dismissThen(it.action)
        }, for: .touchUpInside)
        return btn
    }

    private func measuredHeight() -> CGFloat {
        var h: CGFloat = 8 + 8
        if !quick.isEmpty { h += 64 + 0.5 }
        h += CGFloat(rows.count) * 44
        if !danger.isEmpty { h += 0.5 + CGFloat(danger.count) * 44 }
        return h
    }

    private func animate(open: Bool) {
        link?.invalidate()
        closing = !open
        duration = open ? 0.5 : 0.41
        t0 = CACurrentMediaTime()
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
        if open {
            UIView.animate(withDuration: 0.30, delay: 0.06, options: [.curveEaseOut]) {
                self.contentHost.alpha = 1
            }
        } else {
            UIView.animate(withDuration: 0.10) { self.contentHost.alpha = 0 }
        }
    }

    @objc private func tick(_ l: CADisplayLink) {
        let t = min(1, max(0, (l.timestamp - t0) / duration))
        let p: CGFloat
        if closing {
            p = CGFloat(t * t)
        } else {
            let e = 1 - pow(1 - CGFloat(t), 2.4)
            p = min(1.02, e + 0.01 * sin(.pi * CGFloat(t)))
        }
        panel.frame = CGRect(x: startRect.minX + (targetRect.minX - startRect.minX) * p,
                             y: startRect.minY + (targetRect.minY - startRect.minY) * p,
                             width: startRect.width + (targetRect.width - startRect.width) * p,
                             height: startRect.height + (targetRect.height - startRect.height) * p)
        panel.layer.cornerRadius = 20 + 4 * p
        contentHost.frame = CGRect(origin: .zero, size: panel.bounds.size)
        if t >= 1 {
            l.invalidate(); link = nil
            if closing {
                finishClose()
            } else {
                phase = .presented
                panel.frame = targetRect
                panel.layer.cornerRadius = 24
                contentHost.frame = CGRect(origin: .zero, size: targetRect.size)
            }
        }
    }

    @objc private func tapOutside() {
        dismiss()
    }

    private func dismiss() {
        guard phase == .presented || phase == .presenting else { return }
        phase = .dismissing
        animate(open: false)
    }

    private func dismissThen(_ action: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { action() }
    }

    private func finishClose() {
        phase = .closed
        anchor.alpha = 1
        contentHost.removeFromSuperview()
        panel.removeFromSuperview()
        overlay.removeFromSuperview()
        onClose?()
        if V1LiquidMenu.current === self { V1LiquidMenu.current = nil }
    }

    /// 宿主页面消失时强制清理（给调用方用）
    func forceClose() {
        link?.invalidate(); link = nil
        phase = .closed
        anchor.alpha = 1
        panel.removeFromSuperview()
        overlay.removeFromSuperview()
        if V1LiquidMenu.current === self { V1LiquidMenu.current = nil }
    }

    static func closeIfNeeded() {
        guard let cur = current else { return }
        cur.dismiss()
    }

    /// 页面销毁/切换时立即清理，避免残留浮层
    static func flush() {
        guard let cur = current else { return }
        cur.forceClose()
    }
}

// MARK: - SONG-MENU-P2 调试/验收：20 次开合 + 残留检查 + ReplayKit 录屏
import ReplayKit
import AVFoundation

final class V1LiquidMenuStress {
    private static var cycles = 0
    private static var log: [[String: Any]] = []
    private static weak var host: UIView?
    private static var anchor: UIView?
    private static var hostVC: UIViewController?
    private static var writer: AVAssetWriter?
    private static var input: AVAssetWriterInput?
    private static var adaptor: AVAssetWriterInputPixelBufferAdaptor?

    static func run(host: UIView, anchor: UIView, hostVC: UIViewController) {
        self.host = host; self.anchor = anchor; self.hostVC = hostVC
        cycles = 0; log = []
        startRecording()
        next()
    }

    private static func next() {
        guard cycles < 20 else { finish(); return }
        cycles += 1
        let anchorV = anchor!
        V1LiquidMenu.present(
            host: host!, anchor: anchorV,
            quick: [.init(icon: "arrow.down.circle", title: "下载", destructive: false) {}],
            rows: [.init(icon: "pin", title: "置顶歌曲", destructive: false) {}],
            danger: []
        )
        let opened = (V1LiquidMenu.current != nil)
        // 快速连点：展开中途再按一次入口（应被忽略）
        V1LiquidMenu.present(host: host!, anchor: anchorV,
                             quick: [], rows: [], danger: [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            let presented = (V1LiquidMenu.current != nil)
            V1LiquidMenu.flush()
            let closedNow = (V1LiquidMenu.current == nil)
            let leftover = (host?.viewWithTag(0x6C71) != nil)
            log.append(["cycle": cycles, "opened": opened, "presented": presented,
                        "doubleTapBlocked": presented, "closed": closedNow,
                        "residualOverlay": leftover])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { next() }
        }
    }

    private static func finish() {
        stopRecording()
        let ok = log.allSatisfy { (($0["closed"] as? Bool) ?? false) && (($0["opened"] as? Bool) ?? false) }
        DispatchQueue.main.async {
            V1Toast.show(ok ? "压力测试 20 次通过" : "压力测试有失败项")
        }
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("liquidstress.jsonl")
        var text = ""
        for r in log {
            if let d = try? JSONSerialization.data(withJSONObject: r),
               let s = String(data: d, encoding: .utf8) { text += s + "\n" }
        }
        try? text.write(to: url, atomically: true, encoding: .utf8)
        NSLog("[LIQUIDSTRESS] written %d", log.count)
    }

    private static func startRecording() {
        guard RPScreenRecorder.shared().isAvailable else { return }
        RPScreenRecorder.shared().startCapture { sample, type, error in
            guard error == nil, type == .video else { return }
            append(sample)
        } completionHandler: { _ in }
    }

    private static func append(_ sample: CMSampleBuffer) {
        guard let buf = CMSampleBufferGetImageBuffer(sample) else { return }
        if writer == nil {
            let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
            guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let url = dir.appendingPathComponent("liquidstress.mp4")
            try? FileManager.default.removeItem(at: url)
            guard let wri = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: w, AVVideoHeightKey: h])
            input.expectsMediaDataInRealTime = true
            let adapt = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
                sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            wri.add(input); wri.startWriting()
            wri.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
            writer = wri; self.input = input; self.adaptor = adapt
        }
        guard let w = writer, w.status == .writing, let inp = input, inp.isReadyForMoreMediaData else { return }
        adaptor?.append(buf, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(sample))
    }

    private static func stopRecording() {
        RPScreenRecorder.shared().stopCapture { _ in
            input?.markAsFinished()
            writer?.finishWriting { NSLog("[LIQUIDSTRESS] video done") }
        }
    }
}

// MARK: - SONG-MENU-P3（2026-12-03）：原生 UIMenu .medium + 系统玻璃按钮验证（隔离）
import ReplayKit
import AVFoundation

final class V1MenuP3Demo: UIViewController {
    private let systemBtn = UIButton(type: .system)
    private let customBtn = V1GlassIconButton(symbol: "ellipsis")
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .black

        let title = UILabel()
        title.text = "P3 原生菜单验证"
        title.font = .systemFont(ofSize: 24, weight: .bold)
        title.textColor = .white
        title.frame = CGRect(x: 20, y: 90, width: 300, height: 40)
        view.addSubview(title)

        let l1 = UILabel()
        l1.text = "系统玻璃按钮（Configuration.glass）"
        l1.font = .systemFont(ofSize: 12); l1.textColor = .white.withAlphaComponent(0.6)
        l1.frame = CGRect(x: 20, y: 170, width: 220, height: 20)
        view.addSubview(l1)

        let l2 = UILabel()
        l2.text = "现有 V1GlassIconButton"
        l2.font = .systemFont(ofSize: 12); l2.textColor = .white.withAlphaComponent(0.6)
        l2.frame = CGRect(x: 20, y: 260, width: 220, height: 20)
        view.addSubview(l2)

        if #available(iOS 26.0, *) {
            var cfg = UIButton.Configuration.glass()
            cfg.image = UIImage(systemName: "ellipsis",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
            systemBtn.configuration = cfg
        }
        systemBtn.frame = CGRect(x: 20, y: 195, width: 56, height: 56)
        systemBtn.addTarget(self, action: #selector(tapSystem), for: .touchUpInside)
        systemBtn.menu = makeMenu()
        systemBtn.showsMenuAsPrimaryAction = true
        view.addSubview(systemBtn)

        customBtn.translatesAutoresizingMaskIntoConstraints = true
        customBtn.frame = CGRect(x: 20, y: 285, width: 56, height: 56)
        customBtn.menu = makeMenu()
        customBtn.showsMenuAsPrimaryAction = true
        view.addSubview(customBtn)

        let hint = UILabel()
        hint.text = "点两个按钮分别查看原生菜单（medium）"
        hint.font = .systemFont(ofSize: 13)
        hint.textColor = .white.withAlphaComponent(0.5)
        hint.frame = CGRect(x: 20, y: 360, width: 340, height: 20)
        view.addSubview(hint)

        startRecording()
        DispatchQueue.main.asyncAfter(deadline: .now() + 22) { self.stopRecording() }
        if #available(iOS 17.4, *) {
            // 1) 现有 V1GlassIconButton 展开
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                self.customBtn.performPrimaryAction()
            }
            // 2) 收起
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) {
                self.customBtn.menu = nil
                self.customBtn.showsMenuAsPrimaryAction = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    self.customBtn.menu = self.makeMenu()
                    self.customBtn.showsMenuAsPrimaryAction = true
                }
            }
            // 3) 系统玻璃按钮展开
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.5) {
                self.systemBtn.performPrimaryAction()
            }
            // 4) 收起
            DispatchQueue.main.asyncAfter(deadline: .now() + 12.0) {
                self.systemBtn.menu = nil
                self.systemBtn.showsMenuAsPrimaryAction = false
            }
        }
    }

    private func makeMenu() -> UIMenu {
        func act(_ title: String, _ icon: String, _ destructive: Bool = false) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: icon),
                     attributes: destructive ? .destructive : []) { _ in }
        }
        let quick = UIMenu(title: "", options: .displayInline, children: [
            act("下载", "arrow.down.circle"),
            act("喜爱", "star"),
            act("共享", "square.and.arrow.up"),
        ])
        let main = UIMenu(title: "", options: .displayInline, children: [
            act("置顶专辑", "pin"),
            act("添加到播放列表", "text.badge.plus"),
            act("插播", "text.insert"),
            act("随后播放", "text.append"),
            act("减少推荐", "hand.thumbsdown"),
        ])
        let danger = UIMenu(title: "", options: .displayInline, children: [
            act("从资料库删除", "trash", true),
        ])
        let menu = UIMenu(children: [quick, main, danger])
        if #available(iOS 16.0, *) { menu.preferredElementSize = .medium }
        return menu
    }

    @objc private func tapSystem() {}
    @objc private func tapCustom() {}

    private func startRecording() {
        guard RPScreenRecorder.shared().isAvailable else { return }
        RPScreenRecorder.shared().startCapture { sample, type, error in
            guard error == nil, type == .video else { return }
            self.append(sample)
        } completionHandler: { _ in }
    }

    private func append(_ sample: CMSampleBuffer) {
        guard let buf = CMSampleBufferGetImageBuffer(sample) else { return }
        if writer == nil {
            let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
            guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let url = dir.appendingPathComponent("p3native.mp4")
            try? FileManager.default.removeItem(at: url)
            guard let wri = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
            let inp = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: w, AVVideoHeightKey: h])
            inp.expectsMediaDataInRealTime = true
            let adapt = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: inp,
                sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            wri.add(inp); wri.startWriting()
            wri.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
            writer = wri; input = inp; adaptor = adapt
        }
        guard let w = writer, w.status == .writing, let inp = input, inp.isReadyForMoreMediaData else { return }
        adaptor?.append(buf, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(sample))
    }

    private func stopRecording() {
        RPScreenRecorder.shared().stopCapture { _ in
            self.input?.markAsFinished()
            self.writer?.finishWriting { NSLog("[P3] video done") }
        }
    }
}

// MARK: - SONG-MENU-P4（2026-12-03）：官方形变路线对比（BarButtonItem / UIGlassContainerEffect）
import ReplayKit
import AVFoundation

final class V1MenuP4Demo: UIViewController {
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var mergedMenuBtn: UIButton?

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .black

        let title = UILabel()
        title.text = "P4 官方形变：Bar 按钮 vs 玻璃容器"
        title.font = .systemFont(ofSize: 18, weight: .bold)
        title.textColor = .white
        title.frame = CGRect(x: 20, y: 70, width: 380, height: 24)
        view.addSubview(title)

        // A. 导航栏 BarButtonItem 路线
        let bar = UINavigationBar(frame: CGRect(x: 0, y: 110, width: view.bounds.width, height: 44))
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        bar.standardAppearance = appearance
        bar.scrollEdgeAppearance = appearance
        let item = UINavigationItem()
        let shareItem = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"),
                                        style: .plain, target: nil, action: nil)
        let moreItem = UIBarButtonItem(image: UIImage(systemName: "ellipsis"),
                                       menu: makeMenu())
        item.rightBarButtonItems = [moreItem, shareItem]
        bar.items = [item]
        view.addSubview(bar)

        let l1 = UILabel()
        l1.text = "A：导航栏 BarButtonItem（点右上冒号）"
        l1.font = .systemFont(ofSize: 12); l1.textColor = .white.withAlphaComponent(0.6)
        l1.frame = CGRect(x: 20, y: 160, width: 340, height: 18)
        view.addSubview(l1)

        // B. UIGlassContainerEffect 合并胶囊
        let l2 = UILabel()
        l2.text = "B：UIGlassContainerEffect 合并胶囊（自动展开）"
        l2.font = .systemFont(ofSize: 12); l2.textColor = .white.withAlphaComponent(0.6)
        l2.frame = CGRect(x: 20, y: 230, width: 380, height: 18)
        view.addSubview(l2)

        if #available(iOS 26.0, *) {
            let container = UIVisualEffectView(effect: UIGlassContainerEffect())
            container.frame = CGRect(x: 20, y: 260, width: 96, height: 44)
            let g1 = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
            g1.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
            g1.layer.cornerRadius = 22; g1.layer.cornerCurve = .continuous; g1.clipsToBounds = true
            let g2 = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
            g2.frame = CGRect(x: 52, y: 0, width: 44, height: 44)
            g2.layer.cornerRadius = 22; g2.layer.cornerCurve = .continuous; g2.clipsToBounds = true
            container.contentView.addSubview(g1)
            container.contentView.addSubview(g2)
            view.addSubview(container)

            let shareBtn = UIButton(type: .system)
            shareBtn.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
            shareBtn.tintColor = .white
            shareBtn.frame = CGRect(x: 20, y: 260, width: 44, height: 44)
            view.addSubview(shareBtn)

            let menuBtn = UIButton(type: .system)
            menuBtn.setImage(UIImage(systemName: "ellipsis"), for: .normal)
            menuBtn.tintColor = .white
            menuBtn.frame = CGRect(x: 72, y: 260, width: 44, height: 44)
            menuBtn.menu = makeMenu()
            menuBtn.showsMenuAsPrimaryAction = true
            view.addSubview(menuBtn)
            mergedMenuBtn = menuBtn
        }

        startRecording()
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { self.stopRecording() }
        if #available(iOS 17.4, *) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { self.mergedMenuBtn?.performPrimaryAction() }
        }
    }

    private func makeMenu() -> UIMenu {
        func act(_ t: String, _ i: String, _ d: Bool = false) -> UIAction {
            UIAction(title: t, image: UIImage(systemName: i), attributes: d ? .destructive : []) { _ in }
        }
        let quick = UIMenu(title: "", options: .displayInline, children: [
            act("下载", "arrow.down.circle"), act("喜爱", "star"), act("共享", "square.and.arrow.up"),
        ])
        let main = UIMenu(title: "", options: .displayInline, children: [
            act("置顶专辑", "pin"), act("添加到播放列表", "text.badge.plus"),
            act("插播", "text.insert"), act("随后播放", "text.append"), act("减少推荐", "hand.thumbsdown"),
        ])
        let danger = UIMenu(title: "", options: .displayInline, children: [act("从资料库删除", "trash", true)])
        let m = UIMenu(children: [quick, main, danger])
        if #available(iOS 16.0, *) { m.preferredElementSize = .medium }
        return m
    }

    private func startRecording() {
        guard RPScreenRecorder.shared().isAvailable else { return }
        RPScreenRecorder.shared().startCapture { sample, type, error in
            guard error == nil, type == .video else { return }
            self.append(sample)
        } completionHandler: { _ in }
    }

    private func append(_ sample: CMSampleBuffer) {
        guard let buf = CMSampleBufferGetImageBuffer(sample) else { return }
        if writer == nil {
            let w = CVPixelBufferGetWidth(buf), h = CVPixelBufferGetHeight(buf)
            guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let url = dir.appendingPathComponent("p4demo.mp4")
            try? FileManager.default.removeItem(at: url)
            guard let wri = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return }
            let inp = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
            inp.expectsMediaDataInRealTime = true
            let adapt = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: inp,
                sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            wri.add(inp); wri.startWriting()
            wri.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(sample))
            writer = wri; input = inp; adaptor = adapt
        }
        guard let w = writer, w.status == .writing, let inp = input, inp.isReadyForMoreMediaData else { return }
        adaptor?.append(buf, withPresentationTime: CMSampleBufferGetPresentationTimeStamp(sample))
    }

    private func stopRecording() {
        RPScreenRecorder.shared().stopCapture { _ in
            self.input?.markAsFinished()
            self.writer?.finishWriting { NSLog("[P4] done") }
        }
    }
}

/// 从玻璃按钮长成整页的转场（新建播放列表）
final class V1GrowAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let from: CGRect
    private let presenting: Bool
    init(from: CGRect, presenting: Bool) { self.from = from; self.presenting = presenting }

    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { 0.42 }

    private func makeGlass(frame: CGRect) -> UIVisualEffectView {
        let v = UIVisualEffectView()
        if #available(iOS 26.0, *) {
            v.effect = UIGlassEffect(style: .regular)
        } else {
            v.effect = UIBlurEffect(style: .systemThinMaterialDark)
        }
        v.frame = frame
        v.layer.cornerRadius = 22
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        return v
    }

    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        let container = ctx.containerView
        if presenting {
            guard let toVC = ctx.viewController(forKey: .to) else { ctx.completeTransition(false); return }
            let final = ctx.finalFrame(for: toVC)
            let v = toVC.view!
            v.frame = final
            v.alpha = 0
            v.clipsToBounds = true
            container.addSubview(v)
            let glass = makeGlass(frame: from)
            container.addSubview(glass)
            UIView.animate(withDuration: 0.42, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0) {
                glass.frame = final
                glass.layer.cornerRadius = 0
                v.alpha = 1
            } completion: { _ in
                glass.removeFromSuperview()
                v.frame = final
                v.layer.cornerRadius = 0
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
        } else {
            guard let fromVC = ctx.viewController(forKey: .from) else { ctx.completeTransition(false); return }
            let v = fromVC.view!
            let final = ctx.finalFrame(for: fromVC)
            let glass = makeGlass(frame: final)
            container.addSubview(glass)
            UIView.animate(withDuration: 0.34, delay: 0, options: [.curveEaseIn]) {
                glass.frame = self.from
                glass.layer.cornerRadius = 22
                v.alpha = 0
            } completion: { _ in
                glass.removeFromSuperview()
                v.removeFromSuperview()
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
        }
    }
}
// 首页「推荐歌单」行 + 歌单详情页
extension V1HomeController {
    func playlistRow(_ playlists: [[String: Any]], online: Bool = false) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 10
        let head = UILabel()
        head.text = "推荐歌单"
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .label
        box.addArrangedSubview(padded(head))
        let row = UIScrollView()
        row.showsHorizontalScrollIndicator = false
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 12
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        for pl in playlists {
            let card = UIControl()
            card.translatesAutoresizingMaskIntoConstraints = false
            let cover = UIImageView()
            cover.backgroundColor = UIColor.v1Fill(0.08)
            cover.layer.cornerRadius = 10
            cover.clipsToBounds = true
            cover.contentMode = .scaleAspectFill
            cover.translatesAutoresizingMaskIntoConstraints = false
            if let p = pl["cover"] as? String, !p.isEmpty, let img = UIImage(contentsOfFile: p) {
                cover.image = img
            } else if let p = pl["pic"] as? String, !p.isEmpty {
                V1ImageCache.shared.load(p, into: cover)
            }
            let name = UILabel()
            name.text = (pl["name"] as? String) ?? "歌单"
            name.font = .systemFont(ofSize: 13, weight: .medium)
            name.textColor = .label
            name.lineBreakMode = .byTruncatingTail
            name.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(cover); card.addSubview(name)
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(equalToConstant: 140),
                cover.topAnchor.constraint(equalTo: card.topAnchor),
                cover.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                cover.widthAnchor.constraint(equalToConstant: 140),
                cover.heightAnchor.constraint(equalToConstant: 140),
                name.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 6),
                name.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                name.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            ])
            let pid = (pl["id"] as? String) ?? ""
            let pname = (pl["name"] as? String) ?? "歌单"
            let ppic = (pl["pic"] as? String) ?? ""
            card.addAction(UIAction { [weak self, weak cover] _ in
                guard let self else { return }
                let vc: UIViewController = online
                    ? V1KugouSpecialController(specialId: pid, name: pname, pic: ppic)
                    : V1PlaylistSongsController(playlistId: pid)
                V1NativeZoom.push(vc, on: self.navigationController, source: { [weak cover] in cover })
            }, for: .touchUpInside)
            inner.addArrangedSubview(card)
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 170),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        box.addArrangedSubview(row)
        return box
    }
}

/// 播放列表详情（本地歌单里的歌）
final class V1PlaylistSongsController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let playlistId: String
    private var rows: [[String: Any]] = []
    private let table = UITableView(frame: .zero, style: .plain)
    private let back = V1GlassBackButton()
    private let titleLabel = UILabel()

    init(playlistId: String) {
        self.playlistId = playlistId
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        loadRows()
        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.text = "歌单"
        titleLabel.frame = CGRect(x: 64, y: 0, width: view.bounds.width - 128, height: 40)
        titleLabel.tag = 7001
        view.addSubview(titleLabel)
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.rowHeight = 62
        table.contentInset.bottom = 140
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        back.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(back)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.widthAnchor.constraint(equalToConstant: 40),
            back.heightAnchor.constraint(equalToConstant: 40),
        ])
    }

    private func loadRows() {
        guard let pl = LibraryStore.shared.playlists().first(where: { ($0["id"] as? String) == playlistId }) else { return }
        titleLabel.text = (pl["name"] as? String) ?? "歌单"
        var out = (pl["songs"] as? [[String: Any]]) ?? []
        let tracks = LibraryStore.shared.tracksSnapshot()
        for p in (pl["paths"] as? [String]) ?? [] {
            if let t = tracks.first(where: { ($0["path"] as? String) == p }) { out.append(t) }
        }
        rows = out.map(V1SongNorm.norm)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        view.viewWithTag(7001)?.frame.origin.y = view.safeAreaInsets.top + 8
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = V1SearchRowCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        let s = rows[indexPath.row]
        cell.titleLabel.text = (s["title"] as? String) ?? ""
        cell.titleLabel.textColor = .white
        cell.detailLabel.text = (s["artist"] as? String) ?? ""
        cell.detailLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        cell.cover.image = V1Placeholder.cover
        V1ImageCache.shared.load((s["cover"] as? String) ?? "", into: cell.cover)
        V1SongContextMenu.attach(to: cell, song: s, host: self)
        return cell
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        V1PendingSong.shared.song = rows[indexPath.row]
        V1PendingSong.shared.queue = rows
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }
}

/// 在线歌单详情（酷狗 special）
final class V1KugouSpecialController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let specialId: String
    private let name: String
    private let pic: String
    private var rows: [[String: Any]] = []
    private let table = UITableView(frame: .zero, style: .plain)
    private let back = V1GlassBackButton()
    private let titleLabel = UILabel()

    init(specialId: String, name: String, pic: String) {
        self.specialId = specialId
        self.name = name
        self.pic = pic
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        titleLabel.text = name
        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.frame = CGRect(x: 64, y: 0, width: view.bounds.width - 128, height: 40)
        titleLabel.tag = 7001
        view.addSubview(titleLabel)
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.rowHeight = 62
        table.contentInset.bottom = 140
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        back.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(back)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.widthAnchor.constraint(equalToConstant: 40),
            back.heightAnchor.constraint(equalToConstant: 40),
        ])
        Task { @MainActor in
            rows = await KugouService.shared.specialSongs(id: specialId, limit: 50)
            }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        view.viewWithTag(7001)?.frame.origin.y = view.safeAreaInsets.top + 8
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = V1SearchRowCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        let s = rows[indexPath.row]
        cell.titleLabel.text = (s["title"] as? String) ?? ""
        cell.titleLabel.textColor = .white
        cell.detailLabel.text = (s["artist"] as? String) ?? ""
        cell.detailLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        cell.cover.image = V1Placeholder.cover
        V1ImageCache.shared.load((s["cover"] as? String) ?? "", into: cell.cover)
        V1SongContextMenu.attach(to: cell, song: s, host: self)
        return cell
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        V1PendingSong.shared.song = rows[indexPath.row]
        V1PendingSong.shared.queue = rows
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }
}

/// 新歌页
final class V1NewSongsController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private var rows: [[String: Any]] = []
    private let table = UITableView(frame: .zero, style: .plain)
    private let titleLabel = UILabel()

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }


    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.backgroundColor = V1CustomBG.hasBackground ? .clear : UIColor.systemBackground
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        titleLabel.text = "新歌"
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.rowHeight = 62
        table.contentInset.bottom = 140
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            titleLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            table.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        Task { @MainActor in
            rows = await KugouService.shared.newSongs(limit: 40)
            }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = V1SearchRowCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        let s = rows[indexPath.row]
        cell.titleLabel.text = (s["title"] as? String) ?? ""
        cell.titleLabel.textColor = .white
        cell.detailLabel.text = (s["artist"] as? String) ?? ""
        cell.detailLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        cell.cover.image = V1Placeholder.cover
        V1ImageCache.shared.load((s["cover"] as? String) ?? "", into: cell.cover)
        return cell
    }


    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        V1PendingSong.shared.song = rows[indexPath.row]
        V1PendingSong.shared.queue = rows
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }
}

/// 横向卡片行：按卡片宽度吸附（网格吸附感）
final class V1SnapScrollView: UIScrollView, UIScrollViewDelegate {
    var step: CGFloat = 0
    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        showsHorizontalScrollIndicator = false
        decelerationRate = .fast
    }
    required init?(coder: NSCoder) { fatalError() }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard step > 0 else { return }
        let raw = targetContentOffset.pointee.x + contentInset.left
        let page = (raw / step).rounded()
        let proposed = page * step - contentInset.left
        let minOffset = -contentInset.left
        let maxOffset = max(minOffset, contentSize.width + contentInset.right - bounds.width)
        var out = min(max(proposed, minOffset), maxOffset)
        if out >= maxOffset - step * 0.5 { out = maxOffset }
        targetContentOffset.pointee.x = out
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        snapToBounds()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { snapToBounds() }
    }

    private func snapToBounds() {
        let maxOffset = max(0, contentSize.width + contentInset.right - bounds.width)
        if contentOffset.x > maxOffset - max(2, step * 0.5) {
            setContentOffset(CGPoint(x: maxOffset, y: 0), animated: true)
        } else if contentOffset.x < -contentInset.left {
            setContentOffset(CGPoint(x: -contentInset.left, y: 0), animated: true)
        }
    }
}

/// 最近播放（网格，2 列封面卡）
final class V1RecentSongsController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, UICollectionViewDelegateFlowLayout {
    private let items: [ShelfItem]
    private let pageTitle: String
    private var cv: UICollectionView!
    private let back = V1GlassBackButton()

    init(items: [ShelfItem], title: String = "最近播放") {
        self.items = items
        self.pageTitle = title
        super.init(nibName: nil, bundle: nil)
    }

    convenience init(songs: [[String: Any]], title: String = "最近播放") {
        let its: [ShelfItem] = songs.map { s in
            let n = V1SongNorm.norm(s)
            var it = ShelfItem(kind: .track, id: V1LibraryData.id(n),
                               title: V1LibraryData.title(n), subtitle: V1LibraryData.artist(n),
                               artwork: V1LibraryData.cover(n))
            it.raw = n
            return it
        }
        self.init(items: its, title: title)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .default }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        navigationItem.hidesBackButton = true
        if #available(iOS 16.0, *) { navigationItem.backButtonDisplayMode = .minimal }
        let head = UILabel()
        head.text = pageTitle
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .label
        head.textAlignment = .center
        head.tag = 7001
        view.addSubview(head)
        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = 18
        layout.minimumInteritemSpacing = 12
        layout.sectionInset = UIEdgeInsets(top: 8, left: 20, bottom: 130, right: 20)
        cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.dataSource = self
        cv.delegate = self
        cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "c")
        cv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cv)
        back.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(back)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            cv.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            cv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            cv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            cv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.widthAnchor.constraint(equalToConstant: 40),
            back.heightAnchor.constraint(equalToConstant: 40),
        ])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        view.viewWithTag(7001)?.frame = CGRect(x: 64, y: view.safeAreaInsets.top + 8, width: view.bounds.width - 128, height: 40)
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }

    private func side() -> CGFloat { max(80, (view.bounds.width - 40 - 12) / 2) }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "c", for: indexPath)
        cell.contentView.subviews.forEach { $0.removeFromSuperview() }
        let it = items[indexPath.item]
        let sd = side()
        let cover = UIImageView(frame: CGRect(x: 0, y: 0, width: sd, height: sd))
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 8
        cover.layer.cornerCurve = .continuous
        cover.backgroundColor = UIColor.secondarySystemFill
        cover.image = V1Placeholder.cover
        if !it.artwork.isEmpty {
            V1ImageCache.shared.load(it.artwork, into: cover)
        }
        cell.contentView.addSubview(cover)
        let title = UILabel(frame: CGRect(x: 0, y: sd + 6, width: sd, height: 20))
        title.text = it.title
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .label
        title.lineBreakMode = .byTruncatingTail
        cell.contentView.addSubview(title)
        let artist = UILabel(frame: CGRect(x: 0, y: sd + 27, width: sd, height: 18))
        artist.text = it.subtitle
        artist.font = .systemFont(ofSize: 13)
        artist.textColor = UIColor.secondaryLabel
        artist.lineBreakMode = .byTruncatingTail
        cell.contentView.addSubview(artist)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        CGSize(width: side(), height: side() + 48)
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        let it = items[indexPath.item]
        if it.kind == .radio {
            // 电台卡：同主页一样按名字搜 20 首直接起播（不能当歌单页打开——那是加载不出来的）
            let name = (it.raw["keyword"] as? String) ?? (it.subtitle.isEmpty ? it.title : it.subtitle)
            Task { @MainActor in
                let songs = await KugouService.shared.search(keyword: name, page: 1, limit: 20)
                guard !songs.isEmpty else { V1Toast.show("电台暂时没有可用曲目"); return }
                let norm = songs.map(V1SongNorm.norm)
                V1PendingSong.shared.song = norm.first
                V1PendingSong.shared.queue = norm
                V1Nav.rootTab(from: self)?.playPendingInBackground()
                if let f = norm.first { V1RecStore.shared.record(.play, song: f) }
                V1RecentOpen.shared.record(id: it.id, title: it.title, subtitle: it.subtitle,
                                           artwork: it.artwork, tintHex: V1RecentOpen.hex(it.tint ?? .systemPurple), kind: "radio")
            }
            return
        }
        if it.kind == .track {
            var norm = V1SongNorm.norm(it.raw)
            if norm.isEmpty || ((norm["title"] as? String) ?? "").isEmpty {
                // 没有原始歌曲数据：按 歌名+歌手 搜一次再播
                let q = (it.title + " " + it.subtitle).trimmingCharacters(in: .whitespaces)
                Task { @MainActor in
                    let songs = await KugouService.shared.search(keyword: q, page: 1, limit: 10)
                    guard let first = songs.first else { V1Toast.show("没找到这首歌"); return }
                    let nn = V1SongNorm.norm(first)
                    V1PendingSong.shared.song = nn
                    V1PendingSong.shared.queue = [nn]
                    V1Nav.rootTab(from: self)?.playPendingInBackground()
                }
                return
            }
            V1PendingSong.shared.song = norm
            V1PendingSong.shared.queue = items.filter { $0.kind == .track && !$0.raw.isEmpty }.map { V1SongNorm.norm($0.raw) }
            V1Nav.rootTab(from: self)?.playPendingInBackground()
            return
        }
        // 歌单/专辑卡：正常打开详情页
        V1Nav.rootTab(from: self)?.ensurePlayerCollapsedForNavigation()
        let vc = V1PlaylistDetailController(item: it)
        navigationController?.pushViewController(vc, animated: true)
    }
}

/// 新发现：精选歌单 + 新歌精选
final class V1DiscoverController: UIViewController {
    private let scroll = UIScrollView()
    private let stack = UIStackView()


    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        view.backgroundColor = V1CustomBG.hasBackground ? .clear : UIColor.systemBackground
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = 24
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -140),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        let t = UILabel()
        t.text = "新发现"
        t.font = .systemFont(ofSize: 34, weight: .bold)
        t.textColor = .label
        t.translatesAutoresizingMaskIntoConstraints = false
        let box = UIView()
        box.addSubview(t)
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            t.topAnchor.constraint(equalTo: box.topAnchor),
            t.bottomAnchor.constraint(equalTo: box.bottomAnchor),
        ])
        stack.addArrangedSubview(box)
        loadExplore()
        // 整页一起出：所有板块数据都到齐后一次性插入（10 = 6 个 loader：forYou/new/albums/specials/cities + 5 个 tag 行）
        batchPending = 10
        loadForYou()
        loadNew()
        loadAlbums()
        loadSpecials()
        loadCities()
        loadTagRows()
    }

    private var batchPending = 0
    private var batchBuffer: [UIView] = []
    private func batchSkip() {
        guard batchPending > 0 else { return }
        batchPending -= 1
        if batchPending == 0 { flushBatch() }
    }
    private func flushBatch() {
        let items = batchBuffer.sorted {
            let a = $0.tag == 0 ? 900 : $0.tag
            let b = $1.tag == 0 ? 900 : $1.tag
            return a < b
        }
        batchBuffer.removeAll()
        for v in items { insertSectionNow(v) }
    }

    /// 为你发现：按「最近听 + 资料库 + 我喜欢」的画像推荐（V1RecommendService）
    private func loadForYou() {
        Task { @MainActor in
            let batch = await V1RecommendService.shared.makeBatch(seedSong: nil,
                                                                  excludeKeys: [], limit: 12)
            guard !batch.isEmpty else { self.batchSkip(); return }
            let songs = batch.map { V1SongNorm.norm($0.song) }
            let head = UILabel()
            head.text = "为你发现"
            head.font = .systemFont(ofSize: 20, weight: .bold)
            head.textColor = .label
            let box = UIStackView()
            box.tag = 10
            box.axis = .vertical; box.spacing = 10
            box.addArrangedSubview(padded(head))
            box.addArrangedSubview(newRow(songs))
            self.insertSection(box)
        }
    }

    private func loadNew() {
        Task { @MainActor in
            let songs = await V1NetEaseService.shared.newSongs(area: 0, limit: 12)
            guard !songs.isEmpty else { self.batchSkip(); return }
            let head = UILabel()
            head.text = "新歌精选"
            head.font = .systemFont(ofSize: 20, weight: .bold)
            head.textColor = .label
            let box = UIStackView()
            box.tag = 20
            box.axis = .vertical; box.spacing = 10
            box.addArrangedSubview(padded(head))
            box.addArrangedSubview(newRow(songs.map(V1SongNorm.norm)))
            self.insertSection(box)
        }
    }

    private func loadAlbums() {
        Task { @MainActor in
            // 新碟上架：网易云「新碟」接口，不再按关键词搜
            let albums = await V1NetEaseService.shared.albumNew(area: "ALL", limit: 12)
            guard !albums.isEmpty else { self.batchSkip(); return }
            let head = UILabel()
            head.text = "新近发布"
            head.font = .systemFont(ofSize: 20, weight: .bold)
            head.textColor = .label
            let box = UIStackView()
            box.tag = 30
            box.axis = .vertical
            box.spacing = 10
            box.addArrangedSubview(padded(head))
            box.addArrangedSubview(albumGrid(Array(albums.prefix(6))))
            self.insertSection(box)
        }
    }

    private func albumGrid(_ albums: [[String: Any]]) -> UIView {
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 12
        var row = UIStackView()
        row.axis = .horizontal
        row.distribution = .fillEqually
        row.spacing = 12
        for (i, a) in albums.enumerated() {
            row.addArrangedSubview(albumCard(a))
            if (i + 1) % 3 == 0 || i == albums.count - 1 {
                box.addArrangedSubview(padded(row))
                row = UIStackView()
                row.axis = .horizontal
                row.distribution = .fillEqually
                row.spacing = 12
            }
        }
        return box
    }

    private func albumCard(_ a: [String: Any]) -> UIView {
        let card = UIControl()
        card.translatesAutoresizingMaskIntoConstraints = false
        let cover = UIImageView()
        cover.backgroundColor = UIColor.secondarySystemFill
        cover.layer.cornerRadius = 8
        cover.clipsToBounds = true
        cover.contentMode = .scaleAspectFill
        cover.translatesAutoresizingMaskIntoConstraints = false
        var pic = (a["pic"] as? String) ?? ""
        if pic.isEmpty {
            let aid = (a["id"] as? String) ?? ""
            if !aid.isEmpty { pic = "https://imge.kugou.com/stdmusic/240/\(aid).jpg" }
        }
        V1ImageCache.shared.load(pic, into: cover)
        let t = UILabel()
        t.text = (a["name"] as? String) ?? ""
        t.font = .systemFont(ofSize: 12, weight: .medium)
        t.textColor = .label
        t.numberOfLines = 2
        
        t.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cover); card.addSubview(t)
        NSLayoutConstraint.activate([
            cover.topAnchor.constraint(equalTo: card.topAnchor),
            cover.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            cover.heightAnchor.constraint(equalTo: cover.widthAnchor),
            t.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 5),
            t.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            t.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            t.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        card.addAction(UIAction { [weak self, weak cover] _ in
            guard let self else { return }
            let aid = (a["id"] as? String) ?? ""
            if aid.hasPrefix("wy:") {
                var si = ShelfItem(kind: .album, id: aid, title: (a["name"] as? String) ?? "",
                                   subtitle: (a["artist"] as? String) ?? "", artwork: (a["pic"] as? String) ?? "")
                si.raw = a
                V1NativeZoom.push(V1PlaylistDetailController(item: si), on: self.navigationController,
                                  source: { [weak cover] in cover })
                return
            }
            let vc = V1AlbumController(albumId: aid,
                                       name: (a["name"] as? String) ?? "",
                                       artist: (a["artist"] as? String) ?? "")
            V1NativeZoom.push(vc, on: self.navigationController, source: { [weak cover] in cover })
        }, for: .touchUpInside)
        return card
    }

    private func loadExplore() {
        let exploreBox = UIStackView()
        exploreBox.axis = .vertical
        exploreBox.spacing = 16
        exploreBox.tag = 999
        stack.addArrangedSubview(exploreBox)
        let head = UILabel()
        head.text = "探索更多"
        head.font = .systemFont(ofSize: 20, weight: .bold)
        head.textColor = .label
        exploreBox.addArrangedSubview(padded(head))
        let items: [(String, String)] = [
            ("按风格浏览", "流行 摇滚 民谣 电子"),
            ("年代之声", "80年代 90年代 经典老歌"),
            ("心情与活动", "睡前 通勤 运动 学习"),
            ("来自全球", "欧美 日韩 华语"),
            ("排行榜", "热门 榜单"),
        ]
        for (t, kw) in items {
            let row = UIControl()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.backgroundColor = UIColor.v1Fill(0.08)
            row.layer.cornerRadius = 12
            let l = UILabel()
            l.text = t
            l.font = .systemFont(ofSize: 17)
            l.textColor = .label
            l.translatesAutoresizingMaskIntoConstraints = false
            let chev = UIImageView(image: UIImage(systemName: "chevron.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
            chev.tintColor = UIColor.secondaryLabel
            chev.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(l); row.addSubview(chev)
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: 56),
                l.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 16),
                l.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                chev.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
                chev.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
            row.addAction(UIAction { [weak self, weak row] _ in
                guard let self else { return }
                let vc = V1CategoryController(title: t, keyword: kw)
                V1NativeZoom.push(vc, on: self.navigationController, source: nil)
            }, for: .touchUpInside)
            exploreBox.addArrangedSubview(padded(row))
        }
    }

    /// 按风格标签多几行（摇滚/电子/爵士/民谣/说唱）
    private func loadTagRows() {
        let tags = ["摇滚", "电子", "爵士", "民谣", "说唱"]
        for (i, tag) in tags.enumerated() {
            Task { @MainActor in
                let ps = await V1NetEaseService.shared.playlists(cat: tag, limit: 4)
                guard !ps.isEmpty else { self.batchSkip(); return }
                let head = UILabel()
                head.text = tag
                head.font = .systemFont(ofSize: 20, weight: .bold)
                head.textColor = .label
                let box = UIStackView()
                box.tag = 60 + i
                box.axis = .vertical; box.spacing = 10
                box.addArrangedSubview(self.padded(head))
                box.addArrangedSubview(self.grid(Array(ps.prefix(4))))
                self.insertSection(box)
            }
        }
    }

    private func loadCities() {
        Task { @MainActor in
            // 区域歌单：网易云按语种标签取（华语/欧美/日语/韩语/粤语），不再关键词搜
            let regions = ["华语", "欧美", "日语", "韩语", "粤语"]
            var items: [(String, [String: Any])] = []
            for r0 in regions {
                let ps = await V1NetEaseService.shared.playlists(cat: r0, limit: 1)
                if let f = ps.first { items.append((r0, f)) }
            }
            guard !items.isEmpty else { self.batchSkip(); return }
            let head = UILabel()
            head.text = "区域热门"
            head.font = .systemFont(ofSize: 20, weight: .bold)
            head.textColor = .label
            let boxC = UIStackView()
            boxC.tag = 50
            boxC.axis = .vertical; boxC.spacing = 10
            boxC.addArrangedSubview(padded(head))
            let row = V1SnapScrollView()
            row.step = 160 + 12
            let inner = UIStackView()
            inner.axis = .horizontal
            inner.spacing = 12
            inner.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(inner)
            row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
            for (city, sp) in items {
                let card = UIControl()
                card.translatesAutoresizingMaskIntoConstraints = false
                card.layer.cornerRadius = 10
                card.clipsToBounds = true
                let hue = CGFloat(abs(city.hashValue % 360)) / 360
                let g = CAGradientLayer()
                g.colors = [UIColor(hue: hue, saturation: 0.55, brightness: 0.9, alpha: 1).cgColor,
                            UIColor(hue: hue, saturation: 0.7, brightness: 0.55, alpha: 1).cgColor]
                g.frame = CGRect(x: 0, y: 0, width: 160, height: 160)
                card.layer.addSublayer(g)
                let ct = UILabel()
                ct.text = city
                ct.font = .systemFont(ofSize: 26, weight: .bold)
                ct.textColor = .label
                ct.translatesAutoresizingMaskIntoConstraints = false
                let sub = UILabel()
                sub.text = (sp["name"] as? String) ?? "热门歌曲"
                sub.font = .systemFont(ofSize: 11)
                sub.textColor = .label.withAlphaComponent(0.85)
                sub.numberOfLines = 1
                sub.lineBreakMode = .byTruncatingTail
                sub.translatesAutoresizingMaskIntoConstraints = false
                card.addSubview(ct); card.addSubview(sub)
                NSLayoutConstraint.activate([
                    card.widthAnchor.constraint(equalToConstant: 160),
                    card.heightAnchor.constraint(equalToConstant: 160),
                    ct.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
                    ct.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
                    sub.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
                    sub.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
                    sub.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
                ])
                let id = (sp["id"] as? String) ?? ""
                card.addAction(UIAction { [weak self, weak card] _ in
                    guard let self else { return }
                    if id.hasPrefix("wy:") {
                        var si = ShelfItem(kind: .playlist, id: id, title: (sp["name"] as? String) ?? city,
                                           subtitle: (sp["creator"] as? String) ?? city,
                                           artwork: (sp["pic"] as? String) ?? "")
                        si.raw = sp
                        V1NativeZoom.push(V1PlaylistDetailController(item: si), on: self.navigationController,
                                          source: { [weak card] in card })
                        return
                    }
                    let vc = V1KugouSpecialController(specialId: id, name: city + " 热门", pic: "")
                    V1NativeZoom.push(vc, on: self.navigationController, source: { [weak card] in card })
                }, for: .touchUpInside)
                inner.addArrangedSubview(card)
            }
            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: 160),
                inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
                inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
                inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
                inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
                inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
            ])
            boxC.addArrangedSubview(row)
            self.insertSection(boxC)
        }
    }

    private func loadSpecials() {
        Task { @MainActor in
            let list = await KugouService.shared.ranks(limit: 10)
            guard !list.isEmpty else { self.batchSkip(); return }
            let head = UILabel()
            head.text = "精选歌单"
            head.font = .systemFont(ofSize: 20, weight: .bold)
            head.textColor = .label
            let box = UIStackView()
            box.tag = 40
            box.axis = .vertical; box.spacing = 10
            box.addArrangedSubview(padded(head))
            box.addArrangedSubview(grid(Array(list.prefix(6))))
            self.insertSection(box)
        }
    }

    private func insertSection(_ v: UIView) {
        if batchPending > 0 {
            batchBuffer.append(v)
            batchPending -= 1
            if batchPending == 0 { flushBatch() }
            return
        }
        insertSectionNow(v)
    }

    private func insertSectionNow(_ v: UIView) {
        // 固定顺序：为你发现(10) → 新歌精选(20) → 新近发布(30) → 精选歌单(40) → 区域热门(50) → 风格行(60+) → 探索更多(999)
        let order = v.tag == 0 ? 900 : v.tag
        if let idx = stack.arrangedSubviews.firstIndex(where: { sv in
            let t = sv.tag
            return t == 999 || (t > 0 && t > order)
        }) {
            stack.insertArrangedSubview(v, at: idx)
        } else {
            stack.addArrangedSubview(v)
        }
    }

    private func padded(_ v: UIView) -> UIView {
        let b = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        b.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: b.leadingAnchor, constant: 20),
            v.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: -20),
            v.topAnchor.constraint(equalTo: b.topAnchor),
            v.bottomAnchor.constraint(equalTo: b.bottomAnchor),
        ])
        return b
    }

    private func newRow(_ songs: [[String: Any]]) -> UIView {
        let row = V1SnapScrollView()
        row.step = 140 + 12
        let inner = UIStackView()
        inner.axis = .horizontal
        inner.spacing = 12
        inner.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(inner)
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        for s in songs {
            let card = UIControl()
            card.translatesAutoresizingMaskIntoConstraints = false
            let cover = UIImageView()
            cover.backgroundColor = UIColor.secondarySystemFill
            cover.layer.cornerRadius = 8
            cover.clipsToBounds = true
            cover.contentMode = .scaleAspectFill
            cover.translatesAutoresizingMaskIntoConstraints = false
            V1ImageCache.shared.load((s["cover"] as? String) ?? "", into: cover)
            let t = UILabel()
            t.text = (s["title"] as? String) ?? ""
            t.font = .systemFont(ofSize: 13, weight: .medium)
            t.textColor = .label
            t.lineBreakMode = .byTruncatingTail
            t.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(cover); card.addSubview(t)
            NSLayoutConstraint.activate([
                card.widthAnchor.constraint(equalToConstant: 140),
                cover.topAnchor.constraint(equalTo: card.topAnchor),
                cover.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                cover.widthAnchor.constraint(equalToConstant: 140),
                cover.heightAnchor.constraint(equalToConstant: 140),
                t.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 6),
                t.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                t.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            ])
            card.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                V1PendingSong.shared.song = s
                V1PendingSong.shared.queue = songs
                V1Nav.rootTab(from: self)?.playPendingInBackground()
            }, for: .touchUpInside)
            inner.addArrangedSubview(card)
        }
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 170),
            inner.topAnchor.constraint(equalTo: row.contentLayoutGuide.topAnchor),
            inner.bottomAnchor.constraint(equalTo: row.contentLayoutGuide.bottomAnchor),
            inner.leadingAnchor.constraint(equalTo: row.contentLayoutGuide.leadingAnchor),
            inner.trailingAnchor.constraint(equalTo: row.contentLayoutGuide.trailingAnchor),
            inner.heightAnchor.constraint(equalTo: row.frameLayoutGuide.heightAnchor),
        ])
        return row
    }

    private func grid(_ specials: [[String: Any]]) -> UIView {
        let box = UIStackView()
        box.axis = .horizontal
        box.distribution = .fillEqually
        box.spacing = 12
        for i in stride(from: 0, to: min(4, specials.count), by: 2) {
            let col = UIStackView()
            col.axis = .vertical
            col.spacing = 12
            for j in i..<min(i+2, specials.count) {
                col.addArrangedSubview(specialCard(specials[j]))
            }
            box.addArrangedSubview(col)
        }
        return padded(box)
    }

    private func specialCard(_ sp: [String: Any]) -> UIView {
        let card = UIControl()
        card.translatesAutoresizingMaskIntoConstraints = false
        let cover = UIImageView()
        cover.backgroundColor = UIColor.secondarySystemFill
        cover.layer.cornerRadius = 8
        cover.clipsToBounds = true
        cover.contentMode = .scaleAspectFill
        cover.translatesAutoresizingMaskIntoConstraints = false
        V1ImageCache.shared.load((sp["pic"] as? String) ?? "", into: cover)
        let t = UILabel()
        t.text = (sp["name"] as? String) ?? ""
        t.font = .systemFont(ofSize: 13, weight: .medium)
        t.textColor = .label
        t.numberOfLines = 2
        t.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cover); card.addSubview(t)
        NSLayoutConstraint.activate([
            cover.topAnchor.constraint(equalTo: card.topAnchor),
            cover.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            cover.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            cover.heightAnchor.constraint(equalTo: cover.widthAnchor),
            t.topAnchor.constraint(equalTo: cover.bottomAnchor, constant: 6),
            t.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            t.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            t.bottomAnchor.constraint(equalTo: card.bottomAnchor),
        ])
        card.addAction(UIAction { [weak self, weak cover] _ in
            guard let self, let id = sp["id"] as? String else { return }
            if id.hasPrefix("wy:") {
                var si = ShelfItem(kind: .playlist, id: id, title: (sp["name"] as? String) ?? "",
                                   subtitle: "", artwork: (sp["pic"] as? String) ?? "")
                si.raw = sp
                V1NativeZoom.push(V1PlaylistDetailController(item: si), on: self.navigationController,
                                  source: { [weak cover] in cover })
                return
            }
            let vc = V1KugouSpecialController(specialId: id, name: (sp["name"] as? String) ?? "", pic: (sp["pic"] as? String) ?? "")
            V1NativeZoom.push(vc, on: self.navigationController, source: { [weak cover] in cover })
        }, for: .touchUpInside)
        return card
    }
}

/// 分类浏览页（按风格 / 年代 / 心情 / 全球 / 排行榜）
/// 分类页横向行：滚动结束按卡片步长吸附（左对齐），末端最后一张右对齐
final class V1CatRowScroll: UIScrollView, UIScrollViewDelegate {
    var step: CGFloat = 0
    var sideInset: CGFloat = 20
    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        decelerationRate = .fast
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
    }
    required init?(coder: NSCoder) { fatalError() }

    func scrollViewWillEndDragging(_ sv: UIScrollView, withVelocity v: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard step > 0 else { return }
        let maxX = max(0, sv.contentSize.width - sv.bounds.width)
        var x = targetContentOffset.pointee.x
        let idx = ((x + sideInset) / step).rounded()
        x = idx * step - sideInset
        if x >= maxX - step * 0.5 { x = maxX }
        x = max(0, min(maxX, x))
        targetContentOffset.pointee.x = x
    }
}

final class V1RowSnapDelegate: NSObject, UIScrollViewDelegate {
    var step: CGFloat = 0
    func scrollViewWillEndDragging(_ sv: UIScrollView, withVelocity v: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard step > 0 else { return }
        let minX = -sv.contentInset.left
        let maxX = max(minX, sv.contentSize.width + sv.contentInset.right - sv.bounds.width)
        var x = targetContentOffset.pointee.x
        let idx = (x / step).rounded()
        x = idx * step
        if x >= maxX - step * 0.5 { x = maxX }
        targetContentOffset.pointee.x = max(minX, min(maxX, x))
    }
}

struct V1CatItem {
    enum Kind { case album, playlist, artist, song }
    let kind: Kind
    let title: String
    let sub: String
    let img: String
    let raw: [String: Any]
}

/// 语言类分类的脚本过滤（C-Pop 只留中文歌，J-Pop 留日文，K-Pop 留韩文）
func v1CategoryScriptOK(_ kw: String, title: String, artist: String) -> Bool {
    let text = title + " " + artist
    let scalars = text.unicodeScalars
    let hasCJK = scalars.contains { (0x4E00...0x9FFF).contains($0.value) }
    let hasKana = scalars.contains { (0x3040...0x30FF).contains($0.value) }
    let hasHangul = scalars.contains { (0xAC00...0xD7AF).contains($0.value) || (0x1100...0x11FF).contains($0.value) }
    switch kw {
    case "C-Pop", "国语流行", "粤语流行":
        return hasCJK && !hasKana
    case "J-Pop", "日本动漫音乐":
        return hasKana
    case "K-Pop":
        return hasHangul
    default:
        return true
    }
}

func v1OpenCatItem(_ it: V1CatItem, from host: UIViewController, source: (() -> UIView?)? = nil) {
    func push(_ vc: UIViewController) {
        guard let nav = host.navigationController else { host.present(vc, animated: true); return }
        nav.preferredTransition = nil
        if let source, V1NativeZoom.isAvailable {
            V1NativeZoom.push(vc, on: nav, source: source)   // 小卡片：带封面 zoom 展开
        } else {
            nav.pushViewController(vc, animated: true)
        }
        nav.setNavigationBarHidden(false, animated: false)
        (host.tabBarController as? V1RootController)?.bringGlassChromeToFront()
    }
    switch it.kind {
    case .album, .playlist:
        // 用我们自己做的那套歌单/专辑详情页（V1PlaylistDetailController），不是酷狗的旧页面
        var si = ShelfItem(kind: it.kind == .album ? .album : .playlist,
                           id: (it.raw["id"] as? String) ?? "",
                           title: it.title, subtitle: it.sub, artwork: it.img)
        si.raw = it.raw
        push(V1PlaylistDetailController(item: si))
    case .artist:
        let aid = (it.raw["id"] as? String) ?? ""
        if aid.hasPrefix("wyArtist:") {
            // 网易云标签派生的艺人只有名字 → 用酷狗精确同名找歌手 ID 再进我们的歌手页
            Task { @MainActor in
                let rows = await KugouService.shared.searchArtists(keyword: it.title)
                let a = rows.first(where: { (($0["name"] as? String) ?? "") == it.title }) ?? rows.first
                if let id = a?["id"] as? String, !id.isEmpty {
                    push(V1ArtistController(artistId: id, name: it.title, pic: (a?["pic"] as? String) ?? ""))
                } else {
                    V1Toast.show("找不到这位歌手")
                }
            }
        } else {
            push(V1ArtistController(artistId: aid, name: it.title, pic: it.img))
        }
    case .song:
        let norm = V1SongNorm.norm(it.raw)
        V1PendingSong.shared.song = norm
        V1PendingSong.shared.queue = [norm]
        V1Nav.rootTab(from: host)?.playPendingInBackground()
    }
}

/// 分类页（搜索页分类卡进入）：大卡 → 主题专辑 → 主题歌单 → 该主题新歌 → 新发布专辑 → 精选艺人
final class V1CategoryController: UIViewController {
    private let keyword: String
    private let navTitle: String
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let back = V1GlassBackButton()
    private let moreBtn = V1GlassEllipsisButton()
    private let bigTitleLabel = UILabel()

    init(title: String, keyword: String) {
        self.navTitle = title
        self.keyword = keyword
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .default }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        navigationController?.setNavigationBarHidden(true, animated: false)
        navigationItem.hidesBackButton = true
        if #available(iOS 16.0, *) { navigationItem.backButtonDisplayMode = .minimal }
        back.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(back)
        V1Nav.enableEdgeSwipe(self)
        moreBtn.menu = UIMenu(children: [
            UIAction(title: "重新加载", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.reloadContent()
            }
        ])
        moreBtn.showsMenuAsPrimaryAction = true
        view.addSubview(moreBtn)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)
        stack.axis = .vertical
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.widthAnchor.constraint(equalToConstant: 40),
            back.heightAnchor.constraint(equalToConstant: 40),
            moreBtn.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            moreBtn.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            moreBtn.widthAnchor.constraint(equalToConstant: 40),
            moreBtn.heightAnchor.constraint(equalToConstant: 40),
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 28),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -140),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        // 页面顶部主标题（大号，AM 分类页那样）
        bigTitleLabel.text = navTitle
        bigTitleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        bigTitleLabel.textColor = .label
        stack.addArrangedSubview(largeTitleBox(bigTitleLabel))
        Task { @MainActor in await load() }
        // 质检用：-v1-catscroll=<y> 打开后滚到指定位置（截图看新歌栏用）
        if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-catscroll=") }),
           let y = Double(a.replacingOccurrences(of: "-v1-catscroll=", with: "")) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                self?.scroll.setContentOffset(CGPoint(x: 0, y: CGFloat(y)), animated: false)
            }
        }
    }

    private func reloadContent() {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        stack.addArrangedSubview(largeTitleBox(bigTitleLabel))
        Task { @MainActor in await load() }
    }

    private func largeTitleBox(_ l: UILabel) -> UIView {
        let b = UIView()
        l.translatesAutoresizingMaskIntoConstraints = false
        b.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: b.leadingAnchor, constant: 20),
            l.trailingAnchor.constraint(lessThanOrEqualTo: b.trailingAnchor, constant: -20),
            l.topAnchor.constraint(equalTo: b.topAnchor, constant: 6),
            l.bottomAnchor.constraint(equalTo: b.bottomAnchor),
        ])
        return b
    }

    private func load() async {
        // 分类页不再用关键词搜索：全部来自网易云「标签」数据
        var albumsRaw: [[String: Any]] = []
        var specialsRaw: [[String: Any]] = []
        var songsRaw: [[String: Any]] = []
        var artistsRaw: [[String: Any]] = []
        if let tag = V1NeTags.tag(for: keyword) {
            async let nePlA = V1NetEaseService.shared.playlists(cat: tag, limit: 30)
            async let neSgA = V1NetEaseService.shared.newSongs(area: 0, limit: 60)
            let nePls = await nePlA
            let neSongsAll = await neSgA
            specialsRaw = nePls
            if !nePls.isEmpty {
                var allTracks: [[String: Any]] = []
                for p0 in nePls.prefix(4) {
                    let pid = (p0["id"] as? String) ?? ""
                    if pid.isEmpty { continue }
                    allTracks += await V1NetEaseService.shared.playlistTracks(id: pid, limit: 30)
                }
                var seenAlb = Set<String>()
                var seenAr = Set<String>()
                for t0 in allTracks {
                    let id = (t0["albumId"] as? String) ?? ""
                    let nm = (t0["album"] as? String) ?? ""
                    let ar = (t0["artist"] as? String) ?? ""
                    let cv = (t0["cover"] as? String) ?? ""
                    if !id.isEmpty, !nm.isEmpty, id != "0", seenAlb.insert(id).inserted {
                        albumsRaw.append(["id": "wy:" + id, "name": nm, "artist": ar, "pic": cv])
                    }
                    if !ar.isEmpty, seenAr.insert(ar).inserted {
                        artistsRaw.append(["id": "wyArtist:" + ar, "name": ar, "pic": ""])
                    }
                }
            }
            songsRaw = neSongsAll.filter {
                v1CategoryScriptOK(keyword, title: ($0["name"] as? String) ?? "", artist: ($0["artist"] as? String) ?? "")
            }
        }
        let albums = albumsRaw.filter {
            !(($0["name"] as? String) ?? "").isEmpty &&
            v1CategoryScriptOK(keyword, title: ($0["name"] as? String) ?? "", artist: ($0["artist"] as? String) ?? "")
        }
        let specials = specialsRaw.filter {
            v1CategoryScriptOK(keyword, title: ($0["name"] as? String) ?? "", artist: "")
        }
        let songs = songsRaw.map { V1SongNorm.norm($0) }.filter {
            v1CategoryScriptOK(keyword, title: V1LibraryData.title($0), artist: V1LibraryData.artist($0))
        }
        let artists = artistsRaw.filter {
            v1CategoryScriptOK(keyword, title: ($0["name"] as? String) ?? "", artist: "")
        }
        func albumItem(_ a: [String: Any]) -> V1CatItem {
            V1CatItem(kind: .album, title: (a["name"] as? String) ?? "",
                      sub: (a["artist"] as? String) ?? "", img: (a["pic"] as? String) ?? "", raw: a)
        }
        func plItem(_ sp: [String: Any]) -> V1CatItem {
            V1CatItem(kind: .playlist, title: (sp["name"] as? String) ?? "",
                      sub: "", img: (sp["pic"] as? String) ?? "", raw: sp)
        }
        func songItem(_ s: [String: Any]) -> V1CatItem {
            V1CatItem(kind: .song, title: V1LibraryData.title(s), sub: V1LibraryData.artist(s),
                      img: V1LibraryData.cover(s), raw: s)
        }
        func artistItem(_ a: [String: Any]) -> V1CatItem {
            V1CatItem(kind: .artist, title: (a["name"] as? String) ?? "", sub: "",
                      img: (a["pic"] as? String) ?? "", raw: a)
        }
        // 1) 大卡：最新精选专辑 / 新精选歌单 / 新热点专辑 / 新热点歌单
        var bigs: [(V1CatItem, String)] = []
        if let a = albums.first { bigs.append((albumItem(a), "最新精选专辑")) }
        if let sp = specials.first { bigs.append((plItem(sp), "新精选歌单")) }
        if albums.count > 1 { bigs.append((albumItem(albums[1]), "新热点专辑")) }
        if specials.count > 1 { bigs.append((plItem(specials[1]), "新热点歌单")) }
        if !bigs.isEmpty {
            stack.addArrangedSubview(hScroll(height: 254, step: 350 + 12) { row in
                for (it, eyebrow) in bigs { row.addArrangedSubview(bigCard(it, eyebrow: eyebrow, w: 350)) }
            })
        }
        // 2) 主题专辑推荐（2 行小卡）
        let recAlbums = Array(albums.dropFirst(2).prefix(24))
        if !recAlbums.isEmpty {
            addSection("\(navTitle) · 专辑推荐", items: recAlbums.map(albumItem), small: true)
        }
        // 3) 主题歌单（2 行）
        let recPls = Array(specials.dropFirst(2).prefix(24))
        if !recPls.isEmpty {
            addSection("\(navTitle) · 歌单", items: recPls.map(plItem), small: true)
        }
        // 4) 该主题新歌（4 行）
        if !songs.isEmpty {
            addSongSection("\(navTitle) · 新歌", songs: songs.map(songItem))
        }
        // 5) 主题类新发布专辑
        let newAlbums = Array(albums.dropFirst(12).prefix(24))
        if !newAlbums.isEmpty {
            addSection("\(navTitle) · 新发布专辑", items: newAlbums.map(albumItem), small: true)
        }
        // 6) 精选艺人
        if !artists.isEmpty {
            addArtistSection(artists.map(artistItem), title: "\(navTitle) · 精选艺人")
        }
    }

    private func addSection(_ title: String, items: [V1CatItem], small: Bool) {
        let head = sectionHead(title) { [weak self] in
            guard let self else { return }
            let vc = V1CategoryGridController(title: title, items: items)
            V1NativeZoom.push(vc, on: self.navigationController, source: nil)
        }
        stack.addArrangedSubview(inset(head))
        let w: CGFloat = 170
        let h: CGFloat = 170 + 70   // 封面 170 + 两行标题 + 一行副标题，不再截底
        // 两行、每行都能左右滚（奇偶各一行）；总量 12-50 首，不铺满整页
        let capped = Array(items.prefix(50))
        let rows: [[V1CatItem]] = [
            capped.enumerated().filter { $0.offset % 2 == 0 }.map { $0.element },
            capped.enumerated().filter { $0.offset % 2 == 1 }.map { $0.element },
        ]
        for rowItems in rows where !rowItems.isEmpty {
            stack.addArrangedSubview(hScroll(height: h, step: w + 12) { row in
                for it in rowItems { row.addArrangedSubview(smallCard(it, w: w)) }
            })
        }
    }

    private func addSongSection(_ title: String, songs: [V1CatItem]) {
        let head = sectionHead(title) { [weak self] in
            guard let self else { return }
            let vc = V1CategoryGridController(title: title, items: songs)
            V1NativeZoom.push(vc, on: self.navigationController, source: nil)
        }
        stack.addArrangedSubview(inset(head))
        // 标准：每列 4 行，左右滑动切换下一列（像 AM 的「新歌」）
        let capped = Array(songs.prefix(24))
        guard !capped.isEmpty else { return }
        let cols: [[V1CatItem]] = stride(from: 0, to: capped.count, by: 4).map {
            Array(capped[$0..<min($0 + 4, capped.count)])
        }
        stack.addArrangedSubview(hScroll(height: 4 * 64, step: 340 + 12) { row in
            for colItems in cols {
                let col = UIStackView()
                col.axis = .vertical
                col.spacing = 0
                for it in colItems { col.addArrangedSubview(songRow(it)) }
                row.addArrangedSubview(col)
            }
        })
    }

    private func addArtistSection(_ artists: [V1CatItem], title: String) {
        let head = sectionHead(title) { [weak self] in
            guard let self else { return }
            let vc = V1ArtistListController(title: title, artists: artists)
            V1NativeZoom.push(vc, on: self.navigationController, source: nil)
        }
        stack.addArrangedSubview(inset(head))
        stack.addArrangedSubview(hScroll(height: 150, step: 108 + 12 + 12) { row in
            for it in artists.prefix(14) { row.addArrangedSubview(artistCard(it)) }
        })
    }

    private func sectionHead(_ title: String, more: @escaping () -> Void) -> UIView {
        let c = UIControl()
        let l = UILabel()
        l.text = title
        l.font = .systemFont(ofSize: 20, weight: .bold)
        l.textColor = .label
        let chev = UIImageView(image: UIImage(systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)))
        chev.tintColor = UIColor.secondaryLabel
        let s = UIStackView(arrangedSubviews: [l, chev])
        s.axis = .horizontal; s.alignment = .center; s.spacing = 6
        s.translatesAutoresizingMaskIntoConstraints = false
        s.isUserInteractionEnabled = false
        c.addSubview(s)
        NSLayoutConstraint.activate([
            s.leadingAnchor.constraint(equalTo: c.leadingAnchor), s.topAnchor.constraint(equalTo: c.topAnchor),
            s.bottomAnchor.constraint(equalTo: c.bottomAnchor), s.trailingAnchor.constraint(lessThanOrEqualTo: c.trailingAnchor),
            c.heightAnchor.constraint(equalToConstant: 30),
        ])
        c.addAction(UIAction { _ in more() }, for: .touchUpInside)
        return c
    }

    private func inset(_ v: UIView) -> UIView {
        let b = UIView()
        v.translatesAutoresizingMaskIntoConstraints = false
        b.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: b.leadingAnchor, constant: 20),
            v.trailingAnchor.constraint(equalTo: b.trailingAnchor, constant: -16),
            v.topAnchor.constraint(equalTo: b.topAnchor), v.bottomAnchor.constraint(equalTo: b.bottomAnchor),
        ])
        return b
    }

    private func hScroll(height: CGFloat, step: CGFloat, _ build: (UIStackView) -> Void) -> UIView {
        let sv = V1CatRowScroll()
        sv.step = step
        sv.translatesAutoresizingMaskIntoConstraints = false
        let row = UIStackView()
        row.axis = .horizontal
        row.alignment = .top
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        sv.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: sv.contentLayoutGuide.leadingAnchor, constant: 20),
            row.trailingAnchor.constraint(equalTo: sv.contentLayoutGuide.trailingAnchor, constant: -20),
            row.topAnchor.constraint(equalTo: sv.contentLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: sv.contentLayoutGuide.bottomAnchor),
            row.heightAnchor.constraint(equalTo: sv.frameLayoutGuide.heightAnchor),
            sv.heightAnchor.constraint(equalToConstant: height),
        ])
        build(row)
        return sv
    }

    private func bigCard(_ it: V1CatItem, eyebrow: String, w: CGFloat) -> UIView {
        let c = UIControl()
        c.translatesAutoresizingMaskIntoConstraints = false
        let box = UIStackView()
        box.axis = .vertical
        box.spacing = 4
        box.translatesAutoresizingMaskIntoConstraints = false
        box.isUserInteractionEnabled = false
        c.addSubview(box)
        let e = UILabel()
        e.text = eyebrow
        e.font = .systemFont(ofSize: 12, weight: .semibold)
        e.textColor = UIColor.secondaryLabel
        e.numberOfLines = 1
        let t = UILabel()
        t.text = it.title
        t.font = .systemFont(ofSize: 22, weight: .bold)
        t.textColor = .label
        t.numberOfLines = 1
        t.lineBreakMode = .byTruncatingTail
        let s = UILabel()
        s.text = it.sub
        s.font = .systemFont(ofSize: 17)
        s.textColor = UIColor.secondaryLabel
        s.numberOfLines = 1
        let img = UIImageView()
        img.backgroundColor = UIColor.secondarySystemFill
        img.layer.cornerRadius = 10; img.clipsToBounds = true; img.contentMode = .scaleAspectFill
        img.translatesAutoresizingMaskIntoConstraints = false
        V1ImageCache.shared.load(it.img, into: img)
        box.addArrangedSubview(e); box.addArrangedSubview(t); box.addArrangedSubview(s); box.addArrangedSubview(img)
        // 固定每行高度：即使没有副标题/描述也占位，保证相邻大卡的文字块等高、封面落在同一条线上
        NSLayoutConstraint.activate([
            box.leadingAnchor.constraint(equalTo: c.leadingAnchor), box.trailingAnchor.constraint(equalTo: c.trailingAnchor),
            box.topAnchor.constraint(equalTo: c.topAnchor), box.bottomAnchor.constraint(lessThanOrEqualTo: c.bottomAnchor),
            img.widthAnchor.constraint(equalToConstant: w), img.heightAnchor.constraint(equalToConstant: 172),
            c.widthAnchor.constraint(equalToConstant: w),
            e.heightAnchor.constraint(equalToConstant: 16),
            t.heightAnchor.constraint(equalToConstant: 27),
            s.heightAnchor.constraint(equalToConstant: 22),
        ])
        c.addAction(UIAction { [weak self, weak img] _ in
            if let self { v1OpenCatItem(it, from: self, source: { img }) }
        }, for: .touchUpInside)
        return c
    }

    private func smallCard(_ it: V1CatItem, w: CGFloat) -> UIView {
        let c = UIControl()
        c.translatesAutoresizingMaskIntoConstraints = false
        let img = UIImageView()
        img.backgroundColor = UIColor.secondarySystemFill
        img.layer.cornerRadius = 8; img.clipsToBounds = true; img.contentMode = .scaleAspectFill
        img.translatesAutoresizingMaskIntoConstraints = false
        V1ImageCache.shared.load(it.img, into: img)
        let t = UILabel()
        t.text = it.title; t.font = .systemFont(ofSize: 15, weight: .medium); t.textColor = .label
        t.numberOfLines = 1
        t.lineBreakMode = .byTruncatingTail
        let s = UILabel()
        s.text = it.sub; s.font = .systemFont(ofSize: 13); s.textColor = UIColor.secondaryLabel
        s.numberOfLines = 1
        s.isHidden = it.sub.isEmpty
        let col = UIStackView(arrangedSubviews: [img, t, s])
        col.axis = .vertical; col.spacing = 4
        col.translatesAutoresizingMaskIntoConstraints = false
        col.isUserInteractionEnabled = false
        c.addSubview(col)
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: c.leadingAnchor), col.trailingAnchor.constraint(equalTo: c.trailingAnchor),
            col.topAnchor.constraint(equalTo: c.topAnchor), col.bottomAnchor.constraint(lessThanOrEqualTo: c.bottomAnchor),
            img.widthAnchor.constraint(equalToConstant: w), img.heightAnchor.constraint(equalToConstant: w),
            c.widthAnchor.constraint(equalToConstant: w),
        ])
        c.addAction(UIAction { [weak self, weak img] _ in
            if let self { v1OpenCatItem(it, from: self, source: { img }) }
        }, for: .touchUpInside)
        return c
    }

    private func songRow(_ it: V1CatItem) -> UIControl {
        let c = UIControl()
        c.translatesAutoresizingMaskIntoConstraints = false
        let img = UIImageView()
        img.backgroundColor = UIColor.secondarySystemFill
        img.layer.cornerRadius = 6; img.clipsToBounds = true; img.contentMode = .scaleAspectFill
        img.translatesAutoresizingMaskIntoConstraints = false
        V1ImageCache.shared.load(it.img, into: img)
        let t = UILabel()
        t.text = it.title; t.font = .systemFont(ofSize: 16); t.textColor = .label; t.lineBreakMode = .byTruncatingTail
        let s = UILabel()
        s.text = it.sub; s.font = .systemFont(ofSize: 13); s.textColor = UIColor.secondaryLabel; s.lineBreakMode = .byTruncatingTail
        let col = UIStackView(arrangedSubviews: [t, s]); col.axis = .vertical; col.spacing = 2
        col.translatesAutoresizingMaskIntoConstraints = false
        col.isUserInteractionEnabled = false
        c.addSubview(img); c.addSubview(col)
        let more = UIButton(type: .system)
        more.setImage(UIImage(systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        more.tintColor = UIColor.secondaryLabel
        more.translatesAutoresizingMaskIntoConstraints = false
        let fav = V1SongContextMenu.isFavorite(it.raw)
        let favStar = UIImageView(image: UIImage(systemName: "star.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)))
        favStar.tintColor = UIColor.secondaryLabel
        favStar.isHidden = !fav
        favStar.image?.accessibilityIdentifier = "favstar"
        favStar.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(favStar)
        more.menu = V1SongContextMenu.menu(for: it.raw, host: self, onChanged: { [weak c] in
            // 菜单改完喜爱后同步这一行的★
            guard let c else { return }
            c.subviews.compactMap { $0 as? UIImageView }.first(where: { $0.image?.accessibilityIdentifier == "favstar" })?.isHidden = !V1SongContextMenu.isFavorite(it.raw)
        })
        more.showsMenuAsPrimaryAction = true
        c.addSubview(more)
        NSLayoutConstraint.activate([
            img.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 0),
            img.centerYAnchor.constraint(equalTo: c.centerYAnchor), img.widthAnchor.constraint(equalToConstant: 48), img.heightAnchor.constraint(equalToConstant: 48),
            col.leadingAnchor.constraint(equalTo: img.trailingAnchor, constant: 12), col.trailingAnchor.constraint(equalTo: favStar.leadingAnchor, constant: -6),
            more.centerYAnchor.constraint(equalTo: c.centerYAnchor), more.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -12),
            more.widthAnchor.constraint(equalToConstant: 32), more.heightAnchor.constraint(equalToConstant: 40),
            favStar.centerYAnchor.constraint(equalTo: c.centerYAnchor), favStar.trailingAnchor.constraint(equalTo: more.leadingAnchor, constant: -4),
            favStar.widthAnchor.constraint(equalToConstant: 14), favStar.heightAnchor.constraint(equalToConstant: 14),
            col.centerYAnchor.constraint(equalTo: c.centerYAnchor),
            c.heightAnchor.constraint(equalToConstant: 64),
            c.widthAnchor.constraint(equalToConstant: 340),
        ])
        c.addAction(UIAction { [weak self] _ in if let self { v1OpenCatItem(it, from: self) } }, for: .touchUpInside)
        return c
    }

    private func artistCard(_ it: V1CatItem) -> UIControl {
        let c = UIControl()
        c.translatesAutoresizingMaskIntoConstraints = false
        let d: CGFloat = 108
        let img = UIImageView()
        img.backgroundColor = UIColor.secondarySystemFill
        img.layer.cornerRadius = d / 2; img.clipsToBounds = true; img.contentMode = .scaleAspectFill
        img.translatesAutoresizingMaskIntoConstraints = false
        V1ImageCache.shared.load(it.img, into: img)
        let l = UILabel()
        l.text = it.title; l.font = .systemFont(ofSize: 13); l.textColor = .label; l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(img); c.addSubview(l)
        NSLayoutConstraint.activate([
            img.topAnchor.constraint(equalTo: c.topAnchor), img.centerXAnchor.constraint(equalTo: c.centerXAnchor),
            img.widthAnchor.constraint(equalToConstant: d), img.heightAnchor.constraint(equalToConstant: d),
            l.topAnchor.constraint(equalTo: img.bottomAnchor, constant: 6), l.leadingAnchor.constraint(equalTo: c.leadingAnchor),
            l.trailingAnchor.constraint(equalTo: c.trailingAnchor), l.bottomAnchor.constraint(lessThanOrEqualTo: c.bottomAnchor),
            c.widthAnchor.constraint(equalToConstant: d + 12),
        ])
        c.addAction(UIAction { [weak self, weak img] _ in
            if let self { v1OpenCatItem(it, from: self, source: { img }) }
        }, for: .touchUpInside)
        return c
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }
}

/// 分类网格页（分类页里「主题专辑推荐 / 主题歌单 / 新歌 / 新发布专辑」箭头进入）
final class V1CategoryGridController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    private let titleText: String
    private let items: [V1CatItem]
    private var cv: UICollectionView!
    private let back = V1GlassBackButton()

    init(title: String, items: [V1CatItem]) {
        self.titleText = title
        self.items = items
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .default }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        navigationItem.hidesBackButton = true
        if #available(iOS 16.0, *) { navigationItem.backButtonDisplayMode = .minimal }
        let head = UILabel()
        head.text = titleText
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .label
        head.textAlignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(head)
        back.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(back)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            head.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            head.heightAnchor.constraint(equalToConstant: 40),
        ])
        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = 18
        layout.minimumInteritemSpacing = 12
        layout.sectionInset = UIEdgeInsets(top: 8, left: 20, bottom: 130, right: 20)
        cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.dataSource = self
        cv.delegate = self
        cv.register(V1CategoryGridCell.self, forCellWithReuseIdentifier: "cell")
        cv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(cv)
        NSLayoutConstraint.activate([
            cv.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            cv.leadingAnchor.constraint(equalTo: view.leadingAnchor), cv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            cv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.widthAnchor.constraint(equalToConstant: 40), back.heightAnchor.constraint(equalToConstant: 40),
        ])
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        view.viewWithTag(7001)?.frame = CGRect(x: 64, y: view.safeAreaInsets.top + 8, width: view.bounds.width - 128, height: 40)
    }
    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "cell", for: indexPath) as! V1CategoryGridCell
        cell.configure(items[indexPath.item])
        return cell
    }
    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        let usable = view.bounds.width - 40 - 12
        return CGSize(width: max(120, usable / 2), height: max(120, usable / 2) + 68)
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        let cell = collectionView.cellForItem(at: indexPath) as? V1CategoryGridCell
        let v = cell?.coverView
        v1OpenCatItem(items[indexPath.item], from: self, source: { v })
    }
}

final class V1CategoryGridCell: UICollectionViewCell {
    private let img = UIImageView()
    var coverView: UIView { img }
    private let titleLabel = UILabel()
    private let subLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        img.backgroundColor = UIColor.secondarySystemFill
        img.layer.cornerRadius = 8; img.clipsToBounds = true; img.contentMode = .scaleAspectFill
        titleLabel.font = .systemFont(ofSize: 14, weight: .medium); titleLabel.textColor = .label
        titleLabel.numberOfLines = 2
        subLabel.font = .systemFont(ofSize: 12); subLabel.textColor = UIColor.secondaryLabel
        subLabel.numberOfLines = 1
        let col = UIStackView(arrangedSubviews: [img, titleLabel, subLabel])
        col.axis = .vertical; col.spacing = 4
        col.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(col)
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: contentView.leadingAnchor), col.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            col.topAnchor.constraint(equalTo: contentView.topAnchor), col.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor),
        ])
        img.heightAnchor.constraint(equalTo: img.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ it: V1CatItem) {
        img.image = V1Placeholder.cover
        V1ImageCache.shared.load(it.img, into: img)
        titleLabel.text = it.title
        subLabel.text = it.sub
    }
}

/// 精选艺人列表页（第 6 栏箭头进入）：圆头像 + 名字 + 箭头 → 歌手页
final class V1ArtistListController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let titleText: String
    private let artists: [V1CatItem]
    private let table = UITableView(frame: .zero, style: .plain)
    private let back = V1GlassBackButton()

    init(title: String, artists: [V1CatItem]) {
        self.titleText = title
        self.artists = artists
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .default }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        navigationItem.hidesBackButton = true
        if #available(iOS 16.0, *) { navigationItem.backButtonDisplayMode = .minimal }
        let head = UILabel()
        head.text = titleText
        head.font = .systemFont(ofSize: 20, weight: .semibold)
        head.textColor = .label
        head.textAlignment = .center
        head.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(head)
        back.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(back)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            head.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            head.heightAnchor.constraint(equalToConstant: 40),
        ])
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = UIColor.secondarySystemFill
        table.separatorInset = UIEdgeInsets(top: 0, left: 96, bottom: 0, right: 20)
        table.rowHeight = 84
        table.contentInset.bottom = 130
        table.register(UITableViewCell.self, forCellReuseIdentifier: "a")
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor), table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.widthAnchor.constraint(equalToConstant: 40), back.heightAnchor.constraint(equalToConstant: 40),
        ])
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        view.viewWithTag(7001)?.frame = CGRect(x: 64, y: view.safeAreaInsets.top + 8, width: view.bounds.width - 128, height: 40)
    }
    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { artists.count }
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        cell.selectionStyle = .none
        cell.accessoryView = UIImageView(image: UIImage(systemName: "chevron.right",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
        cell.accessoryView?.tintColor = UIColor.secondaryLabel
        cell.contentView.subviews.forEach { $0.removeFromSuperview() }
        let it = artists[indexPath.row]
        let img = UIImageView(frame: CGRect(x: 20, y: 10, width: 64, height: 64))
        img.backgroundColor = UIColor.secondarySystemFill
        img.layer.cornerRadius = 32; img.clipsToBounds = true; img.contentMode = .scaleAspectFill
        V1ImageCache.shared.load(it.img, into: img)
        cell.contentView.addSubview(img)
        let l = UILabel(frame: CGRect(x: 96, y: 0, width: view.bounds.width - 150, height: 84))
        l.text = it.title; l.font = .systemFont(ofSize: 18); l.textColor = .label
        cell.contentView.addSubview(l)
        return cell
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        v1OpenCatItem(artists[indexPath.row], from: self)
    }
}

/// 行内「…」菜单（下载 / 插播 / 添加到播放列表 / 添加到我喜欢 / 查看制作人员）
enum V1SongContextMenu {
    static func isFavorite(_ song: [String: Any]) -> Bool {
        let sid = Bridge.songIdentity(song)
        let key = LibraryStore.matchKey(song)
        return LibraryStore.shared.favoriteSongs().contains { s in
            if !sid.isEmpty, Bridge.songIdentity(s) == sid { return true }
            return !key.isEmpty && LibraryStore.matchKey(s) == key
        }
    }

    /// 全 App 统一的歌曲菜单（歌单页 / 专辑页 / 分类页 / 搜索 共用）
    static func menu(for raw: [String: Any], host: UIViewController?, onChanged: (() -> Void)? = nil) -> UIMenu {
        let song = V1SongNorm.norm(raw)
        let fav = isFavorite(raw)
        func act(_ t: String, _ i: String, _ h: @escaping () -> Void) -> UIAction {
            UIAction(title: t, image: UIImage(systemName: i)) { _ in h() }
        }
        var items: [UIMenuElement] = []
        // 数组第一个 = 菜单最底部
        if let plName = LibraryStore.shared.meta(for: raw).playlists.first {
            let del = UIAction(title: "从资料库删除（\(plName)）", image: UIImage(systemName: "trash"),
                               attributes: .destructive) { [weak host] _ in
                guard let host else { return }
                let a = UIAlertController(title: "从资料库删除？",
                                          message: "会把这首歌从资料库和歌单里移除（已下载文件也删）",
                                          preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "删除", style: .destructive) { _ in
                    _ = LibraryStore.shared.removeSongFromLibrary(song)
                    onChanged?()
                })
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                host.present(a, animated: true)
            }
            items.append(del)
        }
        items.append(act("复制名称", "doc.on.doc") {
            let title = (song["title"] as? String) ?? (song["name"] as? String) ?? ""
            let artist = (song["artist"] as? String) ?? ""
            UIPasteboard.general.string = artist.isEmpty ? title : "\(title) - \(artist)"
        })
        items.append(act(fav ? "从我喜欢移除" : "添加到我喜欢", fav ? "star.slash" : "star") {
            _ = LibraryStore.shared.toggleFavorite(["song": song])
            V1Toast.show(fav ? "已从我喜欢移除" : "已添加到我喜欢")
            onChanged?()
        })
        items.append(act("下载", "arrow.down.circle") {
            let r = DownloadQueue.shared.add([["provider": song["provider"] ?? "kg",
                                               "quality": v1QualityPref(), "song": song]])
            V1Toast.show(((r["added"] as? Int) ?? 0) > 0 ? "已加入下载队列" : "已在下载队列里")
        })
        items.append(act("添加到播放列表", "text.badge.plus") {
            guard let host else { return }
            host.present(V1PlaylistPickerController(song: song), animated: true)
        })
        items.append(act("插播（下一首）", "text.insert") {
            guard let host else { return }
            V1Nav.rootTab(from: host)?.insertNext(song: song)
        })
        items.append(act("查看制作人员", "info.circle") {
            guard let host else { return }
            let a = UIAlertController(title: "制作人员",
                                      message: "歌曲：\(song["title"] ?? "")\n歌手：\(song["artist"] ?? "")\n专辑：\(song["album"] ?? "")",
                                      preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "好", style: .cancel))
            host.present(a, animated: true)
        })
        return UIMenu(children: items)
    }

    static func attach(to cell: UITableViewCell, song: [String: Any], host: UIViewController?) {
        let b = UIButton(type: .system)
        b.setImage(UIImage(systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)), for: .normal)
        b.tintColor = UIColor.secondaryLabel
        b.menu = menu(for: song, host: host)
        b.showsMenuAsPrimaryAction = true
        b.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(b)
        NSLayoutConstraint.activate([
            b.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -12),
            b.centerYAnchor.constraint(equalTo: cell.contentView.centerYAnchor),
            b.widthAnchor.constraint(equalToConstant: 36),
            b.heightAnchor.constraint(equalToConstant: 36),
        ])
    }
}

/// 榜单详情页
final class V1KugouRankController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private let rankId: String
    private let rankName: String
    private let pic: String
    private var rows: [[String: Any]] = []
    private let table = UITableView(frame: .zero, style: .plain)
    private let back = V1GlassBackButton()
    private let titleLabel = UILabel()

    init(rankId: String, name: String, pic: String = "") {
        self.rankId = rankId
        self.rankName = name
        self.pic = pic
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        navigationController?.setNavigationBarHidden(true, animated: false)
        titleLabel.text = rankName
        titleLabel.font = .systemFont(ofSize: 20, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.textAlignment = .center
        titleLabel.frame = CGRect(x: 64, y: 0, width: view.bounds.width - 128, height: 40)
        titleLabel.tag = 7001
        view.addSubview(titleLabel)
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.rowHeight = 62
        table.contentInset.bottom = 140
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        back.addTarget(self, action: #selector(goBack), for: .touchUpInside)
        view.addSubview(back)
        V1Nav.enableEdgeSwipe(self)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 56),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            back.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            back.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            back.widthAnchor.constraint(equalToConstant: 40),
            back.heightAnchor.constraint(equalToConstant: 40),
        ])
        Task { @MainActor in
            rows = await KugouService.shared.rankSongs(rankId: rankId, limit: 50)
                self.installHero()
        }
    }

    private var hero: V1PlaylistHeroView?

    private func installHero() {
        let h = V1PlaylistHeroView(frame: CGRect(x: 0, y: 0, width: view.bounds.width, height: 420))
        let addedKey = "v1.playlist.added"
        let added = Set(UserDefaults.standard.stringArray(forKey: addedKey) ?? []).contains(rankId)
        h.configure(pic: pic, title: rankName, subtitle: "酷狗音乐",
                    desc: "热播歌曲，每天更新", added: added, height: 420)
        h.onPlay = { [weak self] in self?.playAll(shuffle: false) }
        h.onShuffle = { [weak self] in self?.playAll(shuffle: true) }
        h.onPlus = { [weak self] in self?.addOrDownload(h) }
        table.tableHeaderView = h
        hero = h
    }

    private func addOrDownload(_ h: V1PlaylistHeroView) {
        guard !rows.isEmpty else { return }
        let addedKey = "v1.playlist.added"
        var added = Set(UserDefaults.standard.stringArray(forKey: addedKey) ?? [])
        if added.contains(rankId) {
            _ = DownloadQueue.shared.add(rows.map { ["provider": $0["provider"] ?? "kg", "quality": v1QualityPref(), "song": $0] })
            V1Toast.show("已加入下载队列")
            return
        }
        let list = LibraryStore.shared.playlistCreate(rankName)
        if let pid = list.first?["id"] as? String {
            _ = LibraryStore.shared.playlistAddMixed(plId: pid, paths: [], songs: rows)
        }
        added.insert(rankId)
        UserDefaults.standard.set(Array(added), forKey: addedKey)
        h.configure(pic: pic, title: rankName, subtitle: "酷狗音乐",
                    desc: "热播歌曲，每天更新", added: true, height: 420)
        V1Toast.show("已添加到资料库")
    }

    private func playAll(shuffle: Bool) {
        guard !rows.isEmpty else { return }
        let queue = shuffle ? rows.shuffled() : rows
        V1PendingSong.shared.song = queue[0]
        V1PendingSong.shared.queue = queue
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        view.viewWithTag(7001)?.frame.origin.y = view.safeAreaInsets.top + 8
    }

    @objc private func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 { nav.popViewController(animated: true) }
        else { dismiss(animated: true) }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = V1SearchRowCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        let s = rows[indexPath.row]
        cell.titleLabel.text = (s["title"] as? String) ?? ""
        cell.titleLabel.textColor = .label
        cell.detailLabel.text = (s["artist"] as? String) ?? ""
        cell.detailLabel.textColor = UIColor.secondaryLabel
        cell.cover.image = V1Placeholder.cover
        V1ImageCache.shared.load((s["cover"] as? String) ?? "", into: cell.cover)
        V1SongContextMenu.attach(to: cell, song: s, host: self)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        V1PendingSong.shared.song = rows[indexPath.row]
        V1PendingSong.shared.queue = rows
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }
}

/// 歌单/榜单页头图（AM 样式：大图 + 标题 + 随机/播放/加号）
final class V1PlaylistHeroView: UIView {
    var onPlay: (() -> Void)?
    var onShuffle: (() -> Void)?
    var onPlus: (() -> Void)?

    private let image = UIImageView()
    private let shade = UIView()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let descLabel = UILabel()
    private let shuffleBtn = V1GlassIconButton(symbol: "shuffle")
    private let playBtn = UIButton(type: .system)
    private let plusBtn = V1GlassIconButton(symbol: "plus")
    private var height: CGFloat = 420

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        image.contentMode = .scaleAspectFill
        image.clipsToBounds = true
        addSubview(image)
        let g = CAGradientLayer()
        g.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.75).cgColor]
        g.locations = [0.45, 1.0]
        layer.addSublayer(g)
        shade.backgroundColor = .clear
        addSubview(shade)

        titleLabel.font = .systemFont(ofSize: 30, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        subLabel.font = .systemFont(ofSize: 14)
        subLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        subLabel.textAlignment = .center
        descLabel.font = .systemFont(ofSize: 13)
        descLabel.textColor = UIColor.white.withAlphaComponent(0.75)
        descLabel.numberOfLines = 2
        descLabel.textAlignment = .center

        playBtn.backgroundColor = .white
        playBtn.setTitle("播放", for: .normal)
        playBtn.setTitleColor(.black, for: .normal)
        playBtn.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        playBtn.layer.cornerRadius = 24
        playBtn.addTarget(self, action: #selector(tapPlay), for: .touchUpInside)
        shuffleBtn.addTarget(self, action: #selector(tapShuffle), for: .touchUpInside)
        plusBtn.addTarget(self, action: #selector(tapPlus), for: .touchUpInside)

        [titleLabel, subLabel, descLabel, shuffleBtn, playBtn, plusBtn].forEach { addSubview($0) }
        for v in [titleLabel, subLabel, descLabel, shuffleBtn, playBtn, plusBtn] {
            v.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            playBtn.centerXAnchor.constraint(equalTo: centerXAnchor),
            playBtn.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -40),
            playBtn.widthAnchor.constraint(equalToConstant: 160),
            playBtn.heightAnchor.constraint(equalToConstant: 48),
            shuffleBtn.trailingAnchor.constraint(equalTo: playBtn.leadingAnchor, constant: -20),
            shuffleBtn.centerYAnchor.constraint(equalTo: playBtn.centerYAnchor),
            shuffleBtn.widthAnchor.constraint(equalToConstant: 48),
            shuffleBtn.heightAnchor.constraint(equalToConstant: 48),
            plusBtn.leadingAnchor.constraint(equalTo: playBtn.trailingAnchor, constant: 20),
            plusBtn.centerYAnchor.constraint(equalTo: playBtn.centerYAnchor),
            plusBtn.widthAnchor.constraint(equalToConstant: 48),
            plusBtn.heightAnchor.constraint(equalToConstant: 48),
            descLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            descLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            descLabel.bottomAnchor.constraint(equalTo: playBtn.topAnchor, constant: -14),
            subLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            subLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            subLabel.bottomAnchor.constraint(equalTo: descLabel.topAnchor, constant: -6),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            titleLabel.bottomAnchor.constraint(equalTo: subLabel.topAnchor, constant: -6),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        image.frame = bounds
        shade.frame = bounds
        (layer.sublayers?.first { $0 is CAGradientLayer } as? CAGradientLayer)?.frame = bounds
    }

    func configure(pic: String, title: String, subtitle: String, desc: String,
                   added: Bool, height: CGFloat) {
        self.height = height
        titleLabel.text = title
        subLabel.text = subtitle
        descLabel.text = desc
        image.image = V1Placeholder.cover
        V1ImageCache.shared.load(pic, into: image)
        plusBtn.setImage(UIImage(systemName: added ? "arrow.down.circle" : "plus",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: height) }

    @objc private func tapPlay() { onPlay?() }
    @objc private func tapShuffle() { onShuffle?() }
    @objc private func tapPlus() { onPlus?() }
}

// 从右侧滑入的模态（主页保持系统 tab 内容，迷你条收缩走原生）
final class V1SlideRightAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let presenting: Bool
    init(presenting: Bool) { self.presenting = presenting }
    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { 0.32 }
    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        let c = ctx.containerView
        if presenting {
            guard let to = ctx.viewController(forKey: .to) else { ctx.completeTransition(false); return }
            let v = to.view!
            v.frame = ctx.finalFrame(for: to)
            v.transform = CGAffineTransform(translationX: c.bounds.width, y: 0)
            c.addSubview(v)
            UIView.animate(withDuration: 0.32, delay: 0, options: [.curveEaseOut]) {
                v.transform = .identity
            } completion: { _ in ctx.completeTransition(!ctx.transitionWasCancelled) }
        } else {
            guard let from = ctx.viewController(forKey: .from) else { ctx.completeTransition(false); return }
            if let to = ctx.viewController(forKey: .to) {
                to.view.frame = ctx.finalFrame(for: to)
                c.insertSubview(to.view, at: 0)
            }
            let v = from.view!
            UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseIn]) {
                v.transform = CGAffineTransform(translationX: c.bounds.width, y: 0)
            } completion: { _ in
                v.removeFromSuperview()
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
        }
    }
}

extension UIViewController {
    /// 统一的「打开新页」入口：有来源视图就装系统 zoom（展开/返回都从来源视图缩放），
    /// iOS 18 以下退回原来的 push / 右滑弹层。
    func presentRightToLeft(_ vc: UIViewController, from host: UIViewController? = nil,
                            source: (() -> UIView?)? = nil) {
        // 优先 push 进当前标签页的导航栈：页面在内容层，底栏 / mini player 不会被盖住
        if let nav = host?.navigationController ?? (host?.tabBarController?.selectedViewController as? UINavigationController) {
            V1NativeZoom.push(vc, on: nav, source: source)
            return
        }
        let nav = V1ThresholdNav(rootViewController: vc)
        nav.setNavigationBarHidden(false, animated: false)
        nav.modalPresentationStyle = .fullScreen
        if let source, V1NativeZoom.isAvailable {
            if let detail = vc as? V1PlaylistDetailController { detail.zoomManaged = true }
            V1NativeZoom.attachModal(nav: nav, destination: vc, source: source)
        } else {
            nav.transitioningDelegate = V1SlideTransitionDelegate.shared
        }
        present(nav, animated: true)
    }
}

extension UINavigationController {
    @objc func v1EdgeDismiss(_ g: UIScreenEdgePanGestureRecognizer) {
        if g.state == .ended { dismiss(animated: true) }
    }
}

final class V1SlideTransitionDelegate: NSObject, UIViewControllerTransitioningDelegate {
    static let shared = V1SlideTransitionDelegate()
    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        V1SlideRightAnimator(presenting: true)
    }
    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        V1SlideRightAnimator(presenting: false)
    }
}

// 自定义背景（主页 / 播放页）
enum V1CustomBG {
    static var pageURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("bg_home.jpg")
    }
    static var playerURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("bg_player.jpg")
    }
    static var hasPageBG: Bool { pageURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    static var hasPlayerBG: Bool { playerURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    static func pageImage() -> UIImage? { pageURL.flatMap { UIImage(contentsOfFile: $0.path) } }
    static func playerImage() -> UIImage? { playerURL.flatMap { UIImage(contentsOfFile: $0.path) } }

    // MARK: 播放页自定义背景的「模糊 + 压暗」处理
    /// 用户口径（2026-12-03）：「这个太亮了，我希望加一层模糊和压暗」。
    /// 照片先缩到长边 ≤ 900px（模糊才快），再高斯模糊，最后叠一层黑。
    /// 三个数都在这，要调只改这里。
    static var backdropBlurRadius: CGFloat = 26     // 模糊半径（在 900px 图上）
    static var backdropDarken: CGFloat = 0.38       // 叠黑不透明度（0…1）
    private static var backdropCache: (key: String, image: UIImage?)?

    /// 处理过的播放页背景（模糊 + 压暗）。同一张图会缓存，切歌/反复打开不重复算。
    static func playerBackdropImage() -> UIImage? {
        guard let url = playerURL,
              let raw = UIImage(contentsOfFile: url.path) else {
            backdropCache = nil
            return nil
        }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate])
            .flatMap { ($0 as? Date)?.timeIntervalSince1970 } ?? 0
        let key = "\(url.path)#\(mtime)#\(backdropBlurRadius)#\(backdropDarken)"
        if let c = backdropCache, c.key == key { return c.image }
        let img = processBackdrop(raw)
        backdropCache = (key, img)
        return img
    }

    private static func processBackdrop(_ raw: UIImage) -> UIImage? {
        guard let cg = raw.cgImage else { return raw }
        let W = CGFloat(cg.width), H = CGFloat(cg.height)
        guard W > 1, H > 1 else { return raw }
        let k = min(1, 900 / max(W, H))
        let tw = max(1, (W * k).rounded()), th = max(1, (H * k).rounded())
        let extent = CGRect(x: 0, y: 0, width: tw, height: th)

        // ① 缩图（CoreImage transform，避免 UIKit 上下文的方向/翻转问题）
        var img = CIImage(cgImage: cg)
        img = img.transformed(by: CGAffineTransform(scaleX: tw / W, y: th / H))

        // ② 高斯模糊（clampedToExtent 防边缘发黑，再裁回原尺寸）
        let blurred = img.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: backdropBlurRadius])
            .cropped(to: extent)

        // ③ 叠黑压暗：黑色蒙版 composited over。
        //    ⚠️ 必须用 sRGB 工作色彩空间，否则 CI 在扩展线性空间里混合，
        //       backdropDarken=0.38 实际只压暗约 20%（本地实测），参数会"名不副实"。
        let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let mask = black.applyingFilter("CIColorMatrix",
            parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: backdropDarken)])
        let out = mask.composited(over: blurred)

        let ctx = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        guard let cgOut = ctx.createCGImage(out, from: extent) else { return raw }
        return UIImage(cgImage: cgOut, scale: 1, orientation: .up)
    }

    static var color: UIColor? {
        guard let hex = UserDefaults.standard.string(forKey: "v1.bg.colorHex"), hex.count >= 7 else { return nil }
        var v: UInt64 = 0
        Scanner(string: String(hex.dropFirst())).scanHexInt64(&v)
        return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255,
                       green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
    static var hasBackground: Bool { hasPageBG || color != nil }

    static func save(_ img: UIImage, forPlayer: Bool) {
        guard let url = forPlayer ? playerURL : pageURL, let d = img.jpegData(compressionQuality: 0.9) else { return }
        try? d.write(to: url)
        backdropCache = nil        // 换图后必须重算
    }
}

// 设置页图片选择
import PhotosUI
extension V1SettingsController: PHPickerViewControllerDelegate {
    func pickImage(forPlayer: Bool) {
        var cfg = PHPickerConfiguration()
        cfg.filter = .images
        cfg.selectionLimit = 1
        let p = PHPickerViewController(configuration: cfg)
        p.delegate = self
        objc_setAssociatedObject(p, &bgPickKey, forPlayer, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        present(p, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let forPlayer = (objc_getAssociatedObject(picker, &bgPickKey) as? Bool) ?? false
        picker.dismiss(animated: true)
        guard let r = results.first else { return }
        r.itemProvider.loadObject(ofClass: UIImage.self) { obj, _ in
            guard let img = obj as? UIImage else { return }
            DispatchQueue.main.async {
                V1CustomBG.save(img, forPlayer: forPlayer)
                if !forPlayer { NotificationCenter.default.post(name: .v1BackgroundChanged, object: nil) }
                V1Toast.show(forPlayer ? "播放页背景已更新" : "主页背景已更新")
                self.table.reloadData()
            }
        }
    }
}
private var bgPickKey: UInt8 = 0

extension V1HomeController {
    func applyCustomBackground() {
        view.backgroundColor = V1CustomBG.hasBackground ? .clear : UIColor.systemBackground
    }
}

/// 全局外观（设置 → 外观）
extension Notification.Name {
    static let v1QobuzAuthChanged = Notification.Name("v1QobuzAuthChanged")
    static let v1BackgroundChanged = Notification.Name("v1BackgroundChanged")
}

enum V1Theme {
    /// 2026-12-08 主人要求：不再提供浅色/深色自选，App 主题一律跟随系统；
    /// 设置里只保留「自选背景」。旧的 v1.pref.appearance 值不再读取。
    static var style: UIUserInterfaceStyle { .unspecified }
}

extension V1SettingsController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let u = urls.first, let img = UIImage(contentsOfFile: u.path) else { return }
        let forPlayer = pickFileFlag
        V1CustomBG.save(img, forPlayer: forPlayer)
        if !forPlayer {
            UserDefaults.standard.removeObject(forKey: "v1.bg.colorHex")
            NotificationCenter.default.post(name: .v1BackgroundChanged, object: nil)
        }
        V1Toast.show(forPlayer ? "播放页背景已更新" : "主页背景已更新")
    }
}
private var pickFileFlagStorage: UInt8 = 0
extension V1SettingsController {
    var pickFileFlag: Bool {
        get { objc_getAssociatedObject(self, &pickFileFlagStorage) as? Bool ?? false }
        set { objc_setAssociatedObject(self, &pickFileFlagStorage, newValue, .OBJC_ASSOCIATION_RETAIN_NONATOMIC) }
    }
}

// MARK: - 播放列表页的网格：数据源 / 点击（与列表行走同一条展开路径）

extension V1LibraryPlaylistsController {
    private var gridCount: Int { rows.count + plOffset }

    func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { gridCount }

    func collectionView(_ cv: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        let w = (cv.bounds.width - 20 - 20 - 12) / 2
        return CGSize(width: w, height: w + 50)
    }

    func collectionView(_ cv: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        referenceSizeForHeaderInSection section: Int) -> CGSize {
        CGSize(width: cv.bounds.width, height: 56)
    }

    func collectionView(_ cv: UICollectionView,
                        viewForSupplementaryElementOfKind kind: String,
                        at indexPath: IndexPath) -> UICollectionReusableView {
        let h = cv.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "plgridhead", for: indexPath)
        (h as? PlaylistGridHeader)?.label.text = "播放列表"
        return h
    }

    func collectionView(_ cv: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = cv.dequeueReusableCell(withReuseIdentifier: "plgrid", for: indexPath) as! PlaylistGridCell
        if showFavRow && indexPath.item < plOffset {
            cell.set(title: "我喜欢", subtitle: "\(favCount) 首", coverPath: "", isFav: true)
            V1ZoomSources.shared.register(cell, for: "plgrid:lib:favorites")
        } else {
            let pl = rows[indexPath.item - plOffset]
            cell.set(title: (pl["name"] as? String) ?? "",
                     subtitle: "\((pl["count"] as? Int) ?? 0) 首",
                     coverPath: (pl["cover"] as? String) ?? "", isFav: false)
            V1ZoomSources.shared.register(cell, for: "plgrid:\(pl["id"] as? String ?? "")")
        }
        return cell
    }

    func collectionView(_ cv: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        cv.deselectItem(at: indexPath, animated: false)
        let cell = cv.cellForItem(at: indexPath) as? PlaylistGridCell
        if showFavRow && indexPath.item < plOffset {
            let fav = LibraryStore.shared.favoriteSongs()
            var it = ShelfItem()
            it.kind = .playlist
            it.id = "lib:favorites"
            it.title = "我喜欢"
            it.subtitle = "\(fav.count) 首"
            it.artwork = fav.first.flatMap { ($0["cover"] as? String) } ?? ""
            let vc = V1PlaylistDetailController(item: it, tracks: fav, favorites: true)
            vc.presetCover = cell?.coverImage
            if let c = cell, c.coverFrameInWindow != .zero {
                let src = V1PendingMorph.Source(card: c.convert(c.bounds, to: nil), cover: c.coverFrameInWindow,
                                                image: c.coverImage, identity: "\(it.id)|\(it.artwork)")
                V1PendingMorph.set(src)
                vc.morphSource = src
                vc.pullCollapseRect = src.cover
            }
            let ip = indexPath
            V1NativeZoom.attach(to: vc, source: { [weak self] in
                if let cell = V1ZoomSources.shared.view(for: "plgrid:lib:favorites") as? PlaylistGridCell { return cell.zoomSource }
                return (self?.gridView?.cellForItem(at: ip) as? PlaylistGridCell)?.zoomSource
            })
            (tabBarController as? V1RootController)?.ensurePlayerCollapsedForNavigation()
            navigationController?.pushViewController(vc, animated: true)
            navigationController?.setNavigationBarHidden(false, animated: false)
            (tabBarController as? V1RootController)?.bringGlassChromeToFront()
            return
        }
        guard indexPath.item >= plOffset else { return }
        let pl = rows[indexPath.item - plOffset]
        let name = (pl["name"] as? String) ?? ""
        let full = LibraryStore.shared.playlistsFull().first { ($0["name"] as? String) == name }
        let songs = full?["songs"] as? [[String: Any]] ?? []
        var it = ShelfItem()
        it.kind = .playlist
        it.id = (pl["id"] as? String) ?? name
        it.title = name
        it.subtitle = "\((pl["count"] as? Int) ?? songs.count) 首"
        it.artwork = (full?["cover"] as? String) ?? ""
        let vc = V1PlaylistDetailController(item: it, tracks: songs)
        vc.presetCover = cell?.coverImage
        if let c = cell, c.coverFrameInWindow != .zero {
            let src = V1PendingMorph.Source(card: c.convert(c.bounds, to: nil), cover: c.coverFrameInWindow,
                                            image: c.coverImage, identity: "\(it.id)|\(it.artwork)")
            V1PendingMorph.set(src)
            vc.morphSource = src
            vc.pullCollapseRect = src.cover
        }
        let ip = indexPath
        let gridID = it.id
        V1NativeZoom.attach(to: vc, source: { [weak self] in
            if let cell = V1ZoomSources.shared.view(for: "plgrid:\(gridID)") as? PlaylistGridCell { return cell.zoomSource }
            return (self?.gridView?.cellForItem(at: ip) as? PlaylistGridCell)?.zoomSource
        })
        (tabBarController as? V1RootController)?.ensurePlayerCollapsedForNavigation()
        navigationController?.pushViewController(vc, animated: true)
        navigationController?.setNavigationBarHidden(false, animated: false)
        (tabBarController as? V1RootController)?.bringGlassChromeToFront()
    }
}

// MARK: - 播放列表页的网格（显示方式 = 网格）

final class PlaylistGridCell: UICollectionViewCell {
    private let cover = UIImageView()
    private let placeholder = UIImageView()
    private let title = UILabel()
    private let sub = UILabel()

    var coverFrameInWindow: CGRect { cover.convert(cover.bounds, to: nil) }
    var coverImage: UIImage? { cover.image }
    /// 系统 zoom 转场的来源视图
    var zoomSource: UIView { cover }

    override init(frame: CGRect) {
        super.init(frame: frame)
        cover.layer.cornerRadius = ShelfToken.radiusLarge
        cover.layer.cornerCurve = .continuous
        cover.clipsToBounds = true
        cover.backgroundColor = UIColor.secondarySystemFill
        contentView.addSubview(cover)
        placeholder.contentMode = .center
        placeholder.tintColor = .secondaryLabel
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 34, weight: .regular)
        contentView.addSubview(placeholder)
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .label
        title.lineBreakMode = .byTruncatingTail
        contentView.addSubview(title)
        sub.font = .systemFont(ofSize: 13)
        sub.textColor = .secondaryLabel
        sub.lineBreakMode = .byTruncatingTail
        contentView.addSubview(sub)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        cover.frame = CGRect(x: 0, y: 0, width: w, height: w)
        placeholder.frame = cover.frame
        title.frame = CGRect(x: 0, y: w + 8, width: w, height: 19)
        sub.frame = CGRect(x: 0, y: w + 28, width: w, height: 17)
    }

    func set(title t: String, subtitle s: String, coverPath: String, isFav: Bool) {
        title.text = t
        sub.text = s
        sub.isHidden = s.isEmpty
        if isFav {
            V1ArtworkBinder.bind(.favorites, imageView: cover, placeholder: placeholder)
        } else {
            V1ArtworkBinder.bind(V1Artwork.resolve(coverPath, placeholder: .playlist),
                                 imageView: cover, placeholder: placeholder,
                                 placeholderKind: .playlist)
        }
    }
}

final class PlaylistGridHeader: UICollectionReusableView {
    let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 34, weight: .bold)
        label.textColor = .label
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = CGRect(x: 20, y: bounds.height - 44, width: bounds.width - 40, height: 41)
    }
}


// MARK: - 网易云「按标签」数据（分类页按风格取内容，替代关键词搜索）

enum V1NeTags {
    static let all = ["华语","欧美","日语","韩语","粤语","流行","摇滚","民谣","电子","舞曲","说唱","轻音乐","爵士","古典","乡村","R&B/Soul","蓝调","拉丁","古风","怀旧","清新","浪漫","伤感","治愈","放松","孤独","感动","兴奋","快乐","安静","思念","夜晚","清晨","学习","工作","午休","下午茶","地铁","驾车","运动","旅行","散步","酒吧","影视原声","ACG","游戏","儿童","校园","器乐","70后","80后","90后","00后"]

    static func tag(for title: String) -> String? {
        let t = title.replacingOccurrences(of: " ", with: "")
        if t == "C-Pop" || t == "国语流行" { return "华语" }
        if t == "国际流行" { return "欧美" }
        if t == "J-Pop" || t == "日本动漫音乐" { return "日语" }
        if t == "K-Pop" { return "韩语" }
        if t == "粤语流行" { return "粤语" }
        if t == "R&B" { return "R&B/Soul" }
        if t == "嘻哈/说唱" { return "说唱" }
        if t == "另类音乐" || t == "独立音乐" || t == "不插电" { return "民谣" }
        if t == "爵士乐" { return "爵士" }
        if t == "古典音乐" { return "古典" }
        if t == "乡村音乐" { return "乡村" }
        if t == "蓝调" { return "蓝调" }
        if t == "拉丁音乐" { return "拉丁" }
        if t == "影视原声" { return "影视原声" }
        if t == "减压" || t == "假期" || t == "户外" { return "放松" }
        if t == "通勤" { return "驾车" }
        if t == "健身" { return "运动" }
        if t == "亲子" { return "儿童" }
        if t == "打游戏" { return "游戏" }
        if t == "创作与制作" { return "器乐" }
        if t == "就餐与下厨" { return "下午茶" }
        if t == "工作时间" { return "工作" }
        if t == "空间音频" || t == "瞩目之星" { return "流行" }
        if t.contains("年代") || t.contains("后") { return "怀旧" }
        if t == "音乐视频" || t == "2026年度音乐回忆" { return nil }
        for tag in all where t.contains(tag.replacingOccurrences(of: "/Soul", with: "")) { return tag }
        return nil
    }
}

final class V1NetEaseService {
    static let shared = V1NetEaseService()
    private init() {}

    private func getJSON(_ url: String) async -> [String: Any]? {
        guard let u = URL(string: url) else { return nil }
        // 失败重试一次（首次启动网络刚起来时容易一次失败）
        for attempt in 0..<2 {
            var r = URLRequest(url: u)
            r.timeoutInterval = 10
            r.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", forHTTPHeaderField: "User-Agent")
            r.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            if let (d, _) = try? await URLSession.shared.data(for: r),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                return o
            }
            fputs("[NET] getJSON 失败 attempt=\(attempt) \(url)\n", stderr)
            if attempt == 0 { try? await Task.sleep(nanoseconds: 600_000_000) }
        }
        return nil
    }

    /// 按标签取歌单（playlist/list）
    func playlists(cat: String, limit: Int = 30) async -> [[String: Any]] {
        guard let q = cat.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let o = await getJSON("https://music.163.com/api/playlist/list?cat=\(q)&limit=\(limit)&offset=0&order=hot"),
              let list = o["playlists"] as? [[String: Any]] else { return [] }
        return list.compactMap { p in
            let id = (p["id"] as? Int).map(String.init) ?? (p["id"] as? NSNumber)?.stringValue ?? ""
            let name = (p["name"] as? String) ?? ""
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let creator = ((p["creator"] as? [String: Any])?["nickname"] as? String) ?? ""
            var cover = (p["coverImgUrl"] as? String) ?? (p["PicUrl"] as? String) ?? ""
            if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
            let cnt = (p["trackCount"] as? Int) ?? 0
            return ["id": "wy:" + id, "name": name, "pic": cover, "creator": creator, "trackCount": cnt] as [String: Any]
        }
    }

    /// 按区域内新歌（area：0 全部 / 1 华语 / 2 欧美 / 3 日语 / 4 韩语 / 5 粤语）
    func newSongs(area: Int = 0, limit: Int = 30) async -> [[String: Any]] {
        guard let o = await getJSON("https://music.163.com/api/v1/discovery/new/songs?areaId=\(area)&limit=\(limit)&offset=0"),
              let list = o["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { t in
            let id = (t["id"] as? Int).map(String.init) ?? (t["id"] as? NSNumber)?.stringValue ?? ""
            let name = (t["name"] as? String) ?? ""
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let ar = (t["artists"] as? [[String: Any]]) ?? []
            let artist = ar.compactMap { $0["name"] as? String }.joined(separator: " / ")
            let al = (t["album"] as? [String: Any]) ?? [:]
            var cover = (al["picUrl"] as? String) ?? ""
            if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
            let dur = Double((t["duration"] as? Int) ?? 0) / 1000.0
            return ["provider": "wy", "songmid": id, "hash": id, "name": name, "title": name,
                    "artist": artist, "singer": artist, "album": (al["name"] as? String) ?? "",
                    "albumName": (al["name"] as? String) ?? "", "albumId": String((al["id"] as? Int) ?? 0),
                    "cover": cover, "img": cover, "duration": dur] as [String: Any]
        }
    }

    /// 新碟上架（/api/album/new）
    func albumNew(area: String = "ALL", limit: Int = 12) async -> [[String: Any]] {
        guard let o = await getJSON("https://music.163.com/api/album/new?area=\(area)&limit=\(limit)"),
              let list = o["albums"] as? [[String: Any]] else { return [] }
        return list.compactMap { a in
            let id = (a["id"] as? Int).map(String.init) ?? (a["id"] as? NSNumber)?.stringValue ?? ""
            let name = (a["name"] as? String) ?? ""
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let ar = ((a["artist"] as? [String: Any])?["name"] as? String) ?? ""
            var pic = (a["picUrl"] as? String) ?? ""
            if pic.hasPrefix("http://") { pic = "https://" + pic.dropFirst(7) }
            return ["id": "wy:" + id, "name": name, "artist": ar, "pic": pic]
        }
    }

    /// 歌曲直链（enhance/player/url 可匿名取到部分曲目的 mp3/320k 直链）
    func songURL(id: String, br: Int = 320000) async -> String {
        guard let o = await getJSON("https://music.163.com/api/song/enhance/player/url?id=\(id)&ids=%5B\(id)%5D&br=\(br)"),
              let data = o["data"] as? [[String: Any]],
              let u = data.first?["url"] as? String, !u.isEmpty else { return "" }
        return u.hasPrefix("http://") ? "https://" + u.dropFirst(7) : u
    }

    /// 专辑里的歌（/api/album/<id>）
    func albumSongs(id: String, limit: Int = 60) async -> [[String: Any]] {
        let raw = id.replacingOccurrences(of: "wy:", with: "")
        guard let o = await getJSON("https://music.163.com/api/album/\(raw)"),
              let al = o["album"] as? [String: Any],
              let tracks = al["songs"] as? [[String: Any]] else { return [] }
        let arName = ((al["artist"] as? [String: Any])?["name"] as? String) ?? ""
        return tracks.prefix(limit).compactMap { t in
            let id = (t["id"] as? Int).map(String.init) ?? (t["id"] as? NSNumber)?.stringValue ?? ""
            let name = (t["name"] as? String) ?? ""
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let ar = (t["artists"] as? [[String: Any]]) ?? []
            let artist = ar.compactMap { $0["name"] as? String }.joined(separator: " / ")
            var cover = (al["picUrl"] as? String) ?? ""
            if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
            let dur = Double((t["duration"] as? Int) ?? 0) / 1000.0
            return ["provider": "wy", "songmid": id, "hash": id, "name": name, "title": name,
                    "artist": artist.isEmpty ? arName : artist, "singer": artist.isEmpty ? arName : artist,
                    "album": (al["name"] as? String) ?? "", "albumName": (al["name"] as? String) ?? "",
                    "albumId": String((al["id"] as? Int) ?? 0), "cover": cover, "img": cover,
                    "duration": dur] as [String: Any]
        }
    }

    /// 歌单详情里的歌（playlist/detail，v6）
    func playlistTracks(id: String, limit: Int = 60) async -> [[String: Any]] {
        let raw = id.replacingOccurrences(of: "wy:", with: "")
        guard let o = await getJSON("https://music.163.com/api/v6/playlist/detail?id=\(raw)&n=\(limit)"),
              let pl = o["playlist"] as? [String: Any],
              let tracks = pl["tracks"] as? [[String: Any]] else { return [] }
        return tracks.compactMap { t in
            let id = (t["id"] as? Int).map(String.init) ?? (t["id"] as? NSNumber)?.stringValue ?? ""
            let name = (t["name"] as? String) ?? ""
            guard !id.isEmpty, !name.isEmpty else { return nil }
            let ar = (t["ar"] as? [[String: Any]]) ?? []
            let artist = ar.compactMap { $0["name"] as? String }.joined(separator: " / ")
            let al = (t["al"] as? [String: Any]) ?? [:]
            var cover = (al["picUrl"] as? String) ?? ""
            if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
            let dt = Double((t["dt"] as? Int) ?? 0) / 1000.0
            return ["provider": "wy", "songmid": id, "hash": id, "name": name, "title": name,
                    "artist": artist, "singer": artist, "album": (al["name"] as? String) ?? "",
                    "albumName": (al["name"] as? String) ?? "", "albumId": String((al["id"] as? Int) ?? 0),
                    "cover": cover, "img": cover, "duration": dt] as [String: Any]
        }
    }
}


// MARK: - 平台账号网页登录（用官方网页登录，登录完自动把 cookie 存下来）

final class V1PlatformWebLoginController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    let accountKey: String
    let accountName: String
    let startURL: URL
    let domain: String
    let cookieName: String
    var onSaved: (() -> Void)?

    private let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    private var timer: Timer?

    init(key: String, name: String, url: URL, domain: String, cookieName: String) {
        accountKey = key; accountName = name; startURL = url
        self.domain = domain; self.cookieName = cookieName
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = "登录 \(accountName)"
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "取消", style: .plain, target: self, action: #selector(tapCancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "完成", style: .done, target: self, action: #selector(tapDone))
        web.translatesAutoresizingMaskIntoConstraints = false
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        // QQ 音乐手机网页不显示登录入口 → 用桌面 UA 打开网页版（带「登录」按钮 + QQ 授权弹窗）
        if accountKey == "tx" {
            web.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        }
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        web.load(URLRequest(url: startURL))
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.checkCookies(auto: true)
        }
    }
    deinit { timer?.invalidate() }
    @objc private func tapCancel() { timer?.invalidate(); dismiss(animated: true) }
    @objc private func tapDone() { checkCookies(auto: false) }

    private func checkCookies(auto: Bool) {
        web.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            guard let self else { return }
            let mine = cookies.filter { $0.domain.contains(self.domain) }
            let hasLogin: Bool
            if self.cookieName.isEmpty {
                // 酷我/酷狗没有固定名字：看有没有像登录态的 cookie（token/uid/user/login）
                hasLogin = mine.contains { c in
                    let n = c.name.lowercased()
                    return (n.contains("token") || n.contains("uid") || n.contains("user") || n.contains("login"))
                        && c.value.count >= 8
                }
            } else {
                hasLogin = mine.contains { $0.name == self.cookieName && $0.value.count >= 8 }
            }
            if !hasLogin {
                if !auto {
                    DispatchQueue.main.async { V1Toast.show("还没检测到登录状态，先在网页里完成登录") }
                }
                return
            }
            let str = mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            DispatchQueue.main.async {
                var dict = (UserDefaults.standard.dictionary(forKey: "v1.accounts") as? [String: String]) ?? [:]
                dict[self.accountKey] = str
                UserDefaults.standard.set(dict, forKey: "v1.accounts")
                self.timer?.invalidate()
                V1Toast.show("已登录 \(self.accountName)")
                self.onSaved?()
                self.dismiss(animated: true)
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        V1Toast.show("网页加载失败：\(error.localizedDescription)")
    }

    /// QQ 登录是 window.open 弹窗：拦下来在同一个 webview 里加载，否则 wx/QQ 授权页打不开
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let u = navigationAction.request.url { webView.load(URLRequest(url: u)) }
        return nil
    }
}


// MARK: - 远程配置（热更新：活动推送 / 定时主题，不重打 IPA）

final class V1RemoteConfig {
    static let shared = V1RemoteConfig()
    static let urlKey = "v1.remote.url"
    static let cacheKey = "v1.remote.cache"
    static let fetchedKey = "v1.remote.fetchedAt"
    static let defaultURL = "https://raw.githubusercontent.com/Zhou1019-1/AnniePlayer-LXversion-IOS/main/remote-config.json"

    var urlString: String {
        let s = (UserDefaults.standard.string(forKey: Self.urlKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? Self.defaultURL : s
    }
    private var cached: [String: Any] {
        guard let d = UserDefaults.standard.data(forKey: Self.cacheKey),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }
    var lastFetchedAt: Date? {
        let t = UserDefaults.standard.double(forKey: Self.fetchedKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// 最多每 30 分钟自动拉一次
    func refreshIfStale() async {
        if let d = lastFetchedAt, Date().timeIntervalSince(d) < 1800 { return }
        _ = await refresh()
    }

    @discardableResult
    func refresh() async -> Bool {
        guard let url = URL(string: urlString) else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("AnniePlayer/iOS", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        UserDefaults.standard.set(data, forKey: Self.cacheKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.fetchedKey)
        _ = o
        return true
    }

    private func parseDate(_ s: String, endOfDay: Bool = false) -> Date? {
        let fmts = ["yyyy-MM-dd HH:mm", "yyyy-MM-dd"]
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        for fmt in fmts {
            f.dateFormat = fmt
            if let d = f.date(from: s) {
                if fmt == "yyyy-MM-dd" && endOfDay { return d.addingTimeInterval(86399) }
                return d
            }
        }
        return nil
    }

    private func inRange(_ d: [String: Any], now: Date) -> Bool {
        if let s = d["start"] as? String, let sd = parseDate(s), now < sd { return false }
        if let e = d["end"] as? String, let ed = parseDate(e, endOfDay: true), now > ed { return false }
        return true
    }

    func activeCampaigns(now: Date = Date()) -> [[String: Any]] {
        ((cached["campaigns"] as? [[String: Any]]) ?? []).filter { inRange($0, now: now) }
    }
    func activeTheme(now: Date = Date()) -> [String: Any]? {
        ((cached["themes"] as? [[String: Any]]) ?? []).first { inRange($0, now: now) }
    }

    /// 定向更新：remote-config.json 的 "update" 块；devices 填 identifierForVendor 就只推给这些手机（空 = 不限）
    func targetedUpdate(for deviceID: String, now: Date = Date()) -> [String: Any]? {
        guard let u = cached["update"] as? [String: Any], inRange(u, now: now) else { return nil }
        let devices = (u["devices"] as? [String]) ?? []
        if !devices.isEmpty, !devices.contains(where: { $0.caseInsensitiveCompare(deviceID) == .orderedSame }) {
            return nil
        }
        return u
    }
}


// MARK: - iOS 更新检查 + 更新方式弹窗（GitHub Release；LCSign / 轻松签 / 全能签 / Feather / AltStore / SideStore / 浏览器）

final class V1iOSUpdater {
    static let shared = V1iOSUpdater()
    private let repo = "Zhou1019-1/AnniePlayer-LXversion-IOS"
    private var sourceJSON: String { "https://raw.githubusercontent.com/\(repo)/main/apps.json" }
    private var skippedVersion: String {
        get { UserDefaults.standard.string(forKey: "v1.update.skipped") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "v1.update.skipped") }
    }

    struct Release {
        var version: String
        var ipaURL: String
        var sha256: String
        var notes: String
        var htmlURL: String
    }

    func fetchLatest() async -> Release? {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let cur = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        req.setValue("AnniePlayer-iOS/\(cur)", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String else { return nil }
        let assets = (obj["assets"] as? [[String: Any]]) ?? []
        let ipa = assets.first { (($0["name"] as? String) ?? "").hasSuffix(".ipa") }
        let urlStr = (ipa?["browser_download_url"] as? String) ?? ""
        var sha = ""
        if let d = ipa?["digest"] as? String, let r = d.range(of: "sha256:") { sha = String(d[r.upperBound...]) }
        return Release(version: tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")),
                       ipaURL: urlStr, sha256: sha,
                       notes: (obj["body"] as? String) ?? "",
                       htmlURL: (obj["html_url"] as? String) ?? "https://github.com/\(repo)/releases")
    }

    /// 手动检查（设置→关于→版本）；silent=true 用于启动自动检查（已最新时不提示）
    static var deviceID: String { UIDevice.current.identifierForVendor?.uuidString ?? "unknown" }

    /// 定向更新（remote-config.json 的 update 块，按设备白名单）
    private func targetedRelease() -> Release? {
        guard let u = V1RemoteConfig.shared.targetedUpdate(for: Self.deviceID),
              let v = u["version"] as? String, !v.isEmpty,
              let ipa = (u["ipa"] as? String) ?? (u["downloadURL"] as? String), !ipa.isEmpty else { return nil }
        return Release(version: v.trimmingCharacters(in: CharacterSet(charactersIn: "vV")),
                       ipaURL: ipa, sha256: (u["sha256"] as? String) ?? "",
                       notes: (u["notes"] as? String) ?? (u["description"] as? String) ?? "",
                       htmlURL: (u["htmlURL"] as? String) ?? (u["page"] as? String) ?? ipa)
    }

    func check(from host: UIViewController, silent: Bool) {
        let cur = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        // 先看定向更新（只推给白名单设备）；命中且比当前新就直接弹
        if let rel = targetedRelease(), isNewer(rel.version, than: cur) {
            if !(silent && rel.version == skippedVersion) {
                Task { @MainActor in self.present(rel, cur: cur, from: host) }
            }
            return
        }
        Task { @MainActor in
            guard let rel = await self.fetchLatest() else {
                if !silent { V1Toast.show("检查更新失败：连不上 GitHub") }
                return
            }
            guard self.isNewer(rel.version, than: cur) else {
                if !silent { V1Toast.show("已是最新版本（\(cur)）") }
                return
            }
            if silent && rel.version == self.skippedVersion { return }
            self.present(rel, cur: cur, from: host)
        }
    }

    /// 启动后自动检查：最多每 12 小时一次
    func autoCheck(from host: UIViewController) {
        let key = "v1.update.lastAuto"
        let now = Date().timeIntervalSince1970
        if now - UserDefaults.standard.double(forKey: key) < 12 * 3600 { return }
        UserDefaults.standard.set(now, forKey: key)
        check(from: host, silent: true)
    }

    private func isNewer(_ a: String, than b: String) -> Bool {
        func split(_ v: String) -> (String, Int) {
            let s = v.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            if let r = s.range(of: "beta", options: .caseInsensitive) {
                return (String(s[..<r.lowerBound]), Int(s[r.upperBound...]) ?? 0)
            }
            return (s, 999999)   // 正式版高于同号的 beta
        }
        let (ab, an) = split(a), (bb, bn) = split(b)
        let c = ab.compare(bb, options: .numeric)
        if c != .orderedSame { return c == .orderedDescending }
        return an > bn
    }

    private func q(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }

    private func present(_ rel: Release, cur: String, from host: UIViewController) {
        let notes = rel.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let msg = "当前 \(cur) → 新版 \(rel.version)\n\n" + String(notes.prefix(800))
        let a = UIAlertController(title: "发现新版本 \(rel.version)", message: msg, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "选择更新方式", style: .default) { [weak host] _ in
            guard let host else { return }
            self.presentMethods(rel, from: host)
        })
        a.addAction(UIAlertAction(title: "稍后", style: .cancel) { _ in self.skippedVersion = rel.version })
        host.present(a, animated: true)
    }

    private func presentMethods(_ rel: Release, from host: UIViewController) {
        let sheet = UIAlertController(title: "选择更新方式",
                                      message: "IPA 未签名，需要你的自签工具签名安装；已装的自签工具会直接出现在下面。",
                                      preferredStyle: .actionSheet)
        func add(_ title: String, _ url: URL) {
            sheet.addAction(UIAlertAction(title: title, style: .default) { _ in UIApplication.shared.open(url) })
        }
        let ipaQ = q(rel.ipaURL), srcQ = q(sourceJSON)
        let name = q("annie-player-ios-arm64-\(rel.version).ipa")
        if let u = URL(string: "loadcontroller://import?url=\(ipaQ)&name=\(name)&sha256=\(rel.sha256)"),
           UIApplication.shared.canOpenURL(u) { add("LCSign（一键转入）", u) }
        if let u = URL(string: "esign://addsource?url=\(srcQ)"), UIApplication.shared.canOpenURL(u) { add("轻松签（添加软件源）", u) }
        if let u = URL(string: "esignreborn://install?url=\(ipaQ)"), UIApplication.shared.canOpenURL(u) { add("ESign Reborn（安装）", u) }
        if let u = URL(string: "nsk-sign://addsource?url=\(srcQ)"), UIApplication.shared.canOpenURL(u) { add("全能签（添加软件源）", u) }
        if let u = URL(string: "feather://source/\(srcQ)"), UIApplication.shared.canOpenURL(u) { add("Feather（添加软件源）", u) }
        if let u = URL(string: "altstore-classic://source?url=\(srcQ)"), UIApplication.shared.canOpenURL(u) { add("AltStore（添加软件源）", u) }
        if let u = URL(string: "sidestore://source?url=\(srcQ)"), UIApplication.shared.canOpenURL(u) { add("SideStore（添加软件源）", u) }
        if let u = URL(string: "livecontainer://source?url=\(srcQ)"), UIApplication.shared.canOpenURL(u) { add("LiveContainer（添加软件源）", u) }
        if let u = URL(string: rel.ipaURL) {
            sheet.addAction(UIAlertAction(title: "浏览器下载 IPA", style: .default) { _ in UIApplication.shared.open(u) })
        }
        if let u = URL(string: rel.htmlURL) {
            sheet.addAction(UIAlertAction(title: "打开发布页", style: .default) { _ in UIApplication.shared.open(u) })
        }
        sheet.addAction(UIAlertAction(title: "稍后", style: .cancel) { _ in self.skippedVersion = rel.version })
        if let p = sheet.popoverPresentationController {
            p.sourceView = host.view
            p.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.midY, width: 1, height: 1)
            p.permittedArrowDirections = []
        }
        host.present(sheet, animated: true)
    }
}


// MARK: - 节日粒子效果（设置里主动开关；之后可远程按日期控制）

final class V1FestiveEffect {
    static let key = "v1.festive.effect"
    static let shared = V1FestiveEffect()
    private var overlay: UIView?

    /// 手动设置过（含手动"关闭"= 空串）就用手动；没设置过 = 自动：按 remote-config 里当前日期的 theme.effect
    static var current: String {
        if let v = UserDefaults.standard.object(forKey: key) as? String { return v }
        if let th = V1RemoteConfig.shared.activeTheme(), let e = th["effect"] as? String, !e.isEmpty { return e }
        return ""
    }
    static var isManual: Bool { UserDefaults.standard.object(forKey: key) != nil }
    static let changedNotification = Notification.Name("v1FestiveChanged")
    /// 节日模式下变红的图标主色
    static var iconTint: UIColor? {
        switch current {
        case "snow": return UIColor(red: 1.0, green: 0.16, blue: 0.22, alpha: 1)
        case "confetti", "fireworks": return UIColor(red: 1.0, green: 0.78, blue: 0.20, alpha: 1)
        case "lanterns": return UIColor(red: 1.0, green: 0.16, blue: 0.18, alpha: 1)
        case "bokeh": return UIColor(red: 1.0, green: 0.45, blue: 0.62, alpha: 1)
        default: return nil
        }
    }
    static func displayName(_ v: String) -> String {
        switch v {
        case "snow": return "圣诞 · 飘雪"
        case "confetti", "fireworks": return "跨年 · 烟花"
        case "lanterns": return "新春 · 灯笼金粉"
        case "bokeh": return "梦幻 · 光斑"
        default: return "关闭"
        }
    }

    func apply() {
        DispatchQueue.main.async { [weak self] in
            self?.applyNow()
            NotificationCenter.default.post(name: Self.changedNotification, object: nil)
        }
    }

    private let bgTag = 0xF35721
    private func applyNow() {
        overlay?.removeFromSuperview()
        overlay = nil
        removeBackgroundFireworks()
        let kind = Self.current
        guard !kind.isEmpty else { return }
        if kind == "fireworks" {
            installBackgroundFireworks()
            return
        }
        guard let win = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows }).first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows }).first else { return }
        let v: UIView
        if kind == "fireworks" || kind == "confetti" {
            v = V1ConfettiOverlayView(frame: win.bounds, kind: kind)
        } else {
            v = V1FestiveOverlayView(frame: win.bounds, kind: kind)
        }
        v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        win.addSubview(v)
        overlay = v
    }
    // MARK: - 烟花（背景层，在内容后面炸）

    private func removeBackgroundFireworks() {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for w in ws.windows { removeTagged(in: w) }
        }
    }
    private func removeTagged(in v: UIView) {
        if v.tag == bgTag { v.removeFromSuperview(); return }
        for sub in v.subviews { removeTagged(in: sub) }
    }
    private func installBackgroundFireworks() {
        let win = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows }).first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows }).first
        guard let win else { return }
        var roots: [UIViewController] = []
        if let tab = win.rootViewController as? UITabBarController {
            for vc in (tab.viewControllers ?? []) {
                if let nav = vc as? UINavigationController, let first = nav.viewControllers.first {
                    roots.append(first)
                } else { roots.append(vc) }
            }
            if let nav = tab.selectedViewController as? UINavigationController, let top = nav.topViewController {
                roots.append(top)
            } else if let sel = tab.selectedViewController {
                roots.append(sel)
            }
        } else if let r = win.rootViewController {
            roots.append(r)
        }
        for vc in roots {
            let v = vc.view!
            if v.viewWithTag(bgTag) == nil {
                let fw = V1FireworkBackgroundView(frame: v.bounds)
                fw.tag = bgTag
                fw.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                v.insertSubview(fw, at: 0)
            }
        }
    }
}

final class V1FestiveOverlayView: UIView {
    private let kind: String
    private struct P {
        var x: CGFloat = 0, y: CGFloat = 0
        var vx: CGFloat = 0, vy: CGFloat = 0
        var size: CGFloat = 4
        var alpha: CGFloat = 1
        var phase: CGFloat = 0
        var rot: CGFloat = 0, vrot: CGFloat = 0
        var baseX: CGFloat = 0
        var amp: CGFloat = 0, freq: CGFloat = 1
        var life: CGFloat = 0, maxLife: CGFloat = 0
        var color: UIColor = .white
        var shape: Int = 0        // 0 圆点 1 雪花 2 光斑 3 金粉 4 灯笼 5 彩带 6 烟花火星
    }
    private var ps: [P] = []
    private var link: CADisplayLink?
    private var lastT: CFTimeInterval = 0
    private var t: CGFloat = 0
    private var burstTimer: CGFloat = 0.8
    private static let palette: [UIColor] = [
        UIColor(red: 1.0, green: 0.84, blue: 0.40, alpha: 1),
        UIColor(red: 1.0, green: 0.45, blue: 0.52, alpha: 1),
        UIColor(red: 0.55, green: 0.85, blue: 1.0, alpha: 1),
        UIColor(red: 1.0, green: 0.62, blue: 0.25, alpha: 1),
        UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1),
        UIColor(red: 0.72, green: 0.55, blue: 1.0, alpha: 1),
    ]

    init(frame: CGRect, kind: String) {
        self.kind = kind
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        seed()
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFramesPerSecond = 30
        l.add(to: .main, forMode: .common)
        link = l
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { link?.invalidate() }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { link?.invalidate(); link = nil }
    }

    private func rnd(_ a: CGFloat, _ b: CGFloat) -> CGFloat { CGFloat.random(in: a...b) }

    private func seed() {
        let w = max(bounds.width, 390), h = max(bounds.height, 844)
        switch kind {
        case "snow":
            for _ in 0..<85 {
                var p = P()
                let near = rnd(0, 1) < 0.35
                p.baseX = rnd(-10, w + 10)
                p.x = p.baseX
                p.y = rnd(-40, h)
                p.vy = near ? rnd(46, 92) : rnd(18, 42)
                p.size = near ? rnd(4, 8.5) : rnd(1.6, 4.2)
                p.alpha = near ? rnd(0.5, 0.9) : rnd(0.22, 0.52)
                p.phase = rnd(0, 6.28)
                p.freq = rnd(0.35, 1.0)
                p.amp = near ? rnd(18, 46) : rnd(8, 24)
                p.vrot = near ? rnd(-0.5, 0.5) : 0
                p.shape = (near && p.size > 5.2) ? 1 : 0
                ps.append(p)
            }
        case "bokeh":
            for _ in 0..<28 {
                var p = P()
                p.x = rnd(-40, w + 40)
                p.y = rnd(-40, h + 40)
                p.vy = rnd(-16, -4)
                p.vx = rnd(-5, 5)
                p.size = rnd(24, 82)
                p.alpha = rnd(0.06, 0.18)
                p.phase = rnd(0, 6.28)
                p.shape = 2
                let cols: [UIColor] = [
                    UIColor(red: 1, green: 0.84, blue: 0.70, alpha: 1),
                    UIColor(red: 0.95, green: 0.70, blue: 0.90, alpha: 1),
                    UIColor(red: 0.72, green: 0.85, blue: 1, alpha: 1),
                    UIColor(red: 0.80, green: 0.95, blue: 0.80, alpha: 1),
                ]
                p.color = cols[Int(rnd(0, 3.99))]
                ps.append(p)
            }
        case "lanterns":
            for i in 0..<5 {
                var p = P()
                p.baseX = w * (CGFloat(i) + 0.65) / 5.3 + rnd(-16, 16)
                p.x = p.baseX
                p.y = rnd(48, 100)
                p.size = rnd(46, 62)
                p.alpha = 0.92
                p.phase = rnd(0, 6.28)
                p.freq = rnd(0.45, 0.8)
                p.amp = rnd(8, 18)
                p.shape = 4
                ps.append(p)
            }
            for _ in 0..<45 {
                var p = P()
                p.baseX = rnd(0, w)
                p.x = p.baseX
                p.y = rnd(-20, h)
                p.vy = rnd(14, 42)
                p.size = rnd(1.2, 3.2)
                p.alpha = rnd(0.25, 0.85)
                p.phase = rnd(0, 6.28)
                p.freq = rnd(0.4, 1.1)
                p.amp = rnd(4, 14)
                p.color = UIColor(red: 1, green: 0.80, blue: 0.36, alpha: 1)
                p.shape = 3
                ps.append(p)
            }
        default: // fireworks
            burstTimer = 0.5
            for _ in 0..<26 {
                var p = P()
                p.baseX = rnd(0, w)
                p.x = p.baseX
                p.y = rnd(-40, h)
                p.vy = rnd(28, 62)
                p.size = rnd(4, 8)
                p.alpha = rnd(0.6, 0.95)
                p.phase = rnd(0, 6.28)
                p.freq = rnd(0.5, 1.2)
                p.amp = rnd(10, 26)
                p.shape = 5
                p.rot = rnd(0, 6.28)
                p.vrot = rnd(-3, 3)
                p.color = Self.palette[Int(rnd(0, CGFloat(Self.palette.count) - 0.01))]
                ps.append(p)
            }
        }
    }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.timestamp
        let dt: CGFloat = lastT == 0 ? 0.033 : CGFloat(min(0.05, max(0.008, now - lastT)))
        lastT = now
        t += dt
        update(dt: dt)
        setNeedsDisplay()
    }

    private func update(dt: CGFloat) {
        let w = bounds.width, h = bounds.height
        if kind == "fireworks" {
            burstTimer -= dt
            if burstTimer <= 0 {
                burstTimer = rnd(0.8, 1.8)
                spawnBurst(w: w, h: h)
            }
        }
        var i = 0
        while i < ps.count {
            var p = ps[i]
            if p.shape == 6 {
                p.life += dt
                p.x += p.vx * dt
                p.y += p.vy * dt
                p.vy += 62 * dt
                if p.life > p.maxLife {
                    ps.remove(at: i)
                    continue
                }
            } else if p.shape == 2 {
                p.x += p.vx * dt
                p.y += p.vy * dt
                if p.y < -90 { p.y = h + 50; p.x = rnd(-40, w + 40) }
            } else {
                p.y += p.vy * dt
                p.x = p.baseX + sin(t * p.freq + p.phase) * p.amp
                if p.shape == 0 || p.shape == 1 || p.shape == 5 { p.rot += p.vrot * dt }
                if p.y > h + 50 {
                    p.y = -30 - rnd(0, 80)
                    p.baseX = rnd(-10, w + 10)
                    p.x = p.baseX
                }
            }
            ps[i] = p
            i += 1
        }
    }

    private func spawnBurst(w: CGFloat, h: CGFloat) {
        let cx = rnd(w * 0.16, w * 0.84)
        let cy = rnd(h * 0.10, h * 0.44)
        let base = Self.palette[Int(rnd(0, CGFloat(Self.palette.count) - 0.01))]
        let n = 44
        for k in 0..<n {
            var p = P()
            let ang = CGFloat(k) / CGFloat(n) * 2 * .pi + rnd(-0.07, 0.07)
            let sp = rnd(70, 210) * (rnd(0, 1) < 0.2 ? 0.55 : 1)
            p.x = cx; p.y = cy
            p.vx = cos(ang) * sp
            p.vy = sin(ang) * sp
            p.size = rnd(1.5, 3.2)
            p.alpha = 1
            p.maxLife = rnd(0.9, 1.6)
            p.color = k % 4 == 0 ? Self.palette[Int(rnd(0, CGFloat(Self.palette.count) - 0.01))] : base
            p.shape = 6
            ps.append(p)
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        for p in ps {
            var a = p.alpha
            if p.shape == 6 { a *= max(0, 1 - p.life / max(0.01, p.maxLife)) }
            if a <= 0.01 { continue }
            switch p.shape {
            case 0:
                ctx.setFillColor(UIColor.white.withAlphaComponent(a).cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - p.size / 2, y: p.y - p.size / 2, width: p.size, height: p.size))
            case 1:
                drawFlake(ctx, x: p.x, y: p.y, size: p.size * 2.5, alpha: a, rot: p.rot)
            case 2:
                drawGlow(ctx, center: CGPoint(x: p.x, y: p.y), radius: p.size, color: p.color.withAlphaComponent(a))
            case 3:
                let tw = 0.55 + 0.45 * sin(t * 2.4 + p.phase)
                ctx.setFillColor(p.color.withAlphaComponent(a * tw).cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - p.size / 2, y: p.y - p.size / 2, width: p.size, height: p.size))
            case 4:
                drawLantern(ctx, x: p.x, y: p.y, size: p.size, alpha: a,
                            rot: sin(t * p.freq + p.phase) * 0.10, swayX: sin(t * p.freq + p.phase) * p.amp)
            case 5:
                ctx.saveGState()
                ctx.translateBy(x: p.x, y: p.y)
                ctx.rotate(by: p.rot)
                ctx.setFillColor(p.color.withAlphaComponent(a).cgColor)
                ctx.fill(CGRect(x: -p.size / 2, y: -p.size * 0.22, width: p.size, height: p.size * 0.44))
                ctx.restoreGState()
            default:
                let ratio = max(0, 1 - p.life / max(0.01, p.maxLife))
                let s = p.size * (0.5 + 0.5 * ratio)
                ctx.setFillColor(p.color.withAlphaComponent(a * 0.25).cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - s * 2, y: p.y - s * 2, width: s * 4, height: s * 4))
                ctx.setFillColor(p.color.withAlphaComponent(a).cgColor)
                ctx.fillEllipse(in: CGRect(x: p.x - s / 2, y: p.y - s / 2, width: s, height: s))
            }
        }
    }

    private func drawFlake(_ ctx: CGContext, x: CGFloat, y: CGFloat, size: CGFloat, alpha: CGFloat, rot: CGFloat) {
        ctx.saveGState()
        ctx.translateBy(x: x, y: y)
        ctx.rotate(by: rot)
        ctx.setStrokeColor(UIColor.white.withAlphaComponent(alpha).cgColor)
        ctx.setLineWidth(max(0.6, size * 0.055))
        ctx.setLineCap(.round)
        let r = size / 2
        for i in 0..<6 {
            let ang = CGFloat(i) * .pi / 3
            let dx = cos(ang), dy = sin(ang)
            ctx.move(to: CGPoint(x: 0, y: 0))
            ctx.addLine(to: CGPoint(x: dx * r, y: dy * r))
            for f in [0.55, 0.8] {
                let bx = dx * r * CGFloat(f), by = dy * r * CGFloat(f)
                for s in [-1.0, 1.0] {
                    let ba = ang + CGFloat(s) * 0.6
                    ctx.move(to: CGPoint(x: bx, y: by))
                    ctx.addLine(to: CGPoint(x: bx + cos(ba) * r * 0.22, y: by + sin(ba) * r * 0.22))
                }
            }
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawGlow(_ ctx: CGContext, center: CGPoint, radius: CGFloat, color: UIColor) {
        let colors = [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
            ctx.drawRadialGradient(g, startCenter: center, startRadius: 0,
                                   endCenter: center, endRadius: radius, options: [])
        }
    }

    private func drawLantern(_ ctx: CGContext, x: CGFloat, y: CGFloat, size: CGFloat, alpha: CGFloat, rot: CGFloat, swayX: CGFloat) {
        let cx = x + swayX
        ctx.saveGState()
        ctx.setStrokeColor(UIColor(white: 0.85, alpha: alpha * 0.45).cgColor)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: x, y: 0))
        ctx.addLine(to: CGPoint(x: cx, y: y - size / 2))
        ctx.strokePath()
        ctx.translateBy(x: cx, y: y)
        ctx.rotate(by: rot)
        let body = CGRect(x: -size * 0.42, y: -size * 0.36, width: size * 0.84, height: size * 0.72)
        ctx.setFillColor(UIColor(red: 0.86, green: 0.13, blue: 0.14, alpha: alpha).cgColor)
        ctx.fillEllipse(in: body)
        ctx.setFillColor(UIColor(red: 1, green: 0.45, blue: 0.3, alpha: alpha * 0.32).cgColor)
        ctx.fillEllipse(in: CGRect(x: -size * 0.26, y: -size * 0.26, width: size * 0.22, height: size * 0.4))
        ctx.setFillColor(UIColor(red: 0.95, green: 0.74, blue: 0.28, alpha: alpha).cgColor)
        ctx.fill(CGRect(x: -size * 0.24, y: -size * 0.42, width: size * 0.48, height: size * 0.09))
        ctx.fill(CGRect(x: -size * 0.24, y: size * 0.33, width: size * 0.48, height: size * 0.09))
        ctx.setStrokeColor(UIColor(red: 0.95, green: 0.74, blue: 0.28, alpha: alpha).cgColor)
        ctx.setLineWidth(max(1, size * 0.03))
        for k in 0..<5 {
            let fx = CGFloat(k - 2) * size * 0.045
            ctx.move(to: CGPoint(x: fx, y: size * 0.42))
            ctx.addLine(to: CGPoint(x: fx * 1.6, y: size * 0.42 + size * 0.28))
        }
        ctx.strokePath()
        ctx.restoreGState()
    }
}

// MARK: - 第三方：SwiftConfettiView（MIT）
// 来源：https://github.com/ugurethemaydin/SwiftConfettiView
// Copyright (c) 2019 Uğur Ethem AYDIN，MIT License（见 THIRDPARTY/SwiftConfettiView/LICENSE）
// 说明：只拷贝了 SwiftConfettiView.swift 并改名为 V1ConfettiView，用于跨年烟花/彩带。
//
//  V1ConfettiView.swift
//  V1ConfettiView
//
//  Created by Uğur Ethem AYDIN on 2019
//

import UIKit
import QuartzCore
import AVFoundation

@MainActor
public class V1ConfettiView: UIView {

    public enum ConfettiType: @unchecked Sendable {
        case confetti
        case triangle
        case star
        case diamond
        case image(UIImage)
        case text(String)       // emoji: .text("🎉")
        case sfSymbol(String)   // SF Symbol: .sfSymbol("star.fill")

        // MARK: v1 migration shims — Xcode Fix-it: "Replace 'X' with 'x'"

        @available(*, unavailable, renamed: "confetti")
        case Confetti

        @available(*, unavailable, renamed: "triangle")
        case Triangle

        @available(*, unavailable, renamed: "star")
        case Star

        @available(*, unavailable, renamed: "diamond")
        case Diamond

        @available(*, unavailable, renamed: "image")
        case Image(UIImage)

        /// Compare types by case (ignoring associated values for image).
        public func isSameType(as other: ConfettiType) -> Bool {
            switch (self, other) {
            case (.confetti, .confetti), (.triangle, .triangle),
                 (.star, .star), (.diamond, .diamond):
                return true
            case let (.text(a), .text(b)):
                return a == b
            case let (.sfSymbol(a), .sfSymbol(b)):
                return a == b
            case let (.image(a), .image(b)):
                return a === b
            default:
                return false
            }
        }
    }

    /// Pre-configured confetti templates.
    public enum Preset {
        /// Showcase burst — intense top-edge explosion with depth, haptic & sound.
        case perfect
        /// 360° firework burst from screen center.
        case firework
        /// Gentle continuous rain from the top edge.
        case rain
    }

    /// Apply a preset template. Call before `startConfetti()`.
    /// You can override individual properties after applying.
    public func applyPreset(_ preset: Preset) {
        switch preset {
        case .perfect:
            type = .confetti
            intensity = 0.82
            emitterOrigin = CGPoint(x: bounds.midX, y: -20)
            spread = .pi
            burstCount = 500
            hapticFeedback = true
            density = 3.0
            addDepth = true
            fadeOut = false
            playSound = true
        case .firework:
            type = .star
            intensity = 0.8
            emitterOrigin = CGPoint(x: bounds.midX, y: bounds.midY * 0.8)
            spread = 2 * .pi
            burstCount = 250
            hapticFeedback = true
            density = 2.0
            addDepth = true
            fadeOut = false
        case .rain:
            type = .confetti
            intensity = 0.75
            emitterOrigin = nil
            spread = .pi
            burstCount = nil
            hapticFeedback = false
            density = 1.5
            addDepth = false
            fadeOut = true
        }
    }

    private var foregroundEmitter: CAEmitterLayer?
    private var backgroundEmitter: CAEmitterLayer?
    private var emitterGeneration: UInt64 = 0
    private var pendingStart: Bool = false

    public var colors: [UIColor] = [
        UIColor(red: 0.95, green: 0.40, blue: 0.27, alpha: 1.0),
        UIColor(red: 1.00, green: 0.78, blue: 0.36, alpha: 1.0),
        UIColor(red: 0.48, green: 0.78, blue: 0.64, alpha: 1.0),
        UIColor(red: 0.30, green: 0.76, blue: 0.85, alpha: 1.0),
        UIColor(red: 0.58, green: 0.39, blue: 0.55, alpha: 1.0)
    ]
    public var intensity: Float = 0.5
    /// 粒子缩放（0.5 = 一半大小）；项目内加的调节项
    public var particleScale: Float = 1.0
    public var type: ConfettiType = .confetti
    public private(set) var isActive: Bool = false

    /// Emission origin point. `nil` = top-edge line (default rain). Set a point for burst/firework.
    public var emitterOrigin: CGPoint? = nil

    /// Direction of emission in radians. `.pi` = downward (default). `3 * .pi / 2` = upward.
    public var emissionAngle: CGFloat = .pi

    /// Emission cone spread in radians. `.pi` = 180° (default). `2 * .pi` = 360° firework.
    public var spread: CGFloat = .pi

    /// Single burst particle count. `nil` = continuous (default). Set a value for one-shot burst.
    public var burstCount: Int? = nil

    /// Trigger haptic feedback on `startConfetti()`.
    public var hapticFeedback: Bool = false

    /// Particle density multiplier. 1.0 = default. Higher values = more particles on screen.
    public var density: Float = 1.0

    /// Called when confetti stops (useful for resetting SwiftUI bindings after burst).
    public var onStop: (() -> Void)? = nil

    /// Enable dual-layer depth effect. Background layer has smaller, slower, dimmer particles.
    /// Inspired by ConfettiKit's parallax technique.
    public var addDepth: Bool = false

    /// Fade out particles when stopping instead of abrupt cut.
    public var fadeOut: Bool = true

    /// Play a celebratory sound on `startConfetti()`.
    public var playSound: Bool = false {
        didSet {
            if playSound { preloadSound() }
            else { audioPlayer = nil }
        }
    }

    /// Custom sound URL. `nil` = built-in confetti sound.
    public var customSoundURL: URL? = nil {
        didSet {
            audioPlayer = nil
            if playSound { preloadSound() }
        }
    }

    private var audioPlayer: AVAudioPlayer?

    required public init?(coder aDecoder: NSCoder) {
        super.init(coder: aDecoder)
        isUserInteractionEnabled = false
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            // View leaving screen — guarantee cleanup regardless of isActive state.
            // Increment generation to invalidate any pending completion blocks.
            pendingStart = false
            emitterGeneration &+= 1
            cleanupEmitters()
            isActive = false
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        updateEmitterGeometry(foregroundEmitter)
        updateEmitterGeometry(backgroundEmitter)

        // Deferred start: if startConfetti() was called before layout (zero bounds),
        // actually start now that we have valid geometry.
        if pendingStart && bounds.size.width > 0 && bounds.size.height > 0 {
            pendingStart = false
            startConfetti()
        }
    }

    private func updateEmitterGeometry(_ emitterLayer: CAEmitterLayer?) {
        guard let emitterLayer = emitterLayer else { return }
        if emitterOrigin != nil { return }  // point emitter — position is user-defined
        emitterLayer.emitterPosition = CGPoint(x: bounds.size.width / 2.0, y: 0)
        emitterLayer.emitterSize = CGSize(width: bounds.size.width, height: 1)
    }

    public func startConfetti() {
        // Defer start if bounds are zero (SwiftUI may call before layout)
        if bounds.size.width <= 0 || bounds.size.height <= 0 {
            pendingStart = true
            return
        }
        pendingStart = false

        // Safety: clean up any existing emitters
        cleanupEmitters()
        emitterGeneration &+= 1

        if hapticFeedback {
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.impactOccurred()
        }

        if playSound {
            playConfettiSound()
        }

        let now = CACurrentMediaTime()

        // Background layer (depth effect) — smaller, slower, dimmer
        if addDepth {
            let bgLayer = createEmitterLayer(
                scale: 0.6,
                scaleRange: 0,
                speed: 0.95,
                birthRateMultiplier: 0.6
            )
            bgLayer.beginTime = now
            bgLayer.opacity = 0.5
            layer.addSublayer(bgLayer)
            backgroundEmitter = bgLayer
            applyAnimations(to: bgLayer)
        }

        // Foreground layer — main confetti
        let fgLayer = createEmitterLayer(
            scale: 0.8,
            scaleRange: 0.1,
            speed: 1.0,
            birthRateMultiplier: 1.0
        )
        fgLayer.beginTime = now
        layer.addSublayer(fgLayer)
        foregroundEmitter = fgLayer
        applyAnimations(to: fgLayer)

        isActive = true
    }

    public func stopConfetti() {
        pendingStart = false
        guard isActive else { return }

        if fadeOut {
            fadeOutAndStop()
        } else {
            cleanupEmitters()
            isActive = false
            onStop?()
        }
    }

    // MARK: - Emitter Layer Creation

    private func createEmitterLayer(
        scale: CGFloat,
        scaleRange: CGFloat,
        speed: Float,
        birthRateMultiplier: Float
    ) -> CAEmitterLayer {
        let emitterLayer = CAEmitterLayer()

        if let origin = emitterOrigin {
            emitterLayer.emitterPosition = origin
            emitterLayer.emitterShape = .point
            emitterLayer.emitterSize = CGSize(width: 1, height: 1)
        } else {
            emitterLayer.emitterPosition = CGPoint(x: bounds.size.width / 2.0, y: 0)
            emitterLayer.emitterShape = .line
            emitterLayer.emitterSize = CGSize(width: bounds.size.width, height: 1)
        }

        emitterLayer.speed = speed

        cellNameCounter = 0
        var cells = [CAEmitterCell]()
        for color in colors {
            let cell = confettiWithColor(color: color)
            cell.scale = scale * CGFloat(particleScale)
            cell.scaleRange = scaleRange
            cell.birthRate *= birthRateMultiplier * density
            cells.append(cell)
        }

        emitterLayer.emitterCells = cells
        return emitterLayer
    }

    private func applyAnimations(to emitterLayer: CAEmitterLayer) {
        if let burst = burstCount, burst > 0 {
            applyBurstAnimation(to: emitterLayer, burstCount: burst)
        } else {
            applyInitialBurstAnimation(to: emitterLayer)
        }
        applyGravityRamp(to: emitterLayer)
    }

    /// Reload emitter cells in-place without removing existing particles.
    /// Old particles finish their life with old settings; new particles use current settings.
    /// Use this for property changes (type, intensity, spread) instead of stop+start.
    public func reloadCells() {
        guard isActive else { return }
        reloadCellsForLayer(foregroundEmitter, scale: 0.8, scaleRange: 0.1, birthRateMultiplier: 1.0)
        if addDepth {
            reloadCellsForLayer(backgroundEmitter, scale: 0.6, scaleRange: 0, birthRateMultiplier: 0.6)
        }
    }

    private func reloadCellsForLayer(
        _ emitterLayer: CAEmitterLayer?,
        scale: CGFloat,
        scaleRange: CGFloat,
        birthRateMultiplier: Float
    ) {
        guard let emitterLayer = emitterLayer else { return }

        // Remove old gravity animations (they reference old cell names)
        if let oldCells = emitterLayer.emitterCells {
            for cell in oldCells {
                if let name = cell.name {
                    emitterLayer.removeAnimation(forKey: "gravity_\(name)")
                }
            }
        }

        // Create new cells with current properties
        cellNameCounter = 0
        var cells = [CAEmitterCell]()
        for color in colors {
            let cell = confettiWithColor(color: color)
            cell.scale = scale * CGFloat(particleScale)
            cell.scaleRange = scaleRange
            cell.birthRate *= birthRateMultiplier * density
            cells.append(cell)
        }
        emitterLayer.emitterCells = cells

        // Re-apply gravity ramp for new cells
        applyGravityRamp(to: emitterLayer)
    }

    private func cleanupEmitters() {
        foregroundEmitter?.removeAllAnimations()
        foregroundEmitter?.removeFromSuperlayer()
        foregroundEmitter = nil
        backgroundEmitter?.removeAllAnimations()
        backgroundEmitter?.removeFromSuperlayer()
        backgroundEmitter = nil
    }

    // MARK: - Burst Animations

    /// One-shot burst: high initial emission that tapers to zero.
    private func applyBurstAnimation(to emitterLayer: CAEmitterLayer, burstCount: Int) {
        let cellBirthRate = 10.0 * intensity * density
        let totalBirthRate = cellBirthRate * Float(colors.count)
        let duration = totalBirthRate > 0 ? max(Double(burstCount) / Double(totalBirthRate), 0.5) : 1.0

        let anim = CAKeyframeAnimation(keyPath: #keyPath(CAEmitterLayer.birthRate))
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeIn)
        anim.values = [3, 1, 0, 0]
        anim.keyTimes = [0, 0.15, 0.5, 1]
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false

        // Only trigger stopConfetti from the foreground layer's completion
        if emitterLayer === foregroundEmitter {
            let capturedGeneration = emitterGeneration
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self = self, self.emitterGeneration == capturedGeneration else { return }
                self.foregroundEmitter?.birthRate = 0
                self.backgroundEmitter?.birthRate = 0
                self.isActive = false
                self.onStop?()
            }
            emitterLayer.add(anim, forKey: "burstBirthRate")
            CATransaction.commit()
        } else {
            emitterLayer.add(anim, forKey: "burstBirthRate")
        }
    }

    /// Continuous mode: initial burst (3x birthRate) settling to steady rain (1x).
    private func applyInitialBurstAnimation(to emitterLayer: CAEmitterLayer) {
        let anim = CABasicAnimation(keyPath: #keyPath(CAEmitterLayer.birthRate))
        anim.fromValue = 3.0
        anim.toValue = 1.0
        anim.duration = 0.5
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        emitterLayer.add(anim, forKey: "initialBurst")
    }

    /// Gravity ramp: particles float briefly then accelerate downward.
    private func applyGravityRamp(to emitterLayer: CAEmitterLayer) {
        guard let cells = emitterLayer.emitterCells else { return }
        for cell in cells {
            guard let name = cell.name else { continue }
            let gravityAnim = CAKeyframeAnimation(keyPath: "emitterCells.\(name).yAcceleration")
            gravityAnim.duration = 6.0
            gravityAnim.keyTimes = [0, 0.05, 0.1, 0.5, 1]
            gravityAnim.values = [0, 0, 100, 400, 600]
            gravityAnim.fillMode = .forwards
            gravityAnim.isRemovedOnCompletion = false
            emitterLayer.add(gravityAnim, forKey: "gravity_\(name)")
        }
    }

    // MARK: - Fade Out

    private func fadeOutAndStop() {
        let capturedGeneration = emitterGeneration
        let fadeDuration = 1.0

        // Mark inactive IMMEDIATELY so startConfetti() can be called again
        // without waiting for the fade animation to complete.
        foregroundEmitter?.birthRate = 0
        backgroundEmitter?.birthRate = 0
        isActive = false
        onStop?()

        let fadeAnim = CABasicAnimation(keyPath: #keyPath(CAEmitterLayer.opacity))
        fadeAnim.fromValue = 1.0
        fadeAnim.toValue = 0.0
        fadeAnim.duration = fadeDuration
        fadeAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fadeAnim.fillMode = .forwards
        fadeAnim.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self = self, self.emitterGeneration == capturedGeneration else { return }
            self.cleanupEmitters()
        }

        foregroundEmitter?.add(fadeAnim, forKey: "fadeOut")
        backgroundEmitter?.add(fadeAnim, forKey: "fadeOut")

        CATransaction.commit()
    }

    // MARK: - Cell Configuration

    private func imageForType(_ type: ConfettiType) -> UIImage? {
        let fileName: String

        switch type {
        case .confetti:
            fileName = "confetti"
        case .triangle:
            fileName = "triangle"
        case .star:
            fileName = "star"
        case .diamond:
            fileName = "diamond"
        case let .image(customImage):
            return customImage
        case let .text(string):
            return imageFromText(string)
        case let .sfSymbol(name):
            return imageFromSFSymbol(name)
        }

        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let podBundle = Bundle(for: V1ConfettiView.self)
        let bundlePath = podBundle.path(forResource: "V1ConfettiView", ofType: "bundle")
        let bundle = bundlePath.flatMap { Bundle(path: $0) } ?? podBundle
        #endif

        if let image = UIImage(named: fileName, in: bundle, compatibleWith: nil) {
            return image
        }

        guard let path = bundle.path(forResource: fileName, ofType: "png"),
              let image = UIImage(contentsOfFile: path) else {
            return nil
        }
        return image
    }

    private var cellNameCounter = 0

    private func confettiWithColor(color: UIColor) -> CAEmitterCell {
        let confetti = CAEmitterCell()
        confetti.name = "cell_\(cellNameCounter)"
        cellNameCounter += 1

        confetti.birthRate = 10.0 * intensity
        confetti.lifetime = 14.0 * intensity
        confetti.lifetimeRange = 0
        confetti.velocity = CGFloat(350.0 * intensity)
        confetti.velocityRange = CGFloat(100.0 * intensity)
        confetti.emissionLongitude = emissionAngle
        confetti.emissionRange = spread
        confetti.spin = CGFloat(3.5 * intensity)
        confetti.spinRange = CGFloat(4.0 * intensity)
        confetti.scaleRange = CGFloat(intensity)
        confetti.scaleSpeed = CGFloat(-0.1 * intensity)
        confetti.alphaSpeed = (burstCount != nil) ? -0.03 : -0.1
        confetti.yAcceleration = 0
        confetti.contents = imageForType(type)?.cgImage

        // Preserve natural colors for text/emoji; apply tint for other types
        if case .text = type {
            confetti.color = UIColor.white.cgColor
        } else {
            confetti.color = color.cgColor
        }

        return confetti
    }

    // MARK: - Image Generators

    private func imageFromText(_ text: String) -> UIImage? {
        let size = CGSize(width: 36, height: 36)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28)
            ]
            let textSize = (text as NSString).size(withAttributes: attributes)
            let origin = CGPoint(
                x: (size.width - textSize.width) / 2,
                y: (size.height - textSize.height) / 2
            )
            (text as NSString).draw(at: origin, withAttributes: attributes)
        }
    }

    private func imageFromSFSymbol(_ name: String) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: 36)
        guard let symbol = UIImage(systemName: name, withConfiguration: config)?
            .withTintColor(.white, renderingMode: .alwaysOriginal) else {
            return nil
        }
        let renderer = UIGraphicsImageRenderer(size: symbol.size)
        return renderer.image { ctx in
            symbol.draw(in: CGRect(origin: .zero, size: symbol.size))
        }
    }

    // MARK: - Sound

    private func soundURL() -> URL? {
        if let custom = customSoundURL { return custom }
        #if SWIFT_PACKAGE
        return Bundle.module.url(forResource: "confetti", withExtension: "mp3")
        #else
        let podBundle = Bundle(for: V1ConfettiView.self)
        if let bundlePath = podBundle.path(forResource: "V1ConfettiView", ofType: "bundle"),
           let resBundle = Bundle(path: bundlePath) {
            return resBundle.url(forResource: "confetti", withExtension: "mp3")
        } else {
            return podBundle.url(forResource: "confetti", withExtension: "mp3")
        }
        #endif
    }

    private func preloadSound() {
        guard audioPlayer == nil, let url = soundURL() else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.prepareToPlay()
        } catch {
            // Silently fail — sound is optional
        }
    }

    private func playConfettiSound() {
        if audioPlayer == nil { preloadSound() }
        audioPlayer?.currentTime = 0
        audioPlayer?.play()
    }
}


/// 跨年烟花 / 彩带 overlay：用 SwiftConfettiView（MIT）的 firework / rain 预设
final class V1ConfettiOverlayView: UIView {
    private let confetti = V1ConfettiView()
    private let kind: String
    private var timer: Timer?
    private let cols: [UIColor] = [
        UIColor(red: 1.0, green: 0.84, blue: 0.40, alpha: 1),
        UIColor(red: 1.0, green: 0.42, blue: 0.45, alpha: 1),
        UIColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1),
        UIColor(red: 0.55, green: 0.82, blue: 1.0, alpha: 1),
        UIColor(red: 1.0, green: 0.65, blue: 0.25, alpha: 1),
    ]
    init(frame: CGRect, kind: String) {
        self.kind = kind
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        confetti.frame = bounds
        confetti.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        confetti.isUserInteractionEnabled = false
        confetti.playSound = false
        confetti.hapticFeedback = false
        addSubview(confetti)
        if kind == "confetti" {
            confetti.applyPreset(.rain)
            confetti.type = .text("🎊")
            confetti.colors = cols
            confetti.intensity = 0.45
            confetti.density = 0.9
            confetti.particleScale = 0.55
            confetti.playSound = false
            confetti.hapticFeedback = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.confetti.startConfetti() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.fire() }
            timer = Timer.scheduledTimer(withTimeInterval: 3.8, repeats: true) { [weak self] _ in self?.fire() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { timer?.invalidate() }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { timer?.invalidate(); timer = nil; confetti.stopConfetti() }
    }
    private func fire() {
        let w = bounds.width, h = bounds.height
        guard w > 0, h > 0 else { return }
        confetti.applyPreset(.firework)
        confetti.type = .text("✨")
        confetti.colors = cols
        confetti.particleScale = 0.5
        confetti.intensity = 0.32
        confetti.density = 0.55
        confetti.burstCount = 90
        confetti.spread = .pi * 1.5
        confetti.playSound = false
        confetti.hapticFeedback = false
        // 只在上方 1/4 的小范围里放，避免盖住歌词/操作区
        confetti.emitterOrigin = CGPoint(x: CGFloat.random(in: 0.28...0.72) * w,
                                         y: CGFloat.random(in: 0.06...0.22) * h)
        confetti.startConfetti()
    }
}


// MARK: - 背景烟花（移植自 MIT 的 KoCMoHaBTa/Fireworks-Confetti，iMessage 风格 CAEmitter 烟花）
// 来源：https://github.com/KoCMoHaBTa/Fireworks-Confetti （MIT，Copyright (c) 2021 Milen Halachev）
// 原始注释：Based on https://github.com/bryce-co/RecreatingiMessageConfetti
// 改动：去掉音效；spark.png 以 base64 内嵌；画在内容后面的背景层上。

final class V1FireworkBackgroundView: UIView {
    private var layers: [CAEmitterLayer] = []
    private var timer: Timer?

    private static let sparkImage: UIImage? = {
        guard let data = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAKQWlDQ1BJQ0MgUHJvZmlsZQAASA2dlndUU9kWh8+9N73QEiIgJfQaegkg0jtIFQRRiUmAUAKGhCZ2RAVGFBEpVmRUwAFHhyJjRRQLg4Ji1wnyEFDGwVFEReXdjGsJ7601896a/cdZ39nnt9fZZ+9917oAUPyCBMJ0WAGANKFYFO7rwVwSE8vE9wIYEAEOWAHA4WZmBEf4RALU/L09mZmoSMaz9u4ugGS72yy/UCZz1v9/kSI3QyQGAApF1TY8fiYX5QKUU7PFGTL/BMr0lSkyhjEyFqEJoqwi48SvbPan5iu7yZiXJuShGlnOGbw0noy7UN6aJeGjjAShXJgl4GejfAdlvVRJmgDl9yjT0/icTAAwFJlfzOcmoWyJMkUUGe6J8gIACJTEObxyDov5OWieAHimZ+SKBIlJYqYR15hp5ejIZvrxs1P5YjErlMNN4Yh4TM/0tAyOMBeAr2+WRQElWW2ZaJHtrRzt7VnW5mj5v9nfHn5T/T3IevtV8Sbsz55BjJ5Z32zsrC+9FgD2JFqbHbO+lVUAtG0GQOXhrE/vIADyBQC03pzzHoZsXpLE4gwnC4vs7GxzAZ9rLivoN/ufgm/Kv4Y595nL7vtWO6YXP4EjSRUzZUXlpqemS0TMzAwOl89k/fcQ/+PAOWnNycMsnJ/AF/GF6FVR6JQJhIlou4U8gViQLmQKhH/V4X8YNicHGX6daxRodV8AfYU5ULhJB8hvPQBDIwMkbj96An3rWxAxCsi+vGitka9zjzJ6/uf6Hwtcim7hTEEiU+b2DI9kciWiLBmj34RswQISkAd0oAo0gS4wAixgDRyAM3AD3iAAhIBIEAOWAy5IAmlABLJBPtgACkEx2AF2g2pwANSBetAEToI2cAZcBFfADXALDIBHQAqGwUswAd6BaQiC8BAVokGqkBakD5lC1hAbWgh5Q0FQOBQDxUOJkBCSQPnQJqgYKoOqoUNQPfQjdBq6CF2D+qAH0CA0Bv0BfYQRmALTYQ3YALaA2bA7HAhHwsvgRHgVnAcXwNvhSrgWPg63whfhG/AALIVfwpMIQMgIA9FGWAgb8URCkFgkAREha5EipAKpRZqQDqQbuY1IkXHkAwaHoWGYGBbGGeOHWYzhYlZh1mJKMNWYY5hWTBfmNmYQM4H5gqVi1bGmWCesP3YJNhGbjS3EVmCPYFuwl7ED2GHsOxwOx8AZ4hxwfrgYXDJuNa4Etw/XjLuA68MN4SbxeLwq3hTvgg/Bc/BifCG+Cn8cfx7fjx/GvyeQCVoEa4IPIZYgJGwkVBAaCOcI/YQRwjRRgahPdCKGEHnEXGIpsY7YQbxJHCZOkxRJhiQXUiQpmbSBVElqIl0mPSa9IZPJOmRHchhZQF5PriSfIF8lD5I/UJQoJhRPShxFQtlOOUq5QHlAeUOlUg2obtRYqpi6nVpPvUR9Sn0vR5Mzl/OX48mtk6uRa5Xrl3slT5TXl3eXXy6fJ18hf0r+pvy4AlHBQMFTgaOwVqFG4bTCPYVJRZqilWKIYppiiWKD4jXFUSW8koGStxJPqUDpsNIlpSEaQtOledK4tE20Otpl2jAdRzek+9OT6cX0H+i99AllJWVb5SjlHOUa5bPKUgbCMGD4M1IZpYyTjLuMj/M05rnP48/bNq9pXv+8KZX5Km4qfJUilWaVAZWPqkxVb9UU1Z2qbapP1DBqJmphatlq+9Uuq43Pp893ns+dXzT/5PyH6rC6iXq4+mr1w+o96pMamhq+GhkaVRqXNMY1GZpumsma5ZrnNMe0aFoLtQRa5VrntV4wlZnuzFRmJbOLOaGtru2nLdE+pN2rPa1jqLNYZ6NOs84TXZIuWzdBt1y3U3dCT0svWC9fr1HvoT5Rn62fpL9Hv1t/ysDQINpgi0GbwaihiqG/YZ5ho+FjI6qRq9Eqo1qjO8Y4Y7ZxivE+41smsImdSZJJjclNU9jU3lRgus+0zwxr5mgmNKs1u8eisNxZWaxG1qA5wzzIfKN5m/krCz2LWIudFt0WXyztLFMt6ywfWSlZBVhttOqw+sPaxJprXWN9x4Zq42Ozzqbd5rWtqS3fdr/tfTuaXbDdFrtOu8/2DvYi+yb7MQc9h3iHvQ732HR2KLuEfdUR6+jhuM7xjOMHJ3snsdNJp9+dWc4pzg3OowsMF/AX1C0YctFx4bgccpEuZC6MX3hwodRV25XjWuv6zE3Xjed2xG3E3dg92f24+ysPSw+RR4vHlKeT5xrPC16Il69XkVevt5L3Yu9q76c+Oj6JPo0+E752vqt9L/hh/QL9dvrd89fw5/rX+08EOASsCegKpARGBFYHPgsyCRIFdQTDwQHBu4IfL9JfJFzUFgJC/EN2hTwJNQxdFfpzGC4sNKwm7Hm4VXh+eHcELWJFREPEu0iPyNLIR4uNFksWd0bJR8VF1UdNRXtFl0VLl1gsWbPkRoxajCCmPRYfGxV7JHZyqffS3UuH4+ziCuPuLjNclrPs2nK15anLz66QX8FZcSoeGx8d3xD/iRPCqeVMrvRfuXflBNeTu4f7kufGK+eN8V34ZfyRBJeEsoTRRJfEXYljSa5JFUnjAk9BteB1sl/ygeSplJCUoykzqdGpzWmEtPi000IlYYqwK10zPSe9L8M0ozBDuspp1e5VE6JA0ZFMKHNZZruYjv5M9UiMJJslg1kLs2qy3mdHZZ/KUcwR5vTkmuRuyx3J88n7fjVmNXd1Z752/ob8wTXuaw6thdauXNu5Tnddwbrh9b7rj20gbUjZ8MtGy41lG99uit7UUaBRsL5gaLPv5sZCuUJR4b0tzlsObMVsFWzt3WazrWrblyJe0fViy+KK4k8l3JLr31l9V/ndzPaE7b2l9qX7d+B2CHfc3em681iZYlle2dCu4F2t5czyovK3u1fsvlZhW3FgD2mPZI+0MqiyvUqvakfVp+qk6oEaj5rmvep7t+2d2sfb17/fbX/TAY0DxQc+HhQcvH/I91BrrUFtxWHc4azDz+ui6rq/Z39ff0TtSPGRz0eFR6XHwo911TvU1zeoN5Q2wo2SxrHjccdv/eD1Q3sTq+lQM6O5+AQ4ITnx4sf4H++eDDzZeYp9qukn/Z/2ttBailqh1tzWibakNml7THvf6YDTnR3OHS0/m/989Iz2mZqzymdLz5HOFZybOZ93fvJCxoXxi4kXhzpXdD66tOTSna6wrt7LgZevXvG5cqnbvfv8VZerZ645XTt9nX297Yb9jdYeu56WX+x+aem172296XCz/ZbjrY6+BX3n+l37L972un3ljv+dGwOLBvruLr57/17cPel93v3RB6kPXj/Mejj9aP1j7OOiJwpPKp6qP6391fjXZqm99Oyg12DPs4hnj4a4Qy//lfmvT8MFz6nPK0a0RupHrUfPjPmM3Xqx9MXwy4yX0+OFvyn+tveV0auffnf7vWdiycTwa9HrmT9K3qi+OfrW9m3nZOjk03dp76anit6rvj/2gf2h+2P0x5Hp7E/4T5WfjT93fAn88ngmbWbm3/eE8/syOll+AAAJwUlEQVR4AeWb2Xbktg5F7ZvOzfj/f5p5cLApbfURilKpyu68BGvRAElM55AsD528vvwL8vb29vpImdfX17dH/J/1rb5eHmrsaqETwPfqTYF/KUI+lIAJ6BnY2VryOiNgt/aRZHwIAQ14AjyyAZx7zHcg2zz3NvsjiHgXAQfABXZPA3omAryqX95DBAR8mnVxtnYBOOCTgD43vT6CZV0b7XDdPeZKtbN8wD5LxEMEWKyq23xqgV7RAkgt4Cs647AHEc+QIICe8GZ+AL6D/V8FstZ19+t1j0D/XbnY67r7l8tyex4hoTDdfwIBnCIC0e5AmR8NY1OTp4MRMKD7INZ9NTmUcROYXCXi9AkEeAoj2Tx2B/vVutZ1+pmDfIokdMB/lQNrXZODdcTYZbZ8HURcIeGUgDUjxRAbRycgbADPBvndzxhz1fYGIMEL+M/ax3aQQ9scxtXWEAhhD31XDgmI0yeJxdAC6YDJxRo6R/cjnjwpNOtJCxANATlcSyLM441gPsCD4d4tmBIQ4BO44AFEA4JFf12DXOi0Z0RIoCQIPglI0H9UTuZoBvFo48vc7CSB9btP4YaAi+CJ68D/X2uA71pCjLlHgOAF/HvlxKYegzng8UPSZv4QCTcEkKGks2vTaIF42gB2fLPaaslIEsxljbwBM/AA/m2ti+7xtTSE2HH1S0OCNnW0y9zLjoA4fbwIdFDUE/DkBY0GMOPbsF3rJBBPvk6A7ztPHsCCp9cEb2+1PCRBYmd+3sL082BHwJrIxGgLSgD+efKCBDjju1U7d98Y4gWSDXJi/fQF/2vteYPsxx5r6+Z0AS8Z+RxcI2aTjYB2+jhYxKLeAGI8fQACejaSBP2J9QaQF6FJhjeAK++1T/AZl+QJmBzYamz8NuCzW7ARUI6IoNUdvCfptffUv69YB2Rg521IAqhJ3gRB094ACQA8cdSU/B7XwXcCJKFSDNnIcGEQcHL6NElRGsCXIRhOPwn4oeaMJEISjDFHBzIjQPDESEAnjbiz4UFuwPstILmis5omBW8D3oAE74lLQCcBkvA3llwzAngCfgDy/vEX/Mw/gRPrIL97AD+9BUlA+Q6RAHSSgC9NeZpHJPxYPnkLniGgg6cPBDACRfts0M7dJwYixLPdglrb5FO7/jp38LAKAZIA+CRAwGpvgU/AG0C8t4kaSIICCLdAvzx5T1WA+qqNY04N/KYk5DOgECLwZfZ5TgKGBMxugJ8DPgVJQEvAvfecoGbgIQkC8EvAfGACnPw+H3q17xmu2v78nUECWEQMQJtE8PgyJCFvQZIA6Bz4dQLITQ2kgxPA0T5A/U5BbmyfjD1Ckv0npptn0AmouCkJJJMIih2RABE5aJC5MdTLxmq6EcAJCx4fpJMjeD4kk1gJyHhyJHjy3UgSkM7aNktiCSBGQBKRH4w0ZnOevDobpAYiSAiwadbzzXvtAW6t7IGeGPZp3+JIPW7B+tn3lgRU/CYZYDKTW8wGbEiQrndtg+bbipUh2E6Kb95cs1r2Y3/mTwxZa2cTrCMb2qlNaAG0Rbu20b6eseQzPzU5kT4nHvDmOcrrfs+fNcyNRtTjJpBgJhmELQmpJUJNrmxEO2O0zU9tGhnNrFof41MnYOvpn9r8aupMJQnAOcXg1FnkzLbp7pO5ZvW6/1Ge7ue855/VkOyBNQkQfAZpp8bOQfGcH9nkzz3mCGtI6vSb2Uc1e56ROHI73zSJ/tMyIyCviHZq7Bx8guf8yIbo3GOO9LWcH9lHNc2XutvMN8knQLGUWXG/Xd3T/mjb/bjOZ3W6/1Ge7ud81nPHlPPxbWa3sE56Iguk9nu0mh9WbDh1xvR3TjlrpR925tCmhnXUPY65OdW1NBduAE6Ip2OQ2gI2gbaRrv2FJNf5JPdDizrk7U+v18h47Fne9MnezGX/qa3P2pB8Aq6hM8iEFrGwTfmLib+ZuU7uI/CdkKxh/EzPatmP/ZkrMSS2nZ0EZIC2yUxusWwum5r9JcfTJif1mB8RQH5zm5ecDtfQ+qHtyz7tWxypy72ue/2XaCXTz4B0NhGa5L1BG8s/YM5O3jzkmN2Knh+A5CbvbFg3iaA38lsLnVhqeit5A9jNABMJXJZh3AZt0l+EZuDJKUD3IcEPRPapYR3zA/yXyZCQToL9dSISU6XbiwTghGRTNm7zJLY5CaCZ/EXl3uleJUBiIeDnGBKSJNCLN+EIfLkMkQznL5/Wt9CBd/CejiTQIGAAn6B83xQwh7ESdUYSBDOOCJAMiIAEbwEx9CYB1PQGCxo9JP/J3BvgHjoDTCIICgGAOAdzh0TO4t5LwE9VBwLyFkDAlRuwgS//nSQB6YQNCAABnpNFSwCFPW214I1N0vDnc0LSiOn+nqCAOGHBevJHJNAXg5oOD4F+ctT0swwC2jNgNwNIJBgap0FBqxOMDfhc8PcvOY8SIAmevETkE5AwCaQ+PSeGmi6S15+VvAHMCVKw+y2AZcB6gtgJXrJoAl+a8/S9AX4GkAMhxjhACIg4P+y8Can9DMC/3wBzJgmJrUIW2Qg4uQUkAySg0DQp8A4+gUgAfyD1/V+5AYKBgCTB2yAp7EkWPXnzOvjaWqSfPqsbAasPKpkiGSIBy2z5muC9LfjTTIL3Z4T8juENIpOxADDWeElQe+oJXsIkQQLQ5HaUeSs7AtotIBCxwWW2kKFtcn0kQCCc0Oz0ZwT0WEkgh4DVnrzgPX30FPjs9AGxI4CFVQCUJ0xShDXApST4PMV+8tTK99/zU8N4CZSEmdbHGOId9KSk7dqmbwiIW9ADJYFgirvPOjaaZhieDPkd/qzA6R/dAOPJ7yCXYNMWONra9kI/jtP/bPaGgAr0NyVOSJAsIxRAct1CNkGz5KVZtMDVCb62h5DDeEkQoESgXUsfbGIZ9qI+BV/+h08gScCPhAqFFBu3AUDaJDYEABjbk5eAfAI9j6AE3QG7b90OvsotBzmMky/TG9D8aa7fhl4wAdCcgAGQwDt4SxGfOQQm0K7dn/VBTnJdEk/h0Hn9R0T38TcGLaDUHbBzY1OTV/CpE2C3JSp15sG+e/VHwCP/21wQkQQkGOwkIufdj3lKgk/bE+46fbCRoY++3S0u+6/8Rag3svdoswMS8JoBPFtrmce0g7o3J+hp8CP4UQLWoCRNO7XAcdfOfdYR1wTBmnaCd90156kvXXkCUh6+AS1YACxrX9WZKu0kgPV786eAW/BdBEQSQbN0xe5+zAWKjeR8aj/y1peUt18/hADTxueDS0nG2Zp76ATr+m7tI4BviZ/5DDD4TE/I0H1GinvoHVg3PhK0OUexL0VAFlkL3QO+C/lSgHdFasIT+AcDVfh0vBU3zQAAAABJRU5ErkJggg==") else { return nil }
        return UIImage(data: data)
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.burst() }
        timer = Timer.scheduledTimer(withTimeInterval: 3.6, repeats: true) { [weak self] _ in self?.burst() }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { timer?.invalidate() }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { timer?.invalidate(); timer = nil }
    }

    private func makeCells() -> [CAEmitterCell] {
        (0..<5).map { index -> CAEmitterCell in
            let birthRate: Float = (Float(index + 1) / 5.0) + 0.5
            let lifetime: Float = .random(in: 0.75...1.25)
            let locationCell = CAEmitterCell()
            locationCell.scale = 0.0
            locationCell.birthRate = birthRate
            locationCell.lifetime = lifetime
            locationCell.color = UIColor.white.cgColor
            locationCell.redRange = 1
            locationCell.greenRange = 1
            locationCell.blueRange = 1
            locationCell.velocity = 200
            locationCell.velocityRange = 50
            locationCell.emissionLongitude = CGFloat.random(in: -CGFloat.pi...CGFloat.pi)
            locationCell.emissionRange = .pi
            let fireworkCell = CAEmitterCell()
            fireworkCell.contents = Self.sparkImage?.cgImage
            fireworkCell.name = "Firework"
            fireworkCell.birthRate = 40000.0
            fireworkCell.lifetime = 2
            fireworkCell.beginTime = CFTimeInterval(0.9 * lifetime)
            fireworkCell.duration = CFTimeInterval(0.1 * lifetime)
            fireworkCell.velocity = CGFloat.random(in: 50...160)
            fireworkCell.emissionRange = 360.0 * (.pi / 180.0)
            fireworkCell.spin = 114.6 * (.pi / 180.0)
            fireworkCell.scale = 0.1
            fireworkCell.scaleSpeed = 0.057
            fireworkCell.alphaSpeed = -0.6
            fireworkCell.color = UIColor.white.cgColor
            locationCell.emitterCells = [fireworkCell]
            return locationCell
        }
    }

    private func burst() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        // 每轮新开一层（不打断上一轮还没落完的火花），8 秒后移除，保持连续但不突兀
        let e = CAEmitterLayer()
        e.frame = bounds
        e.emitterPosition = CGPoint(x: bounds.midX, y: bounds.height * 0.46)
        e.beginTime = CACurrentMediaTime()
        e.emitterCells = makeCells()
        layer.addSublayer(e)
        layers.append(e)
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self, weak e] in
            e?.removeFromSuperlayer()
            if let e { self?.layers.removeAll { $0 === e } }
        }
    }
}


// MARK: - 遥控页面（WKWebView 打开 Windows/安卓的 /remote 页面）

final class V1RemoteControlWebController: UIViewController, WKNavigationDelegate {
    private let url: URL
    private let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())

    init(url: URL, title: String) {
        self.url = url
        super.init(nibName: nil, bundle: nil)
        self.title = title
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "关闭", style: .plain, target: self, action: #selector(close))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "刷新", style: .plain, target: self, action: #selector(reload))
        web.translatesAutoresizingMaskIntoConstraints = false
        web.navigationDelegate = self
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        web.load(URLRequest(url: url))
    }
    @objc private func close() { dismiss(animated: true) }
    @objc private func reload() { web.reload() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        V1Toast.show("遥控页面加载失败：\(error.localizedDescription)")
    }
}


// MARK: - iOS 手机遥控服务端（局域网被遥控：Windows / 安卓 / 浏览器打开 /remote）
// API 与 Windows 版一致：/remote 页面 + /remote/api/{state,lib,cmd,ping}?code=xxxxxx

final class V1RemoteServer {
    static let shared = V1RemoteServer()
    private let key = "v1.remote"
    private let ud = UserDefaults.standard
    private var conf: [String: Any] { ud.dictionary(forKey: key) ?? [:] }

    var enabled: Bool { (conf["enabled"] as? Bool) ?? false }
    var code: String {
        if let c = conf["code"] as? String, c.count >= 4 { return c }
        let c = String(format: "%06d", Int.random(in: 0...999_999))
        var d = conf; d["code"] = c; ud.set(d, forKey: key); return c
    }

    func setEnabled(_ on: Bool) -> [String: Any] {
        var d = conf; d["enabled"] = on
        if (d["code"] as? String)?.isEmpty != false {
            d["code"] = String(format: "%06d", Int.random(in: 0...999_999))
        }
        ud.set(d, forKey: key)
        if on { startServerIfNeeded() }
        return info()
    }
    func regenCode() -> [String: Any] {
        var d = conf; d["code"] = String(format: "%06d", Int.random(in: 0...999_999)); ud.set(d, forKey: key)
        return info()
    }
    func startIfNeeded() { if enabled { startServerIfNeeded() } }
    private func startServerIfNeeded() {
        if LocalServer.shared.port != 0 { return }
        if let d = Bundle.main.url(forResource: "web", withExtension: nil) {
            _ = try? LocalServer.shared.start(rootDir: d)
        }
    }
    func info() -> [String: Any] {
        startServerIfNeeded()
        let p = Int(LocalServer.shared.port)
        let urls = Self.lanAddresses().map { "http://\($0):\(p)/remote" }
        return ["ok": true, "enabled": enabled, "code": code, "port": p,
                "url": urls.first ?? "", "urls": urls]
    }

    static func lanAddresses() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            if (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
               let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let r = getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host,
                                    socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                if r == 0 {
                    let ip = String(cString: host)
                    if ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("172.") {
                        if !ip.hasPrefix("169.254.") { out.append(ip) }
                    }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return out
    }

    func canHandle(_ path: String) -> Bool {
        path == "/remote" || path.hasPrefix("/remote/") || path.hasPrefix("/remote?")
    }

    private func isLANClient(_ host: String) -> Bool {
        var h = host.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("["), let close = h.firstIndex(of: "]") {
            h = String(h[h.index(after: h.startIndex)..<close])
        }
        if h.contains(":"), let r = h.range(of: "ffff:", options: .caseInsensitive) {
            h = String(h[r.upperBound...])
        }
        if h == "localhost" || h == "::1" || h.hasPrefix("127.") { return true }
        if h.hasPrefix("10.") || h.hasPrefix("192.168.") || h.hasPrefix("169.254.") { return true }
        if h.hasPrefix("172.") {
            let parts = h.split(separator: ".")
            if parts.count > 1, let b = Int(parts[1]), (16...31).contains(b) { return true }
        }
        return false
    }
    private func isLANHost(_ host: String) -> Bool { isLANClient(host) }

    func handle(method: String, path: String, query: [String: String],
                clientHost: String, conn: NWConnection) {
        guard isLANClient(clientHost) else {
            LocalServer.shared.sendHTTP(status: 403, contentType: "text/plain; charset=utf-8",
                                        body: Data("仅限局域网访问".utf8), on: conn)
            return
        }
        let route = path.split(separator: "?").first.map(String.init) ?? path
        if route == "/remote" || route == "/remote/" || route == "/remote/index.html" {
            LocalServer.shared.sendHTTP(status: 200, contentType: "text/html; charset=utf-8",
                                        body: Data(Self.pageHTML.utf8), on: conn)
            return
        }
        guard route.hasPrefix("/remote/api/") else {
            LocalServer.shared.respondJSON(["ok": false, "reason": "Not Found"], on: conn)
            return
        }
        let api = String(route.dropFirst("/remote/api/".count))
        guard enabled else {
            LocalServer.shared.respondJSON(["ok": false, "reason": "手机遥控未开启（请在 iOS 设置 → 关于 → 手机遥控 打开）"], on: conn)
            return
        }
        guard let c = query["code"], c == code else {
            LocalServer.shared.respondJSON(["ok": false, "needPair": true, "reason": "配对码不对"], on: conn)
            return
        }
        switch api {
        case "state":
            let st = MainActor.assumeIsolated { self.stateDict() }
            LocalServer.shared.respondJSON(["ok": true, "state": st], on: conn)
        case "lib":
            var rows = self.libraryRows()
            let q = (query["q"] ?? "").lowercased()
            if !q.isEmpty {
                rows = rows.filter {
                    let t = (($0["t"] as? String) ?? "").lowercased()
                    let a = (($0["ar"] as? String) ?? "").lowercased()
                    let al = (($0["al"] as? String) ?? "").lowercased()
                    return t.contains(q) || a.contains(q) || al.contains(q)
                }
            }
            let off = max(0, Int(query["offset"] ?? "") ?? 0)
            let limit = min(300, max(1, Int(query["limit"] ?? "") ?? 100))
            LocalServer.shared.respondJSON(["ok": true, "total": rows.count,
                                            "items": Array(rows.dropFirst(off).prefix(limit))], on: conn)
        case "cmd":
            let cmd = query["cmd"] ?? ""
            let value = query["value"] ?? ""
            Task { @MainActor in
                let r = await self.command(cmd, value: value)
                LocalServer.shared.respondJSON(r, on: conn)
            }
        case "ping":
            LocalServer.shared.respondJSON(["ok": true, "enabled": enabled, "port": Int(LocalServer.shared.port)], on: conn)
        default:
            LocalServer.shared.respondJSON(["ok": false, "reason": "未知接口：\(api)"], on: conn)
        }
    }

    @MainActor
    private func command(_ cmd: String, value: String) async -> [String: Any] {
        let root = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }.first(where: { $0.isKeyWindow })?.rootViewController as? V1RootController
        switch cmd {
        case "playpause":
            root?.remotePlayPause(); return ["ok": true]
        case "next":
            root?.remoteNextTrack(); return ["ok": true]
        case "prev":
            root?.remotePrevTrack(); return ["ok": true]
        case "seek":
            if let v = Double(value) { _ = await AudioEngine.shared.handle(args: ["seek", ["seconds": v]]); return ["ok": true] }
            return ["ok": false, "reason": "seek 参数不对"]
        case "volume":
            if let v = Double(value) { _ = await AudioEngine.shared.handle(args: ["volume.set", ["gain": v]]); return ["ok": true] }
            return ["ok": false, "reason": "volume 参数不对"]
        case "mode":
            return ["ok": true]
        case "playpath":
            guard !value.isEmpty else { return ["ok": false, "reason": "没有 path"] }
            root?.remotePlayPath(value); return ["ok": true]
        default:
            return ["ok": false, "reason": "未知指令：\(cmd)"]
        }
    }

    private func libraryRows() -> [[String: Any]] {
        let tracks = (LibraryStore.shared.librarySnapshot()["tracks"] as? [[String: Any]]) ?? []
        return tracks.compactMap { t in
            guard let p = t["path"] as? String, !p.isEmpty else { return nil }
            if (t["missing"] as? Bool) == true { return nil }
            var title = (t["title"] as? String) ?? ""
            if title.isEmpty { title = ((p as NSString).lastPathComponent as NSString).deletingPathExtension }
            return ["p": p, "t": title,
                    "ar": (t["artist"] as? String) ?? "",
                    "al": (t["album"] as? String) ?? ""]
        }
    }

    @MainActor
    private func stateDict() -> [String: Any] {
        let np = V1NowPlaying.shared
        let e = AudioEngine.shared
        let song = np.song
        var out: [String: Any] = [
            "playing": e.isPlaying,
            "title": np.title,
            "artist": np.artist,
            "album": (song["album"] as? String) ?? (song["albumName"] as? String) ?? "",
            "position": e.currentTime,
            "duration": e.duration,
            "mode": ["label": "顺序"],
            "lyric": ["lines": [[String: Any]](), "cur": -1],
        ]
        // 封面：优先用缓存缩略图 dataURL；否则用封面 URL（页面 <img> 可加载）
        if let img = np.cover, let data = img.jpegData(compressionQuality: 0.6), data.count < 300_000 {
            out["cover"] = "data:image/jpeg;base64," + data.base64EncodedString()
        } else {
            out["cover"] = (song["cover"] as? String) ?? (song["img"] as? String) ?? ""
        }
        return out
    }

    static let pageHTML = #"""

<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#0d0f16">
<title>安妮播放器 · 手机遥控</title>
<style>
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;padding:0;background:#0d0f16;color:#e8eaf2;font-family:-apple-system,"PingFang SC","Microsoft YaHei",sans-serif}
body{padding:14px 14px calc(96px + env(safe-area-inset-bottom));max-width:560px;margin:0 auto}
h1{font-size:15px;font-weight:600;margin:0 0 10px;color:#9aa1b5;display:flex;align-items:center;gap:8px}
.dot{width:8px;height:8px;border-radius:50%;background:#fa2d55;display:inline-block}
.dot.on{background:#3ddc84}
.card{background:#171a24;border-radius:18px;padding:14px;margin-bottom:12px}
.now{display:flex;gap:14px;align-items:center}
.cover{width:96px;height:96px;border-radius:12px;background:#232838;object-fit:cover;flex:none}
.meta{min-width:0;flex:1}
.tt{font-size:17px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.ar{font-size:13px;color:#9aa1b5;margin-top:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.al{font-size:12px;color:#6c7488;margin-top:2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
input[type=range]{width:100%;accent-color:#fac900;height:26px;margin:0}
.time{display:flex;justify-content:space-between;font-size:11px;color:#7d8496;font-variant-numeric:tabular-nums}
.ctrl{display:flex;justify-content:center;align-items:center;gap:26px;margin-top:8px}
.ctrl button{background:#232838;border:none;color:#e8eaf2;width:54px;height:54px;border-radius:50%;font-size:22px;cursor:pointer;display:flex;align-items:center;justify-content:center}
.ctrl button.main{background:#fac900;color:#171a24;width:66px;height:66px;font-size:26px}
.ctrl button:active{transform:scale(.94)}
.row{display:flex;align-items:center;gap:10px;margin-top:6px}
.row span{font-size:12px;color:#7d8496;flex:none}
.ly{border-top:1px solid #232838;margin-top:14px;padding-top:10px}
.ly-cur{font-size:17px;font-weight:600;color:#fac900;min-height:24px;text-align:center;line-height:1.5}
.ly-near{font-size:12px;color:#7d8496;text-align:center;margin-top:4px;line-height:1.6;white-space:pre-line}
.search{display:flex;gap:8px;margin-bottom:8px}
.search input{flex:1;background:#232838;border:none;color:#e8eaf2;border-radius:10px;padding:10px 12px;font-size:14px;outline:none}
.search button{background:#232838;border:none;color:#e8eaf2;border-radius:10px;padding:0 14px;font-size:14px}
.list{max-height:44vh;overflow:auto;margin:0 -14px;padding:0 14px}
.item{display:flex;gap:10px;padding:9px 4px;border-bottom:1px solid #1e2230;cursor:pointer}
.item:active{background:#1e2230}
.item .idx{color:#5b6275;font-size:12px;width:22px;flex:none;text-align:right}
.item .txt{min-width:0}
.item .nm{font-size:14px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.item .sub{font-size:11px;color:#7d8496;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.empty{color:#7d8496;font-size:13px;padding:10px 0;text-align:center}
#ov{position:fixed;inset:0;background:#0d0f16f2;display:none;align-items:center;justify-content:center;padding:24px;z-index:9}
#ov.show{display:flex}
.pair{background:#171a24;border-radius:18px;padding:22px;width:100%;max-width:360px;text-align:center}
.pair h2{font-size:16px;margin:0 0 8px}
.pair p{font-size:13px;color:#9aa1b5;margin:0 0 14px;line-height:1.6}
.pair input{width:100%;background:#232838;border:1px solid #2e3446;color:#e8eaf2;border-radius:12px;padding:12px;font-size:22px;letter-spacing:8px;text-align:center;outline:none}
.pair button{width:100%;margin-top:12px;background:#fac900;color:#171a24;border:none;border-radius:12px;padding:13px;font-size:15px;font-weight:600}
.err{color:#fa2d55;font-size:12px;min-height:16px;margin-top:8px}
</style>
</head>
<body>
<h1><span class="dot" id="dot"></span>安妮播放器 · 手机遥控 <span id="hint" style="margin-left:auto;font-size:11px;color:#5b6275"></span></h1>

<div class="card">
  <div class="now">
    <img class="cover" id="cover" alt="" src="data:image/svg+xml;utf8,%3Csvg xmlns='http://www.w3.org/2000/svg'/%3E">
    <div class="meta">
      <div class="tt" id="tt">—</div>
      <div class="ar" id="ar"></div>
      <div class="al" id="al"></div>
    </div>
  </div>
  <div style="margin-top:12px">
    <input type="range" id="pos" min="0" max="1" step="0.1" value="0">
    <div class="time"><span id="pt">0:00</span><span id="dt">0:00</span></div>
  </div>
  <div class="ctrl">
    <button id="prev" title="上一首">⏮</button>
    <button class="main" id="pp" title="播放/暂停">⏸</button>
    <button id="next" title="下一首">⏭</button>
  </div>
  <div class="row">
    <span>♫</span><input type="range" id="vol" min="0" max="1" step="0.01" value="1">
    <button id="mode" style="background:#232838;border:none;color:#e8eaf2;border-radius:10px;padding:6px 10px;font-size:12px">顺序</button>
  </div>
  <div class="ly">
    <div class="ly-cur" id="lyCur"></div>
    <div class="ly-near" id="lyNear"></div>
  </div>
</div>

<div class="card">
  <div class="search">
    <input id="q" placeholder="搜索曲库（歌名 / 歌手 / 专辑）">
    <button id="go">搜</button>
  </div>
  <div class="list" id="list"><div class="empty">正在加载曲库…</div></div>
</div>

<div id="ov">
  <div class="pair">
    <h2>连接电脑端</h2>
    <p>在电脑上打开「设置 → 手机遥控」，把显示的 6 位配对码填到下面。</p>
    <input id="code" inputmode="numeric" maxlength="6" placeholder="000000">
    <button id="pairBtn">连接</button>
    <div class="err" id="pairErr"></div>
  </div>
</div>

<script>
(function(){
  var code=''; try{code=localStorage.getItem('annie.remote.code')||'';}catch(e){}
  var uq=new URLSearchParams(location.search); if(uq.get('code')){code=uq.get('code'); try{localStorage.setItem('annie.remote.code',code);}catch(e){}}
  var $=function(id){return document.getElementById(id);};
  var st={},dragging=false,libOffset=0,libQuery='',libLoading=false,libDone=false;
  function fmt(s){s=Math.max(0,Math.round(s||0));var m=Math.floor(s/60),x=s%60;return m+':'+(x<10?'0':'')+x;}
  function api(path,extra){
    var u='/remote/api/'+path+'?code='+encodeURIComponent(code)+(extra?('&'+extra):'');
    return fetch(u,{cache:'no-store'}).then(function(r){return r.json();});
  }
  function pairShow(msg){$('ov').classList.add('show'); if(msg) $('pairErr').textContent=msg;}
  $('pairBtn').onclick=function(){
    var c=($('code').value||'').trim();
    if(!/^\d{4,8}$/.test(c)){$('pairErr').textContent='请输入 6 位配对码';return;}
    code=c; localStorage.setItem('annie.remote.code',code); $('pairErr').textContent='';
    api('ping').then(function(r){
      if(r&&r.ok){$('ov').classList.remove('show');poll();}
      else {$('pairErr').textContent=(r&&r.reason)||'连接失败';}
    }).catch(function(){$('pairErr').textContent='连不上电脑，检查是否在同一 Wi-Fi';});
  };
  if(!code) pairShow('');

  function paint(){
    var playing=!!st.playing;
    $('pp').textContent=playing?'⏸':'▶';
    $('dot').className='dot on';
    $('tt').textContent=st.title||'未在播放';
    $('ar').textContent=st.artist||'';
    $('al').textContent=st.album||'';
    if(st.cover){$('cover').src=st.cover;}
    var d=+st.duration||0, p=+st.position||0;
    $('dt').textContent=fmt(d); $('pt').textContent=fmt(p);
    if(!dragging){$('pos').max=d>0?d:1; $('pos').value=Math.min(p,d||1);}
    if(typeof st.volume==='number' && !draggingVol){$('vol').value=Math.max(0,Math.min(1,st.volume));}
    if(st.mode&&st.mode.label){$('mode').textContent=st.mode.label;}
    var L=st.lyric||{}, lines=L.lines||[], cur=+L.cur;
    var txt=''; if(cur>=0&&lines[cur]) txt=lines[cur].txt||'';
    else {for(var i=0;i<lines.length;i++){if(+lines[i].t<=p) txt=lines[i].txt||txt; else break;}}
    $('lyCur').textContent=txt||'';
    var near=[];
    if(lines.length){
      var idx=cur>=0?cur:0;
      for(var k=Math.max(0,idx-1);k<=Math.min(lines.length-1,idx+2);k++){if(k!==idx&&lines[k].txt)near.push(lines[k].txt);}
    }
    $('lyNear').textContent=near.join('\n');
    $('hint').textContent=playing?'正在播放':'已暂停';
  }
  var draggingVol=false;
  function poll(){
    api('state').then(function(r){
      if(!r||!r.ok){ if(r&&r.needPair)pairShow(r.reason||''); $('hint').textContent=(r&&r.reason)||'未连接'; $('dot').className='dot'; return; }
      st=r.state||{}; paint();
    }).catch(function(){ $('hint').textContent='连接中断'; $('dot').className='dot'; });
  }
  function cmd(c,v){
    var q='cmd='+encodeURIComponent(c);
    if(v!==undefined&&v!==null) q+='&value='+encodeURIComponent(v);
    return api('cmd',q).then(function(r){
      if(!r||!r.ok){ toast((r&&r.reason)||'操作失败'); }
      return r;
    }).catch(function(){toast('网络错误');});
  }
  var toastT=0;
  function toast(msg){
    clearTimeout(toastT); $('hint').textContent=msg;
    toastT=setTimeout(function(){$('hint').textContent='';},4000);
  }
  $('pp').onclick=function(){cmd('playpause').then(poll);};
  $('prev').onclick=function(){cmd('prev');};
  $('next').onclick=function(){cmd('next');};
  $('mode').onclick=function(){cmd('mode');};
  $('pos').oninput=function(){dragging=true;};
  $('pos').onchange=function(){dragging=false;cmd('seek',$('pos').value);};
  $('vol').oninput=function(){draggingVol=true;};
  $('vol').onchange=function(){draggingVol=false;cmd('volume',$('vol').value);};
  $('go').onclick=function(){libQuery=$('q').value.trim();libOffset=0;libDone=false;$('list').innerHTML='';loadLib();};
  $('q').onkeydown=function(e){if(e.key==='Enter')$('go').click();};
  function renderLib(r){
    var box=$('list'); if(!r||!r.ok){box.innerHTML='<div class="empty">'+(r&&r.reason||'曲库加载失败')+'</div>';return;}
    var items=r.items||[];
    if(!items.length&&libOffset===0){box.innerHTML='<div class="empty">曲库里没有匹配的歌</div>';return;}
    var frag=document.createDocumentFragment();
    items.forEach(function(it,ix){
      var d=document.createElement('div');d.className='item';
      var idx=document.createElement('div');idx.className='idx';idx.textContent=String(libOffset+ix+1);
      var tx=document.createElement('div');tx.className='txt';
      var nm=document.createElement('div');nm.className='nm';nm.textContent=it.t||'';
      var sub=document.createElement('div');sub.className='sub';sub.textContent=(it.ar||'')+((it.al)?(' · '+it.al):'');
      tx.appendChild(nm);tx.appendChild(sub);d.appendChild(idx);d.appendChild(tx);
      d.onclick=function(){cmd('playpath',it.p).then(function(){toast('已点播：'+(it.t||''));setTimeout(poll,600);});};
      frag.appendChild(d);
    });
    box.appendChild(frag);
    libOffset+=items.length;
    libDone=items.length<100;
  }
  function loadLib(){
    if(libLoading||libDone)return; libLoading=true;
    api('lib','q='+encodeURIComponent(libQuery)+'&offset='+libOffset+'&limit=100').then(function(r){
      renderLib(r);
    }).catch(function(){var b=$('list');b.innerHTML='<div class="empty">曲库加载失败</div>';})
      .then(function(){libLoading=false;});
  }
  $('list').onscroll=function(){
    var b=$('list'); if(b.scrollTop+b.clientHeight>b.scrollHeight-120) loadLib();
  };
  paint(); loadLib(); poll(); setInterval(poll,900);
})();
</script>
</body>
</html>
"""#
}
