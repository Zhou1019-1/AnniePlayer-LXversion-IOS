// SACD ISO 探测 / 分轨提取（macOS / iOS 可编译，不直接链接任何第三方库）
//
// == 调研结论（2026-11-16，实测本机 ffmpeg 9.0.1）==
//   · ffmpeg **不能**解 SACD ISO：本机 ffmpeg 只有 dsf 解复用器，`-demuxers` 里没有 sacd；
//     `ffmpeg -h demuxer=sacd` 返回 "Unknown format 'sacd'"。而且 ffmpeg 没有 dsf/dff 复用器
//     （`-muxers` 里没有），就算能读也写不出 DSF/DFF，只能转 PCM。
//     （FFmpeg-devel 的 SACD demuxer PR #25936 还在评审，未进发行版；Librempeg 分支已支持。）
//   · 现实可行的是 sacd_extract（sacd-ripper 工具集，支持 macOS/Linux/Windows）：
//     `sacd_extract -P -i<iso>` 打印唱片/轨道信息，`-2/-m -s -c -i<iso>` 导出 DSF 分轨。
//   · **许可证**：sacd-ripper 是 GPL-2.0（`tools/sacd_extract` 与 `libs/libsacd` 头均为
//     "version 2 of the License … or (at your option) any later version"，但 DST 解码来自
//     Philips/ISO 参考实现，存在“不能再许可”的问题）。本项目 LICENSE 是 GPL-3.0；
//     GPL-2.0-only 代码与 GPL-3 不兼容，**所以不内置、不随包分发 sacd_extract**，
//     只调用用户自己安装的二进制（或用户自己放入 App 的 Resources/bin）。
//     需要“零外部工具”时可后续做纯 Swift ISO 解析 + DST 解码（大工程，另立项）。
//   · 备选：pysacd（pip install pysacd，clean-room 实现，DST 解码基于 FFmpeg 的 LGPL 解码器），
//     但要把 Python 运行时塞进 App，体积/复杂度都不划算，暂不采用。
//
// == 本文件提供 ==
//   SACDISO.probe(isoPath:)                    → 探测 ISO：专辑/声道区/曲目/时长
//   SACDISO.extract(isoPath:toDir:track:area:) → 调 sacd_extract 导出 DSF（或 DFF）分轨
//   SACDISO.diagnostics()                      → 给设置页/诊断用的工具与能力状态
//
// 失败一律抛带中文原因的 SACDError，不静默成功：
//   · 不是 SACD ISO（找不到 SACDMTOC 主目录）
//   · 找不到 sacd_extract（并说明 ffmpeg 为什么也帮不上）
//   · sacd_extract 退出码非 0（带 stderr 摘要）
//   · 导出“成功”但没生成任何文件（不谎报）
//
// 未验证项：手头没有真实 SACD ISO，探测/导出的**成功路径**是用模拟 sacd_extract 输出
// 跑通的（-P 输出格式取自 sacd-ripper 源码 scarletbook_print.c）；真机 ISO 需要 Lead/用户实测。

import Foundation

struct SACDISO {

    // MARK: - 数据模型

    enum AreaKind: String {
        case stereo
        case multichannel

        var displayName: String {
            switch self {
            case .stereo: return "双声道"
            case .multichannel: return "多声道"
            }
        }
    }

    enum OutputFormat: String {
        case dsf
        case dff
    }

    struct Track {
        /// 1 基曲号（sacd_extract 的 Track list 是从 0 开始的，这里统一 +1）
        var number: Int
        var title: String
        var performer: String
        /// 起始秒（Track_Start_Time_Code，mm:ss:ff，75 帧/秒）
        var start: Double
        var duration: Double
    }

    struct Area {
        var kind: AreaKind
        /// sacd_extract 的原始 Speaker config 文本（2 Channel / 5 Channel / 6 Channel / Unknown）
        var speakerConfig: String
        var trackCount: Int
        var totalPlayTime: Double
        var tracks: [Track]
    }

    struct ProbeResult {
        var isoPath: String
        var sizeBytes: Int
        /// 实际调用的工具绝对路径
        var toolPath: String
        var toolName: String
        var albumTitle: String
        var albumArtist: String
        var discTitle: String
        var discArtist: String
        var genre: String
        var catalog: String
        var creationDate: String
        var areas: [Area]
        var warnings: [String]

        var trackCount: Int { areas.reduce(0) { $0 + $1.tracks.count } }
        var isDST: Bool? { nil } // sacd_extract -P 不直接给出 DST/PCM，留空不猜

        /// 给 Bridge / UI 的字典
        func dictionary() -> [String: Any] {
            var d: [String: Any] = [
                "isoPath": isoPath,
                "size": sizeBytes,
                "tool": toolPath,
                "toolName": toolName,
                "albumTitle": albumTitle,
                "albumArtist": albumArtist,
                "discTitle": discTitle,
                "discArtist": discArtist,
                "genre": genre,
                "catalog": catalog,
                "creationDate": creationDate,
                "areas": areas.map { a -> [String: Any] in
                    [
                        "kind": a.kind.rawValue,
                        "name": a.kind.displayName,
                        "speakerConfig": a.speakerConfig,
                        "trackCount": a.trackCount,
                        "totalPlayTime": a.totalPlayTime,
                        "tracks": a.tracks.map { t -> [String: Any] in
                            [
                                "track": t.number,
                                "title": t.title,
                                "artist": t.performer,
                                "start": t.start,
                                "duration": t.duration,
                                "area": a.kind.rawValue,
                            ]
                        },
                    ]
                },
                "warnings": warnings,
            ]
            if let dst = isDST { d["isDST"] = dst }
            return d
        }
    }

    enum SACDError: LocalizedError {
        case notFound(String)
        case notRegularFile(String)
        case notISO(String)
        case toolMissing(String)
        case toolFailed(tool: String, code: Int32, output: String)
        case noTracks(String)
        case cannotCreateDir(String)
        case outputEmpty(String)
        case trackOutOfRange(requested: Int, available: Int)
        case ambiguousTracks(requested: Int, files: Int, trackCount: Int)

        var errorDescription: String? {
            switch self {
            case .notFound(let p):
                return "找不到 ISO 文件：\(p)"
            case .notRegularFile(let p):
                return "不是普通文件（可能是目录或符号链接失效）：\(p)"
            case .notISO(let p):
                return "不是有效的 SACD ISO：\(p) 里找不到 SACDMTOC 主目录。"
                    + "文件可能损坏、被截断，或者其实是普通数据 ISO / 改了后缀的 DSF。"
            case .toolMissing(let detail):
                return detail
            case .toolFailed(let tool, let code, let output):
                let tail = output.trimmingCharacters(in: .whitespacesAndNewlines)
                let brief = tail.count > 800 ? "…" + String(tail.suffix(800)) : tail
                return "\(tool) 执行失败（退出码 \(code)）"
                    + (brief.isEmpty ? "，没有输出信息" : "：\(brief)")
            case .noTracks(let detail):
                return "SACD ISO 里没有解析到可导出的曲目：\(detail)"
            case .cannotCreateDir(let p):
                return "无法创建输出目录：\(p)（检查路径是否存在同名文件或没有写入权限）"
            case .outputEmpty(let detail):
                return "sacd_extract 报告成功，但没有生成任何分轨文件：\(detail)"
            case .trackOutOfRange(let requested, let available):
                return "曲目号 \(requested) 超出范围：这个声道区只有 \(available) 轨"
            case .ambiguousTracks(let requested, let files, let trackCount):
                return "无法可靠对应第 \(requested) 轨：导出得到 \(files) 个文件，但唱片信息显示 \(trackCount) 轨。"
                    + "为避免给错文件，已中止（请把 track 传 nil 导出整张，再自行确认）"
            }
        }
    }

    // MARK: - 工具定位

    /// 测试用：强制工具路径 / 强制“找不到工具”。正式代码不会设置。
    static var toolOverrideForTesting: String?
    static var forceNoToolForTesting = false

    /// 显式指定：`ANNIE_SACD_EXTRACT` / `SACD_EXTRACT`
    static func toolPath() -> String? {
        if forceNoToolForTesting { return nil }
        if let t = toolOverrideForTesting { return t }
        let env = ProcessInfo.processInfo.environment
        for key in ["ANNIE_SACD_EXTRACT", "SACD_EXTRACT"] {
            if let p = env[key], !p.isEmpty {
                return FileManager.default.isExecutableFile(atPath: p) ? p : nil
            }
        }
        var candidates: [String] = [
            "/opt/homebrew/bin/sacd_extract",
            "/usr/local/bin/sacd_extract",
            "/usr/bin/sacd_extract",
            "\(NSHomeDirectory())/bin/sacd_extract",
        ]
        if let pathEnv = env["PATH"] {
            for dir in pathEnv.split(separator: ":") where !dir.isEmpty {
                candidates.append("\(dir)/sacd_extract")
            }
        }
        // App 内置（**默认不发**，GPL-2.0 与 GPL-3 不兼容；仅给用户自行放入留口子）
        let bundlePath = Bundle.main.bundlePath
        if bundlePath.hasSuffix(".app") {
            candidates.append("\(bundlePath)/Contents/Resources/bin/sacd_extract")
            candidates.append("\(bundlePath)/Contents/MacOS/sacd_extract")
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("bin/sacd_extract").path)
        }
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }

    /// ffmpeg 路径（只用于诊断“为什么 ffmpeg 帮不上忙”）
    static func ffmpegPath() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["ANNIE_FFMPEG_DIR"], !dir.isEmpty {
            let p = (dir as NSString).appendingPathComponent("ffmpeg")
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        var candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
        if let pathEnv = env["PATH"] {
            for d in pathEnv.split(separator: ":") where !d.isEmpty { candidates.append("\(d)/ffmpeg") }
        }
        if let res = Bundle.main.resourceURL {
            candidates.append(res.appendingPathComponent("bin/ffmpeg").path)
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 本机 ffmpeg 是否带 SACD 解复用器（缓存，避免每次 probe 都跑 -demuxers）
    private static var cachedFfmpegSACD: Bool?

    static func ffmpegSupportsSACD() -> Bool {
        if let c = cachedFfmpegSACD { return c }
        guard let ff = ffmpegPath() else { cachedFfmpegSACD = false; return false }
        let r = run(ff, ["-hide_banner", "-demuxers"], cwd: nil, timeout: 10)
        let supported = r.out.split(separator: "\n").contains { line in
            line.split(whereSeparator: { $0 == " " || $0 == "\t" }).contains("sacd")
        }
        cachedFfmpegSACD = supported
        return supported
    }

    /// 设置页/诊断用：当前能不能解 ISO、为什么不能
    static func diagnostics() -> [String: Any] {
        let tool = toolPath()
        let ff = ffmpegPath()
        let ffOK = ffmpegSupportsSACD()
        var reason = ""
        if tool != nil {
            reason = "已找到 sacd_extract，可探测/导出 SACD ISO 分轨"
        } else if ffOK {
            reason = "只找到带 SACD 解复用器的 ffmpeg，但没有 DSF/DFF 复用器；导出分轨仍需 sacd_extract"
        } else {
            reason = "没有 sacd_extract；本机 ffmpeg 也不支持 SACD ISO（没有 sacd 解复用器），无法读取 .iso"
        }
        return [
            "canExtractISO": tool != nil,
            "sacdExtract": tool as Any? ?? NSNull(),
            "ffmpeg": ff as Any? ?? NSNull(),
            "ffmpegSupportsSACD": ffOK,
            "reason": reason,
        ]
    }

    // MARK: - 探测

    /// 探测 SACD ISO。失败抛 SACDError（中文原因）。
    static func probe(isoPath: String) throws -> ProbeResult {
        let size = try validateISO(isoPath)
        guard let tool = toolPath() else {
            throw SACDError.toolMissing(missingToolMessage())
        }
        let r = run(tool, ["-P", "-i\(isoPath)"], cwd: nil, timeout: 60)
        guard r.code == 0, !r.timedOut else {
            throw SACDError.toolFailed(tool: "sacd_extract -P", code: r.timedOut ? -1 : r.code,
                                       output: r.timedOut ? "超时（60 秒没有返回）" : (r.err.isEmpty ? r.out : r.err))
        }
        let parsed = parsePrintOutput(r.out)
        guard !parsed.areas.isEmpty, parsed.areas.contains(where: { !$0.tracks.isEmpty }) else {
            throw SACDError.noTracks(r.out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                     ? "sacd_extract 没有输出任何内容" : "输出里没有 Area/Track 信息")
        }
        var warnings = parsed.warnings
        if size % 2048 != 0 {
            warnings.append("ISO 大小 \(size) 不是 2048 的整数倍，可能被截断或不是标准 SACD ISO")
        }
        return ProbeResult(
            isoPath: isoPath,
            sizeBytes: size,
            toolPath: tool,
            toolName: "sacd_extract",
            albumTitle: parsed.albumTitle,
            albumArtist: parsed.albumArtist,
            discTitle: parsed.discTitle,
            discArtist: parsed.discArtist,
            genre: parsed.genre,
            catalog: parsed.catalog,
            creationDate: parsed.creationDate,
            areas: parsed.areas,
            warnings: warnings
        )
    }

    // MARK: - 导出

    /// 导出分轨到 toDir。
    /// - Parameters:
    ///   - track: nil = 导出该声道区整张；非 nil = 只返回第 N 轨（1 基）。
    ///            为避免给错文件，返回前会核对「导出文件数 == 唱片信息里的轨数」。
    ///   - area: 双声道 / 多声道（SACD 通常两个区各一份）
    ///   - format: dsf（默认，兼容本机 DsdDecoder）或 dff
    /// - Returns: 生成文件的绝对路径（按文件名排序）
    static func extract(isoPath: String,
                        toDir: String,
                        track: Int? = nil,
                        area: AreaKind = .stereo,
                        format: OutputFormat = .dsf) throws -> [String] {
        _ = try validateISO(isoPath)
        guard let tool = toolPath() else {
            throw SACDError.toolMissing(missingToolMessage())
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: toDir, isDirectory: &isDir) {
            if !isDir.boolValue { throw SACDError.cannotCreateDir(toDir) }
        } else {
            do {
                try fm.createDirectory(atPath: toDir, withIntermediateDirectories: true)
            } catch {
                throw SACDError.cannotCreateDir(toDir)
            }
        }

        // 先探一次，拿到该声道区的真实轨数，用于 track 参数校验
        let info = try probe(isoPath: isoPath)
        guard let areaInfo = info.areas.first(where: { $0.kind == area }) else {
            let have = info.areas.map { $0.kind.displayName }.joined(separator: "、")
            throw SACDError.noTracks("这张 ISO 没有\(area.displayName)区（现有：\(have.isEmpty ? "无" : have)）")
        }
        if let t = track {
            guard t >= 1, t <= areaInfo.trackCount else {
                throw SACDError.trackOutOfRange(requested: t, available: areaInfo.trackCount)
            }
        }

        let before = Set((try? fm.contentsOfDirectory(atPath: toDir)) ?? [])

        let args: [String] = [area == .stereo ? "-2" : "-m", format == .dsf ? "-s" : "-p", "-c", "-i\(isoPath)"]
        // 老版本 sacd_extract 没有单独指定输出目录的参数，靠 cwd + [outfile] 约定；
        // 这里统一用 cwd=toDir（实测命令见报告），不给 outfile，避免版本差异。
        let r = run(tool, args, cwd: toDir, timeout: 3 * 3600)
        guard r.code == 0, !r.timedOut else {
            throw SACDError.toolFailed(tool: "sacd_extract 导出", code: r.timedOut ? -1 : r.code,
                                       output: r.timedOut ? "超时（3 小时没有完成）" : (r.err.isEmpty ? r.out : r.err))
        }

        let after = (try? fm.contentsOfDirectory(atPath: toDir)) ?? []
        let exts: Set<String> = format == .dsf ? ["dsf"] : ["dff", "dsdiff"]
        let created = after
            .filter { !before.contains($0) && exts.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted()
            .map { (toDir as NSString).appendingPathComponent($0) }
        guard !created.isEmpty else {
            let tail = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SACDError.outputEmpty(tail.isEmpty ? "输出目录里没有新的 .\(format.rawValue) 文件" : String(tail.suffix(500)))
        }

        guard let t = track else { return created }

        // 单轨选择：只有「文件数 == 轨数」能靠顺序可靠对应；否则明确报错，不猜。
        guard created.count == areaInfo.trackCount else {
            throw SACDError.ambiguousTracks(requested: t, files: created.count, trackCount: areaInfo.trackCount)
        }
        return [created[t - 1]]
    }

    // MARK: - ISO 校验

    /// 检查存在性 + 在文件头 4MB 内找 SACDMTOC（主 TOC 在 510 扇区，2048 字节/扇区）。
    /// 返回文件字节数。只做启发式校验，真正的结构校验交给 sacd_extract。
    private static func validateISO(_ isoPath: String) throws -> Int {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: isoPath, isDirectory: &isDir) else {
            throw SACDError.notFound(isoPath)
        }
        guard !isDir.boolValue else { throw SACDError.notRegularFile(isoPath) }
        guard let attrs = try? fm.attributesOfItem(atPath: isoPath),
              let size = (attrs[.size] as? NSNumber)?.intValue, size > 0 else {
            throw SACDError.notISO(isoPath)
        }
        // 至少要能容纳 510 扇区；否则连主 TOC 都不可能有
        guard size > 510 * 2048 else { throw SACDError.notISO(isoPath) }

        guard let fh = FileHandle(forReadingAtPath: isoPath) else {
            throw SACDError.notRegularFile(isoPath)
        }
        defer { try? fh.close() }
        let magic = Data("SACDMTOC".utf8)
        var found = false
        var offset = 0
        let chunk = 256 * 1024
        while offset < min(size, 4 * 1024 * 1024) {
            let data = try? fh.read(upToCount: chunk)
            guard let d = data, !d.isEmpty else { break }
            if d.range(of: magic) != nil { found = true; break }
            offset += d.count
        }
        guard found else { throw SACDError.notISO(isoPath) }
        return size
    }

    // MARK: - -P 输出解析

    struct ParsedInfo {
        var albumTitle = ""
        var albumArtist = ""
        var discTitle = ""
        var discArtist = ""
        var genre = ""
        var catalog = ""
        var creationDate = ""
        var areas: [Area] = []
        var warnings: [String] = []
    }

    /// 解析 `sacd_extract -P` 的输出。
    /// 格式参考 sacd-ripper/libs/libsacd/scarletbook_print.c：
    ///   Disc Information: / Album Information: / Area Information [n]:
    ///   Track list [n]: 随后每组
    ///     Title[i]: … / Performer[i]: … / Track_Start_Time_Code: mm:ss:ff / Duration: mm:ss:ff
    /// 不同 fork 会少打某些行（比如没有 Title），所以解析必须容忍缺行。
    static func parsePrintOutput(_ text: String) -> ParsedInfo {
        var info = ParsedInfo()
        enum Section { case none, disc, album, area(Int) }
        var section: Section = .none
        var pendingIndex: Int? = nil
        var nextIndex = 0

        func ensureArea(_ idx: Int) -> Int {
            while info.areas.count <= idx {
                info.areas.append(Area(kind: info.areas.count == 0 ? .stereo : .multichannel,
                                       speakerConfig: "", trackCount: 0,
                                       totalPlayTime: 0, tracks: []))
            }
            return idx
        }

        func ensureTrack(_ areaIdx: Int, _ trackIdx: Int) {
            var area = info.areas[areaIdx]
            while area.tracks.count <= trackIdx {
                area.tracks.append(Track(number: area.tracks.count + 1, title: "",
                                         performer: "", start: 0, duration: 0))
            }
            info.areas[areaIdx] = area
        }

        func setTrack(_ areaIdx: Int, _ trackIdx: Int, _ mutate: (inout Track) -> Void) {
            ensureTrack(areaIdx, trackIdx)
            var area = info.areas[areaIdx]
            mutate(&area.tracks[trackIdx])
            info.areas[areaIdx] = area
        }

        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line == "Disc Information:" { section = .disc; continue }
            if line == "Album Information:" { section = .album; continue }
            if line.hasPrefix("Area Information [") {
                if let n = bracketIndex(line, after: "Area Information ") {
                    let i = ensureArea(n)
                    section = .area(i)
                    pendingIndex = nil
                    nextIndex = 0
                }
                continue
            }

            switch section {
            case .disc:
                if line.hasPrefix("Title: ") { if info.discTitle.isEmpty { info.discTitle = value(line, "Title: ") } }
                else if line.hasPrefix("Artist: ") { if info.discArtist.isEmpty { info.discArtist = value(line, "Artist: ") } }
                else if line.hasPrefix("Disc Genre: ") { if info.genre.isEmpty { info.genre = value(line, "Disc Genre: ") } }
                else if line.hasPrefix("Disc Catalog Number: ") { if info.catalog.isEmpty { info.catalog = value(line, "Disc Catalog Number: ") } }
                else if line.hasPrefix("Creation date: ") { if info.creationDate.isEmpty { info.creationDate = value(line, "Creation date: ") } }

            case .album:
                if line.hasPrefix("Title: ") { if info.albumTitle.isEmpty { info.albumTitle = value(line, "Title: ") } }
                else if line.hasPrefix("Artist: ") { if info.albumArtist.isEmpty { info.albumArtist = value(line, "Artist: ") } }
                else if line.hasPrefix("Album Genre: ") { if info.genre.isEmpty { info.genre = value(line, "Album Genre: ") } }
                else if line.hasPrefix("Album Catalog Number: ") { if info.catalog.isEmpty { info.catalog = value(line, "Album Catalog Number: ") } }

            case .area(let a):
                if line.hasPrefix("Track Count: ") {
                    if let n = Int(value(line, "Track Count: ")) {
                        var area = info.areas[a]
                        area.trackCount = n
                        info.areas[a] = area
                    }
                } else if line.hasPrefix("Total play time: ") {
                    if let sec = parseTimecode(value(line, "Total play time: ")) {
                        var area = info.areas[a]
                        area.totalPlayTime = sec
                        info.areas[a] = area
                    }
                } else if line.hasPrefix("Speaker config: ") {
                    let cfg = value(line, "Speaker config: ")
                    var area = info.areas[a]
                    area.speakerConfig = cfg
                    if cfg.hasPrefix("2") { area.kind = .stereo }
                    else if cfg.hasPrefix("5") || cfg.hasPrefix("6") || cfg.lowercased().hasPrefix("multi") {
                        area.kind = .multichannel
                    }
                    info.areas[a] = area
                } else if line.hasPrefix("Title[") || line.hasPrefix("Title Phonetic[") {
                    if line.hasPrefix("Title["), let i = bracketIndex(line, after: "Title") {
                        pendingIndex = i
                        setTrack(a, i) { $0.title = valueAfterColon(line) }
                    }
                } else if line.hasPrefix("Performer[") {
                    if let i = bracketIndex(line, after: "Performer") {
                        pendingIndex = i
                        setTrack(a, i) { $0.performer = valueAfterColon(line) }
                    }
                } else if line.hasPrefix("Track_Start_Time_Code:") {
                    let sec = parseTimecode(valueAfterColon(line)) ?? 0
                    // 无标题曲目：Start 行是这一组的第一个字段，按顺序分配曲号；
                    // 分配后必须记住这个下标，紧接着的 Duration 才能写到同一轨。
                    let idx = pendingIndex ?? nextIndex
                    setTrack(a, idx) { $0.start = sec }
                    pendingIndex = idx
                    nextIndex = max(nextIndex, idx + 1)
                } else if line.hasPrefix("Duration:") {
                    let sec = parseTimecode(valueAfterColon(line)) ?? 0
                    let idx = pendingIndex ?? nextIndex
                    setTrack(a, idx) { $0.duration = sec }
                    pendingIndex = nil
                    nextIndex = max(nextIndex, idx + 1)
                }

            case .none:
                break
            }
        }

        // 收尾：没标题的曲目给占位名；Track Count 与列表不一致时记 warning（不改正、不猜）
        for i in info.areas.indices {
            var area = info.areas[i]
            for j in area.tracks.indices where area.tracks[j].title.isEmpty {
                area.tracks[j].title = "Track \(String(format: "%02d", area.tracks[j].number))"
            }
            if area.speakerConfig.isEmpty || area.speakerConfig == "Unknown" {
                if area.speakerConfig.isEmpty {
                    area.speakerConfig = area.kind == .stereo ? "2 Channel" : "Unknown"
                }
                info.warnings.append("第 \(i + 1) 个声道区 Speaker config 为 \(area.speakerConfig)，按\(area.kind.displayName)处理")
            }
            if area.trackCount > 0, area.trackCount != area.tracks.count {
                info.warnings.append("第 \(i + 1) 个声道区 Track Count=\(area.trackCount)，实际解析到 \(area.tracks.count) 条曲目")
            }
            if area.trackCount == 0 { area.trackCount = area.tracks.count }
            // 轨道去重/排序：解析顺序即曲序
            for j in area.tracks.indices { area.tracks[j].number = j + 1 }
            info.areas[i] = area
        }
        return info
    }

    // MARK: - 子进程

    private struct RunResult {
        var code: Int32
        var out: String
        var err: String
        var timedOut: Bool
    }

    private static func run(_ exe: String, _ args: [String], cwd: String?, timeout: TimeInterval?) -> RunResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        var timedOut = false
        do {
            try p.run()
        } catch {
            group.wait()
            return RunResult(code: -1, out: "", err: "无法启动 \(exe)：\(error.localizedDescription)", timedOut: false)
        }
        if let timeout {
            let proc = p
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if proc.isRunning {
                    timedOut = true
                    proc.terminate()
                }
            }
        }
        p.waitUntilExit()
        group.wait()
        let out = String(data: outData, encoding: .utf8) ?? String(decoding: outData, as: UTF8.self)
        let err = String(data: errData, encoding: .utf8) ?? String(decoding: errData, as: UTF8.self)
        return RunResult(code: p.terminationStatus, out: out, err: err, timedOut: timedOut)
    }

    // MARK: - 文本工具

    private static func value(_ line: String, _ prefix: String) -> String {
        String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    private static func valueAfterColon(_ line: String) -> String {
        guard let idx = line.firstIndex(of: ":") else { return "" }
        return String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
    }

    /// 从 "Area Information [1]" / "Title[3]" 里取方括号数字
    private static func bracketIndex(_ line: String, after prefix: String) -> Int? {
        guard let pr = line.range(of: prefix),
              let open = line.range(of: "[", range: pr.upperBound..<line.endIndex),
              let close = line.range(of: "]", range: open.upperBound..<line.endIndex) else { return nil }
        return Int(line[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespaces))
    }

    /// mm:ss:ff（75 帧/秒）或 mm:ss → 秒
    static func parseTimecode(_ s: String) -> Double? {
        let cleaned = s.replacingOccurrences(of: "[mins:secs:frames]", with: "")
            .trimmingCharacters(in: .whitespaces)
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard let m = Int(parts[0]), let sec = Int(parts[1]), m >= 0, sec >= 0, sec < 60 else { return nil }
        var total = Double(m * 60 + sec)
        if parts.count == 3 {
            guard let f = Int(parts[2]), f >= 0, f < 75 else { return nil }
            total += Double(f) / 75.0
        }
        return total
    }

    /// 找不到工具时的长中文原因：把 ffmpeg 的状态一起说清楚，避免用户反复试
    private static func missingToolMessage() -> String {
        let ff = ffmpegPath() ?? "未找到"
        let ffOK = ffmpegSupportsSACD()
        return "未找到 sacd_extract，无法读取 SACD ISO。"
            + "本机 ffmpeg：\(ff)，是否支持 SACD ISO：\(ffOK ? "是" : "否（没有 sacd 解复用器，也没有 dsf/dff 复用器）")。"
            + "请安装 sacd_extract（sacd-ripper 工具集，GPL-2.0，本 App 因许可证不内置），"
            + "或先用其他工具把 ISO 转成 DSF/DFF 再播放。"
    }
}
