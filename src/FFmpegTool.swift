// ffmpeg 兜底转码（仅 macOS）
//
// ⚠️ 为什么需要（2026-11-13）：
//   macOS 的 AVFoundation 只认 FLAC / ALAC / AAC / MP3 / PCM 等，APE、WavPack、TTA、TAK、
//   WMA 这些格式系统根本没有解码器，点播只能失败。用户机器上通常装了 ffmpeg（Homebrew），
//   有的话就借它把这些文件无损转成 FLAC（FLAC 再交给原来的 AVPlayer 链路），转好的进缓存。
//
//   没有 ffmpeg 时不硬装、不自动下载二进制：直接告诉用户怎么装（前端出引导），
//   装好后点「重新检测」即可。这样 Lite 的「零外部依赖」默认仍然成立。

import Foundation

#if os(macOS)

final class FFmpegTool {
    static let shared = FFmpegTool()
    private init() {}

    private var cachedFFmpeg: String??
    private var cachedProbe: String??

    /// 测试开关：ANNIE_FFMPEG_DISABLE=1 时假装没装（用于验证「没装 ffmpeg」的引导流程）
    static var disabledForTesting: Bool {
        ProcessInfo.processInfo.environment["ANNIE_FFMPEG_DISABLE"] == "1"
    }

    // MARK: - 查找

    func ffmpegPath() -> String? {
        if let c = cachedFFmpeg { return c }
        let p = Self.disabledForTesting ? nil : Self.findBinary("ffmpeg")
        cachedFFmpeg = p
        return p
    }

    func ffprobePath() -> String? {
        if let c = cachedProbe { return c }
        let p = Self.disabledForTesting ? nil : Self.findBinary("ffprobe")
        cachedProbe = p
        return p
    }

    var isAvailable: Bool { ffmpegPath() != nil }

    /// 重新检测（用户在引导里装完 ffmpeg 后点「重新检测」）
    @discardableResult
    func resetCache() -> Bool {
        cachedFFmpeg = nil
        cachedProbe = nil
        return isAvailable
    }

    /// 查找顺序：**系统 ffmpeg 优先**，找不到再用 App 内置的。
    ///
    /// 2026-11-16（Windows 功能对齐）：安装包会把 ffmpeg/ffprobe 打进
    /// `安妮播放器.app/Contents/Resources/bin/`，没装 Homebrew 的机器也能写标签/转码。
    /// 之所以系统优先：用户机器上的 ffmpeg 往往更新，编解码器更全；内置的只做兜底。
    private static func findBinary(_ name: String) -> String? {
        // 0) 显式覆盖（测试 / 特殊安装位置）
        if let forced = ProcessInfo.processInfo.environment["ANNIE_FFMPEG_DIR"], !forced.isEmpty {
            let p = (forced as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }

        // 1) 系统常见路径
        var candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
            "/opt/local/bin/\(name)",
            "\(NSHomeDirectory())/bin/\(name)",
            "/Applications/ffmpeg/\(name)",
        ]
        // 也在 PATH 里找（从终端启动时才有意义，Finder 启动的 PATH 很短）
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/\(name)")
            }
        }
        // 常见手动安装位置
        for dir in ["/usr/local/opt/ffmpeg/bin", "/opt/homebrew/opt/ffmpeg/bin"] {
            candidates.append("\(dir)/\(name)")
        }
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }

        // 2) App 内置（打包时由 build-dmg.sh 放进 Contents/Resources/bin）
        for c in bundledCandidates(name) where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }

    /// App 内置 ffmpeg 的可能位置（正式包 / Xcode 调试包 / 开发直跑都覆盖）
    static func bundledCandidates(_ name: String) -> [String] {
        var out: [String] = []
        let main = Bundle.main
        let bundlePath = main.bundlePath
        if bundlePath.hasSuffix(".app") {
            out.append("\(bundlePath)/Contents/Resources/bin/\(name)")
            out.append("\(bundlePath)/Contents/MacOS/\(name)")
        }
        if let res = main.resourceURL {
            out.append(res.appendingPathComponent("bin/\(name)").path)
            out.append(res.appendingPathComponent(name).path)
        }
        // 可执行文件同级 / 上一级 Resources（build-dmg.sh 的产物结构）
        if let exe = main.executableURL {
            let dir = exe.deletingLastPathComponent()
            out.append(dir.appendingPathComponent(name).path)
            out.append(dir.deletingLastPathComponent()
                .appendingPathComponent("Resources/bin/\(name)").path)
        }
        return out
    }

    /// 当前 ffmpeg 是不是 App 内置的那个（设置页/诊断显示用）
    var isBundled: Bool {
        guard let p = ffmpegPath() else { return false }
        return Self.bundledCandidates("ffmpeg").contains(p)
    }

    /// 诊断信息（给「关于 / 诊断」用：ffmpeg 从哪来、版本号）
    func diagnostics() -> [String: Any] {
        var d: [String: Any] = [
            "available": isAvailable,
            "bundled": isBundled,
            "probeAvailable": ffprobePath() != nil,
        ]
        if let p = ffmpegPath() { d["path"] = p }
        if let p = ffprobePath() { d["probePath"] = p }
        if let p = ffmpegPath() {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: p)
            proc.arguments = ["-version"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = Pipe()
            if (try? proc.run()) != nil {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                if let text = String(data: data, encoding: .utf8),
                   let first = text.split(separator: "\n").first {
                    d["version"] = String(first)
                }
            }
        }
        return d
    }

    // MARK: - 探测

    /// 读时长（秒）与格式信息；失败返回空
    func probe(_ path: String) -> [String: Any] {
        guard let ffp = ffprobePath() else { return [:] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffp)
        p.arguments = ["-v", "error", "-select_streams", "a:0",
                       "-show_entries", "stream=codec_name,sample_rate,channels,bits_per_raw_sample",
                       "-show_entries", "format=duration",
                       "-of", "default=noprint_wrappers=1", path]
        let out = Pipe()
        p.standardOutput = out; p.standardError = Pipe()
        do { try p.run() } catch { return [:] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return [:] }
        var info: [String: Any] = [:]
        for line in text.split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let k = String(kv[0]), v = String(kv[1]).trimmingCharacters(in: .whitespaces)
            switch k {
            case "codec_name": info["codec"] = v.uppercased()
            case "sample_rate": info["sampleRate"] = Double(v) ?? 0
            case "channels": info["channels"] = Int(v) ?? 0
            case "bits_per_raw_sample": info["bitDepth"] = Int(v) ?? 0
            case "duration": info["duration"] = Double(v) ?? 0
            default: break
            }
        }
        return info
    }

    // MARK: - 缓存

    static var cacheDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AnnieMac/ffmpeg-cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cachePath(for source: String) -> String {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: source)) ?? [:]
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? Int64) ?? 0
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ s: String) { for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100_0000_01b3 } }
        mix(source); mix("|\(mtime)|\(size)")
        return cacheDir.appendingPathComponent(String(format: "ff-%016llx.flac", h)).path
    }

    static func trimCache(maxBytes: Int64 = 2 * 1024 * 1024 * 1024) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        var items: [(URL, Date, Int64)] = []
        var total: Int64 = 0
        for f in files {
            let v = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let size = Int64(v?.fileSize ?? 0)
            items.append((f, v?.contentModificationDate ?? Date.distantPast, size))
            total += size
        }
        guard total > maxBytes else { return }
        items.sort { $0.1 < $1.1 }
        for it in items {
            if total <= maxBytes / 2 { break }
            try? fm.removeItem(at: it.0)
            total -= it.2
        }
    }

    // MARK: - 转码

    struct TranscodeResult {
        var ok: Bool
        var flacPath: String = ""
        var duration: Double = 0
        var error: String?
    }

    /// 把任意 ffmpeg 能解的音频无损转成 FLAC（同采样率/位深），写进缓存。
    /// 命中缓存直接返回。
    func transcodeToFLAC(source: String, progress: ((Double) -> Void)? = nil) -> TranscodeResult {
        guard let ff = ffmpegPath() else {
            return TranscodeResult(ok: false, error: "未安装 ffmpeg")
        }
        let out = Self.cachePath(for: source)
        let meta = probe(source)
        let duration = (meta["duration"] as? Double) ?? 0
        if let sz = (try? FileManager.default.attributesOfItem(atPath: out))?[.size] as? Int64,
           sz > 1024 {
            return TranscodeResult(ok: true, flacPath: out, duration: duration)
        }

        // ⚠️ 临时文件必须保留 .flac 后缀：否则 ffmpeg 无法从扩展名推断封装格式，
        //    会报 "Error opening output files: Invalid argument"
        let tmp = out.replacingOccurrences(of: ".flac", with: "-\(getpid())-\(UInt32.random(in: 0..<UInt32.max)).tmp.flac")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ff)
        p.arguments = [
            "-hide_banner", "-loglevel", "error", "-y",
            "-i", source,
            "-vn",
            "-map", "0:a:0",
            "-c:a", "flac",
            // ⚠️ 必须固定标准块大小：TTA 等源会被 ffmpeg 编成 46080 样本一块的 FLAC，
            //    Apple 的 FLAC 解码器不认（报 'fmt?'），AVPlayer 打不开
            "-frame_size", "4096",
            "-compression_level", "5",
            "-progress", "pipe:1", "-nostats",
            tmp,
        ]
        let stdout = Pipe()
        let stderr = Pipe()
        p.standardOutput = stdout
        p.standardError = stderr

        do { try p.run() } catch {
            return TranscodeResult(ok: false, error: "启动 ffmpeg 失败：\(error.localizedDescription)")
        }

        // 解析 -progress 的 out_time_us / out_time_ms（单位都是微秒）
        if let prog = progress, duration > 0 {
            let handle = stdout.fileHandleForReading
            var buf = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buf.append(chunk)
                while let nl = buf.firstIndex(of: 0x0A) {
                    let lineData = buf.subdata(in: 0..<nl)
                    buf.removeSubrange(0...nl)
                    guard let line = String(data: lineData, encoding: .utf8) else { continue }
                    let kv = line.split(separator: "=", maxSplits: 1)
                    guard kv.count == 2 else { continue }
                    let k = String(kv[0])
                    guard k == "out_time_us" || k == "out_time_ms" else { continue }
                    if let us = Double(String(kv[1])), us >= 0 {
                        prog(min(1.0, us / 1_000_000.0 / duration))
                    }
                }
            }
        } else {
            // 不关心进度时也要把 stdout 读空，否则 ffmpeg 可能阻塞
            _ = stdout.fileHandleForReading.readDataToEndOfFile()
        }
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()

        guard p.terminationStatus == 0 else {
            try? FileManager.default.removeItem(atPath: tmp)
            let msg = String(data: errData, encoding: .utf8)?
                .split(separator: "\n").last.map(String.init) ?? "ffmpeg 转码失败"
            return TranscodeResult(ok: false, error: msg)
        }
        try? FileManager.default.removeItem(atPath: out)
        do {
            try FileManager.default.moveItem(atPath: tmp, toPath: out)
        } catch {
            try? FileManager.default.removeItem(atPath: tmp)
            return TranscodeResult(ok: false, error: "写入缓存失败：\(error.localizedDescription)")
        }
        progress?(1.0)
        return TranscodeResult(ok: true, flacPath: out, duration: duration)
    }
}

#endif
