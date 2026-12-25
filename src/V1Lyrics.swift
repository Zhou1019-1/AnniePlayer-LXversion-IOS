#if os(iOS)
// 安妮 V1 · 歌词模式（原生）
//
// 2026-11-18 主人的顺序：先把歌词模式做好，再做主页。
// 设计对着 AM 的做法：
//   · 歌词是**一行一个区块**，当前句固定停在同一个高度（基准线）
//   · 换句时用非线性动画（先快后慢）把整列往上推，不是"滚动"
//   · 当前句有 KTV 推进色：按"本句时长 ÷ 字数"逐字填充
//   · 点任意一句 → 该句滑到基准线并跳转播放进度（不是从头滚）
// 这里只做渲染 + 跟随 + 点击跳转；时间源是 AudioEngine.currentTime。

import UIKit
import CoreImage

// MARK: - LRC 解析

struct V1LyricLine {
    var time: TimeInterval
    var text: String
}

enum V1Lyric {
    /// 解析 LRC：支持 [mm:ss.xx] / 一行多时间戳 / 忽略元信息行
    static func parse(_ raw: String) -> [V1LyricLine] {
        var out: [V1LyricLine] = []
        for line in raw.split(separator: "\n") {
            let s = String(line)
            guard let closeIdx = s.firstIndex(of: "]") else { continue }
            let head = String(s[s.startIndex...closeIdx])
            let text = String(s[s.index(after: closeIdx)...]).trimmingCharacters(in: .whitespaces)
            var times: [TimeInterval] = []
            var rest = Substring(head)
            while let open = rest.firstIndex(of: "["), let close = rest.firstIndex(of: "]") {
                let inner = rest[rest.index(after: open)..<close]
                if let t = parseStamp(String(inner)) { times.append(t) }
                rest = rest[rest.index(after: close)...]
            }
            guard !text.isEmpty, !times.isEmpty else { continue }
            for t in times { out.append(V1LyricLine(time: t, text: text)) }
        }
        out.sort { $0.time < $1.time }
        return out
    }

    private static func parseStamp(_ s: String) -> TimeInterval? {
        let parts = s.split(separator: ":")
        guard parts.count >= 2 else { return nil }
        guard let m = Double(parts[0]) else { return nil }
        guard let sec = Double(parts[1]) else { return nil }
        return m * 60 + sec
    }
}

// MARK: - 单行歌词（KTV 推进）

final class V1LyricLineView: UIView {
    private let base = UILabel()
    private let fill = UILabel()
    private let blurred = UIImageView()      // 非当前句：整句做成高斯模糊的图片
    private let maskLayer = CALayer()
    private var progress: CGFloat = 0
    private var active = false
    private var blurredOn = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        for l in [base, fill] {
            l.numberOfLines = 0
            l.textAlignment = .left
            l.font = .systemFont(ofSize: 34, weight: .semibold)
            l.translatesAutoresizingMaskIntoConstraints = false
            addSubview(l)
            NSLayoutConstraint.activate([
                l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0),
                l.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 0),
                l.topAnchor.constraint(equalTo: topAnchor),
                l.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        base.textColor = UIColor.white.withAlphaComponent(0.34)
        fill.textColor = .white
        fill.layer.mask = maskLayer
        maskLayer.backgroundColor = UIColor.white.cgColor

        blurred.contentMode = .topLeft
        blurred.isHidden = true
        blurred.translatesAutoresizingMaskIntoConstraints = false
        addSubview(blurred)
        NSLayoutConstraint.activate([
            blurred.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0),
            blurred.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 0),
            blurred.topAnchor.constraint(equalTo: topAnchor),
            blurred.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    /// 把这一句渲染成高斯模糊的图片（外面带缓存，同一句只算一次）
    func renderBlurred(font: UIFont, radius: CGFloat = 8) -> UIImage? {
        guard bounds.width > 4, !(base.text ?? "").isEmpty else { return nil }
        let size = bounds.size
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = UIScreen.main.scale
        let sharp = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
            let para = NSMutableParagraphStyle()
            para.alignment = .left
            para.lineBreakMode = .byWordWrapping
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white,
                .paragraphStyle: para,
            ]
            (base.text ?? "").draw(in: CGRect(x: 0, y: 0, width: max(1, size.width), height: size.height),
                                   withAttributes: attrs)
        }
        guard let cg = sharp.cgImage,
              let f = CIFilter(name: "CIGaussianBlur") else { return nil }
        let input = CIImage(cgImage: cg)
        f.setValue(input, forKey: kCIInputImageKey)
        f.setValue(radius, forKey: kCIInputRadiusKey)
        guard let out = f.outputImage else { return nil }
        let ctx = CIContext()
        guard let cgOut = ctx.createCGImage(out, from: input.extent) else { return nil }
        // 注意要带上 scale，否则 3x 图上屏会被放大三倍
        return UIImage(cgImage: cgOut, scale: fmt.scale, orientation: .up)
    }

    func applyBlur(_ image: UIImage?, animated: Bool = false) {
        if let image {
            blurred.image = image
            blurred.isHidden = false
            base.isHidden = false
            blurredOn = true
            let work = { self.blurred.alpha = 1; self.base.alpha = 0 }
            if animated { UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseOut], animations: work) }
            else { work() }
        } else {
            base.isHidden = false
            blurredOn = false
            let work = { self.blurred.alpha = 0; self.base.alpha = 1 }
            if animated { UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseOut], animations: work) }
            else { work(); self.blurred.isHidden = true }
        }
    }

    func setSharp() {
        applyBlur(nil, animated: true)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, active: Bool, fontScale: CGFloat = 1) {
        base.text = text
        fill.text = text
        self.active = active
        // 0.2.1 歌词：当前句大号加粗纯白，其它句同尺寸但很淡（远处更淡）
        let size = (active ? 38.0 : 34.0) * fontScale
        base.font = .systemFont(ofSize: size, weight: active ? .bold : .semibold)
        fill.font = .systemFont(ofSize: size, weight: .bold)
        base.textColor = active ? UIColor.white : UIColor.white.withAlphaComponent(0.16)
        fill.isHidden = !active
        setNeedsLayout()
    }

    /// 0…1：本句唱到哪
    func setProgress(_ p: CGFloat) {
        progress = max(0, min(1, p))
        layoutMask()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutMask()
    }

    private func layoutMask() {
        guard active else { maskLayer.frame = .zero; return }
        let w = bounds.width * progress
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.frame = CGRect(x: 0, y: 0, width: w, height: bounds.height)
        CATransaction.commit()
    }
}

// MARK: - 歌词面板

final class V1LyricsView: UIView {

    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private var lineViews: [V1LyricLineView] = []
    private(set) var lines: [V1LyricLine] = []
    private var currentIndex = -1
    private let baselineY: CGFloat = 0.26   // 当前句停在面板高度的 26%
    private var blurCache: [String: UIImage] = [:]
    private var sharpMode = false           // 拖动歌词时临时关掉模糊
    private var restoreWork: DispatchWorkItem?
    private var userDragging = false
    private let dotsLabel = UILabel()
    private lazy var dotsRow: UIView = {
        let box = UIView()
        dotsLabel.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(dotsLabel)
        NSLayoutConstraint.activate([
            dotsLabel.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            dotsLabel.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            box.heightAnchor.constraint(equalToConstant: 44),
        ])
        return box
    }()
    private var preSong = false
    private var lastLayoutSize: CGSize = .zero
    private var dragStartY: CGFloat = 0
    private var dragNotified = false

    var onSeek: ((TimeInterval) -> Void)?
    /// 点空白（没点到具体句子）时回调：用来切「歌词纯净态」
    var onTapBlank: (() -> Void)?
    /// 用户开始滑动/触摸歌词：用来退出「沉浸」
    var onInteract: (() -> Void)?

    private let feather = CAGradientLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        // 上下边缘羽化：透明 → 实 → 透明，避免歌词在边界被硬裁断
        feather.colors = [UIColor.clear.cgColor, UIColor.white.cgColor,
                          UIColor.white.cgColor, UIColor.clear.cgColor]
        feather.locations = [0, 0.20, 0.80, 1]
        feather.startPoint = CGPoint(x: 0.5, y: 0)
        feather.endPoint = CGPoint(x: 0.5, y: 1)
        layer.mask = feather
        scroll.showsVerticalScrollIndicator = false
        scroll.delegate = self
        scroll.alwaysBounceVertical = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        stack.axis = .vertical
        stack.spacing = 26
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 0),
            stack.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.widthAnchor),
        ])
        dotsLabel.text = "● ● ●"
        dotsLabel.font = .systemFont(ofSize: 22, weight: .bold)
        dotsLabel.textColor = .white
        dotsLabel.textAlignment = .left
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        feather.frame = bounds
        CATransaction.commit()

        // 转屏/面板高度变化：重算留白，并按新尺寸重新锚定当前句（否则当前句停在旧位置/显示不全）
        guard bounds.size != lastLayoutSize, bounds.height > 1 else { return }
        let firstLayout = lastLayoutSize == .zero
        lastLayoutSize = bounds.size
        let top = bounds.height * baselineY
        scroll.contentInset = UIEdgeInsets(top: top, left: 0,
                                           bottom: bounds.height * (1 - baselineY), right: 0)
        guard !firstLayout else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.preSong {
                self.scrollTo(self.dotsRow, animated: false)
            } else if self.currentIndex >= 0 {
                self.scrollToLine(self.currentIndex, animated: false)
            }
        }
    }

    func setLyrics(_ lines: [V1LyricLine]) {
        self.lines = lines
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        lineViews = []
        guard !lines.isEmpty else {
            let empty = UILabel()
            empty.text = "这首歌没有歌词"
            empty.font = .systemFont(ofSize: 15)
            empty.textColor = UIColor.white.withAlphaComponent(0.4)
            empty.textAlignment = .center
            stack.addArrangedSubview(empty)
            return
        }
        stack.addArrangedSubview(dotsRow)
        for line in lines {
            let v = V1LyricLineView()
            v.configure(text: line.text, active: false, fontScale: UIFontMetrics.default.scaledValue(for: 1))
            stack.addArrangedSubview(v)
            lineViews.append(v)
        }
        // 顶部/底部留白，让第一句和最后一句也能停在基准线
        let top = bounds.height * baselineY
        scroll.contentInset = UIEdgeInsets(top: top, left: 0,
                                           bottom: bounds.height * (1 - baselineY), right: 0)
        currentIndex = -1
    }

    /// 由播放进度驱动：更新当前句 + KTV 进度 + 视口
    func update(time: TimeInterval, animated: Bool) {
        guard !lines.isEmpty else { return }
        var idx = 0
        for (i, l) in lines.enumerated() {
            if l.time <= time + 0.18 { idx = i } else { break }
        }
        // 第一句之前：三个点占住当前句的位置，第一句开始唱再滚上来
        let beforeFirst = time + 0.2 < lines[0].time
        if beforeFirst != preSong {
            preSong = beforeFirst
            currentIndex = -1
            layoutIfNeeded()
            restyle()
            scrollTo(dotsRow, animated: true)
        }
        if preSong { return }
        if idx != currentIndex {
            if currentIndex >= 0, currentIndex < lineViews.count {
                lineViews[currentIndex].configure(text: lines[currentIndex].text, active: false)
                lineViews[currentIndex].setProgress(0)
            }
            currentIndex = idx
            restyle()
            if !userDragging { scrollToLine(idx, animated: animated) }
        }
        // KTV 推进
        let start = lines[idx].time
        let end = idx + 1 < lines.count ? lines[idx + 1].time : start + 4
        let span = max(0.2, end - start)
        lineViews[idx].setProgress(CGFloat((time - start) / span))
    }

    /// 统一刷所有行的样式：当前句加粗白色；其余句渲染成高斯模糊的图（拖动时全部还原清晰）
    private func restyle() {
        guard !lineViews.isEmpty else { return }
        layoutIfNeeded()
        let timing = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.33, y: 0.62),
                                             controlPoint2: CGPoint(x: 0.20, y: 1.0))
        let fade = UIViewPropertyAnimator(duration: 0.42, timingParameters: timing)
        let baseFont = UIFont.systemFont(ofSize: 36 * UIFontMetrics.default.scaledValue(for: 1), weight: .medium)
        for (i, v) in lineViews.enumerated() {
            let isCurrent = (i == currentIndex)
            if isCurrent {
                v.applyBlur(nil, animated: true)
                v.configure(text: lines[i].text, active: true)
                fade.addAnimations { v.alpha = 1 }
                continue
            }
            if sharpMode {
                v.applyBlur(nil, animated: true)
                v.configure(text: lines[i].text, active: false)
                fade.addAnimations { v.alpha = 0.85 }
                continue
            }
            // 离当前句越远越淡；离得远的就不必费劲渲染模糊图
            let dist = abs(i - currentIndex)
            let target: CGFloat = dist <= 1 ? 0.95 : (dist <= 3 ? 0.78 : 0.52)
            fade.addAnimations { v.alpha = target }
            guard dist <= 9 else {
                v.applyBlur(nil, animated: true)
                v.configure(text: lines[i].text, active: false)
                fade.addAnimations { v.alpha = 0.16 }
                continue
            }
            let key = "\(Int(v.bounds.width))|\(lines[i].text)"
            if let cached = blurCache[key] {
                v.applyBlur(cached, animated: true)
            } else if let img = v.renderBlurred(font: baseFont) {
                blurCache[key] = img
                v.applyBlur(img, animated: true)
            } else {
                v.applyBlur(nil, animated: true)
            }
        }
        fade.startAnimation()
    }

    private func scrollTo(_ v: UIView, animated: Bool) {
        layoutIfNeeded()
        let target = v.frame.midY - bounds.height * baselineY
        let minY = -scroll.contentInset.top
        let maxY = max(minY, scroll.contentSize.height - bounds.height + scroll.contentInset.bottom)
        let clamped = max(minY, min(target, maxY))
        if animated {
            let delta = clamped - scroll.contentOffset.y
            let visible = lineViews.enumerated().filter { i, v in
                let f = v.convert(v.bounds, to: self)
                return f.maxY > 0 && f.minY < bounds.height && i != currentIndex
            }
            // 先瞬移到目标，再用每句自己的 transform 从旧位置"排队"线性移上来
            scroll.contentOffset = CGPoint(x: 0, y: clamped)
            let dur: TimeInterval = 0.36
            for (i, v) in visible {
                v.transform = CGAffineTransform(translationX: 0, y: delta)
                // 每一句在"上一句动到一半"时才起步：延迟 = 序号 × 一半时长
                // 上一句动到一半，下一句才起步；越远排得越后（上限 0.7s 免得等太久）
                let delay = min(0.7, (dur / 2) * Double(abs(i - currentIndex)))
                UIView.animate(withDuration: dur, delay: delay,
                               options: [.curveEaseInOut]) {
                    v.transform = .identity
                }
            }
        } else {
            scroll.contentOffset = CGPoint(x: 0, y: clamped)
        }
    }

    private func scrollToLine(_ idx: Int, animated: Bool) {
        guard idx < lineViews.count else { return }
        layoutIfNeeded()
        let v = lineViews[idx]
        let target = v.frame.midY - bounds.height * baselineY
        let minY = -scroll.contentInset.top
        let maxY = max(minY, scroll.contentSize.height - bounds.height + scroll.contentInset.bottom)
        let clamped = max(minY, min(target, maxY))
        if animated {
            // 曲线与时长照抄 v0（2026-11-14 定稿）：换句是"先快后慢"，
            //   cubic-bezier(.33,.62,.2,1)，420ms
            let timing = UICubicTimingParameters(controlPoint1: CGPoint(x: 0.33, y: 0.62),
                                                 controlPoint2: CGPoint(x: 0.20, y: 1.0))
            let anim = UIViewPropertyAnimator(duration: 0.42, timingParameters: timing)
            anim.addAnimations { self.scroll.contentOffset = CGPoint(x: 0, y: clamped) }
            anim.startAnimation()
        } else {
            scroll.contentOffset = CGPoint(x: 0, y: clamped)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        // 只按下不动不再退出沉浸：要拖动到一定距离才算（见 scrollViewDidScroll）
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard !lines.isEmpty else { return }
        let p = g.location(in: self)
        // 找到被点到的行
        for (i, v) in lineViews.enumerated() {
            let frame = v.convert(v.bounds, to: self)
            if frame.contains(p) {
                currentIndex = -1                 // 强制下一帧重排到新基准线
                onSeek?(lines[i].time)
                return
            }
        }
        onTapBlank?()
    }
}

extension V1LyricsView: UIScrollViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        userDragging = true
        dragStartY = scrollView.contentOffset.y
        dragNotified = false
        sharpMode = true
        restoreWork?.cancel()
        restyle()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard userDragging, !dragNotified else { return }
        if abs(scrollView.contentOffset.y - dragStartY) > 70 {
            dragNotified = true
            onInteract?()
        }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleRestore() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleRestore()
    }

    /// 松手半秒后恢复「未来句模糊 + 回到当前句」
    private func scheduleRestore() {
        userDragging = false
        restoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.sharpMode = false
            self.restyle()   // 只恢复模糊/层级，不强行滚回当前句
        }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }
}

// MARK: - MelismaKit 歌词视图（Apple Music 风格逐字动效，AGPL-3.0 依赖）

#if os(iOS)
import SwiftUI
import MelismaKit
import MelismaFormats

/// 用 MelismaKit 的 LyricsPlayer 渲染歌词（逐字扫亮 / 抬升 / 辉光 / 翻译副行由库负责）。
/// 对外接口跟老的 V1LyricsView 对齐：setLyrics / update(time:animated:) / onSeek 等。
@MainActor
final class V1MelismaLyricsView: UIView {
    private let controller = LyricsController()
    private var host: UIHostingController<AnyView>?
    /// 沉浸态布局用的 focusPosition（nil = 库默认 0.32）
    private var focusOverride: Double?
    private var lastLines: [V1LyricLine] = []
    private(set) var document: LyricsDocument?

    var onSeek: ((TimeInterval) -> Void)?
    var onTapBlank: (() -> Void)?
    var onInteract: (() -> Void)?
    /// 手指开始拖歌词 / 拖动中 / 松手（MelismaKit 的 began / changed / ended）
    var onScrollBegan: (() -> Void)?
    var onScrollChanged: ((CGFloat) -> Void)?
    var onScrollEnded: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        setupHost()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func lyricConfiguration() -> LyricsConfiguration {
        var cfg = LyricsConfiguration()
        // 播放页背景永远是暗色（主色压暗），强制白字调色板；不跟随系统浅色（浅色会变暗字看不见）
        cfg.appearance.palette = .dark
        // 歌词延迟默认 0 秒（用户可在播放页菜单里调）
        let savedOff = UserDefaults.standard.object(forKey: "v1.pref.lyricOffset") as? Double
        cfg.behavior.timing.trackOffset = savedOff ?? 0.0
        cfg.layout.focusPosition = focusOverride
        return cfg
    }

    /// 沉浸时只向下扩展未播放区域：调整 focusPosition，让当前高亮行在屏幕上保持原位
    func setFocusPosition(_ p: Double?) {
        if focusOverride == p { return }
        focusOverride = p
        guard let h = host else { return }
        if let lv = Self.findLyricsView(in: h.view) {
            var cfg = lv.configuration
            cfg.layout.focusPosition = p
            lv.configuration = cfg
        }
    }
    private static func findLyricsView(in v: UIView) -> LyricsView? {
        if let lv = v as? LyricsView { return lv }
        for s in v.subviews { if let f = findLyricsView(in: s) { return f } }
        return nil
    }

    /// 改歌词延迟后重建宿主（保留 document 在 controller 里）
    func reloadConfiguration() {
        host?.view.removeFromSuperview()
        host?.willMove(toParent: nil)
        host?.removeFromParent()
        host = nil
        setupHost()
    }

    private func setupHost() {
        let player = LyricsPlayer(controller: controller, configuration: lyricConfiguration())
            .onLineTap { [weak self] ev in
                self?.onSeek?(ev.seekTime)
            }
            .onUserScroll { [weak self] ev in
                if ev.phase == .began { self?.onScrollBegan?() }
                else if ev.phase == .changed { self?.onScrollChanged?(CGFloat(ev.delta)) }
                else if ev.phase == .ended { self?.onScrollEnded?() }
            }
        let h = UIHostingController(rootView: AnyView(player))
        h.view.backgroundColor = .clear
        h.view.translatesAutoresizingMaskIntoConstraints = false
        // 点空白切换沉浸（与 AM 一样）；cancelsTouchesInView=false 让行点击(seek)仍生效
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleBlankTap))
        tap.cancelsTouchesInView = false
        h.view.addGestureRecognizer(tap)
        addSubview(h.view)
        NSLayoutConstraint.activate([
            h.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            h.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            h.view.topAnchor.constraint(equalTo: topAnchor),
            h.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        host = h
        // SwiftUI 宿主必须是父 VC 的子控制器，否则不参与生命周期/更新（时间同步后歌词不刷新）
        attachHostToParentController()
    }

    @objc private func handleBlankTap() {
        onTapBlank?()
    }

    private func attachHostToParentController() {
        guard let h = host else { return }
        var r: UIResponder? = self
        while let cur = r {
            if let vc = cur as? UIViewController {
                if h.parent == nil {
                    vc.addChild(h)
                    h.didMove(toParent: vc)
                }
                return
            }
            r = cur.next
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { attachHostToParentController() }
    }

    /// 把行时间歌词拼成 LRC 文本，用 MelismaFormats 解析成 LyricsDocument
    private func lrc(from lines: [V1LyricLine]) -> String {
        // 输出「逐字时间」的 LRC-A2：一行内每个字一个 <mm:ss.xxx> 标签。
        // 普通 LRC 只有行时间，MelismaKit 只会按行做效果，没有逐字扫亮/抬升/辉光；
        // 行内没有逐字时间时，按「本行到下一行的时长 / 字数」均匀分摊（伪逐字）。
        let sorted = lines.sorted { $0.time < $1.time }
        var out: [String] = []
        for (i, line) in sorted.enumerated() {
            let t = max(0, line.time)
            let next = i + 1 < sorted.count ? max(t + 0.2, sorted[i + 1].time) : t + max(2.0, Double(line.text.count) * 0.3)
            let chars = Array(line.text)
            guard !chars.isEmpty else { continue }
            // 扫光在本行内走完（留 15% 的间隙）——不然下一句开始扫光还没结束
            // 扫光按字速走（每个字约 0.2s），不再把整段行间时长摊满——之前还是拖到下一句附近
            let dur = max(0.2, min(next - t, Double(chars.count) * 0.20))
            let step = dur / Double(chars.count)
            let m = Int(t) / 60, s = Int(t) % 60, cs = Int((t - Double(Int(t))) * 100)
            var body = ""
            for (k, ch) in chars.enumerated() {
                let wt = t + Double(k) * step
                let wm = Int(wt) / 60, ws = Int(wt) % 60, wms = Int((wt - Double(Int(wt))) * 1000)
                body += String(format: "<%02d:%02d.%03d>%@", wm, ws, wms, String(ch))
            }
            out.append(String(format: "[%02d:%02d.%02d]%@", m, s, cs, body))
        }
        return out.joined(separator: "\n")
    }

    func setLyrics(_ lines: [V1LyricLine]) {
        lastLines = lines
        let text = lrc(from: lines)
        let parser = LyricsParser()
        do {
            let doc = try parser.parseDocument(text, options: LyricsParseOptions(format: .lrcA2))
            document = doc
            controller.install(document: doc, mediaDuration: nil, time: 0, playing: false)
            NSLog("[MELISMA] setLyrics lines=\(lines.count) groups=\(doc.groups.count) chars=\(text.count)")
        } catch {
            document = nil
            controller.clear()
            NSLog("[MELISMA] parse failed: \(error) chars=\(text.count)")
        }
    }

    private var lastSyncedTime: Double = 0

    func update(time: Double, animated: Bool, playing: Bool = true) {
        // 每次 tick 都传 seek:true 的话会被当成“跳转”，滚动跟随不生效（只剩扫光）。
        // 只有时间跳变大（用户拖进度条/跳曲）才 seek；平时 let 它按时间轴自动滚动跟随。
        let jump = abs(time - lastSyncedTime) > 2.0
        lastSyncedTime = time
        // 暂停时传 playing=false：MelismaKit 会停掉扫光与自动滚动
        controller.synchronize(time: time, playing: playing, seek: jump)
    }
}
#endif
#endif
