// 标签写入核心（macOS）
//
// 为什么单独抽出来（2026-11-16，Windows 功能对齐）：
//   · 标签编辑器（MediaTagService）、下载嵌入（DownloadQueue / QobuzService）都需要
//     「同一个 ffmpeg 写标签实现」，原来写死在 MediaTagService 里，下载链路只能重复调它，
//     一改就得两边同步。
//   · 这一层同时负责**文件头校验**：下载完先看魔数是不是真音频，别把「HTML 错误页 /
//     版权提示 JSON」当歌曲存下来（Windows 版同款校验）。
//   · CUE / ISO 明确拒绝，不静默当成功。
//
// 约束：
//   · ffmpeg 只用 `-c copy`，绝不重新编码；
//   · 先写同目录临时文件再原子替换，失败不动原文件；
//   · 所有失败返回中文原因，不返回「成功但其实没写」。
//
// 仅 macOS 编译（iOS 不能起子进程，MediaTagService 在 iOS 上仍走 AVFoundation 分支）。

#if os(macOS)

import Foundation

enum TagWriter {

    // MARK: - 结果

    struct Outcome {
        var ok: Bool
        /// 失败原因（中文，可直接显示）
        var reason: String?
        /// 是否真的执行了写盘（没有要写的字段时为 false）
        var changed: Bool = false
        /// 最终文件路径
        var path: String = ""
        /// ffmpeg 原始错误（排查用，截断）
        var detail: String?
        /// 该容器无法承载、已被跳过的字段（中文名），由调用方提示用户
        var dropped: [String] = []
    }

    // MARK: - 11 个标签字段（UI 字段 → ffmpeg metadata key）

    static let fieldMap: [(ui: String, ff: String)] = [
        ("title", "title"),
        ("artist", "artist"),
        ("album", "album"),
        ("albumArtist", "album_artist"),
        ("genre", "genre"),
        ("date", "date"),
        ("track", "track"),
        ("disc", "disc"),
        ("composer", "composer"),
        ("publisher", "publisher"),
        ("comment", "comment"),
    ]

    /// 附加字段（歌词类）：UI 字段 → metadata key
    ///
    /// 说明：FLAC / OGG 走 Vorbis comment，任何 key 都能存；
    /// MP3 走 ID3v2 TXXX 帧（ffmpeg 自动处理未知 key）；
    /// M4A 走 iTunes 自由字段。播放器认不认取决于对方，但数据都在文件里。
    static let extraFieldMap: [(ui: String, ff: String)] = [
        ("lyrics", "lyrics"),                       // 主歌词（LRC 文本）
        ("lyricsTranslation", "lyrics_translation"),// 翻译歌词
        ("lyricsWord", "lyrics_word"),              // 逐字歌词（awlrc / KRC 转出来的字级 LRC）
    ]

    /// 可以直接写标签的音频扩展名
    static let supportedExts: Set<String> = [
        "mp3", "flac", "m4a", "mp4", "aac", "wav", "aiff", "aif", "ape",
        "ogg", "opus", "wv", "dsf", "dff",
    ]

    /// 明确拒绝的「容器/索引」文件
    static let rejectedExts: [String: String] = [
        "cue": "CUE 是分轨索引文件，本身没有音频流，不能直接写标签；请先分轨成独立音频文件再编辑",
        "iso": "ISO 是光盘镜像，不能直接写标签；请先提取分轨（SACD ISO 请用 SACD 分轨）",
    ]

    // MARK: - 文件头（魔数）校验

    /// 嗅探文件头，返回识别出的格式（"flac"/"mp3"/"m4a"/"wav"/"aiff"/"ape"/"ogg"/"dsf"/"dff"/"wv"/"tak"/"unknown"…）
    static func sniffHeader(path: String) -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else { return "unreadable" }
        defer { try? fh.close() }
        let head = (try? fh.read(upToCount: 32)) ?? Data()
        guard head.count >= 4 else { return "empty" }
        func str(_ r: Range<Int>) -> String {
            guard head.count >= r.upperBound else { return "" }
            return String(data: head.subdata(in: r), encoding: .ascii) ?? ""
        }
        let b = [UInt8](head)
        if b.count >= 4, b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 { return "flac" }  // fLaC
        if b.count >= 4, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return "mp3" }                   // ID3
        if b.count >= 2, b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 {
            // 0xFFEx / 0xFFFx：MPEG 音频帧或 ADTS AAC
            if (b[1] & 0xF6) == 0xF0 { return "aac" }
            return "mp3"
        }
        if b.count >= 8, str(4..<8) == "ftyp" { return "m4a" }
        if str(0..<4) == "RIFF" { return "wav" }
        if str(0..<4) == "FORM" { return "aiff" }
        if str(0..<4) == "MAC " { return "ape" }
        if str(0..<4) == "OggS" { return "ogg" }
        if str(0..<4) == "wvpk" { return "wv" }
        if str(0..<4) == "tBaK" { return "tak" }
        if str(0..<4) == "DSD " { return "dsf" }
        if str(0..<4) == "FRM8" { return "dff" }
        if str(0..<4) == "MPCK" || str(0..<3) == "MP+" { return "mpc" }
        // 常见「下载下来其实不是音频」的情况
        let text = String(data: head, encoding: .utf8) ?? ""
        if text.hasPrefix("<!") || text.hasPrefix("<html") || text.hasPrefix("<HTML") {
            return "html"
        }
        if text.hasPrefix("{") || text.hasPrefix("[") { return "json" }
        return "unknown"
    }

    /// 校验「扩展名 ↔ 真实文件头」是否一致。
    /// - Returns: nil 表示通过；否则返回中文原因
    static func validateAudioHeader(path: String, expectedExt: String? = nil) -> String? {
        let ext = (expectedExt ?? (path as NSString).pathExtension).lowercased()
        let sniffed = sniffHeader(path: path)
        let human: [String: String] = [
            "html": "一个网页（多半是链接过期/需要会员的错误页）",
            "json": "一段 JSON（多半是接口报错内容）",
            "empty": "空文件",
            "unreadable": "无法读取",
            "unknown": "无法识别的数据",
        ]
        if let h = human[sniffed] {
            return "文件头校验失败：下载到的不是音频文件，而是\(h)"
        }
        switch ext {
        case "flac":
            // flac 文件必须是 fLaC（少数是 ID3 前缀 + fLaC，ffmpeg 能处理，但我们要提示）
            if sniffed != "flac" {
                return "文件头校验失败：扩展名是 .flac，实际是 \(sniffed.uppercased()) 数据"
            }
        case "mp3":
            if sniffed != "mp3" && sniffed != "aac" {
                return "文件头校验失败：扩展名是 .mp3，实际是 \(sniffed.uppercased()) 数据"
            }
        case "m4a", "mp4":
            if sniffed != "m4a" {
                return "文件头校验失败：扩展名是 .\(ext)，实际是 \(sniffed.uppercased()) 数据"
            }
        case "wav":
            if sniffed != "wav" {
                return "文件头校验失败：扩展名是 .wav，实际是 \(sniffed.uppercased()) 数据"
            }
        case "aiff", "aif":
            if sniffed != "aiff" {
                return "文件头校验失败：扩展名是 .\(ext)，实际是 \(sniffed.uppercased()) 数据"
            }
        case "ape":
            if sniffed != "ape" {
                return "文件头校验失败：扩展名是 .ape，实际是 \(sniffed.uppercased()) 数据"
            }
        case "ogg", "opus":
            if sniffed != "ogg" {
                return "文件头校验失败：扩展名是 .\(ext)，实际是 \(sniffed.uppercased()) 数据"
            }
        case "dsf":
            if sniffed != "dsf" {
                return "文件头校验失败：扩展名是 .dsf，实际是 \(sniffed.uppercased()) 数据"
            }
        case "dff":
            if sniffed != "dff" {
                return "文件头校验失败：扩展名是 .dff，实际是 \(sniffed.uppercased()) 数据"
            }
        default:
            break
        }
        return nil
    }

    // MARK: - 写标签

    /// 写标签（-c copy，不重新编码）
    /// - Parameters:
    ///   - fields: UI 字段（见 fieldMap / extraFieldMap），空字符串忽略；
    ///             特殊键 "clearTags" = true 时先清空原有元数据再写。
    ///   - coverFile: 封面图片路径（jpg/png）；nil 时保留文件原有封面。
    ///   - ffmpeg: 明确指定 ffmpeg 路径；nil 时用 FFmpegTool（系统 → App 内置）。
    static func write(path: String, fields: [String: Any], coverFile: String?,
                      ffmpeg: String? = nil) -> Outcome {
        let fm = FileManager.default
        guard !path.isEmpty else { return Outcome(ok: false, reason: "缺少文件路径") }
        guard fm.fileExists(atPath: path) else {
            return Outcome(ok: false, reason: "文件不存在：\(path)")
        }
        let ext = (path as NSString).pathExtension.lowercased()
        if let why = rejectedExts[ext] {
            return Outcome(ok: false, reason: why)
        }
        guard supportedExts.contains(ext) else {
            return Outcome(ok: false, reason: "不支持写该格式的标签（.\(ext)）")
        }
        guard let ff = ffmpeg ?? FFmpegTool.shared.ffmpegPath() else {
            return Outcome(ok: false,
                           reason: "缺少 ffmpeg，无法写入标签。请先安装 ffmpeg（brew install ffmpeg），"
                               + "或使用内置 ffmpeg 的安装包。")
        }

        // 写之前先确认文件本身是音频（避免把坏文件写得更坏）
        if let bad = validateAudioHeader(path: path, expectedExt: ext) {
            return Outcome(ok: false, reason: bad)
        }

        let hasCover = (coverFile?.isEmpty == false) && fm.fileExists(atPath: coverFile ?? "")
        // WAV / AIFF 容器没有标准封面位 → 明确说清楚，别抛 ffmpeg 的英文报错
        if hasCover, ext == "wav" || ext == "aiff" || ext == "aif" {
            return Outcome(ok: false,
                           reason: "WAV/AIFF 不支持嵌入封面，请改用 FLAC / M4A，或把封面单独存成图片文件")
        }
        var args: [String] = ["-hide_banner", "-loglevel", "error", "-y", "-i", path]
        if hasCover, let cover = coverFile { args += ["-i", cover] }

        args += ["-map", "0:a"]
        if hasCover {
            args += ["-map", "1:v"]
        } else {
            // 保留文件里已有的封面（有就映射，没有就跳过）
            args += ["-map", "0:v?"]
        }
        args += ["-c", "copy"]

        // 清空旧标签（用户勾了「清空」）
        if (fields["clearTags"] as? Bool) == true {
            args += ["-map_metadata", "-1"]
        }

        var wroteAny = false
        for (ui, ffKey) in fieldMap {
            guard let v = fields[ui] as? String else { continue }
            let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            args += ["-metadata", "\(ffKey)=\(trimmed)"]
            wroteAny = true
        }
        // 歌词类字段：主歌词各容器都能存；翻译/逐字只有 Vorbis comment（flac/ogg）和
        // ID3 TXXX（mp3）能存。M4A 的自定义键 ffmpeg 会**静默丢弃**，
        // 所以这里主动跳过并记录，由调用方提示「已存旁挂 .lrc」。
        let customTextOK = ["flac", "ogg", "opus", "mp3"].contains(ext)
        var dropped: [String] = []
        for (ui, ffKey) in extraFieldMap {
            guard let v = fields[ui] as? String, !v.isEmpty else { continue }
            if !customTextOK && ui != "lyrics" {
                dropped.append(ui == "lyricsTranslation" ? "翻译歌词" : "逐字歌词")
                continue
            }
            args += ["-metadata", "\(ffKey)=\(v)"]
            wroteAny = true
        }

        if hasCover {
            args += ["-metadata:s:v", "title=Album cover",
                     "-metadata:s:v", "comment=Cover (front)",
                     "-disposition:v", "attached_pic"]
            wroteAny = true
        }
        if ext == "mp3" {
            args += ["-id3v2_version", "3"]
        }

        guard wroteAny else {
            return Outcome(ok: false, reason: "没有要写入的字段")
        }

        // 输出到同目录临时文件（ffmpeg 不能原地写同一个文件）
        let dir = (path as NSString).deletingLastPathComponent
        let tmp = (dir as NSString).appendingPathComponent(".tagtmp-\(UUID().uuidString).\(ext)")
        args += [tmp]

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ff)
        proc.arguments = args
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()
        do {
            try proc.run()
        } catch {
            return Outcome(ok: false, reason: "ffmpeg 启动失败：\(error.localizedDescription)")
        }
        // stderr 必须及时读空，否则 ffmpeg 写满管道会卡死
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let errText = String(data: errData, encoding: .utf8) ?? ""

        guard proc.terminationStatus == 0, fm.fileExists(atPath: tmp) else {
            try? fm.removeItem(atPath: tmp)
            let raw = errText.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason: String
            if raw.contains("Unsupported codec") || raw.contains("could not find tag") {
                reason = "该格式（.\(ext)）不支持这种封面/标签组合"
            } else if raw.contains("No space left") {
                reason = "磁盘空间不足"
            } else if raw.isEmpty {
                reason = "ffmpeg 退出码 \(proc.terminationStatus)"
            } else {
                reason = String(raw.suffix(300))
            }
            return Outcome(ok: false, reason: reason, detail: raw)
        }

        // 原子替换原文件；失败退回「删 + 移」
        do {
            _ = try fm.replaceItemAt(URL(fileURLWithPath: path),
                                     withItemAt: URL(fileURLWithPath: tmp),
                                     backupItemName: nil, options: [])
            return Outcome(ok: true, changed: true, path: path, dropped: dropped)
        } catch {
            do {
                try fm.removeItem(atPath: path)
                try fm.moveItem(atPath: tmp, toPath: path)
                return Outcome(ok: true, changed: true, path: path, dropped: dropped)
            } catch {
                try? fm.removeItem(atPath: tmp)
                return Outcome(ok: false, reason: "写入失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - 读标签（批量编辑器预填 / 校验用）

    /// 用 ffprobe 读常见标签（失败返回空）
    static func readTags(path: String) -> [String: Any] {
        guard let ffp = FFmpegTool.shared.ffprobePath() else { return [:] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffp)
        p.arguments = ["-v", "error", "-show_entries",
                       "format=format_name,duration:format_tags:stream=codec_name,sample_rate,channels",
                       "-of", "json", path]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return [:] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var result: [String: Any] = [:]
        if let format = obj["format"] as? [String: Any] {
            result["format"] = format["format_name"] ?? ""
            if let dur = format["duration"] as? String, let d = Double(dur) { result["duration"] = d }
            // ffprobe JSON 里字段名是 "tags"（不是 "tag"）——写成 tag 会永远读不到标签
            if let tags = (format["tags"] as? [String: Any]) ?? (format["tag"] as? [String: Any]) {
                let lowered = Dictionary(uniqueKeysWithValues: tags.map { ($0.key.lowercased(), $0.value) })
                result["tags"] = lowered
            }
        }
        if let streams = obj["streams"] as? [[String: Any]], let s = streams.first {
            result["codec"] = s["codec_name"] ?? ""
            if let sr = s["sample_rate"] as? String, let v = Double(sr) { result["sampleRate"] = v }
        }
        return result
    }
}

#endif
