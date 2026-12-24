// 音频元数据读取服务（资料库的标题/艺术家/专辑/封面）
//
// ⚠️ 为什么需要（2026-10-23）：
//   前端资料库（歌曲/专辑/文件夹视图）依赖 `window.mine.meta` / `metaBatch` /
//   `metaFullBatch` 三个接口来显示「标题 / 艺术家 / 专辑 / 封面 / 位深 / 采样率」，
//   但这三个方法只在 Bridge.allMethods 里注册了名字，dispatch 里**没有实现** →
//   落到 default 返回空值 → 资料库永远显示文件名、没有封面、没有歌手。
//
//   这里用 AVFoundation 读音频文件的元数据（Mac 原生，支持 m4a/flac/mp3/wav 等），
//   封面转成小尺寸 JPEG 的 data URI（WKWebView 里直接能当 <img src> 用，
//   不用再给本地 HTTP 服务器加封面路由）。
//
// 缓存策略：
//   · 主进程内存缓存（path + mtime 作为 key），避免重复读盘
//   · metaBatch 一次最多 200 个，分块处理

import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// 音频元数据读取
final class AudioMetaService {
    static let shared = AudioMetaService()

    /// 简单内存缓存：path → (mtime, meta)
    private var cache: [String: (mtime: TimeInterval, meta: [String: Any])] = [:]
    private let lock = NSLock()
    /// 封面缓存：path → data URI（避免重复压缩）
    private var coverCache: [String: String] = [:]

    private init() {}

    // MARK: - 公共接口

    /// 单个文件元数据（前端 `mine.meta(path)`）
    func meta(path: String) -> [String: Any] {
        guard !path.isEmpty else { return [:] }
        if let m = cachedMeta(path) { return m }
        let m = readMeta(path, deep: false)
        storeMeta(path, m)
        return m
    }

    /// 批量元数据（前端 `mine.metaBatch([path...])`）→ {path: meta}
    func metaBatch(_ paths: [String]) -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for p in paths.prefix(200) {
            let m = meta(path: p)
            if !m.isEmpty { out[p] = m }
        }
        return out
    }

    /// 深度元数据（前端 `mine.metaFullBatch([path...])`）：额外带位深/采样率/码率/声道
    func metaFullBatch(_ paths: [String]) -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for p in paths.prefix(50) {
            var m = meta(path: p)
            if m.isEmpty { continue }
            if m["_full"] == nil, let deep = readDeepAudioInfo(p) {
                m.merge(deep) { _, new in new }
                m["_full"] = 1
                storeMeta(p, m)
            }
            out[p] = m
        }
        return out
    }

    // MARK: - 缓存

    private func fileMtime(_ path: String) -> TimeInterval {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate]
            .flatMap { ($0 as? Date)?.timeIntervalSince1970 } ?? 0
    }

    private func cachedMeta(_ path: String) -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        guard let e = cache[path] else { return nil }
        return e.mtime == fileMtime(path) ? e.meta : nil
    }

    private func storeMeta(_ path: String, _ m: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        cache[path] = (fileMtime(path), m)
    }

    // MARK: - 读取

    private func readMeta(_ path: String, deep: Bool) -> [String: Any] {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return ["fail": true] }

        // ⚠️ 2026-11-13：DSF/DFF 没法走 AVFoundation（直接报格式不支持），
        //   时长/格式用 DSD 解析器读文件头；标题/歌手等没有通用标准，按文件名兜底。
        if DsdDecoder.isDsd(path: path) {
            let baseName = (path as NSString).lastPathComponent
            let noExt = (baseName as NSString).deletingPathExtension
            var out: [String: Any] = [
                "file": baseName, "title": noExt, "name": baseName, "codec": "DSD",
            ]
            if let info = DsdDecoder.shared.probe(path: path) {
                out["duration"] = info.duration
                out["codec"] = info.formatName
                out["sampleRate"] = Double(info.sampleRate)
                out["bitDepth"] = 1
                out["channels"] = info.channels
                out["dsdLevel"] = info.level
            }
            if let r = noExt.range(of: " - ") {
                let artist = String(noExt[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let title = String(noExt[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !artist.isEmpty { out["artist"] = artist }
                if !title.isEmpty { out["title"] = title }
            }
            out["_full"] = 1
            return out
        }

        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: false,
        ])

        var out: [String: Any] = [:]
        // 文件名兜底
        let baseName = (path as NSString).lastPathComponent
        let noExt = (baseName as NSString).deletingPathExtension
        out["file"] = baseName
        out["title"] = noExt
        out["name"] = baseName

        // 时长
        let dur = CMTimeGetSeconds(asset.duration)
        if dur.isFinite, dur > 0 {
            out["duration"] = dur
        }

        // 元数据：commonMetadata + iTunes metadata 一起扫，按 identifier 匹配
        // （commonKey* 只有 title/artist/album 等少数几个；albumArtist/track/disc
        //   在 iTunes metadata 里，得用 identifier 判断）
        // ⚠️ 2026-10-23 修复「MP3/FLAC 文件的标签读不到」：
        //   AVFoundation 对 MP3 的 metadata item，identifier.rawValue 是 **ID3 帧 ID**
        //   （id3/tit2、id3/tpe1、id3/talb…），不是 "title"/"artist"/"album" 这种词，
        //   之前用 `id.contains("title")` 的字符串匹配根本命中不了 → 所有 MP3 的
        //   标题/歌手/专辑全部读不到（资料库显示文件名 + 专辑空）。
        //   现在改成两路匹配：
        //     ① commonMetadata 的 commonKey（AVFoundation 已解析的通用字段）
        //     ② asset.metadata 的 ID3 帧 / iTunes 字段（albumArtist、track、disc 等）
        for item in asset.commonMetadata {
            guard let key = item.commonKey else { continue }
            switch key {
            case .commonKeyTitle:
                if let v = item.stringValue, !v.isEmpty { out["title"] = v }
            case .commonKeyArtist:
                if let v = item.stringValue, !v.isEmpty { out["artist"] = v }
            case .commonKeyAlbumName:
                if let v = item.stringValue, !v.isEmpty { out["album"] = v }
            case .commonKeyCreationDate:
                if let v = item.stringValue, !v.isEmpty { out["year"] = v }
            case .commonKeyType:
                if let v = item.stringValue, !v.isEmpty { out["genre"] = v }
            case .commonKeyArtwork:
                if let data = item.dataValue, let uri = Self.makeCoverDataURI(data) {
                    out["cover"] = uri
                }
            default:
                break
            }
        }
        // ② ID3 帧 / iTunes 专有字段（commonMetadata 里没有的）
        for item in asset.metadata {
            let id = (item.identifier?.rawValue ?? "").lowercased()
            // 常见 ID3v2 帧：tit2=标题 tpe1=艺术家 talb=专辑 tpe2=专辑艺术家
            //               tcon=流派 trck=音轨 tpos=碟号 tyer/tdrc=年份 apic=封面
            if id.contains("tit2") || id.contains("tabl") {
                if let v = item.stringValue, !v.isEmpty, out["title"] == nil { out["title"] = v }
            } else if id.contains("tpe1") || id.contains("tpe2") || id.contains("aartist") {
                if let v = item.stringValue, !v.isEmpty {
                    if out["artist"] == nil { out["artist"] = v }
                    if id.contains("tpe2") { out["albumArtist"] = v }
                }
            } else if id.contains("talb") || (id.contains("album") && !id.contains("artist")) {
                if let v = item.stringValue, !v.isEmpty, out["album"] == nil { out["album"] = v }
            } else if id.contains("tcon") || id.contains("genre") {
                if let v = item.stringValue, !v.isEmpty, out["genre"] == nil { out["genre"] = v }
            } else if id.contains("trck") || (id.contains("track") && id.contains("number")) {
                if let n = item.numberValue?.intValue { out["track"] = n }
            } else if id.contains("tpos") || (id.contains("disc") && id.contains("number")) {
                if let n = item.numberValue?.intValue { out["disc"] = n }
            } else if id.contains("tyer") || id.contains("tdrc") || id.contains("creationdate") {
                if let v = item.stringValue, !v.isEmpty, out["year"] == nil { out["year"] = v }
            } else if id.contains("apic") || id.contains("artwork") || id.contains("cover") {
                if out["cover"] == nil, let data = item.dataValue,
                   let uri = Self.makeCoverDataURI(data) {
                    out["cover"] = uri
                }
            }
        }
        out.removeValue(forKey: "_titleSet")

        // 时长也从 format 兜底
        if out["duration"] == nil,
           let track = asset.tracks(withMediaType: .audio).first {
            let d = CMTimeGetSeconds(track.timeRange.duration)
            if d.isFinite, d > 0 { out["duration"] = d }
        }

        // ⚠️ 2026-10-23 兜底 1：文件没内嵌封面时，找同目录同名图片
        //   （下载器把封面单独存成「艺术家 - 标题.jpg」，不写进音频标签）
        if out["cover"] == nil {
            let dir = (path as NSString).deletingLastPathComponent
            let stem = (baseName as NSString).deletingPathExtension
            for ext in ["jpg", "jpeg", "png", "webp"] {
                let cp = (dir as NSString).appendingPathComponent("\(stem).\(ext)")
                if let data = try? Data(contentsOf: URL(fileURLWithPath: cp)),
                   let uri = Self.makeCoverDataURI(data) {
                    out["cover"] = uri
                    break
                }
            }
        }

        // ⚠️ 2026-10-23 兜底 2：文件没有 artist 标签时，解析文件名
        //   下载器保存为「艺术家 - 标题.mp3」格式
        if out["artist"] == nil || (out["artist"] as? String)?.isEmpty == true {
            if let r = noExt.range(of: " - ") {
                let artist = String(noExt[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let title = String(noExt[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !artist.isEmpty { out["artist"] = artist }
                if !title.isEmpty { out["title"] = title }
            }
        }

        // 深读：位深/采样率/码率/声道
        if deep, let d = readDeepAudioInfo(path) {
            out.merge(d) { _, new in new }
            out["_full"] = 1
        }
        return out
    }

    /// 音频格式详情（前端 am-render.js 显示「位深 / 采样率 / 码率 / 声道」用）
    private func readDeepAudioInfo(_ path: String) -> [String: Any]? {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        let asset = AVURLAsset(url: url, options: nil)
        guard let track = asset.tracks(withMediaType: .audio).first else { return nil }
        var out: [String: Any] = [:]
        if let fd = track.formatDescriptions.first {
            let desc = fd as! CMFormatDescription
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            // FourCC 转字符串（alac / mp4a / fLaC ...）
            let chars: [UInt8] = [
                UInt8((sub >> 24) & 0xff), UInt8((sub >> 16) & 0xff),
                UInt8((sub >> 8) & 0xff), UInt8(sub & 0xff),
            ]
            let codec = String(bytes: chars, encoding: .ascii)?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if !codec.isEmpty { out["codec"] = codec }

            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                out["sampleRate"] = asbd.mSampleRate
                out["channels"] = Int(asbd.mChannelsPerFrame)
                // 位深：mBitsPerChannel 有时为 0，用 bytesPerFrame/channels 推算
                var bits = Int(asbd.mBitsPerChannel)
                if bits == 0, asbd.mBytesPerFrame > 0, asbd.mChannelsPerFrame > 0 {
                    bits = Int(asbd.mBytesPerFrame / asbd.mChannelsPerFrame * 8)
                }
                if bits > 0 { out["bitDepth"] = bits }
            }
        }
        let est = track.estimatedDataRate
        if est.isFinite, est > 0 {
            out["bitrate"] = Double(est) / 1000.0   // kbps
        }
        return out.isEmpty ? nil : out
    }

    // MARK: - 封面

    /// 把封面原始数据压成小尺寸 JPEG data URI（WKWebView 可直接用）
    /// - 失败（数据不是图片）返回 nil
    static func makeCoverDataURI(_ data: Data, maxSide: CGFloat = 320, quality: CGFloat = 0.72) -> String? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        else { return nil }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let jopts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, thumb, jopts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let b64 = (out as Data).base64EncodedString()
        return "data:image/jpeg;base64," + b64
    }

    /// 供「专辑网格」用：从音频文件提取封面 URL（data URI）
    func coverURI(path: String) -> String? {
        lock.lock()
        if let c = coverCache[path] { lock.unlock(); return c }
        lock.unlock()
        let m = meta(path: path)
        if let c = m["cover"] as? String {
            lock.lock(); coverCache[path] = c; lock.unlock()
            return c
        }
        return nil
    }
}


// MARK: - 本地音频特征分析（BPM / 能量 / 明亮度 / 低频占比）—— 不靠关键词，靠音频本身

import Accelerate

struct V1AudioFeature: Codable {
    var bpm: Double = 0
    var energy: Double = 0        // 0..1（低→高）
    var brightness: Double = 0    // 0..1（暗→亮，频谱质心）
    var lowRatio: Double = 0      // 0..1 低频(<250Hz)占比
    var highRatio: Double = 0     // 0..1 高频(>4kHz)占比
    var zcr: Double = 0
    var duration: Double = 0
    var at: Double = 0

    var summary: String {
        let b = bpm > 0 ? String(format: "BPM %.0f", bpm) : "BPM -"
        let e = energy > 0.66 ? "高能量" : (energy > 0.33 ? "中能量" : "低能量")
        let br = brightness > 0.55 ? "明亮" : "偏暗"
        return "\(b) · \(e) · \(br)"
    }
}

/// 特征库：按歌曲存本地分析结果，增量补算（只算本机有文件的歌）
final class V1AudioFeatureStore {
    static let shared = V1AudioFeatureStore()
    private var features: [String: V1AudioFeature] = [:]
    private var running = false
    private let lock = NSLock()

    static func key(_ song: [String: Any]) -> String {
        if let p = song["path"] as? String, !p.isEmpty { return "p:" + p }
        let t = ((song["title"] as? String) ?? (song["name"] as? String) ?? "").lowercased()
        let a = ((song["artist"] as? String) ?? (song["singer"] as? String) ?? "").lowercased()
        return "m:" + t + "|" + a
    }

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AnnieMac")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("audio_features.json")
    }

    private init() { load() }

    private func load() {
        guard let d = try? Data(contentsOf: fileURL),
              let obj = try? JSONDecoder().decode([String: V1AudioFeature].self, from: d) else { return }
        features = obj
    }

    func feature(for song: [String: Any]) -> V1AudioFeature? {
        lock.lock(); defer { lock.unlock() }
        return features[Self.key(song)]
    }

    func has(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return features[key] != nil
    }

    func store(_ f: V1AudioFeature, key: String) {
        lock.lock()
        features[key] = f
        let snap = features
        lock.unlock()
        if let d = try? JSONEncoder().encode(snap) { try? d.write(to: fileURL) }
    }

    // MARK: 口味画像（最近听 + 资料库 + 我喜欢）

    struct Taste {
        var bpm: Double = 0
        var energy: Double = 0
        var brightness: Double = 0
        var lowRatio: Double = 0
        var highRatio: Double = 0
        var count: Int = 0
    }

    /// 用「我喜欢（权重 3） + 最近播放（权重 2） + 资料库（权重 1）」里有特征数据的歌算加权均值画像
    func tasteProfile() -> Taste {
        var items: [([String: Any], Double)] = []
        for s in LibraryStore.shared.favoriteSongs() { items.append((s, 3.0)) }
        for s in V1NowPlaying.shared.recentSongs.prefix(30) { items.append((s, 2.0)) }
        for s in LibraryStore.shared.tracksSnapshot() { items.append((s, 1.0)) }
        var t = Taste()
        var wSum = 0.0
        for (s, w) in items {
            guard let f = feature(for: s) else { continue }
            t.bpm += f.bpm * w
            t.energy += f.energy * w
            t.brightness += f.brightness * w
            t.lowRatio += f.lowRatio * w
            t.highRatio += f.highRatio * w
            wSum += w
            t.count += 1
        }
        if wSum > 0 {
            t.bpm /= wSum; t.energy /= wSum; t.brightness /= wSum
            t.lowRatio /= wSum; t.highRatio /= wSum
        }
        return t
    }

    /// 与画像的相似度 0..1（越大越像）
    func similarity(of f: V1AudioFeature, to t: Taste) -> Double {
        guard t.count > 0 else { return 0 }
        let bpmN = min(1, abs(f.bpm - t.bpm) / 80.0)
        let d = 0.28 * bpmN
            + 0.30 * abs(f.energy - t.energy)
            + 0.24 * abs(f.brightness - t.brightness)
            + 0.10 * abs(f.lowRatio - t.lowRatio)
            + 0.08 * abs(f.highRatio - t.highRatio)
        return max(0, 1 - d)
    }

    /// 按口味画像给候选歌重排（没有特征数据的保持原位，排在后面）
    func sortByTaste(_ songs: [[String: Any]]) -> [[String: Any]] {
        let t = tasteProfile()
        guard t.count > 0 else { return songs }
        var scored: [(Int, Double, [String: Any])] = []
        for (i, s) in songs.enumerated() {
            if let f = feature(for: s) {
                scored.append((i, similarity(of: f, to: t) + 1.0, s))
            } else {
                scored.append((i, 0, s))
            }
        }
        return scored.sorted { a, b in
            if a.1 == b.1 { return a.0 < b.0 }
            return a.1 > b.1
        }.map { $0.2 }
    }

    /// 后台增量分析本机曲目（每首最多读前 60 秒，一次只跑一个）
    func analyzeMissing() {
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        lock.unlock()
        let tracks = LibraryStore.shared.tracksSnapshot()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            for t in tracks {
                guard let path = t["path"] as? String, !path.isEmpty,
                      FileManager.default.fileExists(atPath: path) else { continue }
                let k = Self.key(t)
                if self.has(k) { continue }
                if let f = Self.analyze(path: path) { self.store(f, key: k) }
            }
            self.lock.lock(); self.running = false; self.lock.unlock()
        }
    }

    /// 读音频 → 单声道 float → RMS / ZCR / 频谱 / BPM
    static func analyze(path: String) -> V1AudioFeature? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: path)) else { return nil }
        let fmt = file.processingFormat
        let rate = fmt.sampleRate
        let maxFrames = AVAudioFramePosition(rate * min(60, Double(file.length) / max(1, rate)))
        let frames = AVAudioFrameCount(min(file.length, maxFrames))
        guard frames > 8000 else { return nil }
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames) else { return nil }
        do { try file.read(into: buf, frameCount: frames) } catch { return nil }
        guard let ch = buf.floatChannelData, buf.frameLength > 0 else { return nil }
        let n = Int(buf.frameLength)
        let cc = Int(fmt.channelCount)
        var mono = [Float](repeating: 0, count: n)
        for c in 0..<cc {
            let p = ch[c]
            for i in 0..<n { mono[i] += p[i] }
        }
        if cc > 1 { let inv = 1 / Float(cc); for i in 0..<n { mono[i] *= inv } }

        var f = V1AudioFeature()
        f.duration = Double(file.length) / max(1, rate)
        f.at = Date().timeIntervalSince1970

        // 能量（RMS dB → 0..1）
        var sumSq: Float = 0
        for x in mono { sumSq += x * x }
        let rms = sqrt(sumSq / Float(n))
        let db = 20 * log10(max(rms, 1e-6))
        f.energy = Double(min(1, max(0, (db + 50) / 40)))

        // 过零率（近似每 0.1 秒）
        var zc = 0
        for i in 1..<n { if (mono[i] >= 0) != (mono[i - 1] >= 0) { zc += 1 } }
        f.zcr = Double(zc) / max(0.001, f.duration)

        // 频谱：取前 60 秒里的 64 帧 2048 点 FFT
        let fftN = 2048
        let log2n = vDSP_Length(log2(Float(fftN)))
        guard let fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return f }
        defer { vDSP_destroy_fftsetup(fftSetup) }
        var centroidSum: Double = 0
        var magSum: Double = 0
        var lowSum: Double = 0
        var highSum: Double = 0
        var total: Double = 0
        let step = max(fftN, n / 64)
        var real = [Float](repeating: 0, count: fftN / 2)
        var imag = [Float](repeating: 0, count: fftN / 2)
        var window = [Float](repeating: 0, count: fftN)
        vDSP_hann_window(&window, vDSP_Length(fftN), Int32(vDSP_HANN_NORM))
        var idx = 0
        while idx + fftN <= n && idx < step * 64 {
            var frame = [Float](repeating: 0, count: fftN)
            for i in 0..<fftN { frame[i] = mono[idx + i] * window[i] }
            var zero: Float = 0
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    frame.withUnsafeBytes { raw in
                        let cp = raw.bindMemory(to: DSPComplex.self)
                        vDSP_ctoz(cp.baseAddress!, 2, &split, 1, vDSP_Length(fftN / 2))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    _ = zero
                }
            }
            var mags = [Float](repeating: 0, count: fftN / 2)
            for i in 0..<(fftN / 2) {
                let m = sqrt(real[i] * real[i] + imag[i] * imag[i])
                mags[i] = m
            }
            let binHz = Float(rate) / Float(fftN)
            for i in 1..<(fftN / 2) {
                let hz = Float(i) * binHz
                let m = Double(mags[i])
                centroidSum += m * Double(hz)
                magSum += m
                if hz < 250 { lowSum += m }
                if hz > 4000 { highSum += m }
                total += m
            }
            idx += step
        }
        if magSum > 0 {
            let centroid = centroidSum / magSum
            f.brightness = Double(min(1, max(0, centroid / (Double(rate) / 2))))
        }
        if total > 0 {
            f.lowRatio = lowSum / total
            f.highRatio = highSum / total
        }

        // BPM：能量包络 + 自相关（60..180 BPM）
        let hop = 512
        let blocks = n / hop
        if blocks > 8 {
            var env = [Float](repeating: 0, count: blocks)
            for b in 0..<blocks {
                var s: Float = 0
                for i in 0..<hop { let x = mono[b * hop + i]; s += x * x }
                env[b] = sqrt(s / Float(hop))
            }
            var onset = [Float](repeating: 0, count: blocks)
            for b in 1..<blocks { onset[b] = max(0, env[b] - env[b - 1]) }
            let fps = Double(rate) / Double(hop)
            let minLag = max(1, Int((60.0 / 180.0) * fps))
            let maxLag = min(blocks - 1, Int((60.0 / 60.0) * fps))
            if maxLag > minLag {
                var bestLag = 0
                var bestVal: Double = -1
                for lag in minLag...maxLag {
                    var s: Double = 0
                    for i in 0..<(blocks - lag) { s += Double(onset[i]) * Double(onset[i + lag]) }
                    if s > bestVal { bestVal = s; bestLag = lag }
                }
                if bestLag > 0 { f.bpm = 60.0 * fps / Double(bestLag) }
            }
        }
        return f
    }
}
