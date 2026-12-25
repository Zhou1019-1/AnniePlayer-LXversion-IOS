#if os(iOS)
// 安妮 V1 · 正式主页（数据驱动 Section + 推荐排序），2026-12-04
//
// 结构（对应 records/home-system-20261204 的 H03/H05/H06）：
//   用户行为 → V1RecProfile/画像 → 候选内容 → V1HomeRanker 排序 → 去重/多样性 → [HomeSection]
//   → 按 HomeCardKind 选卡片 → 页面上架
//
// 主页不写死顺序：段由 assemble() 产出的 HomeSection 数组决定，条件不满足就不出段。
// 回退：V1Layout.isV2 关掉 → 旧主页（V1HomeController），旧代码未删。
//
// 不动：播放器、转场、玻璃底栏、迷你条、AudioEngine。

import UIKit

/// 原型取证期：把「这份包是什么时候编的」印在屏幕左上角，
/// 避免再出现「讨论了半天，看的是旧包」。迁移前连同探针一起删掉。
enum V1BuildStamp {
    /// 用包内可执行文件的修改时间当「构建时间」：装上就能看见，不用每次手改常量。
    static let text: String = {
        var when = Date()
        if let url = Bundle.main.executableURL,
           let d = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date {
            when = d
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: when)
    }()
}

/// 官方歌单的标题清洗（照 NeoMusic `NeteasePlaylistTitle.display` 的规则）：
/// 去掉「听·/聽・」收听前缀；带 |/｜ 分段时按官方歌单的口径取段
/// （右段是「…雷达」/「每日推荐」→ 取右段；左段没有收听前缀而右段有 → 取右段；否则取左段）。
enum V1OfficialPlaylist {
    private static let listeningVerbs: Set<Character> = ["听", "聽"]
    private static let middleDots: Set<Character> = ["·", "・", "•", "∙", "･", "⋅"]

    static func stripListeningDotPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, listeningVerbs.contains(first) else { return raw }
        var cursor = trimmed.index(after: trimmed.startIndex)
        while cursor < trimmed.endIndex, trimmed[cursor].isWhitespace { cursor = trimmed.index(after: cursor) }
        guard cursor < trimmed.endIndex, middleDots.contains(trimmed[cursor]) else { return raw }
        while cursor < trimmed.endIndex, middleDots.contains(trimmed[cursor]) || trimmed[cursor].isWhitespace {
            cursor = trimmed.index(after: cursor)
        }
        let remainder = trimmed[cursor...].trimmingCharacters(in: .whitespacesAndNewlines)
        return remainder.isEmpty ? raw : remainder
    }

    static func displayTitle(_ raw: String) -> String {
        let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isBar: (Character) -> Bool = { $0 == "|" || $0 == "｜" }
        guard let first = title.firstIndex(where: isBar) else { return stripListeningDotPrefix(title) }
        let left = title[..<first].trimmingCharacters(in: .whitespacesAndNewlines)
        let last = title.lastIndex(where: isBar) ?? first
        let right = title[title.index(after: last)...].trimmingCharacters(in: .whitespacesAndNewlines)
        let leftHasPrefix = stripListeningDotPrefix(left) != left
        let rightHasPrefix = stripListeningDotPrefix(right) != right
        let resolved: String
        if left.isEmpty {
            resolved = right.isEmpty ? title : right
        } else if right.isEmpty {
            resolved = left
        } else if right.hasSuffix("雷达") || right == "每日推荐" {
            resolved = right
        } else if !leftHasPrefix && rightHasPrefix {
            resolved = right
        } else {
            resolved = left
        }
        return stripListeningDotPrefix(resolved)
    }
}

/// 自己的「智能歌单」引擎（2026-12-21）：结合几套开源思路——
/// Troi 的「数据源 → 筛选/打分 → 去重与多样性 → 输出」管线；audiomuse 的按特征给歌单起名；
/// apple-music-dj 的 AM 风格命名模板。命名/文案照官方歌单口径。
enum V1SmartPlaylist {
    static let newTitles = ["本周新发现", "新歌速递", "今天的新声音", "新歌雷达"]
    static let tasteTitles = ["为你精选", "常听精选", "你的私人电台", "猜你喜欢"]
}

final class V1SmartPlaylistStore {
    static let shared = V1SmartPlaylistStore()
    private var data: [String: [[String: Any]]] = [:]
    private let lock = NSLock()
    private init() {}
    func put(_ id: String, _ songs: [[String: Any]]) {
        lock.lock(); defer { lock.unlock() }
        data[id] = songs
    }
    func songs(for id: String) -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return data[id] ?? []
    }
}

enum V1SmartPlaylistEngine {
    struct Candidate { let song: [String: Any]; var score: Double; let source: String }

    static func text(_ v: Any?) -> String {
        (v as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func songKey(_ s: [String: Any]) -> String { text(s["hash"]) }
    static func titleKey(_ s: [String: Any]) -> String { normalize(text(s["title"]).isEmpty ? text(s["name"]) : text(s["title"])) }
    static func artistKey(_ s: [String: Any]) -> String { normalize(text(s["artist"]).isEmpty ? text(s["singer"]) : text(s["artist"])) }
    /// 归一：去掉 (Live)/(Remix)/(伴奏) 以及 " - " 之后的后缀，用来去重
    static func normalize(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suf in ["(live)", "（live）", "(remix)", "（remix）", "(伴奏)", "（伴奏）", "(dj版)", "（dj版）", "(现场)", "（现场）"] {
            if let r = t.range(of: suf) { t = String(t[..<r.lowerBound]) }
        }
        if let r = t.range(of: " - ") { t = String(t[..<r.lowerBound]) }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 管线：打分 → 去掉刚听过的 / 饱和歌手 → 去重（hash、歌名+歌手）→ 歌手多样性上限 → 截断
    static func pick(_ pool: [Candidate], limit: Int, maxPerArtist: Int,
                     excludeHashes: Set<String>, saturated: Set<String>) -> [[String: Any]] {
        var sorted = pool
        sorted.sort { $0.score > $1.score }
        var out: [[String: Any]] = []
        var perArtist: [String: Int] = [:]
        var seenPair = Set<String>()
        for cand in sorted {
            let s = cand.song
            let h = songKey(s), t = titleKey(s), a = artistKey(s)
            guard !h.isEmpty, !t.isEmpty else { continue }
            guard !excludeHashes.contains(h) else { continue }
            guard !saturated.contains(V1RecNorm.text(a)) else { continue }
            let pair = t + "|" + a
            guard !seenPair.contains(pair) else { continue }
            if (perArtist[a] ?? 0) >= maxPerArtist { continue }
            perArtist[a, default: 0] += 1
            seenPair.insert(pair)
            out.append(s)
            if out.count >= limit { break }
        }
        return out
    }
}

/// 智能歌单的「官方风」封面（2026-12-21，照 boostvolt/icover 与 NeoMusic RadarPlaylistArtworkRenderer 的做法自己画）：
/// 斜向渐变底 + 大号符号 + 圆环，不写字（卡片自己的白字标题叠在上面，写了会重复）。本地渲染缓存成 PNG，返回路径。
enum V1SmartPlaylistCover {
    /// (顶部主色, 底部深色, 符号)
    private static func palette(_ kind: String, _ title: String) -> (UIColor, UIColor, String) {
        let baseKind = kind.split(separator: ":").first.map(String.init) ?? kind
        switch baseKind {
        case "recent":
            return (UIColor(red: 0.08, green: 0.62, blue: 0.66, alpha: 1),
                    UIColor(red: 0.02, green: 0.14, blue: 0.24, alpha: 1), "clock.arrow.circlepath")
        case "artist":
            return (UIColor(red: 0.25, green: 0.62, blue: 0.34, alpha: 1),
                    UIColor(red: 0.04, green: 0.16, blue: 0.12, alpha: 1), "music.mic")
        case "new":
            return (UIColor(red: 0.93, green: 0.22, blue: 0.42, alpha: 1),
                    UIColor(red: 0.08, green: 0.09, blue: 0.28, alpha: 1), "sparkles")
        case "taste":
            return (UIColor(red: 0.98, green: 0.42, blue: 0.38, alpha: 1),
                    UIColor(red: 0.10, green: 0.08, blue: 0.18, alpha: 1), "heart.fill")
        default:
            if title.contains("晨") {
                return (UIColor(red: 0.95, green: 0.60, blue: 0.18, alpha: 1),
                        UIColor(red: 0.18, green: 0.12, blue: 0.30, alpha: 1), "sunrise.fill")
            }
            if title.contains("午") {
                return (UIColor(red: 0.22, green: 0.62, blue: 0.90, alpha: 1),
                        UIColor(red: 0.08, green: 0.12, blue: 0.35, alpha: 1), "sun.max.fill")
            }
            if title.contains("下午") {
                return (UIColor(red: 0.16, green: 0.56, blue: 0.60, alpha: 1),
                        UIColor(red: 0.06, green: 0.12, blue: 0.26, alpha: 1), "cloud.sun.fill")
            }
            if title.contains("晚") {
                return (UIColor(red: 0.40, green: 0.30, blue: 0.78, alpha: 1),
                        UIColor(red: 0.06, green: 0.05, blue: 0.18, alpha: 1), "moon.stars.fill")
            }
            return (UIColor(red: 0.20, green: 0.20, blue: 0.48, alpha: 1),
                    UIColor(red: 0.03, green: 0.04, blue: 0.10, alpha: 1), "moon.stars.fill")
        }
    }

    static func path(kind: String, title: String) -> String {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return "" }
        let dir = caches.appendingPathComponent("AnnieSmartCovers", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = "smart-cover|v2|\(kind)|\(title)"
        var h: UInt64 = 1469598103934665603
        for u in key.unicodeScalars { h ^= UInt64(u.value); h = h &* 1099511628211 }
        let file = dir.appendingPathComponent(String(format: "%016llx", h) + ".png")
        if fm.fileExists(atPath: file.path) { return file.path }
        guard let img = render(kind: kind, title: title), let data = img.pngData() else { return "" }
        try? data.write(to: file)
        return file.path
    }

    private static func render(kind: String, title: String) -> UIImage? {
        let S: CGFloat = 1400
        let (top, bottom, symbolName) = palette(kind, title)
        // 用标题哈希在几种版式里挑一种，避免所有自绘封面都长一个样
        var h: UInt64 = 1469598103934665603
        for u in (kind + "|" + title).unicodeScalars { h ^= UInt64(u.value); h = h &* 1099511628211 }
        let baseKind = kind.split(separator: ":").first.map(String.init) ?? kind
        // 按类型固定不同版式（同类型内部再用哈希微调），避免两张卡长一样
        let style: Int
        switch baseKind {
        case "new": style = 1
        case "taste": style = 4
        case "recent": style = 2
        case "artist": style = 3 + Int(h % 2)
        default:
            let morning = title.contains("晨") || title.contains("午") || title.contains("下午")
            style = morning ? 5 : 0
        }
        let format = UIGraphicsImageRendererFormat(for: UITraitCollection(displayGamut: .SRGB))
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: S, height: S), format: format).image { ctx in
            let cg = ctx.cgContext
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let grad = CGGradient(colorsSpace: space,
                                     colors: [top.cgColor, bottom.cgColor] as CFArray,
                                     locations: [0, 1]) {
                let a = CGFloat(style) * 0.7
                cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0),
                                      end: CGPoint(x: S * cos(a), y: S * (1 + 0.4 * sin(a))), options: [])
            }
            func drawSymbol(_ name: String, center: CGPoint, size: CGFloat, alpha: CGFloat = 0.92) {
                let cfg = UIImage.SymbolConfiguration(pointSize: size, weight: .semibold)
                if let sym = UIImage(systemName: name, withConfiguration: cfg)?
                    .withTintColor(UIColor.white.withAlphaComponent(alpha), renderingMode: .alwaysOriginal) {
                    sym.draw(in: CGRect(x: center.x - sym.size.width / 2,
                                        y: center.y - sym.size.height / 2,
                                        width: sym.size.width, height: sym.size.height))
                }
            }
            func titleText() {
                let para = NSMutableParagraphStyle()
                para.lineBreakMode = .byWordWrapping
                let chars = Array(title)
                let line1 = chars.count > 5 ? String(chars.prefix(chars.count / 2 + chars.count % 2)) : title
                let line2 = chars.count > 5 ? String(chars.dropFirst(chars.count / 2 + chars.count % 2)) : ""
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: S * 0.155, weight: .heavy),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.95),
                    .paragraphStyle: para,
                ]
                let txt = line2.isEmpty ? line1 : line1 + "\n" + line2
                let rect = CGRect(x: S * 0.10, y: S * 0.30, width: S * 0.8, height: S * 0.5)
                (txt as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                       attributes: attrs, context: nil)
            }
            switch style {
            case 0:
                for (i, r) in [0.46, 0.34, 0.22].enumerated() {
                    let radius = S * CGFloat(r)
                    let rect = CGRect(x: S * 0.66 - radius, y: S * 0.66 - radius,
                                      width: radius * 2, height: radius * 2)
                    cg.setStrokeColor(UIColor.white.withAlphaComponent(0.10 + CGFloat(i) * 0.06).cgColor)
                    cg.setLineWidth(S * 0.018)
                    cg.strokeEllipse(in: rect)
                }
                drawSymbol(symbolName, center: CGPoint(x: S * 0.5, y: S * 0.47), size: S * 0.38)
            case 1:
                // 大字标题 + 右上角大圆弧
                cg.setStrokeColor(UIColor.white.withAlphaComponent(0.16).cgColor)
                cg.setLineWidth(S * 0.03)
                cg.addArc(center: CGPoint(x: S * 0.92, y: S * 0.08), radius: S * 0.62,
                          startAngle: .pi * 0.5, endAngle: .pi * 1.15, clockwise: false)
                cg.strokePath()
                titleText()
                drawSymbol(symbolName, center: CGPoint(x: S * 0.80, y: S * 0.20), size: S * 0.16, alpha: 0.75)
            case 2:
                // 点阵 + 右下符号
                for r in 0..<9 {
                    for c in 0..<9 {
                        let rnd = CGFloat.random(in: 0.5...1.0)
                        let p = CGPoint(x: S * 0.08 + CGFloat(c) * S * 0.045, y: S * 0.08 + CGFloat(r) * S * 0.045)
                        cg.setFillColor(UIColor.white.withAlphaComponent(0.10 + 0.22 * rnd).cgColor)
                        cg.fillEllipse(in: CGRect(x: p.x, y: p.y, width: S * 0.012, height: S * 0.012))
                    }
                }
                drawSymbol(symbolName, center: CGPoint(x: S * 0.62, y: S * 0.62), size: S * 0.42, alpha: 0.9)
            case 3:
                // 斜向色带 + 左上符号
                cg.saveGState()
                cg.translateBy(x: 0, y: 0)
                cg.rotate(by: -0.5)
                for i in -4..<10 {
                    let x = CGFloat(i) * S * 0.17
                    cg.setFillColor(UIColor.white.withAlphaComponent(i % 2 == 0 ? 0.07 : 0.03).cgColor)
                    cg.fill(CGRect(x: x, y: -S, width: S * 0.06, height: S * 3))
                }
                cg.restoreGState()
                drawSymbol(symbolName, center: CGPoint(x: S * 0.32, y: S * 0.34), size: S * 0.30)
                titleText()
            case 4:
                // 重叠大圆 + 中心小符号
                for (i, (px, py, pr, al)) in [(0.30, 0.32, 0.50, 0.10), (0.72, 0.70, 0.58, 0.08), (0.20, 0.80, 0.34, 0.10)].enumerated() {
                    cg.setFillColor(UIColor.white.withAlphaComponent(al + CGFloat(i) * 0.02).cgColor)
                    let r = S * CGFloat(pr)
                    cg.fillEllipse(in: CGRect(x: S * CGFloat(px) - r, y: S * CGFloat(py) - r,
                                              width: r * 2, height: r * 2))
                }
                drawSymbol(symbolName, center: CGPoint(x: S * 0.5, y: S * 0.5), size: S * 0.30)
            default:
                // 同心弧 + 符号 + 小标题
                for i in 0..<4 {
                    let r = S * (0.2 + CGFloat(i) * 0.16)
                    cg.setStrokeColor(UIColor.white.withAlphaComponent(0.16 - CGFloat(i) * 0.03).cgColor)
                    cg.setLineWidth(S * 0.012)
                    cg.strokeEllipse(in: CGRect(x: S * 0.5 - r, y: S * 0.5 - r, width: r * 2, height: r * 2))
                }
                drawSymbol(symbolName, center: CGPoint(x: S * 0.5, y: S * 0.45), size: S * 0.32)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: S * 0.085, weight: .bold),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.9),
                ]
                let t = title as NSString
                let sz = t.size(withAttributes: attrs)
                t.draw(at: CGPoint(x: (S - sz.width) / 2, y: S * 0.80), withAttributes: attrs)
            }
        }
    }
}

final class V1ShelfProtoController: UIViewController {
    /// true = 作为正式主页（无关闭按钮，滚动量转给外层迷你条）
    var asHomePage = false
    var onScroll: ((CGFloat) -> Void)?

    // MARK: 视图
    private let scroll = UIScrollView()
    private let content = UIView()
    private let bigTitle = UILabel()
    private let avatar = UIView()
    private let closeButton = UIButton(type: .system)
    private let refresh = UIRefreshControl()
    private let topBlur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let topBlurMask = CAGradientLayer()

    // MARK: 数据
    private var sections: [HomeSection] = []
    private var blocks: [UIView] = []
    fileprivate var cardItems: [ObjectIdentifier: ShelfItem] = [:]
    private var menuHosts: [ShelfMenuHost] = []
    private var buildGen = 0
    private var builtOnce = false
    private var pendingOffset: CGFloat?
    private var lastOffsetKey: CGFloat = 0
    private var demoDetailShown = false
    private var bodyPollGen = 0
    fileprivate var navMorphFrame: CGRect = .zero
    private weak var hiddenCard: UIControl?

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-proto-offset=") }),
           let y = Double(a.replacingOccurrences(of: "-v1-proto-offset=", with: "")) {
            pendingOffset = CGFloat(y)
        }
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = V1CustomBG.hasBackground ? .clear : .systemBackground

        scroll.alwaysBounceVertical = true
        scroll.showsVerticalScrollIndicator = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.delegate = self
        view.addSubview(scroll)
        scroll.addSubview(content)
        scroll.delegate = self

        refresh.tintColor = .white
        refresh.addTarget(self, action: #selector(pullRefresh), for: .valueChanged)
        scroll.refreshControl = refresh

        // iOS 26+ 用系统原生滚动边缘效果（soft = 苹果自己的渐进模糊），不再自绘模糊带
        if #available(iOS 26.0, *) {
            scroll.topEdgeEffect.style = .soft
        }
        // 顶部渐进玻璃模糊：滚动时内容在标题栏下渐隐成毛玻璃，而不是用纯色盖住
        topBlur.isHidden = true
        topBlur.isUserInteractionEnabled = false
        topBlur.alpha = 0
        topBlurMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        topBlurMask.locations = [0, 0.62, 1]
        topBlurMask.startPoint = CGPoint(x: 0.5, y: 0)
        topBlurMask.endPoint = CGPoint(x: 0.5, y: 1)
        topBlur.layer.mask = topBlurMask
        view.insertSubview(topBlur, aboveSubview: scroll)

        bigTitle.text = "主页"
        bigTitle.font = .systemFont(ofSize: ShelfToken.pageTitleFont, weight: .bold)
        bigTitle.textColor = .label
        view.addSubview(bigTitle)


        closeButton.setImage(UIImage(systemName: "xmark",
                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)),
                             for: .normal)
        closeButton.tintColor = .label
        closeButton.backgroundColor = UIColor(white: 0.2, alpha: 1)
        closeButton.layer.cornerRadius = 15
        closeButton.addTarget(self, action: #selector(tapClose), for: .touchUpInside)
        closeButton.isHidden = asHomePage
        view.addSubview(closeButton)
    }

    @objc private func tapClose() { dismiss(animated: true) }

    /// 调试：-v1-demodetail 直接展开第一张卡，用来核对展开后页面的美术（返回同 AM 的缩放转场）
    fileprivate func demoZoomCycle() {
        guard ProcessInfo.processInfo.arguments.contains("-v1-zoomdemo") else { return }
        guard let sec = sections.first(where: { $0.card == .heroRelease || $0.card == .heroEditorial }),
              let it = sec.items.first(where: { !$0.artwork.isEmpty }) else { return }
        let frame = CGRect(x: 20, y: 160, width: 261, height: 348)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, let win = self.view.window else { return }
            var holder: UIView? = nil
            if let full = win.snapshotView(afterScreenUpdates: false) {
                let h = UIView(frame: frame)
                h.clipsToBounds = true
                full.frame = CGRect(x: -frame.minX, y: -frame.minY,
                                    width: win.bounds.width, height: win.bounds.height)
                h.addSubview(full)
                holder = h
            }
            self.presentPlaylistPage(it, origin: frame, snapshot: holder)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                self?.dismiss(animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                    self?.presentPlaylistPage(it, origin: frame)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                        self?.dismiss(animated: true)
                    }
                }
            }
        }
    }

    private func demoOpenDetailIfNeeded() async {
        guard ProcessInfo.processInfo.arguments.contains("-v1-demodetail"), !demoDetailShown else { return }
        demoDetailShown = true
        // 优先挑有封面的卡，验证「满幅照片 + 溶进主色」这套配方
        let pool = sections.flatMap { $0.items }.first { !$0.artwork.isEmpty && $0.kind != .track }
        guard let it = pool else { return }
        await MainActor.run { self.presentPlaylistPage(it, origin: CGRect(x: 20, y: 160, width: 261, height: 348)) }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        hiddenCard?.isHidden = false     // 从歌单页返回：把源卡片恢复显示
        hiddenCard = nil
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // installBuildStamp()  // 已删除：构建时间水印压在顶部安全区/灵动岛旁，用户要求不要放东西
        if ProcessInfo.processInfo.arguments.contains("-v1-liftproto") { startLiftProbe() }
        // 取证：真实点击路径（走 tapCard → userTap），不自动收回。
        // 等卡片网络图加载完；优先挑一张会进「歌单详情页」的卡（跳过活动/电台/单曲）
        if ProcessInfo.processInfo.arguments.contains("-v1-usertap") {
            func attempt(_ left: Int) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                    guard let self else { return }
                    var all: [ShelfHeroCard] = []
                    func walk(_ v: UIView) {
                        if let c = v as? ShelfHeroCard, c.hasCoverForProbe { all.append(c) }
                        for s in v.subviews { walk(s) }
                    }
                    walk(self.view)
                    let pick = all.first { card in
                        guard let it = self.cardItems[ObjectIdentifier(card)] else { return false }
                        return it.mono != "活动" && !it.id.hasPrefix("campaign") && it.kind != .radio && it.kind != .track
                    } ?? all.first
                    if let c = pick, let item = self.cardItems[ObjectIdentifier(c)] {
                        NSLog("[body] usertap -> \(item.title) card=\(c.bounds.size) kind=\(item.kind.rawValue) mono=\(item.mono)")
                        self.tapCard(c)
                    } else if left > 0 {
                        attempt(left - 1)
                    }
                }
            }
            attempt(12)
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-bodyproto") || ProcessInfo.processInfo.arguments.contains("-v1-bodyloop") {
            NSLog("[body] shelf didAppear, probe on, build=\(V1BuildStamp.text)")
            bodyPollGen += 1
            pollBody(90, gen: bodyPollGen)   // 只在带取证参数时自动演
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-containerproto"), presentedViewController == nil {
            let vc = V1ContainerProbeController()
            vc.modalPresentationStyle = .fullScreen
            present(vc, animated: false)
            return
        }
        if !builtOnce { builtOnce = true; Task { await reload(); await demoOpenDetailIfNeeded(); demoZoomCycle() } }
        else if let y = V1HomeScrollMemory.restore(), y > 0 {
            scroll.setContentOffset(CGPoint(x: 0, y: y - topInsetForContent), animated: false)   // 返回保留滚动位置
        }
        // 启动应用节日效果（设置→外观→节日效果 主动开关）
        V1FestiveEffect.shared.apply()
        V1RemoteServer.shared.startIfNeeded()
        // 启动自动检查新版（每 12 小时最多一次；弹窗里可选更新方式/稍后）
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            V1iOSUpdater.shared.autoCheck(from: self)
        }
        // 远端活动/主题（热更新）：最多 30 分钟拉一次；内容变了才重画
        Task { @MainActor in
            let before = UserDefaults.standard.data(forKey: V1RemoteConfig.cacheKey)
            await V1RemoteConfig.shared.refreshIfStale()
            let after = UserDefaults.standard.data(forKey: V1RemoteConfig.cacheKey)
            if before != after { await self.reload(); V1FestiveEffect.shared.apply() }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        V1HomeScrollMemory.save(logicalScrollOffset)
    }

    /// 内容坐标系下的滚动量（scroll 铺满全屏，offset 从 -topInset 起算）
    private var topInsetForContent: CGFloat { view.safeAreaInsets.top + 66 }
    private var logicalScrollOffset: CGFloat { scroll.contentOffset.y + topInsetForContent }

    @objc private func pullRefresh() { Task { await reload() } }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        let safeTop = view.safeAreaInsets.top
        bigTitle.frame = CGRect(x: ShelfToken.side, y: safeTop + 6, width: w - ShelfToken.side * 2 - 60, height: 41)
        closeButton.frame = CGRect(x: w - ShelfToken.side - 30, y: safeTop + 11, width: 30, height: 30)
        let top = safeTop + 66
        // 让内容滚到标题栏底下：scroll 铺满全屏 + 顶部 contentInset，顶栏由渐进玻璃盖着
        scroll.frame = view.bounds
        scroll.contentInset = UIEdgeInsets(top: top, left: 0, bottom: 0, right: 0)
        topBlur.frame = CGRect(x: 0, y: 0, width: w, height: top + 18)
        topBlurMask.frame = topBlur.bounds
        NSLog("[HOME] safeTop=\(safeTop) bigTitle=\(bigTitle.frame) top=\(top)")
        layoutBlocks(width: w)
    }

    private func layoutBlocks(width w: CGFloat) {
        var y: CGFloat = 0
        for b in blocks {
            let h = CGFloat(b.tag)
            b.frame = CGRect(x: 0, y: y, width: w, height: h)
            y += h + ShelfToken.sectionGap
        }
        content.frame = CGRect(x: 0, y: 0, width: w, height: y + 200)
        scroll.contentSize = CGSize(width: w, height: y + 200)
        if let off = pendingOffset, off > 0, y > off {
            pendingOffset = nil
            scroll.contentOffset = CGPoint(x: 0, y: off - topInsetForContent)
        }
    }

    // MARK: - 组装数据（Section 配置）

    private func pollBody(_ left: Int, gen: Int) {
        guard left > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, gen == self.bodyPollGen else { return }
            if V1CardBodyProbe.shared.startIfPossible(from: self) { return }
            NSLog("[body] poll miss, left=\(left) subviews=\(self.view.subviews.count)")
            if left % 5 == 0 { _ = V1CardBodyProbe.shared.allCards(in: self.view) }
            self.pollBody(left - 1, gen: gen)
        }
    }

    /// 调试：构建身份标记（左上角，迁移前删除）
    private func installBuildStamp() {
        guard let win = view.window else { return }
        win.viewWithTag(0x5B1D)?.removeFromSuperview()
        return
        let l = UILabel()
        l.tag = 0x5B1D
        l.text = V1BuildStamp.text
        l.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        l.textColor = .white
        l.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        l.textAlignment = .center
        l.layer.cornerRadius = 5
        l.clipsToBounds = true
        l.isUserInteractionEnabled = false
        l.frame = CGRect(x: 6, y: win.safeAreaInsets.top + 2, width: 96, height: 18)
        win.addSubview(l)
    }

    private func startLiftProbe() {
        pollLift(90)
    }

    private func pollLift(_ left: Int) {
        guard left > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            if V1LiftProbe.shared.startIfPossible(from: self) { return }
            self.pollLift(left - 1)
        }
    }

    private var reloadAttempt = 0
    private func reload() async {
        buildGen += 1
        let gen = buildGen
        let newSections = await assemble()
        guard gen == buildGen else { return }
        let filtered = newSections.filter { $0.condition && !$0.items.isEmpty }
        sections = filtered
        render()
        refresh.endRefreshing()
        // 首次启动时网络可能还没就绪，网易云接口全空 → 首页只剩「心情主场」；
        // 自动重试最多 3 次（间隔 1.5s），免得必须杀进程重开。
        let onlineIds: Set<String> = ["editorial", "new", "newsongs", "tagpop"]
        let hasOnline = filtered.contains { onlineIds.contains($0.id) || $0.id.hasPrefix("catAlb") }
        if hasOnline {
            reloadAttempt = 0
        } else if reloadAttempt < 3 {
            reloadAttempt += 1
            fputs("[HOME] 无线上板块，自动重试 \(reloadAttempt)\n", stderr)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if gen == buildGen { await reload() }
        }
    }

    /// 生成首页 Section：顺序、条件、数量都在这里（H05 骨架）
    private func assemble() async -> [HomeSection] {
        let profile = V1RecProfile.build(days: 7)
        let recents = V1NowPlaying.shared.recentSongs
        let topArtists = profile.topArtists(5)
        let sat = V1HomeRanker.saturation()
        let freshArtists = topArtists.filter { (sat[V1RecNorm.text($0.name)] ?? 0) < 0.35 }
        let artistPool = freshArtists.isEmpty ? topArtists : freshArtists   // 全饱和时仍保留兜底
        let seed = topArtists.first?.name ?? "华语流行"
        let topName = topArtists.first?.name ?? ""

        // 网络候选（并行）
        // 常听艺人之外的种子（避免整页都是陈奕迅）
        let topNameForSeed = profile.topArtists(1).first?.name ?? ""
        let altSeed: String = {
            if let other = profile.topArtists(12).dropFirst().first(where: { $0.name != topNameForSeed })?.name,
               !other.isEmpty { return other }
            return topNameForSeed.isEmpty ? seed : "华语流行"
        }()
        // 不再按关键词搜歌单/专辑/热歌：歌单用网易云标签（按最近听的语言选），专辑用新碟接口，热歌用网易云新歌
        let neHomeTag: String = {
            let chinese = recents.prefix(12).filter { r in
                let t = ((r["title"] as? String) ?? "") + ((r["artist"] as? String) ?? "")
                return t.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            }.count
            return chinese * 2 >= recents.prefix(12).count ? "华语" : "欧美"
        }()
        async let specialsA: [[String: Any]] = V1NetEaseService.shared.playlists(cat: neHomeTag, limit: 10)
        async let albumsA: [[String: Any]] = V1NetEaseService.shared.albumNew(area: "ALL", limit: 12)
        async let hotA: [[String: Any]] = V1NetEaseService.shared.newSongs(area: 0, limit: 20)
        var (specials, albums, hot) = await (specialsA, albumsA, hotA)
        specials = specials.filter { p in
            let n = (p["name"] as? String) ?? ""
            let bad = ["独家", "TOP", "首发", "新歌榜", "飙升榜", "热歌榜"]
            return !bad.contains { n.localizedCaseInsensitiveContains($0) }
        }

        // 图片：酷狗专辑/歌单封面在 pic
        func art(_ d: [String: Any]) -> String {
            (d["pic"] as? String) ?? (d["cover"] as? String) ?? (d["img"] as? String) ?? ""
        }
        func songItem(_ s: [String: Any]) -> ShelfItem {
            var it = ShelfItem(kind: .track, id: (s["hash"] as? String) ?? "",
                               title: (s["name"] as? String) ?? (s["title"] as? String) ?? "",
                               subtitle: (s["artist"] as? String) ?? "",
                               artwork: (s["cover"] as? String) ?? "")
            it.raw = s
            return it
        }
        func albumItem(_ a: [String: Any]) -> ShelfItem {
            var it = ShelfItem(kind: .album, id: (a["id"] as? String) ?? "",
                               title: (a["name"] as? String) ?? "",
                               subtitle: (a["artist"] as? String) ?? "",
                               artwork: art(a))
            it.raw = a
            return it
        }
        func playlistItem(_ p: [String: Any]) -> ShelfItem {
            var it = ShelfItem(kind: .playlist, id: (p["id"] as? String) ?? "",
                               title: (p["name"] as? String) ?? "",
                               subtitle: (p["subtitle"] as? String) ?? "",
                               artwork: art(p))
            it.raw = p
            return it
        }

        /// 封面归一（同一张图、不同尺寸 URL 视为同一个）：资料库行去重用
        func artKey(_ url: String) -> String {
            guard !url.isEmpty else { return "" }
            var k = url.replacingOccurrences(of: "/240/", with: "/")
                       .replacingOccurrences(of: "/480/", with: "/")
                       .replacingOccurrences(of: "/{size}/", with: "/")
            if let q = k.firstIndex(of: "?") { k = String(k[..<q]) }
            return k
        }

        var out: [HomeSection] = []
        var usedIds = Set<String>()
        func dedupe(_ items: [ShelfItem]) -> [ShelfItem] {
            var kept: [ShelfItem] = []
            for it in items {
                let key = it.id.isEmpty ? it.title : it.id
                guard !key.isEmpty, !usedIds.contains(key) else { continue }
                usedIds.insert(key)
                kept.append(it)
            }
            return kept
        }

        // ① 编辑主推（有编辑数据才出；这里用推荐歌单代替编辑内容，标 source=editorial）
        // ① 专属精选推荐：8 类来源混排（你指定的口径）
        //   每周精品榜单自建歌单 / 临时活动 / 相关推荐·歌手歌单 / 新发行专辑 /
        //   时间段电台推荐 / 艺人推荐·艺人主题电台 / 个人主题电台 / 每月个性推荐歌单
        var featured: [(ShelfItem, String)] = []   // (item, 类型标签)
        // ① 专属精选推荐：官方推荐歌单（酷狗官方榜单），照 NeoMusic 的官方歌单口径：
        //   - 选曲：官方榜单自己的歌（详情页 loadTracks 走 rankSongs），不自建歌单、不自己挑歌
        //   - 起名：用官方原名（只做「听·」前缀/竖线分段清洗），不 theme5 截断、不自拟「本周热播榜/冬季限定」这类标题
        //   - 文案：眉标「精选歌单」、副标题用来源官方名（官方歌单模板；没有雷达/记忆类内容就不套那两条）
        let rankBad = ["短视频", "视频号", "DJ", "广州", "彩铃", "KTV", "MV", "铃声", "直播", "JOOX"]
        let officialRanks = (await KugouService.shared.ranks(limit: 30))
            .filter { r in
                let n = (r["name"] as? String) ?? ""
                return !rankBad.contains { n.localizedCaseInsensitiveContains($0) }
            }
        var featuredItems: [ShelfItem] = []
        // 专属精选推荐只放「根据你」的主题：官方榜单太泛，不再塞进 hero（榜单另有入口）
        _ = officialRanks
        // 智能歌单（自己做的，管线和命名见 V1SmartPlaylistEngine）：
        //   新歌（官方新歌榜 + 榜单） / 口味（常听艺人 + 收藏 + 最近听） / 时段（榜单）
        async let newSongsA = V1NetEaseService.shared.newSongs(area: 0, limit: 30)
        async let chartA: [[String: Any]] = {
            if let rid = officialRanks.first?["id"] as? String {
                return await KugouService.shared.rankSongs(rankId: rid, limit: 25)
            }
            return []
        }()
        // 常听艺人：按歌手 ID 取他的歌（search "Blue" 会把别的歌手的《Blue》也搜进来，错的）
        async let tasteA: [[String: Any]] = {
            var out: [[String: Any]] = []
            for a in topArtists.prefix(2) {
                let rows = await KugouService.shared.searchArtists(keyword: a.name)
                guard let hit = rows.first(where: { (($0["name"] as? String) ?? "") == a.name }) ?? rows.first,
                      let aid = hit["id"] as? String, !aid.isEmpty else { continue }
                out.append(contentsOf: await KugouService.shared.singerSongs(id: aid, limit: 20))
            }
            return out
        }()
        let (newSongs, chartSongs, tasteSongs) = await (newSongsA, chartA, tasteA)
        let favSongs = LibraryStore.shared.favoriteSongs()
        let heardHashes = Set(recents.prefix(12).compactMap { $0["hash"] as? String })
        let saturated = Set(sat.filter { $0.value >= 0.35 }.keys)
        var newPool: [V1SmartPlaylistEngine.Candidate] = []
        for (i, s) in newSongs.enumerated() {
            newPool.append(.init(song: s, score: 3.0 - Double(i) * 0.02, source: "new"))
        }
        for (i, s) in chartSongs.prefix(25).enumerated() {
            newPool.append(.init(song: s, score: 2.4 - Double(i) * 0.03, source: "chart"))
        }
        var tastePool: [V1SmartPlaylistEngine.Candidate] = []
        for s in tasteSongs { tastePool.append(.init(song: s, score: 2.6, source: "taste")) }
        for s in favSongs { tastePool.append(.init(song: s, score: 2.0, source: "favorite")) }
        for (i, s) in recents.prefix(20).enumerated() {
            tastePool.append(.init(song: s, score: 1.6 - Double(i) * 0.02, source: "recent"))
        }
        let newPick = V1SmartPlaylistEngine.pick(newPool, limit: 12, maxPerArtist: 2,
                                                 excludeHashes: heardHashes, saturated: saturated)
        let tastePick = V1SmartPlaylistEngine.pick(tastePool, limit: 12, maxPerArtist: 2,
                                                   excludeHashes: [], saturated: [])
        let dayPick = V1SmartPlaylistEngine.pick(newPool, limit: 12, maxPerArtist: 1,
                                                 excludeHashes: heardHashes, saturated: saturated)

        let dayOfYear = Calendar.current.ordinality(of: .day, in: .year, for: Date()) ?? 1
        let hour = Calendar.current.component(.hour, from: Date())
        func smartItem(_ id: String, _ title: String, _ eyebrow: String, _ subtitle: String,
                       _ songs: [[String: Any]]) -> ShelfItem? {
            guard let first = songs.first else { return nil }
            V1SmartPlaylistStore.shared.put(id, songs)
            let kind = id.hasPrefix("smart:") ? String(id.dropFirst("smart:".count)) : "taste"
            let custom = V1SmartPlaylistCover.path(kind: kind, title: title)
            var it = ShelfItem(kind: .playlist, id: id, title: title, subtitle: subtitle,
                               artwork: custom.isEmpty ? ((first["cover"] as? String) ?? "") : custom)
            it.mono = eyebrow
            it.reasonTop = true
            return it
        }
        let newTitle = V1SmartPlaylist.newTitles[dayOfYear % V1SmartPlaylist.newTitles.count]
        let tasteTitle = V1SmartPlaylist.tasteTitles[dayOfYear % V1SmartPlaylist.tasteTitles.count]
        let slotTitle: String = {
            switch hour {
            case 5..<11: return "晨间 · 轻快开场"
            case 11..<14: return "午间 · 轻松一刻"
            case 14..<19: return "下午 · 刚刚好"
            case 19..<23: return "晚间 · 慢下来"
            default: return "深夜 · 静一静"
            }
        }()
        var smartItems: [ShelfItem] = []
        if let it = smartItem("smart:new", newTitle,
                              newTitle.hasSuffix("雷达") ? "你的音乐雷达" : "每日新歌",
                              "根据你常听的艺术家", newPick) { smartItems.append(it) }
        if let it = smartItem("smart:taste", tasteTitle, "每月个性推荐", "根据你的收听与收藏",
                              tastePick) { smartItems.append(it) }
        if let it = smartItem("smart:day", slotTitle, "时段推荐", "根据此刻 · 适合现在听",
                              dayPick) { smartItems.append(it) }
        if let it = smartItem("smart:recent", "你最近的循环", "最近常听", "你最近播放的歌",
                              Array(recents.prefix(20))) { smartItems.append(it) }
        if let top = topArtists.first {
            if let it = smartItem("smart:artist:\(top.name)", "\(top.name) 的歌", "常听艺人", "根据你的播放记录",
                                  tasteSongs.isEmpty ? Array(recents.prefix(12)) : Array(tasteSongs.prefix(20))) {
                smartItems.append(it)
            }
        }
        if !smartItems.isEmpty { featuredItems.insert(contentsOf: smartItems, at: 0) }

        // 电台大卡（8 类来源里的 3 类电台）：时间段电台 / 艺人主题电台 / 个人主题电台
        var radioBig: [ShelfItem] = []
        let slotKey: String = {
            switch hour {
            case 5..<11: return "清晨 轻快 流行"
            case 11..<14: return "午后 轻松 流行"
            case 14..<19: return "下午 流行 华语"
            case 19..<23: return "夜晚 抒情 慢歌"
            default: return "深夜 安静 纯音乐"
            }
        }()
        let slotArt = albums.first.map { art($0) } ?? ""
        let radioPalette: [UIColor] = [
            UIColor(red: 0.32, green: 0.40, blue: 0.72, alpha: 1),
            UIColor(red: 0.62, green: 0.32, blue: 0.56, alpha: 1),
            UIColor(red: 0.22, green: 0.52, blue: 0.48, alpha: 1),
            UIColor(red: 0.66, green: 0.42, blue: 0.24, alpha: 1),
        ]
        var r1 = ShelfItem(kind: .radio, id: slotKey,
                           title: slotTitle.replacingOccurrences(of: " · ", with: "电台 · "),
                           subtitle: "时间段电台推荐", artwork: slotArt)
        r1.raw = ["keyword": slotKey]
        r1.tint = radioPalette[0]
        radioBig.append(r1)
        if let top = topArtists.first {
            await V1ArtistPic.shared.fetch(artistPool.prefix(4).map { $0.name })
            var r2 = ShelfItem(kind: .radio, id: top.name, title: "\(top.name) 与类似艺人",
                               subtitle: "\(top.name)参与的作品",
                               artwork: V1ArtistPic.shared.cached(top.name) ?? (albums.first.map { art($0) } ?? slotArt))
            r2.extraAvatars = artistPool.dropFirst().prefix(2).compactMap { V1ArtistPic.shared.cached($0.name) }
            r2.raw = ["keyword": top.name]
            r2.tint = radioPalette[1]
            radioBig.append(r2)
            var r3 = ShelfItem(kind: .radio, id: top.name, title: "为你创建的私人电台",
                               subtitle: "个人主题电台", artwork: albums.dropFirst().first.map { art($0) } ?? slotArt)
            r3.raw = ["keyword": top.name]
            r3.tint = radioPalette[2]
            radioBig.append(r3)
        }
        if !radioBig.isEmpty { featuredItems.insert(contentsOf: radioBig, at: 0) }

        var editorialItems = dedupe(featuredItems)
        // 8 类大卡里还缺的几类：新发行专辑 / 相关推荐·歌手歌单 / 每周精品榜单
        if let a = albums.first {
            var it = ShelfItem(kind: .album, id: (a["id"] as? String) ?? "", title: (a["name"] as? String) ?? "",
                               subtitle: (a["artist"] as? String) ?? "", artwork: (a["pic"] as? String) ?? "")
            it.mono = "新发行专辑"
            editorialItems.insert(it, at: 0)
        }
        if let top = topArtists.first {
            let sps = await KugouService.shared.searchSpecial(keyword: top.name, limit: 1)
            if let f = sps.first {
                var it = ShelfItem(kind: .playlist, id: (f["id"] as? String) ?? "",
                                   title: (f["name"] as? String) ?? "",
                                   subtitle: top.name, artwork: (f["pic"] as? String) ?? "")
                it.mono = "相关推荐 · 歌手歌单"
                editorialItems.insert(it, at: 0)
            }
        }
        // 远端热推活动卡 / 定时主题卡（热更新 JSON，改完不用重新打包）
        let remoteCampaigns = V1RemoteConfig.shared.activeCampaigns()
        for c in remoteCampaigns.reversed() {
            var it = ShelfItem(kind: .playlist, id: "campaign:" + ((c["id"] as? String) ?? ""),
                               title: (c["title"] as? String) ?? "活动",
                               subtitle: (c["subtitle"] as? String) ?? "",
                               artwork: (c["art"] as? String) ?? (c["artwork"] as? String) ?? "")
            it.mono = "活动"
            it.raw = c
            editorialItems.insert(it, at: 0)
        }
        if let th = V1RemoteConfig.shared.activeTheme(),
           let tn = (th["name"] as? String) ?? (th["title"] as? String), !tn.isEmpty {
            var it = ShelfItem(kind: .playlist, id: "campaign:theme-" + tn, title: tn,
                               subtitle: (th["subtitle"] as? String) ?? "主题",
                               artwork: (th["art"] as? String) ?? (th["artwork"] as? String) ?? "")
            it.mono = "活动"
            it.raw = th
            editorialItems.insert(it, at: 0)
        }
        // 每次打开随机打乱顺序（每次 assemble 都 shuffle），最多 10 张
        editorialItems.shuffle()
        // 热推活动/主题卡固定在最前，不被洗掉
        let pinned = editorialItems.filter { $0.mono == "活动" }
        if !pinned.isEmpty {
            editorialItems = pinned + editorialItems.filter { $0.mono != "活动" }
        }
        fputs("[HOME] editorial count=\(editorialItems.count) featured=\(featuredItems.count)\n", stderr)
        if editorialItems.count >= 3 {
            out.append(HomeSection(id: "editorial", title: "专属精选推荐", subtitle: "",
                                   card: .heroRelease, items: editorialItems, limit: 10,
                                   destination: "editorial", source: "mixed"))
        }

        // 避开饱和艺人的专辑（"少推常听艺人"）
        let freshAlbums = albums.filter { a in
            let rawArtist = (a["artist"] as? String) ?? ""
            if !topName.isEmpty, rawArtist.contains(topName) { return false }   // 常听艺人自己的专辑不进精选
            let ar = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: a)))
            return (sat[ar] ?? 0) < 0.35
        }
        let albumPool = freshAlbums        // 没有就空着，绝不回落到含常听艺人的全集

        // ② 个人历史：最近播放（混入电台卡，与录屏一致）
        let recentWithArt = recents.filter {
            !(((($0["cover"] as? String) ?? ($0["img"] as? String)) ?? "").isEmpty)
        }
        if recentWithArt.count >= 3 {
            var perArtist: [String: Int] = [:]
            var items: [ShelfItem] = []
            for s0 in recentWithArt {
                let a = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: s0)))
                guard (perArtist[a] ?? 0) < 1 else { continue }
                perArtist[a, default: 0] += 1
                items.append(songItem(s0))
                if items.count >= 6 { break }
            }
            if let a = topArtists.first {
                var radio = ShelfItem(kind: .radio, id: a.name, title: "\(a.name) 与类似艺人",
                                      subtitle: "广播电台",
                                      artwork: albums.first.map { art($0) } ?? "")
                radio.extraAvatars = albums.dropFirst(1).prefix(2).map { art($0) }
                if items.count > 2 { items.insert(radio, at: 2) }
            }
            // 最近播放只放「真的播放过的歌」——打开专辑/歌单不算播放（V1RecentOpen 不再混进来）
            out.append(HomeSection(id: "recent", title: "最近播放", card: .square, items: items,
                                   limit: 8, destination: "recent", source: "local"))
        }

        // ③ 为你推荐（排序器出结果；冷启动用热度并标 hot）
        var shownKeys = Set(recents.map { V1RecNorm.key($0) })
        var shownArtists: [String: Int] = [:]
        let ranked: [V1RecRanked]
        let isCold = topArtists.isEmpty
        if isCold {
            ranked = V1HomeRanker.coldStart(hot, limit: 8)
        } else {
            ranked = V1HomeRanker.rank(hot, profile: profile, limit: 8,
                                       shownKeys: &shownKeys, shownArtists: &shownArtists)
        }
        let ranked2 = ranked   // 不再用「风格关键词」去搜歌（换口味靠推荐器打分，不靠关键词）
        if ranked2.count >= 3 {
            var items = ranked2.map { songItem($0.song) }
            for i in items.indices { items[i].mono = ranked2[i].reason }   // 第三行显示推荐理由
            out.append(HomeSection(id: "foryou",
                                   title: isCold ? "热门推荐" : "为你推荐",
                                   subtitle: isCold ? "还没有足够的收听记录，先看热门" : "根据你的收听与收藏",
                                   card: .square, items: dedupe(items), limit: 8,
                                   destination: "foryou", source: isCold ? "hot" : "rec"))
        }

        // ④ 最新发行（按日期，两列铺满）
        let dated = albums.filter { !(($0["date"] as? String) ?? "").isEmpty }
            .sorted { (($0["date"] as? String) ?? "") > (($1["date"] as? String) ?? "") }
        let releaseSource = dated.isEmpty ? albumPool : dated
        if releaseSource.count >= 2 {
            let date = (releaseSource.first?["date"] as? String).map { String($0.prefix(10)) } ?? "最近"
            out.append(HomeSection(id: "new", title: "最新发行", subtitle: date,
                                   card: .square, items: dedupe(releaseSource.map(albumItem)).prefix(10).map { $0 },
                                   limit: 10, horizontal: true, destination: "", source: "kugou"))
        }

        // ④b 新歌速递（网易云新歌，按最近听的语言/常听艺人筛一遍）
        var neNewSongs = await V1NetEaseService.shared.newSongs(area: 0, limit: 30)
        let topNames = Set(topArtists.map { V1RecNorm.text($0.name) })
        neNewSongs = neNewSongs.filter { s in
            let t = (s["name"] as? String) ?? ""
            let a = (s["artist"] as? String) ?? ""
            if neHomeTag == "华语" && !v1CategoryScriptOK("C-Pop", title: t, artist: a) { return false }
            return true
        }
        neNewSongs.sort { a, b in
            let fa = topNames.contains(V1RecNorm.text((a["artist"] as? String) ?? ""))
            let fb = topNames.contains(V1RecNorm.text((b["artist"] as? String) ?? ""))
            return fa && !fb
        }
        neNewSongs = Array(neNewSongs.prefix(8))
        if !neNewSongs.isEmpty {
            var items: [ShelfItem] = []
            for (i, s) in neNewSongs.enumerated() {
                let norm = V1SongNorm.norm(s)
                var it = ShelfItem(kind: .track, id: (norm["songmid"] as? String) ?? "",
                                   title: V1LibraryData.title(norm), subtitle: V1LibraryData.artist(norm),
                                   artwork: V1LibraryData.cover(norm))
                it.index = i + 1
                it.raw = norm
                items.append(it)
            }
            out.append(HomeSection(id: "newsongs", title: "新歌速递", card: .square,
                                   items: items, limit: 8, horizontal: true, destination: "", source: "netease"))
        }
        // ④c 精选歌单（网易云标签）
        let neTagPls = await V1NetEaseService.shared.playlists(cat: "流行", limit: 8)
        if neTagPls.count >= 2 {
            let items = neTagPls.map { p -> ShelfItem in
                var it = ShelfItem(kind: .playlist, id: (p["id"] as? String) ?? "",
                                   title: (p["name"] as? String) ?? "", subtitle: "",
                                   artwork: (p["pic"] as? String) ?? "")
                it.raw = p
                it.mono = "精选歌单"
                return it
            }
            out.append(HomeSection(id: "tagpop", title: "精选歌单", card: .square,
                                   items: items, limit: 8, horizontal: true, destination: "", source: "netease"))
        }

        // ④d 风格专辑行：从搜索页的分类卡随机挑 10 个主题（同一个 tag 只取一次），
        //     每个主题一行横向专辑卡（只放专辑，点开走专辑详情页，不再跳搜索/分类页）
        let catTitles = ["C-Pop","国际流行","另类音乐","国语流行","K-Pop","粤语流行","嘻哈/说唱","R&B","爵士乐","影视原声",
                         "怀旧","乡村音乐","摇滚","舞曲","古典音乐","减压","空间音频","DJ 混音","电子","J-Pop",
                         "日本动漫音乐","蓝调","健身","打游戏","拉丁音乐","不插电","创作与制作","独立音乐","通勤","亲子"]
        var catPairs: [(String, String)] = []
        var seenTags = Set<String>()
        for t in catTitles {
            if let tg = V1NeTags.tag(for: t), seenTags.insert(tg).inserted { catPairs.append((t, tg)) }
        }
        catPairs.shuffle()
        let catPicks = Array(catPairs.prefix(12))
        if !catPicks.isEmpty {
            let fetched: [(String, [[String: Any]])] = await withTaskGroup(of: (Int, [[String: Any]]).self) { group in
                for (i, pair) in catPicks.enumerated() {
                    group.addTask { (i, await self.neAlbumRow(cat: pair.0, limit: 8)) }
                }
                var res: [Int: [[String: Any]]] = [:]
                for await (i, rows) in group { res[i] = rows }
                return catPicks.indices.sorted().map { (catPicks[$0].0, res[$0] ?? []) }
            }
            var addedRows = 0
            for (title, rows) in fetched {
                if addedRows >= 10 { break }
                guard rows.count >= 3 else { continue }
                let items = rows.map { a -> ShelfItem in
                    var it = ShelfItem(kind: .album, id: (a["id"] as? String) ?? "",
                                       title: (a["name"] as? String) ?? "",
                                       subtitle: (a["artist"] as? String) ?? "",
                                       artwork: (a["pic"] as? String) ?? "")
                    it.raw = a
                    return it
                }
                out.append(HomeSection(id: "catAlb\(addedRows)", title: title, card: .square,
                                       items: items, limit: 8, horizontal: true, destination: "", source: "netease"))
                addedRows += 1
            }
        }

        // ⑤ 心情主场（编辑内容，固定四张）
        let moods: [(String, UIColor)] = [
            ("爱情", UIColor(red: 0.98, green: 0.35, blue: 0.28, alpha: 1)),
            ("心情有点 Blue", UIColor(red: 0.20, green: 0.60, blue: 0.95, alpha: 1)),
            ("放松歌单", UIColor(red: 0.98, green: 0.72, blue: 0.20, alpha: 1)),
            ("凝神专注", UIColor(red: 0.35, green: 0.36, blue: 0.72, alpha: 1)),
        ]
        out.append(HomeSection(id: "mood", title: "心情主场", card: .mood,
                               items: moods.map { name, color in
                                   var it = ShelfItem(kind: .mood, id: name, title: name)
                                   it.tint = color
                                   return it
                               }, limit: 4, destination: "mood", source: "editorial"))

        // ⑥ 创作人（唱作人入口：只有中文艺人，避免「C-Pop 段里出现欧美歌手」）
        func isCJK(_ s: String) -> Bool {
            s.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        }
        let cjkArtists = artistPool.filter { isCJK($0.name) }
        let creatorSource = cjkArtists.isEmpty ? topArtists.filter { isCJK($0.name) } : cjkArtists
        if !creatorSource.isEmpty {
            let names = creatorSource.prefix(6).map { $0.name }
            await V1ArtistPic.shared.fetch(names)
            let items = names.map { name -> ShelfItem in
                var it = ShelfItem(kind: .artist, id: name, title: name, subtitle: "唱作人",
                                   artwork: V1ArtistPic.shared.cached(name) ?? "")
                it.raw = ["artist": name]
                return it
            }
            out.append(HomeSection(id: "creator", title: "唱作人", card: .creator,
                                   items: items, limit: 6, destination: "creator", source: "rec"))
        }

        // ⑦ 专属电台推荐
        if !topArtists.isEmpty {
            await V1ArtistPic.shared.fetch(artistPool.prefix(5).map { $0.name })
            let radioTints: [UIColor] = [
                UIColor(red: 0.32, green: 0.40, blue: 0.72, alpha: 1),
                UIColor(red: 0.62, green: 0.32, blue: 0.56, alpha: 1),
                UIColor(red: 0.22, green: 0.52, blue: 0.48, alpha: 1),
                UIColor(red: 0.66, green: 0.42, blue: 0.24, alpha: 1),
                UIColor(red: 0.44, green: 0.34, blue: 0.64, alpha: 1),
                UIColor(red: 0.62, green: 0.30, blue: 0.30, alpha: 1),
            ]
            let items = artistPool.enumerated().map { (i, a) -> ShelfItem in
                var it = ShelfItem(kind: .radio, id: a.name, title: "\(a.name) 与类似艺人",
                                   subtitle: "广播电台",
                                   artwork: V1ArtistPic.shared.cached(a.name) ?? (i < albums.count ? art(albums[i]) : ""))
                it.extraAvatars = artistPool.dropFirst(i + 1).compactMap { V1ArtistPic.shared.cached($0.name) }
                it.tint = radioTints[i % radioTints.count]
                return it
            }
            out.append(HomeSection(id: "radio", title: "专属电台推荐", card: .radio,
                                   items: items, limit: 5, destination: "radio", source: "rec"))
        }

        // ⑧ 善爱的艺人
        if !topArtists.isEmpty {
            let items = artistPool.enumerated().map { (i, a) -> ShelfItem in
                var it = ShelfItem(kind: .artist, id: a.name, title: a.name, subtitle: "广播电台",
                                   artwork: i < albums.count ? art(albums[i]) : "")
                return it
            }
            out.append(HomeSection(id: "artists", title: "喜爱的艺人", card: .artist,
                                   items: items, limit: 6, destination: "artists", source: "rec"))
        }

        // ⑨ 音乐回忆（有播放数据才出，全宽）
        let plays = V1RecStore.shared.playCount(recents.first ?? [:], days: 365)
        if plays >= 3 || recents.count >= 5 {
            let items = specials.prefix(2).map { p -> ShelfItem in
                var it = playlistItem(p)
                it.kind = .editorial
                it.title = "2026 音乐回忆"
                it.subtitle = "重温你的年度艺人"
                return it
            }
            if !items.isEmpty {
                out.append(HomeSection(id: "replay", title: "音乐回忆：你的热门音乐",
                                       card: .fullWidth, items: Array(items), limit: 2,
                                       destination: "replay", source: "rec"))
            }
        }

        // ⑪ 段内去重：同一段里同一个艺人/同一张封面只出一次；不够就补回来（宁可重复，不留空段）
        func artistKeyOf(_ it: ShelfItem) -> String {
            for k in ["artist", "singername", "author", "singer"] {
                if let v = it.raw[k] as? String, !v.isEmpty { return V1RecNorm.text(V1RecNorm.artist(v)) }
            }
            if it.kind == .radio || it.kind == .mood || it.kind == .editorial || it.kind == .track { return "" }
            return V1RecNorm.text(it.subtitle)
        }
        var deduped: [HomeSection] = []
        for var sec in out {
            var keep: [ShelfItem] = []
            var skipped: [ShelfItem] = []
            var seenA = Set<String>()
            var seenC = Set<String>()
            for it in sec.items {
                if it.kind != .track && it.artwork.isEmpty && it.kind != .mood && it.kind != .radio {
                    continue                                   // 没封面不出卡（音乐/电台卡有自己的画法）
                }
                let ak = artistKeyOf(it)
                let ck = artKey(it.artwork)
                if (!ak.isEmpty && seenA.contains(ak)) || (!ck.isEmpty && seenC.contains(ck)) {
                    skipped.append(it)
                    continue
                }
                if !ak.isEmpty { seenA.insert(ak) }
                if !ck.isEmpty { seenC.insert(ck) }
                keep.append(it)
            }
            // 兜底：独特性不够时，把因重复被跳过的补回来，保证一段至少有内容
            let floor = min(sec.limit, sec.horizontal ? 4 : 3)
            if keep.count < floor {
                for it in skipped where keep.count < floor { keep.append(it) }
            }
            sec.items = keep
            let minCount = sec.horizontal ? 3 : (sec.card == .squareTwoUp ? 2 : 1)
            if keep.count >= minCount { deduped.append(sec) }
        }
        return deduped
    }

    /// 某个分类主题的专辑（同分类页：网易云 tag → 歌单 → 歌单曲目里的专辑），返回 [["id":"wy:..","name","artist","pic"]]
    private func neAlbumRow(cat: String, limit: Int = 8) async -> [[String: Any]] {
        guard let tag = V1NeTags.tag(for: cat) else { return [] }
        let pls = await V1NetEaseService.shared.playlists(cat: tag, limit: 8)
        guard !pls.isEmpty else { return [] }
        var albums: [[String: Any]] = []
        var seen = Set<String>()
        for p in pls.prefix(3) {
            let pid = (p["id"] as? String) ?? ""
            if pid.isEmpty { continue }
            let tracks = await V1NetEaseService.shared.playlistTracks(id: pid, limit: 30)
            for t in tracks {
                let aid = (t["albumId"] as? String) ?? ""
                let an = (t["album"] as? String) ?? ""
                let ar = (t["artist"] as? String) ?? ""
                if aid.isEmpty || aid == "0" || an.isEmpty { continue }
                if !v1CategoryScriptOK(cat, title: an, artist: ar) { continue }
                if seen.insert(aid).inserted {
                    albums.append(["id": "wy:" + aid, "name": an, "artist": ar, "pic": (t["cover"] as? String) ?? ""])
                }
                if albums.count >= limit { return albums }
            }
        }
        return albums
    }

    // MARK: - 渲染

    /// 用一张全新的卡替换被摘过的卡（不重画整页，只在原位换实例，避免整页闪）
    @discardableResult
    fileprivate func replaceCard(_ old: ShelfHeroCard, with item: ShelfItem, in row: UIView,
                                 at frame: CGRect) -> ShelfHeroCard {
        let fresh = ShelfHeroCard(frame: frame)
        fresh.configure(item)
        fresh.addTarget(self, action: #selector(tapCard(_:)), for: .touchUpInside)
        cardItems[ObjectIdentifier(fresh)] = item
        fresh.setNeedsLayout()
        fresh.layoutIfNeeded()
        // 淡入新卡（文字 + 底部黑渐变一起浮现），淡完再把旧卡撤掉——避免「一帧切出来」
        fresh.alpha = 0
        row.addSubview(fresh)
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            fresh.alpha = 1
        } completion: { _ in
            old.removeFromSuperview()
        }
        return fresh
    }

    private func render() {
        blocks.forEach { $0.removeFromSuperview() }
        blocks.removeAll()
        cardItems.removeAll()
        menuHosts.removeAll()

        for s in sections {
            let context = shelfContext(for: s.card)
            switch s.card {
            case .squareTwoUp:
                addTwoUp(title: s.title, subtitle: s.subtitle, items: Array(s.items.prefix(s.limit)), destination: s.destination)
            case .trackRow:
                addTrackList(title: s.title, subtitle: s.subtitle, items: Array(s.items.prefix(s.limit)), destination: s.destination)
            default:
                addRow(title: s.title, subtitle: s.subtitle,
                       items: Array(s.items.prefix(s.limit)), context: context, destination: s.destination)
            }
        }
        view.setNeedsLayout()
    }

    private func shelfContext(for kind: HomeCardKind) -> ShelfContext {
        switch kind {
        case .heroRelease: return .featured
        case .heroEditorial: return .editorialTop
        case .square: return .recent
        case .squareTwoUp: return .newReleases
        case .creator: return .creator
        case .radio: return .radio
        case .mood: return .mood
        case .artist: return .artists
        case .fullWidth: return .editorial
        case .trackRow: return .tracks
        }
    }

    private func addBlock(_ h: CGFloat, _ build: (CGFloat) -> UIView) {
        let w = view.bounds.width == 0 ? UIScreen.main.bounds.width : view.bounds.width
        let v = build(w)
        v.tag = Int(h)
        v.frame = CGRect(x: 0, y: 0, width: w, height: h)
        content.addSubview(v)
        blocks.append(v)
    }

    private func headerHeight(subtitle: String) -> CGFloat {
        26 + (subtitle.isEmpty ? 0 : 19) + ShelfToken.headerToCards
    }

    private var headerDestinations: [ObjectIdentifier: String] = [:]

    private func makeHeader(title: String, subtitle: String, width: CGFloat, destination: String = "") -> UIView {
        let box = UIView()
        if !destination.isEmpty {
            box.isUserInteractionEnabled = true
            let tap = UITapGestureRecognizer(target: self, action: #selector(headerTapped(_:)))
            box.addGestureRecognizer(tap)
            headerDestinations[ObjectIdentifier(box)] = destination
        }
        let t = UILabel()
        t.text = title
        t.font = .systemFont(ofSize: ShelfToken.sectionTitleFont, weight: .bold)
        t.textColor = .label
        let maxTitleW = width - 30
        let fit = t.sizeThatFits(CGSize(width: maxTitleW, height: 26))
        let tw = min(maxTitleW, fit.width)
        t.frame = CGRect(x: 0, y: 0, width: tw, height: 26)
        box.addSubview(t)

        if !destination.isEmpty {   // 不进入页面的板块标题不带箭头
            let chev = UIImageView(image: UIImage(systemName: "chevron.right",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)))
            chev.tintColor = .secondaryLabel
            chev.frame = CGRect(x: tw + 6, y: 7, width: 14, height: 14)   // 紧跟在标题文字后面，不是贴右边缘
            box.addSubview(chev)
        }

        if !subtitle.isEmpty {
            let sub = UILabel()
            sub.text = subtitle
            sub.font = .systemFont(ofSize: 13)
            sub.textColor = .secondaryLabel
            sub.frame = CGRect(x: 0, y: 27, width: width - 24, height: 18)
            box.addSubview(sub)
        }
        return box
    }

    /// 横向段
    private func addRow(title: String, subtitle: String, items: [ShelfItem], context: ShelfContext, destination: String = "") {
        guard !items.isEmpty else { return }
        let w = view.bounds.width == 0 ? UIScreen.main.bounds.width : view.bounds.width
        let innerW = w - ShelfToken.side * 2
        let headH = headerHeight(subtitle: subtitle)
        let head = makeHeader(title: title, subtitle: subtitle, width: innerW, destination: destination)
        head.frame = CGRect(x: ShelfToken.side, y: 0, width: innerW, height: headH)

        var cardW: CGFloat = ShelfToken.squareS
        var cardH: CGFloat = ShelfToken.squareS + 10 + 19 + 17
        switch context {
        case .featured, .editorialTop:
            cardW = ShelfToken.heroW; cardH = ShelfToken.heroH
        case .editorial:
            cardW = ShelfToken.fullWidthW; cardH = ShelfToken.fullWidthH
        case .creator:
            cardW = ShelfToken.featureS; cardH = ShelfToken.featureS + 8 + 38 + 18
        case .radio:
            cardW = ShelfToken.radioS; cardH = ShelfToken.radioS + 8 + 38 + 18
        case .mood:
            cardW = ShelfToken.moodS; cardH = ShelfToken.moodS
        case .artists:
            cardW = ShelfToken.squareS; cardH = ShelfArtistCard.height(width: ShelfToken.squareS)
        case .mixed:
            cardW = ShelfToken.squareS; cardH = ShelfToken.squareS + 10 + 19 + 17
        case .newReleases:
            cardW = ShelfToken.squareTwoUp; cardH = ShelfToken.squareTwoUp + 10 + 19 + 17
        case .recent, .classical, .tracks:
            cardW = ShelfToken.squareS; cardH = ShelfToken.squareS + 10 + 19 + 17
        }

        let row = V1SnapRow()
        row.step = cardW + ShelfToken.cardGap
        row.sideInset = ShelfToken.side

        for (i, item) in items.enumerated() {
            let card: UIControl
            switch context {
            case .featured, .editorialTop:
                if item.kind == .radio, !item.extraAvatars.isEmpty {
                    let rc = ShelfHeroRadioCard(); rc.configure(item); card = rc
                } else {
                    let c = ShelfHeroCard()
                    c.style = (context == .editorialTop) ? .editorial : .release
                    c.configure(item); card = c
                }
            case .creator:
                let c = ShelfFeatureCard(); c.configure(item); card = c
            case .radio:
                let c = ShelfRadioCard(); c.configure(item); card = c
            case .mood:
                let c = ShelfMoodCard(); c.configure(item); card = c
            case .artists:
                let c = ShelfArtistCard(); c.configure(item); card = c
            case .editorial:
                let c = ShelfFullWidthCard(); c.configure(item); card = c
            case .mixed:
                if item.kind == .radio { let c = ShelfRadioCard(); c.configure(item); card = c }
                else { let c = ShelfSquareCard(); c.configure(item); card = c }
            case .newReleases, .recent, .classical, .tracks:
                let c = ShelfSquareCard(); c.configure(item); card = c
            }
            card.frame = CGRect(x: ShelfToken.side + CGFloat(i) * (cardW + ShelfToken.cardGap),
                                y: 0, width: cardW, height: cardH)
            card.tag = i
            card.v1PressFeedback()
            card.addTarget(self, action: #selector(tapCard(_:)), for: .touchUpInside)
            attachMenu(card, for: item)
            cardItems[ObjectIdentifier(card)] = item
            row.addSubview(card)
        }
        row.contentSize = CGSize(width: ShelfToken.side * 2 + CGFloat(items.count) * (cardW + ShelfToken.cardGap) - ShelfToken.cardGap,
                                 height: cardH)
        // 行高比卡片多 10pt：给卡片底下的阴影留位置（滚动容器默认会裁掉超出部分）
        let shadowPad: CGFloat = 10
        row.frame = CGRect(x: 0, y: headH, width: w, height: cardH + shadowPad)

        addBlock(headH + cardH + shadowPad) { _ in
            let wrap = UIView()
            wrap.addSubview(head)
            wrap.addSubview(row)
            return wrap
        }
    }

    /// 两列铺满段
    private func addTwoUp(title: String, subtitle: String, items: [ShelfItem], destination: String = "") {
        guard !items.isEmpty else { return }
        let w = view.bounds.width == 0 ? UIScreen.main.bounds.width : view.bounds.width
        let innerW = w - ShelfToken.side * 2
        let headH = headerHeight(subtitle: subtitle)
        let head = makeHeader(title: title, subtitle: subtitle, width: innerW, destination: destination)
        head.frame = CGRect(x: ShelfToken.side, y: 0, width: innerW, height: headH)

        let s = ShelfToken.squareTwoUp
        let cellH = s + 10 + 19 + 17
        let rows = (items.count + 1) / 2
        let grid = UIView()
        for (i, item) in items.enumerated() {
            let c = ShelfSquareCard()
            c.configure(item)
            c.tag = i
            c.v1PressFeedback()
            c.addTarget(self, action: #selector(tapCard(_:)), for: .touchUpInside)
            attachMenu(c, for: item)
            cardItems[ObjectIdentifier(c)] = item
            let r = i / 2, col = i % 2
            c.frame = CGRect(x: CGFloat(col) * (s + ShelfToken.cardGap),
                             y: CGFloat(r) * (cellH + 20),
                             width: s, height: cellH)
            grid.addSubview(c)
        }
        grid.frame = CGRect(x: ShelfToken.side, y: headH, width: innerW,
                            height: CGFloat(rows) * cellH + CGFloat(max(0, rows - 1)) * 20)
        addBlock(headH + grid.frame.height) { _ in
            let wrap = UIView()
            wrap.addSubview(head)
            wrap.addSubview(grid)
            return wrap
        }
    }

    /// 歌曲行段
    private func addTrackList(title: String, subtitle: String, items: [ShelfItem], destination: String = "") {
        guard !items.isEmpty else { return }
        let w = view.bounds.width == 0 ? UIScreen.main.bounds.width : view.bounds.width
        let innerW = w - ShelfToken.side * 2
        let headH = headerHeight(subtitle: subtitle)
        let head = makeHeader(title: title, subtitle: subtitle, width: innerW, destination: destination)
        head.frame = CGRect(x: ShelfToken.side, y: 0, width: innerW, height: headH)

        let pitch = ShelfToken.rowPitch
        let list = UIView()
        for (i, item) in items.enumerated() {
            let row = ShelfTrackRow(frame: CGRect(x: 0, y: CGFloat(i) * pitch, width: innerW, height: pitch))
            row.configure(item, isLast: i == items.count - 1)
            if let menu = songMenu(for: item) { row.setMenu(menu) }
            row.addAction(UIAction { [weak self] _ in
                self?.play(item)
            }, for: .touchUpInside)
            list.addSubview(row)
        }
        list.frame = CGRect(x: ShelfToken.side, y: headH, width: innerW, height: CGFloat(items.count) * pitch)
        addBlock(headH + list.frame.height) { _ in
            let wrap = UIView()
            wrap.addSubview(head)
            wrap.addSubview(list)
            return wrap
        }
    }

    // MARK: - 交互

    @objc private func headerTapped(_ g: UITapGestureRecognizer) {
        guard let v = g.view, let d = headerDestinations[ObjectIdentifier(v)] else { return }
        openSectionDestination(d)
    }

    /// 段标题箭头点击 → 打开该段的“全部”网格页（目前接：最近播放 / 为你推荐）
    private func openSectionDestination(_ d: String) {
        guard let sec = sections.first(where: { $0.destination == d && !$0.items.isEmpty }) else { return }
        switch d {
        case "recent", "foryou":
            let its = sec.items
            guard !its.isEmpty else { return }
            V1Nav.rootTab(from: self)?.ensurePlayerCollapsedForNavigation()
            let vc = V1RecentSongsController(items: its, title: sec.title)
            if let nav = navigationController {
                nav.pushViewController(vc, animated: true)
                nav.setNavigationBarHidden(false, animated: false)
                (tabBarController as? V1RootController)?.bringGlassChromeToFront()
            } else {
                present(vc, animated: true)
            }
        default:
            break
        }
    }

    @objc private func tapCard(_ c: UIControl) {
        guard let item = cardItems[ObjectIdentifier(c)] else { return }
        // 满幅大卡（ShelfHeroCard，261×348 竖幅）也走「弹层 + 系统 zoom」——
        // 详情页是「官方歌单」的沉浸式大封面头部（照 FrontAM ImmersiveCollectionHeaderArtwork）。
        open(item, from: c)
    }

    /// 卡片点击 → 内容类型路由（H03 第三节）
    private func open(_ item: ShelfItem, from card: UIControl? = nil) {
        switch item.kind {
        case .radio:
            playRadio(item)                       // 电台：直接起播
        case .track:
            play(item)
        default:
            let origin = card?.convert(card?.bounds ?? .zero, to: nil) ?? .zero
            if item.mono == "活动" || item.id.hasPrefix("campaign") {
                presentCampaign(item, origin: origin)     // 活动：独立新页面
            } else {
                presentPlaylistPage(item, origin: origin, from: card) // 其余：展开成歌单页
            }
        }
    }

    private func play(_ item: ShelfItem) {
        guard !item.raw.isEmpty else { return }
        let norm = V1SongNorm.norm(item.raw)
        V1PendingSong.shared.song = norm
        V1PendingSong.shared.queue = [norm]
        V1Nav.rootTab(from: self)?.playPendingInBackground()
        // 播放行为回流推荐（H06 5.1）
        V1RecStore.shared.record(.play, song: item.raw)
    }

    private enum Feedback { case openDetail }
    private func recordFeedback(_ kind: Feedback, _ item: ShelfItem) {
        guard !item.raw.isEmpty else { return }
        V1RecStore.shared.record(.exposure, song: item.raw)
    }

    /// 长按菜单（专辑/歌单/艺人/电台各自不同）
    private func attachMenu(_ card: UIControl, for item: ShelfItem) {
        guard let menu = cardMenu(for: item) else { return }
        let host = ShelfMenuHost(menu: menu)
        card.addInteraction(UIContextMenuInteraction(delegate: host))
        menuHosts.append(host)
    }

    private func cardMenu(for item: ShelfItem) -> UIMenu? {
        guard !item.raw.isEmpty || !item.id.isEmpty else { return nil }
        var actions: [UIAction] = []
        switch item.kind {
        case .album:
            actions.append(UIAction(title: "播放", image: UIImage(systemName: "play.fill")) { [weak self] _ in
                self?.open(item)
            })
            actions.append(UIAction(title: "不感兴趣", image: UIImage(systemName: "hand.thumbsdown")) { [weak self] _ in
                self?.dislike(item)
            })
        case .artist, .radio:
            actions.append(UIAction(title: "打开艺人", image: UIImage(systemName: "person.fill")) { [weak self] _ in
                self?.open(item)
            })
            actions.append(UIAction(title: "不感兴趣", image: UIImage(systemName: "hand.thumbsdown")) { [weak self] _ in
                self?.dislike(item)
            })
        case .track:
            if let menu = songMenu(for: item) { return menu }
        default:
            return nil
        }
        return UIMenu(children: actions)
    }

    private func songMenu(for item: ShelfItem) -> UIMenu? {
        guard !item.raw.isEmpty else { return nil }
        return V1SongContextMenu.menu(for: item.raw, host: self)
    }

    /// 不感兴趣：加抑制规则 + 立刻从当前段移除
    private func dislike(_ item: ShelfItem) {
        let artist = item.subtitle.isEmpty ? item.title : item.subtitle
        if !item.raw.isEmpty {
            V1RecStore.shared.record(.dislike, song: item.raw)
        }
        V1RecStore.shared.addRule(title: V1RecNorm.title(of: item.raw), artist: artist)
        V1Toast.show("已减少类似的推荐")
        Task { await reload() }
    }
}

// MARK: - 滚动位置记忆（返回保留位置）

enum V1HomeScrollMemory {
    private static let key = "v1.home.offset"
    static func save(_ y: CGFloat) { UserDefaults.standard.set(Double(y), forKey: key) }
    static func restore() -> CGFloat? {
        guard UserDefaults.standard.object(forKey: key) != nil else { return nil }
        return CGFloat(UserDefaults.standard.double(forKey: key))
    }
}

extension V1ShelfProtoController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === scroll else { return }
        let logical = logicalScrollOffset
        if asHomePage { onScroll?(logical) }
        V1HomeScrollMemory.save(logical)
        var p = min(1, max(0, logical / 36))
        // 下拉额外模糊一点（拉到 0 以下也能看到内容穿出）
        p = max(p, min(1, max(0, -logical / 40)))
        if abs(topBlur.alpha - p) > 0.01 { topBlur.alpha = p }
    }
}

// MARK: - 卡片展开（19:24 录屏：卡片放大铺满 → 歌单页）

// 左侧/右侧网格吸附：松手后整卡对齐 20pt 边距网格
final class V1SnapRow: UIScrollView, UIScrollViewDelegate {
    var step: CGFloat = 0          // cardW + gap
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
        let idx = (x / step).rounded()
        x = idx * step
        // 末端吸附：最后一张的右边对齐内容右边界
        if x >= maxX - step * 0.5 { x = maxX }
        x = max(0, min(maxX, x))
        targetContentOffset.pointee.x = x
    }
}

final class V1CardZoomDelegate: NSObject, UIViewControllerTransitioningDelegate {
    private let origin: CGRect
    private let corner: CGFloat
    private let snapshot: UIView?
    init(presentingFrame: CGRect, corner: CGFloat, snapshot: UIView? = nil) {
        self.origin = presentingFrame; self.corner = corner; self.snapshot = snapshot
    }
    func animationController(forPresented presented: UIViewController, presenting: UIViewController,
                             source: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        V1CardZoomAnimator(presenting: true, frame: origin, corner: corner, snapshot: snapshot)
    }
    func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        V1CardZoomAnimator(presenting: false, frame: origin, corner: corner)
    }
}

final class V1CardZoomAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let presenting: Bool
    private let frame: CGRect          // 卡片在屏幕坐标系里的位置
    private let corner: CGFloat
    let cardSnapshot: UIView?
    init(presenting: Bool, frame: CGRect, corner: CGFloat, snapshot: UIView? = nil) {
        self.presenting = presenting; self.frame = frame; self.corner = corner
        self.cardSnapshot = snapshot
    }
    private static var slow: Bool { ProcessInfo.processInfo.arguments.contains("-v1-slowzoom") }
    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { Self.slow ? 3.6 : 0.50 }

    /// 用「遮罩窗口长大/缩小」而不是整体缩放：
    ///   页面内容始终按最终尺寸排好，遮罩从卡片矩形向下向外长到全屏 —— 看起来是容器在展开；
    ///   收起时遮罩从全屏缩回卡片矩形，周围直接露出主页。
    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        let container = ctx.containerView
        let dur: TimeInterval = Self.slow ? 3.6 : 0.50

        if presenting {
            guard let to = ctx.view(forKey: .to), let toVC = ctx.viewController(forKey: .to) else {
                ctx.completeTransition(false); return
            }
            let final = ctx.finalFrame(for: toVC)
            to.frame = final
            to.layer.mask = nil
            container.addSubview(to)



            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let startRect = CGRect(x: (final.width - frame.width) / 2, y: frame.minY,
                                   width: frame.width, height: frame.height)
            let mask = CALayer()
            mask.backgroundColor = UIColor.black.cgColor
            mask.frame = startRect
            mask.cornerRadius = corner
            mask.cornerCurve = .continuous
            mask.masksToBounds = true
            to.layer.mask = mask
            to.layoutIfNeeded()
            CATransaction.commit()

            // 第一段：宽度左右对称地长到「屏宽 - 两侧各 12」，高度只往下延一点
            // 第二段：左右两边等长继续外扩到满宽，同时向下补满
            let start = CGRect(x: (final.width - frame.width) / 2, y: frame.minY,
                               width: frame.width, height: frame.height)
            let s0 = start.width / final.width
            to.transform = CGAffineTransform(scaleX: s0, y: s0)   // 锚点居中 → 左右始终居中

            let boundsA = CABasicAnimation(keyPath: "bounds")
            boundsA.fromValue = NSValue(cgRect: CGRect(origin: .zero, size: start.size))
            boundsA.toValue = NSValue(cgRect: CGRect(origin: .zero, size: final.size))
            boundsA.duration = dur
            let posA = CABasicAnimation(keyPath: "position")
            posA.fromValue = NSValue(cgPoint: CGPoint(x: start.midX, y: start.midY))
            posA.toValue = NSValue(cgPoint: CGPoint(x: final.midX, y: final.midY))
            posA.duration = dur
            let corA = CABasicAnimation(keyPath: "cornerRadius")
            corA.fromValue = corner
            corA.toValue = 0
            corA.duration = dur
            let group = CAAnimationGroup()
            group.animations = [boundsA, posA, corA]
            group.duration = dur
            group.timingFunction = CAMediaTimingFunction(controlPoints: 0.12, 0.72, 0.30, 1.0)
            mask.bounds = CGRect(origin: .zero, size: final.size)
            mask.position = CGPoint(x: final.midX, y: final.midY)
            mask.cornerRadius = 0
            mask.add(group, forKey: "grow")

            to.alpha = 1          // 不做淡入：容器一到，内容就在
            let scaleA = CAKeyframeAnimation(keyPath: "transform.scale")
            scaleA.values = [s0, 1.0]
            scaleA.duration = dur
            scaleA.timingFunction = CAMediaTimingFunction(controlPoints: 0.12, 0.72, 0.30, 1.0)
            to.layer.add(scaleA, forKey: "growScale")
            UIView.animate(withDuration: dur, delay: 0, options: [.curveEaseOut]) {
                to.transform = .identity
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
                to.layer.mask = nil
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
        } else {
            guard let from = ctx.view(forKey: .from) else { ctx.completeTransition(false); return }
            let full = from.frame
            let mask = CALayer()
            mask.backgroundColor = UIColor.black.cgColor
            mask.frame = CGRect(origin: .zero, size: full.size)
            mask.cornerRadius = 0
            from.layer.mask = mask
            let sBack = max(frame.width, 1) / max(full.width, 1)
            let curve2 = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.7, y: 0.0),
                                                 controlPoint2: CGPoint(x: 0.84, y: 0.0))
            let back = UIViewPropertyAnimator(duration: dur, timingParameters: curve2)
            back.addAnimations {
                from.transform = CGAffineTransform(scaleX: sBack, y: sBack)
                from.center = CGPoint(x: self.frame.midX, y: self.frame.midY)
            }
            back.startAnimation()

            let sizeA = CABasicAnimation(keyPath: "bounds.size")
            sizeA.fromValue = NSValue(cgSize: full.size)
            sizeA.toValue = NSValue(cgSize: frame.size)
            let posA = CABasicAnimation(keyPath: "position")
            posA.fromValue = NSValue(cgPoint: CGPoint(x: full.midX, y: full.midY))
            posA.toValue = NSValue(cgPoint: CGPoint(x: frame.midX, y: frame.midY))
            let corA = CABasicAnimation(keyPath: "cornerRadius")
            corA.fromValue = 0
            corA.toValue = corner
            let group = CAAnimationGroup()
            group.animations = [sizeA, posA, corA]
            group.duration = dur
            group.timingFunction = CAMediaTimingFunction(controlPoints: 0.7, 0.0, 0.84, 0.0)
            mask.bounds = CGRect(origin: .zero, size: frame.size)
            mask.position = CGPoint(x: frame.midX, y: frame.midY)
            mask.cornerRadius = corner
            mask.add(group, forKey: "shrink")

            DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
        }
    }
}

// MARK: - 歌单详情页（照参考视频：封面铺满 + 系统模糊 + 向下压暗的一整块滚动容器）

/// 统一的「卡片/封面底下铺阴影」：深色底上要收着点，浅色底上稍重
enum V1Shadow {
    static func apply(_ v: UIView, corner: CGFloat, rect: CGRect? = nil, opacity: Float = 0.45,
                      radius: CGFloat = 5, dy: CGFloat = 3) {
        v.layer.masksToBounds = false
        v.layer.shadowColor = UIColor.black.cgColor
        v.layer.shadowOpacity = opacity
        v.layer.shadowRadius = radius
        v.layer.shadowOffset = CGSize(width: 0, height: dy)
        let r = rect ?? v.bounds
        v.layer.shadowPath = UIBezierPath(roundedRect: r, cornerRadius: corner).cgPath
    }
}

final class V1PlaylistDetailController: UIViewController, V1BackSwipeHandling, UISearchResultsUpdating, UISearchControllerDelegate, UIGestureRecognizerDelegate {
    private let item: ShelfItem
    /// 资料库/最近播放里点开时直接给曲目（不走在线接口）
    private let presetTracks: [[String: Any]]?
    weak var sourceCard: UIView?
    private(set) var coverImage: UIImage?
    /// 由调用方（资料库列表/播放列表）塞进来：形变第一帧就能用这张图
    var presetCover: UIImage?
    /// 手势收起的落点（窗口坐标）：由 V1CardGrowAnimator 在展开时把 coverRect 传进来
    var pullCollapseRect: CGRect = .zero
    /// 打开本页时登记的来源几何（收起/返回转场用）
    var morphSource: V1PendingMorph.Source?
    /// iOS 18+ 系统 zoom 转场接管（push 或弹层入口），不再安装旧的自定义收起手势
    var zoomManaged = false
    private var pullCollapse: V1PullCollapse?

    /// 对齐矩形是否取「填满正方形」（参照 FrontAM 的 alignsZoomToFilledSquare，默认不取）
    var zoomAlignsFilledSquare = false
    /// 沉浸头部这块封面表面的比例（宽/高）= 来源大卡封面的比例。
    /// 系统 zoom 的来源/对齐矩形比例一致，收起成卡片时封面就是同一张裁切，不会两张封面交叉淡入。
    var immersiveAspect: CGFloat = 0
    /// 稳定布局宽度：系统 zoom 收起/展开时 UIKit 会临时改变 view 的 frame/宽度，此时 viewDidLayoutSubviews
    /// 若跟着重排，封面与文字会按临时宽度缩窄，在转场里变成一条竖着的「长条」。转场期间沿用转场前的宽度。
    private var stableLayoutWidth: CGFloat = 0
    private var inZoomTransition: Bool {
        transitionCoordinator != nil || navigationController?.transitionCoordinator != nil
    }
    private var contentWidth: CGFloat {
        let w = view.bounds.width
        if w < 1 { return stableLayoutWidth }
        if inZoomTransition, stableLayoutWidth > 1 { return stableLayoutWidth }
        return w
    }
    /// 官方/精选歌单的沉浸式大封面头部（照 FrontAM `ImmersiveCollectionHeaderArtwork`）：
    /// 头部 1.28 比例，方形封面按 1:1 放大出血（上 −140 / 下 −86），底部渐隐到页面底色，系统 zoom 对齐取填满正方形。
    var immersiveHeader = false
    /// 头部底部的渐隐层（盖在封面图上，从透明渐变到页面主色）
    private let headerFade = CAGradientLayer()

    /// 展开页规范（2026-12-09）：背景 = 纯主色铺满全屏，封面内嵌居中方形，内容直接压在底色上
    static func coverSide(forWidth w: CGFloat) -> CGFloat { min(320, w * 0.693) }
    var coverTargetFrame: CGRect {
        let w = contentWidth
        guard w > 1 else { return .zero }
        if immersiveHeader {
            // 表面比例跟来源大卡封面一致（默认 3:4）；上出血 140，方形封面按 1:1 填满这块再裁
            let aspect = immersiveAspect > 0.05 ? immersiveAspect : 0.75
            return CGRect(x: 0, y: -140, width: w, height: w / aspect)
        }
        let side = Self.coverSide(forWidth: w)
        // 顶部留白 = 状态栏 + 导航栏 + 30pt；搜索抽屉锁定时再让出 searchDrawerHeight
        let winTop = view.window?.safeAreaInsets.top ?? 56
        // 系统搜索栏挂/收过程中 navBar 高度会在 54↔108 抖（搜索栏 stacked 在 bar 里）；夹到 54，
        // 否则封面会被带着跳 54pt（收起时“落到错位再瞬移”）
        let barH = min(navigationController?.navigationBar.frame.height ?? 44, 54)
        let drawer = searchDrawerSpace
        return CGRect(x: (w - side) / 2,
                      y: winTop + max(44, barH) + 30 + drawer,
                      width: side, height: side)
    }

    /// 系统 zoom 对齐矩形：封面在页面里的可见部分（被 scroll 裁掉 / 滚出屏幕的部分不算）
    var zoomAlignmentRect: CGRect? {
        guard view.bounds.width > 1 else { return nil }
        let cover = coverTargetFrame
        guard cover.width > 1, cover.height > 1 else { return nil }
        if immersiveHeader {
            // 沉浸头部：对齐矩形取整块封面表面（比例 = 来源大卡封面比例，上出血也包含在内），
            // 不按屏幕可见区裁——收/开时来源卡片与详情封面同比例，系统 zoom 不会把两张封面交叉淡入
            return cover
        }
        guard let rect = V1ZoomAlignment.visibleRect(cover, from: art, in: view) else { return nil }
        return zoomAlignsFilledSquare ? V1ZoomAlignment.filledSquare(rect) : rect
    }
    /// 转场开始：先把页面自己的背景/内容藏起来，只让共享封面可见
    func prepareForCoverMorph() {
        underlay.isHidden = true
        artBox.isHidden = true
        scroll.alpha = 0
    }
    /// 转场后段：页面背景和内容淡入
    func revealPageContent(duration: Double) {
        underlay.isHidden = false
        underlay.alpha = 0
        scroll.alpha = 0
        artBox.isHidden = false
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
            self.underlay.alpha = 1
            self.scroll.alpha = 1
        }
    }
    private let scroll = UIScrollView()
    private let content = UIView()
    private weak var moreItem: UIBarButtonItem?
    private let underlay = UIView()      // 纯主色垫底（铺满全屏）
    private let artBox = UIView()        // 封面阴影容器（阴影不能和 clipsToBounds 共存）
    private let art = UIImageView()      // 内嵌方形封面
    private let artPlaceholder = UIImageView()   // 无封面/加载失败/加载中的语义占位（歌单=音符列表）
    private var tracks: [[String: Any]] = []
    /// 搜索框：最顶端下拉时横向保持整条宽度、纵向从 0 长到 44（文字先不显示）；
    /// 松手过线才长到满高、文字随后淡入；点开后上移到导航栏并换成玻璃材质。
    private let searchField = V1DetailSearchField()
    /// 右侧“玻璃圆叉”：系统 UIGlassEffect 圆钮（和返回/分享那个玻璃同款）
    private let searchCancelBtn = V1RoundGlassButton(symbol: "xmark")
    /// 搜索态（只有歌的搜索页）里的两个白胶囊：播放 / 随机播放（独立按钮——歌单页中间那个「播放」只淡出，不再被搬来搬去）
    private let searchShuffleBtn = UIButton(type: .system)
    private let searchPlayBtn = UIButton(type: .system)
    private var searchText: String = ""
    private let searchDrawerHeight: CGFloat = 56
    private let searchPullThreshold: CGFloat = 56
    /// 松手后锁定展开：封面要下移 searchDrawerHeight 让出位置
    private var searchDrawerOpen = false
    /// 给 V1ThresholdNav 判断“搜索框已出现（再次下拉=收起详情页）”用
    var searchDrawerOpenForGesture: Bool { searchDrawerOpen || searchFieldActive || v1NoSearchFieldTest }
    /// 诊断测试：环境变量 V1_NO_SEARCHFIELD=1 时完全不用搜索框（下拉直接走 zoom 收起），用来排查瞬移是否来自搜索框
    private var v1NoSearchFieldTest: Bool {
        ProcessInfo.processInfo.environment["V1_NO_SEARCHFIELD"] == "1"
            || ProcessInfo.processInfo.arguments.contains("-v1-nosearch")
    }
    /// 搜索框已点开（上移到导航栏 + 玻璃），此时抽屉位置让给内容
    private var searchFieldActive = false
    /// 点开后交给系统的 UISearchController（官方玻璃材质 + 官方点开动画）
    private var systemSearch: UISearchController?
    /// 搜索页 ↔ 歌单页 动态过渡进行中（此时布局不直接改 isHidden，交给动画/收尾）
    private var animatingSearchMode = false
    /// 系统搜索正在收起（willDismiss 到 didDismiss 之间）：布局按歌单页排
    private var exitingSearchMode = false
    /// 进搜索前歌单列表的 y（退出搜索时按它算反向往回落位）
    private var preSearchListY: CGFloat = 0
    /// 已经加过 target-action 的 zoom 手势（避免刷新时重复添加）
    private var zoomPansObserved: [ObjectIdentifier] = []
    /// 收起时逐帧压系统搜索栏 alpha（系统 dismiss 动画会重置 alpha，普通 UIView.animate 压不下去）
    private var fadeBarLink: CADisplayLink?
    private var fadeBarStart: CFTimeInterval = 0
    private var fadeBarView: UIView?
    /// 收起动画进行中（避免滚动回调把正在收回的搜索框直接隐藏）
    private var searchClosing = false
    private var didDebugSearchProbe = false
    private var didDebugSearchCancel = false
    private var didDebugSearchReveal = false
    private var didDebugSearchHandoff = false
    private var savedLeftItem: UIBarButtonItem?
    private var savedRightItems: [UIBarButtonItem]?
    private var isSearchEditing: Bool { searchField.textField.isFirstResponder }
    /// 封面下移给搜索框让出的高度（搜索框上移后不再占位）
    /// 跟手上滑折叠进度：0=展开、1=完全收起（搜索框高度 + 页面让位一起按它插值）
    private var searchFold: CGFloat = 0
    /// applySearchFold 后把 scroll offset 归零时的重入保护
    private var adjustingFoldOffset = false
    /// 顶部给搜索框的空位：展开时 56，折叠/收起时按进度回到 0（页面不能常驻空位——收起后顶部会有大缝隙）
    private var searchDrawerSpace: CGFloat { (searchDrawerOpen && !searchFieldActive) ? searchDrawerHeight * (1 - searchFold) : 0 }
    private var visibleTracks: [[String: Any]] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return tracks }
        return tracks.filter { t in
            let title = ((t["title"] as? String) ?? (t["name"] as? String) ?? "").lowercased()
            let artist = V1RecNorm.artist((t["artist"] as? String) ?? "").lowercased()
            let album = ((t["album"] as? String) ?? (t["albumName"] as? String) ?? "").lowercased()
            return title.contains(q) || artist.contains(q) || album.contains(q)
        }
    }
    private var theme: UIColor = UIColor(white: 0.16, alpha: 1)

    /// 转场用：纯色底没有可缩放的图，保留接口但不动
    func setBackgroundScale(_ s: CGFloat) {}
    private var rows: [UIView] = []

    /// 是否「喜爱的歌曲」列表（决定行菜单里给不给「从喜爱的歌曲移除」）
    private let favoritesSource: Bool
    /// 喜爱的歌曲页用系统默认背景 + 红心封面，不跟随封面主色
    private var plainBG: Bool { favoritesSource }

    init(item: ShelfItem, tracks: [[String: Any]]? = nil, favorites: Bool = false) {
        self.item = item
        self.presetTracks = tracks
        self.favoritesSource = favorites
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        // 喜爱的歌曲：用系统默认背景（跟着系统亮暗），封面用红心；其余页面走「纯主色铺满」
        overrideUserInterfaceStyle = plainBG ? V1Theme.style : .dark
        view.backgroundColor = plainBG ? .systemBackground : .black

        if pullCollapse == nil, !V1NativeZoom.isZoomPage(self), !zoomManaged { pullCollapse = V1PullCollapse(vc: self) }

        underlay.frame = view.bounds
        underlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        underlay.backgroundColor = plainBG ? .systemBackground : theme
        view.addSubview(underlay)

        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = true
        scroll.alwaysBounceVertical = true
        scroll.delegate = self          // 下拉展开/上滑收起搜索抽屉
        view.addSubview(scroll)
        scroll.addSubview(content)

        // 内嵌方形封面：内容压在主色上，封面四周都是主色
        art.contentMode = .scaleAspectFill
        art.clipsToBounds = true
        art.layer.cornerRadius = immersiveHeader ? 0 : ShelfToken.radiusLarge
        art.layer.cornerCurve = .continuous
        art.backgroundColor = UIColor.white.withAlphaComponent(0.06)
        artBox.addSubview(art)
        artPlaceholder.contentMode = .center
        artPlaceholder.tintColor = UIColor.white.withAlphaComponent(0.32)
        artPlaceholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 46, weight: .regular)
        artPlaceholder.isHidden = true
        artBox.addSubview(artPlaceholder)
        if immersiveHeader {
            headerFade.frame = artBox.bounds
            artBox.layer.addSublayer(headerFade)
        }
        content.addSubview(artBox)

        if plainBG {
            // 「我喜欢」封面：用统一的自绘封面（和最近添加卡、播放列表网格/行同一张图），
            // 这样展开/收起时两边是同一套画，不会出现星→心对不上
            let side = Self.coverSide(forWidth: UIScreen.main.bounds.width) * UIScreen.main.scale
            art.contentMode = .scaleAspectFill
            art.backgroundColor = .clear          // 图本身是不透明的实色自绘封面，不再靠底下的粉底叠色
            art.tintColor = nil
            art.image = V1ArtworkTile.image(for: .favorites, side: side)
        }

        if let pre = presetCover {
            art.image = pre
            coverImage = pre
            if let c = V1ColorExtractor.pageTint(image: pre) { applyTheme(c) }
        }

        // 封面只认歌单自己的封面（item.artwork）；没有就显示语义占位（和资料库卡片/播放列表卡片同一张自绘封面）。
        // 以前这里还会退到第一首歌的封面——那会和卡片上的占位封面变成两张不同的图，
        // 系统 zoom 收起时就会出现「封面从专辑图换成占位图」的切换。
        let cover = plainBG ? "" : item.artwork
        if !plainBG {
            if cover.isEmpty {
                // 没封面串：有预置封面就用预置，否则停在歌单占位（不把预置图清掉）
                artPlaceholder.image = UIImage(systemName: "music.note.list")
                artPlaceholder.isHidden = art.image != nil
            } else {
                let side = (immersiveHeader ? UIScreen.main.bounds.width : Self.coverSide(forWidth: UIScreen.main.bounds.width)) * UIScreen.main.scale
                V1ArtworkBinder.bind(V1Artwork.resolve(cover, placeholder: .playlist),
                                     imageView: art, placeholder: artPlaceholder,
                                     placeholderKind: .playlist,
                                     pixels: Int(side.rounded())) { [weak self] ok in
                    guard let self else { return }
                    self.coverImage = self.art.image
                    if ok, let img = self.art.image,
                       let c = V1ColorExtractor.pageTint(image: img, cacheKey: cover) {
                        self.applyTheme(c)
                    }
                }
            }
        }
        setupNav()
        buildHeader()
        loadTracks()
        refreshTitleStar()      // 已在喜爱里 → 标题后带 ★
        V1RecentOpen.shared.record(id: item.id, title: item.title, subtitle: item.subtitle,
                                   artwork: item.artwork,
                                   tintHex: V1RecentOpen.hex(item.tint), kind: item.kind == .radio ? "radio" : "playlist")
    }

    /// 主色到位后整页换色（纯色底，没有渐变层需要同步）
    private func applyTheme(_ c: UIColor) {
        guard !plainBG else { return }
        theme = c
        underlay.backgroundColor = c
        view.backgroundColor = c
        navigationController?.navigationBar.tintColor = .white
        if immersiveHeader { updateHeaderFade() }
    }

    /// 头部底部渐隐：0.45 之前全透明，0.60→0.74→0.85→0.93 逐步盖成页面主色，1.0 全主色
    /// （stops 照 FrontAM ImmersiveCollectionArtworkLayer）
    private func updateHeaderFade() {
        guard immersiveHeader else { return }
        headerFade.frame = artBox.bounds
        headerFade.locations = [0.45, 0.60, 0.74, 0.85, 0.93, 1.0]
        headerFade.colors = [
            UIColor.clear.cgColor,
            theme.withAlphaComponent(0.18).cgColor,
            theme.withAlphaComponent(0.56).cgColor,
            theme.withAlphaComponent(0.88).cgColor,
            theme.cgColor,
            theme.cgColor
        ]
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 出现时立刻把导航栏亮出来，不做栏位动画（zoom 展开时栏位动画会和转场叠在一起）
        navigationController?.setNavigationBarHidden(false, animated: false)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // 不在这里隐藏搜索框：交互式 zoom 收起一开始就会调 viewWillDisappear，隐藏会让“层级高于详情页”的搜索框
        // 在拉下的瞬间消失。改到 viewDidDisappear：只有真的离开了（顶部不是自己）才藏。
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || isBeingDismissed || navigationController?.topViewController !== self {
            searchField.isHidden = true
        }
    }

    /// 搜索框挂载层：导航控制器 view（比详情页 view 高一层）
    private var searchOverlayHost: UIView { navigationController?.view ?? view! }

    private func mountSearchFieldOnOverlay() {
        let host = searchOverlayHost
        if searchField.superview !== host {
            host.addSubview(searchField)
        }
        searchField.isHidden = !(searchDrawerOpen || searchFieldActive)
    }


    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)

        refreshZoomDismissGestures()
        mountSearchFieldOnOverlay()

        if ProcessInfo.processInfo.arguments.contains("-v1-autoclose") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.navigationController?.dismiss(animated: true)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-autoback") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.collapseToCard()
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-pulllog") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                let navGR = (self.navigationController?.view.gestureRecognizers ?? []).map { String(describing: type(of: $0)) }
                let viewGR = (self.view.gestureRecognizers ?? []).map { String(describing: type(of: $0)) }
                let sys = self.navigationController?.interactivePopGestureRecognizer.map { String(describing: type(of: $0)) } ?? "nil"
                NSLog("[PULLLOG] scrollPan=\(self.scroll.panGestureRecognizer.isEnabled) bounces=\(self.scroll.bounces) always=\(self.scroll.alwaysBounceVertical) offset=\(self.scroll.contentOffset.y) pullCollapse=\(self.pullCollapse != nil) viewGR=\(viewGR) navGR=\(navGR) sys=\(sys)")
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-top") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.scroll.setContentOffset(.zero, animated: false)
            }
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-detailbottom") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                let h = self.scroll.contentSize.height
                if h > self.scroll.bounds.height {
                    self.scroll.setContentOffset(CGPoint(x: 0, y: h - self.scroll.bounds.height), animated: false)
                }
            }
        }
        // 诊断探针：-v1-searchhandoff 下拉展开后点一下，看系统 UISearchController 的激活态
        if ProcessInfo.processInfo.arguments.contains("-v1-searchhandoff"), !didDebugSearchHandoff {
            didDebugSearchHandoff = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.openSearchDrawer()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    self.searchField.onBegin?()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        NSLog("[SEARCHHANDOFF] systemActive=\(self.systemSearch?.isActive ?? false) systemAttached=\(self.searchControllerIsAttached()) barBottom=\(self.searchBarBottom) play=\(NSCoder.string(for: self.playBtn.frame)) shuffle=\(NSCoder.string(for: self.searchShuffleBtn.frame)) playHidden=\(self.playBtn.isHidden) shuffleHidden=\(self.searchShuffleBtn.isHidden)")
                        // 诊断：打印导航栏搜索相关子视图层级（找可见玻璃栏到底是哪个 view）
                        func dumpView(_ v: UIView, depth: Int) {
                            var n = 0
                            if depth <= 4 {
                                for sv in v.subviews where n < 40 {
                                    let cn = String(describing: type(of: sv))
                                    if depth <= 2 || cn.lowercased().contains("search") || cn.lowercased().contains("textfield") || cn.lowercased().contains("visual") {
                                        NSLog("[NAVDUMP]\(String(repeating: " ", count: depth))\(cn) f=\(NSCoder.string(for: sv.frame)) alpha=\(sv.alpha) hidden=\(sv.isHidden)")
                                        n += 1
                                    }
                                    dumpView(sv, depth: depth + 1)
                                }
                            }
                        }
                        if let navV = self.navigationController?.navigationBar { dumpView(navV, depth: 0) }
                        // 模拟点取消：结束系统搜索，应回到“展开的半透明搜索框”
                        if ProcessInfo.processInfo.environment["V1_HANDOFF_HOLD"] != "1" {
                            self.systemSearch?.isActive = false
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            NSLog("[SEARCHHANDOFF] afterDismiss systemAttached=\(self.searchControllerIsAttached()) fieldHidden=\(self.searchField.isHidden) drawerOpen=\(self.searchDrawerOpen) active=\(self.searchFieldActive)")
                        }
                    }
                }
            }
        }
        // 诊断探针：-v1-searchprobe 打开搜索抽屉并输入第一首歌的前两个字（验证过滤）
        if ProcessInfo.processInfo.arguments.contains("-v1-searchprobe"), !didDebugSearchProbe {
            didDebugSearchProbe = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                NSLog("[SEARCHPROBE] before rows=\(self.rows.count) drawerOpen=\(self.searchDrawerOpen) coverY=\(self.coverTargetFrame.minY)")
                self.openSearchDrawer()
                let firstTitle = (self.tracks.first?["title"] as? String) ?? ((self.tracks.first?["name"] as? String) ?? "")
                let kw = String(firstTitle.prefix(2))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.searchField.onBegin?()   // 触发上移 + 玻璃
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        self.searchField.setText(kw)
                        self.searchField.onChange?(kw)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                            NSLog("[SEARCHPROBE] kw=\(kw) rows=\(self.rows.count) visible=\(self.visibleTracks.count) all=\(self.tracks.count) active=\(self.searchFieldActive) editing=\(self.isSearchEditing) coverY=\(self.coverTargetFrame.minY) fieldFrame=\(NSCoder.string(for: self.searchField.frame)) cancelFrame=\(NSCoder.string(for: self.searchCancelBtn.frame))")
                            // 第二轮：取消后再点开一次，验证叉的 frame/transform 不再错位
                            self.searchCancelTapped()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                                self.searchField.onBegin?()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                    NSLog("[SEARCHPROBE2] active=\(self.searchFieldActive) field=\(NSCoder.string(for: self.searchField.frame)) cancel=\(NSCoder.string(for: self.searchCancelBtn.frame)) cancelCenter=\(NSCoder.string(for: CGPoint(x: self.searchCancelBtn.center.x, y: self.searchCancelBtn.center.y))) transform=\(NSCoder.string(for: self.searchCancelBtn.transform))")
                                }
                            }
                        }
                    }
                }
            }
        }
        // 诊断探针：-v1-searchcancel 打开→点开→输入→取消→回到抽屉→上滑收起
        if ProcessInfo.processInfo.arguments.contains("-v1-searchcancel"), !didDebugSearchCancel {
            didDebugSearchCancel = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.openSearchDrawer()
                let kw = String(((self.tracks.first?["title"] as? String) ?? "悟").prefix(2))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.searchField.onBegin?()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.searchField.setText(kw)
                        self.searchField.onChange?(kw)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            NSLog("[SEARCHCANCEL] active=\(self.searchFieldActive) editing=\(self.isSearchEditing) rows=\(self.rows.count) coverY=\(self.coverTargetFrame.minY)")
                            self.searchCancelTapped()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                NSLog("[SEARCHCANCEL] cancelled active=\(self.searchFieldActive) rows=\(self.rows.count) hidden=\(self.searchField.isHidden) coverY=\(self.coverTargetFrame.minY) open=\(self.searchDrawerOpen)")
                                self.scroll.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                    NSLog("[SEARCHCANCEL] scrolledUp open=\(self.searchDrawerOpen) hidden=\(self.searchField.isHidden) coverY=\(self.coverTargetFrame.minY)")
                                    self.scroll.setContentOffset(.zero, animated: false)
                                }
                            }
                        }
                    }
                }
            }
        }
        // 诊断探针：-v1-searchreveal 程序设置负偏移验证「下拉跟手展开 + 松手过半锁定」
        if ProcessInfo.processInfo.arguments.contains("-v1-searchreveal"), !didDebugSearchReveal {
            didDebugSearchReveal = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                NSLog("[SEARCHREVEAL] start hidden=\(self.searchField.isHidden) coverY=\(self.coverTargetFrame.minY)")
                self.scroll.setContentOffset(CGPoint(x: 0, y: -40), animated: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    NSLog("[SEARCHREVEAL] hold40 hidden=\(self.searchField.isHidden) field=\(NSCoder.string(for: self.searchField.frame)) plainAlpha=\(self.searchField.plainAlphaForProbe) coverY=\(self.coverTargetFrame.minY) offset=\(self.scroll.contentOffset.y)")
                }
            }
        }
        // 诊断探针：详情页 → 点第一张艺人 chip（验证艺人页系统 zoom 从圆头像展开）
        if ProcessInfo.processInfo.arguments.contains("-v1-artistprobe") {
            func attempt(_ left: Int) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    guard let self else { return }
                    if let first = self.artistRow.arrangedSubviews.first {
                        let name = V1RecNorm.text(V1RecNorm.artist((self.tracks.first?["artist"] as? String) ?? self.item.subtitle))
                        NSLog("[ARTISTPROBE] chip=\(type(of: first)) name=\(name)")
                        if !name.isEmpty { self.openArtist(name, source: first) }
                    } else if left > 0 {
                        attempt(left - 1)
                    }
                }
            }
            attempt(10)
        }
    }

    private var layoutPassCount = 0
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        underlay.frame = view.bounds
        if !inZoomTransition, view.bounds.width > 1 { stableLayoutWidth = view.bounds.width }
        layoutPassCount += 1
        if layoutPassCount < 400 { V1SearchLog.write("vc.layout pass=\(layoutPassCount) sys=\(systemSearch != nil) navH=\(navigationController?.navigationBar.frame.height ?? -1)") }
        // zoom 交互收起/展开进行中：不重排（否则转场途中 UIKit 的布局回调会按临时几何重算封面/列表位置 → 跳/瞬移）
        if inZoomTransition { return }
        layoutContent()
        if let pc = pullCollapse, pc.isActiveForLayout { pc.reassertGeometryIfNeeded() }
    }

    // MARK: 导航（系统 bar button：iOS 26 自带玻璃圆）

    private func setupNav() {
        navigationController?.navigationBar.tintColor = plainBG ? .label : .white
        navigationItem.largeTitleDisplayMode = .never
        let share = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"),
                                    style: .plain, target: self, action: #selector(shareTapped))
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"),
                                   style: .plain, target: nil, action: nil)
        moreItem = more
        rebuildMoreMenu()
        let back = UIBarButtonItem(image: UIImage(systemName: "chevron.backward"),
                                   style: .plain, target: self, action: #selector(collapseToCard))
        navigationItem.leftBarButtonItem = back
        navigationItem.hidesBackButton = true
        navigationItem.rightBarButtonItems = [more, share]
        setupSearch()
    }

    /// 搜索框（照 Apple Music 录屏）：最顶端下拉时横向始终整条、纵向从 0 逐渐长高（文字先不显示）；
    /// 松手过线才长到满高、文字随后淡入；点开后上移到导航栏并换成玻璃材质。
    private func setupSearch() {
        searchField.isHidden = true
        searchField.isUserInteractionEnabled = false
        searchField.setContentVisible(false, animated: false)
        searchField.onBegin = { [weak self] in self?.beginSearchEditing() }
        searchField.onChange = { [weak self] text in
            guard let self, text != self.searchText else { return }
            self.searchText = text
            self.reloadList()
        }
        // 不放进详情页 view（挂到导航控制器层，见 mountSearchFieldOnOverlay）
        searchCancelBtn.isHidden = true
        searchCancelBtn.alpha = 0
        searchCancelBtn.addTarget(self, action: #selector(searchCancelTapped), for: .touchUpInside)
        view.addSubview(searchCancelBtn)
        if v1NoSearchFieldTest {
            searchField.removeFromSuperview()
            searchField.isHidden = true
            searchCancelBtn.isHidden = true
        }
    }

    private var searchBarBottom: CGFloat {
        let winTop = view.window?.safeAreaInsets.top ?? 56
        let barH = min(navigationController?.navigationBar.frame.height ?? 44, 54)
        return winTop + max(44, barH)
    }
    // 尺寸照 astryx 对 iOS 26 搜索栏的实测：stacked 搜索框高 44、左右 insets 16；
    // 叉是 44pt 的玻璃圆钮，激活后停在搜索框右边 11pt 处。
    private var searchRestFrame: CGRect {
        let w = view.bounds.width
        return CGRect(x: 16, y: searchBarBottom, width: max(1, w - 32), height: 44)
    }
    private var searchActiveFieldFrame: CGRect {
        let w = view.bounds.width
        let winTop = view.window?.safeAreaInsets.top ?? 56
        return CGRect(x: 16, y: winTop, width: max(60, w - 16 - 11 - 44 - 16), height: 44)
    }
    private var searchCancelFrame: CGRect {
        let w = view.bounds.width
        let winTop = view.window?.safeAreaInsets.top ?? 56
        return CGRect(x: w - 16 - 44, y: winTop, width: 44, height: 44)
    }

    /// 下拉进度 → 搜索框 frame：横向始终是整条（w−24），纵向从 0 长到 44（照着 Apple Music 录屏；
    /// 不是 PullToSearch 那种小水滴——之前那版做错了）
    private func searchExpandingFrame(pull: CGFloat) -> CGRect {
        let w = view.bounds.width
        let p = min(1, max(0, pull / searchPullThreshold))
        return CGRect(x: 16, y: searchBarBottom, width: max(1, w - 32), height: 44 * p)
    }

    /// 下拉过程中：整条搜索框纵向长高（不显示文字）；松手后由 openSearchDrawer 补到满高并显出文字
    private func applySearchPull(_ pull: CGFloat) {
        guard !searchDrawerOpen, !searchFieldActive, !searchClosing else { return }
        if pull <= 0 {
            if !searchField.isHidden {
                searchField.isHidden = true
                searchField.isUserInteractionEnabled = false
            }
            return
        }
        searchField.isHidden = false
        searchField.isUserInteractionEnabled = false
        searchField.setContentVisible(false, animated: false)
        searchField.frame = searchExpandingFrame(pull: pull)
    }

    /// 文字/放大镜等完全展开后再淡入
    private func revealSearchContent() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
            guard let self, self.searchDrawerOpen, !self.searchFieldActive else { return }
            self.searchField.setContentVisible(true, animated: true)
            self.searchField.isUserInteractionEnabled = true
        }
    }

    /// 松手过线：搜索框补到满高（文字稍后才淡入），封面下移让位
    private func openSearchDrawer() {
        guard !searchDrawerOpen else { return }
        searchClosing = false
        searchFold = 0
        searchDrawerOpen = true
        refreshZoomDismissGestures()
        searchField.isHidden = false
        searchField.isUserInteractionEnabled = false
        searchField.setContentVisible(false, animated: false)
        UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0.2, options: []) {
            self.searchField.frame = self.searchRestFrame
            self.layoutContent()
        }
        revealSearchContent()
    }

    /// 点下去：不再自己画玻璃/自己演动画——把搜索交给系统 UISearchController：
    /// 官方玻璃材质、官方收窄+叉滑入+导航按钮让位的点开动画（它自己会处理）。
    /// 展开态仍然是我们自己画的半透明搜索框（下拉纵向展开那套）。
    /// 搜索页 ↔ 歌单页 动态过渡：歌单头部淡出+上滑，列表/按钮滑到搜索页的排位；取消搜索时倒放。
    private func transitionSearchMode(to search: Bool) {
        // 纵向联动：新元素从下往上出来（搜索页两个白胶囊从下面滑到位、列表上移），
        // 原元素整体往上退场（封面/标题/按钮上移出屏），不是原地淡出。
        let header: [UIView] = [artBox, titleLabel, subLabel, updateLabel, descLabel, footer,
                                artistTitle, artistScroll, relatedTitle, relatedScroll, shuffleBtn, playBtn, addBtn]
        let w = contentWidth
        let winTop = view.window?.safeAreaInsets.top ?? 56
        let top = winTop + 54 + 12
        let pillW = (w - 20 * 2 - 12) / 2
        let searchListY = top + 48 + 10
        let searchPlayFrame = CGRect(x: 20, y: top, width: pillW, height: 48)
        let searchShuffleFrame = CGRect(x: 20 + pillW + 12, y: top, width: pillW, height: 48)
        animatingSearchMode = true
        if search {
            let listStartY = listBox.frame.minY
            preSearchListY = listStartY
            let delta = min(48, max(0, listStartY - searchListY))
            // 新元素先放在下面（+46），动画里升上来
            searchPlayBtn.isHidden = false
            searchShuffleBtn.isHidden = false
            searchPlayBtn.frame = searchPlayFrame.offsetBy(dx: 0, dy: 24)
            searchShuffleBtn.frame = searchShuffleFrame.offsetBy(dx: 0, dy: 24)
            searchPlayBtn.alpha = 0
            searchShuffleBtn.alpha = 0
            UIView.animate(withDuration: 0.34, delay: 0, options: [.curveEaseInOut]) {
                for v in header {
                    v.transform = CGAffineTransform(translationX: 0, y: -delta)
                    v.alpha = 0
                }
                self.searchPlayBtn.frame = searchPlayFrame
                self.searchShuffleBtn.frame = searchShuffleFrame
                self.searchPlayBtn.alpha = 1
                self.searchShuffleBtn.alpha = 1
                self.applyLayoutNow()
            } completion: { _ in
                self.animatingSearchMode = false
                for v in header { v.isHidden = true; v.transform = .identity; v.alpha = 1 }
                self.layoutContent()
            }
        } else {
            let delta = min(48, max(0, preSearchListY - searchListY))
            // 原元素从上面退回来的位置（-delta）往回落位
            for v in header {
                v.isHidden = false
                v.transform = CGAffineTransform(translationX: 0, y: -delta)
                v.alpha = 0
            }
            searchPlayBtn.isHidden = false
            searchShuffleBtn.isHidden = false
            searchPlayBtn.alpha = 1
            searchShuffleBtn.alpha = 1
            // 两个白胶囊快速原地淡出（不再下移 24pt——下移会落进展开位 y=122 的搜索框里，和它重叠）
            UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut]) {
                self.searchPlayBtn.alpha = 0
                self.searchShuffleBtn.alpha = 0
            }
            UIView.animate(withDuration: 0.34, delay: 0, options: [.curveEaseInOut]) {
                for v in header { v.transform = .identity; v.alpha = 1 }
                self.applyLayoutNow()
            } completion: { _ in
                self.animatingSearchMode = false
                self.layoutContent()
            }
        }
    }

    /// zoom 收起手势跟搜索抽屉状态联动（不替换系统手势 delegate、不动 scroll 的 require——
    /// 之前那样会破坏 UIKit 对 zoom 手势和 scrollView 的内部协调：下拉不跟手、偶发不回弹/瞬移）。
    /// 抽屉展开（搜索框出现）→ 启用页面 view 上的 parallax / contentSwipeDismiss：下拉就由系统 zoom 手势
    /// 接成跟手缩回卡片；抽屉收起 → 关掉它们：顶部下拉回 scrollView（展开搜索框）。
    /// nav 的 interactivePopGestureRecognizer（右滑收起）不在这里关，仍由 V1ThresholdNav 的方向判断管。
    private func refreshZoomDismissGestures() {
        let sys = navigationController?.interactivePopGestureRecognizer
        for g in (view.gestureRecognizers ?? []) + (navigationController?.view.gestureRecognizers ?? []) {
            let n = String(describing: type(of: g))
            if n.contains("TransformGesture") { g.isEnabled = true; continue }
            if g === sys { continue }
            if n.contains("ParallaxTransition") || n.contains("ContentSwipeDismiss") {
                // 始终启用：是否允许开始收起交给官方 ZoomOptions.interactiveDismissShouldBegin（见 V1NativeZoom.attach）
                g.isEnabled = true
                if !zoomPansObserved.contains(ObjectIdentifier(g)) {
                    zoomPansObserved.append(ObjectIdentifier(g))
                    g.addTarget(self, action: #selector(zoomDismissPanChanged(_:)))
                }
            }
        }
    }

    /// zoom 收起的交互手势：松手提交收起时立刻藏掉搜索框（不要挂到转场结束）
    @objc private func zoomDismissPanChanged(_ g: UIGestureRecognizer) {
        if g.state == .began {
            if let tc = navigationController?.transitionCoordinator {
                tc.notifyWhenInteractionChanges { [weak self] ctx in
                    if !ctx.isCancelled {
                        DispatchQueue.main.async { self?.searchField.isHidden = true }
                    }
                }
            }
        }
    }

    private func searchControllerIsAttached() -> Bool {
        navigationItem.searchController != nil
    }

    private func beginSearchEditing() {
        V1SearchLog.write("vc.beginSearchEditing entry active=\(searchFieldActive) drawerOpen=\(searchDrawerOpen) sys=\(systemSearch != nil)")
        guard !searchFieldActive, searchDrawerOpen, systemSearch == nil else { return }
        searchFieldActive = true
        let text = searchText
        searchField.isHidden = true
        searchDrawerOpen = false
        refreshZoomDismissGestures()
        let sc = UISearchController(searchResultsController: nil)
        sc.searchResultsUpdater = self
        sc.delegate = self
        sc.obscuresBackgroundDuringPresentation = false
        sc.searchBar.placeholder = "搜索歌曲"
        sc.searchBar.text = text
        navigationItem.searchController = sc
        navigationItem.hidesSearchBarWhenScrolling = false
        if #available(iOS 16.0, *) {
            navigationItem.preferredSearchBarPlacement = .stacked
        }
        systemSearch = sc
        V1SearchLog.write("vc.attached navH=\(navigationController?.navigationBar.frame.height ?? -1) barBottom=\(searchBarBottom)")
        scroll.setContentOffset(.zero, animated: false)
        // 歌单页 → 只列歌的搜索页：整个页面随搜索框动态过渡（头部上滑淡出、按钮/列表滑到搜索页位置）
        transitionSearchMode(to: true)
        // 等搜索栏真正挂进导航栏后再激活（UISearchBar 本身不能 becomeFirstResponder，要它的输入框）。
        // 真手指点这条路之前激活会被吞（键盘先弹再收 + 50ms 就 isActive 太早）→ 这里重试到真激活为止。
        activateSystemSearch(sc, attempt: 0)
    }

    /// 系统搜索激活 + 重试（成功后重排一次，让搜索页按钮落在搜索栏正下方）
    private func activateSystemSearch(_ sc: UISearchController, attempt: Int) {
        guard systemSearch === sc else { return }
        var activated = sc.isActive
        V1SearchLog.write("vc.activate attempt=\(attempt) activeBefore=\(activated)")
        if !activated {
            sc.isActive = true
            activated = sc.isActive
        }
        if !sc.searchBar.searchTextField.isFirstResponder {
            sc.searchBar.searchTextField.becomeFirstResponder()
        }
        V1SearchLog.write("vc.activate result attempt=\(attempt) active=\(activated) firstResp=\(sc.searchBar.searchTextField.isFirstResponder) navH=\(navigationController?.navigationBar.frame.height ?? -1)")
        if !activated, attempt < 12 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self, weak sc] in
                guard let sc else { return }
                self?.activateSystemSearch(sc, attempt: attempt + 1)
            }
            return
        }
        // 激活后导航栏高度稳定下来再排一次
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.systemSearch === sc else { return }
            self.view.setNeedsLayout()
            self.layoutContent()
        }
    }

    func updateSearchResults(for searchController: UISearchController) {
        let q = searchController.searchBar.text ?? ""
        guard q != searchText else { return }
        searchText = q
        reloadList()
    }

    /// 系统搜索结束（点了取消）：拆掉系统搜索栏，回到展开的半透明搜索框（抽屉仍是展开的）
    /// 系统搜索开始收起（点叉的同一拍）：立刻开始还原动画，不等系统收起结束 → 不拖延迟
    func willDismissSearchController(_ sc: UISearchController) {
        V1SearchLog.write("vc.willDismiss")
        guard systemSearch === sc, !animatingSearchMode else { return }
        let hadText = !searchText.isEmpty
        searchFieldActive = false
        searchText = ""
        searchField.setText("")
        searchDrawerOpen = true
        refreshZoomDismissGestures()
        scroll.setContentOffset(.zero, animated: false)
        if hadText { reloadList() }

        // 自己接管收起：给系统玻璃栏拍快照（裁到搜索字段那一条），立刻拆系统搜索栏。
        // 系统的 dismiss 会叠一层暗幕，拖到 didDismiss 再拆就会看到“末尾从暗变亮”；
        // 而且系统动画时长和我们的还原动画不一致 → 画面重叠。这里三者统一成同一段 0.34s：
        // 玻璃条移到展开位并淡出 + 半透明框在原位淡入 + 歌单内容还原。
        let bar = sc.searchBar
        let overlay: UIView = navigationController?.view ?? view!
        let barInOverlay = bar.convert(bar.bounds, to: overlay)
        let tf = bar.searchTextField
        let tfInBar = tf.convert(tf.bounds, to: bar)
        let tfInOverlay = CGRect(x: barInOverlay.minX + tfInBar.minX, y: barInOverlay.minY + tfInBar.minY,
                                 width: tfInBar.width, height: tfInBar.height)
        var glassSnap: UIView?
        if let sv = bar.snapshotView(afterScreenUpdates: false) {
            let box = UIView(frame: tfInOverlay)
            box.clipsToBounds = true
            box.layer.cornerRadius = tfInOverlay.height / 2
            sv.frame = CGRect(x: -tfInBar.minX, y: -tfInBar.minY, width: barInOverlay.width, height: barInOverlay.height)
            box.addSubview(sv)
            box.isUserInteractionEnabled = false
            overlay.addSubview(box)
            glassSnap = box
        }
        navigationItem.searchController = nil
        navigationItem.hidesSearchBarWhenScrolling = true
        systemSearch = nil
        exitingSearchMode = false
        sc.searchBar.searchTextField.resignFirstResponder()

        if searchField.superview !== overlay { overlay.addSubview(searchField) }
        // 半透明框从玻璃栏所在位置（激活态：窄、靠上）起步——跟着一起往下、变宽、浮现到展开位，
        // 和玻璃快照同一段动画、同一位置（两者全程重合、交叉淡换）
        searchField.frame = tfInOverlay
        searchField.isHidden = false
        searchField.isUserInteractionEnabled = true
        searchField.setContentVisible(true, animated: false)
        searchField.alpha = 0
        transitionSearchMode(to: false)
        UIView.animate(withDuration: 0.34, delay: 0, options: [.curveEaseInOut], animations: {
            self.searchField.alpha = 1
            self.searchField.frame = self.searchRestFrame
            glassSnap?.frame = self.searchRestFrame
            glassSnap?.alpha = 0
        }, completion: { _ in
            glassSnap?.removeFromSuperview()
        })
    }

    func didDismissSearchController(_ searchController: UISearchController) {
        V1SearchLog.write("vc.didDismiss (handled in willDismiss)")
    }

    /// 返回/分享/更多 的隐藏与恢复：交叉淡入淡出（不直接硬删）
    private func setNavItemsHidden(_ hidden: Bool) {
        let apply = {
            if hidden {
                if self.savedLeftItem == nil { self.savedLeftItem = self.navigationItem.leftBarButtonItem }
                if self.savedRightItems == nil { self.savedRightItems = self.navigationItem.rightBarButtonItems }
                self.navigationItem.leftBarButtonItem = nil
                self.navigationItem.rightBarButtonItems = []
            } else {
                if let l = self.savedLeftItem { self.navigationItem.leftBarButtonItem = l }
                self.navigationItem.rightBarButtonItems = self.savedRightItems ?? []
                self.savedLeftItem = nil
                self.savedRightItems = nil
            }
        }
        if let bar = navigationController?.navigationBar {
            UIView.transition(with: bar, duration: 0.3833, options: [.transitionCrossDissolve, .allowAnimatedContent], animations: apply)
        } else {
            apply()
        }
    }

    /// 搜索框从导航栏移动回抽屉位置（不收起抽屉）
    private func returnSearchFieldToDrawer() {
        guard searchFieldActive else { return }
        if searchField.textField.isFirstResponder { searchField.textField.resignFirstResponder() }
        searchFieldActive = false
        setNavItemsHidden(false)
        searchField.setGlass(false, animated: true)
        UIView.animate(withDuration: 0.3833, delay: 0, options: [.curveEaseInOut]) {
            self.searchField.frame = self.searchRestFrame
            self.searchCancelBtn.alpha = 0
            self.searchCancelBtn.transform = CGAffineTransform(translationX: 44, y: 0)
            self.layoutContent()
        } completion: { _ in
            self.searchCancelBtn.isHidden = true
        }
    }

    @objc private func searchCancelTapped() {
        if !searchText.isEmpty {
            searchText = ""
            searchField.setText("")
            reloadList()
        }
        returnSearchFieldToDrawer()
    }

    /// 上滑/取消：搜索框缩回边缘上沿（“drain back into the edge”），封面回来
    private func closeSearchDrawer() {
        guard searchDrawerOpen else { return }
        if searchFieldActive {
            if searchField.textField.isFirstResponder { searchField.textField.resignFirstResponder() }
            searchFieldActive = false
            setNavItemsHidden(false)
            searchField.setGlass(false, animated: false)
            searchCancelBtn.isHidden = true
            searchCancelBtn.alpha = 0
            searchCancelBtn.transform = CGAffineTransform(translationX: 44, y: 0)
        }
        if isSearchEditing { searchField.textField.resignFirstResponder() }
        if !searchText.isEmpty {
            searchText = ""
            searchField.setText("")
            reloadList()
        }
        searchDrawerOpen = false
        refreshZoomDismissGestures()
        searchClosing = true
        searchField.isUserInteractionEnabled = false
        let w = view.bounds.width
        searchField.setContentVisible(false, animated: true)
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseInOut]) {
            // 折叠：和下拉展开相反的动画——高度 →0（横向仍整条宽）、封面/列表回到原位同步还原
            self.searchFold = 1
            self.searchField.frame = CGRect(x: 16, y: self.searchBarBottom, width: max(1, w - 32), height: 0)
            self.applyLayoutNow()
        } completion: { _ in
            self.searchClosing = false
            self.searchFold = 0
            if !self.searchDrawerOpen, !self.searchFieldActive { self.searchField.isHidden = true }
        }
    }

    /// 上滑跟手折叠：按滚动距离插值搜索框高度（44→0）和页面让位（56→0）
    private func applySearchFold(_ p: CGFloat) {
        guard searchDrawerOpen, !searchFieldActive, !searchClosing else { return }
        let clamped = min(max(p, 0), 1)
        searchFold = clamped
        let w = contentWidth
        let h = 44 * (1 - clamped)
        searchField.frame = CGRect(x: 16, y: searchBarBottom, width: max(1, w - 32), height: h)
        searchField.setContentVisible(clamped <= 0.001, animated: false)
        applyLayoutNow()
    }

    /// 上滑松手/减速停：折过一半 → 完全收起；没到一半 → 弹回展开
    private func finalizeSearchFold() {
        guard searchDrawerOpen, !searchFieldActive, !searchClosing, !isSearchEditing else { return }
        if searchFold >= 0.5 {
            closeSearchDrawer()
        } else if searchFold > 0 {
            reopenFromFold()
        }
    }

    private func reopenFromFold() {
        guard searchDrawerOpen, !searchFieldActive, !searchClosing else { return }
        searchClosing = true
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.searchFold = 0
            self.searchField.frame = self.searchRestFrame
            self.applyLayoutNow()
        } completion: { _ in
            self.searchClosing = false
            self.searchField.setContentVisible(true, animated: true)
        }
    }

    /// 下拉过一半松手 → 展开；不够一半 → 没长够的搜索框在回弹里缩回去
    private func finalizeSearchPull() {
        guard !searchDrawerOpen, !searchFieldActive else { return }
        let pull = max(0, -scroll.contentOffset.y)
        if pull >= searchPullThreshold * 0.5 {
            openSearchDrawer()
        }
    }

    /// 是否已在资料库：页面本身是从资料库点进来的就算在库；否则问 LibraryStore（R2 唯一真相源）
    private var inLibrary: Bool {
        if favoritesSource { return false }
        if presetTracks != nil { return true }
        return LibraryStore.shared.containsPlaylist(remoteId: item.id)
    }

    /// 顶栏 ⋯ 菜单（R3）：在库时不显示「加入资料库」，底部出现红色「从资料库删除」
    /// 注意：本项目的 UIMenu 视觉上是数组倒序排的（数组第一个 = 菜单最底部）
    private func rebuildMoreMenu() {
        var items: [UIMenuElement] = []
        if inLibrary {
            items.append(UIAction(title: "从资料库删除", image: UIImage(systemName: "trash"),
                                  attributes: .destructive) { [weak self] _ in
                self?.confirmRemoveFromLibrary()
            })
        }
        // —— 歌单级操作（对齐 AM 的 ⋯ 菜单结构）——
        // 排序方式：本地排序后重建列表
        func sortAction(_ title: String, _ cmp: @escaping ([[String: Any]]) -> [[String: Any]]) -> UIAction {
            // 选中的那一项打勾，并在下面补 A-Z（AM 的样式）
            UIAction(title: title, subtitle: sortMode == title ? "A-Z" : "", state: sortMode == title ? .on : .off) { [weak self] _ in
                guard let self else { return }
                self.sortMode = title
                self.tracks = cmp(self.tracks)
                self.reloadList()
                self.rebuildMoreMenu()
            }
        }
        let sortMenu = UIMenu(title: "排序方式", image: UIImage(systemName: "arrow.up.arrow.down"), children: [
            sortAction("默认顺序") { $0 },
            sortAction("名称") { list in
                list.sorted { (($0["title"] as? String) ?? "").localizedCompare(($1["title"] as? String) ?? "") == .orderedAscending }
            },
            sortAction("歌手") { list in
                list.sorted { V1RecNorm.artist(($0["artist"] as? String) ?? "").localizedCompare(V1RecNorm.artist(($1["artist"] as? String) ?? "")) == .orderedAscending }
            },
            sortAction("专辑") { list in
                list.sorted { (($0["album"] as? String) ?? "").localizedCompare(($1["album"] as? String) ?? "") == .orderedAscending }
            },
            sortAction("时长") { list in
                list.sorted { ((($0["duration"] as? Int) ?? 0)) < ((($1["duration"] as? Int) ?? 0)) }
            },
        ])
        items.append(sortMenu)

        // 插播：整张歌单排到当前播放之后
        items.append(UIAction(title: "插播（整张歌单）", image: UIImage(systemName: "text.insert")) { [weak self] _ in
            guard let self, !self.tracks.isEmpty,
                  let root = V1Nav.rootTab(from: self) else { return }
            for t in self.tracks.reversed() { root.insertNext(song: t) }
        })

        // 下载全部
        items.append(UIAction(title: "下载全部", image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
            guard let self, !self.tracks.isEmpty else { return }
            guard self.inLibrary else { V1Toast.show("先加入资料库才能下载"); return }
            let payload = self.tracks.map { t -> [String: Any] in
                ["provider": t["provider"] ?? "kg", "quality": v1QualityPref(), "song": t]
            }
            _ = DownloadQueue.shared.add(payload)
        })

        items.append(UIAction(title: "分享歌单链接", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
            self?.sharePlaylistLink()
        })
        items.append(UIAction(title: "复制名称", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            UIPasteboard.general.string = self?.item.title ?? ""
        })
        // 喜爱（R5）：专辑/歌单可加喜爱；这里管的是「这张歌单」本身
        if !favoritesSource {
            let favOn = LibraryStore.shared.containsFavoriteItem(kind: "playlist", id: item.id)
            items.append(UIAction(title: favOn ? "取消喜爱" : "喜爱",
                                  image: UIImage(systemName: favOn ? "heart.slash" : "heart")) { [weak self] _ in
                guard let self else { return }
                let nowOn = LibraryStore.shared.toggleFavoriteItem(kind: "playlist", id: self.item.id,
                                                                   title: self.item.title,
                                                                   subtitle: self.item.subtitle,
                                                                   artwork: self.item.artwork)
                // 喜爱一张歌单 = 把里面所有歌都加进「我喜欢」；取消喜爱 = 全部移出
                if nowOn {
                    _ = LibraryStore.shared.addSongsToFavorites(self.tracks.map { V1SongNorm.norm($0) })
                    // 加入喜爱 = 同时进资料库（R5）
                    if !self.inLibrary, !self.tracks.isEmpty {
                        _ = LibraryStore.shared.addPlaylist(remoteId: self.item.id, name: self.item.title,
                                                            songs: self.tracks.map { V1SongNorm.norm($0) },
                                                            cover: self.item.artwork)
                    }
                } else {
                    for t in self.tracks { _ = LibraryStore.shared.removeSongFromFavorites(t) }
                }
                self.likedIDs = nil
                self.refreshTitleStar()
                self.refreshRowLikes()
                self.refreshRowDownloadsInPlace()
                self.rebuildMoreMenu()
            })
        }
        if !inLibrary && !favoritesSource {
            items.append(UIAction(title: "加入资料库", image: UIImage(systemName: "plus")) { [weak self] _ in
                self?.addToLibrary()
            })
        }
        moreItem?.menu = UIMenu(children: items)
    }

    private func addToLibrary() {
        guard !tracks.isEmpty || !item.id.isEmpty else { return }
        let r = LibraryStore.shared.addPlaylist(remoteId: item.id, name: item.title,
                                                songs: tracks.map { V1SongNorm.norm($0) },
                                                cover: item.artwork)
        NSLog("[lib] addPlaylist existed=\(r.existed) added=\(r.added)")
        rebuildMoreMenu()
        updateAddButtonIcon()
        V1Toast.show(r.existed ? "已在资料库" : "已加入资料库")
    }

    private func confirmRemoveFromLibrary() {
        // R4：删除前必须确认；菜单收起后再弹，别和菜单形变抢动画
        let a = UIAlertController(title: nil,
                                  message: "确定要从资料库删除这张专辑吗？这也会将歌曲从你喜爱的项目和制作的所有播放列表移除。",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "从资料库删除", style: .destructive) { [weak self] _ in
            guard let self else { return }
            _ = LibraryStore.shared.removePlaylist(remoteId: self.item.id)
            self.rebuildMoreMenu()
            self.updateAddButtonIcon()
            // 从资料库点进来的页面：删完直接退回列表，别停在已删除的内容上
            if self.presetTracks != nil { self.collapse(animated: true) }
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak self] in
            self?.present(a, animated: true)
        }
    }

    /// 手势收起用：把滚动视图暴露给识别器（失败依赖要挂在它的 pan 上）
    var scrollForGesture: UIScrollView { scroll }
    var itemForGesture: ShelfItem { item }
    /// 手势收起用：封面视图（"封面飞回歌曲行"那一段要用）
    var coverArtForGesture: UIView { art }
    var coverImageForGesture: UIImage? { coverImage ?? art.image }

    /// V1ThresholdNav 右滑到这里：整层 / 上一页收起
    func handleBackSwipe(animated: Bool) { collapse(animated: animated) }

    @objc private func collapseToCard() { collapse(animated: true) }

    private func collapse(animated: Bool) {
        guard let nav = navigationController else { dismiss(animated: animated); return }
        // 只有自己还在栈顶时才退；否则会把上一页也一起退掉（「连退两次」）
        if nav.viewControllers.count > 1, nav.topViewController !== self {
            NSLog("[back] ignore collapse: not top")
            return
        }

        // 弹层进来的（卡片形变那条路）：导航栈里只是宿主壳，必须整层 dismiss，
        // pop 会停在空宿主上——页面看着回来了，其实盖着一层透明弹层，什么都点不动。
        if nav.presentingViewController != nil {
            // 已经是系统 zoom（attachModal 装好的：来源=卡片封面、对齐=详情页封面）就直接 dismiss。
            // 以前这里用 sourceCard（整张卡）覆盖成 .zoom { src }，会把来源换成整卡、丢掉封面对齐，
            // 收起看起来就退回老的「整卡缩放」了。只有没装 zoom 的老路径才兜底。
            if #available(iOS 18.0, *), nav.preferredTransition == nil, let src = sourceCard {
                nav.preferredTransition = .zoom { _ in src }
            }
            nav.dismiss(animated: animated)
            return
        }
        // push 进来的（资料库小卡片）：必须 pop（踩坑 #5）
        if nav.viewControllers.count > 1 {
            nav.popViewController(animated: animated)
            return
        }
        dismiss(animated: animated)
    }

    @objc private func shareTapped() { sharePlaylistLink() }

    /// 分享「安妮导入链接」：对方在「资料库 +→外部导入」粘贴即可还原这张歌单
    private func sharePlaylistLink() {
        let link = V1PlaylistShare.link(name: item.title, songs: tracks, cover: item.artwork)
        guard !link.isEmpty else {
            let a = UIAlertController(title: "没有可分享的歌曲", message: "这张歌单还是空的。",
                                      preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "好", style: .default))
            present(a, animated: true)
            return
        }
        UIPasteboard.general.string = link
        let vc = UIActivityViewController(activityItems: [link], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = view
        present(vc, animated: true)
    }

    // MARK: 版头（标题 / 副标题 / 更新时间 / 操作区）

    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let updateLabel = UILabel()
    private let descLabel = UILabel()
    private let shuffleBtn = V1RoundGlassButton(symbol: "shuffle")
    private let addBtn = V1RoundGlassButton(symbol: "arrow.down")
    /// 整张歌单下载进度：下载按钮外圈进度环 + 百分比
    private var downloadRing: CAShapeLayer?
    private var downloadPctLabel: UILabel?
    private var downloadProgressIDs: [String] = []
    private var downloadProgressTimer: Timer?
    /// 行内下载进度环（按 LibraryStore.matchKey 索引）
    private struct RowDownloadUI {
        let icon: UIImageView
        let ring: CAShapeLayer
        let track: [String: Any]
    }
    private var rowDownloadUI: [String: RowDownloadUI] = [:]
    private struct RowLikeUI {
        let star: UIImageView
        let track: [String: Any]
    }
    private var rowLikeUI: [String: RowLikeUI] = [:]
    /// 原地刷新行内喜爱★（不重建整个列表）
    private func refreshRowLikes() {
        for (_, ui) in rowLikeUI {
            ui.star.isHidden = !isLiked(ui.track)
        }
    }
    /// 原地刷新行内已下载图标（不重建整个列表）
    private func refreshRowDownloadsInPlace() {
        for (_, ui) in rowDownloadUI {
            ui.icon.isHidden = !isDownloaded(ui.track)
        }
        updateAddButtonIcon()
    }
    private let playBtn = UIButton(type: .system)
    private let playIcon = UIImageView()
    private let listBox = UIStackView()
    private let footer = UILabel()
    private let artistTitle = UILabel()
    private let artistScroll = UIScrollView()
    private let artistRow = UIStackView()
    private let relatedTitle = UILabel()
    private let relatedScroll = UIScrollView()
    private let artistSnap = V1RowSnapDelegate()
    private let relatedSnap = V1RowSnapDelegate()
    private let relatedRow = UIStackView()

    /// 前景色：喜爱页用系统语义色，其余页面压在主色上用白色
    private var fg: UIColor { plainBG ? .label : .white }
    private func fgAlpha(_ a: CGFloat) -> UIColor {
        plainBG ? UIColor.secondaryLabel.withAlphaComponent(a + 0.35) : UIColor.white.withAlphaComponent(a)
    }

    /// 喜爱状态变化时刷新标题（喜爱 → 标题后带 ★，和 AM 一致）
    private func refreshTitleStar() {
        let fav = !favoritesSource && LibraryStore.shared.containsFavoriteItem(kind: "playlist", id: item.id)
        titleLabel.text = fav ? item.title + " ★" : item.title
    }

    private func buildHeader() {
        titleLabel.text = item.title
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.75
        titleLabel.textColor = fg
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2

        subLabel.font = .systemFont(ofSize: 17)
        subLabel.textColor = fgAlpha(0.55)
        subLabel.textAlignment = .center
        subLabel.numberOfLines = 1
        // 资料库歌单没有「艺人」这一行：副标题（N 首）就放在参考图的歌手位上（17pt），第三行留空
        subLabel.text = item.subtitle
        updateLabel.text = ""

        updateLabel.font = .systemFont(ofSize: 13)
        updateLabel.textColor = fgAlpha(0.35)
        updateLabel.textAlignment = .center

        descLabel.font = .systemFont(ofSize: 14)
        descLabel.textColor = fgAlpha(0.45)
        descLabel.numberOfLines = 2
        // 不写自拟推荐文案（原来那句「为你挑选。换着听，别只听熟的。」已去掉）：
        // 现在没有官方歌单简介数据，就空着；资料库/最近播放同样空着
        descLabel.text = ""

        playBtn.backgroundColor = plainBG ? .label : .white
        playBtn.layer.cornerRadius = 24
        playBtn.setTitleColor(plainBG ? .systemBackground : .black, for: .normal)
        playBtn.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        playBtn.setTitle("播放", for: .normal)
        playIcon.image = UIImage(systemName: "play.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        playIcon.tintColor = plainBG ? .systemBackground : .black
        playIcon.translatesAutoresizingMaskIntoConstraints = false
        playBtn.addSubview(playIcon)
        NSLayoutConstraint.activate([
            playIcon.centerYAnchor.constraint(equalTo: playBtn.centerYAnchor),
            playIcon.trailingAnchor.constraint(equalTo: playBtn.titleLabel!.leadingAnchor, constant: -8),
        ])
        if plainBG {
            // 系统默认背景（可能是白底）上，白色玻璃按钮会「消失」：图标直接染成系统文字色
            shuffleBtn.makePlain(symbol: "shuffle", tint: .label,
                                 fill: UIColor.label.withAlphaComponent(0.06))
            addBtn.makePlain(symbol: "arrow.down", tint: .label,
                             fill: UIColor.label.withAlphaComponent(0.06))
        } else {
            // 深色主色页：实色圆底（白 14%）+ 白图标。玻璃效果在纯色底上看不出形状，图标发灰，显得「怪」
            shuffleBtn.makePlain(symbol: "shuffle", tint: fg,
                                 fill: UIColor.white.withAlphaComponent(0.14))
            addBtn.makePlain(symbol: "arrow.down", tint: fg,
                             fill: UIColor.white.withAlphaComponent(0.14))
        }
        playBtn.addTarget(self, action: #selector(tapPlay), for: .touchUpInside)
        shuffleBtn.addTarget(self, action: #selector(tapShuffle), for: .touchUpInside)
        addBtn.addTarget(self, action: #selector(tapAdd), for: .touchUpInside)
        // 整张歌单下载进度：按钮外圈进度环 + 下方百分比
        let ring = CAShapeLayer()
        ring.fillColor = nil
        ring.strokeColor = UIColor.white.withAlphaComponent(0.95).cgColor
        ring.lineWidth = 2.5
        ring.lineCap = .round
        ring.strokeEnd = 0
        ring.isHidden = true
        content.layer.addSublayer(ring)
        downloadRing = ring
        let pct = UILabel()
        pct.font = .systemFont(ofSize: 11, weight: .semibold)
        pct.textColor = fg
        pct.textAlignment = .center
        pct.isHidden = true
        content.addSubview(pct)
        downloadPctLabel = pct
        // 搜索态（照 Apple Music 搜索页）：播放 / 随机播放 两个白胶囊
        searchShuffleBtn.backgroundColor = plainBG ? .label : .white
        searchShuffleBtn.layer.cornerRadius = 24
        searchShuffleBtn.setTitleColor(plainBG ? .systemBackground : .black, for: .normal)
        searchShuffleBtn.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        searchShuffleBtn.setTitle("随机播放", for: .normal)
        searchShuffleBtn.addTarget(self, action: #selector(tapShuffle), for: .touchUpInside)
        searchShuffleBtn.isHidden = true
        content.addSubview(searchShuffleBtn)
        searchPlayBtn.backgroundColor = plainBG ? .label : .white
        searchPlayBtn.layer.cornerRadius = 24
        searchPlayBtn.setTitleColor(plainBG ? .systemBackground : .black, for: .normal)
        searchPlayBtn.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        searchPlayBtn.setTitle("播放", for: .normal)
        searchPlayBtn.addTarget(self, action: #selector(tapPlay), for: .touchUpInside)
        searchPlayBtn.isHidden = true
        content.addSubview(searchPlayBtn)

        listBox.axis = .vertical
        listBox.spacing = 0

        footer.font = .systemFont(ofSize: 12)
        footer.textColor = UIColor.white.withAlphaComponent(0.45)

        artistTitle.text = "精选艺人"
        artistTitle.font = .systemFont(ofSize: 19, weight: .bold)
        artistTitle.textColor = .white

        artistScroll.showsHorizontalScrollIndicator = false
        artistScroll.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        artistSnap.step = 92 + 16
        artistScroll.delegate = artistSnap
        artistRow.axis = .horizontal
        artistRow.spacing = 16
        artistRow.alignment = .top
        artistScroll.addSubview(artistRow)

        relatedTitle.text = "你可能也喜欢"
        relatedTitle.font = .systemFont(ofSize: 19, weight: .bold)
        relatedTitle.textColor = .white
        relatedTitle.isHidden = true
        relatedScroll.showsHorizontalScrollIndicator = false
        relatedScroll.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        relatedSnap.step = 148 + 12
        relatedScroll.delegate = relatedSnap
        relatedRow.axis = .horizontal
        relatedRow.spacing = 12
        relatedRow.alignment = .top
        relatedScroll.addSubview(relatedRow)
        relatedScroll.isHidden = true

        [titleLabel, subLabel, updateLabel, shuffleBtn, playBtn, addBtn, descLabel,
         listBox, footer, artistTitle, artistScroll, relatedTitle, relatedScroll].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = true
            content.addSubview($0)
        }
    }

    // MARK: 数据

    private func loadTracks() {
        if let preset = presetTracks {
            tracks = preset.map { V1SongNorm.norm($0) }
            reloadList()
            return
        }
        Task { @MainActor in
            var out: [[String: Any]] = []
            if !item.id.isEmpty {
                if item.kind == .album {
                    if item.id.hasPrefix("wy:") {
                        out = await V1NetEaseService.shared.albumSongs(id: item.id)
                    } else {
                        let d = await KugouService.shared.albumFull(id: item.id)
                        out = (d["songs"] as? [[String: Any]]) ?? []
                    }
                } else if item.id.hasPrefix("rank:") {
                    out = await KugouService.shared.rankSongs(rankId: String(item.id.dropFirst(5)), limit: 40)
                } else if item.id.hasPrefix("smart:") {
                    out = V1SmartPlaylistStore.shared.songs(for: item.id)
                } else if item.id.hasPrefix("wy:") {
                    out = await V1NetEaseService.shared.playlistTracks(id: item.id, limit: 60)
                } else {
                    out = await KugouService.shared.specialSongs(id: item.id, limit: 40)
                }
            }
            // 不再用「歌单名/副标题」关键词搜歌兜底：拿不到歌就空着
            self.tracks = out.map { V1SongNorm.norm($0) }
            self.reloadList()
        }
    }

    private func reloadList() {
        updateAddButtonIcon()
        updateThumbnailPolicy()
        rowDownloadUI.removeAll()
        rowLikeUI.removeAll()
        rows.forEach { $0.removeFromSuperview() }
        rows.removeAll()
        let listed = visibleTracks
        for (i, t) in listed.enumerated() {
            let r = songRow(t, index: i)
            listBox.addArrangedSubview(r)
            rows.append(r)
        }
        // 搜索无结果：给一行提示（和列表行同为 56pt，layoutContent 按 rows.count×56 算高度不用特判）
        if listed.isEmpty, !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let box = UIView()
            box.translatesAutoresizingMaskIntoConstraints = false
            box.heightAnchor.constraint(equalToConstant: 56).isActive = true
            let lb = UILabel()
            lb.text = "没有找到“\(searchText)”"
            lb.font = .systemFont(ofSize: 15)
            lb.textColor = fgAlpha(0.55)
            lb.textAlignment = .center
            lb.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(lb)
            NSLayoutConstraint.activate([
                lb.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                lb.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                lb.leadingAnchor.constraint(greaterThanOrEqualTo: box.leadingAnchor, constant: 20),
                lb.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -20),
            ])
            listBox.addArrangedSubview(box)
            rows.append(box)
        }
        updateRowDownloadIndicators()
        // 行里已有下载中的任务（从别处点的）→ 也起轮询
        let hasActiveTasks = DownloadQueue.shared.list().contains {
            let st = ($0["status"] as? String) ?? ""
            return st == "pending" || st == "downloading" || st == "paused"
        }
        if hasActiveTasks, downloadProgressTimer == nil {
            let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.updateRowDownloadIndicators()
                let still = DownloadQueue.shared.list().contains {
                    let st = ($0["status"] as? String) ?? ""
                    return st == "pending" || st == "downloading" || st == "paused"
                }
                if !still, self.downloadProgressIDs.isEmpty {
                    self.downloadProgressTimer?.invalidate()
                    self.downloadProgressTimer = nil
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            downloadProgressTimer = timer
        }
        footer.text = summary()
        if presetTracks == nil {
            updateLabel.text = Self.updateText(tracks)
        } else {
            // 资料库歌单：第三行放「N 首歌曲 · M 分钟」，有听歌记录再补「播放 X 次 · 累计 Y」
            var meta = footer.text ?? ""
            let st = LibraryStore.shared.playlistStat(item.id)
            if st.plays > 0 {
                let mins = Int((st.seconds / 60).rounded())
                let listen = mins >= 60 ? "\(mins / 60) 小时 \(mins % 60) 分" : "\(mins) 分钟"
                meta += " · 播放 \(st.plays) 次 · 累计 \(listen)"
            }
            updateLabel.text = meta
            footer.text = ""
        }
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            footer.text = listed.isEmpty ? "" : "找到 \(listed.count) 首歌曲"
        }
        // 资料库来源（presetTracks）只列歌，不拉在线艺人/推荐段
        if presetTracks == nil {
            // 搜索时不要每敲一个字就重建艺人栏（会闪、还会重复发头像请求）；清空搜索后恢复重建
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                buildArtists()
            }
        } else {
            artistTitle.isHidden = true
            artistScroll.isHidden = true
            relatedTitle.isHidden = true
            relatedScroll.isHidden = true
        }
        layoutContent()
        for r in rows { r.alpha = 0 }
        for (i, r) in rows.prefix(14).enumerated() {
            UIView.animate(withDuration: 0.22, delay: 0.03 * Double(i), options: [.curveEaseOut]) {
                r.alpha = 1
            }
        }
        for r in rows.dropFirst(14) { r.alpha = 1 }
        if presetTracks == nil { loadRelated() }
    }

    private func summary() -> String {
        let n = tracks.count
        var sec = 0
        for t in tracks {
            for k in ["duration", "timelen", "time"] {
                if let v = t[k] as? Int { sec += (k == "timelen" ? v / 1000 : v); break }
                if let v = (t[k] as? String).flatMap({ Int($0) }) { sec += (k == "timelen" ? v / 1000 : v); break }
            }
        }
        guard n > 0 else { return "" }
        let mins = max(1, sec / 60)
        return sec > 0 ? "\(n) 首歌曲 · \(mins) 分钟" : "\(n) 首歌曲"
    }

    private func buildArtists() {
        artistRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var names: [String] = []
        for t in tracks {
            let a = V1RecNorm.text(V1RecNorm.artist((t["artist"] as? String) ?? ""))
            guard !a.isEmpty, !names.contains(a) else { continue }
            names.append(a)
            if names.count >= 8 { break }
        }
        guard !names.isEmpty else { artistTitle.isHidden = true; artistScroll.isHidden = true; layoutContent(); return }
        artistTitle.isHidden = false
        artistScroll.isHidden = false
        Task { @MainActor in
            await V1ArtistPic.shared.fetch(names)
            for n in names {
                let chip = artistChip(n)
                artistRow.addArrangedSubview(chip)
            }
            self.layoutContent()
        }
    }

    private var relatedLoaded = false
    private func loadRelated() {
        guard !relatedLoaded else { return }
        relatedLoaded = true
        let artist = V1RecNorm.artist((tracks.first?["artist"] as? String) ?? item.subtitle)
        guard !artist.isEmpty else { return }
        Task { @MainActor in
            var albums = await KugouService.shared.searchAlbums(keyword: artist, page: 1, limit: 10)
            albums = albums.filter { (($0["id"] as? String) ?? "") != self.item.id }
            if albums.isEmpty {
                albums = await KugouService.shared.searchAlbums(keyword: self.item.title, page: 1, limit: 10)
            }
            let picked = albums.prefix(8)
            guard !picked.isEmpty else { return }
            for a in picked {
                let card = self.relatedCard(a)
                self.relatedRow.addArrangedSubview(card)
            }
            self.relatedTitle.isHidden = false
            self.relatedScroll.isHidden = false
            self.relatedRow.alpha = 0
            UIView.animate(withDuration: 0.24) { self.relatedRow.alpha = 1 }
            self.layoutContent()
        }
    }

    private func relatedCard(_ a: [String: Any]) -> UIView {
        let card = V1RelatedCard()
        card.configure(title: (a["name"] as? String) ?? "",
                       subtitle: (a["artist"] as? String) ?? "",
                       pic: (a["pic"] as? String) ?? (a["cover"] as? String) ?? "")
        let album = ShelfItem(kind: .album, id: (a["id"] as? String) ?? "",
                              title: (a["name"] as? String) ?? "",
                              subtitle: (a["artist"] as? String) ?? "",
                              artwork: (a["pic"] as? String) ?? (a["cover"] as? String) ?? "")
        card.addAction(UIAction { [weak self] _ in
            guard let self, let nav = self.navigationController else { return }
            let vc = V1PlaylistDetailController(item: album)
            let hit = V1MorphCoverRect.largestImage(in: card)
            if hit.rect != .zero {
                let src = V1PendingMorph.Source(card: card.convert(card.bounds, to: nil), cover: hit.rect,
                                                image: hit.image, identity: "\(album.id)|\(album.artwork)")
                V1PendingMorph.set(src)
                vc.morphSource = src
                vc.pullCollapseRect = hit.rect
            }
            let srcView = V1MorphCoverRect.largestImageView(in: card)
            V1NativeZoom.attach(to: vc, source: { [weak srcView] in srcView })
            nav.pushViewController(vc, animated: true)
        }, for: .touchUpInside)
        return card
    }

    private func artistChip(_ name: String) -> UIView {
        let box = UIControl()
        box.translatesAutoresizingMaskIntoConstraints = false
        let d: CGFloat = 92
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        iv.layer.cornerRadius = d / 2
        iv.frame = CGRect(x: 0, y: 0, width: d, height: d)
        iv.isUserInteractionEnabled = false
        if let pic = V1ArtistPic.shared.cached(name) { V1ImageCache.shared.load(pic, into: iv) }
        box.addSubview(iv)
        let l = UILabel()
        l.text = name
        l.font = .systemFont(ofSize: 12)
        l.textColor = UIColor.white.withAlphaComponent(0.8)
        l.textAlignment = .center
        l.frame = CGRect(x: -6, y: d + 6, width: d + 12, height: 15)
        l.isUserInteractionEnabled = false
        box.addSubview(l)
        box.widthAnchor.constraint(equalToConstant: d).isActive = true
        box.heightAnchor.constraint(equalToConstant: d + 24).isActive = true
        box.addAction(UIAction { [weak self, weak box] _ in self?.openArtist(name, source: box) }, for: .touchUpInside)
        return box
    }

    private func openArtist(_ name: String, source: UIView? = nil) {
        Task { @MainActor in
            let list = await KugouService.shared.searchArtists(keyword: name)
            guard let a = list.first(where: { (($0["name"] as? String) ?? "") == name }) ?? list.first,
                  let id = a["id"] as? String, !id.isEmpty else {
                V1Toast.show("找不到这位歌手")
                return
            }
            let vc = V1ArtistController(artistId: id, name: (a["name"] as? String) ?? name,
                                        pic: (a["pic"] as? String) ?? "")
            // 歌手页：普通 push（从右侧切入），不做 zoom 展开
            self.presentSelfInNav(vc, source: nil)
        }
    }

    private func presentSelfInNav(_ vc: UIViewController, source: (() -> UIView?)? = nil) {
        if let nav = navigationController {
            V1NativeZoom.push(vc, on: nav, source: source)
        } else {
            let nav = V1TransparentNav(rootViewController: vc)
            if let source, V1NativeZoom.isAvailable {
                V1NativeZoom.attachModal(nav: nav, destination: vc, source: source)
            }
            nav.modalPresentationStyle = .fullScreen
            present(nav, animated: true)
        }
    }

    // MARK: 单曲行

    /// 曲目行（对齐参考图）：行高 56
    /// 左起顺序：喜欢★/序号（中心 x≈10）→ 缩略图 48（x=20，y=4）→ 标题 17pt/歌手 15pt（x=80）
    /// → 右侧「已下载」圆 + ⋯（中心 x = 屏宽-35）
    private func songRow(_ t: [String: Any], index: Int) -> UIView {
        let row = UIControl()
        row.translatesAutoresizingMaskIntoConstraints = false

        let liked = isLiked(t)

        // 左边：喜欢★，没有喜欢的歌显示序号
        let star = UIImageView(image: UIImage(systemName: "star.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .medium)))
        star.tintColor = plainBG ? UIColor.tertiaryLabel : UIColor.white.withAlphaComponent(0.75)
        star.contentMode = .center
        star.translatesAutoresizingMaskIntoConstraints = false
        star.isHidden = !liked
        row.addSubview(star)

        // 序号：只有「整张同一专辑」时才显示（歌单不需要序号）；专辑里序号占封面缩略图的位置
        let albumMode = !showThumbnails
        let num = UILabel()
        num.text = "\(index + 1)"
        num.font = .systemFont(ofSize: 15)
        num.textColor = fgAlpha(0.45)
        num.textAlignment = .center
        num.translatesAutoresizingMaskIntoConstraints = false
        num.isHidden = !albumMode
        row.addSubview(num)

        // 当前播放圆点（喜欢的歌已经是★了，这里只在非喜欢行显示）
        let dot = UIView()
        dot.backgroundColor = fg
        dot.layer.cornerRadius = 3
        dot.isHidden = true
        dot.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(dot)

        // 单曲缩略图（整张同专辑时隐藏，只留序号/星标）
        let iv = UIImageView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.layer.cornerRadius = 5
        iv.layer.cornerCurve = .continuous
        iv.backgroundColor = plainBG ? UIColor.secondarySystemFill : UIColor.white.withAlphaComponent(0.10)
        iv.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(iv)
        var coverURL = (t["cover"] as? String) ?? (t["img"] as? String) ?? ""
        if coverURL.isEmpty, let aid = (t["albumId"] as? String) ?? (t["album_id"] as? String),
           !aid.isEmpty, aid != "0" {
            coverURL = "https://imge.kugou.com/stdmusic/240/\(aid).jpg"
        }
        iv.isHidden = !showThumbnails
        if showThumbnails, !coverURL.isEmpty { V1ImageCache.shared.load(coverURL, into: iv) }

        let title = UILabel()
        title.text = (t["title"] as? String) ?? (t["name"] as? String) ?? ""
        title.font = .systemFont(ofSize: 17)
        title.textColor = fg
        title.lineBreakMode = .byTruncatingTail
        title.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(title)

        let artist = UILabel()
        artist.text = V1RecNorm.artist((t["artist"] as? String) ?? "")
        artist.font = .systemFont(ofSize: 15)
        artist.textColor = fgAlpha(0.4)
        artist.lineBreakMode = .byTruncatingTail
        artist.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(artist)

        let more = UIButton(type: .system)
        more.setImage(UIImage(systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        more.tintColor = fgAlpha(0.45)
        more.translatesAutoresizingMaskIntoConstraints = false
        // 系统菜单：点一下直接弹出（不再走 actionSheet，也不会被整行的点击手势吃掉）
        more.menu = songMenu(t)
        more.showsMenuAsPrimaryAction = true
        row.addSubview(more)

        // 已下载标记（参考图：⋯ 左边一个灰圆）
        let dl = UIImageView(image: UIImage(systemName: "arrow.down.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)))
        dl.tintColor = fgAlpha(0.35)
        dl.translatesAutoresizingMaskIntoConstraints = false
        dl.isHidden = !isDownloaded(t)
        // 行内下载进度环（下载中显示，覆盖在 dl 的位置）
        let dlRing = CAShapeLayer()
        dlRing.fillColor = nil
        dlRing.strokeColor = (plainBG ? UIColor.label : UIColor.white).withAlphaComponent(0.85).cgColor
        dlRing.lineWidth = 2
        dlRing.lineCap = .round
        dlRing.strokeEnd = 0
        dlRing.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
        dlRing.path = UIBezierPath(ovalIn: CGRect(x: 2, y: 2, width: 16, height: 16)).cgPath
        dlRing.isHidden = true
        dl.layer.addSublayer(dlRing)
        let dlKey = LibraryStore.matchKey(t)
        if !dlKey.isEmpty {
            rowDownloadUI[dlKey] = RowDownloadUI(icon: dl, ring: dlRing, track: t)
        }
        row.addSubview(dl)
        let likeKey = Bridge.songIdentity(t)
        if !likeKey.isEmpty {
            rowLikeUI[likeKey] = RowLikeUI(star: star, track: t)
        }

        let line = UIView()
        line.backgroundColor = plainBG ? UIColor.separator : UIColor.white.withAlphaComponent(0.16)
        line.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(line)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 56),
            star.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 3),
            star.widthAnchor.constraint(equalToConstant: 16),
            star.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            star.heightAnchor.constraint(equalToConstant: 16),
            num.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 20),
            num.widthAnchor.constraint(equalToConstant: 28),
            num.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            iv.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 20),
            iv.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 48),
            iv.heightAnchor.constraint(equalToConstant: 48),
            title.leadingAnchor.constraint(equalTo: row.leadingAnchor,
                                           constant: showThumbnails ? 80 : 52),
            title.topAnchor.constraint(equalTo: row.topAnchor, constant: 9),
            artist.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            artist.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            more.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            more.widthAnchor.constraint(equalToConstant: 40),
            more.heightAnchor.constraint(equalToConstant: 40),
            more.centerXAnchor.constraint(equalTo: row.trailingAnchor, constant: -35),
            dl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            dl.widthAnchor.constraint(equalToConstant: 20),
            dl.heightAnchor.constraint(equalToConstant: 20),
            dl.centerXAnchor.constraint(equalTo: more.centerXAnchor, constant: -25),
            title.trailingAnchor.constraint(lessThanOrEqualTo: dl.leadingAnchor, constant: -8),
            line.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 20),
            line.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -20),
            line.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            line.heightAnchor.constraint(equalToConstant: 0.5),
        ])
        row.addAction(UIAction { [weak self] _ in self?.play(index) }, for: .touchUpInside)
        return row
    }

    /// 这首歌是否已在「我喜欢」里（R8：全部走 LibraryStore）
    private func isLiked(_ t: [String: Any]) -> Bool {
        let sid = Bridge.songIdentity(t)
        guard !sid.isEmpty else { return false }
        if likedIDs == nil {
            likedIDs = Set(LibraryStore.shared.favoriteSongs().map { Bridge.songIdentity($0) })
        }
        return likedIDs?.contains(sid) ?? false
    }

    private func isDownloaded(_ t: [String: Any]) -> Bool {
        LibraryStore.shared.meta(for: t).downloaded
    }

    /// 喜欢集合缓存（列表重建时清空）
    private var likedIDs: Set<String>?
    /// 整张列表都是同一张专辑 → 只显示序号/星标，不显示单曲封面（对齐参考图）
    private var showThumbnails = true
    /// 当前排序方式（菜单里的勾选状态）
    private var sortMode = "默认顺序"

    private func updateThumbnailPolicy() {
        var albums = Set<String>()
        for t in tracks {
            let a = ((t["album"] as? String) ?? (t["albumName"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            let id = (t["albumId"] as? String) ?? (t["album_id"] as? String) ?? ""
            albums.insert(a.isEmpty ? "id:\(id)" : a)
        }
        showThumbnails = albums.count > 1
    }

    /// 正在播放判定：按「标题 + 歌手」对 V1NowPlaying（它只存这两个字段）
    private func isCurrentSong(_ t: [String: Any]) -> Bool {
        let np = V1NowPlaying.shared
        guard !np.title.isEmpty else { return false }
        let title = (t["title"] as? String) ?? (t["name"] as? String) ?? ""
        let artist = V1RecNorm.artist((t["artist"] as? String) ?? "")
        return title == np.title && (artist.isEmpty || artist == np.artist)
    }

    /// 行内 ⋯：全 App 共用的歌曲菜单（V1SongContextMenu）
    private func songMenu(_ t: [String: Any]) -> UIMenu {
        V1SongContextMenu.menu(for: t, host: self, onChanged: { [weak self] in
            guard let self else { return }
            self.likedIDs = nil
            self.refreshRowLikes()
            self.refreshRowDownloadsInPlace()
        })
    }

    /// 单曲从资料库删除（R4：先确认）
    private func confirmRemoveSongFromLibrary(_ t: [String: Any]) {
        let a = UIAlertController(title: nil,
                                  message: "确定要从资料库删除这首歌曲吗？这也会将它从你喜爱的项目和制作的所有播放列表移除。",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "从资料库删除", style: .destructive) { [weak self] _ in
            _ = LibraryStore.shared.removeSongFromLibrary(t)
            guard let self else { return }
            self.likedIDs = nil
            self.refreshRowLikes()
            self.refreshRowDownloadsInPlace()
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(a, animated: true)
    }

    // MARK: 播放

    private func play(_ index: Int) {
        let queue = visibleTracks.map(V1SongNorm.norm)
        guard queue.indices.contains(index) else { return }
        // 队列从选中这首开始（播放器按队列顺序续播）
        V1PendingSong.shared.song = queue[index]
        V1PendingSong.shared.queue = Array(queue[index...])
        V1Nav.rootTab(from: self)?.playPendingInBackground()
        V1RecStore.shared.record(.play, song: queue[index])
        LibraryStore.shared.startPlaylistPlay(item.id)
        refreshTitleStar()
        // 不 reloadList：原来这里每次播放都重建整张列表（几十行视图 + 封面加载）→ 闪烁/掉帧
    }

    @objc private func tapPlay() { play(0) }

    @objc private func tapShuffle() {
        guard !tracks.isEmpty else { return }
        var q = tracks.map(V1SongNorm.norm)
        q.shuffle()
        V1PendingSong.shared.song = q.first
        V1PendingSong.shared.queue = q
        V1Nav.rootTab(from: self)?.playPendingInBackground()
        if let f = q.first { V1RecStore.shared.record(.play, song: f) }
        LibraryStore.shared.startPlaylistPlay(item.id)
    }

    @objc private func tapAdd() {
        // 还没加入资料库：这里是「+」，点了先加入资料库；加入后才变成下载按钮
        if !inLibrary {
            addToLibrary()
            return
        }
        // 全部下载完：按钮是 ✓，点它 = 询问是否删除下载
        if downloadProgressTimer == nil, !tracks.isEmpty, allTracksDownloaded() {
            confirmDeleteDownloads()
            return
        }
        // 下载进行中：再点一次 = 终止/取消这批下载（Apple Music 的“有进度环的终止按钮”）
        if downloadProgressTimer != nil, !downloadProgressIDs.isEmpty {
            cancelCurrentDownload()
            return
        }
        guard !tracks.isEmpty else {
            V1Toast.show("这个歌单还没有可下载的歌曲")
            return
        }
        let payload: [[String: Any]] = tracks.map {
            ["provider": $0["provider"] ?? "kg", "quality": v1QualityPref(), "song": $0]
        }
        let before = Set(DownloadQueue.shared.list().compactMap { $0["id"] as? String })
        let r = DownloadQueue.shared.add(payload)
        let added = (r["added"] as? Int) ?? 0
        V1Toast.show(added > 0 ? "已加入下载队列 \(added) 首" : "都已在下载队列里")
        let newIDs = DownloadQueue.shared.list().compactMap { $0["id"] as? String }.filter { !before.contains($0) }
        if !newIDs.isEmpty { beginDownloadProgress(newIDs) }
    }

    /// 开始轮询这批任务的下载进度（DownloadQueue 没有原生通知，0.35s 轮询 list()）
    private func beginDownloadProgress(_ ids: [String]) {
        downloadProgressIDs = ids
        setAddButtonDownloading(true)
        downloadRing?.isHidden = false
        downloadPctLabel?.isHidden = false
        downloadPctLabel?.text = "0%"
        downloadRing?.strokeEnd = 0
        downloadProgressTimer?.invalidate()
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            self?.refreshDownloadProgress()
        }
        RunLoop.main.add(timer, forMode: .common)
        downloadProgressTimer = timer
        refreshDownloadProgress()
    }

    /// 刷新每一行的下载进度环（按 标题|歌手 匹配 DownloadQueue 的任务）
    private func updateRowDownloadIndicators() {
        var active: [String: (CGFloat, String)] = [:]
        for t in DownloadQueue.shared.list() {
            let st = (t["status"] as? String) ?? ""
            let rec = (t["received"] as? NSNumber)?.doubleValue ?? 0
            let tot = (t["total"] as? NSNumber)?.doubleValue ?? 0
            let p: CGFloat = st == "done" ? 1 : (tot > 0 ? CGFloat(min(1, rec / tot)) : 0)
            let key = LibraryStore.matchKey(["title": (t["name"] as? String) ?? "",
                                             "artist": (t["artist"] as? String) ?? ""])
            guard !key.isEmpty else { continue }
            active[key] = (p, st)
        }
        for (key, ui) in rowDownloadUI {
            let dl = ui.icon
            if let (p, st) = active[key], st == "pending" || st == "downloading" || st == "paused" {
                dl.image = nil
                dl.isHidden = false
                ui.ring.isHidden = false
                ui.ring.strokeEnd = p
            } else {
                ui.ring.isHidden = true
                dl.image = UIImage(systemName: "arrow.down.circle.fill",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
                dl.isHidden = !isDownloaded(ui.track)
            }
        }
    }

    private func refreshDownloadProgress() {
        updateRowDownloadIndicators()
        let mine = DownloadQueue.shared.list().filter {
            downloadProgressIDs.contains(($0["id"] as? String) ?? "")
        }
        guard !mine.isEmpty else {
            downloadProgressTimer?.invalidate(); downloadProgressTimer = nil
            return
        }
        var sum: CGFloat = 0
        var finished = true
        for t in mine {
            let st = (t["status"] as? String) ?? ""
            if st == "done" { sum += 1; continue }
            if st == "error" { continue }
            finished = false
            let rec = (t["received"] as? NSNumber)?.doubleValue ?? 0
            let tot = (t["total"] as? NSNumber)?.doubleValue ?? 0
            if tot > 0 { sum += CGFloat(min(1, rec / tot)) }
        }
        let p = max(0, min(1, sum / CGFloat(mine.count)))
        downloadRing?.strokeEnd = p
        downloadPctLabel?.text = "\(Int((p * 100).rounded()))%"
        if finished {
            let failed = mine.filter { (($0["status"] as? String) ?? "") == "error" }.count
            if failed > 0 { V1Toast.show("下载失败 \(failed) 首") }
            downloadProgressTimer?.invalidate()
            downloadProgressTimer = nil
            downloadProgressIDs = []
            setAddButtonDownloading(false)
            refreshRowDownloadsInPlace()   // 原地更新已下载图标，不刷新页面
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.downloadRing?.isHidden = true
                self?.downloadPctLabel?.isHidden = true
            }
        }
    }

    /// 下载按钮图标切换：下载中 → 终止（stop.fill）；结束 → 全部下完显示 ✓，否则 arrow.down
    private func setAddButtonDownloading(_ on: Bool) {
        if on {
            addBtn.setImage(UIImage(systemName: "stop.fill",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)), for: .normal)
        } else {
            updateAddButtonIcon()
        }
    }

    private func allTracksDownloaded() -> Bool {
        guard !tracks.isEmpty else { return false }
        return tracks.allSatisfy { isDownloaded($0) }
    }

    private func updateAddButtonIcon() {
        if downloadProgressTimer != nil { return }
        // 未加入资料库 = 「+」；加入后 = 下载箭头；全部下完 = ✓
        if !inLibrary {
            addBtn.setImage(UIImage(systemName: "plus",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)), for: .normal)
            return
        }
        let name = allTracksDownloaded() ? "checkmark" : "arrow.down"
        addBtn.setImage(UIImage(systemName: name,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
    }

    /// 点 ✓：确认后删除这张歌单/专辑里已下载的歌曲
    private func confirmDeleteDownloads() {
        let a = UIAlertController(title: "删除下载？", message: "只删除这里已下载的文件（已下载列表清掉），歌单/专辑和喜爱仍保留在资料库。移出资料库请用右上角「…」→「从资料库删除」。",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "删除下载", style: .destructive) { [weak self] _ in
            guard let self else { return }
            _ = LibraryStore.shared.removeDownloadedSongs(self.tracks)
            self.refreshRowDownloadsInPlace()
            self.updateAddButtonIcon()
            V1Toast.show("已删除下载")
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(a, animated: true)
    }

    /// 点终止按钮：取消这批下载任务、藏进度环、图标还原
    private func cancelCurrentDownload() {
        let ids = downloadProgressIDs
        _ = DownloadQueue.shared.cancel(ids: ids)
        downloadProgressTimer?.invalidate()
        downloadProgressTimer = nil
        downloadProgressIDs = []
        downloadRing?.isHidden = true
        downloadRing?.strokeEnd = 0
        downloadPctLabel?.isHidden = true
        setAddButtonDownloading(false)
        V1Toast.show("已取消下载")
    }

    // MARK: 布局（单一滚动容器，按内容高度顺序摆）
    /// 搜索态（照 Apple Music 搜索页）：系统搜索栏 + 「播放 / 随机播放」两个白胶囊 + 歌曲列表，
    /// 没有封面/标题/艺人/推荐；输入时列表按过滤结果重建。
    private func layoutSearchResultsMode(_ w: CGFloat) {
        V1SearchLog.write("vc.layoutSearchResults w=\(w) barBottom=\(searchBarBottom) rows=\(rows.count)")
        if !animatingSearchMode {
            artBox.isHidden = true
            titleLabel.isHidden = true
            subLabel.isHidden = true
            updateLabel.isHidden = true
            descLabel.isHidden = true
            footer.isHidden = true
            artistTitle.isHidden = true
            artistScroll.isHidden = true
            relatedTitle.isHidden = true
            relatedScroll.isHidden = true
            shuffleBtn.isHidden = true
            addBtn.isHidden = true
            playBtn.isHidden = true
        }
        searchPlayBtn.isHidden = false
        searchShuffleBtn.isHidden = false

        // 激活态导航栏高度是固定的（日志实测 54：搜索栏在导航栏那一行）；不能用 searchBarBottom——
        // 激活动画中它会在 108（搜索栏还没上移）和 54 之间变，按钮/列表会跟着跳 54pt。
        let winTop = view.window?.safeAreaInsets.top ?? 56
        let top = winTop + 54 + 12
        let pillW = (w - 20 * 2 - 12) / 2
        searchPlayBtn.frame = CGRect(x: 20, y: top, width: pillW, height: 48)
        searchShuffleBtn.frame = CGRect(x: 20 + pillW + 12, y: top, width: pillW, height: 48)
        var y = top + 48 + 10
        let listH = CGFloat(rows.count) * 56
        listBox.frame = CGRect(x: 0, y: y, width: w, height: listH)
        y += listH
        y += max(view.safeAreaInsets.bottom, 16) + 120
        content.frame = CGRect(x: 0, y: 0, width: w, height: y)
        scroll.contentSize = CGSize(width: w, height: y)
    }


    /// 过渡动画期间（transitionSearchMode 正在跑）：系统挂搜索栏会触发 viewDidLayoutSubviews / 激活重排，
    /// 它们再调 layoutContent() 会把动画里的 frame 重设为终态 → 0.32s 动画被瞬间打断（看起来就是瞬间切换）。
    /// 所以动画期间 layoutContent() 直接跳过，由 transitionSearchMode 自己调 applyLayoutNow()。
    private func layoutContent() {
        // 搜索抽屉收起动画进行中：系统布局回调会按终态重排 → 会截断“折叠”动画 → 跳过，动画块自己调 applyLayoutNow
        if animatingSearchMode || searchClosing { return }
        applyLayoutNow()
    }

    private func applyLayoutNow() {
        let w = contentWidth
        guard w > 1 else { return }
        // 搜索态（已点开系统搜索）：只列歌的搜索页，没有封面/标题/艺人/推荐；取消搜索后恢复歌单页布局
        if systemSearch != nil && !exitingSearchMode {
            layoutSearchResultsMode(w)
            return
        }
        // 恢复歌单页的显示状态（搜索态里藏起来的）；动态过渡期间交给动画管 isHidden/alpha
        if !animatingSearchMode {
            let shown: [UIView] = [artBox, titleLabel, subLabel, updateLabel, descLabel, footer,
                                   artistTitle, artistScroll, relatedTitle, relatedScroll, shuffleBtn, playBtn, addBtn]
            for v in shown { v.isHidden = false; v.alpha = 1; v.transform = .identity }
            shuffleBtn.isHidden = false
            playBtn.isHidden = false
            addBtn.isHidden = false
            searchShuffleBtn.isHidden = true
            searchShuffleBtn.alpha = 1
            searchPlayBtn.isHidden = true
            searchPlayBtn.alpha = 1
            if presetTracks == nil {
                let hasArtists = !artistRow.arrangedSubviews.isEmpty
                let hasRelated = !relatedRow.arrangedSubviews.isEmpty
                artistTitle.isHidden = !hasArtists
                artistScroll.isHidden = !hasArtists
                relatedTitle.isHidden = !hasRelated
                relatedScroll.isHidden = !hasRelated
            }
        }
        // 规范：封面内嵌居中方形，内容从封面下方开始；沉浸式头部则内容从 1.28 头部下沿开始
        let cover = coverTargetFrame
        artBox.frame = cover
        art.frame = artBox.bounds
        artPlaceholder.frame = artBox.bounds
        if immersiveHeader {
            art.layer.cornerRadius = 0
            artBox.layer.shadowOpacity = 0
            updateHeaderFade()
        } else {
            // 原生卡片自带阴影，封面底下不再叠一层我们自己的阴影
            art.layer.cornerRadius = ShelfToken.radiusLarge
            artBox.layer.shadowOpacity = 0
        }
        // 参考实测（420pt 宽）：封面 142..433，标题字顶 459，歌手 489，meta 516，按钮 542..590，列表 613
        // 三行用固定槽位（封面底 +20 / +50 / +78），哪一行没有也保持同样的节奏
        let cb = immersiveHeader ? w / 1.28 : cover.maxY
        titleLabel.frame = CGRect(x: 24, y: cb + 20, width: w - 48, height: 30)
        if let s = subLabel.text, !s.isEmpty {
            subLabel.frame = CGRect(x: 24, y: cb + 50, width: w - 48, height: 22)
        } else { subLabel.frame = .zero }
        if let u = updateLabel.text, !u.isEmpty {
            updateLabel.frame = CGRect(x: 24, y: cb + 78, width: w - 48, height: 18)
        } else { updateLabel.frame = .zero }

        var y: CGFloat = cb + 109
        let playW: CGFloat = 160, playH: CGFloat = 48, side: CGFloat = 48, gap: CGFloat = 14
        let groupW = side * 2 + playW + gap * 2
        let groupX = (w - groupW) / 2
        shuffleBtn.frame = CGRect(x: groupX, y: y, width: side, height: side)
        playBtn.frame = CGRect(x: groupX + side + gap, y: y, width: playW, height: playH)
        addBtn.frame = CGRect(x: groupX + side + gap + playW + gap, y: y, width: side, height: side)
        if let ring = downloadRing {
            ring.frame = addBtn.frame
            ring.path = UIBezierPath(ovalIn: addBtn.bounds.insetBy(dx: -3, dy: -3)).cgPath
        }
        downloadPctLabel?.frame = CGRect(x: addBtn.frame.midX - 22, y: addBtn.frame.maxY + 2, width: 44, height: 14)
        y += playH + 23

        if let d = descLabel.text, !d.isEmpty {
            descLabel.frame = CGRect(x: 20, y: y, width: w - 40, height: 38); y += 44
        } else { descLabel.frame = .zero }

        let listH = CGFloat(rows.count) * 56
        listBox.frame = CGRect(x: 0, y: y, width: w, height: listH); y += listH + 12

        if let f = footer.text, !f.isEmpty {
            footer.frame = CGRect(x: 20, y: y, width: w - 40, height: 16); y += 28
        } else { footer.frame = .zero }

        if !artistTitle.isHidden {
            artistTitle.frame = CGRect(x: 20, y: y, width: w - 40, height: 24); y += 32
            artistScroll.frame = CGRect(x: 0, y: y, width: w, height: 116); y += 116
            // UIStackView 的 sizeToFit 在自动布局还没算完时会给出 0/错宽度 → arrangedSubviews 挤在一起重叠、
            // 横向 contentSize 也不够 → 拖不动。改用 systemLayoutSizeFitting 算栈的真实宽度。
            artistRow.layoutIfNeeded()
            let artistW = max(1, artistRow.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width)
            artistRow.frame = CGRect(x: 0, y: 0, width: artistW, height: 116)
            artistScroll.contentSize = CGSize(width: artistW + 40, height: 116)
        } else {
            artistTitle.frame = .zero
            artistScroll.frame = .zero
        }

        if !relatedTitle.isHidden {
            relatedTitle.frame = CGRect(x: 20, y: y, width: w - 40, height: 26); y += 34
            relatedScroll.frame = CGRect(x: 0, y: y, width: w, height: 196); y += 196
            relatedRow.layoutIfNeeded()
            let relatedW = max(1, relatedRow.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width)
            relatedRow.frame = CGRect(x: 0, y: 0, width: relatedW, height: 196)
            relatedScroll.contentSize = CGSize(width: relatedW + 40, height: 196)
        } else {
            relatedTitle.frame = .zero
            relatedScroll.frame = .zero
        }

        y += max(view.safeAreaInsets.bottom, 16) + 120   // 让出 TabBar + miniPlayer
        content.frame = CGRect(x: 0, y: 0, width: w, height: y)
        scroll.contentSize = CGSize(width: w, height: y)
    }

    // MARK: 时间文案

    static func updateText(_ tracks: [[String: Any]]) -> String {
        var newest: TimeInterval = 0
        for t in tracks {
            for k in ["addtime", "add_time", "date", "pubtime"] {
                if let v = t[k] as? Double { newest = max(newest, v > 4_000_000_000 ? v/1000 : v) }
                if let v = t[k] as? Int { let d = Double(v); newest = max(newest, d > 4_000_000_000 ? d/1000 : d) }
                if let v = (t[k] as? String).flatMap({ Double($0) }) { newest = max(newest, v > 4_000_000_000 ? v/1000 : v) }
            }
        }
        guard newest > 0 else { return "" }
        let days = max(0, Int(Date().timeIntervalSince1970 - newest) / 86400)
        if days < 7 { return days <= 0 ? "今天更新" : "\(days) 天前更新" }
        if days < 30 { return "\(days / 7) 周前更新" }
        if days < 365 { return "\(days / 30) 个月前更新" }
        return "\(days / 365) 年前更新"
    }
}


/// 搜索流程临时诊断日志（写进 App Documents/v1search.log，方便真手指路径排查；排查完可删）
enum V1SearchLog {
    static let url: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("v1search.log")
    private static let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()
    static func write(_ s: String) {
        let line = "\(fmt.string(from: Date())) \(s)\n"
        if let d = line.data(using: .utf8) {
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(d); try? h.close() }
            else { try? d.write(to: url) }
        }
    }
}

// MARK: - 详情页搜索框（自绘：普通底 ↔ 玻璃材质；上移时用）

final class V1DetailSearchField: UIView, UITextFieldDelegate, UISearchBarDelegate {
    private let plain = UIView()
    private let icon = UIImageView()
    private let plainField = UITextField()
    private let searchBar = UISearchBar()
    private var glassMode = false
    private var contentVisible = true
    var onBegin: (() -> Void)?
    var onChange: ((String) -> Void)?

    /// 当前有效的输入框：展开时是普通框，点开后换成官方搜索栏的输入框
    var textField: UITextField { glassMode ? searchBar.searchTextField : plainField }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        // —— 展开时“原本的”搜索框：普通半透明胶囊 + 放大镜 + 输入框 ——
        plain.backgroundColor = UIColor.label.withAlphaComponent(0.10)
        plain.isUserInteractionEnabled = false
        addSubview(plain)
        icon.image = UIImage(systemName: "magnifyingglass",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .medium))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .center
        icon.isUserInteractionEnabled = false
        addSubview(icon)
        plainField.font = .systemFont(ofSize: 16)
        plainField.textColor = .label
        plainField.tintColor = .label
        plainField.attributedPlaceholder = NSAttributedString(string: "搜索歌曲",
            attributes: [.foregroundColor: UIColor.label.withAlphaComponent(0.55)])
        plainField.returnKeyType = .search
        plainField.clearButtonMode = .whileEditing
        plainField.autocorrectionType = .no
        plainField.autocapitalizationType = .none
        plainField.delegate = self
        plainField.addTarget(self, action: #selector(editingChanged), for: .editingChanged)
        // 展开态被点一下：不要让它自己弹键盘（不然先弹再收、再给系统搜索栏，键盘闪两次还很慢）；
        // 只把它当“被点的区域”，交给 VC 把搜索切给系统。
        plainField.isUserInteractionEnabled = false
        addSubview(plainField)
        let tap = UITapGestureRecognizer(target: self, action: #selector(plainTapped))
        addGestureRecognizer(tap)
        // —— 点下去后叠上来的“官方玻璃”：系统 UISearchBar 自己的材质/字体/放大镜 ——
        searchBar.searchBarStyle = .minimal
        searchBar.backgroundImage = UIImage()
        searchBar.placeholder = "搜索歌曲"
        searchBar.delegate = self
        searchBar.showsCancelButton = false
        searchBar.tintColor = .label
        searchBar.alpha = 0
        searchBar.isHidden = true
        addSubview(searchBar)
    }
    required init?(coder: NSCoder) { fatalError() }

    func setText(_ text: String) {
        plainField.text = text
        searchBar.text = text
    }

    var plainAlphaForProbe: CGFloat { plain.alpha }

    /// 点下去：普通半透明框 → 官方玻璃（交叉淡入）；取消：玻璃 → 普通框。
    /// 先切响应者再淡入，键盘不会断。
    func setGlass(_ on: Bool, animated: Bool) {
        guard on != glassMode else { return }
        glassMode = on
        if on {
            searchBar.text = plainField.text
            if plainField.isFirstResponder { plainField.resignFirstResponder() }
        } else {
            plainField.text = searchBar.text
            if searchBar.searchTextField.isFirstResponder { searchBar.searchTextField.resignFirstResponder() }
        }
        let apply = {
            self.searchBar.isHidden = !on
            self.searchBar.alpha = on ? 1 : 0
            self.plain.alpha = on ? 0 : 1
            self.icon.alpha = (on || !self.contentVisible) ? 0 : 1
            self.plainField.alpha = (on || !self.contentVisible) ? 0 : 1
        }
        if animated { UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) { apply() } }
        else { apply() }
        if on {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.glassMode else { return }
                self.searchBar.searchTextField.becomeFirstResponder()
            }
        }
    }

    /// 下拉过程中隐藏内容，完全展开/激活后再显示
    func setContentVisible(_ on: Bool, animated: Bool) {
        guard on != contentVisible else { return }
        contentVisible = on
        let apply = {
            if self.glassMode {
                self.searchBar.alpha = on ? 1 : 0
                self.searchBar.searchTextField.isUserInteractionEnabled = on
            } else {
                // 半透明胶囊底永远在：下拉展开就是靠它纵向长高；这里只藏放大镜/文字
                self.plain.alpha = 1
                self.icon.alpha = on ? 1 : 0
                self.plainField.alpha = on ? 1 : 0
            }
        }
        if animated { UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) { apply() } }
        else { apply() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
        plain.frame = bounds
        let h = bounds.height
        icon.frame = CGRect(x: 14, y: (h - 18) / 2, width: 18, height: 18)
        plainField.frame = CGRect(x: 38, y: 0, width: max(1, bounds.width - 38 - 30), height: h)
        searchBar.frame = bounds
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
        onBegin?()
    }
    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        return true
    }
    @objc private func editingChanged() {
        onChange?(plainField.text ?? "")
    }

    @objc private func plainTapped() {
        V1SearchLog.write("field.plainTapped glassMode=\(glassMode) interaction=\(isUserInteractionEnabled)")
        guard !glassMode else { return }
        onBegin?()
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        onChange?(searchText)
    }
    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
    }
}

// MARK: - 滚动：封面随列表上滑 / 顶部下拉展开搜索抽屉

extension V1PlaylistDetailController: UIScrollViewDelegate {
    /// 纯主色底时背景没有可位移的图层；封面本身在内容层里，跟着列表自然滚动
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === scroll else { return }
        // zoom 交互式收起进行中：不处理抽屉开合（转场期间 scroll 的 offset 可能瞬时 >12，
        // 会把抽屉关掉 → 页面跳回“没有搜索框”的布局，就是下拉悬停时的瞬移）
        if navigationController?.transitionCoordinator?.isInteractive == true { return }
        if v1NoSearchFieldTest { return }
        if !searchDrawerOpen, !searchFieldActive {
            // 顶部下拉：按拉出距离让搜索框纵向长高（跟手），文字不显示
            applySearchPull(max(0, -scrollView.contentOffset.y))
        } else if !isSearchEditing {
            // 已展开：上滑跟手折叠——手指的位移全部用来折叠搜索框（高度 44→0 + 页面让位 56→0），
            // 不滚动列表（offset 立刻归零），否则“滚 28 + 布局缩 56”叠在一起，页面像被冲上去
            if adjustingFoldOffset { return }
            let y = scrollView.contentOffset.y
            // 只处理“上滑”（y>0）；松手后 scroll 回弹的负 offset 不碰——否则会把回弹 offset 瞬间归零，展开完成时跳一下
            if y > 0.01 {
                let foldDistance = searchPullThreshold * 0.5   // 28pt
                let target = min(1, max(0, searchFold + y / foldDistance))
                applySearchFold(target)
                adjustingFoldOffset = true
                scrollView.setContentOffset(.zero, animated: false)
                adjustingFoldOffset = false
            }
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard scrollView === scroll else { return }
        finalizeSearchPull()
        finalizeSearchFold()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard scrollView === scroll else { return }
        finalizeSearchPull()
        finalizeSearchFold()
    }
}

// MARK: - 圆形玻璃按钮（UIGlassEffect，系统材质，不自绘）

final class V1RoundGlassButton: UIButton {
    private let glass = UIVisualEffectView(effect: nil)

    init(symbol: String) {
        super.init(frame: .zero)
        if #available(iOS 26.0, *) {
            glass.effect = UIGlassEffect(style: .regular)
        } else {
            glass.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        }
        glass.isUserInteractionEnabled = false
        glass.frame = bounds
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glass.clipsToBounds = true
        addSubview(glass)
        sendSubviewToBack(glass)
        setImage(UIImage(systemName: symbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)), for: .normal)
        tintColor = .white
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        glass.layer.cornerRadius = bounds.height / 2
        glass.layer.cornerCurve = .continuous
        // 去掉玻璃后用的是自身 backgroundColor，圆角得画在按钮自己身上
        layer.cornerRadius = bounds.height / 2
        layer.cornerCurve = .continuous
        clipsToBounds = true
    }

    /// 浅色页面上玻璃会糊住图标：去掉玻璃，换成纯色圆底 + 直接染色的图标
    func makePlain(symbol: String, tint: UIColor, fill: UIColor) {
        glass.effect = nil
        glass.isHidden = true
        glass.removeFromSuperview()
        backgroundColor = fill
        let img = UIImage(systemName: symbol,
                          withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))?
            .withTintColor(tint, renderingMode: .alwaysOriginal)
        setImage(img, for: .normal)
    }
}

// MARK: - 活动页（临时活动：直接新页面，不是歌单页）

final class V1CampaignController: UIViewController {
    private let item: ShelfItem
    private let scroll = UIScrollView()

    init(item: ShelfItem) { self.item = item; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }


    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .black
        // 不在导航栈里（形变弹层），单独装 R1 左缘右滑：整页 dismiss
        V1Nav.installEdgeBack(on: self) { [weak self] in self?.dismiss(animated: true) }
        scroll.frame = view.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(scroll)

        let hero = UIImageView()
        hero.contentMode = .scaleAspectFill
        hero.clipsToBounds = true
        hero.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: view.bounds.width / 1.56)
        if !item.artwork.isEmpty { V1ImageCache.shared.load(item.artwork, into: hero) }
        scroll.addSubview(hero)

        let shade = UIView(frame: hero.frame)
        shade.backgroundColor = UIColor.black.withAlphaComponent(0.30)
        scroll.addSubview(shade)

        let title = UILabel()
        title.text = item.title
        title.font = .systemFont(ofSize: 28, weight: .heavy)
        title.textColor = .white
        title.numberOfLines = 3
        title.frame = CGRect(x: ShelfToken.side, y: hero.frame.height - 100,
                             width: view.bounds.width - ShelfToken.side * 2, height: 84)
        scroll.addSubview(title)

        let desc = UILabel()
        let raw = item.raw
        let descText = (raw["desc"] as? String) ?? (raw["subtitle"] as? String) ?? item.subtitle
        desc.text = descText.isEmpty ? "限时活动" : descText
        desc.numberOfLines = 0
        desc.font = .systemFont(ofSize: 15)
        desc.textColor = UIColor.white.withAlphaComponent(0.75)
        desc.frame = CGRect(x: ShelfToken.side, y: hero.frame.height + 16,
                            width: view.bounds.width - ShelfToken.side * 2, height: 60)
        scroll.addSubview(desc)
        // 远程活动页：只显示文字 + 一个打开链接按钮（不再拿标题去关键词搜歌单）
        if let link = (raw["link"] as? String) ?? (raw["url"] as? String), let u = URL(string: link), !link.isEmpty {
            let btn = UIButton(type: .system)
            btn.setTitle("查看活动", for: .normal)
            btn.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
            btn.setTitleColor(.black, for: .normal)
            btn.backgroundColor = .white
            btn.layer.cornerRadius = 22
            btn.frame = CGRect(x: ShelfToken.side, y: hero.frame.height + 90,
                               width: view.bounds.width - ShelfToken.side * 2, height: 44)
            btn.addAction(UIAction { _ in UIApplication.shared.open(u) }, for: .touchUpInside)
            scroll.addSubview(btn)
            scroll.contentSize = CGSize(width: view.bounds.width, height: hero.frame.height + 180)
        } else {
            scroll.contentSize = CGSize(width: view.bounds.width, height: hero.frame.height + 100)
        }

        let back = UIButton(type: .system)
        back.setImage(UIImage(systemName: "chevron.left",
                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)),
                      for: .normal)
        back.tintColor = .white
        back.frame = CGRect(x: 16, y: 56, width: 40, height: 40)
        back.addTarget(self, action: #selector(tapBack), for: .touchUpInside)
        view.addSubview(back)
    }

    @objc private func tapBack() { dismiss(animated: true) }
}

// MARK: - 主页里的展开入口实现

extension V1ShelfProtoController {
    fileprivate func playRadio(_ item: ShelfItem) {
        // 电台卡的名字：优先 id（"周杰伦 与类似艺人" 的 id 是歌手名）——subtitle 是"广播电台"不能当关键词
        let kw = (item.raw["keyword"] as? String) ?? (item.id.isEmpty ? (item.subtitle.isEmpty ? item.title : item.subtitle) : item.id)
        let isArtistRadio = !item.extraAvatars.isEmpty || item.title.contains("与类似艺人")
        Task { @MainActor in
            func artistID(_ name: String) async -> String? {
                let rows = await KugouService.shared.searchArtists(keyword: name)
                let a = rows.first(where: { (($0["name"] as? String) ?? "") == name }) ?? rows.first
                return a?["id"] as? String
            }
            // 先只拿种子（主艺人）的歌 → 立刻起播；其余相似艺人后台再追加，不卡起播
            var seed: [[String: Any]] = []
            if isArtistRadio, let aid = await artistID(kw), !aid.isEmpty {
                seed = (await KugouService.shared.singerSongs(id: aid, page: 1, limit: 30)).map(V1SongNorm.norm)
            }
            if seed.isEmpty {
                seed = (await KugouService.shared.search(keyword: kw, page: 1, limit: 20)).map(V1SongNorm.norm)
            }
            guard !seed.isEmpty else { V1Toast.show("电台暂时没有可用曲目"); return }
            var firstQueue = V1AudioFeatureStore.shared.sortByTaste(seed)
            V1PendingSong.shared.song = firstQueue.first
            V1PendingSong.shared.queue = firstQueue
            V1Nav.rootTab(from: self)?.playPendingInBackground()
            if let f = firstQueue.first { V1RecStore.shared.record(.play, song: f) }
            V1RecentOpen.shared.record(id: item.id, title: item.title, subtitle: item.subtitle,
                                       artwork: item.artwork, tintHex: V1RecentOpen.hex(item.tint ?? .systemPurple), kind: "radio")
            // 后台扩广：相似艺人 + 二跳 → 追加到播放队列
            Task { @MainActor in
                var seen = Set(firstQueue.map { V1RecNorm.key($0) })
                var extra: [[String: Any]] = []
                let related = await V1ArtistGraph.shared.related(to: kw, limit: 8)
                var seenA = Set<String>([kw])
                func addArtist(_ name: String, limit: Int) async {
                    guard !seenA.contains(name) else { return }
                    seenA.insert(name)
                    guard let id = await artistID(name), !id.isEmpty else { return }
                    let rows = await KugouService.shared.singerSongs(id: id, page: 1, limit: limit)
                    for r in rows {
                        let n = V1SongNorm.norm(r)
                        let k = V1RecNorm.key(n)
                        if seen.insert(k).inserted { extra.append(n) }
                    }
                }
                for r in related { await addArtist(r, limit: 20) }
                for r in related.prefix(3) {
                    let hop2 = await V1ArtistGraph.shared.related(to: r, limit: 3)
                    for r2 in hop2 { await addArtist(r2, limit: 8) }
                }
                let ordered = V1AudioFeatureStore.shared.sortByTaste(extra)
                if !ordered.isEmpty { V1Nav.rootTab(from: self)?.appendPlaybackQueue(ordered) }
            }
        }
    }

    fileprivate func presentPlaylistPage(_ item: ShelfItem, origin: CGRect, from card: UIControl? = nil,
                                         snapshot: UIView? = nil) {
        // 打开任何页面前先收起播放页；玻璃始终压在内容之上
        V1Nav.rootTab(from: self)?.ensurePlayerCollapsedForNavigation()
        V1RecentOpen.shared.record(id: item.id, title: item.title, subtitle: item.subtitle,
                                   artwork: item.artwork, tintHex: V1RecentOpen.hex(item.tint ?? UIColor(white: 0.25, alpha: 1)), kind: "playlist")
        let vc = V1PlaylistDetailController(item: item)
        vc.sourceCard = card
        // 主页大卡（AM 式：取主色的底 + 内嵌方封面 + 文字）→ 详情页用方形封面页：
        // 背景=封面主色（页面 theme），方封面居中、标题/按钮/曲目在下。
        // 系统 zoom 收起时方封面缩回卡片的方封面，卡片的主色底和文字在原位露出来——AM 的「封面下先浮现出底、变成大卡」。
        // 网格/卡片入口：把卡片封面的矩形交给详情页，右划收起才有落点（和列表行走同一条路）
        let cardCover = Self.coverRect(in: card)
        vc.pullCollapseRect = cardCover == .zero ? origin : cardCover
        // 主页大卡（AM 式卡片：主色底 + 方封面 + 文字）：来源用**整张卡**（照 FrontAM HomeHeroCard 的
        // HostedLibraryCardArtwork 包整块卡面）——收起时系统 zoom 把带底和文字的卡片快照从详情封面下「浮」出来，
        // 只给封面的话就只会缩一张封面，底和文字不会跟着出现（长条/没有底）。
        let srcView: UIView? = (card is ShelfHeroCard) ? card : V1MorphCoverRect.largestImageView(in: card)
        // 直接 push 进当前 tab 的导航栈（不再做起全屏弹层）：
        // 底栏 + 迷你条是 V1RootController 里盖在导航内容上面的，push 进来的页面在它们下面，
        // 不会被页面盖住（「我喜欢/资料库详情」那条路一直是这么走的）。
        if let nav = navigationController {
            if let srcView {
                V1NativeZoom.push(vc, on: nav, source: { [weak srcView] in srcView })
            } else {
                nav.pushViewController(vc, animated: true)
            }
            nav.setNavigationBarHidden(false, animated: false)
            (tabBarController as? V1RootController)?.bringGlassChromeToFront()
            return
        }
        let host = UIViewController()
        host.view.backgroundColor = .clear
        let nav = V1TransparentNav(rootViewController: host)
        nav.pushViewController(vc, animated: false)
        if #available(iOS 18.0, *), let srcView {
            V1NativeZoom.attachModal(nav: nav, destination: vc, source: { [weak srcView] in srcView })
            nav.modalPresentationStyle = .fullScreen
        } else {
            let snap = snapshot ?? card?.snapshotView(afterScreenUpdates: false)
            let zoom = V1CardZoomDelegate(presentingFrame: origin, corner: ShelfToken.radiusLarge, snapshot: snap)
            nav.transitioningDelegate = zoom
            nav.modalPresentationStyle = .custom
            objc_setAssociatedObject(nav, "zoom", zoom, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        present(nav, animated: true)
    }

    /// 卡片里最大的那张 UIImageView 就是封面（各卡片类都用自己的私有 art，这里按尺寸取最大的）
    private static func coverRect(in card: UIControl?) -> CGRect {
        guard let card else { return .zero }
        var best: CGRect = .zero
        func walk(_ v: UIView) {
            if let iv = v as? UIImageView, !iv.isHidden, iv.alpha > 0.01,
               let img = iv.image, img.size.width > 1 {
                let r = iv.convert(iv.bounds, to: nil)
                if r.width * r.height > best.width * best.height { best = r }
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(card)
        return best
    }

    fileprivate func presentCampaign(_ item: ShelfItem, origin: CGRect) {
        V1Nav.rootTab(from: self)?.ensurePlayerCollapsedForNavigation()
        let vc = V1CampaignController(item: item)
        let zoom = V1CardZoomDelegate(presentingFrame: origin, corner: ShelfToken.radiusLarge)
        vc.transitioningDelegate = zoom
        vc.modalPresentationStyle = .custom
        objc_setAssociatedObject(vc, "zoom", zoom, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        present(vc, animated: true)
    }
}

// MARK: - Qobuz 登录（弹出式，Apple 登录风格，2026-12-04）

final class V1QobuzLoginSheet: UIViewController {
    var onLoggedIn: (() -> Void)?

    private let icon = UIImageView()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let box = UIView()
    private let appBox = UIView()
    private let appIdField = UITextField()
    private let appSecretField = UITextField()
    private let proxyField = UITextField()
    private let appSep = UIView()
    private let appSep2 = UIView()
    private let testBtn = UIButton(type: .system)
    private let modeSeg = UISegmentedControl(items: ["账号密码", "Token"])
    private let emailField = UITextField()
    private let passField = UITextField()
    private let tokenField = UITextField()
    private let regionField = UITextField()
    private let tokenSep = UIView()
    private let sep = UIView()
    private let errLabel = UILabel()
    private let loginButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .systemBackground
        title = "登录 Qobuz"

        // 自绘头部：标题居中 + 取消靠右，互不重叠
        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)
        let headTitle = UILabel()
        headTitle.text = "登录 Qobuz"
        headTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        headTitle.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(headTitle)
        let cancelBtn = UIButton(type: .system)
        cancelBtn.setTitle("取消", for: .normal)
        cancelBtn.titleLabel?.font = .systemFont(ofSize: 17)
        cancelBtn.addTarget(self, action: #selector(tapCancel), for: .touchUpInside)
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(cancelBtn)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 44),
            headTitle.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            headTitle.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            cancelBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -20),
            cancelBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
        ])

        // Apple 登录风格：图标 + 标题 + 说明
        icon.image = UIImage(systemName: "music.note",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 34, weight: .semibold))
        icon.tintColor = .label
        icon.contentMode = .center
        icon.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(icon)

        titleLabel.text = "使用 Qobuz 账号登录"
        titleLabel.font = .systemFont(ofSize: 22, weight: .semibold)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2
        subLabel.text = "登录后可串流高解析音频，账号只保存在本机"
        subLabel.font = .systemFont(ofSize: 13)
        subLabel.textColor = .secondaryLabel
        subLabel.textAlignment = .center
        subLabel.numberOfLines = 2
        subLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)
        view.addSubview(subLabel)

        // 分组输入框（Apple ID 那种圆角灰底 + 分隔线）
        box.backgroundColor = .secondarySystemGroupedBackground
        box.layer.cornerRadius = 12
        box.layer.cornerCurve = .continuous
        box.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(box)

        modeSeg.selectedSegmentIndex = 0
        modeSeg.translatesAutoresizingMaskIntoConstraints = false
        modeSeg.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        view.addSubview(modeSeg)

        configure(emailField, placeholder: "Qobuz 邮箱", secure: false, keyboard: .emailAddress)
        configure(passField, placeholder: "密码", secure: true, keyboard: .default)
        configure(tokenField, placeholder: "粘贴 Qobuz user_auth_token（可多行：地区/Token）", secure: false, keyboard: .asciiCapable)
        configure(regionField, placeholder: "地区（可选，如 CA / GB / JP / NZ）", secure: false, keyboard: .asciiCapable)
        // token 里有 - _ 等字符：关掉智能标点/自动更正，避免把字符改掉
        for tf in [tokenField, regionField] {
            tf.textContentType = .none
            tf.smartDashesType = .no
            tf.smartQuotesType = .no
            tf.spellCheckingType = .no
            tf.autocorrectionType = .no
        }
        tokenField.isHidden = true
        regionField.isHidden = true
        // 可选：用户自己的 app_id / app_secret（默认内置，会变，所以让用户能改）
        configure(appIdField, placeholder: "app_id（可选，默认内置）", secure: false, keyboard: .numbersAndPunctuation)
        configure(appSecretField, placeholder: "app_secret（可选，默认内置）", secure: false, keyboard: .asciiCapable)
        configure(proxyField, placeholder: "代理 host:port（可选；留空=自动 / 填 direct=直连）", secure: false, keyboard: .asciiCapable)
        for tf in [appIdField, appSecretField, proxyField] {
            tf.textContentType = .none
            tf.smartDashesType = .no
            tf.smartQuotesType = .no
            tf.spellCheckingType = .no
            tf.autocorrectionType = .no
        }
        appBox.backgroundColor = .secondarySystemGroupedBackground
        appBox.layer.cornerRadius = 12
        appBox.layer.cornerCurve = .continuous
        appBox.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(appBox)
        appSep.backgroundColor = .separator
        appSep.translatesAutoresizingMaskIntoConstraints = false
        appIdField.translatesAutoresizingMaskIntoConstraints = false
        appSecretField.translatesAutoresizingMaskIntoConstraints = false
        appBox.addSubview(appIdField)
        appBox.addSubview(appSep)
        appBox.addSubview(appSecretField)
        appSep2.backgroundColor = .separator
        appSep2.translatesAutoresizingMaskIntoConstraints = false
        appBox.addSubview(appSep2)
        appBox.addSubview(proxyField)
        proxyField.translatesAutoresizingMaskIntoConstraints = false
        tokenSep.backgroundColor = .separator
        tokenSep.translatesAutoresizingMaskIntoConstraints = false
        sep.backgroundColor = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        emailField.translatesAutoresizingMaskIntoConstraints = false
        passField.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(emailField)
        box.addSubview(passField)
        box.addSubview(tokenField)
        box.addSubview(regionField)
        box.addSubview(sep)
        box.addSubview(tokenSep)
        tokenField.translatesAutoresizingMaskIntoConstraints = false
        regionField.translatesAutoresizingMaskIntoConstraints = false

        errLabel.font = .systemFont(ofSize: 13)
        errLabel.textColor = .systemRed
        errLabel.numberOfLines = 2
        errLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errLabel)

        loginButton.setTitle("登录", for: .normal)
        loginButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        loginButton.setTitleColor(.systemBackground, for: .normal)
        loginButton.backgroundColor = .label
        loginButton.layer.cornerRadius = 12
        loginButton.layer.cornerCurve = .continuous
        loginButton.translatesAutoresizingMaskIntoConstraints = false
        loginButton.addTarget(self, action: #selector(tapLogin), for: .touchUpInside)
        view.addSubview(loginButton)

        spinner.color = .secondaryLabel
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        testBtn.setTitle("测试代理 / 网络", for: .normal)
        testBtn.titleLabel?.font = .systemFont(ofSize: 14)
        testBtn.setTitleColor(.secondaryLabel, for: .normal)
        testBtn.translatesAutoresizingMaskIntoConstraints = false
        testBtn.addTarget(self, action: #selector(tapTestProxy), for: .touchUpInside)
        view.addSubview(testBtn)

        let pad = view.layoutMarginsGuide
        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 20),
            icon.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            icon.heightAnchor.constraint(equalToConstant: 44),
            titleLabel.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: pad.leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: pad.trailingAnchor),
            subLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            subLabel.leadingAnchor.constraint(equalTo: pad.leadingAnchor, constant: 12),
            subLabel.trailingAnchor.constraint(equalTo: pad.trailingAnchor, constant: -12),

            modeSeg.topAnchor.constraint(equalTo: subLabel.bottomAnchor, constant: 18),
            modeSeg.leadingAnchor.constraint(equalTo: pad.leadingAnchor),
            modeSeg.trailingAnchor.constraint(equalTo: pad.trailingAnchor),
            modeSeg.heightAnchor.constraint(equalToConstant: 34),
            box.topAnchor.constraint(equalTo: modeSeg.bottomAnchor, constant: 14),
            box.leadingAnchor.constraint(equalTo: pad.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: pad.trailingAnchor),
            box.heightAnchor.constraint(equalToConstant: 108),

            emailField.topAnchor.constraint(equalTo: box.topAnchor),
            emailField.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            emailField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            emailField.heightAnchor.constraint(equalToConstant: 53),
            sep.topAnchor.constraint(equalTo: emailField.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            sep.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            sep.heightAnchor.constraint(equalToConstant: 0.5),
            passField.topAnchor.constraint(equalTo: sep.bottomAnchor),
            passField.leadingAnchor.constraint(equalTo: emailField.leadingAnchor),
            passField.trailingAnchor.constraint(equalTo: emailField.trailingAnchor),
            passField.heightAnchor.constraint(equalToConstant: 53),
            tokenField.topAnchor.constraint(equalTo: box.topAnchor),
            tokenField.leadingAnchor.constraint(equalTo: emailField.leadingAnchor),
            tokenField.trailingAnchor.constraint(equalTo: emailField.trailingAnchor),
            tokenField.heightAnchor.constraint(equalToConstant: 53),
            tokenSep.topAnchor.constraint(equalTo: tokenField.bottomAnchor),
            tokenSep.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            tokenSep.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            tokenSep.heightAnchor.constraint(equalToConstant: 0.5),
            regionField.topAnchor.constraint(equalTo: tokenSep.bottomAnchor),
            regionField.leadingAnchor.constraint(equalTo: emailField.leadingAnchor),
            regionField.trailingAnchor.constraint(equalTo: emailField.trailingAnchor),
            regionField.heightAnchor.constraint(equalToConstant: 53),

            appBox.topAnchor.constraint(equalTo: box.bottomAnchor, constant: 12),
            appBox.leadingAnchor.constraint(equalTo: pad.leadingAnchor),
            appBox.trailingAnchor.constraint(equalTo: pad.trailingAnchor),
            appBox.heightAnchor.constraint(equalToConstant: 159),
            appIdField.topAnchor.constraint(equalTo: appBox.topAnchor),
            appIdField.leadingAnchor.constraint(equalTo: appBox.leadingAnchor, constant: 16),
            appIdField.trailingAnchor.constraint(equalTo: appBox.trailingAnchor, constant: -16),
            appIdField.heightAnchor.constraint(equalToConstant: 53),
            appSep.topAnchor.constraint(equalTo: appIdField.bottomAnchor),
            appSep.leadingAnchor.constraint(equalTo: appBox.leadingAnchor, constant: 16),
            appSep.trailingAnchor.constraint(equalTo: appBox.trailingAnchor),
            appSep.heightAnchor.constraint(equalToConstant: 0.5),
            appSecretField.topAnchor.constraint(equalTo: appSep.bottomAnchor),
            appSecretField.leadingAnchor.constraint(equalTo: appIdField.leadingAnchor),
            appSecretField.trailingAnchor.constraint(equalTo: appIdField.trailingAnchor),
            appSecretField.heightAnchor.constraint(equalToConstant: 53),
            appSep2.topAnchor.constraint(equalTo: appSecretField.bottomAnchor),
            appSep2.leadingAnchor.constraint(equalTo: appBox.leadingAnchor, constant: 16),
            appSep2.trailingAnchor.constraint(equalTo: appBox.trailingAnchor),
            appSep2.heightAnchor.constraint(equalToConstant: 0.5),
            proxyField.topAnchor.constraint(equalTo: appSep2.bottomAnchor),
            proxyField.leadingAnchor.constraint(equalTo: appIdField.leadingAnchor),
            proxyField.trailingAnchor.constraint(equalTo: appIdField.trailingAnchor),
            proxyField.heightAnchor.constraint(equalToConstant: 53),
            errLabel.topAnchor.constraint(equalTo: appBox.bottomAnchor, constant: 10),
            errLabel.leadingAnchor.constraint(equalTo: pad.leadingAnchor),
            errLabel.trailingAnchor.constraint(equalTo: pad.trailingAnchor),

            loginButton.topAnchor.constraint(equalTo: errLabel.bottomAnchor, constant: 14),
            loginButton.leadingAnchor.constraint(equalTo: pad.leadingAnchor),
            loginButton.trailingAnchor.constraint(equalTo: pad.trailingAnchor),
            loginButton.heightAnchor.constraint(equalToConstant: 50),

            spinner.centerYAnchor.constraint(equalTo: loginButton.centerYAnchor),
            spinner.trailingAnchor.constraint(equalTo: loginButton.trailingAnchor, constant: -18),

            testBtn.topAnchor.constraint(equalTo: loginButton.bottomAnchor, constant: 8),
            testBtn.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            testBtn.heightAnchor.constraint(equalToConstant: 30),
        ])

        // 点空白收起键盘（不拦截按钮/输入框的点击）
        let bgTap = UITapGestureRecognizer(target: self, action: #selector(tapBackground))
        bgTap.cancelsTouchesInView = false
        view.addGestureRecognizer(bgTap)

        // 已保存过邮箱就预填
        let saved = (QobuzService.shared.status()["email"] as? String) ?? ""
        if !saved.isEmpty { emailField.text = saved }
        if let curApp = QobuzService.shared.status()["appId"] as? String, !curApp.isEmpty {
            appIdField.text = curApp
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if (emailField.text ?? "").isEmpty { emailField.becomeFirstResponder() }
    }

    private lazy var keyboardDoneBar: UIToolbar = {
        let tb = UIToolbar(frame: CGRect(x: 0, y: 0, width: 0, height: 44))
        let done = UIBarButtonItem(title: "完成", style: .done, target: self, action: #selector(dismissKeyboard))
        tb.items = [UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil), done]
        return tb
    }()

    @objc private func dismissKeyboard() { view.endEditing(true) }

    @objc private func tapBackground() { view.endEditing(true) }

    private func configure(_ tf: UITextField, placeholder: String, secure: Bool, keyboard: UIKeyboardType) {
        tf.placeholder = placeholder
        tf.font = .systemFont(ofSize: 17)
        tf.textColor = .label
        tf.keyboardType = keyboard
        tf.isSecureTextEntry = secure
        tf.autocapitalizationType = .none
        tf.autocorrectionType = .no
        tf.textContentType = secure ? .password : .username
        tf.returnKeyType = secure ? .go : .next
        tf.delegate = self
        tf.inputAccessoryView = keyboardDoneBar
    }

    @objc private func modeChanged() {
        let tokenMode = modeSeg.selectedSegmentIndex == 1
        emailField.isHidden = tokenMode
        passField.isHidden = tokenMode
        sep.isHidden = tokenMode
        tokenField.isHidden = !tokenMode
        regionField.isHidden = !tokenMode
        tokenSep.isHidden = !tokenMode
        loginButton.setTitle(tokenMode ? "用 Token 登录" : "登录", for: .normal)
        errLabel.text = ""
    }

    @objc private func tapCancel() { dismiss(animated: true) }

    @objc private func tapTestProxy() {
        let raw = (proxyField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            _ = QobuzService.shared.setProxy(mode: "auto", host: "", port: 0)
        } else if raw.lowercased() == "direct" || raw == "直连" {
            _ = QobuzService.shared.setProxy(mode: "direct", host: "", port: 0)
        } else {
            let parts = raw.split(separator: ":")
            let host = String(parts.first ?? "")
            let port = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
            if host.isEmpty || port <= 0 || port > 65535 {
                errLabel.text = "代理格式应为 host:port（如 192.168.1.10:7890）"
                return
            }
            _ = QobuzService.shared.setProxy(mode: "manual", host: host, port: port)
        }
        errLabel.text = "正在测试代理…"
        testBtn.isEnabled = false
        Task { @MainActor in
            let results = await QobuzService.shared.testProxy()
            testBtn.isEnabled = true
            let lines: [String] = results.map { r in
                let ok = (r["ok"] as? Bool) ?? false
                let label = (r["label"] as? String) ?? "?"
                let ms = (r["ms"] as? Int) ?? 0
                if ok { return "✅ \(label)（\(ms)ms）" }
                let code = (r["code"] as? Int) ?? 0
                let err = (r["error"] as? String) ?? ""
                return "❌ \(label) \(code > 0 ? "HTTP \(code)" : err)"
            }
            self.errLabel.text = lines.joined(separator: "\n")
        }
    }

    @objc private func tapLogin() {
        let proxyRaw = (proxyField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !proxyRaw.isEmpty {
            if proxyRaw.lowercased() == "direct" || proxyRaw == "直连" {
                _ = QobuzService.shared.setProxy(mode: "direct", host: "", port: 0)
            } else {
                let parts = proxyRaw.split(separator: ":")
                let host = String(parts.first ?? "")
                let port = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
                if !host.isEmpty, port > 0, port <= 65535 {
                    _ = QobuzService.shared.setProxy(mode: "manual", host: host, port: port)
                }
            }
        }
        let ownAppId = (appIdField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ownSecret = (appSecretField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !ownAppId.isEmpty || !ownSecret.isEmpty {
            _ = QobuzService.shared.setAppCredentials(appId: ownAppId, appSecret: ownSecret)
        }
        if modeSeg.selectedSegmentIndex == 1 {
            let raw = (tokenField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { errLabel.text = "请粘贴 token"; return }
            let manualRegion = (regionField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            // 两种贴法：① 整个输入就是一条 token（可能被折行）② 多行「地区\nToken」成对出现
            let lines = raw.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let hasRegionLabel = lines.contains { l in
                l.count <= 3 && l.allSatisfy { $0.isLetter }
            }
            var pairs: [[String: String]] = []
            if hasRegionLabel {
                var pendingRegion = ""
                for l in lines {
                    if l.count <= 3, l.allSatisfy({ $0.isLetter }) {
                        pendingRegion = l.uppercased()
                    } else {
                        let tk = l.components(separatedBy: .whitespaces).joined()
                        if tk.count >= 20 {
                            pairs.append(["region": pendingRegion.isEmpty ? manualRegion : pendingRegion, "token": tk])
                        }
                        pendingRegion = ""
                    }
                }
            } else {
                let tk = raw.components(separatedBy: .whitespacesAndNewlines).joined()
                if tk.count >= 20 { pairs.append(["region": manualRegion, "token": tk]) }
            }
            guard !pairs.isEmpty else {
                errLabel.text = "Token 格式不对（应为很长的字母数字串）"
                return
            }
            // 真正调 user/get 验证（不再「保存即登录」假登录）：通过才关页面
            errLabel.text = ""
            loginButton.isEnabled = false
            spinner.startAnimating()
            Task { @MainActor in
                var verified: (pair: [String: String], info: [String: Any])?
                var lastErr = "验证失败"
                for pair in pairs {
                    let v = await QobuzService.shared.verifyToken(pair["token"] ?? "")
                    if (v["ok"] as? Bool) == true { verified = (pair, v); break }
                    lastErr = (v["error"] as? String) ?? lastErr
                }
                spinner.stopAnimating()
                loginButton.isEnabled = true
                guard let verified else {
                    errLabel.text = "Token 验证失败：\(lastErr)"
                    return
                }
                let tk = verified.pair["token"] ?? ""
                let reg = verified.pair["region"] ?? ""
                QobuzService.shared.adoptVerifiedToken(
                    token: tk, region: reg,
                    userName: (verified.info["userName"] as? String) ?? "",
                    subscription: (verified.info["subscription"] as? String) ?? "")
                let rest = pairs.filter { ($0["token"] ?? "") != tk }
                if !rest.isEmpty { _ = QobuzService.shared.setCustomTokens(rest) }
                let uname = (verified.info["userName"] as? String) ?? ""
                V1Toast.show(uname.isEmpty ? "Qobuz 登录成功" : "Qobuz 登录成功：\(uname)")
                NotificationCenter.default.post(name: .v1QobuzAuthChanged, object: nil)
                onLoggedIn?()
                dismiss(animated: true)
            }
            return
        }
        let email = (emailField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = passField.text ?? ""
        guard !email.isEmpty, !pass.isEmpty else {
            errLabel.text = "请输入邮箱和密码"
            return
        }
        errLabel.text = ""
        loginButton.isEnabled = false
        spinner.startAnimating()
        Task { @MainActor in
            let r = await QobuzService.shared.login(["email": email, "password": pass])
            spinner.stopAnimating()
            loginButton.isEnabled = true
            if (r["loggedIn"] as? Bool) == true {
                V1Toast.show("已登录 Qobuz")
                NotificationCenter.default.post(name: .v1QobuzAuthChanged, object: nil)
                onLoggedIn?()
                dismiss(animated: true)
            } else {
                errLabel.text = (r["error"] as? String) ?? "登录失败，请检查账号密码或网络（Qobuz 需要代理）"
            }
        }
    }
}

extension V1QobuzLoginSheet: UITextFieldDelegate {
    func textFieldShouldReturn(_ tf: UITextField) -> Bool {
        if tf === emailField {
            passField.becomeFirstResponder()
        } else if tf === passField || tf === tokenField || tf === regionField {
            tapLogin()
        } else {
            tf.resignFirstResponder()     // app_id / app_secret / 代理 填完收起键盘，不触发登录
        }
        return true
    }
}

#endif

extension V1ShelfProtoController: UINavigationControllerDelegate {
    func navigationController(_ navigationController: UINavigationController,
                              animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController,
                              to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        guard navMorphFrame != .zero else { return nil }
        let presenting = (operation == .push)
        return V1CoverMorphAnimator(presenting: presenting, frame: navMorphFrame, corner: 12)
    }
}

// MARK: - 共享封面形变（卡片封面 → 页面背景，同一张图连续生长）

/// AM 实测形态：封面**底下先冒出一个容器**（圆角卡片），容器扩到全屏；
/// 同时原来的封面自己«飞»到歌单页封面的位置。返回时反过来。
final class V1CardMorphAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let presenting: Bool
    private let rowRect: CGRect        // 被点那一行（窗口坐标）
    private let coverRect: CGRect      // 那一行的小封面（窗口坐标）
    private let coverImage: UIImage?
    private let corner: CGFloat = 24
    private let coverCorner: CGFloat = 8
    private let targetCorner: CGFloat = 14

    init(presenting: Bool, rowRect: CGRect, coverRect: CGRect, coverImage: UIImage?) {
        self.presenting = presenting
        self.rowRect = rowRect
        self.coverRect = coverRect
        self.coverImage = coverImage
    }

    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { 0.44 }

    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        let container = ctx.containerView
        let dur: TimeInterval = 0.44
        let curve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.22, y: 0.9),
                                            controlPoint2: CGPoint(x: 0.16, y: 1.0))

        if presenting,
           let to = ctx.view(forKey: .to),
           let toVC = ctx.viewController(forKey: .to) as? V1PlaylistDetailController {
            let final = ctx.finalFrame(for: toVC)
            to.frame = final
            container.addSubview(to)
            to.layoutIfNeeded()
            toVC.prepareForCoverMorph()          // 页面内容先藏起来，只留容器 + 飞行的封面

            // 只让封面长大：页面背景（主题色）本来就在，封面从小位置长到歌单页封面位
            // 2) 封面：从小封面位置飞到目标位置
            let fly = UIImageView(image: coverImage)
            fly.contentMode = .scaleAspectFill
            fly.clipsToBounds = true
            fly.layer.cornerRadius = coverCorner
            fly.layer.cornerCurve = .continuous
            fly.frame = coverRect
            if coverImage != nil { container.addSubview(fly) }

            let anim = UIViewPropertyAnimator(duration: dur, timingParameters: curve)
            anim.addAnimations {
                if self.coverImage != nil {
                    fly.frame = toVC.coverTargetFrame
                    fly.layer.cornerRadius = self.targetCorner
                }
            }
            anim.addCompletion { _ in
                toVC.revealPageContent(duration: 0.16)
                UIView.animate(withDuration: 0.16) { fly.alpha = 0 } completion: { _ in
                    fly.removeFromSuperview()
                    ctx.completeTransition(!ctx.transitionWasCancelled)
                }
            }
            anim.startAnimation()
        } else if let from = ctx.view(forKey: .from),
                  let fromVC = ctx.viewController(forKey: .from) as? V1PlaylistDetailController,
                  let to = ctx.view(forKey: .to) {
            let toVC = ctx.viewController(forKey: .to)
            to.frame = toVC.map { ctx.finalFrame(for: $0) } ?? container.bounds
            container.insertSubview(to, belowSubview: from)

            let fly = UIImageView(image: coverImage ?? fromVC.coverImage)
            fly.contentMode = .scaleAspectFill
            fly.clipsToBounds = true
            fly.layer.cornerRadius = targetCorner
            fly.layer.cornerCurve = .continuous
            fly.frame = fromVC.coverTargetFrame
            container.addSubview(fly)
            fromVC.prepareForCoverMorph()

            let anim = UIViewPropertyAnimator(duration: dur, timingParameters: curve)
            anim.addAnimations {
                fly.frame = self.coverRect
                fly.layer.cornerRadius = self.coverCorner
            }
            anim.addCompletion { _ in
                fly.removeFromSuperview()
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
            anim.startAnimation()
        } else {
            ctx.completeTransition(false)
        }
    }
}

/// AM 式「卡片长成整页」：整页先按小卡片尺寸/位置出现，再放大到满屏（内容一起缩放），
/// 后面垫一层压暗。返回时反向缩回卡片。
final class V1CardGrowAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let presenting: Bool
    private let origin: CGRect          // 被点那一行（窗口坐标）

    /// 封面先行：AM 实测 f49→f52 只有封面在长大（此时没有任何容器），f52 容器才淡入。
    private let coverRect: CGRect
    private let coverImage: UIImage?

    init(presenting: Bool, origin: CGRect,
         coverRect: CGRect = .zero, coverImage: UIImage? = nil) {
        self.presenting = presenting
        self.origin = origin
        self.coverRect = coverRect
        self.coverImage = coverImage
    }

    /// 展开 0.42s（已验收）；收起 0.30s —— AM 实测收起就是 ~0.30s（f34→f52, 0.550→0.850s）
    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval {
        presenting ? 0.42 : 0.30
    }

    /// 一层 CAKeyframeAnimation：keyTimes 已归一化到 [0,1]，段内线性 —— 用实测帧锚点校准中间过程，
    /// 不把终值当成全程线性参数。
    private func keyframe(_ path: String, _ values: [Any], _ times: [NSNumber], _ dur: CFTimeInterval) -> CAKeyframeAnimation {
        let a = CAKeyframeAnimation(keyPath: path)
        a.values = values
        a.keyTimes = times
        a.duration = dur
        a.calculationMode = .linear
        a.fillMode = .forwards
        a.isRemovedOnCompletion = false
        return a
    }

    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        let container = ctx.containerView
        let dur: TimeInterval = presenting ? 0.42 : 0.30
        let curve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.22, y: 0.9),
                                            controlPoint2: CGPoint(x: 0.16, y: 1.0))

        if presenting {
            guard let to = ctx.view(forKey: .to),
                  let from = ctx.view(forKey: .from),
                  let toVC = ctx.viewController(forKey: .to) else {
                ctx.completeTransition(false); return
            }
            let final = ctx.finalFrame(for: toVC)
            if let detail = toVC as? V1PlaylistDetailController, detail.pullCollapseRect == .zero {
                detail.pullCollapseRect = coverRect      // 手势收起的落点（与收起动画同一个 rect）
            }

            // ── 实测锚点表（AM 录屏 am-ref.mp4，md5 0e344914…）
            // keyTimes 以「转场开始 = 录屏 0.800s」折算到 0.42s，段内线性。
            // 起点 = 被点行的封面矩形：AM f49 屏幕上只有 52pt 的封面，容器到 f52 才出现（"封面先变大、容器再出来"）。
            let coverStart = (coverRect == .zero)
                ? CGRect(x: 8.3, y: 181.7, width: 271.7, height: 448.3)   // 拿不到封面时的兜底
                : coverRect
            let K: [NSNumber] = [0, 0.119, 0.179, 0.278, 0.377, 0.516, 0.556, 0.694, 0.85, 1]
            let boxRects: [CGRect] = [
                coverStart,                                                // f49 行封面（实测）
                CGRect(x: 8.0, y: 212.0, width: 240.0, height: 363.0),     // f52 容器刚出现（实测）
                CGRect(x: 8.3, y: 181.7, width: 271.7, height: 448.3),     // f53（实测）
                CGRect(x: 5.3, y: 116.0, width: 323.7, height: 599.0),     // f55（实测）
                CGRect(x: 3.0, y: 70.3,  width: 366.0, height: 730.7),     // f57（实测）
                CGRect(x: 1.3, y: 31.5,  width: 397.7, height: 813.5),     // f60（实测）
                CGRect(x: 1.0, y: 20.0,  width: 405.0, height: 840.0),     // f62（实测）
                CGRect(x: 0.7, y: 10.0,  width: 413.0, height: 868.0),     // f65（实测）
                CGRect(x: 0.0, y: 0.0,   width: 418.0, height: 887.0),     // f70（实测）
                final                                                      // 终态铺满屏幕
            ]
            // 内容缩放：起步 = 容器宽 / 292（封面刚好填满容器），到 1.0
            let contentScales: [CGFloat] = [0.178, 0.685, 0.765, 0.864, 0.930, 0.972, 0.983, 0.992, 0.998, 1.0]
            // 内容中心（屏幕坐标 pt）：由「封面实测中心 + 缩放后 168.3 的封面偏移」反解，
            // 保证封面在每一帧都落在 AM 量到的位置上（末段只有 <1pt 的残余，不会在结尾滑一下）
            let contentCenters: [CGPoint] = [
                CGPoint(x: 34.0,   y: 346.0),   // kt 0    行封面居中（封面填满 52pt 窗口）
                CGPoint(x: 128.0,  y: 466.0),   // kt 0.119 封面 200
                CGPoint(x: 144.6,  y: 465.1),   // kt 0.179 f53 实测
                CGPoint(x: 167.8,  y: 470.1),   // kt 0.278 f55 实测
                CGPoint(x: 186.5,  y: 467.4),   // kt 0.377 f57 实测
                CGPoint(x: 200.1,  y: 461.8),   // kt 0.516 f60 实测
                CGPoint(x: 201.5,  y: 461.0),
                CGPoint(x: 207.4,  y: 457.5),   // kt 0.694 f65 实测
                CGPoint(x: 209.0,  y: 456.5),
                CGPoint(x: 210.0,  y: 456.0)    // 终态
            ]
            // 圆角：行封面 8 → 卡片 40 → 0
            let radii: [CGFloat] = [8, 8, 40, 38, 37, 31, 28, 21, 10, 0]
            let radiiTimes: [NSNumber] = K
            // 底层页缩放（逐帧实测 f49 1.0 → f57 0.930）；终值 0.926 为 ESTIMATED
            // （指数拟合，RMSE 2.3‰，CI 0.9225–0.9295），不是实测值
            let fromScales: [CGFloat] = [1.0000, 0.9970, 0.9826, 0.9594, 0.9518, 0.9452, 0.9396, 0.9332, 0.9300, 0.926]
            let fromTimes: [NSNumber] = [0, 0.040, 0.079, 0.119, 0.179, 0.218, 0.278, 0.337, 0.377, 1]

            // ── 容器：全屏承载 + 蒙版裁剪（蒙版只负责"窗口"长大，页面安全区始终等于最终值，
            //           这样转场结束时不会因为安全区变化把内容 reflow 一下 —— 就是"末尾轻微位移"的根因）
            let startRect = boxRects[0]
            let box = UIView(frame: container.bounds)
            box.backgroundColor = .clear
            box.isUserInteractionEnabled = false
            let clipMask = CALayer()
            // 蒙版按 alpha 裁剪：不设 backgroundColor 就是全透明，等于把整页裁没了（上一版"动画消失"就是这原因）
            clipMask.backgroundColor = UIColor.white.cgColor
            clipMask.cornerCurve = .continuous
            clipMask.cornerRadius = radii[0]
            clipMask.bounds = CGRect(origin: .zero, size: startRect.size)
            clipMask.position = CGPoint(x: startRect.midX, y: startRect.midY)
            box.layer.mask = clipMask
            container.addSubview(box)

            // ── 内容：按最终尺寸放置（安全区与最终一致），位置让「封面」居中于蒙版
            to.frame = final
            box.addSubview(to)
            to.layoutIfNeeded()

            let dim = UIView(frame: container.bounds)
            dim.backgroundColor = .black
            dim.alpha = 0
            container.insertSubview(dim, belowSubview: box)

            // 模型值落到终态，然后用显式关键帧从起点播（同一事务内，避免二次插值）
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock {
                box.layer.removeAllAnimations()
                from.layer.removeAllAnimations()
                to.layer.removeAllAnimations()
                from.transform = .identity
                dim.removeFromSuperview()
                box.layer.mask = nil
                box.removeFromSuperview()
                container.addSubview(to)
                to.frame = final
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
            clipMask.bounds = CGRect(origin: .zero, size: final.size)
            clipMask.position = CGPoint(x: final.midX, y: final.midY)
            clipMask.cornerRadius = 0
            clipMask.add(keyframe("bounds", boxRects.map { NSValue(cgRect: CGRect(origin: .zero, size: $0.size)) }, K, dur), forKey: "grow-bounds")
            clipMask.add(keyframe("position", boxRects.map { NSValue(cgPoint: CGPoint(x: $0.midX, y: $0.midY)) }, K, dur), forKey: "grow-position")
            clipMask.add(keyframe("cornerRadius", radii.map { NSNumber(value: Double($0)) }, radiiTimes, dur), forKey: "grow-corner")

            // 内容位置 = 容器中心 + 缩放后补的「封面居中」偏移
            let contentPositions: [NSValue] = contentCenters.map { NSValue(cgPoint: $0) }
            to.frame = CGRect(origin: .zero, size: final.size)
            to.layer.add(keyframe("position", contentPositions, K, dur), forKey: "content-position")
            to.layer.add(keyframe("transform",
                                  contentScales.map { NSValue(caTransform3D: CATransform3DMakeScale($0, $0, 1)) },
                                  K, dur), forKey: "content-scale")

            // ── 底层页：绕屏幕中心均匀缩小（不再左移）
            // 锚点必须在 layer 坐标系里换算（用 window 坐标系会算飞到屏幕右下角，实测锚点变成 (410,915)）
            let centerInContainer = CGPoint(x: container.bounds.midX, y: container.bounds.midY)
            let anchor = from.layer.convert(centerInContainer, from: container.layer)
            from.layer.add(keyframe("transform",
                                    fromScales.map { s -> NSValue in
                                        var m = CATransform3DMakeScale(s, s, 1)
                                        m = CATransform3DTranslate(m, (1 - s) * anchor.x, (1 - s) * anchor.y, 0)
                                        return NSValue(caTransform3D: m)
                                    },
                                    fromTimes, dur), forKey: "back-shrink")
            CATransaction.commit()

            // dim 冻结在 0.18，曲线不变（独立属性动画，不参与几何事务）
            let dimAnim = UIViewPropertyAnimator(duration: dur, timingParameters: curve)
            dimAnim.addAnimations { dim.alpha = 0.18 }
            dimAnim.startAnimation()
        } else {
            guard let from = ctx.view(forKey: .from),
                  let to = ctx.view(forKey: .to),
                  let toVC = ctx.viewController(forKey: .to) else {
                ctx.completeTransition(false); return
            }
            let final = ctx.finalFrame(for: toVC)

            // ── 收起：**四条边各自走各自的路**（不是等比例缩放），节奏前快后慢
            //   矩形容器取展开实测表的逆序（每条边的起止不同、速度也不同），
            //   时间点按「面积进度」反解 AM 实测的节奏曲线，因此不会出现"整体按比例缩"的观感
            let landScale = min(1, max(0.05, coverRect.width / 292))
            let landCenter = CGPoint(x: coverRect.midX, y: coverRect.midY + 168.3 * landScale)
            let targetRect = coverRect
            let finalRect = CGRect(origin: .zero, size: final.size)
            // 预落点（目标外扩 2pt）
            let preScale = (coverRect.width + 2) / 292
            let preRect = CGRect(x: coverRect.minX - 1, y: coverRect.minY - 1,
                                 width: coverRect.width + 2, height: coverRect.height + 2)
            let preCenter = CGPoint(x: coverRect.midX, y: coverRect.midY + 168.3 * preScale)

            // 收起的四条边**同步收**：每条边都按同一个归一化进度走到自己的目标，
            // 不再用 4D 弧长采样（那样底边行程最大、会独占进度，另外三边看着跟不上 → 卡顿感）。
            // 进度 u = 1-(1-t)^2：起步快、逐渐变慢；采样 24 段保证速度和缓连续。
            func lerpRect(_ a: CGRect, _ b: CGRect, _ f: CGFloat) -> CGRect {
                CGRect(x: a.minX + (b.minX - a.minX) * f, y: a.minY + (b.minY - a.minY) * f,
                       width: a.width + (b.width - a.width) * f, height: a.height + (b.height - a.height) * f)
            }
            func lerpPoint(_ a: CGPoint, _ b: CGPoint, _ f: CGFloat) -> CGPoint {
                CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
            }
            let sampleCount = 24
            var rK: [NSNumber] = []
            var rRects: [CGRect] = []
            var rScales: [CGFloat] = []
            var rCenters: [CGPoint] = []
            var rRadii: [CGFloat] = []
            for i in 0...sampleCount {
                let t = CGFloat(i) / CGFloat(sampleCount)
                let u = 1 - (1 - t) * (1 - t)          // 二次 ease-out
                rK.append(NSNumber(value: Double(t)))
                rRects.append(lerpRect(finalRect, targetRect, u))
                rScales.append(1 + (landScale - 1) * u)
                rCenters.append(lerpPoint(CGPoint(x: 210, y: 456), landCenter, u))
                rRadii.append(0 + (8 - 0) * u)
            }
            // 底层页回弹：值倒序、时间不变 → 前快后慢
            let fScales: [CGFloat] = [1.0000, 0.9970, 0.9826, 0.9594, 0.9518, 0.9452, 0.9396, 0.9332, 0.9300, 0.926]
            let fTimes: [NSNumber] = [0, 0.040, 0.079, 0.119, 0.179, 0.218, 0.278, 0.337, 0.377, 1]
            let rfScales = Array(fScales.reversed())

            to.frame = final
            container.insertSubview(to, belowSubview: from)

            let box = UIView(frame: container.bounds)
            box.backgroundColor = .clear
            box.isUserInteractionEnabled = false
            let clipMask = CALayer()
            clipMask.backgroundColor = UIColor.white.cgColor
            clipMask.cornerCurve = .continuous
            clipMask.bounds = CGRect(origin: .zero, size: final.size)
            clipMask.position = CGPoint(x: final.midX, y: final.midY)
            clipMask.cornerRadius = 0
            box.layer.mask = clipMask
            container.addSubview(box)

            from.frame = final
            box.addSubview(from)

            let dim = UIView(frame: container.bounds)
            dim.backgroundColor = .black
            dim.alpha = 0.18
            container.insertSubview(dim, belowSubview: box)

            let anchorTo = to.layer.convert(CGPoint(x: container.bounds.midX, y: container.bounds.midY),
                                            from: container.layer)
            let toGrow: [NSValue] = rfScales.map { sc -> NSValue in
                var m = CATransform3DMakeScale(sc, sc, 1)
                m = CATransform3DTranslate(m, (1 - sc) * anchorTo.x, (1 - sc) * anchorTo.y, 0)
                return NSValue(caTransform3D: m)
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock {
                // ③ 收尾：先把页面冻结到落点几何、mask 收到目标矩形，再移除容器（不留几何缺口）
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                from.layer.removeAllAnimations()
                from.layer.position = landCenter
                from.layer.transform = CATransform3DMakeScale(landScale, landScale, 1)
                clipMask.removeAllAnimations()
                clipMask.bounds = CGRect(origin: .zero, size: targetRect.size)
                clipMask.position = CGPoint(x: targetRect.midX, y: targetRect.midY)
                CATransaction.commit()
                box.layer.mask = nil
                box.layer.removeAllAnimations()
                to.layer.removeAllAnimations()
                // from（详情页）即将被 pop 丢弃，**不再复位它的 transform**，
                // 否则同一 tick 内会先跳回全屏再被移除，有闪一帧的风险
                to.transform = .identity
                dim.removeFromSuperview()
                box.removeFromSuperview()
                container.addSubview(to)
                to.frame = final
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
            clipMask.bounds = CGRect(origin: .zero, size: rRects.last!.size)
            clipMask.position = CGPoint(x: rRects.last!.midX, y: rRects.last!.midY)
            clipMask.cornerRadius = rRadii.last!
            clipMask.add(keyframe("bounds", rRects.map { NSValue(cgRect: CGRect(origin: .zero, size: $0.size)) }, rK, dur), forKey: "shrink-bounds")
            clipMask.add(keyframe("position", rRects.map { NSValue(cgPoint: CGPoint(x: $0.midX, y: $0.midY)) }, rK, dur), forKey: "shrink-position")
            clipMask.add(keyframe("cornerRadius", rRadii.map { NSNumber(value: Double($0)) }, rK, dur), forKey: "shrink-corner")

            from.layer.add(keyframe("position", rCenters.map { NSValue(cgPoint: $0) }, rK, dur), forKey: "content-position")
            from.layer.add(keyframe("transform", rScales.map { NSValue(caTransform3D: CATransform3DMakeScale($0, $0, 1)) }, rK, dur), forKey: "content-scale")
            to.layer.add(keyframe("transform", toGrow, fTimes, dur), forKey: "back-grow")
            CATransaction.commit()

            let dimAnim = UIViewPropertyAnimator(duration: dur, timingParameters: curve)
            dimAnim.addAnimations { dim.alpha = 0 }
            dimAnim.startAnimation()
        }
    }
}

/// 右划缩小识别器：直接继承 UIGestureRecognizer 自管状态机；方向判定在 .began 之前完成。
final class V1RightSwipePan: UIGestureRecognizer {
    enum Mode { case none, right, down }
    private(set) var mode: Mode = .none
    /// 顶部下拉模式的前提：内容已经滚到顶
    var canPullDown: () -> Bool = { false }
    var decisionDistance: CGFloat = 8
    var onBegan: (() -> Void)?
    var onMoved: (() -> Void)?
    var onEnded: (() -> Void)?
    var onCancelled: (() -> Void)?
    var onFailed: (() -> Void)?

    private var startPoint: CGPoint = .zero
    private var translated: CGPoint = .zero
    private var samples: [(p: CGPoint, t: TimeInterval)] = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touches.first else { return }
        mode = .none
        startPoint = t.location(in: nil)      // 窗口坐标：不受被拖动视图自身 transform 影响
        translated = .zero
        samples = [(startPoint, t.timestamp)]
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let t = touches.first else { return }
        let p = t.location(in: nil)           // 窗口坐标
        translated = CGPoint(x: p.x - startPoint.x, y: p.y - startPoint.y)
        samples.append((p, t.timestamp))
        if samples.count > 8 { samples.removeFirst() }
        switch state {
        case .possible:
            if hypot(translated.x, translated.y) < decisionDistance { return }
            if translated.x > 0, translated.x > abs(translated.y) * 1.2 {
                mode = .right
                state = .began; onBegan?()
            } else if translated.y > 0, translated.y > abs(translated.x) * 1.2, canPullDown() {
                mode = .down                       // 滚到顶了还往下拉 → 同样触发收起
                state = .began; onBegan?()
            } else {
                state = .failed; onFailed?()
            }
        case .began, .changed:
            state = .changed; onMoved?()
        default: break
        }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        switch state {
        case .began, .changed: state = .ended; onEnded?()
        case .possible: state = .failed
        default: break
        }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        switch state {
        case .began, .changed: state = .cancelled; onCancelled?()
        case .possible: state = .failed
        default: break
        }
    }
    func currentTranslation() -> CGPoint { translated }
    /// 速度：只用最近 100ms 内、单段 ≥8ms 的采样；异常值丢弃
    func currentVelocity() -> CGPoint {
        guard samples.count >= 2, let last = samples.last else { return .zero }
        var dt: TimeInterval = 0, dx: CGFloat = 0, dy: CGFloat = 0
        for i in stride(from: samples.count - 1, to: 0, by: -1) {
            let b = samples[i], a = samples[i - 1]
            let d = b.t - a.t
            if d < 0.008 { continue }
            if last.t - a.t > 0.10 { break }
            dx += b.p.x - a.p.x; dy += b.p.y - a.p.y; dt += d
        }
        guard dt > 0.008 else { return .zero }
        var vx = dx / CGFloat(dt), vy = dy / CGFloat(dt)
        if abs(vx) > 20000 { vx = 0 }
        if abs(vy) > 20000 { vy = 0 }
        return CGPoint(x: vx, y: vy)
    }
}

/// 右划收起（整页等比缩）：**唯一驱动量 progress**，位置/缩放/圆角/底层/背景全部由它推出来。
/// 不重挂载页面 View，不把上一页真实 View 插进 nav.view，底层用一次性快照。
/// 右划收起（整页等比缩）：
/// - 取样全部用**窗口坐标**（`touch.location(in: nil)`），识别器所在视图自己变形也不会反馈进 progress
/// - 唯一驱动量 progress：页面 transform / position / 圆角 全由它推出来
/// - 拖拽帧内只写详情页这一层，不碰 nav.view 的子视图，避免导航被标脏后重排把 transform 抵消
/// - 列表快照挂在 nav.view 第 0 层（详情页容器 UINavigationTransitionView 之下），起手只建一次
final class V1PullCollapse: NSObject, UIGestureRecognizerDelegate {
    private weak var vc: UIViewController?
    private var swipe: V1RightSwipePan?
    private var listSnap: UIView?
    private var dim: UIView?
    private var fly: UIView?
    private var flyStart: CGRect = .zero
    private var flyStartCorner: CGFloat = 0
    private var rowHit: (view: UIImageView, rect: CGRect)?
    private var suppressedEdges: [UIGestureRecognizer] = []
    private var active = false
    private var progress: CGFloat = 0
    private var animator: UIViewPropertyAnimator?
    private var didPop = false

    private let travel: CGFloat = 380
    /// 顶部下拉模式的行程（候选值，真机调）
    private let travelDown: CGFloat = 300
    /// 非全屏时的默认圆角（**页面坐标**，随缩放一起变小；不是屏幕尺寸）
    /// 调这一个数就能整体加大/减小 R 角
    private static let cardRadius: CGFloat = 55
    private let finishProgress: CGFloat = 0.33
    private let finishVelocity: CGFloat = 900

    // 起手时抓一次的几何基准（窗口坐标），之后只读
    private var homeSize: CGSize = .zero
    private var homeCenterWin: CGPoint = .zero
    private var landScale: CGFloat = 1
    private var landingWin: CGRect = .zero
    private var landCenterWin: CGPoint = .zero
    /// 落到来源封面时，图层应给的圆角（页面坐标）= 来源封面屏幕圆角 / landScale
    private var landRadius: CGFloat = 0
    private var reasserts = 0
    // 当前姿态（窗口坐标），供布局纠正时原样回写
    private var poseCenterWin: CGPoint = .zero
    private var poseScale: CGFloat = 1
    private var poseRadius: CGFloat = 0
    private var dragDelta: CGPoint = .zero
    private weak var scrollPanDisabled: UIScrollView?

    // ───────── 诊断（只读日志） ─────────
    private static var seqCounter = 0
    private static func nextSeq() -> Int { seqCounter += 1; return seqCounter }
    private var seq = 0
    private static let diagFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
    private func ts() -> String { Self.diagFmt.string(from: Date()) }
    private func r2s(_ r: CGRect) -> String { NSCoder.string(for: r) }
    private func p2s(_ p: CGPoint) -> String { NSCoder.string(for: p) }

    var isActiveForLayout: Bool { active }

    func setCanPullDown(_ f: @escaping () -> Bool) { swipe?.canPullDown = f }

    private func diagDump(_ tag: String) {
        guard let nav = vc?.navigationController, let v = vc?.view else {
            NSLog(" [DIAG] g\(seq) \(ts()) \(tag) vc/nav=nil")
            return
        }
        let top = nav.topViewController.map { String(describing: type(of: $0)) } ?? "nil"
        NSLog(" [DIAG] g\(seq) \(ts()) \(tag) top=\(top) depth=\(nav.viewControllers.count)")
        for (i, sv) in nav.view.subviews.enumerated() {
            NSLog(" [DIAG] g\(seq)   nav.sub[\(i)]=\(String(describing: type(of: sv))) frame=\(r2s(sv.frame)) hidden=\(sv.isHidden)")
        }
        NSLog(" [DIAG] g\(seq)   v.parent=\(v.superview.map { String(describing: type(of: $0)) } ?? "nil") bounds=\(r2s(v.bounds)) center=\(p2s(v.center))")
        let t = v.layer.transform
        NSLog(" [DIAG] g\(seq)   v.layer m11=\(String(format: "%.4f", t.m11)) pos=\(p2s(v.layer.position)) radius=\(String(format: "%.2f", v.layer.cornerRadius))")
        if let pl = v.layer.presentation() {
            NSLog(" [DIAG] g\(seq)   v.pres m11=\(String(format: "%.4f", pl.transform.m11)) pos=\(p2s(pl.position)) frame=\(r2s(pl.frame))")
        }
        if let sn = listSnap {
            let idx = sn.superview?.subviews.firstIndex(of: sn) ?? -1
            NSLog(" [DIAG] g\(seq)   snap.parent=\(sn.superview.map { String(describing: type(of: $0)) } ?? "nil") idx=\(idx)/\(sn.superview?.subviews.count ?? 0) isNavView=\(sn.superview === nav.view) frame=\(r2s(sn.frame)) m11=\(String(format: "%.3f", sn.layer.transform.m11))")
        } else {
            NSLog(" [DIAG] g\(seq)   snap=nil")
        }
        if let d = dim {
            NSLog(" [DIAG] g\(seq)   dim.idx=\(d.superview?.subviews.firstIndex(of: d) ?? -1) alpha=\(String(format: "%.2f", d.alpha))")
        }
    }

    private func diagApply(_ p: CGFloat) {
        guard let v = vc?.view else { return }
        let t = v.layer.transform
        let pl = v.layer.presentation()
        var presS = "nil"
        if let q = pl { presS = "x=\(String(format: "%.3f", q.transform.m11)) pos=\(p2s(q.position))" }
        NSLog(" [DIAG] g\(seq) \(ts()) apply p=\(String(format: "%.3f", p)) layer=\(String(format: "%.3f", t.m11))@\(p2s(v.layer.position)) rLayer=\(String(format: "%.1f", v.layer.cornerRadius)) rScreen=\(String(format: "%.1f", v.layer.cornerRadius * t.m11)) alpha=\(String(format: "%.2f", v.alpha)) pres=\(presS)")
    }

    init(vc: UIViewController) {
        self.vc = vc
        super.init()
        let g = V1RightSwipePan(target: nil, action: nil)
        g.delegate = self
        g.cancelsTouchesInView = false
        g.onBegan = { [weak self] in self?.handleBegan() }
        g.onMoved = { [weak self] in self?.handleMoved() }
        g.onEnded = { [weak self] in self?.handleEnded() }
        g.onCancelled = { [weak self] in self?.release(finished: false, velocity: 0) }
        g.onFailed = { }
        // 顶部下拉留给搜索框纵向展开：旧的「顶部下拉=把详情页缩成卡片」会和它抢同一个手势
        // （普通 push 进来的详情页会装 V1PullCollapse，下拉时它先识别→搜索框永远展不开）。
        // 收起仍可用右侧左缘右滑 / 返回键。
        g.canPullDown = { false }
        vc.view.addGestureRecognizer(g)
        swipe = g
        // 本页由 V1ThresholdNav 关掉系统 pop 手势（topHandlesPullCollapse），这里不再给系统返回手势
        // 加 require(toFail:)：那个依赖在页面不在栈顶时还会拖着导航的手势，普通 push 页就不跟手了。
    }

    /// 命中：排除 UIControl（按钮 / songRow）
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var v: UIView? = touch.view
        while let cur = v {
            if cur is UIControl { return false }
            v = cur.superview
        }
        return true
    }

    // MARK: 几何

    /// 统一写入口：位置 / 缩放 / 圆角 / 底层视觉一次写全，全部来自同一次手势的位移与 progress
    private func setPose(center: CGPoint, scale: CGFloat, radius: CGFloat,
                         dimAlpha: CGFloat, snapScale: CGFloat?) {
        guard let v = vc?.view, let wrapper = v.superview else { return }
        poseCenterWin = center
        poseScale = scale
        poseRadius = radius
        v.layer.transform = CATransform3DMakeScale(scale, scale, 1)
        v.layer.position = wrapper.convert(center, from: nil)
        v.layer.cornerRadius = radius
        if let ss = snapScale {
            dim?.alpha = dimAlpha
            listSnap?.layer.transform = CATransform3DMakeScale(ss, ss, 1)
        }
        diagApply(progress)
    }

    /// 拖拽帧：**页面的左边缘跟手指 1:1**（抓左边缘不会有跑掉的感觉）。
    /// 缩放 / 圆角 / 压暗由同一个 progress 推出来；圆角按"屏幕上看到的大小"给，
    /// 所以图层半径要除以当前缩放，才不会缩小时把圆角一起缩没。
    private func applyDrag() {
        let d = swipe?.currentTranslation() ?? .zero
        if swipe?.mode == .down {
            // 顶部下拉：页面整体跟手下移，缩放/圆角/压暗同样由这个 progress 推
            let dy = max(d.y, 0)
            let p = min(max((dy - 8) / travelDown, 0), 1)
            let sc = 1 + (landScale - 1) * p
            let layerRadius: CGFloat = sc < 0.999 ? Self.cardRadius : 0
            setPose(center: CGPoint(x: homeCenterWin.x, y: homeCenterWin.y + dy),
                    scale: sc, radius: layerRadius,
                    dimAlpha: 0.18 * (1 - p), snapScale: nil)
            progress = p
            NSLog(" [DIAG] g\(seq) pullDown dy=\(String(format: "%.1f", dy)) p=\(String(format: "%.3f", p)) sc=\(String(format: "%.3f", sc))")
            return
        }
        dragDelta = d
        let dx = max(d.x, 0)
        let p = min(max((dx - 8) / travel, 0), 1)
        let sc = 1 + (landScale - 1) * p
        let leftX = dx                                   // 左边缘 = 手指
        let centerX = leftX + homeSize.width * sc / 2     // 中心由左边缘 + 当前宽度推出
        let layerRadius: CGFloat = sc < 0.999 ? Self.cardRadius : 0   // 只要不是全屏就给默认 R 角（页面坐标）
        setPose(center: CGPoint(x: centerX, y: homeCenterWin.y + d.y),
                scale: sc,
                radius: layerRadius,
                dimAlpha: 0.18 * (1 - p),
                snapScale: nil)
        progress = p
        NSLog(" [DIAG] g\(seq) drag dx=\(String(format: "%.1f", dx)) dy=\(String(format: "%.1f", d.y)) p=\(String(format: "%.3f", p)) sc=\(String(format: "%.3f", sc)) left=\(String(format: "%.1f", leftX)) rLayer=\(String(format: "%.1f", layerRadius))")
    }

    /// 起手定桩：全屏、无圆角、底层列表 0.926
    private func applyHome(overlays: Bool) {
        setPose(center: homeCenterWin, scale: 1, radius: 0,
                dimAlpha: 0.18, snapScale: overlays ? 0.926 : nil)
        progress = 0
    }

    /// 导航重排把 bounds/center 写回去时，在渲染前纠正（只在真的漂了才写）
    func reassertGeometryIfNeeded() {
        guard active, let v = vc?.view, homeSize != .zero else { return }
        let drift = abs(v.bounds.width - homeSize.width) > 1 || abs(v.bounds.height - homeSize.height) > 1
        guard drift else { return }
        reasserts += 1
        v.bounds = CGRect(origin: .zero, size: homeSize)
        setPose(center: poseCenterWin, scale: poseScale, radius: poseRadius, dimAlpha: 0, snapScale: nil)
        NSLog(" [DIAG] g\(seq) reassert #\(reasserts) 还原 bounds=\(r2s(v.bounds)) scale=\(String(format: "%.3f", poseScale))")
    }

    // MARK: 手势

    private func handleBegan() {
        seq = Self.nextSeq()
        diagDump("begin-in")
        if let sv = (vc as? V1PlaylistDetailController)?.scrollForGesture, sv.isDragging {
            NSLog(" [DIAG] g\(seq) 正在纵向滚动，放弃")
            return
        }
        guard let nav = vc?.navigationController, let v = vc?.view, let wrapper = v.superview,
              nav.viewControllers.count > 1 else {
            NSLog(" [DIAG] g\(seq) begin 中止：nav/栈深不足")
            return
        }
        let detail0 = vc as? V1PlaylistDetailController
        let stored = detail0?.pullCollapseRect ?? .zero
        let registered = detail0?.morphSource
        let rowRect = rowCoverHit(nav: nav)?.rect
        // 来源归还：展开时登记了来源身份（网格卡片 / 最近添加 / 相关专辑）的，落点以登记封面为准；
        // 列表行入口没有登记来源，才用「列表里这一行封面此刻所在的位置」（列表会重排，记下的 rect 会偏）。
        let landing: CGRect
        if let src = registered, src.isUsable, rowRect == nil {
            landing = src.cover
        } else {
            landing = (rowRect ?? stored)
        }
        NSLog(" [DIAG] g\(seq) 落点 登记=\(registered.map { r2s($0.cover) } ?? "nil") 展开时=\(r2s(stored)) 行实时=\(rowRect.map { r2s($0) } ?? "nil") 采用=\(r2s(landing))")
        // ── 阶段 A 只读对照：用新几何核心算一遍落点，和当前（列表专用常数）结果并列打印 ──
        if let detail = vc as? V1PlaylistDetailController {
            let src = V1MorphSource(cardRect: landing, coverRect: landing,
                                    coverImage: detail.coverImageForGesture,
                                    coverCorner: ShelfToken.radiusLarge,
                                    coverIdentity: "\(detail.itemForGesture.id)|\(detail.itemForGesture.artwork)")
            NSLog(" [MORPH-A] g\(seq) 新核心 \(V1MorphDiagnostics.describe(source: src, heroRect: detail.morphHeroRect, pageCenter: homeCenterWin))")
            NSLog(" [MORPH-A] g\(seq) 旧常数 scale=\(String(format: "%.4f", landScale)) center=\(p2s(landCenterWin))（列表专用：width/292 + 168.3×scale）")
        }
        if landing == .zero {
            NSLog(" [DIAG] g\(seq) 落点为空（没有从展开动画拿到 coverRect）")
            return
        }
        animator?.stopAnimation(true)
        animator = nil
        didPop = false
        homeSize = nav.view.bounds.size
        homeCenterWin = wrapper.convert(CGPoint(x: homeSize.width / 2, y: homeSize.height / 2), from: nil)
        landingWin = landing
        landScale = min(1, max(0.05, landing.width / 292))
        landCenterWin = CGPoint(x: landing.midX, y: landing.midY + 168.3 * landScale)
        landRadius = ShelfToken.radiusLarge / landScale

        // 列表快照：一次手势只建一次，挂 nav.view 第 0 层（详情页容器之下）。
        // 关键：截图前先把它自己那一行的封面藏起来（hero 是此刻唯一的封面主体），
        // 截完立刻还原，弹出后真实列表照常显示封面 —— 不靠额外叠图。
        if listSnap == nil {
            let prev = nav.viewControllers[nav.viewControllers.count - 2]
            rowHit = rowCoverHit(nav: nav)
            let hiddenCover = rowHit?.view
            let wasHidden = hiddenCover?.isHidden ?? false
            hiddenCover?.isHidden = true
            let r = UIGraphicsImageRenderer(size: nav.view.bounds.size)
            let img = r.image { ctx in prev.view.layer.render(in: ctx.cgContext) }
            hiddenCover?.isHidden = wasHidden
            let snap = UIImageView(image: img)
            snap.frame = CGRect(origin: .zero, size: nav.view.bounds.size)
            snap.isUserInteractionEnabled = false
            nav.view.insertSubview(snap, at: 0)
            listSnap = snap
            NSLog(" [DIAG] g\(seq) 快照已生成（截前隐藏行封面=\(hiddenCover != nil)）")
        }
        if dim == nil, let sn = listSnap {
            let d = UIView(frame: CGRect(origin: .zero, size: nav.view.bounds.size))
            d.backgroundColor = .black
            d.alpha = 0.18
            d.isUserInteractionEnabled = false
            nav.view.insertSubview(d, aboveSubview: sn)
            dim = d
        }
        // 起手就关掉页面内滚动视图的 pan：
        // 纵向页面本身不该跟着横划左右弹，下拉模式也不能和"下拉回弹"抢画面。
        // 松手/取消后在任何分支都会恢复（restoreScrollPan）。
        if let sv = (vc as? V1PlaylistDetailController)?.scrollForGesture {
            sv.panGestureRecognizer.isEnabled = false
            scrollPanDisabled = sv
        }
        suppressEdgeBack()
        v.clipsToBounds = true
        active = true
        applyHome(overlays: true)
        NSLog(" [SWIPE] begin")
        NSLog(" [DIAG] g\(seq) landing=\(r2s(landing)) landScale=\(String(format: "%.4f", landScale)) landCenter=\(p2s(landCenterWin)) home=\(r2s(CGRect(origin: homeCenterWin, size: homeSize)))")
        diagDump("begin-post")
    }

    /// 上一页（播放列表）里当前这张歌单那一行的封面矩形——**列表页自己的坐标系**。
    /// 注意：列表页被 push 后已脱离窗口，`convert(_:to: nil)` 会退化成 0,0，
    /// 所以这里只做"视图 → 祖先视图"的纯几何换算。
    /// 只定位"列表页里这张歌单那一行的封面视图"以及它的矩形（列表页坐标系）
    private func rowCoverHit(nav: UINavigationController) -> (view: UIImageView, rect: CGRect)? {
        guard nav.viewControllers.count >= 2,
              let detail = vc as? V1PlaylistDetailController else { return nil }
        let title = detail.itemForGesture.title
        let listView = nav.viewControllers[nav.viewControllers.count - 2].view
        guard let listView else { return nil }
        var table: UITableView?
        func findTable(_ v: UIView, depth: Int) {
            if table != nil || depth > 6 { return }
            if let t = v as? UITableView { table = t; return }
            for sub in v.subviews { findTable(sub, depth: depth + 1) }
        }
        findTable(listView, depth: 0)
        // 网格模式下列表 table 只是被隐藏：它的行封面是「列表布局」的位置，不能当网格入口的落点
        guard let t = table, !t.isHidden else { return nil }
        for cell in t.visibleCells {
            var titleMatched = false
            for sub in cell.contentView.subviews {
                if let l = sub as? UILabel, let txt = l.text, txt.hasPrefix(title) { titleMatched = true }
            }
            guard titleMatched else { continue }
            // 行封面 = cell 里那个 52×52 的 UIImageView
            for sub in cell.contentView.subviews {
                guard let img = sub as? UIImageView, img.bounds.width > 40, img.bounds.height > 40 else { continue }
                let r = img.convert(img.bounds, to: listView)
                if r.width > 10 { return (img, r) }
            }
        }
        return nil
    }

    private func handleMoved() {
        guard active else { return }
        applyDrag()
    }

    private func handleEnded() {
        guard active else { NSLog(" [DIAG] g\(seq) end 但 active=false"); return }
        let vel = swipe?.currentVelocity() ?? .zero
        let isDown = swipe?.mode == .down
        let vx = isDown ? vel.y : vel.x
        let finished = progress >= finishProgress || vx >= finishVelocity
        NSLog(" [SWIPE] end mode=\(isDown ? "down" : "right") progress=\(progress) v=\(String(format: "%.1f", vx)) finished=\(finished)")
        NSLog(" [DIAG] g\(seq) end translation=\(p2s(swipe?.currentTranslation() ?? .zero)) progress=\(String(format: "%.3f", progress)) vx=\(String(format: "%.1f", vx)) finished=\(finished)")
        release(finished: finished, velocity: vx)
    }

    private func release(finished: Bool, velocity: CGFloat) {
        NSLog(" [DIAG] g\(seq) \(ts()) release finished=\(finished) velocity=\(String(format: "%.1f", velocity)) active=\(active)")
        guard active else { return }
        let target: CGFloat = finished ? 1 : 0
        let dur: TimeInterval = finished ? 0.30 : 0.40
        if finished, let nav = vc?.navigationController { prepareFly(in: nav) }

        let timing: UITimingCurveProvider = finished
            ? UICubicTimingParameters(animationCurve: .easeOut)
            : UISpringTimingParameters(dampingRatio: 0.82, initialVelocity: .zero)
        let a = UIViewPropertyAnimator(duration: dur, timingParameters: timing)
        a.addAnimations { [weak self] in
            guard let self else { return }
            if target > 0.5 {
                // 收起：落到来源封面（登记来源优先），圆角按来源封面圆角
                self.setPose(center: self.landCenterWin, scale: self.landScale,
                             radius: self.landRadius, dimAlpha: 0, snapScale: 1.0)
                self.progress = 1
                // 封面同步飞回歌曲行的小封面位置
                if let f = self.fly {
                    f.frame = self.landingWin
                    f.layer.cornerRadius = 8
                }
            } else {
                // 回弹：回到全屏原位
                self.setPose(center: self.homeCenterWin, scale: 1,
                             radius: 0, dimAlpha: 0, snapScale: 0.926)
                if let f = self.fly {
                    f.frame = self.flyStart
                    f.layer.cornerRadius = self.flyStartCorner
                }
                self.progress = 0
            }
        }
        a.addCompletion { [weak self] _ in self?.finish(reachedEnd: finished) }
        a.startAnimation()
        animator = a
        if finished, let v = vc?.view {
            // 末段淡出：页面"收进卡片"而不是缩成小方块后硬切
            UIView.animate(withDuration: 0.18, delay: 0.02,
                           options: [.curveEaseIn, .beginFromCurrentState]) {
                v.alpha = 0
            }
        }
    }

    private func finish(reachedEnd: Bool) {
        diagDump("finish-in")
        restoreScrollPan()          // 任何分支都要把列表滚动放开
        guard let nav = vc?.navigationController else { restoreEdgeBack(); removeOverlays(); return }
        active = false
        removeOverlays()
        restoreEdgeBack()
        // 只有栈顶还是自己才允许返回：一次触摸最多一次
        guard reachedEnd, !didPop else { resetGeometry(); return }
        guard let v = vc?.view, nav.topViewController === vc else {
            NSLog(" [DIAG] g\(seq) 栈顶不是详情页，放弃返回（防止连退两页）")
            resetGeometry()
            return
        }
        // 卡片/网格入口是"弹层里的宿主壳"：必须整层 dismiss，pop 会停在空宿主上
        if nav.presentingViewController != nil {
            v.isHidden = true
            resetGeometry()
            didPop = true
            NSLog(" [DIAG] g\(seq) \(ts()) 弹层入口 → dismiss")
            nav.dismiss(animated: false)
            DispatchQueue.main.async { [weak self] in self?.diagDump("dismissed") }
            return
        }
        // 先隐藏（同一次 runloop 内不会渲染出全尺寸），再复位几何，再 pop：
        // 既不闪全尺寸，也不会留下缩小态残影
        v.isHidden = true
        resetGeometry()
        didPop = true
        let depthBefore = nav.viewControllers.count
        let popped = nav.popViewController(animated: false)
        NSLog(" [DIAG] g\(seq) \(ts()) pop 次数=1 返回=\(popped.map { String(describing: type(of: $0)) } ?? "nil") 前深=\(depthBefore) 后深=\(nav.viewControllers.count) topNow=\(nav.topViewController.map { String(describing: type(of: $0)) } ?? "nil")")
        if popped == nil { v.isHidden = false; NSLog(" [DIAG] g\(seq) pop 未生效，已恢复显示") }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.diagDump("finish-nextRunloop")
            self.resetGeometry()
        }
    }

    /// 把视图确定性地渲染成图片（in-window 用 drawHierarchy，脱离窗口退化为 layer.render）
    private func renderHero(_ v: UIView) -> UIImage? {
        let size = v.bounds.size
        guard size.width > 1, size.height > 1 else { return nil }
        let r = UIGraphicsImageRenderer(size: size)
        return r.image { ctx in
            let ok = v.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: false)
            if !ok { v.layer.render(in: ctx.cgContext) }
        }
    }

    /// 封面按 progress 从起点飞向歌曲行的小封面（容器跟着收）
    private func updateFly(_ p: CGFloat) {
        guard let f = fly else { return }
        let u = min(max(p, 0), 1)
        f.frame = CGRect(x: flyStart.minX + (landingWin.minX - flyStart.minX) * u,
                         y: flyStart.minY + (landingWin.minY - flyStart.minY) * u,
                         width: flyStart.width + (landingWin.width - flyStart.width) * u,
                         height: flyStart.height + (landingWin.height - flyStart.height) * u)
        f.layer.cornerRadius = 8 + (flyStartCorner - 8) * (1 - u)
    }

    /// 起手时把封面抠出来
    private func prepareFly(in nav: UINavigationController) {
        guard fly == nil,
              let detail = vc as? V1PlaylistDetailController,
              let img = detail.coverImageForGesture else { return }
        let cv = detail.coverArtForGesture
        guard cv.window != nil else { return }
        let from = cv.convert(cv.bounds, to: nil)
        // 确定性渲染封面视图本身（底色 + 图标一起带走），保证与列表行同一张视觉
        let f: UIImageView
        let rendered = UIImageView(image: renderHero(cv) ?? img)
        rendered.contentMode = .scaleAspectFill
        f = rendered
        f.frame = from
        f.clipsToBounds = true
        f.layer.cornerCurve = .continuous
        flyStartCorner = cv.layer.cornerRadius * poseScale
        f.layer.cornerRadius = flyStartCorner
        f.isUserInteractionEnabled = false
        nav.view.addSubview(f)
        cv.isHidden = true
        fly = f
        flyStart = from
        NSLog(" [DIAG] g\(seq) fly 起=\(r2s(from)) 终=\(r2s(landingWin)) 半径=\(String(format: "%.1f", f.layer.cornerRadius))")
    }

    private func removeOverlays() {
        if let f = fly {
            NSLog(" [DIAG] g\(seq) 移除 fly")
            f.removeFromSuperview()
            fly = nil
            (vc as? V1PlaylistDetailController)?.coverArtForGesture.isHidden = false
        }
        if listSnap != nil { NSLog(" [DIAG] g\(seq) 移除快照") }
        listSnap?.removeFromSuperview()
        listSnap = nil
        dim?.removeFromSuperview()
        dim = nil
    }

    private func suppressEdgeBack() {
        guard let nav = vc?.navigationController else { return }
        suppressedEdges.removeAll()
        var all: [UIGestureRecognizer] = nav.view.gestureRecognizers ?? []
        if let sys = nav.interactivePopGestureRecognizer { all.append(sys) }
        for g in all where g is UIScreenEdgePanGestureRecognizer && g.isEnabled {
            g.isEnabled = false
            suppressedEdges.append(g)
        }
        NSLog(" [DIAG] g\(seq) 抑制左缘返回手势=\(suppressedEdges.count) 个")
    }

    private func restoreScrollPan() {
        if let sv = scrollPanDisabled {
            sv.panGestureRecognizer.isEnabled = true
            NSLog(" [DIAG] g\(seq) 恢复列表滚动")
            scrollPanDisabled = nil
        }
    }

    private func restoreEdgeBack() {
        for g in suppressedEdges { g.isEnabled = true }
        if !suppressedEdges.isEmpty { NSLog(" [DIAG] g\(seq) 恢复左缘返回手势=\(suppressedEdges.count) 个") }
        suppressedEdges.removeAll()
    }

    /// 安全复位：先恢复 bounds（transform 仍在，视觉不跳），再撤 transform，最后校正 center
    private func resetGeometry() {
        guard let v = vc?.view, homeSize != .zero else { return }
        v.bounds = CGRect(origin: .zero, size: homeSize)
        v.layer.transform = CATransform3DIdentity
        v.layer.cornerRadius = 0
        v.clipsToBounds = false
        v.alpha = 1
        if let wrapper = v.superview { v.center = wrapper.convert(homeCenterWin, from: nil) }
        progress = 0
        NSLog(" [DIAG] g\(seq) 几何复位 bounds=\(r2s(v.bounds)) center=\(p2s(v.center))")
    }
}


final class V1CoverMorphAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let presenting: Bool
    private let frame: CGRect
    private let corner: CGFloat
    init(presenting: Bool, frame: CGRect, corner: CGFloat) {
        self.presenting = presenting; self.frame = frame; self.corner = corner
    }
    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { 0.5 }

    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        let container = ctx.containerView
        let dur: TimeInterval = 0.5
        let curve = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.12, y: 0.72),
                                            controlPoint2: CGPoint(x: 0.30, y: 1.0))

        if presenting,
           let to = ctx.view(forKey: .to),
           let toVC = ctx.viewController(forKey: .to) as? V1PlaylistDetailController,
           let from = ctx.view(forKey: .from) {
            let final = ctx.finalFrame(for: toVC)
            to.frame = final
            container.addSubview(to)
            toVC.view.layoutIfNeeded()      // 先量真实安全区，封面目标框才准（不然会跳一下）
            toVC.prepareForCoverMorph()

            let imgView = UIImageView()
            imgView.image = toVC.coverImage
            imgView.contentMode = .scaleAspectFill
            imgView.clipsToBounds = true
            imgView.frame = frame
            imgView.layer.cornerRadius = corner
            imgView.layer.cornerCurve = .continuous
            container.addSubview(imgView)

            let animator = UIViewPropertyAnimator(duration: dur, timingParameters: curve)
            animator.addAnimations {
                imgView.frame = toVC.coverTargetFrame
                imgView.layer.cornerRadius = 0
            }
            animator.addCompletion { _ in
                toVC.revealPageContent(duration: 0.18)
                UIView.animate(withDuration: 0.18) { imgView.alpha = 0 } completion: { _ in
                    imgView.removeFromSuperview()
                    ctx.completeTransition(!ctx.transitionWasCancelled)
                }
            }
            animator.startAnimation()
        } else if let from = ctx.view(forKey: .from),
                  let fromVC = ctx.viewController(forKey: .from) as? V1PlaylistDetailController,
                  let to = ctx.view(forKey: .to) {
            let containerView = container
            let final = from.frame
            let imgView = UIImageView()
            imgView.image = fromVC.coverImage
            imgView.contentMode = .scaleAspectFill
            imgView.clipsToBounds = true
            imgView.frame = fromVC.coverTargetFrame
            containerView.addSubview(imgView)
            from.isHidden = true
            if let toVC = ctx.viewController(forKey: .to) {
                to.frame = ctx.finalFrame(for: toVC)
            }
            containerView.insertSubview(to, belowSubview: imgView)

            let curve2 = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.7, y: 0.0),
                                                 controlPoint2: CGPoint(x: 0.84, y: 0.0))
            let animator = UIViewPropertyAnimator(duration: dur, timingParameters: curve2)
            animator.addAnimations {
                imgView.frame = self.frame
                imgView.layer.cornerRadius = self.corner
            }
            animator.addCompletion { _ in
                imgView.removeFromSuperview()
                from.isHidden = false
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
            animator.startAnimation()
        } else {
            ctx.completeTransition(false)
        }
    }
}

// MARK: - push/pop 的形变动画（卡片 ⇄ 全屏，不用弹窗）

final class V1NavMorphAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    private let presenting: Bool
    private let frame: CGRect
    private let corner: CGFloat
    init(presenting: Bool, frame: CGRect, corner: CGFloat) {
        self.presenting = presenting; self.frame = frame; self.corner = corner
    }
    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { 0.5 }

    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        let container = ctx.containerView
        let dur = transitionDuration(using: ctx)
        let curve = CAMediaTimingFunction(controlPoints: 0.12, 0.72, 0.30, 1.0)

        if presenting, let to = ctx.view(forKey: .to), let toVC = ctx.viewController(forKey: .to) {
            let final = ctx.finalFrame(for: toVC)
            to.frame = final
            container.addSubview(to)
            let mask = CALayer()
            mask.backgroundColor = UIColor.black.cgColor
            mask.frame = CGRect(x: (final.width - frame.width) / 2, y: frame.minY,
                                width: frame.width, height: frame.height)
            mask.cornerRadius = corner
            mask.cornerCurve = .continuous
            to.layer.mask = mask
            let b = CABasicAnimation(keyPath: "bounds")
            b.fromValue = NSValue(cgRect: CGRect(origin: .zero, size: mask.bounds.size))
            b.toValue = NSValue(cgRect: CGRect(origin: .zero, size: final.size))
            let p = CABasicAnimation(keyPath: "position")
            p.fromValue = NSValue(cgPoint: CGPoint(x: mask.position.x, y: mask.position.y))
            p.toValue = NSValue(cgPoint: CGPoint(x: final.midX, y: final.midY))
            let r = CABasicAnimation(keyPath: "cornerRadius")
            r.fromValue = corner
            r.toValue = 0
            let g = CAAnimationGroup()
            g.animations = [b, p, r]
            g.duration = dur
            g.timingFunction = curve
            mask.bounds = CGRect(origin: .zero, size: final.size)
            mask.position = CGPoint(x: final.midX, y: final.midY)
            mask.cornerRadius = 0
            mask.add(g, forKey: "grow")
            DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
                to.layer.mask = nil
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
        } else if let from = ctx.view(forKey: .from) {
            let full = from.frame
            let mask = CALayer()
            mask.backgroundColor = UIColor.black.cgColor
            mask.frame = CGRect(origin: .zero, size: full.size)
            from.layer.mask = mask
            let target = CGRect(x: (full.width - frame.width) / 2, y: frame.minY,
                                width: frame.width, height: frame.height)
            let b = CABasicAnimation(keyPath: "bounds")
            b.fromValue = NSValue(cgRect: CGRect(origin: .zero, size: full.size))
            b.toValue = NSValue(cgRect: CGRect(origin: .zero, size: target.size))
            let p = CABasicAnimation(keyPath: "position")
            p.fromValue = NSValue(cgPoint: CGPoint(x: full.midX, y: full.midY))
            p.toValue = NSValue(cgPoint: CGPoint(x: target.midX, y: target.midY))
            let r = CABasicAnimation(keyPath: "cornerRadius")
            r.fromValue = 0
            r.toValue = corner
            let g = CAAnimationGroup()
            g.animations = [b, p, r]
            g.duration = dur
            g.timingFunction = CAMediaTimingFunction(controlPoints: 0.70, 0.0, 0.84, 0.0)
            mask.bounds = CGRect(origin: .zero, size: target.size)
            mask.position = CGPoint(x: target.midX, y: target.midY)
            mask.cornerRadius = corner
            mask.add(g, forKey: "shrink")
            DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
                ctx.completeTransition(!ctx.transitionWasCancelled)
            }
        } else {
            ctx.completeTransition(false)
        }
    }
}

// MARK: - 详情页版头（完全照现有歌手页的配方：满幅照片 + 溶进主色的渐变 + 主色铺底）

final class V1TransparentNav: V1ThresholdNav, UINavigationControllerDelegate {
    private var appeared = false

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        // 系统 pop 手势由 V1ThresholdNav 统一关掉，改用带阈值的左缘手势
        setNavigationBarHidden(false, animated: false)
        navigationBar.tintColor = .white
        navigationBar.topItem?.backButtonDisplayMode = .minimal
        let ap = UINavigationBarAppearance()
        ap.configureWithTransparentBackground()
        ap.titleTextAttributes = [.foregroundColor: UIColor.white]
        navigationBar.standardAppearance = ap
        navigationBar.scrollEdgeAppearance = ap
        navigationBar.compactAppearance = ap
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        appeared = true
    }



    /// 系统返回键把页面 pop 回透明宿主时，整个模态要一起收起（否则会停在空白页，看起来像「点啥都没反应」）
    func navigationController(_ navigationController: UINavigationController,
                              didShow viewController: UIViewController, animated: Bool) {
        guard appeared,
              viewController === navigationController.viewControllers.first,
              presentingViewController != nil else { return }
        navigationController.dismiss(animated: true)
    }
}

// MARK: - 「你可能也喜欢」卡片（封面 + 名称 + 艺人，自带布局，不靠外部算 frame）

final class V1RelatedCard: UIControl {
    private let iv = UIImageView()
    private let name = UILabel()
    private let artist = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 148).isActive = true
        heightAnchor.constraint(equalToConstant: 196).isActive = true

        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.layer.cornerRadius = 8
        iv.layer.cornerCurve = .continuous
        iv.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        iv.isUserInteractionEnabled = false
        addSubview(iv)

        name.font = .systemFont(ofSize: 14)
        name.textColor = .white
        name.lineBreakMode = .byTruncatingTail
        name.numberOfLines = 1
        name.isUserInteractionEnabled = false
        addSubview(name)

        artist.font = .systemFont(ofSize: 12)
        artist.textColor = UIColor.white.withAlphaComponent(0.55)
        artist.lineBreakMode = .byTruncatingTail
        artist.numberOfLines = 1
        artist.isUserInteractionEnabled = false
        addSubview(artist)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, subtitle: String, pic: String) {
        name.text = title
        artist.text = subtitle
        if !pic.isEmpty { V1ImageCache.shared.load(pic, into: iv) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        iv.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.width)
        name.frame = CGRect(x: 0, y: bounds.width + 6, width: bounds.width, height: 18)
        artist.frame = CGRect(x: 0, y: bounds.width + 25, width: bounds.width, height: 16)
    }
}

extension V1PlaylistDetailController {
    /// 压暗到亮度 ≤0.32，色相保留，保证白字可读
    static func dim(_ c: UIColor) -> UIColor {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if c.getHue(&h, saturation: &s, brightness: &b, alpha: &a) {
            return UIColor(hue: h, saturation: max(s, 0.22), brightness: min(b, 0.32), alpha: 1)
        }
        return c
    }
}

// MARK: - ===== 原型（仅调试：-v1-containerproto）统一容器 collapsed/expanded =====
// 说明：此段只用于验证架构，不接入正式 open(item:from:)，不改动 V1PlaylistDetailController。

final class V1ProtoPlaylistContainer: UIView {
    let cover = UIImageView()
    let title = UILabel()
    let artist = UILabel()
    let reason = UILabel()
    let playBtn = UIButton(type: .system)
    private let scroll = UIScrollView()
    private let list = UIStackView()
    private(set) var expanded = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = UIColor(white: 0.12, alpha: 1)

        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        addSubview(cover)

        title.font = .systemFont(ofSize: 25, weight: .bold)
        title.textColor = .white
        title.numberOfLines = 2
        addSubview(title)

        artist.font = .systemFont(ofSize: 17)
        artist.textColor = UIColor.white.withAlphaComponent(0.75)
        addSubview(artist)

        reason.font = .systemFont(ofSize: 15)
        reason.textColor = UIColor.white.withAlphaComponent(0.66)
        addSubview(reason)

        playBtn.setTitle("▶  播放", for: .normal)
        playBtn.setTitleColor(.black, for: .normal)
        playBtn.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        playBtn.backgroundColor = .white
        playBtn.layer.cornerRadius = 23
        playBtn.alpha = 0
        addSubview(playBtn)

        scroll.alpha = 0
        scroll.showsVerticalScrollIndicator = false
        addSubview(scroll)
        list.axis = .vertical
        list.spacing = 0
        scroll.addSubview(list)
        for i in 0..<12 {
            let row = UILabel()
            row.text = "    第 \(i + 1) 首 · 歌曲标题"
            row.font = .systemFont(ofSize: 16)
            row.textColor = .white
            row.backgroundColor = UIColor.white.withAlphaComponent(i % 2 == 0 ? 0.04 : 0.02)
            row.heightAnchor.constraint(equalToConstant: 64).isActive = true
            list.addArrangedSubview(row)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func apply(expanded: Bool, in bounds: CGRect, animated: Bool) {
        self.expanded = expanded
        let block = {
            if expanded {
                self.frame = bounds
                self.layer.cornerRadius = 0
                let w = bounds.width
                self.cover.frame = CGRect(x: 0, y: 0, width: w, height: w)
                self.title.font = .systemFont(ofSize: 28, weight: .bold)
                self.title.frame = CGRect(x: 20, y: w - 150, width: w - 40, height: 40)
                self.artist.font = .systemFont(ofSize: 15)
                self.artist.frame = CGRect(x: 20, y: w - 104, width: w - 40, height: 22)
                self.reason.alpha = 0
                self.playBtn.alpha = 1
                self.playBtn.frame = CGRect(x: (w - 164) / 2, y: w - 70, width: 164, height: 46)
                self.scroll.alpha = 1
                self.scroll.frame = CGRect(x: 0, y: w + 12, width: w, height: bounds.height - w - 12)
                self.list.frame = CGRect(x: 0, y: 0, width: w, height: 64 * 12)
                self.scroll.contentSize = CGSize(width: w, height: 64 * 12 + 40)
            } else {
                self.frame = bounds
                self.layer.cornerRadius = 14
                let w = bounds.width
                self.cover.frame = CGRect(x: 0, y: 0, width: w, height: bounds.height)
                self.title.font = .systemFont(ofSize: 25, weight: .bold)
                self.title.frame = CGRect(x: 14, y: bounds.height - 74, width: w - 28, height: 30)
                self.artist.font = .systemFont(ofSize: 17)
                self.artist.frame = CGRect(x: 14, y: bounds.height - 40, width: w - 28, height: 22)
                self.reason.alpha = 1
                self.reason.frame = CGRect(x: 14, y: bounds.height - 100, width: w - 28, height: 20)
                self.playBtn.alpha = 0
                self.scroll.alpha = 0
            }
        }
        if animated {
            UIView.animate(withDuration: 0.5, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0) {
                block()
            }
        } else { block() }
    }
}

final class V1ContainerProbeController: UIViewController {
    private let container = V1ProtoPlaylistContainer()
    private let idLabel = UILabel()
    private var expanded = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        container.layer.cornerRadius = 14
        container.layer.cornerCurve = .continuous
        view.addSubview(container)

        container.cover.backgroundColor = UIColor(white: 0.3, alpha: 1)
        container.title.text = "周杰伦精选"
        container.artist.text = "周杰伦"
        container.reason.text = "你常听 周杰伦 的作品"
        if let u = URL(string: "https://imge.kugou.com/stdmusic/240/39864506.jpg") {
            V1ImageCache.shared.load(u.absoluteString, into: container.cover)
        }
        idLabel.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        idLabel.textColor = UIColor.white.withAlphaComponent(0.5)
        idLabel.numberOfLines = 2
        view.addSubview(idLabel)

        let tap = UITapGestureRecognizer(target: self, action: #selector(toggle))
        container.addGestureRecognizer(tap)
        container.isUserInteractionEnabled = true
        apply(animated: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.toggle() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { self.toggle() }
    }

    private func apply(animated: Bool) {
        let cardRect = CGRect(x: 20, y: view.safeAreaInsets.top + 120,
                              width: view.bounds.width - 40, height: 315)
        container.apply(expanded: expanded, in: expanded ? view.bounds : cardRect, animated: animated)
        idLabel.text = "同一实例 → cover:\(String(describing: ObjectIdentifier(container.cover).hashValue)) title:\(String(describing: ObjectIdentifier(container.title).hashValue)) artist:\(String(describing: ObjectIdentifier(container.artist).hashValue))"
        idLabel.frame = CGRect(x: 12, y: view.bounds.height - 80, width: view.bounds.width - 24, height: 40)
        view.bringSubviewToFront(idLabel)
    }

    @objc private func toggle() {
        expanded.toggle()
        apply(animated: true)
    }
}

// MARK: - ===== R4 原型：真实卡片摘取 → 提升到 homeNav.view → 展开 → 还原（仅 -v1-liftproto） =====

final class V1LiftProbe {
    static let shared = V1LiftProbe()
    private var started = false
    private var holding: UIView?
    private var card: ShelfHeroCard?
    private var host: UIView?
    private var savedParent: UIView?
    private var savedFrameInParent: CGRect = .zero
    private var savedOffset: CGPoint = .zero
    private var saved: [(v: UIView, parent: UIView, frame: CGRect, center: CGPoint, transform: CGAffineTransform)] = []
    private let log = UILabel()

    @discardableResult
    func startIfPossible(from shelf: V1ShelfProtoController) -> Bool {
        guard !started, firstCard(in: shelf.view) != nil else { return false }
        start(from: shelf)
        return true
    }

    func start(from shelf: V1ShelfProtoController) {
        guard let card = firstCard(in: shelf.view) else { NSLog("[lift] card not found"); return }
        guard let host = shelf.navigationController?.view ?? shelf.view.window else { NSLog("[lift] no host"); return }
        self.card = card; self.host = host
        NSLog("[lift] host=\(type(of: host)) id=\(ObjectIdentifier(host).hashValue)")

        let v = card.protoViews
        // 2) 摘取前逐个记录
        saved = [(v.cover, v.cover.superview ?? card, v.cover.frame, v.cover.center, v.cover.transform),
                 (v.title, v.title.superview ?? card, v.title.frame, v.title.center, v.title.transform),
                 (v.artist, v.artist.superview ?? card, v.artist.frame, v.artist.center, v.artist.transform),
                 (v.reason, v.reason.superview ?? card, v.reason.frame, v.reason.center, v.reason.transform)]
        for (i, r) in saved.enumerated() {
            NSLog("[lift] before[\(i)] view=\(type(of: r.v)) id=\(ObjectIdentifier(r.v).hashValue) parent=\(type(of: r.parent)) frame=\(r.frame) center=\(r.center)")
        }
        savedParent = v.cover.superview
        savedFrameInParent = card.frame
        savedOffset = scrollOffset(of: card) ?? .zero
        NSLog("[lift] card frame(in parent)=\(card.frame) scrollOffset=\(savedOffset)")

        // 1) 以 host 为参照计算卡片矩形（不再混用 shelf.view）
        let cardInHost = card.convert(card.bounds, to: host)
        NSLog("[lift] card rect in host=\(cardInHost)")

        // 5) 建容器，背景沿用卡片的底板视觉（卡片自身背景/圆角/裁剪）
        let h = UIView(frame: cardInHost)
        h.backgroundColor = card.backgroundColor ?? UIColor(white: 0.15, alpha: 1)
        h.layer.cornerRadius = card.layer.cornerRadius
        h.layer.cornerCurve = .continuous
        h.clipsToBounds = true
        host.addSubview(h)
        holding = h
        NSLog("[lift] holding id=\(ObjectIdentifier(h).hashValue) frame=\(h.frame) bg=\(String(describing: h.backgroundColor))")

        // 4) 摘取：先移到 holding，再按 holding 坐标重排；随后隐藏源卡片，保证只有一份绘制
        for r in saved { r.v.removeFromSuperview() }
        for r in saved { h.addSubview(r.v) }
        card.isHidden = true

        // 5) 布局同步（不等下一帧）
        layoutCollapsed()
        h.layoutIfNeeded()
        card.setNeedsLayout()

        log.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
        log.textColor = .white
        log.numberOfLines = 3
        log.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        host.addSubview(log)
        log.frame = CGRect(x: 8, y: host.bounds.height - 74, width: host.bounds.width - 16, height: 42)
        log.text = "cover:\(ObjectIdentifier(v.cover).hashValue) title:\(ObjectIdentifier(v.title).hashValue) artist:\(ObjectIdentifier(v.artist).hashValue) holding:\(ObjectIdentifier(h).hashValue)"

        started = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in self?.expand() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in self?.collapse() }
    }

    private func firstCard(in v: UIView) -> ShelfHeroCard? {
        for sub in v.subviews {
            if let c = sub as? ShelfHeroCard { return c }
            if let c = firstCard(in: sub) { return c }
        }
        return nil
    }

    private func scrollOffset(of view: UIView) -> CGPoint? {
        var p: UIView? = view.superview
        while let v = p {
            if let s = v as? UIScrollView { return s.contentOffset }
            p = v.superview
        }
        return nil
    }

    private func layoutCollapsed() {
        guard let h = holding, let v = card?.protoViews else { return }
        let w = h.bounds.width, hh = h.bounds.height
        v.cover.frame = CGRect(x: 0, y: 0, width: w, height: hh)
        v.title.font = .systemFont(ofSize: 25, weight: .bold)
        v.title.frame = CGRect(x: 14, y: hh - 74, width: w - 28, height: 30)
        v.artist.font = .systemFont(ofSize: 17)
        v.artist.frame = CGRect(x: 14, y: hh - 40, width: w - 28, height: 22)
        v.reason.frame = CGRect(x: 14, y: hh - 100, width: w - 28, height: 20)
        v.reason.alpha = 1
    }

    private func expand() {
        guard let h = holding, let v = card?.protoViews else { NSLog("[lift] expand skipped: holding nil"); return }
        NSLog("[lift] expand enter holding=\(ObjectIdentifier(h).hashValue) superview=\(String(describing: h.superview.map { type(of: $0) }))")
        let target = h.superview?.bounds ?? UIScreen.main.bounds
        UIView.animate(withDuration: 0.5, delay: 0, options: [.curveEaseInOut]) {
            h.frame = target
            h.layer.cornerRadius = 0
            let w = target.width
            v.cover.frame = CGRect(x: 0, y: 0, width: w, height: w)
            v.title.font = .systemFont(ofSize: 28, weight: .bold)
            v.title.frame = CGRect(x: 20, y: w - 150, width: w - 40, height: 40)
            v.artist.font = .systemFont(ofSize: 15)
            v.artist.frame = CGRect(x: 20, y: w - 104, width: w - 40, height: 22)
            v.reason.alpha = 0
        } completion: { done in
            NSLog("[lift] expand completion done=\(done) holding=\(ObjectIdentifier(h).hashValue)")
        }
    }

    private func collapse() {
        guard let h = holding, let v = card?.protoViews else { NSLog("[lift] collapse skipped: holding nil"); return }
        NSLog("[lift] collapse enter holding=\(ObjectIdentifier(h).hashValue)")
        let back = h.superview.map { cardRectInHost($0) } ?? .zero
        UIView.animate(withDuration: 0.45, delay: 0, options: [.curveEaseInOut]) {
            h.frame = back
            h.layer.cornerRadius = self.card?.layer.cornerRadius ?? 14
            self.layoutCollapsed()
        } completion: { done in
            NSLog("[lift] collapse completion done=\(done)")
            self.restore(v)
        }
    }

    private func cardRectInHost(_ host: UIView) -> CGRect {
        guard let card else { return .zero }
        return card.convert(card.bounds, to: host)
    }

    private func restore(_ v: (cover: UIView, title: UILabel, artist: UILabel, reason: UILabel)) {
        NSLog("[lift] restore begin")
        for r in saved { r.v.removeFromSuperview() }
        for r in saved {
            r.parent.addSubview(r.v)
            r.v.frame = r.frame
            r.v.center = r.center
            r.v.transform = r.transform
        }
        card?.isHidden = false
        card?.setNeedsLayout(); card?.layoutIfNeeded()
        holding?.removeFromSuperview(); holding = nil
        log.removeFromSuperview()
        if let c = card, let s = scrollOffset(of: c) {
            NSLog("[lift] restore scrollOffset now=\(s)")
        }
        NSLog("[lift] restore end")
    }
}


// MARK: - 卡片页的系统导航栏宿主（和歌手页一样用真 UINavigationBar，拿到官方玻璃 + 菜单形变）

final class V1CardPageHostVC: UIViewController {
    var onBack: (() -> Void)?
    var onShare: (() -> Void)?
    var onLibrary: (() -> Void)?
    var onRemoveLibrary: (() -> Void)?
    var onCopy: (() -> Void)?
    var onFav: (() -> Void)?
    var onDownload: (() -> Void)?
    private(set) var inLibrary = false
    var playlistId: String = ""
    private var moreItem: UIBarButtonItem?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        navigationItem.hidesBackButton = true
        navigationItem.title = ""

        let back = UIBarButtonItem(image: UIImage(systemName: "chevron.backward"),
                                   style: .plain, target: self, action: #selector(tapBack))
        navigationItem.leftBarButtonItem = back

        let share = UIBarButtonItem(image: UIImage(systemName: "square.and.arrow.up"),
                                    style: .plain, target: self, action: #selector(tapShare))
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), style: .plain, target: nil, action: nil)
        navigationItem.rightBarButtonItems = [more, share]
        moreItem = more
        rebuildMenu()
    }

    /// 资料库状态变化时重建菜单：已在库里 → 底部是「从资料库删除」
    func setInLibrary(_ v: Bool) {
        inLibrary = v
        rebuildMenu()
    }

    /// 外部（加库/喜爱/删除后）强制刷新菜单
    func rebuildMenuNow() { rebuildMenu() }

    private func rebuildMenu() {
        var items: [UIMenuElement] = []
        // 视觉上菜单是自下而上排的：数组第一个 = 最底部
        if inLibrary {
            items.append(UIAction(title: "从资料库删除", image: UIImage(systemName: "trash"),
                                  attributes: .destructive) { [weak self] _ in
                self?.onRemoveLibrary?()
            })
        }
        items.append(UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
            self?.onShare?()
        })
        if !inLibrary {
            items.append(UIAction(title: "加入资料库", image: UIImage(systemName: "plus")) { [weak self] _ in
                self?.onLibrary?()
            })
        }
        let favOn = !playlistId.isEmpty
            && LibraryStore.shared.containsFavoriteItem(kind: "playlist", id: playlistId)
        items.append(UIAction(title: favOn ? "取消喜爱" : "喜爱",
                              image: UIImage(systemName: favOn ? "heart.slash" : "heart")) { [weak self] _ in
            self?.onFav?()
        })
        items.append(UIAction(title: "下载", image: UIImage(systemName: "arrow.down.circle")) { [weak self] _ in
            self?.onDownload?()
        })
        items.append(UIAction(title: "复制名称", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            self?.onCopy?()
        })
        moreItem?.menu = UIMenu(children: items)
    }

    @objc private func tapBack() { onBack?() }
    @objc private func tapShare() { onShare?() }
}

// MARK: - 原卡片残影：跟着容器尺寸变，封面 aspectFill 重新裁切（不是拉伸的截图）

final class V1CardGhostView: UIView {
    private let iv = UIImageView()
    private let scrim = CAGradientLayer()
    private let title = UILabel()
    private let sub = UILabel()
    private let cornerMask = CAShapeLayer()
    private var topRadius: CGFloat = 14
    private var bottomRadius: CGFloat = 14

    init(image: UIImage?, titleText: String, subText: String) {
        super.init(frame: .zero)
        clipsToBounds = true
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.image = image
        addSubview(iv)
        // 残影只保留封面图：标题/副标题/压暗层都不加，否则展开过程中会多出一层文字叠加
        _ = titleText
        _ = subText
    }
    required init?(coder: NSCoder) { fatalError() }

    /// 底部那层黑色渐变压暗（卡片上的 scrim）；展开一开始就要化掉，否则会看到一条黑色残影
    func setScrimAlpha(_ a: CGFloat) {
        scrim.opacity = Float(max(0, min(1, a)))
    }

    /// 上圆角跟容器，下圆角保持卡片原本的小圆角
    func setCornerRadii(top: CGFloat, bottom: CGFloat) {
        topRadius = max(0, top)
        bottomRadius = max(0, bottom)
        if layer.mask !== cornerMask {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.mask = cornerMask
            CATransaction.commit()
        }
        setNeedsLayout()
    }

    static func roundedPath(rect: CGRect, top: CGFloat, bottom: CGFloat) -> CGPath {
        let t = min(top, min(rect.width, rect.height) / 2)
        let b = min(bottom, min(rect.width, rect.height) / 2)
        let p = UIBezierPath()
        p.move(to: CGPoint(x: rect.minX + t, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - t, y: rect.minY))
        p.addArc(withCenter: CGPoint(x: rect.maxX - t, y: rect.minY + t), radius: t,
                 startAngle: -.pi / 2, endAngle: 0, clockwise: true)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - b))
        p.addArc(withCenter: CGPoint(x: rect.maxX - b, y: rect.maxY - b), radius: b,
                 startAngle: 0, endAngle: .pi / 2, clockwise: true)
        p.addLine(to: CGPoint(x: rect.minX + b, y: rect.maxY))
        p.addArc(withCenter: CGPoint(x: rect.minX + b, y: rect.maxY - b), radius: b,
                 startAngle: .pi / 2, endAngle: .pi, clockwise: true)
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + t))
        p.addArc(withCenter: CGPoint(x: rect.minX + t, y: rect.minY + t), radius: t,
                 startAngle: .pi, endAngle: 3 * .pi / 2, clockwise: true)
        p.close()
        return p.cgPath
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width, h = bounds.height
        guard w > 1, h > 1 else { return }
        let s = h / 348          // 卡片原始高度
        iv.frame = bounds
        scrim.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cornerMask.frame = CGRect(origin: .zero, size: bounds.size)
        cornerMask.path = Self.roundedPath(rect: bounds, top: topRadius, bottom: bottomRadius)
        CATransaction.commit()
        title.font = .systemFont(ofSize: max(9, 25 * s), weight: .bold)
        sub.font = .systemFont(ofSize: max(8, 17 * s))
        let side = 14 * (w / 261)
        title.frame = CGRect(x: side, y: h - 66 * s, width: w - side * 2, height: 28 * s)
        sub.frame = CGRect(x: side, y: h - 34 * s, width: w - side * 2, height: 20 * s)
    }
}

// MARK: - ===== R4-P5 原型：原始卡片本体展开（仅 -v1-bodyproto，不接正式流程） =====

final class V1CardBodyProbe {
    static let shared = V1CardBodyProbe()
    /// 正在演（true 时不再摘卡；收回结束后复位，允许再次触发）
    private var running = false
    /// 自动演示时 3 秒后自动收回；用户点击打开的不会自己收回
    var autoCollapse = true
    private weak var shelf: V1ShelfProtoController?
    private weak var card: ShelfHeroCard?
    private weak var row: UIView?
    private var index = 0
    private var savedFrameInRow: CGRect = .zero
    private var savedOffset: CGPoint = .zero
    private var host: UIView?

    // 逐帧驱动的形变动画（用 CADisplayLink，而不是 UIView.animate：
    // UIView.animate 只会插值外壳，子视图按最终 bounds 一次性跳版，视觉上就是「一开头就跳过去」）
    private var ticker: CADisplayLink?
    private var animFrom: CGRect = .zero
    private var animTo: CGRect = .zero
    private var animStart: CFTimeInterval = 0
    private var animDur: Double = 0.5
    /// 取证时可用 -v1-morphdur=2.0 放慢整段展开（不传就是 0.5s）
    private var morphDuration: Double = {
        if let a = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-v1-morphdur=") }),
           let d = Double(a.replacingOccurrences(of: "-v1-morphdur=", with: "")), d > 0.1, d < 10 {
            return d
        }
        return 0.34      // 默认展开/收起时长
    }()
    private var animForward = true
    private var animDone: (() -> Void)?
    private var tickCount = 0
    /// 原卡片的「放大并淡出」残影，盖在容器上面
    private weak var ghost: UIView?
    private var ghostFadeStarted = false
    /// 正在收起（防止重复触发，导致连续收两次）
    private var collapsing = false

    private func animateFrame(from: CGRect, to: CGRect, forward: Bool,
                              duration: Double, completion: @escaping () -> Void) {
        ticker?.invalidate()
        animFrom = from; animTo = to
        animForward = forward
        animDur = duration
        animDone = completion
        animStart = CACurrentMediaTime()
        tickCount = 0
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        ticker = l
        tick()
    }

    @objc private func tick() {
        guard let card else { ticker?.invalidate(); ticker = nil; return }
        tickCount += 1
        let t = min(1, max(0, (CACurrentMediaTime() - animStart) / animDur))
        // 速度曲线连续：e = 1-(1-t)^4，速度 = 4(1-t)³，起步更快、平滑衰减到 0
        let e = CGFloat(1 - pow(1 - t, 4.0))
        card.frame = CGRect(x: animFrom.minX + (animTo.minX - animFrom.minX) * e,
                            y: animFrom.minY + (animTo.minY - animFrom.minY) * e,
                            width: animFrom.width + (animTo.width - animFrom.width) * e,
                            height: animFrom.height + (animTo.height - animFrom.height) * e)
        card.morphProgress = animForward ? e : 1 - e
        card.morphDirection = animForward ? 1 : -1
        // 先算这一帧的圆角，残影和容器用同一个值
        let cornerT = min(1, e / 0.6)
        // 收起：起头还是满屏（圆角 0，不然四角会露出底下的黑），离屏之后才圆起来
        let collapseR: CGFloat = {
            if e < 0.18 { return ShelfToken.screenCorner * (e / 0.18) }
            return ShelfToken.screenCorner + (ShelfToken.radiusLarge - ShelfToken.screenCorner) * min(1, (e - 0.18) / 0.52)
        }()
        card.layer.cornerRadius = animForward
            ? ShelfToken.radiusLarge + (ShelfToken.screenCorner - ShelfToken.radiusLarge) * cornerT
            : collapseR
        card.cardCornerRadiusForMorph = card.layer.cornerRadius
        if let ghost, !animForward {
            // 收起是展开的镜像：封面块从「正方形」收回「卡片原高」
            let gw = card.frame.width
            let gh = savedFrameInRow.height + (gw - savedFrameInRow.height) * (1 - e)
            ghost.frame = CGRect(x: card.frame.minX, y: card.frame.minY, width: gw, height: gh)
            ghost.layer.cornerRadius = card.layer.cornerRadius
            ghost.layer.cornerCurve = .continuous
            ghost.clipsToBounds = true
            // 淡入：0.30→0.65 浮现（镜像展开时的淡出）
            let t0: CGFloat = 0.30, t1: CGFloat = 0.65
            ghost.alpha = e <= t0 ? 0 : (e >= t1 ? 1 : (e - t0) / (t1 - t0))
        }
        if let ghost, animForward {
            // 残影：宽度跟容器，高度从卡片原高逐渐收到「正方形」（和容器封面的方块重合），
            // 这样它只盖住封面区，不会在整页上留一层大残影
            ghost.transform = .identity
            let gw = card.frame.width
            let gh = savedFrameInRow.height + (gw - savedFrameInRow.height) * e
            ghost.frame = CGRect(x: card.frame.minX, y: card.frame.minY, width: gw, height: gh)
            ghost.layer.cornerRadius = card.layer.cornerRadius
            ghost.layer.cornerCurve = .continuous
            ghost.layer.mask = nil
            ghost.clipsToBounds = true
            ghost.setNeedsLayout()
            ghost.layoutIfNeeded()
            if let inner = ghost.subviews.first {
                inner.layer.cornerRadius = card.layer.cornerRadius
                inner.layer.cornerCurve = .continuous
                inner.clipsToBounds = true
            }
            // 淡出交给 Core Animation（渲染线程跑，掉帧也不会变成「一下撤掉」）
            if e >= 0.40, !ghostFadeStarted {
                ghostFadeStarted = true
                let fading = ghost
                UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
                    fading.alpha = 0
                } completion: { _ in
                    fading.removeFromSuperview()
                }
            }
            // 卡片底部那层黑色压暗（scrim）在开头 20% 就化掉，避免容器上留一条黑色残影
            if let g = ghost as? V1CardGhostView {
                g.setScrimAlpha(1 - e / 0.20)
            }
        }
        card.layoutIfNeeded()
        if ProcessInfo.processInfo.arguments.contains("-v1-framecap") {
            NSLog("[body] tick e=\(String(format: "%.2f", e)) frame=\(card.frame) bounds=\(card.bounds)")
        }
        captureIfNeeded(e)
        if t >= 1 {
            ticker?.invalidate()
            ticker = nil
            let done = animDone
            animDone = nil
            done?()
        }
    }

    /// 用户点卡片：展开；已经在展开同一张卡时再点 = 收回
    @discardableResult
    func userTap(card: ShelfHeroCard, shelf: V1ShelfProtoController) -> Bool {
        if running {
            // 展开中/已展开：再点卡片不再收起（误触会导致「自动收起」），收起只走返回按钮
            return true
        }
        autoCollapse = false                        // 用户打开的页面不自动收
        guard begin(card: card, shelf: shelf) else { return true }
        return true
    }

    @discardableResult
    func startIfPossible(from shelf: V1ShelfProtoController) -> Bool {
        // 只用「本来就完整显示在屏幕里」的卡：不为了演示去滚动列表，
        // 否则卡片会被补到贴着屏幕边缘，展开时那条边一上来就没有路程了
        guard !running, !collapsing, let card = firstVisibleCard(in: shelf.view) else { return false }
        autoCollapse = true                         // 自动演示才 3 秒后自己收
        // host 用主页自己的 view：卡片只活在标签页内容层里，
        // 层级天然在底栏 / 迷你条之下（放 window 上就会盖住它们，用户明确要求不能这样）
        _ = begin(card: card, shelf: shelf)
        return true
    }

    @discardableResult
    private func begin(card: ShelfHeroCard, shelf: V1ShelfProtoController) -> Bool {
        guard let hostView = shelf.view, hostView.window != nil else { return false }
        running = true
        self.shelf = shelf
        self.card = card
        self.row = card.superview
        self.index = card.superview?.subviews.firstIndex(of: card) ?? 0
        self.savedFrameInRow = card.frame
        self.host = hostView
        self.savedOffset = (card.superview as? UIScrollView)?.contentOffset ?? .zero
        let rect = card.convert(card.bounds, to: hostView)
        NSLog("[body] card id=\(ObjectIdentifier(card).hashValue) parent=\(String(describing: card.superview.map { type(of: $0) })) frameInRow=\(savedFrameInRow) index=\(index) offset=\(savedOffset)")
        NSLog("[body] rectInHost=\(rect) host=\(type(of: hostView)) id=\(ObjectIdentifier(hostView).hashValue)")

        let pv = card.protoViews
        let ghostView = V1CardGhostView(image: (pv.cover as? UIImageView)?.image,
                                        titleText: pv.title.text ?? "",
                                        subText: pv.artist.text ?? "")
        card.removeFromSuperview()
        hostView.addSubview(card)
        card.frame = rect
        ghostView.frame = rect
        ghostView.isUserInteractionEnabled = false
        hostView.addSubview(ghostView)          // 盖在容器上面
        self.ghost = ghostView
        NSLog("[body] after reparent: sameId=\(ObjectIdentifier(card).hashValue) frame=\(card.frame) ghost=\(ghostView != nil)")

        card.layer.cornerRadius = ShelfToken.radiusLarge
        card.layer.cornerCurve = .continuous
        card.trackBottomInset = max(12, shelf.view.safeAreaInsets.bottom) + 12
        card.remotePlaylistId = shelf.cardItems[ObjectIdentifier(card)]?.id ?? ""
        ghostFadeStarted = false
        card.onCollapse = { [weak self] in self?.collapse() }
        card.onPlayAt = { [weak shelf, weak card] i in
            guard let shelf, let card, !card.tracks.isEmpty else { return }
            let q = card.tracks.map { V1SongNorm.norm($0) }
            let idx = min(max(0, i), q.count - 1)
            V1PendingSong.shared.queue = q
            V1PendingSong.shared.song = q[idx]
            V1Nav.rootTab(from: shelf)?.playPendingInBackground()
        }
        card.onShufflePlay = { [weak shelf, weak card] in
            guard let shelf, let card, !card.tracks.isEmpty else { return }
            var q = card.tracks.map { V1SongNorm.norm($0) }
            q.shuffle()
            V1PendingSong.shared.queue = q
            V1PendingSong.shared.song = q.first
            V1Nav.rootTab(from: shelf)?.playPendingInBackground()
            V1Toast.show("随机播放")
        }
        card.onAddToLibrary = { [weak card, weak shelf] in
            guard let card, let shelf, !card.tracks.isEmpty else { return }
            let item = shelf.cardItems[ObjectIdentifier(card)]
            let r = LibraryStore.shared.addPlaylist(remoteId: item?.id ?? "",
                                                    name: item?.title ?? (card.protoViews.title.text ?? "歌单"),
                                                    songs: card.tracks.map { V1SongNorm.norm($0) },
                                                    cover: "")
            NSLog("[lib] addPlaylist existed=\(r.existed) added=\(r.added) plId=\(r.plId)")
            V1Toast.show(r.existed ? "已加入资料库（新增 \(r.added) 首）" : "已加入资料库 \(r.added) 首")
            // 页面上的加号加库之后，顶栏菜单也要跟着变成「从资料库删除」
            (self.navHostVC?.topViewController as? V1CardPageHostVC)?.setInLibrary(true)
        }
        card.onDownloadAll = { [weak card] in
            guard let card, !card.tracks.isEmpty else { return }
            let payload: [[String: Any]] = card.tracks.map {
                ["provider": $0["provider"] ?? "kg", "quality": v1QualityPref(), "song": $0]
            }
            let r = DownloadQueue.shared.add(payload)
            let added = (r["added"] as? Int) ?? 0
            V1Toast.show(added > 0 ? "已加入下载队列 \(added) 首" : "都已在下载队列里")
        }
        loadTracksIfNeeded(for: card, shelf: shelf)
        cycleCount += 1
        capturedAt.removeAll()
        card.beginMorph()                 // 记下首页卡片这套布局，后面从这里连续插值
        card.layoutIfNeeded()
        NSLog("[body] expand start rect=\(rect) target=\(hostView.bounds) morph=0")
        animateFrame(from: rect, to: hostView.bounds, forward: true, duration: morphDuration) { [weak self] in
            card.frame = hostView.bounds
            card.layer.cornerRadius = 0
            card.morphProgress = -1
            card.isExpanded = true
            card.coverFeathered = true
            card.layoutIfNeeded()
            self?.ghost?.removeFromSuperview()
            self?.ghost = nil
            card.enterPageMode()
            self?.installSystemNav(shelf: shelf)
            if ProcessInfo.processInfo.arguments.contains("-v1-tapadd") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { card.debugTapAdd() }
            }
            if ProcessInfo.processInfo.arguments.contains("-v1-tapmore") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { card.debugTapRowMore() }
            }             // 到位后切成整页可滚（上滑隐藏封面）
            if ProcessInfo.processInfo.arguments.contains("-v1-pagescroll") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { card.debugScrollPage(320) }
            }
            if ProcessInfo.processInfo.arguments.contains("-v1-pageback") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { card.onCollapse?() }
            }
            NSLog("[body] expand done frames=\(self?.tickCount ?? 0) frame=\(card.frame)")
            if self?.autoCollapse == true {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in self?.collapse() }
            }
        }
        return true
    }

    /// 展开态要放真实内容：这个卡对应歌单的真实曲目
    private func loadTracksIfNeeded(for card: ShelfHeroCard, shelf: V1ShelfProtoController) {
        guard let item = shelf.cardItems[ObjectIdentifier(card)] else {
            NSLog("[body] no item for card, skip tracks")
            return
        }
        Task { @MainActor in
            var out: [[String: Any]] = []
            if !item.id.isEmpty {
                if item.kind == .album {
                    let d = await KugouService.shared.albumFull(id: item.id)
                    out = (d["songs"] as? [[String: Any]]) ?? []
                } else if item.id.hasPrefix("rank:") {
                    out = await KugouService.shared.rankSongs(rankId: String(item.id.dropFirst(5)), limit: 30)
                } else {
                    out = await KugouService.shared.specialSongs(id: item.id, limit: 30)
                }
            }
            if out.isEmpty { out = await KugouService.shared.search(keyword: item.title, page: 1, limit: 30) }
            let norm = out.map { V1SongNorm.norm($0) }
            NSLog("[body] tracks loaded=\(norm.count) for \(item.title)")
            card.remotePlaylistId = item.id
            // 老数据修复：歌单已经在资料库，但它的歌可能还没被连带收进收藏 → 这里补一次（幂等）
            if !item.id.isEmpty, LibraryStore.shared.containsPlaylist(remoteId: item.id) {
                _ = LibraryStore.shared.addPlaylist(remoteId: item.id, name: item.title, songs: norm)
            }
            card.setTrackList(norm)
        }
    }

    private func collapse() {
        guard !collapsing else { return }
        guard let card, let host else { running = false; return }
        collapsing = true
        ghost?.removeFromSuperview()
        ghost = nil
        let back = cardRectInRow(host: host)
        // 面板/顶栏淡出和反向形变同时开始（不要先空等 0.13s，那样收起会「顿一下」）
        card.fadeChromeOut()
        beginCollapse(to: back)
        return
    }

    // MARK: 系统导航栏（和歌手页一样：真 UINavigationBar + UIBarButtonItem）

    private weak var navHostVC: UINavigationController?

    private func installSystemNav(shelf: V1ShelfProtoController) {
        guard navHostVC == nil else { return }
        let page = V1CardPageHostVC()
        page.onBack = { [weak self] in self?.collapse() }
        page.onShare = { [weak self] in self?.shareCurrent() }
        page.onLibrary = { [weak self, weak page] in
            guard let self, let card = self.card, let shelf = self.shelf,
                  let item = shelf.cardItems[ObjectIdentifier(card)] else { return }
            let r = LibraryStore.shared.addPlaylist(remoteId: item.id, name: item.title,
                                                    songs: card.tracks.map { V1SongNorm.norm($0) })
            NSLog("[lib] addPlaylist existed=\(r.existed) added=\(r.added)")
            V1Toast.show("已加入资料库")
            page?.setInLibrary(true)
            card.syncLibraryState()
        }
        page.onRemoveLibrary = { [weak self, weak page] in
            guard let self, let card = self.card, let shelf = self.shelf,
                  let item = shelf.cardItems[ObjectIdentifier(card)],
                  let vc = self.navHostVC?.topViewController else { return }
            // 和 AM 一样先弹确认
            let a = UIAlertController(title: nil,
                                      message: "确定要从资料库删除这张专辑吗？这也会将歌曲从你喜爱的项目和制作的所有播放列表移除。",
                                      preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "从资料库删除", style: .destructive) { _ in
                _ = LibraryStore.shared.removePlaylist(remoteId: item.id)
                V1Toast.show("已从资料库删除")
                page?.setInLibrary(false)
                card.syncLibraryState(forceRemove: true)
            })
            a.addAction(UIAlertAction(title: "取消", style: .cancel))
            // 先让菜单收起动效走完，再弹确认，避免两套动画打架（菜单形变约 0.25s）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak vc] in
                vc?.present(a, animated: true)
            }
        }
        page.onFav = { [weak self, weak page] in
            guard let self, let card = self.card, let shelf = self.shelf,
                  let item = shelf.cardItems[ObjectIdentifier(card)] else { return }
            let on = LibraryStore.shared.toggleFavoriteItem(kind: "playlist", id: item.id,
                                                            title: item.title, subtitle: item.subtitle,
                                                            artwork: item.artwork)
            if on {
                // 喜爱默认同时进资料库
                _ = LibraryStore.shared.addPlaylist(remoteId: item.id, name: item.title,
                                                    songs: card.tracks.map { V1SongNorm.norm($0) })
            }
            page?.setInLibrary(LibraryStore.shared.containsPlaylist(remoteId: item.id))
            page?.rebuildMenuNow()
            card.syncLibraryState()
        }
        page.onDownload = { [weak self] in
            guard let self, let card = self.card, let shelf = self.shelf,
                  let item = shelf.cardItems[ObjectIdentifier(card)] else { return }
            LibraryStore.shared.addDownloadItem(kind: "playlist", id: item.id, title: item.title,
                                                subtitle: item.subtitle, artwork: item.artwork)
            let payload: [[String: Any]] = card.tracks.map {
                ["provider": $0["provider"] ?? "kg", "quality": v1QualityPref(), "song": $0]
            }
            let r = DownloadQueue.shared.add(payload)
            let added = (r["added"] as? Int) ?? 0
            V1Toast.show(added > 0 ? "已加入下载 \(added) 首" : "都已在下载队列里")
        }
        page.onCopy = { [weak self] in
            UIPasteboard.general.string = self?.card?.protoViews.title.text
            V1Toast.show("已复制")
        }
        let nav = V1ThresholdNav(rootViewController: page)
        nav.view.backgroundColor = .clear
        nav.setNavigationBarHidden(false, animated: false)
        let ap = UINavigationBarAppearance()
        ap.configureWithTransparentBackground()
        nav.navigationBar.standardAppearance = ap
        nav.navigationBar.scrollEdgeAppearance = ap
        nav.navigationBar.compactAppearance = ap
        nav.navigationBar.tintColor = .white
        shelf.addChild(nav)
        // 只占顶部一条（导航栏那块），别整屏盖住页面 —— 否则它会吃掉所有点击，
        // 按钮、列表全点不动（上一版就是这个问题）
        let topInset = shelf.view.safeAreaInsets.top
        nav.view.frame = CGRect(x: 0, y: 0, width: shelf.view.bounds.width,
                                height: topInset + 44 + 6)
        nav.view.clipsToBounds = true
        shelf.view.addSubview(nav.view)
        nav.didMove(toParent: shelf)
        navHostVC = nav
        let rid: String = {
            if let c = card, let it = shelf.cardItems[ObjectIdentifier(c)] { return it.id }
            return card?.remotePlaylistId ?? ""
        }()
        page.playlistId = rid
        page.setInLibrary(!rid.isEmpty && LibraryStore.shared.containsPlaylist(remoteId: rid))
        card?.setOwnTopBarHidden(true)
        card?.installEdgeBack { [weak self] in self?.collapse() }
        nav.view.alpha = 0
        UIView.animate(withDuration: 0.25, delay: 0.02, options: [.curveEaseOut]) {
            nav.view.alpha = 1
        }
        NSLog("[nav] system nav bar installed")
    }

    private func removeSystemNav() {
        guard let nav = navHostVC else { return }
        nav.willMove(toParent: nil)
        nav.view.removeFromSuperview()
        nav.removeFromParent()
        navHostVC = nil
        card?.setOwnTopBarHidden(false)
        NSLog("[nav] system nav bar removed")
    }

    private func shareCurrent() {
        guard let card, let vc = navHostVC?.topViewController else { return }
        let text = "\(card.protoViews.title.text ?? "") · 安妮播放器"
        let av = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        if let pop = av.popoverPresentationController {
            pop.sourceView = vc.view
            pop.sourceRect = CGRect(x: vc.view.bounds.midX, y: 60, width: 1, height: 1)
        }
        vc.present(av, animated: true)
    }

    private func beginCollapse(to back: CGRect) {
        guard let card, let host else { running = false; return }
        card.exitPageMode()
        removeSystemNav()
        // 镜像展开：收起时让卡片残影重新浮现
        let pv = card.protoViews
        let gv = V1CardGhostView(image: (pv.cover as? UIImageView)?.image, titleText: "", subText: "")
        gv.frame = card.frame
        gv.alpha = 0
        gv.isUserInteractionEnabled = false
        host.addSubview(gv)
        ghost = gv
        ghostFadeStarted = false
        NSLog("[body] collapse start frame=\(card.frame) back=\(back)")
        card.isExpanded = false
        card.coverFeathered = false
        card.morphProgress = 1
        capturedAt.removeAll()
        card.layoutIfNeeded()
        animateFrame(from: host.bounds, to: back, forward: false, duration: morphDuration) { [weak self] in
            NSLog("[body] collapse done frame=\(card.frame)")
            self?.ghost?.removeFromSuperview()
            self?.ghost = nil
            self?.restore(card)
        }
    }

    // MARK: 取证：按进度把当前画面存到 App Documents/protoframes（-v1-framecap）
    private var capturedAt: [CGFloat] = []
    private func captureIfNeeded(_ e: CGFloat) {
        guard ProcessInfo.processInfo.arguments.contains("-v1-framecap") else { return }
        let marks: [CGFloat] = animForward ? [0.02, 0.15, 0.30, 0.45, 0.60, 0.75, 0.90, 1.0]
                                           : [0.90, 0.75, 0.60, 0.45, 0.30, 0.15, 0.02]
        for m in marks where e >= m && !capturedAt.contains(where: { abs($0 - m) < 0.01 }) {
            capturedAt.append(m)
            let phase = animForward ? "expand" : "collapse"
            let name = "\(phase)_\(Int(m * 100))_\(cycleID)"
            saveWindowFrame(name)
        }
    }

    private var cycleCount = 0
    private var captureDirReady = false
    private var cycleID: Int { cycleCount }

    private func saveWindowFrame(_ name: String) {
        guard let win = card?.window ?? host else { return }
        let f = UIGraphicsImageRendererFormat.default()
        f.scale = UIScreen.main.scale
        let img = UIGraphicsImageRenderer(bounds: win.bounds, format: f).image { _ in
            win.drawHierarchy(in: win.bounds, afterScreenUpdates: true)
        }
        guard let data = img.pngData() else { NSLog("[body] capture fail \(name)"); return }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("protoframes", isDirectory: true)
        if !captureDirReady {
            captureDirReady = true
            try? FileManager.default.removeItem(at: dir)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name + ".png")
        do { try data.write(to: url); NSLog("[body] capture \(url.path)") }
        catch { NSLog("[body] capture write fail \(error)") }
    }

    private func cardRectInRow(host: UIView) -> CGRect {
        guard let row else { return .zero }
        // savedFrameInRow 是该行内容坐标；row.convert 会把 contentOffset 算进去，
        // 不能再手动减一次（之前就是这里多减了一次，卡片会飞到屏幕外）
        return row.convert(savedFrameInRow, to: host)
    }

    private func restore(_ card: ShelfHeroCard) {
        guard let row else { NSLog("[body] row gone"); running = false; return }
        card.removeFromSuperview()
        row.addSubview(card)
        card.frame = savedFrameInRow
        if let s = row as? UIScrollView { s.contentOffset = savedOffset }
        card.isExpanded = false
        card.morphProgress = -1
        card.coverFeathered = false
        // 行里可能已经有一张「同位置的另一张卡」（展开期间页面重渲染过），
        // 两张叠在一起会看到状态不一致的卡片；保留我们这张，把重复的删掉
        let dupes = row.subviews.compactMap { $0 as? ShelfHeroCard }.filter { other in
            other !== card && other.frame.intersects(savedFrameInRow)
        }
        if !dupes.isEmpty {
            NSLog("[restore] removing \(dupes.count) duplicate card(s)")
            dupes.forEach { $0.removeFromSuperview() }
        }
        // 重新按数据配置一次：展开过程会把 kindLabel 隐藏、把渐变改成主色渐变，
        // 只重置渐变还不够，文字状态要由 configure 一并复位，否则收起后卡片少一行/文字压到底
        if let item = shelf?.cardItems[ObjectIdentifier(card)] {
            card.configure(item)
        }
        card.resetCardChrome()
        card.setNeedsLayout(); card.layoutIfNeeded()
        // 被摘过的卡内部状态不干净（文字/渐变对不上），原位换一张新实例，不重画整页
        if let item = shelf?.cardItems[ObjectIdentifier(card)] {
            _ = shelf?.replaceCard(card, with: item, in: row, at: savedFrameInRow)
        }


        if ProcessInfo.processInfo.arguments.contains("-v1-layoutlog") {
            NSLog("[restore] id=\(ObjectIdentifier(card).hashValue) frame=\(card.frame) expanded=\(card.isExpanded) morph=\(card.morphProgress)")
        }
        NSLog("[body] restore id=\(ObjectIdentifier(card).hashValue) parent=\(type(of: row)) frame=\(card.frame) offset=\((row as? UIScrollView)?.contentOffset ?? .zero) subviews=\(row.subviews.count)")
        collapsing = false
        running = false
        maybeLoop()
    }

    /// 取证期：带 -v1-bodyloop 启动时，收回后等 3 秒自动再演一遍（方便连续抓帧）
    private func maybeLoop() {
        guard ProcessInfo.processInfo.arguments.contains("-v1-bodyloop") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, let shelf = self.shelf else { return }
            _ = self.startIfPossible(from: shelf)
        }
    }

    /// 调试用：收集所有卡片及其被拒原因
    func allCards(in v: UIView, depth: Int = 0) -> [ShelfHeroCard] {
        var out: [ShelfHeroCard] = []
        for sub in v.subviews {
            if let c = sub as? ShelfHeroCard {
                let visible = isVisibleEnough(c)
                NSLog("[body] found card id=\(ObjectIdentifier(c).hashValue) cover=\(c.variantIsCoverForProbe) visible=\(visible) hidden=\(c.isHidden) frameInParent=\(c.frame)")
                out.append(c)
            }
            out += allCards(in: sub, depth: depth + 1)
        }
        return out
    }

    /// 取证用：给 -v1-usertap 找一张可点的卡
    func firstTappableCard(in v: UIView) -> ShelfHeroCard? {
        firstVisibleCard(in: v)
    }

    /// 优先挑「已经完整落在屏幕内」的卡：这样展开起点就是用户看到的位置，
    /// 不会因为先滚一下而让某条边一上来就贴着屏幕边
    private func firstVisibleCard(in v: UIView) -> ShelfHeroCard? {
        for sub in v.subviews {
            // 不限卡型：只要是已经完整显示、封面已加载的大卡就能演（编辑卡也有真图）
            if let c = sub as? ShelfHeroCard, c.hasCoverForProbe, isFullyVisible(c) {
                return c
            }
            if let c = firstVisibleCard(in: sub) { return c }
        }
        return nil
    }

    private func isFullyVisible(_ card: UIView) -> Bool {
        guard let row = card.superview as? UIScrollView else { return true }
        guard row.bounds.width > 1 else { return false }
        let r = card.convert(card.bounds, to: row)
        let vis = row.bounds.intersection(r)
        return !vis.isNull && vis.width >= r.width - 1
    }

    private func firstCard(in v: UIView) -> ShelfHeroCard? {
        for sub in v.subviews {
            if let c = sub as? ShelfHeroCard, c.hasCoverForProbe { return c }
            if let c = firstCard(in: sub) { return c }
        }
        return nil
    }

    /// 卡片至少有 60% 落在它所在横向滚动的可视区域内才算「用户看得见的那张」
    private func isVisibleEnough(_ card: UIView) -> Bool {
        guard let row = card.superview as? UIScrollView else { return true }
        guard row.bounds.width > 1 else { return true }   // 还没布局：先别过滤
        let r = card.convert(card.bounds, to: row)
        let visible = row.bounds.intersection(r)
        guard !visible.isNull, r.width > 0 else { return false }
        return visible.width / r.width >= 0.6
    }
}

// ═══════════════════════════════════════════════════════════════════
// MARK: - 统一转场几何核心（阶段 A：只建核心，不接正式入口）
//
// 约定：
//   * 所有矩形一律为**窗口坐标**（window space），不允许混用视图内部坐标；
//   * 核心不接受任何"列表专用像素常数"（如 292 / 168.3 / 271×448 锚点）；
//   * 运动曲线、时长、封面独立时间轴由入口通过参数注入，核心不做统一化压缩；
//   * 核心只负责几何与封面主体，不改页面内部布局。
// ═══════════════════════════════════════════════════════════════════

/// 转场几何来源：任何入口（列表行 / 网格卡片 / 横向卡片 / 专辑）只需交出这四个值
struct V1MorphSource {
    /// 卡片在窗口里的整块矩形（容器起点 / 收起终点）
    var cardRect: CGRect
    /// 卡片封面在窗口里的矩形（封面起点 / 收起终点）
    var coverRect: CGRect
    /// 封面资源（必须与目标页 Hero 用的是同一份，不允许各取一份）
    var coverImage: UIImage?
    /// 卡片封面圆角（窗口坐标下的视觉效果，转场开始时的值）
    var coverCorner: CGFloat
    /// 封面来源标识（仅用于日志核对"是不是同一张"）
    var coverIdentity: String = ""

    var isUsable: Bool { cardRect.width > 1 && coverRect.width > 1 }
}

/// 页面侧契约：详情页只暴露 Hero 封面矩形与自身的"藏内容 / 显内容"入口
protocol V1MorphDestinationPage: AnyObject {
    /// Hero 封面在窗口坐标下的矩形（布局完成后测得）
    var morphHeroRect: CGRect { get }
    /// Hero 封面的圆角（页面坐标→窗口坐标由调用方换算，这里给绝对值）
    var morphHeroCorner: CGFloat { get }
    /// 转场开始：把页面自己的内容藏起来，只留共享封面
    func morphHideContent()
    /// 转场结束：把页面内容淡进来
    func morphRevealContent(duration: TimeInterval)
}

/// 纯几何工具：落点推导、插值、采样（无副作用，方便单测/日志复核）
enum V1MorphGeometry {

    /// 已知"目标卡片封面矩形"与"页面 Hero 封面矩形"，求页面需要的缩放与中心点。
    /// 页面按 scale 缩放、把 center 放到返回的 center，Hero 封面就会正好压在卡片封面上。
    static func landing(coverRect: CGRect, heroRect: CGRect, pageCenter: CGPoint) -> (scale: CGFloat, center: CGPoint)? {
        guard heroRect.width > 1, heroRect.height > 1 else { return nil }
        let scale = coverRect.width / heroRect.width
        let center = CGPoint(
            x: coverRect.midX + (pageCenter.x - heroRect.midX) * scale,
            y: coverRect.midY + (pageCenter.y - heroRect.midY) * scale
        )
        return (scale, center)
    }

    /// 矩形插值（按 t 线性；曲线由调用方在外部控制 t 的取值）
    static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        let u = min(max(t, 0), 1)
        return CGRect(x: a.minX + (b.minX - a.minX) * u,
                      y: a.minY + (b.minY - a.minY) * u,
                      width: a.width + (b.width - a.width) * u,
                      height: a.height + (b.height - a.height) * u)
    }

    /// 容器矩形：从卡片矩形长到目标页 bounds（保持卡片中心点渐变，不做硬编码锚点）
    static func containerRect(from card: CGRect, to pageBounds: CGRect, t: CGFloat) -> CGRect {
        lerp(card, pageBounds, t)
    }

    /// 采样一段关键帧（仅供日志复核与后续替换硬编码锚点用）
    static func samples(from a: CGRect, to b: CGRect, count: Int) -> [CGRect] {
        guard count > 1 else { return [a] }
        return (0...count - 1).map { i in lerp(a, b, CGFloat(i) / CGFloat(count - 1)) }
    }
}

/// 统一转场动画器（阶段 A：只提供能力，未被任何正式入口引用）
///
/// 与现有三套实现的区别：
///   * 不再写死任何像素锚点，中间帧由 `V1MorphGeometry` 按起止矩形插值；
///   * 容器与封面各自独立时间轴（入口可分别注入曲线/时长），不压成一条直线插值；
///   * 全程只有一个封面主体：转场期间由本动画器的封面视图负责显示，页面内容藏起来。
enum V1MorphDiagnostics {
    static func describe(source: V1MorphSource, heroRect: CGRect, pageCenter: CGPoint) -> String {
        guard let r = V1MorphGeometry.landing(coverRect: source.coverRect, heroRect: heroRect, pageCenter: pageCenter) else {
            return "landing=nil (hero=\(NSCoder.string(for: heroRect)))"
        }
        let frames = V1MorphGeometry.samples(from: source.cardRect,
                                             to: CGRect(origin: .zero, size: CGSize(width: 420, height: 912)),
                                             count: 5)
            .map { NSCoder.string(for: $0) }
            .joined(separator: " → ")
        return "landing scale=\(String(format: "%.4f", r.scale)) center=\(NSCoder.string(for: r.center)) "
            + "coverIdentity=\(source.coverIdentity) card→page 采样: \(frames)"
    }
}

// ═══════════════════════════════════════════════════════════════
// MARK: - 通用展开 · 四边几何（只服务实验入口，列表行仍用 V1CardGrowAnimator）
//
// 坐标空间约定：全部在 box（全屏、原点 0,0、与容器同局部坐标）内计算。
// 数据来源：am-ref.mp4 十关键帧实测（见 records/原始展开-全部规律-20261211.md）。
// 插值：每条轨迹独立做 Fritsch–Carlson 保形单调三次插值（PCHIP），严格过点、不过冲。
// ═══════════════════════════════════════════════════════════════

/// 一次性来源登记
enum V1PendingMorph {
    struct Source {
        var card: CGRect
        var cover: CGRect
        var image: UIImage?
        var identity: String = ""
        var coverRect: CGRect { cover }
        var coverCorner: CGFloat = ShelfToken.radiusLarge
        var isUsable: Bool { card.width > 1 && cover.width > 1 }
    }
    private static var pending: Source?
    private static var pendingAt: TimeInterval = 0
    private static let ttl: TimeInterval = 2.0
    static func set(_ s: Source) {
        pending = s.isUsable ? s : nil
        pendingAt = Date().timeIntervalSince1970
        NSLog(" [MORPH] 登记来源 card=\(NSCoder.string(for: s.card)) cover=\(NSCoder.string(for: s.cover)) id=\(s.identity)")
    }
    static func take() -> Source? {
        defer { pending = nil }
        guard pending != nil else { return nil }
        if Date().timeIntervalSince1970 - pendingAt > ttl { NSLog(" [MORPH] 来源过期"); return nil }
        return pending
    }
    static func clear() { pending = nil }
}

/// 从卡片里量出封面视图/图片
enum V1MorphCoverRect {
    static func largestImageView(in root: UIView?) -> UIImageView? {
        guard let root else { return nil }
        var best: UIImageView?
        var area: CGFloat = 0
        func walk(_ v: UIView) {
            if let iv = v as? UIImageView, !iv.isHidden, iv.alpha > 0.01,
               let im = iv.image, im.size.width > 1 {
                let a = iv.bounds.width * iv.bounds.height
                if a > area { area = a; best = iv }
            }
            for s in v.subviews { walk(s) }
        }
        walk(root)
        return best
    }

    static func largestImage(in root: UIView?) -> (rect: CGRect, image: UIImage?) {
        guard let iv = largestImageView(in: root) else { return (.zero, nil) }
        return (iv.convert(iv.bounds, to: nil), iv.image)
    }
}

/// 目标页给 zoom 的对齐矩形（root 坐标系，root 是 zoomedViewController.view）。
/// 不实现 = 对齐整页（从来源视图放大到整屏）。
protocol V1ZoomAlignmentTarget: AnyObject {
    func v1ZoomAlignmentRect(in root: UIView) -> CGRect?
}

/// 系统 zoom 的对齐矩形计算（照 FrontAM `libraryArtworkAlignmentRect` 的做法）：
/// 封面的可见区 = 封面 rect ∩ 根视图 bounds ∩ 所有 clipsToBounds 祖辈的可见区；
/// 途中遇到隐藏/透明的祖辈直接给 nil（系统退回整页对齐）；需要时可取「填满正方形」。
enum V1ZoomAlignment {
    static func visibleRect(_ rect: CGRect, from cover: UIView, in root: UIView) -> CGRect? {
        var visible = rect.intersection(root.bounds)
        var ancestor: UIView? = cover
        while let v = ancestor, v !== root {
            guard !v.isHidden, v.alpha > 0.01 else { return nil }
            if v.clipsToBounds { visible = visible.intersection(v.convert(v.bounds, to: root)) }
            ancestor = v.superview
        }
        guard !visible.isNull, !visible.isEmpty else { return nil }
        return visible
    }

    /// 填满正方形：side = max(w,h)，居中（FrontAM 的 alignsZoomToFilledSquare）
    static func filledSquare(_ rect: CGRect) -> CGRect {
        let side = max(rect.width, rect.height)
        return CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
    }
}

/// 系统 zoom 的来源视图注册表（照 FrontAM `LibraryArtworkSources` 的做法）：
/// 稳定 id → 弱引用当前视图。cell 复用、列表重建、转场被打断后系统来取来源时，
/// 按 id 现取当前那一个，不会拿到已经被换掉/移出窗口的旧视图。
final class V1ZoomSources {
    static let shared = V1ZoomSources()
    private final class Entry { weak var view: UIView?; init(_ view: UIView) { self.view = view } }
    private var entries: [String: Entry] = [:]
    private let lock = NSLock()
    private init() {}

    func register(_ view: UIView, for id: String) {
        lock.lock(); defer { lock.unlock() }
        entries[id] = Entry(view)
    }

    func view(for id: String) -> UIView? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[id] else { return nil }
        guard let view = entry.view else {
            entries.removeValue(forKey: id)
            return nil
        }
        return view
    }

    func remove(id: String) {
        lock.lock(); defer { lock.unlock() }
        entries.removeValue(forKey: id)
    }
}

/// iOS 18+ 系统 Zoom 转场（Apple Music 同款）：卡片/行展开、返回缩回去、边缘滑动/下拉/捏合的交互式收起
/// 全部交给 UIKit，不再手写关键帧几何。iOS 18 以下不生效，沿用旧实现。
enum V1NativeZoom {
    static var isAvailable: Bool {
        if #available(iOS 18.0, *) { return true }
        return false
    }

    /// 给页面装系统 zoom 转场；source 返回来源视图（被点的卡片/行/按钮），
    /// 视图已不在窗口里时返回 nil → 系统自动退回默认转场。
    static func attach(to vc: UIViewController, source: @escaping () -> UIView?) {
        guard #available(iOS 18.0, *) else { return }
        let options = UIViewController.Transition.ZoomOptions()
        options.alignmentRectProvider = { context in
            alignmentRect(forZoomed: context.zoomedViewController)
        }
        // 官方开关：向下拉的交互收起只在“搜索框已出现”时允许（否则让给滚动视图展开搜索框）；横向/捏合照旧。
        options.interactiveDismissShouldBegin = { ctx in
            let v = ctx.velocity
            if v.dy > 0, abs(v.dy) > abs(v.dx),
               let d = vc as? V1PlaylistDetailController, !d.searchDrawerOpenForGesture {
                return false
            }
            return true
        }
        // 去掉 zoom 收起时盖在页面上的那层暗色（dimming）
        options.dimmingColor = .clear
        options.dimmingVisualEffect = nil
        (vc as? V1PlaylistDetailController)?.zoomManaged = true
        vc.preferredTransition = .zoom(options: options) { _ in
            let found = source()
            guard let view = found, view.window != nil else {
                NSLog(" [ZOOM] source nil (\(type(of: found))) for \(type(of: vc))")
                return nil
            }
            NSLog(" [ZOOM] source=\(type(of: view)) frame=\(NSCoder.string(for: view.frame))")
            return view
        }
        NSLog(" [ZOOM] attach to \(type(of: vc))")
    }

    @available(iOS 18.0, *)
    private static func alignmentRect(forZoomed zoomed: UIViewController) -> CGRect? {
        zoomed.view.layoutIfNeeded()
        if let detail = zoomed as? V1PlaylistDetailController { return detail.zoomAlignmentRect }
        if let target = zoomed as? V1ZoomAlignmentTarget { return target.v1ZoomAlignmentRect(in: zoomed.view) }
        return nil
    }

    @available(iOS 18.0, *)
    private static func alignmentRect(for target: UIViewController, in root: UIView) -> CGRect? {
        target.view.layoutIfNeeded()
        if let detail = target as? V1PlaylistDetailController {
            guard let rect = detail.zoomAlignmentRect else { return nil }
            return detail.view.convert(rect, to: root)
        }
        return (target as? V1ZoomAlignmentTarget)?.v1ZoomAlignmentRect(in: root)
    }

    /// 该页面是否走系统 zoom（决定是否启用系统交互手势 / 是否安装旧的自定义收起手势）
    static func isZoomPage(_ vc: UIViewController?) -> Bool {
        guard #available(iOS 18.0, *) else { return false }
        return vc?.preferredTransition != nil
    }

    /// 弹层（present）入口：被 present 的是 nav，页面在栈顶；zoom 的锚点 rect 要换算到 nav.view 坐标
    static func attachModal(nav: UINavigationController, destination: UIViewController,
                            source: @escaping () -> UIView?) {
        guard #available(iOS 18.0, *) else { return }
        if let detail = destination as? V1PlaylistDetailController { detail.zoomManaged = true }
        let options = UIViewController.Transition.ZoomOptions()
        options.alignmentRectProvider = { context in
            let zoomed = context.zoomedViewController
            let target = destination.navigationController === nav ? destination : (nav.topViewController ?? destination)
            return alignmentRect(for: target, in: zoomed.view)
        }
        options.interactiveDismissShouldBegin = { ctx in
            let v = ctx.velocity
            if v.dy > 0, abs(v.dy) > abs(v.dx),
               let d = (destination.navigationController === nav ? destination : nav.topViewController) as? V1PlaylistDetailController,
               !d.searchDrawerOpenForGesture {
                return false
            }
            return true
        }
        options.dimmingColor = .clear
        options.dimmingVisualEffect = nil
        nav.preferredTransition = .zoom(options: options) { _ in
            guard let view = source(), view.window != nil else { return nil }
            NSLog(" [ZOOM] modal source=\(type(of: view))")
            return view
        }
        NSLog(" [ZOOM] attachModal")
    }
}

extension V1NativeZoom {
    /// 统一 push：有来源视图就装系统 zoom（目标页自己实现 V1ZoomAlignmentTarget 决定对齐到哪），
    /// 没有来源就走普通 push。iOS 18 以下自动退回默认转场。
    static func push(_ vc: UIViewController, on nav: UINavigationController?, source: (() -> UIView?)?) {
        guard let nav else { return }
        // 转场中也可以继续点：系统 zoom 转场本身可打断（push 进行中返回 → 立即完成 push 再转 pop；
        // 中途反向也一样由 UIKit 处理）。这里不拦，装了 zoom 就照常 push。
        if let source, isAvailable {
            attach(to: vc, source: source)
        }
        if nav.transitionCoordinator != nil {
            NSLog(" [ZOOM] push \(type(of: vc)) requested during transition tc")
        }
        nav.pushViewController(vc, animated: true)
    }
}

/// 页面侧只需要给出 Hero 封面矩形与藏/显内容
/// 详情页接入契约（复用页面已有方法，不改其行为）
extension V1PlaylistDetailController: V1MorphSourceHolder {}

extension V1PlaylistDetailController: V1MorphDestinationPage {
    var morphHeroRect: CGRect { view.convert(coverTargetFrame, to: nil) }
    var morphHeroCorner: CGFloat { ShelfToken.radiusLarge }
    func morphHideContent() { prepareForCoverMorph() }
    func morphRevealContent(duration: TimeInterval) { revealPageContent(duration: duration) }
}

/// 统一速度曲线（与原动画同族：前快后缓），输入 x、输出 y
enum V1MorphEase {
    static func apply(_ x: CGFloat) -> CGFloat {
        let u = min(max(x, 0), 1)
        // 三次贝塞尔 (0.22,0.9)-(0.16,1.0)
        let c1 = CGPoint(x: 0.22, y: 0.9), c2 = CGPoint(x: 0.16, y: 1.0)
        func bez(_ p0: CGFloat, _ p1: CGFloat, _ p2: CGFloat, _ p3: CGFloat, _ t: CGFloat) -> CGFloat {
            let v = 1 - t
            return v*v*v*p0 + 3*v*v*t*p1 + 3*v*t*t*p2 + t*t*t*p3
        }
        var lo: CGFloat = 0, hi: CGFloat = 1, t = u
        for _ in 0..<20 {
            if bez(0, c1.x, c2.x, 1, t) < u { lo = t } else { hi = t }
            t = (lo + hi) / 2
        }
        return bez(0, c1.y, c2.y, 1, t)
    }
    /// 平滑缓动：标准 ease-in-out（正弦），不用原来的强前倾曲线
    static func smooth(_ x: CGFloat) -> CGFloat {
        let v = min(max(x, 0), 1)
        return 0.5 - 0.5 * cos(Double.pi * v)
    }

    /// 反函数：给定 y，求 x（用于时间重采样）
    static func inverse(_ y: CGFloat) -> CGFloat {
        var lo: CGFloat = 0, hi: CGFloat = 1
        for _ in 0..<24 {
            let mid = (lo + hi) / 2
            if apply(mid) < y { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }
}

/// 保形单调三次插值（Fritsch–Carlson）：严格经过采样点，且不产生过冲
enum V1MonotoneSpline {
    static func sample(times: [CGFloat], values: [CGFloat], count: Int) -> [CGFloat] {
        let n = values.count
        guard n >= 2, times.count == n else { return Array(repeating: values.first ?? 0, count: count) }
        // 斜率
        var d = [CGFloat](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let dt = times[i + 1] - times[i]
            d[i] = dt > 0 ? (values[i + 1] - values[i]) / dt : 0
        }
        // 切线（Fritsch–Carlson）
        var m = [CGFloat](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        for i in 1..<(n - 1) {
            if d[i - 1] * d[i] <= 0 { m[i] = 0 }
            else { m[i] = (d[i - 1] + d[i]) / 2 }
        }
        for i in 0..<(n - 1) {
            if d[i] == 0 { m[i] = 0; m[i + 1] = 0; continue }
            let a = m[i] / d[i], b = m[i + 1] / d[i]
            let h = a * a + b * b
            if h > 9 {
                let tau = 3 / h.squareRoot()
                m[i] = tau * a * d[i]
                m[i + 1] = tau * b * d[i]
            }
        }
        var out: [CGFloat] = []
        out.reserveCapacity(count)
        for j in 0..<count {
            let t = CGFloat(j) / CGFloat(count - 1)
            var i = 0
            while i < n - 2, t > times[i + 1] { i += 1 }
            let t0 = times[i], t1 = times[i + 1], h = t1 - t0
            if h <= 0 { out.append(values[i]); continue }
            let u = min(max((t - t0) / h, 0), 1)
            let u2 = u * u, u3 = u2 * u
            let h00 = 2 * u3 - 3 * u2 + 1, h10 = u3 - 2 * u2 + u
            let h01 = -2 * u3 + 3 * u2, h11 = u3 - u2
            out.append(h00 * values[i] + h10 * h * m[i] + h01 * values[i + 1] + h11 * h * m[i + 1])
        }
        // 数值兜底：确保首尾精确
        out[0] = values[0]
        out[count - 1] = values[n - 1]
        return out
    }
}

final class V1MorphTransition: NSObject, UIViewControllerAnimatedTransitioning {
    enum Direction { case presenting, dismissing }

    static let kTimes: [CGFloat] = [0, 0.119, 0.179, 0.278, 0.377, 0.516, 0.556, 0.694, 0.85, 1]
    /// 容器四边（左/右/上/下）相对「起点封面矩形 → 整页」的比例（AM 实测换算）
    /// ⚠️ 局部噪声修正：f53 的 0.4813（8.3pt）与 f52 的 8.0pt 构成 0.3pt 反向 → 修正为 0.5000（8.0pt）
    static let kLeft:   [CGFloat] = [0, 0.5000, 0.5000, 0.6688, 0.8125, 0.9188, 0.9375, 0.9563, 1.0000, 1]
    static let kRight:  [CGFloat] = [0, 0.5114, 0.6023, 0.7415, 0.8551, 0.9403, 0.9602, 0.9821, 0.9943, 1]
    static let kTop:    [CGFloat] = [0, 0.1783, 0.2957, 0.5504, 0.7275, 0.8779, 0.9225, 0.9612, 1.0000, 1]
    static let kBottom: [CGFloat] = [0, 0.4402, 0.5316, 0.6728, 0.8156, 0.8887, 0.9136, 0.9435, 0.9585, 1]
    /// 封面宽 / 容器宽
    static let kCoverRatio: [CGFloat] = [1.0, 0.8307, 0.8195, 0.7769, 0.7396, 0.7114, 0.7064, 0.6991, 0.6949, 0.693]
    /// 封面中心 Y 在容器内的归一位置
    /// ⚠️ 局部噪声修正：f55 的 0.3482 相对 f53 的 0.3447 反向 0.0035（≈1.75pt，容器高≈500pt）→ 修正为 0.3447
    static let kCoverNormY: [CGFloat] = [0.5, 0.3818, 0.3447, 0.3447, 0.3290, 0.3277, 0.3278, 0.3230, 0.3251, 0.3153]
    /// 容器圆角：AM 实测 8→8→40→38→37→31→28→21→10→0，按起点 8pt 的倍数
    static let kRadiusMul: [CGFloat] = [1, 1, 5, 4.75, 4.625, 3.875, 3.5, 2.625, 1.25, 0]
    /// 底层来源页缩放
    static let kFromScales: [CGFloat] = [1.0000, 0.9970, 0.9826, 0.9594, 0.9518, 0.9452, 0.9396, 0.9332, 0.9300, 0.926]
    static let kFromTimes: [NSNumber] = [0, 0.040, 0.079, 0.119, 0.179, 0.218, 0.278, 0.337, 0.377, 1]
    /// 采样帧数
    static let frames = 30

    struct Timing {
        var duration: TimeInterval = ProcessInfo.processInfo.arguments.contains("-v1-slowmorph") ? 4.0 : 0.42
    }

    private let direction: Direction
    private let source: V1PendingMorph.Source
    private let timing: Timing
    init(direction: Direction, source: V1PendingMorph.Source, timing: Timing = Timing()) {
        self.direction = direction
        self.source = source
        self.timing = timing
        super.init()
    }

    func transitionDuration(using ctx: UIViewControllerContextTransitioning?) -> TimeInterval { timing.duration }

    // MARK: 几何（全部在 box 局部坐标，box 全屏、原点 0,0）

    struct Pose { let container: CGRect; let scale: CGFloat; let center: CGPoint; let corner: CGFloat; var u: CGFloat = 0 }

    /// 轨迹归一化：单调轨迹用 (v-v0)/(vend-v0)；非单调（圆角）用累计变化量
    static func normalized(_ v: [CGFloat]) -> [CGFloat] {
        guard let first = v.first, let last = v.last else { return [] }
        if abs(last - first) > 1e-6, (v.last! - v.first!) * (v[1] - v[0]) >= 0,
           v == v.sorted(by: last > first ? (<) : (>) ) {
            return v.map { ($0 - first) / (last - first) }
        }
        var cum: [CGFloat] = [0]
        for i in 1..<v.count { cum.append(cum[i-1] + abs(v[i] - v[i-1])) }
        let total = max(cum.last ?? 1, 1e-6)
        return cum.map { $0 / total }
    }

    /// 由归一参数 p 求值：把 (p_i → v_i) 变成 0..1 上的函数，再按 u 取样
    static func value(_ u: CGFloat, points p: [CGFloat], values v: [CGFloat]) -> CGFloat {
        let dense = V1MonotoneSpline.sample(times: p, values: v, count: 301)
        let idx = min(max(Int((u * 300).rounded()), 0), 300)
        return dense[idx]
    }

    /// 生成 30 帧姿态：PCHIP 严格经过（修正后的）十帧观测点；不叠加任何全局 easing
    static func poses(start: CGRect, end: CGRect, hero: CGRect, cardCorner: CGFloat) -> [Pose] {
        let lefts   = V1MonotoneSpline.sample(times: kTimes, values: kLeft, count: frames + 1)
        let rights  = V1MonotoneSpline.sample(times: kTimes, values: kRight, count: frames + 1)
        let tops    = V1MonotoneSpline.sample(times: kTimes, values: kTop, count: frames + 1)
        let bottoms = V1MonotoneSpline.sample(times: kTimes, values: kBottom, count: frames + 1)
        let ratios  = V1MonotoneSpline.sample(times: kTimes, values: kCoverRatio, count: frames + 1)
        let normYs  = V1MonotoneSpline.sample(times: kTimes, values: kCoverNormY, count: frames + 1)
        let radiusM = V1MonotoneSpline.sample(times: kTimes, values: kRadiusMul, count: frames + 1)
        let pageCenter = CGPoint(x: end.midX, y: end.midY)
        let heroCenter = CGPoint(x: hero.midX, y: hero.midY)
        var out: [Pose] = []
        for i in 0...frames {
            let l = start.minX + (end.minX - start.minX) * lefts[i]
            let r = start.maxX + (end.maxX - start.maxX) * rights[i]
            let t = start.minY + (end.minY - start.minY) * tops[i]
            let b = start.maxY + (end.maxY - start.maxY) * bottoms[i]
            let box = CGRect(x: l, y: t, width: max(r - l, 1), height: max(b - t, 1))
            let coverW = ratios[i] * box.width
            let scale = coverW / hero.width
            let coverCenter = CGPoint(x: box.midX, y: box.minY + normYs[i] * box.height)
            let center = CGPoint(x: coverCenter.x - (heroCenter.x - pageCenter.x) * scale,
                                 y: coverCenter.y - (heroCenter.y - pageCenter.y) * scale)
            out.append(Pose(container: box, scale: scale, center: center,
                            corner: cardCorner * radiusM[i],
                            u: kTimes[min(Int(round(CGFloat(i) / CGFloat(frames) * 9)), 9)]))
        }
        return out
    }

    /// 诊断：直接读实际 poses；节点偏差 = poses 在该节点时刻几何 vs 修正后观测几何（同一模型，不跨算法）
    static func reportTable(start: CGRect, end: CGRect, hero: CGRect, cardCorner: CGFloat) -> [String] {
        let ps = poses(start: start, end: end, hero: hero, cardCorner: cardCorner)
        let pageCenter = CGPoint(x: end.midX, y: end.midY)
        let heroCenter = CGPoint(x: hero.midX, y: hero.midY)
        var lines: [String] = [String(format: "—— 实际 poses（%d 帧，每 3 帧一条） ——", frames)]
        for idx in stride(from: 0, through: frames, by: 3) {
            let p = ps[idx]
            let box = p.container
            let coverW = p.scale * hero.width
            let cc = CGPoint(x: p.center.x + (heroCenter.x - pageCenter.x) * p.scale,
                             y: p.center.y + (heroCenter.y - pageCenter.y) * p.scale)
            let inside = cc.x - coverW/2 >= box.minX - 0.5 && cc.x + coverW/2 <= box.maxX + 0.5
                && cc.y - coverW/2 >= box.minY - 0.5 && cc.y + coverW/2 <= box.maxY + 0.5
            lines.append(String(format: "f%02d t=%.3f 边=(L%.2f R%.2f T%.2f B%.2f) 封面=(%.1f,%.1f,%.1f) 缩放=%.4f 圆角=%.1f 包含=%@",
                                idx, CGFloat(idx)/CGFloat(frames), box.minX, box.maxX, box.minY, box.maxY,
                                coverW, cc.x, cc.y, p.scale, p.corner, inside ? "是" : "否"))
        }
        lines.append("—— 十节点偏差（相对修正后观测值，pt） ——")
        for k in 0..<kTimes.count {
            let idx = min(max(Int(round(kTimes[k] * CGFloat(frames))), 0), frames)
            let box = ps[idx].container
            let wantL = start.minX + (end.minX - start.minX) * kLeft[k]
            let wantR = start.maxX + (end.maxX - start.maxX) * kRight[k]
            let wantT = start.minY + (end.minY - start.minY) * kTop[k]
            let wantB = start.maxY + (end.maxY - start.maxY) * kBottom[k]
            let dev = max(abs(box.minX - wantL), abs(box.maxX - wantR), abs(box.minY - wantT), abs(box.maxY - wantB))
            lines.append(String(format: "k=%.3f 实际=(L%.2f R%.2f T%.2f B%.2f) 目标=(L%.2f R%.2f T%.2f B%.2f) 偏差=%.3f",
                                kTimes[k], box.minX, box.maxX, box.minY, box.maxY, wantL, wantR, wantT, wantB, dev))
        }
        return lines
    }

    func animateTransition(using ctx: UIViewControllerContextTransitioning) {
        switch direction {
        case .presenting: animatePresent(ctx)
        case .dismissing: animateDismiss(ctx)
        }
    }

    private func animateDismiss(_ ctx: UIViewControllerContextTransitioning) {
        let container = ctx.containerView
        guard let from = ctx.view(forKey: .from),
              let fromVC = ctx.viewController(forKey: .from),
              let holder = fromVC as? V1MorphSourceHolder,
              let src = holder.morphSource, src.isUsable,
              let to = ctx.view(forKey: .to),
              let toVC = ctx.viewController(forKey: .to) else {
            NSLog(" [MORPH] dismiss 无有效来源 → 系统默认")
            ctx.completeTransition(false); return
        }
        var coverRect = src.coverRect
        var cardRect = src.card
        if let card = (fromVC as? V1PlaylistDetailController)?.sourceCard, card.window != nil {
            let hit = V1MorphCoverRect.largestImage(in: card)
            if hit.rect != .zero { coverRect = hit.rect; cardRect = card.convert(card.bounds, to: nil) }
        }
        guard coverRect.width > 1, cardRect.width > 1 else {
            NSLog(" [MORPH] dismiss 来源失效 → 系统默认")
            ctx.completeTransition(false); return
        }
        to.frame = ctx.finalFrame(for: toVC)
        container.insertSubview(to, at: 0)

        let box = UIView(frame: container.bounds)
        box.backgroundColor = .clear
        box.isUserInteractionEnabled = false
        container.addSubview(box)
        let fromFrame = from.frame
        from.removeFromSuperview()
        box.addSubview(from)
        from.frame = box.bounds
        box.layoutIfNeeded()
        container.layoutIfNeeded()

        let hero = box.convert((fromVC as? V1MorphDestinationPage)?.morphHeroRect ?? .zero, from: nil)
        let startRect = box.convert(coverRect, from: nil)
        guard startRect.width > 1, hero.width > 1 else {
            from.removeFromSuperview(); container.addSubview(from); from.frame = fromFrame
            box.removeFromSuperview(); ctx.completeTransition(false); return
        }
        let poses: [Pose] = Array(Self.poses(start: startRect, end: box.bounds, hero: hero,
                                             cardCorner: src.coverCorner).reversed())
        let mask = CALayer()
        mask.backgroundColor = UIColor.white.cgColor
        mask.cornerCurve = .continuous
        box.layer.mask = mask
        mask.bounds = CGRect(origin: .zero, size: poses[0].container.size)
        mask.position = CGPoint(x: poses[0].container.midX, y: poses[0].container.midY)
        mask.cornerRadius = poses[0].corner

        let n = Self.frames
        let uniform: [NSNumber] = (0...n).map { NSNumber(value: Double($0) / Double(n)) }
        func key(_ path: String, _ values: [Any]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values; a.keyTimes = uniform; a.duration = timing.duration
            a.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .linear), count: n)
            a.fillMode = .forwards; a.isRemovedOnCompletion = false
            return a
        }
        let tag = "morphd-\(UUID().uuidString)"
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock {
            if ctx.transitionWasCancelled {
                // 取消：原样恢复详情页
                mask.removeAllAnimations(); from.layer.removeAllAnimations()
                box.layer.mask = nil
                from.removeFromSuperview(); container.addSubview(from)
                from.frame = fromFrame
                from.layer.transform = CATransform3DIdentity
                box.removeFromSuperview()
                ctx.completeTransition(false)
            } else {
                mask.removeAllAnimations(); from.layer.removeAllAnimations()
                box.layer.mask = nil
                from.removeFromSuperview(); container.addSubview(from)
                from.frame = fromFrame
                from.layer.transform = CATransform3DIdentity
                box.removeFromSuperview()
                ctx.completeTransition(true)
            }
        }
        mask.add(key("bounds", poses.map { NSValue(cgRect: CGRect(origin: .zero, size: $0.container.size)) }), forKey: tag + "-b")
        mask.add(key("position", poses.map { NSValue(cgPoint: CGPoint(x: $0.container.midX, y: $0.container.midY)) }), forKey: tag + "-p")
        mask.add(key("cornerRadius", poses.map { NSNumber(value: Double($0.corner)) }), forKey: tag + "-r")
        from.layer.add(key("transform", poses.map { NSValue(caTransform3D: CATransform3DMakeScale($0.scale, $0.scale, 1)) }), forKey: tag + "-s")
        from.layer.add(key("position", poses.map { NSValue(cgPoint: $0.center) }), forKey: tag + "-c")
        CATransaction.commit()
    }

    private func animatePresent(_ ctx: UIViewControllerContextTransitioning) {
        guard let to = ctx.view(forKey: .to),
              let toVC = ctx.viewController(forKey: .to),
              let dest = toVC as? V1MorphDestinationPage else {
            ctx.completeTransition(false); return
        }
        let from = ctx.view(forKey: .from)
        let container = ctx.containerView
        let final = ctx.finalFrame(for: toVC)

        // ① 全屏 box 先进容器（页面自始至终只在 box 里，从不直接挂容器）
        let box = UIView(frame: container.bounds)
        box.backgroundColor = .clear
        box.isUserInteractionEnabled = false
        container.addSubview(box)

        // ② 页面放进 box 并布局（此时在 window 里，Hero 矩形可正确测量）
        to.frame = final
        box.addSubview(to)
        box.layoutIfNeeded()
        container.layoutIfNeeded()

        // ③ Hero 与起点统一换算到 box 局部坐标（box 全屏、原点 0,0）
        let hero = box.convert(dest.morphHeroRect, from: nil)
        let startRect = box.convert(source.coverRect, from: nil)
        let endRect = box.bounds
        guard startRect.width > 1, hero.width > 1 else { ctx.completeTransition(false); return }

        let poses = Self.poses(start: startRect, end: endRect, hero: hero, cardCorner: source.coverCorner)
        for line in Self.reportTable(start: startRect, end: endRect, hero: hero, cardCorner: source.coverCorner) {
            NSLog(" [MORPH-FRAME] \(line)")
        }

        let mask = CALayer()
        mask.backgroundColor = UIColor.white.cgColor
        mask.cornerCurve = .continuous
        mask.bounds = CGRect(origin: .zero, size: poses[0].container.size)
        mask.position = CGPoint(x: poses[0].container.midX, y: poses[0].container.midY)
        mask.cornerRadius = poses[0].corner
        box.layer.mask = mask

        let dim = UIView(frame: container.bounds)
        dim.backgroundColor = .black
        dim.alpha = 0
        container.insertSubview(dim, belowSubview: box)

        let n = Self.frames
        let uniform: [NSNumber] = (0...n).map { NSNumber(value: Double($0) / Double(n)) }
        func key(_ path: String, _ values: [Any]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values
            a.keyTimes = uniform
            a.duration = timing.duration
            a.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .linear), count: n)
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            return a
        }
        let tag = "morph-\(UUID().uuidString)"
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock {
            mask.removeAllAnimations()
            to.layer.removeAllAnimations()
            from?.layer.removeAllAnimations()
            from?.transform = .identity
            to.layer.transform = CATransform3DIdentity
            to.layer.position = CGPoint(x: final.midX, y: final.midY)
            box.layer.mask = nil
            to.removeFromSuperview()
            container.addSubview(to)
            to.frame = final
            dim.removeFromSuperview()
            box.removeFromSuperview()
            ctx.completeTransition(!ctx.transitionWasCancelled)
        }
        mask.add(key("bounds", poses.map { NSValue(cgRect: CGRect(origin: .zero, size: $0.container.size)) }), forKey: tag + "-b")
        mask.add(key("position", poses.map { NSValue(cgPoint: CGPoint(x: $0.container.midX, y: $0.container.midY)) }), forKey: tag + "-p")
        mask.add(key("cornerRadius", poses.map { NSNumber(value: Double($0.corner)) }), forKey: tag + "-r")
        to.layer.add(key("transform", poses.map { NSValue(caTransform3D: CATransform3DMakeScale($0.scale, $0.scale, 1)) }), forKey: tag + "-s")
        to.layer.add(key("position", poses.map { NSValue(cgPoint: $0.center) }), forKey: tag + "-c")
        if let from {
            let a = CAKeyframeAnimation(keyPath: "transform")
            a.values = Self.kFromScales.map { NSValue(caTransform3D: CATransform3DMakeScale($0, $0, 1)) }
            a.keyTimes = Self.kFromTimes
            a.duration = timing.duration
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            from.layer.add(a, forKey: tag + "-from")
        }
        CATransaction.commit()
    }
}
