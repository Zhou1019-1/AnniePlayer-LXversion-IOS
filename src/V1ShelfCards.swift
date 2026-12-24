#if os(iOS)
// 安妮 V1 · 七种陈列卡片（2026-12-04，按录屏拆型）
//
// 规矩（来自规范文档第四、五节）：
//   · 一个 card 类只负责“怎么画”，尺寸一律走 ShelfToken，不许在卡里写死数字的例外
//   · 卡的数据统一是 ShelfItem，点按整卡进 kind 对应的页面（路由在外层）
//   · 卡下面那两行文字属于同一个点击区
//
// 卡型：HeroEditorial / Square / Feature(创作人) / Radio(多人头像) / Mood / FullWidth / TrackRow

import UIKit
import CoreImage

// MARK: - 共用：图片 + 占位

/// 带「底下阴影」的封面视图：自己负责裁剪圆角，阴影画在它下面一层的兄弟视图上
/// （同一个视图上 clipsToBounds 和 shadow 互斥，所以必须分层）
final class ShadowArtView: UIImageView {
    let shadowHost = UIView()

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        guard let sv = superview else { shadowHost.removeFromSuperview(); return }
        if shadowHost.superview !== sv || sv.subviews.firstIndex(of: shadowHost) ?? 0 > (sv.subviews.firstIndex(of: self) ?? 0) {
            sv.insertSubview(shadowHost, belowSubview: self)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        shadowHost.frame = frame
        shadowHost.isUserInteractionEnabled = false
        shadowHost.backgroundColor = .clear
        shadowHost.layer.cornerRadius = layer.cornerRadius
        shadowHost.layer.cornerCurve = .continuous
        // 原生卡片自带阴影，这里不再自己铺一层阴影（保留 shadowHost 结构，仅置 0）
        shadowHost.layer.shadowOpacity = 0
    }
}

private enum CardArt {
    static func make(_ radius: CGFloat) -> UIImageView {
        let iv = ShadowArtView()
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.layer.cornerRadius = radius
        iv.layer.cornerCurve = .continuous
        iv.layer.borderWidth = 0.5
        iv.layer.borderColor = UIColor.white.withAlphaComponent(0.10).cgColor
        iv.backgroundColor = UIColor(white: 0.17, alpha: 1)
        return iv
    }

    static func load(_ url: String, into iv: UIImageView, placeholder: UIImageView?) {
        iv.image = nil
        placeholder?.isHidden = false
        guard !url.isEmpty else { return }
        V1ImageCache.shared.load(url, into: iv) { [weak iv, weak placeholder] in
            let ok = iv?.image != nil
            placeholder?.isHidden = ok ? true : false
        }
    }

    static func note(_ size: CGFloat) -> UIImageView {
        let iv = UIImageView()
        iv.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: size, weight: .regular)
        iv.tintColor = UIColor.white.withAlphaComponent(0.28)
        iv.contentMode = .center
        return iv
    }
}

// MARK: - ① Hero（专属精选推荐）261×348

final class ShelfHeroCard: UIControl {
    /// 大卡的两种文字摆法（录屏里都存在）
    enum Style { case editorial, release }
    var style: Style = .release { didSet { setNeedsLayout() } }
    enum Variant { case cover, editorial, radio, mood }
    private var variant: Variant = .cover
    private var expandedTheme: UIColor?
    private lazy var radialGlow: CAGradientLayer = {
        let g = CAGradientLayer()
        g.type = .radial
        return g
    }()
    private var coverAspect: CGFloat = 1     // 封面原比例（宽:高 = 1 : coverAspect）
    private let coverMask = CAGradientLayer()   // 封面自身的径向透明遮罩（不是叠色）
    private var originalCoverImage: UIImage?
    private let preBG = UIImageView()        // 预渲染背景（主色 + 下部径向渐变）
    private var preBGSize: CGSize = .zero
    private var preBGTheme: UIColor?

    /// 一次性预渲染：主色铺底 + 下部 1/4~1/3 径向渐变（随容器拉伸，不逐帧重画）
    private func ensurePreBG(size: CGSize, theme: UIColor) {
        guard size.width > 1, size.height > 1 else { return }
        if preBGSize == size && preBGTheme == theme && preBG.image != nil { return }
        preBGSize = size; preBGTheme = theme
        let f = UIGraphicsImageRendererFormat.default()
        let img = UIGraphicsImageRenderer(size: size, format: f).image { ctx in
            theme.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        preBG.image = img
    }
    /// 取封面的「主色相」：按饱和度加权统计色相分布，再取最强的那一档。
    /// 全图平均色对白底封面（比如手绘、白背景人像）会平均成一片灰，看着跟封面没关系。
    private func resolveExpandedTheme() -> UIColor {
        if let t = expandedTheme { return t }
        var color = UIColor(white: 0.14, alpha: 1)
        if let img = (art as? UIImageView)?.image, let cg = img.cgImage {
            let n = 32
            var px = [UInt8](repeating: 0, count: n * n * 4)
            if let ctx = CGContext(data: &px, width: n, height: n, bitsPerComponent: 8,
                                   bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.interpolationQuality = .medium
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: n, height: n))
                var binW = [CGFloat](repeating: 0, count: 24)
                var binR = [CGFloat](repeating: 0, count: 24)
                var binG = [CGFloat](repeating: 0, count: 24)
                var binB = [CGFloat](repeating: 0, count: 24)
                var sumR: CGFloat = 0, sumG: CGFloat = 0, sumB: CGFloat = 0
                for i in 0..<(n * n) {
                    let r = CGFloat(px[i * 4]) / 255, g = CGFloat(px[i * 4 + 1]) / 255, b = CGFloat(px[i * 4 + 2]) / 255
                    sumR += r; sumG += g; sumB += b
                    var h: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0
                    UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &sat, brightness: &bri, alpha: nil)
                    guard sat > 0.22, bri > 0.15, bri < 0.96 else { continue }
                    let bin = min(23, Int(h * 24))
                    let wgt = sat * (1 - abs(bri - 0.55))
                    binW[bin] += wgt; binR[bin] += r * wgt; binG[bin] += g * wgt; binB[bin] += b * wgt
                }
                if let best = binW.indices.max(by: { binW[$0] < binW[$1] }), binW[best] > 0.5 {
                    color = UIColor(red: binR[best] / binW[best], green: binG[best] / binW[best],
                                    blue: binB[best] / binW[best], alpha: 1)
                    var h: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0
                    color.getHue(&h, saturation: &sat, brightness: &bri, alpha: nil)
                    color = UIColor(hue: h, saturation: min(0.62, max(0.30, sat)),
                                    brightness: min(0.34, max(0.16, bri * 0.55)), alpha: 1)
                } else {
                    // 整张图几乎没有彩色（灰/白封面）：退回平均色，再压暗
                    let r = sumR / CGFloat(n * n), g = sumG / CGFloat(n * n), b = sumB / CGFloat(n * n)
                    var h: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0
                    UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&h, saturation: &sat, brightness: &bri, alpha: nil)
                    color = UIColor(hue: h, saturation: min(0.35, sat), brightness: min(0.32, max(0.14, bri * 0.5)), alpha: 1)
                }
            }
        }
        expandedTheme = color
        return color
    }

    /// 封面图加载好后记录原始比例
    func noteCoverAspect(_ image: UIImage?) {
        guard let image, image.size.width > 0 else { return }
        coverAspect = image.size.height / image.size.width
        setNeedsLayout()
    }

    /// 原型用：只允许普通封面变体（电台/心情不在本轮范围）
    var variantIsCoverForProbe: Bool { variant == .cover }
    /// 生成「羽化」的封面：圆角矩形遮罩 + 高斯模糊边缘（比径向渐变明显得多）
    private func featheredCover(_ src: UIImage, size: CGSize) -> UIImage {
        guard size.width > 2, size.height > 2, let ci = CIImage(image: src) else { return src }
        let extent = CGRect(origin: .zero, size: size)
        let sx = size.width / ci.extent.width, sy = size.height / ci.extent.height
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        let inset = size.width * 0.03
        let path = UIBezierPath(roundedRect: extent.insetBy(dx: inset, dy: inset),
                                cornerRadius: size.width * 0.08)
        let renderer = UIGraphicsImageRenderer(size: size)
        let maskImage = renderer.image { ctx in
            UIColor.white.setFill()
            path.fill()
        }
        guard let maskCI = CIImage(image: maskImage) else { return src }
        let blurred = maskCI.applyingGaussianBlur(sigma: size.width * 0.10).cropped(to: extent)
        let clear = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: extent)
        guard let blend = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: scaled,
            kCIInputBackgroundImageKey: clear,
            kCIInputMaskImageKey: blurred
        ])?.outputImage,
            let cg = CIContext().createCGImage(blend, from: extent) else { return src }
        return UIImage(cgImage: cg)
    }

    /// 生成「径向透明」的封面图：中心保留，四周按半径淡出
    private func radialFaded(_ src: UIImage, size: CGSize) -> UIImage {
        guard size.width > 1, size.height > 1 else { return src }
        let f = UIGraphicsImageRendererFormat.default()
        return UIGraphicsImageRenderer(size: size, format: f).image { ctx in
            src.draw(in: CGRect(origin: .zero, size: size))
            let cg = ctx.cgContext
            cg.setBlendMode(.destinationOut)
            let colors = [UIColor.white.withAlphaComponent(0.0).cgColor,
                          UIColor.white.withAlphaComponent(0.45).cgColor,
                          UIColor.white.withAlphaComponent(1.0).cgColor] as CFArray
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: colors, locations: [0, 0.5, 1]) {
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.42)
                cg.drawRadialGradient(g, startCenter: center, startRadius: 0,
                                      endCenter: center, endRadius: max(size.width, size.height) * 0.72,
                                      options: [.drawsAfterEndLocation])
            }
            cg.setBlendMode(.normal)
        }
    }

    /// 封面图是否已加载（没加载就展开会变成全屏黑）
    var hasCoverForProbe: Bool { (art as? UIImageView)?.image != nil }
    /// 原型：本体展开状态（只影响内部布局，不新增/替换任何视图）
    var isExpanded = false { didSet { setNeedsLayout() } }
    /// 当前外壳圆角（探针每帧写入，scrim 跟着切）
    var cardCornerRadiusForMorph: CGFloat = ShelfToken.radiusLarge
    /// 1 = 正在展开（黑底应淡出）；-1 = 正在收起（黑底由落地新卡淡入接手）；0 = 静止
    var morphDirection: Int = 0
    /// 展开到位后才启用「封面径向透明」：动画过程中不羽化，避免卡片一开始就发虚
    var coverFeathered = false { didSet { setNeedsLayout() } }
    /// 展开进度（0=首页卡片原样，1=展开态）。>=0 时按比例把两套布局连续插值，避免中途跳版。
    var morphProgress: CGFloat = -1 { didSet { if morphProgress != oldValue { setNeedsLayout() } } }
    private var collapsedLayout: (art: CGRect, title: CGRect, desc: CGRect,
                                  titleFont: CGFloat, descFont: CGFloat, kindHidden: Bool)?

    /// 展开动画期间显式设置子视图 frame（与外壳同一条 UIView 动画，避免「只有卡片变大、内容留在原位」）
    func applyExpandedFrames() {
        layoutExpandedContent()
    }
    // MARK: 展开态「容器自己的内容」：操作区 + 曲目列表
    private let expandPanel = UIView()
    private let actShuffle = UIButton(type: .system)
    private let actPlay = UIButton(type: .system)
    private let actAdd = UIButton(type: .system)
    private let trackBox = UIView()          // 曲目行容器（手排 frame，不用 UIStackView 免得它自己重排）
    private let trackScroll = UIScrollView() // 曲目滚动区（展开后可以滚）
    private let trackFooter = UILabel()
    private var trackRows: [UIView] = []
    /// 底部让出的高度（底栏 + 迷你条），列表滚到最底也不会被压在下面
    var trackBottomInset: CGFloat = 12
    /// 面板显隐（0…1），展开后段淡入、收起前段淡出
    var panelAlpha: CGFloat = 0 { didSet { expandPanel.alpha = panelAlpha; expandPanel.isUserInteractionEnabled = panelAlpha > 0.9 } }

    private let badge = UILabel()
    private let libMark = UIImageView()      // 已在资料库的小勾
    private var circleViews: [UIImageView] = []
    private let symbolView = UIImageView()
    private var ringLayers: [CAShapeLayer] = []
    private let kindLabel = UILabel()
    private var reasonTop = true
    private let art = CardArt.make(ShelfToken.radiusLarge)
    /// 原型用：卡片原始视图（同一实例，不新建）
    var protoViews: (cover: UIView, title: UILabel, artist: UILabel, reason: UILabel) {
        (art, titleLabel, descLabel, kindLabel)
    }
    private let placeholder = CardArt.note(46)
    private let scrim = UIView()
    private let titleLabel = UILabel()
    private let descLabel = UILabel()
    /// AM 版卡片（2026-12-21）：取封面主色的「底」只长在封面正下方（层级在封面之上），
    /// 顶上羽化压进封面底部，底上放文字；封面顶部圆角、底底部圆角 → 合起来是一张卡。
    private let baseView = UIView()
    private let baseGradient = CAGradientLayer()
    private var usesBaseCard: Bool { variant == .cover && style == .release }

    override init(frame: CGRect) {
        super.init(frame: frame)
        baseGradient.startPoint = CGPoint(x: 0.5, y: 0)
        baseGradient.endPoint = CGPoint(x: 0.5, y: 1)
        baseGradient.colors = [UIColor(white: 0.14, alpha: 0).cgColor,
                               UIColor(white: 0.14, alpha: 1).cgColor,
                               UIColor(white: 0.14, alpha: 1).cgColor]
        baseGradient.locations = [0, 0.2, 1]
        baseView.isUserInteractionEnabled = false
        baseView.layer.addSublayer(baseGradient)
        baseView.isHidden = true
        preBG.frame = bounds
        art.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        preBG.contentMode = .scaleToFill
        preBG.isUserInteractionEnabled = false
        preBG.isHidden = true
        addSubview(preBG)
        addSubview(art)

        placeholder.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height * 0.6)
        placeholder.image = UIImage(systemName: "music.note")
        addSubview(placeholder)

        scrim.isUserInteractionEnabled = false
        scrim.frame = bounds
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let g = CAGradientLayer()
        g.colors = [UIColor.black.withAlphaComponent(0).cgColor,
                    UIColor.black.withAlphaComponent(0.20).cgColor,
                    UIColor.black.withAlphaComponent(0.92).cgColor]
        g.locations = [0, 0.45, 1]
        scrim.layer.addSublayer(g)
        addSubview(scrim)
        addSubview(baseView)
        setupExpandPanel()

        titleLabel.font = .systemFont(ofSize: 25, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        kindLabel.font = .systemFont(ofSize: 15, weight: .regular)
        kindLabel.textColor = UIColor.white.withAlphaComponent(0.66)
        kindLabel.numberOfLines = 1
        addSubview(kindLabel)

        badge.isHidden = true          // 不带 Apple Music 图标
        libMark.image = UIImage(systemName: "checkmark.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        libMark.tintColor = .white
        libMark.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        libMark.layer.cornerRadius = 11
        libMark.clipsToBounds = true
        libMark.contentMode = .center
        libMark.isHidden = true
        addSubview(libMark)

        descLabel.font = .systemFont(ofSize: 17)
        descLabel.textColor = UIColor.white.withAlphaComponent(0.82)
        descLabel.numberOfLines = 2
        addSubview(descLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 主色底：封面主色做成渐变（顶上透明 → 羽化压进封面底部 → 下面实色做主色底）
    private func updateBase(_ image: UIImage?) {
        let tint = image.flatMap { V1ColorExtractor.pageTint(image: $0) } ?? UIColor(white: 0.12, alpha: 1)
        // 多级羽化：透明 → 0.22 → 0.5 → 0.8 → 实色（过渡更长更柔，不是一条硬边）
        baseGradient.colors = [tint.withAlphaComponent(0).cgColor,
                               tint.withAlphaComponent(0.16).cgColor,
                               tint.withAlphaComponent(0.36).cgColor,
                               tint.withAlphaComponent(0.58).cgColor,
                               tint.withAlphaComponent(0.78).cgColor,
                               tint.withAlphaComponent(0.92).cgColor,
                               tint.cgColor]
    }

    func configure(_ item: ShelfItem) {
        titleLabel.text = item.title
        descLabel.text = item.subtitle
        // 同尺寸、不同画法：歌单=封面；编辑=品牌色大字；电台=纯色+圆头像；心情=渐变+圆环
        variant = {
            if item.kind == .radio { return .radio }
            if item.kind == .mood { return .mood }
            if item.kind == .editorial { return .editorial }
            return .cover
        }()
        badge.isHidden = true
        circleViews.forEach { $0.removeFromSuperview() }
        circleViews.removeAll()
        symbolView.isHidden = true
        ringLayers.forEach { $0.removeFromSuperlayer() }
        ringLayers.removeAll()
        switch variant {
        case .cover:
            art.isHidden = false
            placeholder.isHidden = false
            badge.isHidden = true
            if usesBaseCard {
                // AM：封面取主色 → 羽化的底（上亮下暗），方封面内嵌
                art.image = nil
                placeholder.isHidden = !item.artwork.isEmpty
                V1ImageCache.shared.load(item.artwork, into: art) { [weak self, weak placeholder] in
                    guard let self else { return }
                    placeholder?.isHidden = self.art.image != nil
                    self.updateBase(self.art.image)
                }
                if item.artwork.isEmpty { updateBase(nil) }
            } else {
                CardArt.load(item.artwork, into: art, placeholder: placeholder)
            }
        case .editorial:
            // 必须有真封面：没有图就不出这张卡（宁可不显示，不显示空壳）
            art.isHidden = false
            placeholder.isHidden = true
            art.backgroundColor = item.tint
            if item.artwork.isEmpty {
                art.image = nil
            } else {
                CardArt.load(item.artwork, into: art, placeholder: placeholder)
            }
        case .mood:
            art.isHidden = false
            placeholder.isHidden = true
            art.image = nil
            art.backgroundColor = item.tint
            addRings(item.tint)
        case .radio:
            art.isHidden = false
            art.image = nil
            placeholder.isHidden = true
            art.backgroundColor = item.tint
            if item.extraAvatars.count < 2 {
                symbolView.image = UIImage(systemName: (item.raw["symbol"] as? String) ?? "dot.radiowaves.left.and.right",
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 48, weight: .regular))
                symbolView.tintColor = UIColor.white.withAlphaComponent(0.92)
                symbolView.contentMode = .scaleAspectFit
                if symbolView.superview == nil { addSubview(symbolView) }
                symbolView.isHidden = false
            } else {
                symbolView.isHidden = true
                addAvatars(item)
            }
        }
        libMark.isHidden = item.id.isEmpty
            || !LibraryStore.shared.containsPlaylist(remoteId: item.id)
        kindLabel.text = item.mono          // 推荐理由 / 电台类型
        kindLabel.isHidden = item.mono.isEmpty
        reasonTop = item.reasonTop
    }

    private func addGradient(_ tint: UIColor) {
        let g = CAGradientLayer()
        g.colors = [tint.withAlphaComponent(0.95).cgColor, tint.withAlphaComponent(0.45).cgColor]
        g.startPoint = CGPoint(x: 0, y: 0); g.endPoint = CGPoint(x: 1, y: 1)
        g.frame = art.bounds
        art.layer.addSublayer(g)
    }

    private func addRings(_ tint: UIColor) {
        for i in 0..<3 {
            let ring = CAShapeLayer()
            ring.strokeColor = UIColor.white.withAlphaComponent(0.55).cgColor
            ring.fillColor = UIColor.clear.cgColor
            ring.lineWidth = 3
            art.layer.addSublayer(ring)
            ringLayers.append(ring)
        }
    }

    private func addAvatars(_ item: ShelfItem) {
        let urls = ([item.artwork] + item.extraAvatars).filter { !$0.isEmpty }
        for (i, url) in urls.prefix(3).enumerated() {
            let iv = UIImageView()
            iv.contentMode = .scaleAspectFill
            iv.clipsToBounds = true
            iv.layer.borderWidth = 1
            iv.layer.borderColor = UIColor.white.withAlphaComponent(0.25).cgColor
            art.addSubview(iv)
            V1ImageCache.shared.load(url, into: iv)
            iv.tag = 700 + i
            circleViews.append(iv)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if ProcessInfo.processInfo.arguments.contains("-v1-layoutlog") {
            NSLog("[layout] page=\(pageMode) morph=\(morphProgress) expanded=\(isExpanded) bounds=\(bounds)")
        }
        if pageMode {
            layoutPage()
            return
        }
        if morphProgress >= 0 {
            layoutMorph(min(1, max(0, morphProgress)))
            return
        }
        baseView.isHidden = !usesBaseCard
        if usesBaseCard {
            // AM 版卡片：方封面铺满宽度在顶上（顶部圆角）；主色底只长在封面正下方（盖在封面之上，
            // 顶上 64pt 从透明羽化到实色），底部圆角；文字压在这个底上
            let side = bounds.width
            // 羽化区占封面高度的七成：底从封面靠上就渐起，一路过渡到实色底（原来 64pt 太短，像叠了块色板）
            let feather: CGFloat = side * 0.7
            art.frame = CGRect(x: 0, y: 0, width: side, height: side)
            art.layer.cornerRadius = ShelfToken.radiusLarge
            art.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            placeholder.frame = art.frame
            baseView.frame = CGRect(x: 0, y: side - feather, width: bounds.width,
                                    height: max(1, bounds.height - (side - feather)))
            baseView.layer.cornerRadius = ShelfToken.radiusLarge
            baseView.layer.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            baseView.clipsToBounds = true
            baseGradient.frame = baseView.bounds
            let h = max(1, baseGradient.frame.height)
            let f = min(1, feather / h)
            baseGradient.locations = [0,
                                      NSNumber(value: Double(f * 0.20)),
                                      NSNumber(value: Double(f * 0.40)),
                                      NSNumber(value: Double(f * 0.60)),
                                      NSNumber(value: Double(f * 0.78)),
                                      NSNumber(value: Double(f * 0.92)),
                                      NSNumber(value: Double(f))]
            scrim.frame = bounds
            scrim.isHidden = true
        } else {
            art.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMinXMaxYCorner, .layerMaxXMaxYCorner]
            art.frame = bounds
            scrim.frame = bounds
            placeholder.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height * 0.6)
        }
        (scrim.layer.sublayers?.first as? CAGradientLayer)?.frame = scrim.bounds
        badge.frame = CGRect(x: bounds.width - 78, y: 14, width: 64, height: 14)
        for l in art.layer.sublayers ?? [] where l is CAGradientLayer { l.frame = art.bounds }
        if isExpanded {
            clipsToBounds = true
            art.layer.cornerRadius = 0
            layoutExpandedContent()
            return
        }
        art.layer.mask = nil
        panelAlpha = 0

        backgroundColor = UIColor.clear
        preBG.isHidden = true
        titleLabel.alpha = 1
        descLabel.alpha = 1
        kindLabel.alpha = 1
        if let iv = art as? UIImageView, let orig = originalCoverImage { iv.image = orig }
        if scrim.superview !== self { addSubview(scrim) }
        scrim.isHidden = usesBaseCard
        scrim.frame = bounds
        // 卡片底部的压暗层也要跟着圆角，否则四角会露出直角黑底
        scrim.layer.cornerRadius = ShelfToken.radiusLarge
        scrim.layer.cornerCurve = .continuous
        scrim.clipsToBounds = true
        // 展开态会把这层渐变改成主色渐变；回到卡片时必须还原成黑色压暗，保证文字可读
        if let g = scrim.layer.sublayers?.first as? CAGradientLayer {
            g.colors = [UIColor.black.withAlphaComponent(0).cgColor,
                        UIColor.black.withAlphaComponent(0.20).cgColor,
                        UIColor.black.withAlphaComponent(0.92).cgColor]
            g.locations = [0, 0.45, 1]
            g.frame = scrim.bounds
        }
        clipsToBounds = false
        art.layer.cornerRadius = ShelfToken.radiusLarge
        radialGlow.removeFromSuperlayer()
        // 圆环（心情）
        if variant == .mood, ringLayers.count == 3 {
            let c = CGPoint(x: bounds.width / 2, y: bounds.height * 0.42)
            for (i, ring) in ringLayers.enumerated() {
                let r = bounds.width * (0.42 - CGFloat(i) * 0.10)
                ring.path = UIBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)).cgPath
            }
        }
        let sd: CGFloat = min(120, bounds.width * 0.46)
        symbolView.frame = CGRect(x: (bounds.width - sd) / 2, y: bounds.height * 0.16, width: sd, height: sd)
        // 圆形头像（电台）：主头像大，其余两个小
        for (i, iv) in circleViews.enumerated() {
            let base = bounds.width
            let d: CGFloat = i == 0 ? base * 0.52 : base * 0.26
            let x: CGFloat = i == 0 ? base * 0.24 : (i == 1 ? base * 0.62 : base * 0.30)
            let y: CGFloat = i == 0 ? base * 0.12 : (i == 1 ? base * 0.52 : base * 0.60)
            iv.frame = CGRect(x: x, y: y, width: d, height: d)
            iv.layer.cornerRadius = d / 2
        }
        let reasonH: CGFloat = kindLabel.isHidden ? 0 : 16
        let titleH: CGFloat = 26
        let subH: CGFloat = 17
        let gap: CGFloat = 4
        let total = reasonH + titleH + subH + gap * 2 + 14
        switch style {
        case .release:
            var y = bounds.height - total
            if kindLabel.isHidden == false && reasonTop {
                libMark.frame = CGRect(x: bounds.width - 34, y: 10, width: 22, height: 22)
        kindLabel.frame = CGRect(x: 14, y: y, width: bounds.width - 28, height: reasonH); y += reasonH + gap
            }
            titleLabel.frame = CGRect(x: 14, y: y, width: bounds.width - 28, height: titleH); y += titleH + gap
            descLabel.frame = CGRect(x: 14, y: y, width: bounds.width - 28, height: subH); y += subH + gap
            if kindLabel.isHidden == false && !reasonTop {
                kindLabel.frame = CGRect(x: 14, y: y, width: bounds.width - 28, height: reasonH)
            }
        case .editorial:
            titleLabel.font = .systemFont(ofSize: 28, weight: .heavy)
            titleLabel.numberOfLines = 2
            titleLabel.frame = CGRect(x: 18, y: bounds.height * 0.34, width: bounds.width - 36, height: 78)
            descLabel.frame = CGRect(x: 18, y: bounds.height * 0.34 + 84, width: bounds.width - 36, height: 20)
        }
        if ProcessInfo.processInfo.arguments.contains("-v1-layoutlog") {
            let g = scrim.layer.sublayers?.first as? CAGradientLayer
            NSLog("[card] id=\(ObjectIdentifier(self).hashValue) kindHidden=\(kindLabel.isHidden) title=\(titleLabel.frame) scrimHidden=\(scrim.isHidden) cols=\(g?.colors?.count ?? -1)")
        }
    }

    /// 摘卡前先记下首页卡片这一套布局，morph 期间从它连续插值到展开态
    func beginMorph() {
        collapsedLayout = (art.frame, titleLabel.frame, descLabel.frame,
                            titleLabel.font.pointSize, descLabel.font.pointSize, kindLabel.isHidden)
        morphProgress = 0
        setNeedsLayout()
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat, _ p: CGFloat) -> CGFloat { a + (b - a) * p }
    private func lerp(_ a: CGRect, _ b: CGRect, _ p: CGFloat) -> CGRect {
        CGRect(x: lerp(a.minX, b.minX, p), y: lerp(a.minY, b.minY, p),
               width: lerp(a.width, b.width, p), height: lerp(a.height, b.height, p))
    }

    /// 展开态版头：标题压封面下半段、居中；副标题紧跟其下（对齐 p3/p4 与 AM 版式）
    static func expandedTitleFrame(w: CGFloat, coverH: CGFloat) -> CGRect {
        CGRect(x: 16, y: coverH - 104, width: w - 32, height: 40)
    }
    static func expandedDescFrame(w: CGFloat, coverH: CGFloat) -> CGRect {
        CGRect(x: 16, y: coverH - 66, width: w - 32, height: 22)
    }

    // MARK: 展开态内容

    private func setupExpandPanel() {
        expandPanel.alpha = 0
        expandPanel.isUserInteractionEnabled = false
        addSubview(expandPanel)

        for (btn, icon) in [(actShuffle, "shuffle"), (actAdd, "plus")] {
            var cfg = UIButton.Configuration.plain()
            cfg.image = UIImage(systemName: icon,
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
            cfg.baseForegroundColor = .white
            cfg.contentInsets = .zero
            cfg.cornerStyle = .capsule                       // 让系统画正圆底
            cfg.background.backgroundColor = UIColor.white.withAlphaComponent(0.22)
            btn.configuration = cfg
            btn.backgroundColor = .clear
            btn.layer.cornerRadius = 20
            btn.layer.cornerCurve = .continuous
            btn.clipsToBounds = true
        }



        var cfg = UIButton.Configuration.filled()
        cfg.baseBackgroundColor = .white
        cfg.baseForegroundColor = .black
        cfg.image = UIImage(systemName: "play.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        cfg.title = "播放"
        cfg.imagePadding = 8
        cfg.cornerStyle = .capsule
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)
        actPlay.configuration = cfg
        actPlay.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)





        actShuffle.addTarget(self, action: #selector(tapShuffle), for: .touchUpInside)
        actPlay.addTarget(self, action: #selector(tapPlayAll), for: .touchUpInside)
        actAdd.addTarget(self, action: #selector(tapDownload), for: .touchUpInside)
        expandPanel.addSubview(actShuffle)
        expandPanel.addSubview(actPlay)
        expandPanel.addSubview(actAdd)

        trackScroll.showsVerticalScrollIndicator = true
        trackScroll.contentInsetAdjustmentBehavior = .never
        trackScroll.addSubview(trackBox)
        expandPanel.addSubview(trackScroll)

        trackFooter.font = .systemFont(ofSize: 12)
        trackFooter.textColor = UIColor.white.withAlphaComponent(0.55)
        trackFooter.numberOfLines = 1
        trackBox.addSubview(trackFooter)
    }

    /// 给按钮铺一层官方交互玻璃（按压有玻璃动效）
    private func addInteractiveGlass(to button: UIButton) {
        button.backgroundColor = .clear
        let glass = UIVisualEffectView()
        if #available(iOS 26.0, *) {
            let ge = UIGlassEffect(style: .regular)
            ge.isInteractive = true
            glass.effect = ge
        } else {
            glass.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
        }
        glass.isUserInteractionEnabled = false
        glass.frame = button.bounds
        glass.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glass.layer.cornerRadius = 20
        glass.layer.cornerCurve = .continuous
        glass.clipsToBounds = true
        button.insertSubview(glass, at: 0)
    }

    /// 单曲菜单：每次打开时按资料库现状生成（加入/删除 状态永远是对的）
    private func rowMenuElements(for t: [String: Any]) -> [UIMenuElement] {
        let inLib = LibraryStore.shared.favoriteSongs().contains {
            Bridge.songIdentity($0) == Bridge.songIdentity(t)
        }
        let tTitle = (t["title"] as? String) ?? ""
        let tArtist = (t["artist"] as? String) ?? ""
        var items: [UIMenuElement] = []
        items.append(UIAction(title: "下一首播放", image: UIImage(systemName: "text.insert")) { [weak self] _ in
            self?.onPlayAt?(self?.tracks.firstIndex { Bridge.songIdentity($0) == Bridge.songIdentity(t) } ?? 0)
        })
        if !inLib {
            items.append(UIAction(title: "加入资料库", image: UIImage(systemName: "plus")) { _ in
                _ = LibraryStore.shared.toggleFavorite(t)
            })
        }
        items.append(UIAction(title: "下载", image: UIImage(systemName: "arrow.down.circle")) { _ in
            _ = DownloadQueue.shared.add([["provider": t["provider"] ?? "kg",
                                           "quality": "320k", "song": t]])
        })
        items.append(UIAction(title: "复制名称", image: UIImage(systemName: "doc.on.doc")) { _ in
            UIPasteboard.general.string = tArtist.isEmpty ? tTitle : "\(tTitle) - \(tArtist)"
        })
        if inLib {
            items.append(UIAction(title: "从资料库删除", image: UIImage(systemName: "trash"),
                                  attributes: .destructive) { [weak self] _ in
                // R4：删除前必须确认（对齐 AM 文案）
                guard let vc = self?.hostViewController else { return }
                let a = UIAlertController(
                    title: nil,
                    message: "确定要从资料库删除这首歌曲吗？这也会将它从你喜爱的项目和制作的所有播放列表移除。",
                    preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "从资料库删除", style: .destructive) { _ in
                    _ = LibraryStore.shared.removeSongFromLibrary(t)
                })
                a.addAction(UIAlertAction(title: "取消", style: .cancel))
                // 等菜单收起动效走完再弹，避免和菜单形变抢动画
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.32) { [weak vc] in
                    vc?.present(a, animated: true)
                }
            })
        }
        return items
    }

    /// 真实曲目：[{title, artist, cover, duration}]
    func setTrackList(_ tracks: [[String: Any]]) {
        trackRows.forEach { $0.removeFromSuperview() }
        trackRows.removeAll()
        let list = Array(tracks.prefix(30))
        self.tracks = list
        for t in list {
            let row = UIView()
            let iv = UIImageView()
            iv.layer.cornerRadius = 6
            iv.layer.cornerCurve = .continuous
            iv.clipsToBounds = true
            iv.backgroundColor = UIColor(white: 0.22, alpha: 1)
            iv.contentMode = .scaleAspectFill
            if let c = t["cover"] as? String, !c.isEmpty { V1ImageCache.shared.load(c, into: iv) }

            let title = UILabel()
            title.text = (t["title"] as? String) ?? ""
            title.font = .systemFont(ofSize: 15)
            title.textColor = .white
            title.lineBreakMode = .byTruncatingTail

            let artist = UILabel()
            artist.text = (t["artist"] as? String) ?? ""
            artist.font = .systemFont(ofSize: 12.5)
            artist.textColor = UIColor.white.withAlphaComponent(0.62)
            artist.lineBreakMode = .byTruncatingTail

            let tapRow = UIButton(type: .custom)
            tapRow.tag = trackRows.count
            tapRow.addTarget(self, action: #selector(tapTrackRow(_:)), for: .touchUpInside)

            let more = UIButton(type: .system)
            more.showsMenuAsPrimaryAction = true
            more.tintColor = UIColor.white.withAlphaComponent(0.55)
            more.setImage(UIImage(systemName: "ellipsis",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
            let rowIndex = trackRows.count
            let tTitle = (t["title"] as? String) ?? ""
            let tArtist = (t["artist"] as? String) ?? ""
            // 菜单改为「打开时现算」：资料库状态一变，菜单标题立即正确，不用重建
            more.menu = UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    completion(self?.rowMenuElements(for: t) ?? [])
                },
            ])

            row.addSubview(tapRow)
            row.addSubview(iv)
            row.addSubview(title)
            row.addSubview(artist)
            row.addSubview(more)
            trackBox.addSubview(row)
            trackRows.append(row)
        }
        var secs: Double = 0
        var hasDur = false
        for t in list {
            if let d = t["duration"] as? Double, d > 0 { secs += d; hasDur = true }
            else if let d = t["duration"] as? Int, d > 0 { secs += Double(d); hasDur = true }
        }
        if hasDur && secs > 0 {
            let m = Int((secs / 60).rounded())
            trackFooter.text = "\(list.count) 首歌曲 · \(m) 分钟"
        } else {
            trackFooter.text = "\(list.count) 首歌曲"
        }
        setNeedsLayout()
    }

    private func layoutExpandPanel(coverH: CGFloat) {
        let w = bounds.width
        expandPanel.frame = bounds
        guard w > 1 else { return }
        let listTop = coverH + 78
        let listH = CGFloat(trackRows.count) * 56 + 34
        let avail = max(60, bounds.height - listTop - trackBottomInset)
        trackScroll.frame = CGRect(x: 0, y: listTop, width: w, height: min(avail, listH))
        trackBox.frame = CGRect(x: 0, y: 0, width: w, height: listH)
        trackScroll.contentSize = CGSize(width: w, height: listH)
        trackFooter.frame = CGRect(x: 16, y: CGFloat(trackRows.count) * 56 + 4, width: w - 32, height: 20)
        let playW: CGFloat = 152, playH: CGFloat = 46
        actPlay.frame = CGRect(x: (w - playW) / 2, y: coverH + 12, width: playW, height: playH)
        let side: CGFloat = 40
        actShuffle.frame = CGRect(x: actPlay.frame.minX - 18 - side,
                                  y: actPlay.frame.midY - side / 2, width: side, height: side)
        actAdd.frame = CGRect(x: actPlay.frame.maxX + 18,
                              y: actPlay.frame.midY - side / 2, width: side, height: side)
        for (i, row) in trackRows.enumerated() {
            row.frame = CGRect(x: 0, y: CGFloat(i) * 56, width: w, height: 56)
            guard row.subviews.count >= 5 else { continue }
            row.subviews[0].frame = CGRect(x: 0, y: 0, width: w, height: 56)   // 整行点击
            row.subviews[1].frame = CGRect(x: 16, y: 6, width: 44, height: 44)
            row.subviews[2].frame = CGRect(x: 72, y: 7, width: w - 72 - 52, height: 19)
            row.subviews[3].frame = CGRect(x: 72, y: 28, width: w - 72 - 52, height: 16)
            row.subviews[4].frame = CGRect(x: w - 48, y: 8, width: 40, height: 40)
        }
    }

    /// 封面自身「向下羽化」：alpha 从上半段保持 1，到封面底边降为 0。
    /// 羽化作用在封面图本身（layer.mask），不是叠在封面上的一层颜色。

    // MARK: - 页面模式（展开完成后：整页可滚、上滑隐藏封面、背景=模糊封面、顶栏按钮）

    private var pageMode = false
    private let pageScroll = UIScrollView()
    private let pageContent = UIView()
    private let topBar = UIView()
    private let backBtn = V1GlassBackButton()                 // 和歌手页同一套官方液态玻璃按钮
    private let rightCapsule = UIVisualEffectView()           // 分享 + 更多：AM 是一整条玻璃胶囊
    private let shareBtn = UIButton(type: .system)
    private let moreBtn = UIButton(type: .system)
    /// 顶栏返回键 → 收回卡片
    var onCollapse: (() -> Void)?
    /// 交互回调（由宿主接播放/下载）
    var onPlayAt: ((Int) -> Void)?
    var onShufflePlay: (() -> Void)?
    var onDownloadAll: (() -> Void)?
    private(set) var tracks: [[String: Any]] = []

    func enterPageMode() {
        guard !pageMode, bounds.width > 1 else { return }
        pageMode = true
        pageScroll.frame = bounds
        pageScroll.contentInsetAdjustmentBehavior = .never
        pageScroll.delegate = self
        pageScroll.showsVerticalScrollIndicator = true
        addSubview(pageScroll)
        pageScroll.addSubview(pageContent)

        pageContent.addSubview(art)
        pageContent.addSubview(titleLabel)
        pageContent.addSubview(descLabel)
        pageContent.addSubview(expandPanel)
        // 外层已经是滚动容器，面板里那层小滚动区去掉
        trackBox.removeFromSuperview()
        trackScroll.removeFromSuperview()
        expandPanel.addSubview(trackBox)

        buildTopBar()
        expandPanel.isUserInteractionEnabled = true
        syncLibraryState()
        // 面板（按钮 + 列表）等容器完全到位后再淡入，展开过程中不出现半透明遮罩
        expandPanel.alpha = 0
        UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut]) {
            self.expandPanel.alpha = 1
            self.expandPanel.isUserInteractionEnabled = true
        }
        // 背景保持展开时的主色底，不再换成模糊封面（否则展开一结束就「换色」）
        setNeedsLayout()
        // 顶栏按钮：展开过程中不出现，到位后从原位以液态玻璃浮出
        topBar.alpha = 0
        for b in [backBtn, rightCapsule] {
            b.transform = CGAffineTransform(scaleX: 0.86, y: 0.86)
        }
        UIView.animate(withDuration: 0.32, delay: 0.02,
                       usingSpringWithDamping: 0.8, initialSpringVelocity: 0.4) {
            self.topBar.alpha = 1
            self.backBtn.transform = .identity
            self.rightCapsule.transform = .identity
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSLog("[top] alpha=\(self.topBar.alpha) frame=\(self.topBar.frame) back=\(self.backBtn.frame) clip=\(self.topBar.clipsToBounds) sup=\(self.topBar.superview != nil)")
        }
        layoutIfNeeded()
    }

    /// 取证：把整页滚到某个偏移，验证「上滑隐藏封面」
    func debugScrollPage(_ y: CGFloat) {
        guard pageMode else { return }
        pageScroll.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        scrollViewDidScroll(pageScroll)
    }

    /// 回到卡片态时强制恢复「底部黑色渐变」，防止展开态改过渐变后没有还原
    func resetCardChrome() {
        scrim.isHidden = false
        scrim.alpha = 1
        scrim.frame = bounds
        scrim.layer.cornerRadius = ShelfToken.radiusLarge
        scrim.layer.cornerCurve = .continuous
        scrim.clipsToBounds = true
        if scrim.superview !== self { addSubview(scrim) }
        if let g = scrim.layer.sublayers?.first as? CAGradientLayer {
            g.colors = [UIColor.black.withAlphaComponent(0).cgColor,
                        UIColor.black.withAlphaComponent(0.20).cgColor,
                        UIColor.black.withAlphaComponent(0.92).cgColor]
            g.locations = [0, 0.45, 1]
            g.frame = scrim.bounds
        }
        titleLabel.alpha = 1
        descLabel.alpha = 1
        kindLabel.alpha = 1
        panelAlpha = 0
    }

    /// 收起落地后把底部黑渐变淡进来（不然会「啪」一下出现一块黑底）
    func fadeScrimIn(duration: Double = 0.18) {
        scrim.alpha = 0
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
            self.scrim.alpha = 1
        }
    }

    /// 收起时：面板 + 顶栏一起快速淡出（和展开时「到位后出现」对称）
    func fadeChromeOut(duration: Double = 0.13, completion: (() -> Void)? = nil) {
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut]) {
            self.expandPanel.alpha = 0
            self.topBar.alpha = 0
        } completion: { _ in completion?() }
    }

    /// 右滑返回：屏幕左缘起手，位移/速度都要够——防误触
    private var edgePan: UIScreenEdgePanGestureRecognizer?
    func installEdgeBack(handler: @escaping () -> Void) {
        guard edgePan == nil else { return }
        let g = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdgePan(_:)))
        g.edges = .left
        addGestureRecognizer(g)
        edgePan = g
        onEdgeBack = handler
    }
    private var onEdgeBack: (() -> Void)?
    @objc private func handleEdgePan(_ g: UIScreenEdgePanGestureRecognizer) {
        guard g.state == .ended else { return }
        let dx = g.translation(in: self).x
        let vx = g.velocity(in: self).x
        // 防误触：水平位移 ≥ 90pt 且速度 ≥ 450pt/s 才算「有意的右滑返回」
        if dx > 90 && vx > 450 { onEdgeBack?() }
    }

    /// 系统导航栏接管时，把卡片自绘的顶栏收起来，避免两套按钮
    func setOwnTopBarHidden(_ hidden: Bool) {
        topBar.isHidden = hidden
    }

    func exitPageMode() {
        guard pageMode else { return }
        pageMode = false
        pageScroll.removeFromSuperview()
        topBar.removeFromSuperview()
        art.removeFromSuperview()
        titleLabel.removeFromSuperview()
        descLabel.removeFromSuperview()
        expandPanel.removeFromSuperview()
        addSubview(art)
        addSubview(titleLabel)
        addSubview(descLabel)
        addSubview(expandPanel)
        expandPanel.addSubview(trackScroll)
        trackScroll.addSubview(trackBox)
        setNeedsLayout()
        layoutIfNeeded()
    }

    private func buildTopBar() {
        topBar.frame = bounds
        topBar.backgroundColor = .clear
        addSubview(topBar)

        backBtn.translatesAutoresizingMaskIntoConstraints = true   // 卡片里手排 frame，不用 AutoLayout
        topBar.addSubview(backBtn)
        backBtn.addTarget(self, action: #selector(tapBack), for: .touchUpInside)

        // iOS 26：用官方 glassButtonConfiguration，点「…」时玻璃会形变成菜单
        if #available(iOS 26.0, *) {
            for (btn, icon) in [(shareBtn, "square.and.arrow.up"), (moreBtn, "ellipsis")] {
                var cfg = UIButton.Configuration.glass()
                cfg.image = UIImage(systemName: icon,
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
                cfg.baseForegroundColor = .white
                btn.configuration = cfg
            }
        }
        topBar.addSubview(shareBtn)
        topBar.addSubview(moreBtn)
        moreBtn.showsMenuAsPrimaryAction = true
        moreBtn.menu = UIMenu(children: [
            UIAction(title: "分享", image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                self?.tapShare()
            },
            UIAction(title: "加入资料库", image: UIImage(systemName: "plus")) { _ in
                V1Toast.show("已加入资料库")
            },
            UIAction(title: "复制名称", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                UIPasteboard.general.string = self?.titleLabel.text
                V1Toast.show("已复制")
            },
        ])

        if #available(iOS 26.0, *) {
            // 上面已经用 glassButtonConfiguration 配好
        } else {
            for (btn, icon) in [(shareBtn, "square.and.arrow.up"), (moreBtn, "ellipsis")] {
                btn.tintColor = .white
                btn.backgroundColor = UIColor.black.withAlphaComponent(0.28)
                btn.layer.cornerRadius = 20
                btn.layer.cornerCurve = .continuous
                btn.setImage(UIImage(systemName: icon,
                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
            }
        }
        shareBtn.addTarget(self, action: #selector(tapShare), for: .touchUpInside)
        moreBtn.addTarget(self, action: #selector(tapMore), for: .touchUpInside)

    }

    @objc private func tapBack() { onCollapse?() }
    @objc private func tapShuffle() { onShufflePlay?() }
    @objc private func tapPlayAll() { onPlayAt?(0) }
    private var addedToLibrary = false

    /// 取证用：模拟点「+」
    func debugTapAdd() { tapDownload() }
    /// 取证用：模拟点第一行的「…」
    func debugTapRowMore() {
        guard let row = trackRows.first, row.subviews.count >= 5 else { return }
        (row.subviews[4] as? UIButton)?.sendActions(for: .touchUpInside)
    }

    @objc private func tapDownload() {
        if !addedToLibrary {
            addedToLibrary = true
            var cfg = actAdd.configuration
            cfg?.image = UIImage(systemName: "arrow.down",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
            actAdd.configuration = cfg
            onAddToLibrary?()
            return
        }
        onDownloadAll?()
    }

    /// 点「+」→ 加入资料库（宿主负责写入）；完成后按钮变下载箭头
    var onAddToLibrary: (() -> Void)?
    /// 当前歌单的远程 id（用来判断是否已在资料库）
    var remotePlaylistId: String = ""

    /// 打开页面时按资料库状态同步 + / 下载 图标
    func syncLibraryState(forceRemove: Bool = false) {
        let inLib = !remotePlaylistId.isEmpty
            && !forceRemove
            && LibraryStore.shared.containsPlaylist(remoteId: remotePlaylistId)
        addedToLibrary = inLib
        var cfg = actAdd.configuration
        cfg?.image = UIImage(systemName: inLib ? "arrow.down" : "plus",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold))
        actAdd.configuration = cfg
    }

    @objc private func tapTrackRow(_ b: UIButton) { onPlayAt?(b.tag) }

    @objc private func tapTrackMore(_ b: UIButton) {
        let i = b.tag
        guard i < tracks.count else { return }
        let t = tracks[i]
        let title = (t["title"] as? String) ?? ""
        let artist = (t["artist"] as? String) ?? ""
        V1SongMenu.show(anchor: b, items: [
            .init(icon: "text.insert", title: "下一首播放", destructive: false) { [weak self] in
                self?.onPlayAt?(i)
            },
            .init(icon: "arrow.down.circle", title: "加入下载队列", destructive: false) {
                let r = DownloadQueue.shared.add([["provider": t["provider"] ?? "kg",
                                                   "quality": "320k", "song": t]])
                let added = (r["added"] as? Int) ?? 0
                V1Toast.show(added > 0 ? "已加入下载队列" : "已在下载队列里")
            },
            .init(icon: "doc.on.doc", title: "复制名称", destructive: false) {
                UIPasteboard.general.string = artist.isEmpty ? title : "\(title) - \(artist)"
                V1Toast.show("已复制")
            },
        ])
    }
    private var hostViewController: UIViewController? {
        var vc = window?.rootViewController
        while let p = vc?.presentedViewController { vc = p }
        return vc
    }

    @objc private func tapShare() {
        guard let vc = hostViewController else { return }
        let text = "\(titleLabel.text ?? "") · 安妮播放器"
        let av = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        if let pop = av.popoverPresentationController {
            pop.sourceView = shareBtn
            pop.sourceRect = shareBtn.bounds
        }
        vc.present(av, animated: true)
    }

    @objc private func tapMore() {
        guard let vc = hostViewController else { return }
        let a = UIAlertController(title: titleLabel.text, message: nil, preferredStyle: .actionSheet)
        a.addAction(UIAlertAction(title: "加入资料库", style: .default) { _ in
            V1Toast.show("已加入资料库")
        })
        a.addAction(UIAlertAction(title: "复制名称", style: .default) { [weak self] _ in
            UIPasteboard.general.string = self?.titleLabel.text
            V1Toast.show("已复制")
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = a.popoverPresentationController {
            pop.sourceView = moreBtn
            pop.sourceRect = moreBtn.bounds
        }
        vc.present(a, animated: true)
    }

    /// 背景 = 封面本身的模糊放大版 + 底部压暗（AM 歌单页的底）
    private func installBlurredBackdrop() {
        guard let src = (art as? UIImageView)?.image, let ci = CIImage(image: src) else { return }
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let scale = max(size.width / src.size.width, size.height / src.size.height) * 1.4
        let sw = src.size.width * scale, sh = src.size.height * scale
        let dx = (size.width - sw) / 2, dy = (size.height - sh) / 2
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
        let rect = CGRect(origin: .zero, size: size)
        guard let cg = CIContext().createCGImage(scaled.clampedToExtent().applyingGaussianBlur(sigma: 38),
                                                 from: rect) else { return }
        // 模糊封面只当「头部背景」：往下迅速压暗成页面底色，否则整页被糊图冲淡、字看不清
        let base = UIImage(cgImage: cg)
        let f = UIGraphicsImageRendererFormat.default()
        let out = UIGraphicsImageRenderer(size: size, format: f).image { ctx in
            base.draw(in: rect)
            let colors = [UIColor.black.withAlphaComponent(0.10).cgColor,
                          UIColor.black.withAlphaComponent(0.62).cgColor,
                          UIColor.black.withAlphaComponent(0.92).cgColor] as CFArray
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: colors, locations: [0.30, 0.58, 0.78]) {
                ctx.cgContext.drawLinearGradient(g, start: CGPoint(x: 0, y: 0),
                                                 end: CGPoint(x: 0, y: size.height), options: [])
            }
        }
        preBG.image = out
    }

    private func layoutPage() {
        let w = bounds.width
        guard w > 1 else { return }
        pageScroll.frame = bounds
        let contentH = w + 78 + CGFloat(trackRows.count) * 56 + 34 + trackBottomInset + 20
        pageContent.frame = CGRect(x: 0, y: 0, width: w, height: contentH)
        pageScroll.contentSize = CGSize(width: w, height: contentH)
        preBG.frame = bounds
        preBG.isHidden = false

        art.frame = CGRect(x: 0, y: 0, width: w, height: w)
        installDownFeather(strength: 1)
        titleLabel.frame = Self.expandedTitleFrame(w: w, coverH: w)
        descLabel.frame = Self.expandedDescFrame(w: w, coverH: w)
        expandPanel.frame = CGRect(x: 0, y: 0, width: w, height: contentH)
        layoutExpandPanel(coverH: w)
        // 页面模式下曲目行直接铺在页面里（不再套一层小滚动区）
        trackBox.frame = CGRect(x: 0, y: w + 78, width: w,
                                height: CGFloat(trackRows.count) * 56 + 34)

        NSLog("[page] bar=\(topBar.frame) back=\(backBtn.frame) alpha=\(topBar.alpha) hidden=\(topBar.isHidden)")
        let top = window?.safeAreaInsets.top ?? 47
        topBar.frame = CGRect(x: 0, y: 0, width: w, height: top + 56)
        // 与歌手页同一几何：返回 40×40（左边距 16、顶部 safeArea+8）；右边一整条 104×40 玻璃胶囊
        backBtn.frame = CGRect(x: 16, y: top + 8, width: 40, height: 40)
        moreBtn.frame = CGRect(x: w - 16 - 40, y: top + 8, width: 40, height: 40)
        shareBtn.frame = CGRect(x: moreBtn.frame.minX - 8 - 40, y: top + 8, width: 40, height: 40)
    }

    private func installDownFeather(strength q: CGFloat) {
        guard q > 0.01 else { art.layer.mask = nil; return }
        // 遮罩是 CALayer：直接改属性会走 0.25s 隐式动画，跟不上逐帧变化的封面，
        // 结果就是遮罩比封面小一圈 → 封面右边/下边被切掉（看起来像封面没和容器对齐）
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverMask.type = .axial
        coverMask.startPoint = CGPoint(x: 0.5, y: 0)
        coverMask.endPoint = CGPoint(x: 0.5, y: 1)
        coverMask.colors = [UIColor.white.cgColor,
                            UIColor.white.cgColor,
                            UIColor.white.withAlphaComponent(1 - q).cgColor]
        // 0 → 50%：原图完全保留；50% → 100%：连续淡到透明（长羽化，看不出边）
        coverMask.locations = [0.0, 0.50, 1.0]
        coverMask.frame = art.bounds
        CATransaction.commit()
        if art.layer.mask !== coverMask { art.layer.mask = coverMask }
    }

    /// 进度态：渐变/背景主色/封面是同一套坐标里一起变的，
    /// 背景主色在 p=0 时完全透明（此时封面还铺满整卡，看不见），随展开逐渐变实。
    private func layoutMorph(_ p: CGFloat) {
        guard let c = collapsedLayout else { return }
        let w = bounds.width
        guard w > 1, bounds.height > 1 else { return }
        let theme = resolveExpandedTheme()
        // 背景就是一块纯主色：不逐帧生成位图（那是一次 420×912 的离屏渲染，撑不住 60fps）
        preBG.image = nil
        preBG.backgroundColor = theme
        preBG.isHidden = false
        preBG.frame = CGRect(origin: .zero, size: bounds.size)
        preBG.alpha = min(1, p / 0.12)
        backgroundColor = .clear

        // 圆角由「卡片外壳」统一裁：之前只给封面设 cornerRadius，封装没开裁剪，
        // 所以真正被看到的圆角是封面上那个 14→0 的递减，外面那圈 14→62 根本没生效。
        clipsToBounds = true
        art.layer.cornerRadius = 0

        // 封面：从「铺满卡片」连续长到「屏宽正方形」，同一实例、同一张图
        let coverH = lerp(c.art.height, w, p)
        art.frame = CGRect(x: 0, y: 0, width: w, height: coverH)

        // 封面自身向下羽化：上半段保持原图，下半段连续淡出，直接露出背景主色
        let q = min(1, p / 0.12)
        installDownFeather(strength: q)

        // 底部黑渐变随进度浮现：展开 p→1 淡掉；收起 p→0 渐显（跟着卡片尺寸一起回来）
        // 展开时黑底随进度淡出（和收起由新卡淡入接手对称）；收起过程中不叠加
        let scrimA: CGFloat = morphDirection >= 0 ? pow(1 - p, 1.3) : 0
        if ProcessInfo.processInfo.arguments.contains("-v1-layoutlog") {
            NSLog("[scrim] p=\(String(format: "%.2f", p)) a=\(String(format: "%.2f", scrimA)) hidden=\(scrim.isHidden) frame=\(scrim.frame) bounds=\(bounds) r=\(scrim.layer.cornerRadius) supArt=\(scrim.superview === art)")
        }
        if scrimA > 0.01 {
            if scrim.superview !== self { addSubview(scrim) }
            scrim.isHidden = false
            scrim.alpha = scrimA
            scrim.frame = bounds
            scrim.layer.cornerRadius = cardCornerRadiusForMorph
            scrim.layer.cornerCurve = .continuous
            scrim.clipsToBounds = true
            if let g = scrim.layer.sublayers?.first as? CAGradientLayer {
                // CALayer 属性默认带 0.25s 隐式动画，会让渐变比外壳小一圈/慢半拍 —— 必须关掉
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                g.colors = [UIColor.black.withAlphaComponent(0).cgColor,
                            UIColor.black.withAlphaComponent(0.20).cgColor,
                            UIColor.black.withAlphaComponent(0.92).cgColor]
                g.locations = [0, 0.45, 1]
                g.frame = scrim.bounds
                CATransaction.commit()
            }
        } else {
            scrim.isHidden = true
        }
        radialGlow.removeFromSuperlayer()

        // 文字不做「从卡片左下角滑到封面中间」——那看起来就是两套独立文字。
        // 照 AM：卡片文字先淡出，容器文字在自己最终位置淡入。
        let titleTarget = Self.expandedTitleFrame(w: w, coverH: coverH)
        let descTarget = Self.expandedDescFrame(w: w, coverH: coverH)
        let moveT = min(1, max(0, (p - 0.04) / 0.26))     // 0.04…0.30 之间挪过去（这时已经快透明了）
        titleLabel.font = .systemFont(ofSize: lerp(c.titleFont, 28, moveT), weight: .bold)
        descLabel.font = .systemFont(ofSize: lerp(c.descFont, 15, moveT))
        titleLabel.textAlignment = moveT > 0.5 ? .center : .left
        descLabel.textAlignment = moveT > 0.5 ? .center : .left
        titleLabel.frame = lerp(c.title, titleTarget, moveT)
        descLabel.frame = lerp(c.desc, descTarget, moveT)

        let textAlpha: CGFloat
        if p <= 0.04 { textAlpha = 1 }
        else if p < 0.30 { textAlpha = 1 - (p - 0.04) / 0.26 }
        else if p < 0.52 { textAlpha = 0 }
        else if p < 0.86 { textAlpha = (p - 0.52) / 0.34 }
        else { textAlpha = 1 }
        titleLabel.alpha = textAlpha
        descLabel.alpha = textAlpha
        kindLabel.isHidden = c.kindHidden || p > 0.3
        kindLabel.alpha = max(0, 1 - p / 0.25)
        panelAlpha = 0
        if p > 0.55 { layoutExpandPanel(coverH: coverH) }
    }

    /// 展开态：封面 = 屏宽正方形（和首页卡片同一张图、aspectFill），
    /// 封面自身做径向透明（中心不透明 → 四周渐隐），直接露出下面的主色底，不再叠一层渐变。
    private func layoutExpandedContent() {
        let w = bounds.width
        guard w > 1, bounds.height > 1 else { return }
        let theme = resolveExpandedTheme()
        preBG.image = nil
        preBG.backgroundColor = theme
        preBG.isHidden = false
        preBG.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        backgroundColor = theme

        art.frame = CGRect(x: 0, y: 0, width: w, height: w)
        guard coverFeathered else { art.layer.mask = nil; scrim.isHidden = true
            titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
            titleLabel.numberOfLines = 2
            titleLabel.frame = CGRect(x: 24, y: w + 24, width: w - 48, height: 40)
            descLabel.font = .systemFont(ofSize: 15)
            descLabel.frame = CGRect(x: 24, y: w + 68, width: w - 48, height: 20)
            kindLabel.isHidden = true
            layoutExpandPanel(coverH: w)
            radialGlow.removeFromSuperlayer()
            return
        }
        installDownFeather(strength: 1)

        scrim.isHidden = true
        radialGlow.removeFromSuperlayer()
        titleLabel.font = .systemFont(ofSize: 28, weight: .bold)
        titleLabel.numberOfLines = 2
        titleLabel.textAlignment = .center
        descLabel.textAlignment = .center
        titleLabel.frame = Self.expandedTitleFrame(w: w, coverH: w)
        descLabel.font = .systemFont(ofSize: 15)
        descLabel.frame = Self.expandedDescFrame(w: w, coverH: w)
        titleLabel.alpha = 1
        descLabel.alpha = 1
        kindLabel.isHidden = true
        layoutExpandPanel(coverH: w)
    }
}

// MARK: - ② Square（170 或 184 方卡 + 两行字）

final class ShelfSquareCard: UIControl {
    private let art = CardArt.make(ShelfToken.radiusSmall)
    private let placeholder = CardArt.note(30)
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let reasonLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(art)
        placeholder.image = UIImage(systemName: "opticaldisc")
        addSubview(placeholder)

        titleLabel.font = .systemFont(ofSize: ShelfToken.cardTitleFont, weight: .regular)
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 1
        addSubview(titleLabel)
        subLabel.font = .systemFont(ofSize: 13)
        subLabel.textColor = .secondaryLabel
        subLabel.numberOfLines = 1
        addSubview(subLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: ShelfItem) {
        titleLabel.text = item.title
        subLabel.text = item.subtitle
        let colorCover = item.artwork.isEmpty && [ShelfKind.radio, .playlist, .editorial, .mood].contains(item.kind)
        if colorCover {
            let tint = item.tint
            // 歌单 / 电台自带封面：自己的颜色就是封面，不留空白，也不显示加载失败
            art.image = nil
            art.backgroundColor = tint
            placeholder.isHidden = false
            placeholder.image = UIImage(systemName: item.kind == .radio ? "dot.radiowaves.left.and.right" : "music.note.list")
            placeholder.tintColor = UIColor.white.withAlphaComponent(0.85)
        } else {
            placeholder.image = UIImage(systemName: "opticaldisc")
            placeholder.isHidden = false
            placeholder.tintColor = UIColor.white.withAlphaComponent(0.45)
            art.backgroundColor = UIColor(white: 0.14, alpha: 1)
            CardArt.load(item.artwork, into: art, placeholder: placeholder)
        }
    }

    static func height(width: CGFloat, hasSub: Bool = true) -> CGFloat {
        width + 8 + 20 + (hasSub ? 18 : 0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.width
        art.frame = CGRect(x: 0, y: 0, width: s, height: s)
        placeholder.frame = art.frame
        let ty = s + 8
        let subH: CGFloat = (subLabel.text?.isEmpty == false) ? 18 : 0
        let reasonH: CGFloat = reasonLabel.isHidden ? 0 : 15
        titleLabel.frame = CGRect(x: 0, y: ty, width: bounds.width, height: 20)
        subLabel.frame = CGRect(x: 0, y: ty + 20, width: bounds.width, height: subH)
        reasonLabel.frame = CGRect(x: 0, y: bounds.height - reasonH, width: bounds.width, height: reasonH)
    }
}

// MARK: - ③ Feature（创作人 / 代表作）：上半色块 + 下半肖像

final class ShelfFeatureCard: UIControl {
    private let label = UILabel()
    private let art = CardArt.make(0)
    private let placeholder = CardArt.note(26)
    private let nameLabel = UILabel()
    private let scrim = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = ShelfToken.radiusSmall
        layer.cornerCurve = .continuous
        clipsToBounds = true
        backgroundColor = UIColor(white: 0.16, alpha: 1)

        art.backgroundColor = .clear
        addSubview(art)
        placeholder.image = UIImage(systemName: "person.fill")
        placeholder.tintColor = UIColor.white.withAlphaComponent(0.35)
        addSubview(placeholder)

        scrim.colors = [UIColor.clear.cgColor,
                        UIColor.black.withAlphaComponent(0.55).cgColor]
        scrim.locations = [0.45, 1.0]
        layer.addSublayer(scrim)

        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = UIColor.white.withAlphaComponent(0.8)
        addSubview(label)

        nameLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        nameLabel.textColor = .white
        nameLabel.numberOfLines = 2
        addSubview(nameLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: ShelfItem) {
        label.text = item.subtitle.isEmpty ? "创作人" : item.subtitle
        nameLabel.text = item.title
        backgroundColor = UIColor(white: 0.16, alpha: 1)
        if item.artwork.isEmpty {
            art.image = nil
            placeholder.isHidden = false
        } else {
            placeholder.isHidden = true
            CardArt.load(item.artwork, into: art, placeholder: placeholder)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        art.frame = bounds
        placeholder.frame = CGRect(x: (bounds.width - 40) / 2, y: (bounds.height - 40) / 2, width: 40, height: 40)
        scrim.frame = bounds
        label.frame = CGRect(x: 12, y: 12, width: bounds.width - 24, height: 16)
        let nameH = min(nameLabel.sizeThatFits(CGSize(width: bounds.width - 24, height: 60)).height, 44)
        nameLabel.frame = CGRect(x: 12, y: bounds.height - nameH - 12, width: bounds.width - 24, height: nameH)
    }
}

// MARK: - ④ Radio（艺人电台：主头像 + 叠加小头像）

final class ShelfRadioCard: UIControl {
    private let frameBox = UIView()
    private let mainCircle = CardArt.make(0)
    private let mainPlaceholder = CardArt.note(26)
    private var smallCircles: [UIImageView] = []
    private let badge = UILabel()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let reasonLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        frameBox.backgroundColor = UIColor(white: 0.99, alpha: 1)   // 由 configure 用 tint 覆盖
        frameBox.layer.cornerRadius = ShelfToken.radiusSmall
        frameBox.layer.cornerCurve = .continuous
        frameBox.clipsToBounds = true
        addSubview(frameBox)

        mainCircle.backgroundColor = UIColor(white: 0.25, alpha: 1)
        frameBox.addSubview(mainCircle)
        mainPlaceholder.tintColor = UIColor(white: 0.75, alpha: 1)
        mainPlaceholder.image = UIImage(systemName: "person.fill")
        frameBox.addSubview(mainPlaceholder)

        badge.text = "电台"
        badge.font = .systemFont(ofSize: 11, weight: .semibold)
        badge.textColor = UIColor.white.withAlphaComponent(0.8)
        badge.textAlignment = .left
        frameBox.addSubview(badge)

        titleLabel.font = .systemFont(ofSize: 17, weight: .regular)
        titleLabel.textColor = UIColor.white.withAlphaComponent(0.85)
        titleLabel.numberOfLines = 1
        addSubview(titleLabel)
        subLabel.font = .systemFont(ofSize: ShelfToken.cardSubFont)
        subLabel.textColor = .secondaryLabel
        subLabel.numberOfLines = 1
        addSubview(subLabel)

        reasonLabel.font = .systemFont(ofSize: 14)
        reasonLabel.textColor = .white
        reasonLabel.numberOfLines = 2
        reasonLabel.textAlignment = .left
        addSubview(reasonLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: ShelfItem) {
        frameBox.backgroundColor = item.tint
        titleLabel.text = item.title
        subLabel.text = item.subtitle.isEmpty ? "广播电台" : item.subtitle
        reasonLabel.text = item.mono
        reasonLabel.isHidden = item.mono.isEmpty
        // 主题色底 + 圆形头像（一个主 + 最多两个次）
        frameBox.backgroundColor = item.tint
        CardArt.load(item.artwork, into: mainCircle, placeholder: mainPlaceholder)
        mainCircle.layer.cornerRadius = bounds.width * 0.30
        // 次要头像
        smallCircles.forEach { $0.removeFromSuperview() }
        smallCircles.removeAll()
        for (i, url) in item.extraAvatars.prefix(2).enumerated() where !url.isEmpty {
            let c = CardArt.make(bounds.width * 0.15)
            c.backgroundColor = UIColor(white: 0.8, alpha: 1)
            frameBox.addSubview(c)
            CardArt.load(url, into: c, placeholder: nil)
            c.tag = 900 + i
            smallCircles.append(c)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.width
        frameBox.frame = CGRect(x: 0, y: 0, width: s, height: s)
        let d = s * 0.60
        mainCircle.frame = CGRect(x: (s - d) / 2, y: (s - d) / 2, width: d, height: d)
        mainCircle.layer.cornerRadius = d / 2
        mainPlaceholder.frame = mainCircle.frame
        badge.frame = CGRect(x: 12, y: 10, width: s - 24, height: 14)
        for (i, c) in smallCircles.enumerated() {
            let sd = s * 0.30
            c.frame = CGRect(x: s - sd - 8, y: s - sd * CGFloat(i + 1) - 8 * CGFloat(i + 1),
                             width: sd, height: sd)
            c.layer.cornerRadius = sd / 2
        }
        let ty = s + 8
        titleLabel.frame = CGRect(x: 0, y: ty, width: s, height: 20)
        subLabel.frame = CGRect(x: 0, y: ty + 21, width: s, height: 18)
        reasonLabel.frame = CGRect(x: 0, y: ty + 39, width: s, height: 16)
    }

    static func height(width: CGFloat) -> CGFloat { width + 8 + 20 + 18 + 16 }
}

// MARK: - ⑤ Mood（心情/主题：渐变 + 大标题）

final class ShelfMoodCard: UIControl {
    private let gradientLayer = CAGradientLayer()
    private let titleLabel = UILabel()
    private let badge = UILabel()
    private let symbolView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        clipsToBounds = true
        layer.addSublayer(gradientLayer)

        titleLabel.font = .systemFont(ofSize: 17, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.numberOfLines = 2
        titleLabel.textAlignment = .left
        addSubview(titleLabel)

        badge.text = ""
        badge.textAlignment = .left
        addSubview(badge)

        symbolView.contentMode = .scaleAspectFit
        symbolView.tintColor = UIColor.white.withAlphaComponent(0.35)
        addSubview(symbolView)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: ShelfItem) {
        titleLabel.text = item.title
        gradientLayer.colors = [item.tint.withAlphaComponent(0.95).cgColor,
                                item.tint.withAlphaComponent(0.45).cgColor]
        gradientLayer.startPoint = CGPoint(x: 0, y: 0)
        gradientLayer.endPoint = CGPoint(x: 1, y: 1)
        let symbol: String
        if item.title.contains("爱情") { symbol = "heart.fill" }
        else if item.title.contains("Blue") || item.title.contains("blue") { symbol = "cloud.drizzle.fill" }
        else if item.title.contains("放松") { symbol = "leaf.fill" }
        else if item.title.contains("专注") || item.title.contains("凝神") { symbol = "moon.haze.fill" }
        else { symbol = "sparkles" }
        symbolView.image = UIImage(systemName: symbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 44, weight: .regular))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradientLayer.frame = bounds
        titleLabel.frame = CGRect(x: 14, y: bounds.height - 44, width: bounds.width - 28, height: 30)
        badge.frame = CGRect(x: 12, y: 10, width: bounds.width - 24, height: 14)
        symbolView.frame = CGRect(x: bounds.width - 74, y: 14, width: 60, height: 60)
    }
}

// MARK: - ⑥ FullWidth（专题：380 宽）

final class ShelfFullWidthCard: UIControl {
    private let art = CardArt.make(ShelfToken.radiusFull)
    private let scrim = UIView()
    private let titleLabel = UILabel()
    private let descLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        art.frame = bounds
        art.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(art)

        scrim.isUserInteractionEnabled = false
        scrim.frame = bounds
        scrim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let g = CAGradientLayer()
        g.colors = [UIColor.black.withAlphaComponent(0.05).cgColor,
                    UIColor.black.withAlphaComponent(0.55).cgColor]
        g.locations = [0.35, 1]
        scrim.layer.addSublayer(g)
        addSubview(scrim)

        titleLabel.font = .systemFont(ofSize: ShelfToken.fullTitleFont, weight: .heavy)
        titleLabel.textColor = .white
        titleLabel.numberOfLines = 3
        addSubview(titleLabel)
        descLabel.font = .systemFont(ofSize: 14)
        descLabel.textColor = UIColor.white.withAlphaComponent(0.8)
        descLabel.numberOfLines = 2
        addSubview(descLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: ShelfItem) {
        titleLabel.text = item.title
        descLabel.text = item.subtitle
        CardArt.load(item.artwork, into: art, placeholder: nil)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        (scrim.layer.sublayers?.first as? CAGradientLayer)?.frame = scrim.bounds
        titleLabel.frame = CGRect(x: 20, y: bounds.height - 118, width: bounds.width - 40, height: 76)
        descLabel.frame = CGRect(x: 20, y: bounds.height - 40, width: bounds.width - 40, height: 22)
    }
}

// MARK: - ⑦ TrackRow（序号 + 歌名/歌手 + 更多）

final class ShelfTrackRow: UIControl {
    private let indexLabel = UILabel()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let moreButton = UIButton(type: .system)
    private let sep = UIView()
    var onMore: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        indexLabel.font = .monospacedDigitSystemFont(ofSize: ShelfToken.rowIndexFont, weight: .regular)
        indexLabel.textColor = .secondaryLabel
        indexLabel.textAlignment = .center
        addSubview(indexLabel)

        titleLabel.font = .systemFont(ofSize: ShelfToken.rowTitleFont)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        subLabel.font = .systemFont(ofSize: ShelfToken.rowSubFont)
        subLabel.textColor = .secondaryLabel
        subLabel.lineBreakMode = .byTruncatingTail
        addSubview(subLabel)

        moreButton.setImage(UIImage(systemName: "ellipsis",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
                            for: .normal)
        moreButton.tintColor = .secondaryLabel
        moreButton.addTarget(self, action: #selector(tapMore), for: .touchUpInside)
        addSubview(moreButton)

        sep.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        addSubview(sep)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapMore() { onMore?() }

    /// 用系统菜单（长按/点按都由系统接管，不自己画）
    func setMenu(_ menu: UIMenu?) {
        moreButton.menu = menu
        moreButton.showsMenuAsPrimaryAction = menu != nil
        onMore = nil
    }

    func configure(_ item: ShelfItem, isLast: Bool) {
        indexLabel.text = item.index > 0 ? "\(item.index)" : ""
        titleLabel.text = item.title
        subLabel.text = item.subtitle
        sep.isHidden = isLast
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        indexLabel.frame = CGRect(x: ShelfToken.rowIndexX - 6, y: 10, width: ShelfToken.rowIndexW, height: 20)
        let tx = ShelfToken.rowIndexX + ShelfToken.rowIndexW
        let tw = bounds.width - tx - 44
        titleLabel.frame = CGRect(x: tx, y: 9, width: tw, height: 21)
        subLabel.frame = CGRect(x: tx, y: 30, width: tw, height: 19)
        moreButton.frame = CGRect(x: bounds.width - 40, y: (bounds.height - 28) / 2, width: 28, height: 28)
        sep.frame = CGRect(x: tx, y: bounds.height - 0.5, width: bounds.width - tx, height: 0.5)
    }
}

// MARK: - 通用：按压反馈 + 系统菜单挂载

extension UIControl {
    /// AM 的按压反馈很轻：轻微透明 + 0.98 缩放，不做弹跳
    func v1PressFeedback() {
        addTarget(self, action: #selector(v1_pressDown), for: [.touchDown, .touchDragEnter])
        addTarget(self, action: #selector(v1_pressUp), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    }

    @objc private func v1_pressDown() {
        UIView.animate(withDuration: 0.12, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.alpha = 0.82
            self.transform = CGAffineTransform(scaleX: 0.985, y: 0.985)
        }
    }

    @objc private func v1_pressUp() {
        UIView.animate(withDuration: 0.18, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.alpha = 1
            self.transform = .identity
        }
    }
}

/// 长按菜单宿主：把 UIMenu 挂到任意 UIView（卡片）
final class ShelfMenuHost: NSObject, UIContextMenuInteractionDelegate {
    private let menu: UIMenu?
    init(menu: UIMenu?) { self.menu = menu }
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }
}

#endif


// MARK: - ⑧ 艺人卡（方形浅底 + 圆头像 + 角标）

final class ShelfArtistCard: UIControl {
    private let box = UIView()
    private let circle = CardArt.make(0)
    private let placeholder = CardArt.note(24)
    private let badge = UILabel()
    private let nameLabel = UILabel()
    private let subLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        box.backgroundColor = UIColor(white: 0.20, alpha: 1)   // 录屏是浅灰底（深色模式下偏中性）
        box.layer.cornerRadius = ShelfToken.radiusSmall
        box.layer.cornerCurve = .continuous
        box.clipsToBounds = true
        addSubview(box)

        circle.backgroundColor = UIColor(white: 0.22, alpha: 1)
        box.addSubview(circle)
        placeholder.image = UIImage(systemName: "person.fill")
        box.addSubview(placeholder)

        badge.font = .systemFont(ofSize: 11, weight: .semibold)
        badge.textColor = UIColor.white.withAlphaComponent(0.85)
        badge.textAlignment = .left
        box.addSubview(badge)

        nameLabel.font = .systemFont(ofSize: ShelfToken.cardTitleFont, weight: .semibold)
        nameLabel.textColor = .label
        nameLabel.numberOfLines = 1
        addSubview(nameLabel)
        subLabel.font = .systemFont(ofSize: ShelfToken.cardSubFont)
        subLabel.textColor = .secondaryLabel
        addSubview(subLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: ShelfItem) {
        nameLabel.text = item.title
        subLabel.text = item.subtitle.isEmpty ? "广播电台" : item.subtitle
        CardArt.load(item.artwork, into: circle, placeholder: placeholder)
    }

    static func height(width: CGFloat) -> CGFloat { width + 8 + 20 + 18 }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = bounds.width
        box.frame = CGRect(x: 0, y: 0, width: s, height: s)
        let d = s * 0.66
        circle.frame = CGRect(x: (s - d) / 2, y: (s - d) / 2, width: d, height: d)
        circle.layer.cornerRadius = d / 2
        placeholder.frame = circle.frame
        badge.frame = CGRect(x: s - 62, y: 8, width: 52, height: 11)
        nameLabel.frame = CGRect(x: 0, y: s + 8, width: s, height: 20)
        subLabel.frame = CGRect(x: 0, y: s + 27, width: s, height: 18)
    }
}

extension ShelfHeroCard: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let y = max(0, scrollView.contentOffset.y)
        _ = y
        // 顶栏只有玻璃按钮：不加底色、不做紧凑标题、背景始终是主色底
    }
}


// MARK: - ⑥ 大卡 · 艺人电台（261×348：深底 + 主圆头像 + 2 个叠加小圆 + music 角标 + 底部两行字）

final class ShelfHeroRadioCard: UIControl {
    private let grad = CAGradientLayer()
    private let mainCircle = CardArt.make(0)
    private let mainPlaceholder = CardArt.note(40)
    private var smallCircles: [UIImageView] = []
    private let badgeIcon = UIImageView(image: UIImage(systemName: "music.note"))
    private let badgeLabel = UILabel()
    private let subLabel = UILabel()
    private let titleLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.cornerRadius = ShelfToken.radiusLarge
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        grad.startPoint = CGPoint(x: 0.2, y: 0)
        grad.endPoint = CGPoint(x: 0.85, y: 1)
        layer.addSublayer(grad)

        mainCircle.backgroundColor = UIColor(white: 0.78, alpha: 1)
        mainCircle.clipsToBounds = true
        addSubview(mainCircle)
        mainPlaceholder.tintColor = UIColor(white: 0.4, alpha: 1)
        mainPlaceholder.contentMode = .center
        addSubview(mainPlaceholder)

        badgeIcon.tintColor = .white
        badgeIcon.contentMode = .scaleAspectFit
        addSubview(badgeIcon)
        badgeLabel.text = "music"
        badgeLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        badgeLabel.textColor = .white
        badgeLabel.textAlignment = .right
        addSubview(badgeLabel)

        subLabel.font = .systemFont(ofSize: 14, weight: .regular)
        subLabel.textColor = UIColor.white.withAlphaComponent(0.85)
        subLabel.numberOfLines = 1
        addSubview(subLabel)
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.numberOfLines = 2
        addSubview(titleLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ item: ShelfItem) {
        // 用 item.tint 做渐变（专属精选推荐里每张电台卡颜色不同）
        let tint = item.tint
        grad.colors = [tint.cgColor, tint.withAlphaComponent(0.45).cgColor]
        subLabel.text = item.subtitle
        titleLabel.text = item.title
        CardArt.load(item.artwork, into: mainCircle, placeholder: mainPlaceholder)
        smallCircles.forEach { $0.removeFromSuperview() }
        smallCircles.removeAll()
        for url in item.extraAvatars.prefix(2) where !url.isEmpty {
            let c = CardArt.make(0)
            c.backgroundColor = UIColor(white: 0.82, alpha: 1)
            c.clipsToBounds = true
            addSubview(c)
            CardArt.load(url, into: c, placeholder: nil)
            smallCircles.append(c)
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width, h = bounds.height
        grad.frame = bounds
        let md = w * 0.56
        mainCircle.frame = CGRect(x: (w - md) / 2, y: h * 0.10, width: md, height: md)
        mainCircle.layer.cornerRadius = md / 2
        mainPlaceholder.frame = mainCircle.frame
        badgeLabel.frame = CGRect(x: w - 84, y: 18, width: 66, height: 18)
        badgeIcon.frame = CGRect(x: w - 102, y: 20, width: 14, height: 14)
        let sd = w * 0.28
        if smallCircles.count >= 1 {
            smallCircles[0].frame = CGRect(x: w - sd - 18, y: h * 0.46, width: sd, height: sd)
            smallCircles[0].layer.cornerRadius = sd / 2
        }
        if smallCircles.count >= 2 {
            smallCircles[1].frame = CGRect(x: w - sd - 18 - sd * 0.86, y: h * 0.60, width: sd, height: sd)
            smallCircles[1].layer.cornerRadius = sd / 2
        }
        subLabel.frame = CGRect(x: 18, y: h - 74, width: w - 36, height: 20)
        titleLabel.frame = CGRect(x: 18, y: h - 52, width: w - 36, height: 54)
    }
}
