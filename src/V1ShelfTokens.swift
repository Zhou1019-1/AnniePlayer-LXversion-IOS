#if os(iOS)
// 安妮 V1 · 陈列设计 Token（2026-12-04，按 Apple Music 录屏实测）
//
// 全部数值来自 ffmpeg 抽帧 + 像素测量（1260×2736，3px = 1pt），
// 取证图见 am-ios-re/视频取证/。**不要凭感觉改这里**——改之前先重新量。
//
// 与旧版 V1Shelf（我在 12-04 早些时候写的）的区别：
//   · 旧版只有一个 0.62 屏宽通用卡 → 错
//   · 这里按录屏拆成：大卡 261×348 / 方卡 170 / 方卡 184 / 全宽 380，且间距、露角分别固定

import UIKit

enum ShelfToken {
    // MARK: 页面骨架
    /// 页面左右边距（实测：最新发行卡 x=20.0，右边缘 400.0）
    static let side: CGFloat = 20
    /// 屏幕宽 420 时内容宽 380
    static func contentWidth(screen: CGFloat) -> CGFloat { screen - side * 2 }

    // MARK: 段落
    /// Section 标题字号（实测文字带 16.7pt ≈ 20pt 字号）
    static let sectionTitleFont: CGFloat = 20
    /// 段标题可选副标题
    static let sectionSubFont: CGFloat = 15
    /// 标题带 → 卡片顶（实测 158.3 → 175.0）
    static let headerToCards: CGFloat = 16.7
    /// 卡片底 → 下一段标题（实测 522.7 → 560.0）
    static let sectionGap: CGFloat = 37.3

    // MARK: 卡片尺寸（实测）
    static let heroW: CGFloat = 261
    static let heroH: CGFloat = 348
    static let squareS: CGFloat = 170          // 多数段
    static let squareTwoUp: CGFloat = 184      // 两列铺满段：20+184+12+184+20 = 420
    static let fullWidthW: CGFloat = 380       // 左右各 20
    static let fullWidthH: CGFloat = 340       // 录屏该帧被截断，暂用 340（待复核）
    static let featureS: CGFloat = 170
    static let radioS: CGFloat = 170
    static let moodS: CGFloat = 170

    // MARK: 间距 / 圆角
    static let cardGap: CGFloat = 12
    /// 横向列表右侧露出的下一张宽度（实测：420-(20+170+12+170+12) = 36）
    static let peekSquare: CGFloat = 36
    /// 大卡露角（实测：420-(20+261+12) = 127）
    static let peekHero: CGFloat = 127
    static let radiusSmall: CGFloat = 8        // 方卡
    static let radiusLarge: CGFloat = 14       // 大卡
    /// 手机屏幕圆角：运行时向 UIScreen 取真实值（私有键 `_displayCornerRadius`），取不到才退回 55。
    /// 写死数值在不同机型上对不上（用户实测 55 就不是本机的圆角）。
    static let screenCorner: CGFloat = {
        let screen = UIScreen.main
        let sel = Selector(("_displayCornerRadius"))
        if screen.responds(to: sel),
           let v = screen.value(forKey: "_displayCornerRadius") as? CGFloat, v > 8 {
            NSLog("[token] screenCorner=\(v)")
            return v
        }
        NSLog("[token] screenCorner fallback 55")
        return 55
    }()
    static let radiusFull: CGFloat = 16        // 全宽专题

    // MARK: 卡片文字
    static let cardTitleFont: CGFloat = 15     // 卡片下标题（文字带 11–12pt 高）
    static let cardSubFont: CGFloat = 13
    static let cardTitleLines = 2
    static let cardSubLines = 2
    static let heroTitleFont: CGFloat = 26     // 大卡标题（估，录屏 26–30）
    static let heroDescFont: CGFloat = 12
    static let featureLabelFont: CGFloat = 17  // 创作人卡上的标签
    static let fullTitleFont: CGFloat = 30     // 全宽专题主标题

    // MARK: 歌曲行（歌单详情实测）
    static let rowPitch: CGFloat = 60.5
    static let rowTitleFont: CGFloat = 17
    static let rowSubFont: CGFloat = 15
    static let rowIndexFont: CGFloat = 15
    /// 序号列左起 x（实测 23.3），序号列宽
    static let rowIndexX: CGFloat = 23.5
    static let rowIndexW: CGFloat = 26

    // MARK: 页面标题
    static let pageTitleFont: CGFloat = 34     // 实测文字带 71.7..108.0（36.7 高）
}

// MARK: - 内容类型 / 路由

/// 卡片背后是什么内容 —— 决定用哪种卡、点进去是哪个页面
enum ShelfKind: String {
    case album, playlist, artist, radio, mood, editorial, track
}

/// 卡片的数据包：不管什么卡，都从这里取，卡只负责“怎么画”
struct ShelfItem {
    var kind: ShelfKind = .album
    var id: String = ""
    var title: String = ""
    var subtitle: String = ""
    var artwork: String = ""
    /// 电台/创作人卡用：叠加的小头像
    var extraAvatars: [String] = []
    /// 创作人卡的品牌底色
    var tint: UIColor = UIColor(white: 0.22, alpha: 1)
    /// 歌曲行用
    var index: Int = 0
    var duration: String = ""
    /// 第三行/推荐理由（方卡副标题位、歌曲行第三行）
    var mono: String = ""
    /// 推荐理由放第一行还是第三行（混搭歌单放第三行）
    var reasonTop: Bool = true
    var raw: [String: Any] = [:]
}


/// 段落语境：决定这一段用哪种卡（同一份数据在不同段可以是不同卡）
enum ShelfContext {
    case featured      // 专属精选推荐（大卡）
    case recent        // 最近播放（170 方卡）
    case newReleases   // 最新发行（184 两列）
    case creator       // 创作人（色块+肖像）
    case radio         // 艺人电台（多人头像）
    case mood          // 心情主题（渐变）
    case editorial     // 全宽专题
    case classical     // 古典/垂类方卡
    case tracks        // 歌曲行
    case editorialTop  // 编辑大卡（大字在中上部）
    case artists       // 艺人卡（方底+圆头像）
    case mixed         // 混合段：同一段里按内容类型换卡（最近播放）
}

// MARK: - 首页 Section 配置（数据驱动，2026-12-04）
//
// 主页不写死顺序：由 [HomeSection] 决定「栏目/卡型/数据/排序/数量/是否横向/露角/落脚/条件/更新时间」。

enum HomeCardKind {
    case heroRelease      // C1 大卡·发行
    case heroEditorial    // C2 大卡·编辑
    case square           // C3 方卡 170
    case squareTwoUp      // C4 方卡 184（两列铺满）
    case creator          // C5 创作人
    case radio            // C6 艺人电台
    case mood             // C7 心情
    case artist           // C8 艺人（方底+圆头像）
    case trackRow         // C9 歌曲行
    case fullWidth        // 全宽专题
}

struct HomeSection {
    var id: String
    var title: String
    var subtitle: String = ""
    var card: HomeCardKind
    var items: [ShelfItem]
    var limit: Int = 8
    var horizontal: Bool = true
    var allowPeek: Bool = true
    var destination: String = ""       // 段标题点击去处（详情页标识）
    var condition: Bool = true          // 展示条件
    var updatedAt: Date = Date()
    var source: String = "local"        // local / kugou / editorial / rec
}
#endif
