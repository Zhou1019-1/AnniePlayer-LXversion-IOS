// CUE 整轨分轨解析（纯 Swift，macOS / iOS 均可编译）
//
// 用途：整轨镜像（一张 CD 一个 .wav/.flac/.ape/.wv/.dff）+ 同名 .cue 时，
//       把整轨拆成「虚拟分轨」交给曲库/播放器。音频文件本身不切割，
//       播放时用 cue.src 打开文件、从 cue.start 开始 seek，到 cue.end 停止/切下一首。
//
// 集成位置（Lead 负责，本文件不碰 LibraryScanner / AudioEngine / Bridge）：
//   · LibraryScanner：扫描目录时用 `CueSheet.findCues(in:)` 找 .cue，
//     用 `CueSheet.tracks(forCuePath:)` 生成分轨，替代/补充整轨文件条目。
//   · 曲库条目：用 `CueSheet.trackDictionaries(for:)` 转成 [String: Any]，
//     形状与 LibraryStore.addTrack 一致（path/name/title/artist/album/dur/size/dir/provider），
//     额外带 `cue` 字段。
//   · 播放：`path` 只是虚拟 ID（cuedir/xxx.cue#t3），**不要**当文件路径用；
//     真正要打开的文件是 `cue.src`，起止时间是 `cue.start` / `cue.end`（秒）。
//   · 时长：CUE 里没有整轨总时长。最后一个 TRACK 的 end 需要调用方提供文件时长（秒）：
//       let tracks = try CueSheet.tracks(forCuePath: p, fileDurations: [src: 3123.4])
//     不提供时最后一轨 end = nil、duration = 0（不猜，避免显示错误时长）。
//
// 解析的关键取舍（都写在这里，避免以后又被改回去）：
//   · 边界时间用「下一轨的 INDEX 01」，即上一轨包含下一轨的 pregap（INDEX 00）；
//     pregap 单独记在 `pregapStart` / `pregap`，播放器想排除可自行用。
//   · 缺 INDEX 01 但有 INDEX 00：以 INDEX 00 作为起点并记 warning。
//   · 完全没有任何 INDEX 的 TRACK：跳过并记 warning（不能凭空编时间）。
//   · 非 AUDIO 轨（MODE1/2352、CDG 等数据轨）：跳过并记 warning，避免把数据当音频播。
//   · 编码：UTF-8 BOM → UTF-8（严格）→ GB18030（GBK 超集）→ Windows-1252 → Latin-1；
//     实际用的编码记在 `encoding`，便于排查乱码。
//   · 引用文件按 CUE 所在目录解析相对路径；Windows 反斜杠自动转 `/`。

import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

struct CueSheet {

    // MARK: - 错误

    enum CueError: LocalizedError {
        case notFound(String)
        case unreadable(String)
        case tooLarge(Int)
        case empty
        case noTracks

        var errorDescription: String? {
            switch self {
            case .notFound(let p):
                return "找不到 CUE 文件：\(p)"
            case .unreadable(let p):
                return "无法读取 CUE 文件（权限或编码问题）：\(p)"
            case .tooLarge(let n):
                return "CUE 文件过大（\(n) 字节），不像是正常的 CUE 文本"
            case .empty:
                return "CUE 文件是空的"
            case .noTracks:
                return "CUE 里没有解析到任何 TRACK（可能格式不支持或文件损坏）"
            }
        }
    }

    // MARK: - 数据结构

    struct Track {
        /// 虚拟路径（唯一 ID，形如 `/Music/album.cue#t3`）。不要当文件路径打开。
        var path: String
        /// 实际音频文件绝对路径（CUE 的 FILE，已按 CUE 目录解析）
        var src: String
        /// 起始秒（INDEX 01；缺失时退回 INDEX 00）
        var start: Double
        /// 结束秒；nil = 未知（通常是每个 FILE 的最后一轨且调用方没传 fileDurations）
        var end: Double?
        /// 时长秒；end 已知时 = end - start，否则 0
        var duration: Double
        /// INDEX 00 秒（有 pregap 时非 nil）
        var pregapStart: Double?
        /// pregap 长度秒（INDEX 01 - INDEX 00）
        var pregap: Double
        var title: String
        var artist: String
        var album: String
        var albumArtist: String
        var track: Int
        var disc: Int
        /// 轨道类型，正常为 AUDIO
        var format: String
        /// 第几个 FILE（从 1 开始）
        var fileIndex: Int
        /// 解析顺序（从 1 开始），跨 FILE 连续
        var seq: Int
        var isrc: String?
        var date: String
        var genre: String
    }

    struct Result {
        var cuePath: String
        /// 实际使用的解码方式：utf-8 / utf-8-bom / utf-16le / utf-16be / gb18030 / windows-1252 / latin-1
        var encoding: String
        var albumTitle: String
        var albumArtist: String
        var date: String
        var genre: String
        var disc: Int
        /// 所有 REM 键值（键大写；DISC/DISCNUMBER/ALBUMARTIST 已单独提取）
        var remarks: [String: String]
        var tracks: [Track]
        /// 不致命的问题（缺 INDEX、数据轨被跳过、引用的音频文件不存在等）
        var warnings: [String]
    }

    // MARK: - 对外入口

    /// 解析一个 .cue，返回专辑信息 + 分轨。
    /// - Parameter fileDurations: 可选，音频文件绝对路径 → 时长（秒），用于补最后一轨的 end。
    static func parse(cuePath: String, fileDurations: [String: Double] = [:]) throws -> Result {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cuePath) else { throw CueError.notFound(cuePath) }
        guard let attrs = try? fm.attributesOfItem(atPath: cuePath),
              let size = (attrs[.size] as? NSNumber)?.intValue else {
            throw CueError.unreadable(cuePath)
        }
        guard size > 0 else { throw CueError.empty }
        guard size <= 8 * 1024 * 1024 else { throw CueError.tooLarge(size) }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: cuePath)) else {
            throw CueError.unreadable(cuePath)
        }
        return try parse(data: data, cuePath: cuePath, fileDurations: fileDurations)
    }

    /// 只要分轨列表（大多数调用方用这个）。
    static func tracks(forCuePath cuePath: String,
                       fileDurations: [String: Double] = [:]) throws -> [Track] {
        try parse(cuePath: cuePath, fileDurations: fileDurations).tracks
    }

    /// 递归查找目录里的 .cue（大小写不敏感），按路径排序。目录不存在返回空数组，不抛错。
    static func findCues(in directory: String, recursive: Bool = true) -> [String] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else { return [] }
        var result: [String] = []
        if recursive {
            guard let en = fm.enumerator(atPath: directory) else { return [] }
            for case let rel as String in en {
                if (rel as NSString).lastPathComponent.hasPrefix(".") { continue }
                if (rel as NSString).pathExtension.lowercased() == "cue" {
                    result.append((directory as NSString).appendingPathComponent(rel))
                }
            }
        } else {
            let names = (try? fm.contentsOfDirectory(atPath: directory)) ?? []
            for name in names where !name.hasPrefix(".") {
                if (name as NSString).pathExtension.lowercased() == "cue" {
                    result.append((directory as NSString).appendingPathComponent(name))
                }
            }
        }
        return result.sorted()
    }

    /// 转成曲库/Bridge 用的字典数组。形状：
    /// `{path, name, title, artist, album, track, disc, dur, duration, size, dir, provider, cue:{src,start,end,track,disc,pregap}}`
    static func trackDictionaries(for result: Result) -> [[String: Any]] {
        let cueDir = (result.cuePath as NSString).deletingLastPathComponent
        return result.tracks.map { t in
            var d: [String: Any] = [
                "path": t.path,
                "name": t.title,
                "title": t.title,
                "artist": t.artist,
                "album": t.album,
                "track": t.track,
                "disc": t.disc,
                "dur": t.duration,
                "duration": t.duration,
                "size": 0,
                "dir": cueDir,
                "provider": "cue",
                "cue": [
                    "src": t.src,
                    "start": t.start,
                    "end": t.end as Any? ?? NSNull(),
                    "track": t.track,
                    "disc": t.disc,
                    "pregap": t.pregap,
                    "cuePath": result.cuePath,
                ] as [String: Any],
            ]
            if !t.date.isEmpty { d["date"] = t.date }
            if !t.genre.isEmpty { d["genre"] = t.genre }
            if let isrc = t.isrc, !isrc.isEmpty { d["isrc"] = isrc }
            return d
        }
    }

    // MARK: - 解析实现

    /// 只给测试/内部用：从原始数据解析。
    static func parse(data: Data, cuePath: String,
                      fileDurations: [String: Double] = [:]) throws -> Result {
        let decoded = decode(data)
        return try parse(text: decoded.text, cuePath: cuePath,
                         encoding: decoded.encoding, fileDurations: fileDurations)
    }

    static func parse(text rawText: String, cuePath: String,
                      encoding: String = "utf-8",
                      fileDurations: [String: Double] = [:]) throws -> Result {
        let text = normalizeLineEndings(rawText)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CueError.empty
        }
        let baseDir = (cuePath as NSString).deletingLastPathComponent

        var warnings: [String] = []
        var albumTitle = ""
        var albumArtist = ""
        var date = ""
        var genre = ""
        var disc = 1
        var remarks: [String: String] = [:]

        // 解析中间态
        struct RawTrack {
            var fileIndex = 0
            var filePath = ""
            var number = 0
            var format = "AUDIO"
            var title = ""
            var performer = ""
            var index00: Double?
            var index01: Double?
            var isrc = ""
            var seq = 0
        }
        var raws: [RawTrack] = []
        var currentFileIndex = 0
        var currentFilePath = ""
        var currentTrack: RawTrack? = nil
        var inTrack = false

        func flushTrack() {
            if let t = currentTrack { raws.append(t); currentTrack = nil }
        }

        let lines = text.split(whereSeparator: { $0 == "\n" }).map(String.init)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix(";") { continue }
            let (cmdRaw, argRaw) = splitCommand(line)
            let cmd = cmdRaw.uppercased()
            let arg = unquote(argRaw)

            switch cmd {
            case "REM":
                let (rk, rv) = splitCommand(arg)
                guard !rk.isEmpty else { break }
                let key = rk.uppercased()
                let value = unquote(rv)
                remarks[key] = value
                switch key {
                case "DATE", "YEAR": if date.isEmpty { date = value }
                case "GENRE": if genre.isEmpty { genre = value }
                case "ALBUMARTIST", "ALBUM ARTIST": if albumArtist.isEmpty { albumArtist = value }
                case "DISC", "DISCNUMBER", "DISC NUMBER":
                    if let d = Int(value.trimmingCharacters(in: .whitespaces)), d > 0 { disc = d }
                default: break
                }

            case "FILE":
                flushTrack()
                inTrack = false
                currentFileIndex += 1
                currentFilePath = resolve(fileName: firstQuotedOrToken(argRaw), baseDir: baseDir)
                if currentFilePath.isEmpty {
                    warnings.append("FILE 行缺少文件名（第 \(currentFileIndex) 个 FILE）")
                } else if !FileManager.default.fileExists(atPath: currentFilePath) {
                    warnings.append("CUE 引用的音频文件不存在：\(currentFilePath)")
                }

            case "TRACK":
                flushTrack()
                inTrack = true
                var t = RawTrack()
                t.fileIndex = currentFileIndex
                t.filePath = currentFilePath
                let parts = arg.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                t.number = Int(parts.first ?? "") ?? 0
                if parts.count > 1 { t.format = parts[1].uppercased() }
                currentTrack = t

            case "TITLE":
                if inTrack, currentTrack != nil {
                    currentTrack?.title = arg
                } else if albumTitle.isEmpty {
                    albumTitle = arg
                }

            case "PERFORMER":
                if inTrack, currentTrack != nil {
                    currentTrack?.performer = arg
                } else if albumArtist.isEmpty {
                    albumArtist = arg
                }

            case "INDEX":
                guard currentTrack != nil else {
                    warnings.append("INDEX 出现在任何 TRACK 之前：\(line)")
                    break
                }
                let parts = arg.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard parts.count >= 2, let num = Int(parts[0]) else {
                    warnings.append("无法解析的 INDEX 行：\(line)")
                    break
                }
                if let t = parseTimestamp(parts[1]) {
                    if num == 0 { currentTrack?.index00 = t }
                    else if num == 1 { currentTrack?.index01 = t }
                } else {
                    warnings.append("无法解析的时间码 \(parts[1])（应为 mm:ss:ff，ff 0–74）")
                }

            case "ISRC":
                if inTrack { currentTrack?.isrc = arg }

            case "CATALOG", "CDTEXTFILE", "FLAGS", "PREGAP", "POSTGAP", "SONGWRITER":
                break // 已知但暂不使用；PREGAP/POSTGAP 不参与起止计算

            default:
                // 未知指令不报错（不同抓轨工具会写各种私有字段），忽略即可
                break
            }
        }
        flushTrack()

        var tracks: [Track] = []
        var seq = 0
        for (i, t) in raws.enumerated() {
            if t.format != "AUDIO" {
                warnings.append("跳过非音频轨 TRACK \(two(t.number)) \(t.format)")
                continue
            }
            var start: Double
            if let i1 = t.index01 {
                start = i1
            } else if let i0 = t.index00 {
                start = i0
                warnings.append("TRACK \(two(t.number)) 缺 INDEX 01，退回 INDEX 00 作为起点")
            } else {
                warnings.append("TRACK \(two(t.number)) 没有任何 INDEX，已跳过（无法确定起点）")
                continue
            }

            // 结束时间：同一 FILE 里下一条音频轨的 INDEX 01；否则用调用方给的文件时长
            var end: Double? = nil
            var j = i + 1
            while j < raws.count {
                let n = raws[j]
                if n.fileIndex != t.fileIndex { break }
                if n.format != "AUDIO" { j += 1; continue }
                if let i1 = n.index01 { end = i1; break }
                if let i0 = n.index00 { end = i0; break }
                j += 1
            }
            if end == nil, let fd = fileDurations[t.filePath], fd > start {
                end = fd
            }
            if let e = end, e <= start {
                warnings.append("TRACK \(two(t.number)) 的结束时间不大于起点（\(fmtTime(start)) → \(fmtTime(e))），已忽略结束时间")
                end = nil
            }

            seq += 1
            let title = t.title.isEmpty ? "Track \(two(t.number))" : t.title
            let artist = t.performer.isEmpty ? albumArtist : t.performer
            let album = albumTitle.isEmpty ? ((cuePath as NSString).lastPathComponent as NSString).deletingPathExtension : albumTitle
            let pregap = (t.index00 != nil && t.index01 != nil) ? max(0, t.index01! - t.index00!) : 0
            let track = Track(
                path: "\(cuePath)#t\(seq)",
                src: t.filePath,
                start: start,
                end: end,
                duration: end.map { max(0, $0 - start) } ?? 0,
                pregapStart: t.index00,
                pregap: pregap,
                title: title,
                artist: artist,
                album: album,
                albumArtist: albumArtist,
                track: t.number,
                disc: disc,
                format: t.format,
                fileIndex: t.fileIndex,
                seq: seq,
                isrc: t.isrc.isEmpty ? nil : t.isrc,
                date: date,
                genre: genre
            )
            tracks.append(track)
        }

        guard !tracks.isEmpty else {
            // 有 TRACK 行但全被跳过（数据轨/无 INDEX）时，这里只抛「没有 TRACK」；
            // 具体原因在 warnings 里，调用方用完 Result 前如果拿不到，需要看 warnings。
            throw CueError.noTracks
        }

        return Result(
            cuePath: cuePath,
            encoding: encoding,
            albumTitle: albumTitle,
            albumArtist: albumArtist,
            date: date,
            genre: genre,
            disc: disc,
            remarks: remarks,
            tracks: tracks,
            warnings: warnings
        )
    }

    // MARK: - 编码

    struct Decoded {
        var text: String
        var encoding: String
    }

    static func decode(_ data: Data) -> Decoded {
        let bytes = [UInt8](data.prefix(4))
        // BOM 优先
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            let body = data.subdata(in: 3..<data.count)
            if let s = String(data: body, encoding: .utf8) { return Decoded(text: s, encoding: "utf-8-bom") }
        }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] == 0xFE {
            if let s = String(data: data, encoding: .utf16LittleEndian) { return Decoded(text: s, encoding: "utf-16le") }
        }
        if bytes.count >= 2, bytes[0] == 0xFE, bytes[1] == 0xFF {
            if let s = String(data: data, encoding: .utf16BigEndian) { return Decoded(text: s, encoding: "utf-16be") }
        }
        // 严格 UTF-8
        if let s = String(data: data, encoding: .utf8) { return Decoded(text: s, encoding: "utf-8") }
        // GB18030（GBK/GB2312 超集）
        if let gb = gb18030, let s = String(data: data, encoding: gb) {
            return Decoded(text: s, encoding: "gb18030")
        }
        // 西欧老 CUE
        if let s = String(data: data, encoding: .windowsCP1252) {
            return Decoded(text: s, encoding: "windows-1252")
        }
        let s = String(decoding: data, as: UTF8.self)
        return Decoded(text: s, encoding: "latin-1")
    }

    private static let gb18030: String.Encoding? = {
        #if canImport(CoreFoundation)
        let cf = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if cf != 0 { return String.Encoding(rawValue: cf) }
        #endif
        // 兜底：不少系统上 GB18030 的 NSStringEncoding 常量等价于 0x80000632
        return String.Encoding(rawValue: 0x8000_0632)
    }()

    // MARK: - 工具

    private static func normalizeLineEndings(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// 拆出第一个空白前的指令名，其余作为参数（保留引号，交给 unquote）
    private static func splitCommand(_ line: String) -> (String, String) {
        guard let idx = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            return (line, "")
        }
        return (String(line[..<idx]), String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces))
    }

    /// FILE 行要取引号内的文件名（可能含空格），否则取第一个 token
    private static func firstQuotedOrToken(_ s: String) -> String {
        if let open = s.firstIndex(of: "\""),
           let close = s[open...].dropFirst().firstIndex(of: "\"") {
            return String(s[s.index(after: open)..<close])
        }
        return unquote(s).components(separatedBy: " ").first ?? ""
    }

    /// 去掉成对引号；引号内支持 \" 和 \\ 的简单转义
    static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("\""), t.hasSuffix("\""), t.count >= 2 else {
            // 没有成对引号就原样返回（容忍不规范的 CUE）
            return t
        }
        var out = ""
        var escaped = false
        for ch in t.dropFirst().dropLast() {
            if escaped { out.append(ch); escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            out.append(ch)
        }
        return out
    }

    /// 解析 mm:ss:ff（ff 0–74）或 mm:ss（宽容）。返回秒。
    static func parseTimestamp(_ s: String) -> Double? {
        let parts = s.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard let m = Int(parts[0]), let sec = Int(parts[1]), m >= 0, sec >= 0, sec < 60 else { return nil }
        var total = Double(m * 60 + sec)
        if parts.count == 3 {
            guard let f = Int(parts[2]), f >= 0, f < 75 else { return nil }
            total += Double(f) / 75.0
        }
        return total
    }

    /// CUE 里的文件名 → 绝对路径（相对 CUE 所在目录；反斜杠转斜杠）
    private static func resolve(fileName: String, baseDir: String) -> String {
        var name = fileName.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "" }
        name = name.replacingOccurrences(of: "\\", with: "/")
        if name.hasPrefix("/") { return (name as NSString).standardizingPath }
        return ((baseDir as NSString).appendingPathComponent(name) as NSString).standardizingPath
    }

    private static func two(_ n: Int) -> String { String(format: "%02d", n) }

    private static func fmtTime(_ t: Double) -> String {
        let m = Int(t) / 60, s = Int(t) % 60
        return String(format: "%d:%02d", m, s)
    }
}
