#if os(iOS)
// 安妮 V1 · 封面系统（2026-12-20）
//
// 按 FrontAM/NeoMusic 的封面逻辑落到 UIKit：
//   1) 语义占位：空封面不是“空白灰块”，按内容类型给占位（缺失 / 歌单 / 喜爱 / 专辑 / 艺人 / 电台 / 文件夹）
//   2) 命名：
//        · 延迟解析键  domain:session:payload（session 隔开不同会话，旧 URL 不串用）
//        · 远程落盘    SHA256(scope)-SHA256(url).image（scope 隔离，文件名可从哈希反解）
//        · 内容落盘    SHA256(bytes).image（同一张图只存一份）
//   3) 加载：像素尺寸 64 对齐、按档缓存、同图同档请求合并、下采样解码；绑定视图带请求令牌，
//      列表复用/换来源时旧请求不会覆盖新图
//   4) 主色：CIKMeans 8 簇取权重最大的加权主色（不是 1×1 平均色），独立于图片缓存；
//      能从文件名反解哈希时直接复用，不再重算
//
// 修改前：2026-12-20 封面系统前的实现备份在 backups/封面系统-20261220-2105/

import UIKit
import ImageIO
import CryptoKit
import CoreImage
import CoreImage.CIFilterBuiltins

// MARK: - 语义占位

/// 占位按“这张封面代表什么”分，不按卡片类型分。
enum V1ArtworkPlaceholder: Equatable {
    case missing
    case playlist
    case favorites
    case album
    case artist

    var symbolName: String {
        switch self {
        case .missing: return "music.note"
        case .playlist: return "music.note.list"
        case .favorites: return "heart.fill"
        case .album: return "opticaldisc"
        case .artist: return "person.fill"
        }
    }
}

// MARK: - 封面来源

/// 和 FrontAM 的 Artwork 对应；只建本 App 实际用到的种类（folder / radio 不建空壳）。
enum V1Artwork {
    case image(UIImage)
    case file(URL)
    case deferred(id: String, placeholder: V1ArtworkPlaceholder)
    case favorites
    case playlist
    case missing(V1ArtworkPlaceholder)

    var placeholderKind: V1ArtworkPlaceholder? {
        switch self {
        case .favorites: return .favorites
        case .playlist: return .playlist
        case .deferred(_, let kind): return kind
        case .missing(let kind): return kind
        default: return nil
        }
    }

    var rawValue: String? {
        switch self {
        case .file(let url): return url.path
        case .deferred(let id, _): return V1ArtworkKey(rawValue: id)?.payload ?? id
        default: return nil
        }
    }

    /// 字符串 → 来源：空 → 语义占位；本地路径 → 文件；http(s) → 延迟解析；data: → 直接解图
    static func resolve(_ value: String, placeholder: V1ArtworkPlaceholder = .missing,
                        domain: V1ArtworkKey.Domain = .artwork) -> V1Artwork {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return .missing(placeholder) }
        if raw.hasPrefix("data:image/") {
            if let img = V1ArtworkDecode.inlineImage(raw) { return .image(img) }
            return .missing(placeholder)
        }
        if raw.hasPrefix("file://"), let url = URL(string: raw) { return .file(url) }
        if raw.hasPrefix("/") { return .file(URL(fileURLWithPath: raw)) }
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            let key = V1ArtworkKey(domain: domain, session: V1ArtworkSession.current, payload: raw)
            return .deferred(id: key.rawValue, placeholder: placeholder)
        }
        return .file(URL(fileURLWithPath: raw))
    }
}

enum V1ArtworkSession {
    /// 本次运行的会话号：延迟解析表按它隔离，换会话先清旧值。
    static let current = UUID().uuidString
    /// 落盘缓存的 scope（对应 FrontAM 的 account/session scope）。
    static let diskScope = "annie-v1"
}

// MARK: - 延迟解析键（命名规则）

struct V1ArtworkKey: Equatable, Hashable {
    enum Domain: String {
        case artwork
        case playlist
        case home
        case artists
        case search
    }

    let domain: Domain
    let session: String
    let payload: String

    init(domain: Domain, session: String, payload: String) {
        self.domain = domain
        self.session = session
        self.payload = payload
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let domain = Domain(rawValue: String(parts[0])),
              !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
        self.init(domain: domain, session: String(parts[1]), payload: String(parts[2]))
    }

    var rawValue: String { "\(domain.rawValue):\(session):\(payload)" }
}

/// 延迟解析出来的本地文件表：两代上限（recent → older），按会话可整批清掉。
final class V1ArtworkRegistry {
    static let shared = V1ArtworkRegistry()
    private let lock = NSLock()
    private let limit = 1024
    private var recent: [String: URL] = [:]
    private var older: [String: URL] = [:]
    private init() {}

    func register(_ id: String, url: URL) {
        lock.lock(); defer { lock.unlock() }
        if recent[id] == nil, recent.count >= limit {
            older = recent
            recent = [:]
        }
        older.removeValue(forKey: id)
        recent[id] = url
    }

    func resolvedURL(for id: String) -> URL? {
        lock.lock(); defer { lock.unlock() }
        if let url = recent[id] { return url }
        guard let url = older[id] else { return nil }
        if recent.count >= limit {
            older = recent
            recent = [:]
        }
        older.removeValue(forKey: id)
        recent[id] = url
        return url
    }
}

// MARK: - 解码

enum V1ArtworkDecode {
    static func thumbnail(url: URL, pixels: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(src, pixels: pixels)
    }

    static func isDecodable(data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return thumbnail(src, pixels: 64) != nil
    }

    private static func thumbnail(_ src: CGImageSource, pixels: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func inlineImage(_ raw: String) -> UIImage? {
        guard let comma = raw.firstIndex(of: ",") else { return nil }
        let b64 = String(raw[raw.index(after: comma)...])
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return nil }
        return UIImage(data: data)
    }
}

// MARK: - 落盘命名 / 文件缓存

final class V1ArtworkFiles {
    static let shared = V1ArtworkFiles()
    let directory: URL
    private let scope = V1ArtworkSession.diskScope
    private let countLimit = 800
    private let byteLimit = 256 * 1024 * 1024

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        directory = caches.appendingPathComponent("AnnieArtwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(_ string: String) -> String { sha256Hex(Data(string.utf8)) }

    /// 远程封面文件名：SHA256(scope)-SHA256(url).image（对齐 FrontAM 远程缓存命名）
    func fileName(remoteURLString: String) -> String {
        Self.sha256Hex(scope) + "-" + Self.sha256Hex(remoteURLString) + ".image"
    }

    func cachedFile(remoteURLString: String) -> URL? {
        let url = directory.appendingPathComponent(fileName(remoteURLString: remoteURLString))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func store(remoteData: Data, remoteURLString: String) -> URL? {
        let url = directory.appendingPathComponent(fileName(remoteURLString: remoteURLString))
        do { try remoteData.write(to: url, options: .atomic) } catch { return nil }
        trimIfNeeded()
        return url
    }

    /// 从缓存文件名反解主色用的内容键：<hex64>.image / <hex64>-<hex64>[.vN].image
    static func prehashedKey(for url: URL) -> String? {
        guard url.isFileURL, url.pathExtension == "image" else { return nil }
        var stem = url.deletingPathExtension().lastPathComponent
        if let dot = stem.lastIndex(of: ".") {
            let suffix = stem[stem.index(after: dot)...]
            if suffix.first == "v", suffix.count > 1, suffix.dropFirst().allSatisfy(\.isNumber) {
                stem = String(stem[..<dot])
            }
        }
        func isHex64(_ value: Substring) -> Bool {
            value.count == 64 && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
        }
        if isHex64(stem[...]) { return stem }
        if stem.count == 129, let dash = stem.firstIndex(of: "-"), isHex64(stem[..<dash]) {
            let digest = stem[stem.index(after: dash)...]
            if isHex64(digest) { return String(digest) }
        }
        return nil
    }

    private func trimIfNeeded() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        let images = urls.filter { $0.pathExtension == "image" }
        guard images.count > countLimit else {
            let total = images.reduce(0) { $0 + size(of: $1) }
            if total <= byteLimit { return }
            trim(images)
            return
        }
        trim(images)
    }

    private func size(of url: URL) -> Int {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return values?.fileSize ?? 0
    }

    private func modified(of url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
    }

    private func trim(_ images: [URL]) {
        var files = images
        var total = files.reduce(0) { $0 + size(of: $1) }
        guard files.count > countLimit || total > byteLimit else { return }
        files.sort { modified(of: $0) < modified(of: $1) }
        var index = 0
        while index < files.count, files.count - index > countLimit || total > byteLimit {
            let url = files[index]
            let bytes = size(of: url)
            try? FileManager.default.removeItem(at: url)
            total -= bytes
            index += 1
        }
    }
}

// MARK: - 下载

enum V1ArtworkDownload {
    static func data(for raw: String) async -> Data? {
        var fixed = raw
        if fixed.hasPrefix("http://") { fixed = "https://" + fixed.dropFirst(7) }
        guard let url = URL(string: fixed) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count > 512 else { return nil }
        let valid = await Task.detached(priority: .utility) { V1ArtworkDecode.isDecodable(data: data) }.value
        return valid ? data : nil
    }
}

// MARK: - 加载（像素档 / 变体缓存 / 请求合并）

final class V1ArtworkLoader {
    static let shared = V1ArtworkLoader()
    static let pixelStep = 64

    private let lock = NSLock()
    private let memory = NSCache<NSString, UIImage>()
    private var tasks: [String: Task<UIImage?, Never>] = [:]
    private let files = V1ArtworkFiles.shared
    private let registry = V1ArtworkRegistry.shared

    private init() {
        memory.totalCostLimit = 192 * 1024 * 1024
        memory.countLimit = 800
    }

    /// 64 像素对齐（FrontAM 的 FrontAMArtworkSize.pixelSize）
    static func pixelSize(_ size: CGFloat) -> Int {
        guard size.isFinite, size > 0 else { return 1024 }
        return max(pixelStep, Int(ceil(size / CGFloat(pixelStep))) * pixelStep)
    }

    /// 按视图当前尺寸算请求档位（未布局时给 1024）
    static func pixels(for view: UIImageView) -> Int {
        let side = max(view.bounds.width, view.bounds.height)
        guard side > 1 else { return 1024 }
        return pixelSize(side * UIScreen.main.scale)
    }

    private static func cost(_ image: UIImage) -> Int {
        guard let cg = image.cgImage else { return Int(image.size.width * image.size.height * 4) }
        return cg.bytesPerRow * cg.height
    }

    private func memoryKey(file: URL, pixels: Int) -> String { file.path + "|" + String(pixels) }

    /// 同步命中（内存或已落盘的本地文件）
    func cachedImage(for raw: String, pixels: Int) -> UIImage? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("data:image/") {
            let key = "data:" + V1ArtworkFiles.sha256Hex(value) + "|" + String(pixels)
            return memory.object(forKey: key as NSString)
        }
        guard let file = localFileIfAvailable(for: value) else { return nil }
        return memory.object(forKey: memoryKey(file: file, pixels: pixels) as NSString)
    }

    func loadImage(for raw: String, pixels: Int) async -> UIImage? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("data:image/") {
            let key = "data:" + V1ArtworkFiles.sha256Hex(value) + "|" + String(pixels)
            if let img = memory.object(forKey: key as NSString) { return img }
            guard let img = V1ArtworkDecode.inlineImage(value) else { return nil }
            memory.setObject(img, forKey: key as NSString, cost: Self.cost(img))
            return img
        }
        let file: URL
        if let local = localFileIfAvailable(for: value) {
            file = local
        } else if value.hasPrefix("http://") || value.hasPrefix("https://") {
            guard let remote = await resolveRemoteFile(for: value) else { return nil }
            file = remote
        } else {
            return nil
        }
        return await image(forFile: file, pixels: pixels)
    }

    func loadImage(for raw: String, pixels: Int, completion: @escaping (UIImage?) -> Void) {
        Task {
            let image = await self.loadImage(for: raw, pixels: pixels)
            DispatchQueue.main.async { completion(image) }
        }
    }

    private func localFileIfAvailable(for raw: String) -> URL? {
        if raw.hasPrefix("/") {
            let url = URL(fileURLWithPath: raw)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        if raw.hasPrefix("file://"), let url = URL(string: raw) {
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        let key = V1ArtworkKey(domain: .artwork, session: V1ArtworkSession.current, payload: raw)
        if let url = registry.resolvedURL(for: key.rawValue), FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        if let url = files.cachedFile(remoteURLString: raw) {
            registry.register(key.rawValue, url: url)
            return url
        }
        return nil
    }

    private func resolveRemoteFile(for raw: String) async -> URL? {
        let key = V1ArtworkKey(domain: .artwork, session: V1ArtworkSession.current, payload: raw)
        if let url = registry.resolvedURL(for: key.rawValue), FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        if let url = files.cachedFile(remoteURLString: raw) {
            registry.register(key.rawValue, url: url)
            return url
        }
        guard let data = await V1ArtworkDownload.data(for: raw) else { return nil }
        guard let url = files.store(remoteData: data, remoteURLString: raw) else { return nil }
        registry.register(key.rawValue, url: url)
        return url
    }

    private func image(forFile file: URL, pixels: Int) async -> UIImage? {
        let key = memoryKey(file: file, pixels: pixels)
        if let img = memory.object(forKey: key as NSString) { return img }
        let task = sharedTask(for: key) {
            await Task.detached(priority: .utility) {
                V1ArtworkDecode.thumbnail(url: file, pixels: pixels)
            }.value
        }
        return await task.value
    }

    /// 同一张图 + 同一像素档只跑一个任务，后到的等同一个结果
    private func sharedTask(for key: String, work: @escaping () async -> UIImage?) -> Task<UIImage?, Never> {
        lock.lock(); defer { lock.unlock() }
        if let existing = tasks[key] { return existing }
        let task = Task<UIImage?, Never> { [weak self] in
            let image = await work()
            if let self {
                if let image { self.memory.setObject(image, forKey: key as NSString, cost: Self.cost(image)) }
                self.lock.lock()
                self.tasks.removeValue(forKey: key)
                self.lock.unlock()
            }
            return image
        }
        tasks[key] = task
        return task
    }
}

// MARK: - 主色（加权主色 + 独立缓存）

final class V1ArtworkPalette {
    static let shared = V1ArtworkPalette()
    private let tintCache = NSCache<NSString, UIColor>()
    private let darkCache = NSCache<NSString, UIColor>()
    private static let context = CIContext()
    private init() {}

    /// 主色缓存键：本地文件能反解哈希就用哈希，远端用 url 的 sha256（就是缓存文件名的第二段）
    static func cacheKey(forRaw raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("/") || value.hasPrefix("file://") {
            let url: URL
            if value.hasPrefix("file://"), let u = URL(string: value) { url = u } else { url = URL(fileURLWithPath: value) }
            if let pre = V1ArtworkFiles.prehashedKey(for: url) { return "p:" + pre }
        }
        if value.hasPrefix("http://") || value.hasPrefix("https://") {
            return "p:" + V1ArtworkFiles.sha256Hex(value)
        }
        return "u:" + V1ArtworkFiles.sha256Hex(value)
    }

    func cachedTint(for key: String) -> UIColor? { tintCache.object(forKey: key as NSString) }
    func cachedDark(for key: String) -> UIColor? { darkCache.object(forKey: key as NSString) }
    func store(tint: UIColor, for key: String) { tintCache.setObject(tint, forKey: key as NSString) }
    func store(dark: UIColor, for key: String) { darkCache.setObject(dark, forKey: key as NSString) }

    /// 页面底色（沿用现有取值区间：白字压在上面要清楚）
    static func pageTint(from image: UIImage) -> UIColor? {
        guard let cg = image.cgImage, let rgb = rgb(from: cg) else { return nil }
        return pageTint(hsv: hsv(rgb))
    }

    /// 歌手页压暗底色
    static func darkColor(from image: UIImage) -> UIColor? {
        guard let cg = image.cgImage, let rgb = rgb(from: cg) else { return nil }
        let value = hsv(rgb)
        return UIColor(hue: value.h, saturation: min(0.55, value.s * 0.9),
                       brightness: min(0.34, max(0.12, value.v * 0.5)), alpha: 1)
    }

    static func pageTint(hsv value: (h: CGFloat, s: CGFloat, v: CGFloat)) -> UIColor {
        // 2026-12-21：原先把饱和度压到 0.16–0.34、亮度 0.40–0.52，颜色发灰发褐（玫红封面取出来是灰紫），
        // 卡片主色底和详情页底色看着「不自然」。改为保留更多封面本身的饱和度，只压暗到白字可读：
        // 深色、有色彩倾向的卡片底色（AM 的卡片底/页面底就是封面的主色压暗，不是灰调）。
        let saturation = min(0.72, max(0.42, value.s * 0.9))
        let brightness = min(0.56, max(0.34, 0.22 + value.v * 0.45))
        return UIColor(hue: value.h, saturation: saturation, brightness: brightness, alpha: 1)
    }

    private static func hsv(_ rgb: (r: CGFloat, g: CGFloat, b: CGFloat)) -> (h: CGFloat, s: CGFloat, v: CGFloat) {
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
        UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: nil)
        return (h, s, v)
    }

    /// 加权主色：CIKMeans 8 簇，取权重最大的一簇（FrontAM AlbumArtworkBackdrop 的做法）
    private static func rgb(from cgImage: CGImage) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return averageRGB(from: cgImage) }
        let input = CIImage(cgImage: cgImage)
        let scale = min(1, 128 / max(input.extent.width, input.extent.height))
        let reduced = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let filter = CIFilter.kMeans()
        filter.inputImage = reduced
        filter.extent = reduced.extent
        filter.count = 8
        filter.passes = 10
        filter.perceptual = false
        guard let output = filter.outputImage else { return averageRGB(from: cgImage) }
        var weighted = [Float](repeating: 0, count: 32)
        context.render(output, toBitmap: &weighted, rowBytes: 128,
                       bounds: output.extent, format: .RGBAf, colorSpace: space)
        var colors = [Float](repeating: 0, count: 32)
        context.render(output.settingAlphaOne(in: output.extent), toBitmap: &colors, rowBytes: 128,
                       bounds: output.extent, format: .RGBAf, colorSpace: space)
        // 2026-12-21：原来纯按权重取最大簇，封面有灰底/黑底时主色就取成灰/黑（发灰发褐，不自然）。
        // 改成「按权重 × 饱和度」挑有份量且够鲜的簇（灰底权重再大也比不过有颜色的主色块）。
        var best: (r: Float, g: Float, b: Float)?
        var bestScore: Double = -1
        for cluster in 0..<8 {
            let i = cluster * 4
            let weight = Double(weighted[i + 3])
            guard weight > 0 else { continue }
            let cr = colors[i], cg = colors[i + 1], cb = colors[i + 2]
            let mx = max(cr, max(cg, cb)), mn = min(cr, min(cg, min(cg, cb)))
            let sat = mx > 0.001 ? Double(mx - mn) / Double(mx) : 0
            let score = weight * (0.35 + sat)
            guard score > bestScore else { continue }
            bestScore = score
            best = (cr, cg, cb)
        }
        guard let best, bestScore > 0 else { return averageRGB(from: cgImage) }
        return (CGFloat(min(1, max(0, best.r))), CGFloat(min(1, max(0, best.g))), CGFloat(min(1, max(0, best.b))))
    }

    private static func averageRGB(from cg: CGImage) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        var pixels = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &pixels, width: 1, height: 1, bitsPerComponent: 8,
                                  bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (CGFloat(pixels[0]) / 255, CGFloat(pixels[1]) / 255, CGFloat(pixels[2]) / 255)
    }
}

// MARK: - 应用（占位 / 清旧图 / 令牌防串图）

/// 把封面应用到任意 UIImageView + 可选占位视图。规则对齐 FrontAM ArtworkView：
/// 先清旧图、恢复占位；加载成功才隐藏占位；失败或空封面停在该类型的占位；
/// 每次绑定发新令牌，旧请求的结果不会落到这个视图上。
/// 自绘语义封面：同一个 kind 在任何页面画出来都一样。
/// 卡片、行、分项页、详情页封面共用这一张图，系统 zoom 从封面放大/缩回时视觉连续，
/// 不会再出现在 A 页是白底红星、进详情变粉底红心这种事。
enum V1ArtworkTile {
    /// 按边长画一张自绘封面（背景 + 居中符号，符号大小按边长比例）。
    /// 颜色全部写死成实色、图不透明——之前用 systemPink 18% 半透明底 + 动态 systemPink 符号，
    /// 同一张图压在卡片（白 8% 底）和详情页（自己再铺一层粉底）上会混出不同的颜色和透明度，
    /// 看起来就是「两张封面不一样」。现在同一 kind 在任何页面都是同一组 RGB。
    static func image(for kind: V1ArtworkPlaceholder, side: CGFloat) -> UIImage? {
        let s = max(32, side)
        let favorites = kind == .favorites
        // 颜色写死成实色、底图不透明：之前用 systemPink 18% 半透明底 + 动态 systemPink 符号，
        // 压在卡片（白 8% 底）和详情页（自己再铺一层粉底）上会混出不同颜色。
        // 色域也固定成 sRGB：UIGraphicsImageRenderer 默认会跟着环境的 displayGamut 走，
        // 卡片里按 sRGB 画、详情页里按 P3 画，同一组 RGB 会变成两套数值 → 看着像两张封面。
        let background: UIColor
        let tint: UIColor
        let symbolName: String
        let scale: CGFloat
        let weight: UIImage.SymbolWeight
        if favorites {
            background = UIColor(red: 63 / 255, green: 27 / 255, blue: 34 / 255, alpha: 1)
            tint = UIColor(red: 255 / 255, green: 56 / 255, blue: 96 / 255, alpha: 1)
            symbolName = "heart.fill"
            scale = 0.34
            weight = .semibold
        } else {
            background = UIColor(red: 38 / 255, green: 38 / 255, blue: 41 / 255, alpha: 1)
            tint = UIColor(red: 110 / 255, green: 110 / 255, blue: 115 / 255, alpha: 1)
            symbolName = kind.symbolName
            scale = kind == .playlist ? 0.38 : 0.34
            weight = .regular
        }
        let format = UIGraphicsImageRendererFormat(for: UITraitCollection(displayGamut: .SRGB))
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: s, height: s), format: format).image { ctx in
            background.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
            let config = UIImage.SymbolConfiguration(pointSize: s * scale, weight: weight)
            guard let symbol = UIImage(systemName: symbolName, withConfiguration: config) else { return }
            let size = symbol.size
            let rect = CGRect(x: (s - size.width) / 2, y: (s - size.height) / 2,
                              width: size.width, height: size.height)
            symbol.withTintColor(tint, renderingMode: .alwaysOriginal).draw(in: rect)
        }
    }

    /// 按视图当前边长取绘制像素（没布局时给 512，缩放后也够清）
    static func pixelSide(for view: UIView) -> CGFloat {
        let side = max(view.bounds.width, view.bounds.height)
        guard side > 1 else { return 512 }
        return min(768, max(64, (side * UIScreen.main.scale).rounded()))
    }
}
enum V1ArtworkBinder {
    private static var tokenKey: UInt8 = 0
    private static var counter = 0

    static func nextToken(for view: UIView) -> Int {
        counter += 1
        objc_setAssociatedObject(view, &tokenKey, NSNumber(value: counter), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return counter
    }

    static func token(for view: UIView) -> Int {
        (objc_getAssociatedObject(view, &tokenKey) as? NSNumber)?.intValue ?? 0
    }

    static func bind(_ artwork: V1Artwork,
                     imageView: UIImageView,
                     placeholder: UIImageView?,
                     placeholderKind: V1ArtworkPlaceholder = .missing,
                     placeholderSymbol: String? = nil,
                     placeholderTint: UIColor? = nil,
                     pixels: Int? = nil,
                     completion: ((Bool) -> Void)? = nil) {
        let requestToken = nextToken(for: imageView)
        let kind = artwork.placeholderKind ?? placeholderKind
        // 占位统一成整张自绘封面（画在 imageView 上）：空封面 / 加载中 / 失败都是同一张图，
        // 从卡片放大到详情封面或缩回去时两边是同一套画；不再各页自己摆一个符号视图。
        func showTile() {
            imageView.image = V1ArtworkTile.image(for: kind, side: V1ArtworkTile.pixelSide(for: imageView))
            imageView.contentMode = .scaleAspectFill
            imageView.tintColor = nil
            placeholder?.isHidden = true
        }
        placeholder?.isHidden = true
        switch artwork {
        case .favorites:
            showTile()
            completion?(true)
        case .image(let image):
            imageView.image = image
            imageView.contentMode = .scaleAspectFill
            imageView.tintColor = nil
            placeholder?.isHidden = true
            completion?(true)
        case .playlist, .missing:
            showTile()
            completion?(false)
        case .file, .deferred:
            guard let raw = artwork.rawValue, !raw.isEmpty else {
                showTile()
                completion?(false)
                return
            }
            let px = pixels ?? V1ArtworkLoader.pixels(for: imageView)
            if let cached = V1ArtworkLoader.shared.cachedImage(for: raw, pixels: px) {
                imageView.image = cached
                imageView.contentMode = .scaleAspectFill
                imageView.tintColor = nil
                placeholder?.isHidden = true
                completion?(true)
                return
            }
            showTile()
            V1ArtworkLoader.shared.loadImage(for: raw, pixels: px) { [weak imageView, weak placeholder] image in
                guard let imageView, token(for: imageView) == requestToken else { return }
                if let image {
                    imageView.image = image
                    imageView.contentMode = .scaleAspectFill
                    imageView.tintColor = nil
                    placeholder?.isHidden = true
                    completion?(true)
                } else {
                    imageView.image = V1ArtworkTile.image(for: kind, side: V1ArtworkTile.pixelSide(for: imageView))
                    imageView.contentMode = .scaleAspectFill
                    imageView.tintColor = nil
                    placeholder?.isHidden = true
                    completion?(false)
                }
            }
        }
    }
}

#endif
