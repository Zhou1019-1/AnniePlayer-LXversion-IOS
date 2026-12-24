import UIKit
import CoreImage

// MARK: - 调试实验室（纯界面，不播音乐）
//
// 目的：把所有元素做成**互相独立**的视图，由同一个进度 p 直接摆放，
//   不挂在「播放页」这个大容器里 —— 页面本身不存在，只有元素在动。
//   顶部一条滑杆可以直接拖到任意进度，方便截图核对每一帧。

final class V1LabController: UIViewController {

    // 元素（全部独立，谁也不属于谁）
    private let box = UIView()                 // 玻璃盒子（只负责形状）
    private let backdrop = UIImageView()       // 盒子第 1 层：封面模糊背景
    private let glass = UIVisualEffectView()   // 盒子第 2 层：液态玻璃
    private let cover = UIImageView()          // 封面
    private let nameLabel = UILabel()              // 歌名
    private let artistLabel2 = UILabel()             // 歌手
    private let star = UIButton(type: .system)
    private let more = UIButton(type: .system)
    private let progress = UISlider()
    private let elapsed = UILabel()
    private let remain = UILabel()
    private let transport = UIStackView()      // 上一首/播放/下一首
    private let tools = UIStackView()          // 底部工具栏
    private let grabber = UIView()             // 拉手
    private let scrub = UISlider()             // 调试滑杆

    private var p: CGFloat = 0

    private let art: UIImage = V1LabController.makeArt()
    private var artBlur: UIImage?

    static func makeArt() -> UIImage {
        let size = CGSize(width: 600, height: 600)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let c = ctx.cgContext
            let colors = [UIColor(red: 0.16, green: 0.42, blue: 0.55, alpha: 1).cgColor,
                          UIColor(red: 0.08, green: 0.10, blue: 0.22, alpha: 1).cgColor,
                          UIColor(red: 0.62, green: 0.45, blue: 0.30, alpha: 1).cgColor]
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: colors as CFArray, locations: [0, 0.55, 1])!
            c.drawLinearGradient(g, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            // 几个圆点，便于看形变
            UIColor.white.withAlphaComponent(0.25).setFill()
            for i in 0..<5 {
                let r = CGFloat(40 + i * 28)
                c.fillEllipse(in: CGRect(x: 60 + CGFloat(i) * 95, y: 380 - CGFloat(i) * 44,
                                         width: r, height: r))
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(white: 0.04, alpha: 1)

        // 背景图（模拟主页，方便看穿透）
        let bg = UILabel()
        bg.text = "主页内容（模拟）"
        bg.font = .systemFont(ofSize: 34, weight: .bold)
        bg.textColor = .white
        bg.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bg)
        NSLayoutConstraint.activate([
            bg.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 60),
            bg.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
        ])

        // ---- 盒子：两层 ----
        box.clipsToBounds = true
        box.layer.cornerCurve = .continuous
        view.addSubview(box)

        artBlur = V1LabController.blur(art)
        backdrop.image = artBlur
        backdrop.contentMode = .scaleAspectFill
        backdrop.clipsToBounds = true
        box.addSubview(backdrop)

        if #available(iOS 26.0, *) {
            glass.effect = UIGlassEffect(style: .regular)
        } else {
            glass.effect = UIBlurEffect(style: .systemMaterial)
        }
        glass.isUserInteractionEnabled = false
        box.addSubview(glass)

        // ---- 独立元素 ----
        cover.image = art
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerCurve = .continuous
        view.addSubview(cover)

        nameLabel.text = "Gambit (feat. Mishon)"; nameLabel.font = .systemFont(ofSize: 22, weight: .semibold)
        nameLabel.textColor = .white
        artistLabel2.text = "Sān-Z & HOYO-MiX"; artistLabel2.font = .systemFont(ofSize: 20)
        artistLabel2.textColor = UIColor.white.withAlphaComponent(0.6)
        [nameLabel, artistLabel2, elapsed, remain].forEach { $0.translatesAutoresizingMaskIntoConstraints = true; view.addSubview($0) }

        star.setImage(UIImage(systemName: "star"), for: .normal); star.tintColor = UIColor.white.withAlphaComponent(0.85)
        more.setImage(UIImage(systemName: "ellipsis"), for: .normal); more.tintColor = UIColor.white.withAlphaComponent(0.85)
        [star, more].forEach { view.addSubview($0) }

        progress.minimumTrackTintColor = UIColor.white.withAlphaComponent(0.6)
        progress.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.2)
        progress.setThumbImage(UIImage(), for: .normal)
        view.addSubview(progress)

        let mk = { (sym: String, size: CGFloat) -> UIButton in
            let b = UIButton(type: .system)
            b.setImage(UIImage(systemName: sym, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .medium)), for: .normal)
            b.tintColor = .white
            return b
        }
        transport.axis = .horizontal
        transport.distribution = .equalSpacing
        transport.alignment = .center
        [mk("backward.fill", 30), mk("pause.fill", 34), mk("forward.fill", 30)].forEach { transport.addArrangedSubview($0) }
        view.addSubview(transport)

        tools.axis = .horizontal
        tools.distribution = .equalSpacing
        [mk("text.bubble", 20), mk("airplayaudio", 20), mk("list.bullet", 20)].forEach { tools.addArrangedSubview($0) }
        view.addSubview(tools)

        grabber.backgroundColor = UIColor.white.withAlphaComponent(0.32)
        grabber.layer.cornerRadius = 2.5
        view.addSubview(grabber)

        // ---- 调试滑杆 ----
        scrub.minimumValue = 0; scrub.maximumValue = 1; scrub.value = 0
        if let v = ProcessInfo.processInfo.environment["V1_LAB_P"], let d = Double(v) {
            scrub.value = Float(d); p = CGFloat(d)
        }
        scrub.addTarget(self, action: #selector(onScrub), for: .valueChanged)
        scrub.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrub)
        NSLayoutConstraint.activate([
            scrub.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            scrub.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            scrub.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
        ])
        layout(p)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layout(p)
    }

    @objc private func onScrub() {
        p = CGFloat(scrub.value)
        layout(p)
    }

    private static func blur(_ image: UIImage) -> UIImage? {
        guard let cg = image.cgImage else { return nil }
        let ci = CIImage(cgImage: cg).clampedToExtent()
        guard let f = CIFilter(name: "CIGaussianBlur") else { return nil }
        f.setValue(ci, forKey: kCIInputImageKey)
        f.setValue(40, forKey: kCIInputRadiusKey)
        guard let out = f.outputImage, let c = CIContext().createCGImage(out, from: CIImage(cgImage: cg).extent) else { return nil }
        return UIImage(cgImage: c)
    }

    private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
    private func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: lerp(a.minX, b.minX, t), y: lerp(a.minY, b.minY, t),
               width: lerp(a.width, b.width, t), height: lerp(a.height, b.height, t))
    }

    /// 唯一的驱动函数：p=0 迷你条，p=1 播放页
    private func layout(_ raw: CGFloat) {
        let t = max(0, min(1, raw))
        let W = view.bounds.width, H = view.bounds.height
        let safeB = view.safeAreaInsets.bottom

        // 迷你条矩形 / 整屏矩形
        let bar = CGRect(x: 12, y: H - safeB - 90, width: W - 24, height: 56)
        let full = view.bounds
        let boxRect = lerp(bar, full, t)
        box.frame = boxRect
        box.layer.cornerRadius = t > 0.99 ? 0 : (14 + 41 * t)
        backdrop.frame = box.bounds
        glass.frame = box.bounds
        backdrop.alpha = 0.25 + 0.75 * t
        glass.alpha = t > 0.96 ? 0 : 1 - t * 0.5

        // 封面：迷你缩略图 → 播放页大封面
        let k = t * t * (3 - 2 * t)
        let miniCover = CGRect(x: bar.minX + 8, y: bar.midY - 20, width: 40, height: 40)
        let pageCoverW = W * 0.84
        let pageCover = CGRect(x: (W - pageCoverW) / 2, y: H * 0.111, width: pageCoverW, height: pageCoverW)
        cover.frame = lerp(miniCover, pageCover, k)
        cover.layer.cornerRadius = lerp(8, 10, k)

        // 歌名/歌手：迷你条位置 → 播放页位置
        let miniTitle = CGRect(x: bar.minX + 58, y: bar.midY - 16, width: bar.width - 150, height: 18)
        let pageTitle = CGRect(x: pageCover.minX, y: pageCover.maxY + 34, width: pageCoverW - 90, height: 28)
        nameLabel.frame = lerp(miniTitle, pageTitle, k)
        nameLabel.font = .systemFont(ofSize: lerp(14, 22, k), weight: .semibold)
        let miniArtist = CGRect(x: bar.minX + 58, y: bar.midY + 2, width: bar.width - 150, height: 14)
        let pageArtist = CGRect(x: pageCover.minX, y: pageTitle.maxY + 2, width: pageCoverW - 90, height: 26)
        artistLabel2.frame = lerp(miniArtist, pageArtist, k)
        artistLabel2.font = .systemFont(ofSize: lerp(0, 20, k))
        artistLabel2.alpha = k

        // 右侧按钮 / 进度 / 播放键 / 工具栏：只在后面出现
        let late = max(0, (t - 0.62) / 0.38)
        star.frame = CGRect(x: W - 74, y: pageTitle.midY - 14, width: 28, height: 28)
        more.frame = CGRect(x: W - 40, y: pageTitle.midY - 14, width: 28, height: 28)
        star.alpha = late; more.alpha = late

        let progY = pageArtist.maxY + 26
        progress.frame = CGRect(x: pageCover.minX, y: progY, width: pageCoverW, height: 6)
        elapsed.frame = CGRect(x: pageCover.minX, y: progY + 8, width: 60, height: 14)
        elapsed.text = "0:00"; elapsed.font = .systemFont(ofSize: 11); elapsed.textColor = UIColor.white.withAlphaComponent(0.45)
        remain.frame = CGRect(x: pageCover.maxX - 60, y: progY + 8, width: 60, height: 14)
        remain.text = "-0:00"; remain.font = .systemFont(ofSize: 11); remain.textColor = UIColor.white.withAlphaComponent(0.45)
        [progress, elapsed, remain].forEach { $0.alpha = late }

        transport.frame = CGRect(x: pageCover.minX, y: progY + 60, width: pageCoverW, height: 56)
        transport.alpha = late
        tools.frame = CGRect(x: pageCover.minX + 20, y: H - safeB - 80, width: pageCoverW - 40, height: 40)
        tools.alpha = late

        grabber.frame = CGRect(x: (W - 36) / 2, y: boxRect.minY + 10, width: 36, height: 5)
        grabber.alpha = t > 0.5 ? (t - 0.5) / 0.3 : 0
    }
}
