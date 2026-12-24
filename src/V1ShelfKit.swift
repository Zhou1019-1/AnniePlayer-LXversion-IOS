#if os(iOS)
// 安妮 V1 · 陈列组件库（2026-12-04）
//
// 从「陈列试验台」产品化出来的六个单元，页面只负责组合：
//   ① Hero 大图头 1.56:1      ② 段落标题（20sp + 副标题 + 查看全部）
//   ③ 露角轮播（方卡 / 竖卡）  ④ 网格（2/3 列）
//   ⑤ 圆形卡横排（艺人）       ⑥ 单列行（64 图 + 三行字）
//
// 尺寸口径：AM 安卓版 7.0.3 dimens（i2OS 是 SwiftUI，量不到），只用于元素造型，
// 不决定页面怎么转场（转场按 iOS 自己的做法）。
// 开关：V1Layout.isV2（默认开），关掉即回退旧界面。

import UIKit

// MARK: - 开关

enum V1Layout {
    private static let key = "v1.layout.v2"

    /// 新版陈列（主页/新发现/资料库改版）。
    /// 2026-12-04：默认**关**（旧版是已验收的界面；新版还没通过对照视频的验收，
    /// 只在原型阶段开）。开关在 设置 → 关于 → 新版陈列。
    static var isV2: Bool {
        get {
            if UserDefaults.standard.object(forKey: key) == nil { return true }
            return UserDefaults.standard.bool(forKey: key)
        }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - 尺寸常量（AM 口径）

enum V1Shelf {
    static let side: CGFloat = 16
    static let gridGap: CGFloat = 16
    static let cardGap: CGFloat = 12
    static let peek: CGFloat = 24
    static let artRadius: CGFloat = 5
    static let rowArt: CGFloat = 64
    static let rowPadV: CGFloat = 12
    static let sectionGap: CGFloat = 28
    static let titleTop: CGFloat = 13
    static let titleBottom: CGFloat = 10
    static let heroRatio: CGFloat = 1.56
}

// MARK: - 数据项

struct V1ShelfItem {
    var title: String = ""
    var subtitle: String = ""
    var artwork: String = ""
    var symbol: String = ""          // 没有封面时的占位符号
    var mono: String = ""            // 圆卡首字
    var raw: [String: Any] = [:]     // 原始数据（点击时用）

    static func song(_ s: [String: Any]) -> V1ShelfItem {
        V1ShelfItem(title: (s["title"] as? String) ?? (s["name"] as? String) ?? "",
                    subtitle: (s["artist"] as? String) ?? (s["singer"] as? String) ?? "",
                    artwork: (s["cover"] as? String) ?? (s["img"] as? String) ?? "",
                    symbol: "music.note",
                    raw: s)
    }

    static func album(_ a: [String: Any]) -> V1ShelfItem {
        V1ShelfItem(title: (a["name"] as? String) ?? "",
                    subtitle: (a["artist"] as? String) ?? (a["singer"] as? String) ?? "",
                    artwork: (a["cover"] as? String) ?? (a["img"] as? String)
                        ?? (a["image"] as? String) ?? (a["artworkUrl"] as? String) ?? "",
                    symbol: "opticaldisc",
                    raw: a)
    }

    static func playlist(_ p: [String: Any]) -> V1ShelfItem {
        V1ShelfItem(title: (p["name"] as? String) ?? "",
                    subtitle: (p["countText"] as? String) ?? (p["subtitle"] as? String) ?? "",
                    artwork: (p["cover"] as? String) ?? (p["img"] as? String)
                        ?? (p["image"] as? String) ?? "",
                    symbol: "music.note.list",
                    raw: p)
    }

    static func artist(_ name: String, artwork: String = "") -> V1ShelfItem {
        V1ShelfItem(title: name, subtitle: "", artwork: artwork,
                    symbol: "person.fill", mono: String(name.prefix(1)), raw: ["name": name])
    }
}

// MARK: - ① Hero 大图头

final class V1ShelfHeroView: UIControl {
    private let img = UIImageView()
    private let placeholder = UIImageView()
    private let scrim = UIView()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let playDisc = UIView()
    private let playGlyph = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = UIColor(white: 0.13, alpha: 1)

        img.contentMode = .scaleAspectFill
        img.clipsToBounds = true
        addSubview(img)

        placeholder.contentMode = .scaleAspectFit
        placeholder.tintColor = UIColor.white.withAlphaComponent(0.35)
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 54, weight: .regular)
        addSubview(placeholder)

        scrim.isUserInteractionEnabled = false
        addSubview(scrim)

        titleLabel.font = .systemFont(ofSize: 26, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.numberOfLines = 2
        addSubview(titleLabel)

        subLabel.font = .systemFont(ofSize: 15)
        subLabel.textColor = UIColor.white.withAlphaComponent(0.82)
        subLabel.numberOfLines = 1
        addSubview(subLabel)

        playDisc.backgroundColor = UIColor.white.withAlphaComponent(0.20)
        playDisc.isUserInteractionEnabled = false
        addSubview(playDisc)
        playGlyph.image = UIImage(systemName: "play.fill",
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .bold))
        playGlyph.tintColor = .white
        playGlyph.contentMode = .center
        playDisc.addSubview(playGlyph)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ item: V1ShelfItem) {
        titleLabel.text = item.title
        subLabel.text = item.subtitle
        V1ArtworkBinder.bind(V1Artwork.resolve(item.artwork, placeholder: .playlist),
                             imageView: img, placeholder: placeholder,
                             placeholderKind: .playlist,
                             placeholderSymbol: item.symbol.isEmpty ? "music.note" : item.symbol) { [weak self] ok in
            self?.img.isHidden = !ok      // 占位是 imageView 上的自绘封面，图到了才露出 img
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        img.frame = bounds
        placeholder.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height * 0.7)
        scrim.frame = bounds
        if scrim.layer.sublayers?.first as? CAGradientLayer == nil {
            let g = CAGradientLayer()
            g.colors = [UIColor.black.withAlphaComponent(0).cgColor,
                        UIColor.black.withAlphaComponent(0.18).cgColor,
                        UIColor.black.withAlphaComponent(0.78).cgColor]
            g.locations = [0, 0.42, 1]
            scrim.layer.addSublayer(g)
            layoutSubviews()
            return
        }
        (scrim.layer.sublayers?.first as? CAGradientLayer)?.frame = scrim.bounds
        let baseY = bounds.height - 62
        titleLabel.frame = CGRect(x: V1Shelf.side, y: baseY, width: bounds.width - V1Shelf.side * 2 - 56, height: 33)
        subLabel.frame = CGRect(x: V1Shelf.side, y: baseY + 35, width: bounds.width - V1Shelf.side * 2 - 56, height: 20)
        let d: CGFloat = 36
        playDisc.frame = CGRect(x: bounds.width - V1Shelf.side - d, y: baseY + 10, width: d, height: d)
        playDisc.layer.cornerRadius = d / 2
        playGlyph.frame = CGRect(x: d / 2 - 8, y: d / 2 - 8, width: 16, height: 16)
    }
}

// MARK: - ② 段落标题

final class V1ShelfHeaderView: UIView {
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let moreButton = UIButton(type: .system)
    var onMore: (() -> Void)?

    static func height(subtitle: String) -> CGFloat {
        V1Shelf.titleTop + 25 + (subtitle.isEmpty ? 0 : 21) + V1Shelf.titleBottom
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.font = .systemFont(ofSize: 20, weight: .bold)
        titleLabel.textColor = .label
        addSubview(titleLabel)
        subLabel.font = .systemFont(ofSize: 15)
        subLabel.textColor = .secondaryLabel
        addSubview(subLabel)
        moreButton.setTitle("查看全部", for: .normal)
        moreButton.titleLabel?.font = .systemFont(ofSize: 15)
        moreButton.setTitleColor(UIColor(red: 0.98, green: 0.24, blue: 0.42, alpha: 1), for: .normal)
        moreButton.addTarget(self, action: #selector(tapMore), for: .touchUpInside)
        addSubview(moreButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapMore() { onMore?() }

    func set(title: String, subtitle: String, showMore: Bool = true) {
        titleLabel.text = title
        subLabel.text = subtitle
        subLabel.isHidden = subtitle.isEmpty
        moreButton.isHidden = !showMore
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        titleLabel.frame = CGRect(x: 0, y: V1Shelf.titleTop, width: w - 84, height: 25)
        var y = V1Shelf.titleTop + 25
        if !subLabel.isHidden {
            subLabel.frame = CGRect(x: 0, y: y, width: w - 84, height: 21)
            y += 21
        }
        moreButton.frame = CGRect(x: w - 86, y: V1Shelf.titleTop - 2, width: 86, height: 28)
    }
}

// MARK: - ③ 方卡 / 竖卡

final class V1ShelfCardView: UIControl {
    private let art = UIImageView()
    private let placeholder = UIImageView()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    var portrait = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        art.contentMode = .scaleAspectFill
        art.clipsToBounds = true
        art.layer.cornerRadius = V1Shelf.artRadius
        art.layer.cornerCurve = .continuous
        art.backgroundColor = UIColor(white: 0.16, alpha: 1)
        addSubview(art)

        placeholder.contentMode = .scaleAspectFit
        placeholder.tintColor = UIColor.white.withAlphaComponent(0.3)
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 26, weight: .regular)
        addSubview(placeholder)

        titleLabel.font = .systemFont(ofSize: 15)
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 2
        addSubview(titleLabel)

        subLabel.font = .systemFont(ofSize: 13)
        subLabel.textColor = .secondaryLabel
        subLabel.numberOfLines = 1
        addSubview(subLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ item: V1ShelfItem) {
        titleLabel.text = item.title
        subLabel.text = item.subtitle
        subLabel.isHidden = item.subtitle.isEmpty
        V1ArtworkBinder.bind(V1Artwork.resolve(item.artwork, placeholder: .album),
                             imageView: art, placeholder: placeholder,
                             placeholderKind: .album,
                             placeholderSymbol: item.symbol.isEmpty ? "music.note" : item.symbol)
    }

    static func height(width: CGFloat, portrait: Bool) -> CGFloat {
        let artH = portrait ? width * 1.5 : width
        return artH + 8 + 38 + 18
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let artH = portrait ? bounds.width * 1.5 : bounds.width
        art.frame = CGRect(x: 0, y: 0, width: bounds.width, height: artH)
        placeholder.frame = art.frame
        let ty = artH + 8
        titleLabel.frame = CGRect(x: 0, y: ty, width: bounds.width, height: subLabel.isHidden ? 36 : 38)
        subLabel.frame = CGRect(x: 0, y: bounds.height - 18, width: bounds.width, height: 18)
    }
}

// MARK: - ④ 网格

final class V1ShelfGridView: UIView {
    private var cells: [V1ShelfCardView] = []
    private let columns: Int
    private let portrait: Bool
    private var items: [V1ShelfItem] = []
    var onTap: ((Int) -> Void)?

    init(columns: Int = 2, portrait: Bool = false) {
        self.columns = columns
        self.portrait = portrait
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ items: [V1ShelfItem]) {
        self.items = items
        cells.forEach { $0.removeFromSuperview() }
        cells.removeAll()
        for (i, it) in items.enumerated() {
            let c = V1ShelfCardView()
            c.portrait = portrait
            c.set(it)
            c.tag = i
            c.addTarget(self, action: #selector(tapCell(_:)), for: .touchUpInside)
            addSubview(c)
            cells.append(c)
        }
        setNeedsLayout()
    }

    @objc private func tapCell(_ c: UIControl) { onTap?(c.tag) }

    static func height(width: CGFloat, columns: Int, portrait: Bool, count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        let colW = (width - V1Shelf.gridGap * CGFloat(columns - 1)) / CGFloat(columns)
        let cellH = V1ShelfCardView.height(width: colW, portrait: portrait)
        let rows = (count + columns - 1) / columns
        return CGFloat(rows) * cellH + CGFloat(max(0, rows - 1)) * 20
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard columns > 0 else { return }
        let colW = (bounds.width - V1Shelf.gridGap * CGFloat(columns - 1)) / CGFloat(columns)
        let cellH = V1ShelfCardView.height(width: colW, portrait: portrait)
        for (i, c) in cells.enumerated() {
            let r = i / columns, col = i % columns
            c.frame = CGRect(x: CGFloat(col) * (colW + V1Shelf.gridGap),
                             y: CGFloat(r) * (cellH + 20),
                             width: colW, height: cellH)
        }
    }
}

// MARK: - ⑤ 露角轮播

final class V1ShelfCarouselView: UIView {
    private let scroll = UIScrollView()
    private var cells: [V1ShelfCardView] = []
    private var items: [V1ShelfItem] = []
    private let portrait: Bool
    private let cardW: CGFloat
    var onTap: ((Int) -> Void)?

    init(cardWidth: CGFloat, portrait: Bool = false) {
        self.cardW = cardWidth
        self.portrait = portrait
        super.init(frame: .zero)
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInset = UIEdgeInsets(top: 0, left: V1Shelf.side, bottom: 0, right: V1Shelf.side)
        scroll.decelerationRate = .fast
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ items: [V1ShelfItem]) {
        self.items = items
        cells.forEach { $0.removeFromSuperview() }
        cells.removeAll()
        for (i, it) in items.enumerated() {
            let c = V1ShelfCardView()
            c.portrait = portrait
            c.set(it)
            c.tag = i
            c.addTarget(self, action: #selector(tapCell(_:)), for: .touchUpInside)
            scroll.addSubview(c)
            cells.append(c)
        }
        setNeedsLayout()
    }

    @objc private func tapCell(_ c: UIControl) { onTap?(c.tag) }

    static func height(cardWidth: CGFloat, portrait: Bool) -> CGFloat {
        V1ShelfCardView.height(width: cardWidth, portrait: portrait)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scroll.frame = bounds
        let h = V1ShelfCardView.height(width: cardW, portrait: portrait)
        for (i, c) in cells.enumerated() {
            c.frame = CGRect(x: CGFloat(i) * (cardW + V1Shelf.cardGap), y: 0, width: cardW, height: h)
        }
        scroll.contentSize = CGSize(width: max(0, CGFloat(cells.count) * (cardW + V1Shelf.cardGap) - V1Shelf.cardGap),
                                    height: h)
    }
}

// MARK: - ⑥ 圆形卡横排

final class V1ShelfCircleCell: UIControl {
    static let size: CGFloat = 64
    static let width: CGFloat = 78
    static let height: CGFloat = 104

    private let art = UIImageView()
    private let mono = UILabel()
    private let nameLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        art.contentMode = .scaleAspectFill
        art.clipsToBounds = true
        art.layer.cornerRadius = V1ShelfCircleCell.size / 2
        art.backgroundColor = UIColor(white: 0.18, alpha: 1)
        addSubview(art)
        mono.font = .systemFont(ofSize: 24, weight: .semibold)
        mono.textColor = UIColor.white.withAlphaComponent(0.9)
        mono.textAlignment = .center
        addSubview(mono)
        nameLabel.font = .systemFont(ofSize: 12)
        nameLabel.textColor = .label
        nameLabel.textAlignment = .center
        nameLabel.numberOfLines = 2
        addSubview(nameLabel)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ item: V1ShelfItem) {
        nameLabel.text = item.title
        mono.text = item.mono
        mono.isHidden = false
        V1ArtworkBinder.bind(V1Artwork.resolve(item.artwork, placeholder: .artist),
                             imageView: art, placeholder: nil,
                             placeholderKind: .artist) { [weak self] ok in
            self?.mono.isHidden = ok
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = V1ShelfCircleCell.size
        art.frame = CGRect(x: (bounds.width - s) / 2, y: 0, width: s, height: s)
        mono.frame = art.frame
        nameLabel.frame = CGRect(x: 0, y: s + 6, width: bounds.width, height: 34)
    }
}

final class V1ShelfCircleRow: UIView {
    private let scroll = UIScrollView()
    private var cells: [V1ShelfCircleCell] = []
    var onTap: ((Int) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.showsHorizontalScrollIndicator = false
        scroll.contentInset = UIEdgeInsets(top: 0, left: V1Shelf.side, bottom: 0, right: V1Shelf.side)
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ items: [V1ShelfItem]) {
        cells.forEach { $0.removeFromSuperview() }
        cells.removeAll()
        for (i, it) in items.enumerated() {
            let c = V1ShelfCircleCell()
            c.set(it)
            c.tag = i
            c.addTarget(self, action: #selector(tapCell(_:)), for: .touchUpInside)
            scroll.addSubview(c)
            cells.append(c)
        }
        setNeedsLayout()
    }

    @objc private func tapCell(_ c: UIControl) { onTap?(c.tag) }

    static let height: CGFloat = V1ShelfCircleCell.height

    override func layoutSubviews() {
        super.layoutSubviews()
        scroll.frame = bounds
        for (i, c) in cells.enumerated() {
            c.frame = CGRect(x: CGFloat(i) * (V1ShelfCircleCell.width + 12), y: 0,
                             width: V1ShelfCircleCell.width, height: V1ShelfCircleCell.height)
        }
        scroll.contentSize = CGSize(width: max(0, CGFloat(cells.count) * (V1ShelfCircleCell.width + 12) - 12),
                                    height: V1ShelfCircleCell.height)
    }
}

// MARK: - ⑦ 单列行

final class V1ShelfRowCell: UIControl {
    static let height: CGFloat = V1Shelf.rowArt + V1Shelf.rowPadV * 2

    private let art = UIImageView()
    private let placeholder = UIImageView()
    private let titleLabel = UILabel()
    private let subLabel = UILabel()
    private let thirdLabel = UILabel()
    private let moreButton = UIButton(type: .system)
    private let sep = UIView()
    var onMore: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        art.contentMode = .scaleAspectFill
        art.clipsToBounds = true
        art.layer.cornerRadius = V1Shelf.artRadius
        art.layer.cornerCurve = .continuous
        art.backgroundColor = UIColor(white: 0.16, alpha: 1)
        addSubview(art)

        placeholder.contentMode = .scaleAspectFit
        placeholder.tintColor = UIColor.white.withAlphaComponent(0.3)
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        addSubview(placeholder)

        titleLabel.font = .systemFont(ofSize: 17)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)

        subLabel.font = .systemFont(ofSize: 15)
        subLabel.textColor = .secondaryLabel
        subLabel.lineBreakMode = .byTruncatingTail
        addSubview(subLabel)

        thirdLabel.font = .systemFont(ofSize: 13)
        thirdLabel.textColor = .secondaryLabel
        thirdLabel.lineBreakMode = .byTruncatingTail
        addSubview(thirdLabel)

        moreButton.setImage(UIImage(systemName: "ellipsis",
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)),
                            for: .normal)
        moreButton.tintColor = .secondaryLabel
        moreButton.addTarget(self, action: #selector(tapMore), for: .touchUpInside)
        addSubview(moreButton)

        sep.backgroundColor = .separator
        addSubview(sep)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func tapMore() { onMore?() }

    func set(_ item: V1ShelfItem) {
        titleLabel.text = item.title
        subLabel.text = item.subtitle
        thirdLabel.text = item.mono
        thirdLabel.isHidden = item.mono.isEmpty
        V1ArtworkBinder.bind(V1Artwork.resolve(item.artwork, placeholder: .missing),
                             imageView: art, placeholder: placeholder,
                             placeholderKind: .missing,
                             placeholderSymbol: item.symbol.isEmpty ? "music.note" : item.symbol)
    }

    func showSeparator(_ on: Bool) { sep.isHidden = !on }

    override func layoutSubviews() {
        super.layoutSubviews()
        art.frame = CGRect(x: 0, y: (bounds.height - V1Shelf.rowArt) / 2,
                           width: V1Shelf.rowArt, height: V1Shelf.rowArt)
        placeholder.frame = art.frame
        let tx = V1Shelf.rowArt + 16
        let tw = bounds.width - tx - 34
        titleLabel.frame = CGRect(x: tx, y: 14, width: tw, height: 21)
        subLabel.frame = CGRect(x: tx, y: thirdLabel.isHidden ? 37 : 35, width: tw, height: 19)
        thirdLabel.frame = CGRect(x: tx, y: 54, width: tw, height: 17)
        moreButton.frame = CGRect(x: bounds.width - 34, y: (bounds.height - 30) / 2, width: 30, height: 30)
        sep.frame = CGRect(x: tx, y: bounds.height - 0.5, width: bounds.width - tx, height: 0.5)
    }
}

// MARK: - 组装基类：页 = 段落序列

class V1ShelfPageController: UIViewController {
    let scroll = UIScrollView()
    let content = UIView()
    /// 页面的段落栈（顺序即陈列顺序）
    private(set) var sections: [UIView] = []
    /// 大标题（34pt）+ 右上角按钮区
    let bigTitle = UILabel()
    let headAccessory = UIStackView()
    private let header = UIView()

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = V1CustomBG.hasBackground ? .clear : .systemBackground

        scroll.alwaysBounceVertical = true
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .always
        view.addSubview(scroll)
        scroll.addSubview(content)

        bigTitle.font = .systemFont(ofSize: 34, weight: .bold)
        bigTitle.textColor = .label
        headAccessory.axis = .horizontal
        headAccessory.spacing = 10
        headAccessory.alignment = .center
        header.addSubview(bigTitle)
        header.addSubview(headAccessory)
        view.addSubview(header)

        let rc = UIRefreshControl()
        rc.tintColor = .white
        rc.addTarget(self, action: #selector(pullRefresh), for: .valueChanged)
        scroll.refreshControl = rc
    }

    @objc func pullRefresh() {}

    /// 顶部大标题区高度（不含安全区）
    var headerHeight: CGFloat { 56 }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safeTop = view.safeAreaInsets.top
        let w = view.bounds.width
        header.frame = CGRect(x: 0, y: safeTop, width: w, height: headerHeight)
        bigTitle.frame = CGRect(x: V1Shelf.side, y: headerHeight - 44, width: w - V1Shelf.side * 2 - 96, height: 41)
        headAccessory.frame = CGRect(x: w - V1Shelf.side - 88, y: headerHeight - 41, width: 88, height: 38)
        let top = safeTop + headerHeight
        scroll.frame = CGRect(x: 0, y: top, width: w, height: view.bounds.height - top)
        layoutSections()
    }

    private func layoutSections() {
        let w = view.bounds.width
        var y: CGFloat = 0
        for s in sections {
            let h = s.frame.height
            s.frame = CGRect(x: 0, y: y, width: w, height: h)
            y += h + V1Shelf.sectionGap
        }
        content.frame = CGRect(x: 0, y: 0, width: w, height: y + 120)
        scroll.contentSize = CGSize(width: w, height: y + 120)
    }

    func removeAllSections() {
        sections.forEach { $0.removeFromSuperview() }
        sections.removeAll()
    }

    /// 加一个「段落标题 + 内容」；内容宽度 = 屏宽 - 32
    @discardableResult
    func addSection(title: String, subtitle: String = "", showMore: Bool = true,
                    onMore: (() -> Void)? = nil,
                    builder: (CGFloat) -> (UIView, CGFloat)) -> UIView {
        let w = view.bounds.width == 0 ? UIScreen.main.bounds.width : view.bounds.width
        let innerW = w - V1Shelf.side * 2
        let wrap = UIView()
        let headH = V1ShelfHeaderView.height(subtitle: subtitle)
        let head = V1ShelfHeaderView(frame: CGRect(x: V1Shelf.side, y: 0, width: innerW, height: headH))
        head.set(title: title, subtitle: subtitle, showMore: showMore)
        head.onMore = onMore
        let (body, bodyH) = builder(innerW)
        body.frame = CGRect(x: V1Shelf.side, y: headH, width: innerW, height: bodyH)
        wrap.addSubview(head)
        wrap.addSubview(body)
        wrap.frame = CGRect(x: 0, y: 0, width: w, height: headH + bodyH)
        content.addSubview(wrap)
        sections.append(wrap)
        return body
    }

    /// 加一个不含标题的整宽块（Hero 之类）
    func addFullBleed(height: CGFloat, builder: (CGFloat) -> UIView) {
        let w = view.bounds.width == 0 ? UIScreen.main.bounds.width : view.bounds.width
        let v = builder(w)
        v.frame = CGRect(x: 0, y: 0, width: w, height: height)
        content.addSubview(v)
        sections.append(v)
    }
}
#endif
