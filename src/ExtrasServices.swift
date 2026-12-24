// 高级功能服务（统计 / 歌单导入导出 / 假无损检测 / 响度 / 备份 / 杂项）
//
// ⚠️ 为什么需要（2026-10-23）：
//   设置页和专业工具里有一批功能调用 Bridge 方法，但 dispatch 里没实现
//   （扫描发现 80+ 个）→ 点了没反应。这里按模块补齐：
//     · PlayStats       播放统计（次数/时长/最近播放）
//     · PlaylistIO      歌单导入导出（m3u / fpl / 纯路径列表）
//     · HealthScan      假无损检测（按文件大小/时长推算码率）
//     · LoudnessService 响度分析（简化实现）
//     · BackupService   备份/恢复（library.json + settings）
//     · MiscExtras      快捷键 / BPM 缓存 / 音源管理 / 诊断 / ISO / 图片转换

import Foundation
import AVFoundation

// MARK: - 播放统计

final class PlayStats {
    static let shared = PlayStats()
    private let key = "annie.stats"
    private let lock = NSLock()
    private let df: DateFormatter = {
        let d = DateFormatter(); d.dateFormat = "yyyy-MM-dd"; return d
    }()

    private var data: [String: Any] {
        (UserDefaults.standard.dictionary(forKey: key)) ?? [:]
    }

    private func save(_ d: [String: Any]) {
        UserDefaults.standard.set(d, forKey: key)
    }

    /// 记录一次播放（引擎开始/切歌时调用）
    func recordPlay(path: String, title: String, artist: String) {
        guard !path.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var d = data
        var plays = (d["plays"] as? [String: Any]) ?? [:]
        var item = (plays[path] as? [String: Any]) ?? [:]
        item["title"] = title
        item["artist"] = artist
        item["count"] = ((item["count"] as? Int) ?? 0) + 1
        item["lastAt"] = Int(Date().timeIntervalSince1970)
        plays[path] = item
        d["plays"] = plays
        // 按天统计
        var daily = (d["daily"] as? [String: Any]) ?? [:]
        let day = df.string(from: Date())
        var dayItem = (daily[day] as? [String: Any]) ?? [:]
        dayItem["count"] = ((dayItem["count"] as? Int) ?? 0) + 1
        daily[day] = dayItem
        d["daily"] = daily
        save(d)
    }

    /// 累计播放时长（秒）
    func addListenTime(_ seconds: Double) {
        guard seconds > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        var d = data
        var total = (d["totalSeconds"] as? Double) ?? 0
        total += seconds
        d["totalSeconds"] = total
        var daily = (d["daily"] as? [String: Any]) ?? [:]
        let day = df.string(from: Date())
        var dayItem = (daily[day] as? [String: Any]) ?? [:]
        dayItem["seconds"] = ((dayItem["seconds"] as? Double) ?? 0) + seconds
        daily[day] = dayItem
        d["daily"] = daily
        save(d)
    }

    func get() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let d = data
        let plays = (d["plays"] as? [String: Any]) ?? [:]
        // 最近播放（按 lastAt 排序前 50）
        var list: [[String: Any]] = []
        for (p, v) in plays {
            guard var item = v as? [String: Any] else { continue }
            item["path"] = p
            list.append(item)
        }
        list.sort { (($0["lastAt"] as? Int) ?? 0) > (($1["lastAt"] as? Int) ?? 0) }
        return [
            "ok": true,
            "recent": Array(list.prefix(50)),
            "totalPlays": plays.values.compactMap { ($0 as? [String: Any])?["count"] as? Int }.reduce(0, +),
            "totalSeconds": (d["totalSeconds"] as? Double) ?? 0,
            "daily": (d["daily"] as? [String: Any]) ?? [:],
        ]
    }

    func count() -> [String: Any] {
        let d = data
        let plays = (d["plays"] as? [String: Any]) ?? [:]
        let total = plays.values.compactMap { ($0 as? [String: Any])?["count"] as? Int }.reduce(0, +)
        return ["ok": true, "count": total, "tracks": plays.count]
    }

    func time() -> [String: Any] {
        let d = data
        return ["ok": true, "seconds": (d["totalSeconds"] as? Double) ?? 0]
    }

    // MARK: - 听歌统计后端（2026-11-16）
    //
    // 说明：mac/iOS 的听歌统计**权威数据在网页 localStorage**（listenStats.js 记录
    // 完整率/跳过率/曲风/年度/热力图）。后端不重复存一份，只做两件事：
    //   ① 提供聚合查询（report），数据源优先网页 listenStats，网页没有时退回后端 plays/daily；
    //   ② 备份导入/导出时读写后端这份旧统计（rawData/replaceData/mergeData）。
    // 字段名与 web/js/local/listenStats.js 的 report() 完全一致，前端不用猜。

    func rawData() -> [String: Any] { data }

    func replaceData(_ d: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        save(d)
    }

    func mergeData(_ d: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        var cur = data
        // 次数/时长相加；同路径才合并
        var plays = (cur["plays"] as? [String: Any]) ?? [:]
        for (p, v) in (d["plays"] as? [String: Any]) ?? [:] {
            guard let inc = v as? [String: Any] else { continue }
            if var old = plays[p] as? [String: Any] {
                old["count"] = ((old["count"] as? Int) ?? 0) + ((inc["count"] as? Int) ?? 0)
                old["lastAt"] = max((old["lastAt"] as? Int) ?? 0, (inc["lastAt"] as? Int) ?? 0)
                plays[p] = old
            } else {
                plays[p] = inc
            }
        }
        cur["plays"] = plays
        var daily = (cur["daily"] as? [String: Any]) ?? [:]
        for (day, v) in (d["daily"] as? [String: Any]) ?? [:] {
            guard let inc = v as? [String: Any] else { continue }
            if var old = daily[day] as? [String: Any] {
                old["count"] = ((old["count"] as? Int) ?? 0) + ((inc["count"] as? Int) ?? 0)
                old["seconds"] = ((old["seconds"] as? Double) ?? 0) + ((inc["seconds"] as? Double) ?? 0)
                daily[day] = old
            } else {
                daily[day] = inc
            }
        }
        cur["daily"] = daily
        cur["totalSeconds"] = ((cur["totalSeconds"] as? Double) ?? 0)
            + ((d["totalSeconds"] as? Double) ?? 0)
        save(cur)
    }

    /// 后端旧统计的聚合报告（没有网页 listenStats 时使用；曲风/年度维度会缺）
    func report() -> [String: Any] {
        lock.lock(); let d = data; lock.unlock()
        return Self.buildReport(plays: (d["plays"] as? [String: Any]) ?? [:],
                               daily: (d["daily"] as? [String: Any]) ?? [:],
                               totalSeconds: (d["totalSeconds"] as? Double) ?? 0,
                               listenStats: nil)
    }

    /// 完整报告：优先读网页 listenStats（权威），读不到退回后端统计
    func statsReport() async -> [String: Any] {
        #if os(macOS) || os(iOS)
        let js = "try{localStorage.getItem('annieplayer.listenstats.v1')||''}catch(e){''}"
        var raw: String = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            DispatchQueue.main.async {
                guard let web = Bridge.shared.webView else { cont.resume(returning: ""); return }
                web.evaluateJavaScript(js) { r, _ in
                    cont.resume(returning: (r as? String) ?? "")
                }
            }
        }
        if raw.isEmpty {
            // 页面还没准备好的极短窗口：再试一次
            try? await Task.sleep(nanoseconds: 200_000_000)
            raw = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
                DispatchQueue.main.async {
                    guard let web = Bridge.shared.webView else { cont.resume(returning: ""); return }
                    web.evaluateJavaScript(js) { r, _ in
                        cont.resume(returning: (r as? String) ?? "")
                    }
                }
            }
        }
        if !raw.isEmpty, let ld = raw.data(using: .utf8),
           let ls = try? JSONSerialization.jsonObject(with: ld) as? [String: Any] {
            var r = Self.buildReport(plays: [:], daily: [:], totalSeconds: 0, listenStats: ls)
            r["source"] = "web-listenstats"
            return r
        }
        #endif
        var r = report()
        r["source"] = "native-plays"
        return r
    }

    /// 把网页 listenStats 形状 / 后端 plays+daily 统一成一个 report 字典
    static func buildReport(plays: [String: Any], daily: [String: Any],
                            totalSeconds: Double,
                            listenStats: [String: Any]?) -> [String: Any] {
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        var days: [String: Double] = [:]
        var hours: [Double] = Array(repeating: 0, count: 24)
        var years: [String: [String: Any]] = [:]
        var genres: [String: [String: Any]] = [:]
        var totalPlays = 0
        var totalSec = totalSeconds
        var skip = 0, complete = 0, partial = 0
        var songRows: [[String: Any]] = []

        if let ls = listenStats {
            totalSec = (ls["totalSec"] as? Double) ?? 0
            totalPlays = (ls["totalPlays"] as? Int) ?? 0
            skip = (ls["totalSkip"] as? Int) ?? 0
            complete = (ls["totalComplete"] as? Int) ?? 0
            partial = (ls["totalPartial"] as? Int) ?? 0
            for (k, v) in (ls["days"] as? [String: Any]) ?? [:] {
                days[k] = (v as? Double) ?? Double((v as? Int) ?? 0)
            }
            if let hs = ls["hours"] as? [Any] {
                for (i, v) in hs.enumerated() where i < 24 {
                    hours[i] = (v as? Double) ?? Double((v as? Int) ?? 0)
                }
            }
            for (name, v) in (ls["genres"] as? [String: Any]) ?? [:] {
                guard let m = v as? [String: Any] else { continue }
                genres[name] = ["name": name,
                                "plays": (m["plays"] as? Int) ?? 0,
                                "sec": (m["sec"] as? Double) ?? 0]
            }
            for (year, v) in (ls["years"] as? [String: Any]) ?? [:] {
                guard let m = v as? [String: Any] else { continue }
                years[year] = ["year": year,
                               "plays": (m["plays"] as? Int) ?? 0,
                               "sec": (m["sec"] as? Double) ?? 0]
            }
            for (key, v) in (ls["songs"] as? [String: Any]) ?? [:] {
                guard let m = v as? [String: Any] else { continue }
                var row = m
                row["path"] = key
                songRows.append(row)
            }
        } else {
            for (p, v) in plays {
                guard let m = v as? [String: Any] else { continue }
                var row = m
                row["path"] = p
                songRows.append(row)
                totalPlays += (m["count"] as? Int) ?? 0
                let last = (m["lastAt"] as? Int) ?? 0
                if last > 0 {
                    let day = df.string(from: Date(timeIntervalSince1970: TimeInterval(last)))
                    if years[String(day.prefix(4))] == nil {
                        years[String(day.prefix(4))] = ["year": String(day.prefix(4)), "plays": 0, "sec": 0]
                    }
                }
            }
            for (day, v) in daily {
                guard let m = v as? [String: Any] else { continue }
                days[day] = (m["seconds"] as? Double) ?? 0
                let year = String(day.prefix(4))
                var y = years[year] ?? ["year": year, "plays": 0, "sec": 0]
                y["plays"] = ((y["plays"] as? Int) ?? 0) + ((m["count"] as? Int) ?? 0)
                y["sec"] = ((y["sec"] as? Double) ?? 0) + ((m["seconds"] as? Double) ?? 0)
                years[year] = y
            }
        }

        // 最爱时段：根据 hours（网页有）或播放时间的分布（后端无则 -1）
        var favHour = -1
        if let hi = hours.enumerated().max(by: { $0.element < $1.element }), hi.element > 0 {
            favHour = hi.offset
        }

        // Top 歌曲 / 艺人 / 专辑
        songRows.sort { (($0["plays"] as? Int) ?? 0) > (($1["plays"] as? Int) ?? 0) }
        let topSongs: [[String: Any]] = songRows.prefix(50).map {
            ["title": ($0["title"] as? String) ?? "未知曲目",
             "artist": ($0["artist"] as? String) ?? "",
             "album": ($0["album"] as? String) ?? "",
             "plays": ($0["plays"] as? Int) ?? ($0["count"] as? Int) ?? 0,
             "sec": ($0["sec"] as? Double) ?? 0,
             "path": ($0["path"] as? String) ?? ""]
        }
        var artistPlays: [String: Int] = [:]
        var albumPlays: [String: Int] = [:]
        for r in songRows {
            let a = (r["artist"] as? String) ?? ""
            let al = (r["album"] as? String) ?? ""
            let n = (r["plays"] as? Int) ?? (r["count"] as? Int) ?? 0
            if !a.isEmpty { artistPlays[a, default: 0] += n }
            if !al.isEmpty { albumPlays[al, default: 0] += n }
        }
        let topArtists = artistPlays.sorted { $0.value > $1.value }.prefix(20)
            .map { ["name": $0.key, "plays": $0.value] }
        let topAlbums = albumPlays.sorted { $0.value > $1.value }.prefix(20)
            .map { ["name": $0.key, "plays": $0.value] }

        let genreArr = genres.values.sorted { (($0["sec"] as? Double) ?? 0) > (($1["sec"] as? Double) ?? 0) }
        let yearArr = years.values.sorted { (($0["year"] as? String) ?? "") < (($1["year"] as? String) ?? "") }
        let judged = skip + complete + partial
        return [
            "ok": true,
            "totalSec": totalSec,
            "totalPlays": totalPlays,
            "favHour": favHour,
            "days": days,
            "hours": hours,
            "genres": genreArr,
            "years": yearArr,
            "totalSkip": skip,
            "totalComplete": complete,
            "totalPartial": partial,
            "completeRate": judged > 0 ? Double(complete) / Double(judged) : 0,
            "skipRate": judged > 0 ? Double(skip) / Double(judged) : 0,
            "topSongs": topSongs,
            "topArtists": topArtists,
            "topAlbums": topAlbums,
        ]
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        save([:])
    }
}

// MARK: - 歌单导入导出

final class PlaylistIO {
    static let shared = PlaylistIO()

    /// 从文件导入（自动识别 m3u / fpl / txt 路径列表）
    /// 返回 {ok, name, paths:[...], kind}
    func importFile(_ path: String) -> [String: Any] {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            return ["ok": false, "reason": "文件不存在"]
        }
        let ext = (path as NSString).pathExtension.lowercased()
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var paths: [String] = []

        if ext == "fpl" {
            // foobar2000 播放列表（二进制）：粗略提取其中的文件路径字符串
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                let text = String(decoding: data, as: UTF8.self)
                for token in text.split(whereSeparator: { $0 == "\0" || $0 == "\n" }) {
                    let s = String(token)
                    let lower = s.lowercased()
                    if lower.hasSuffix(".mp3") || lower.hasSuffix(".flac") || lower.hasSuffix(".m4a")
                        || lower.hasSuffix(".wav") || lower.hasSuffix(".aac") || lower.hasSuffix(".ogg") {
                        paths.append(s)
                    }
                }
            }
        } else {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                // GBK 兜底
                let gb = CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
                guard let t = try? String(contentsOfFile: path, encoding: String.Encoding(rawValue: gb)) else {
                    return ["ok": false, "reason": "读取失败"]
                }
                paths = parseListText(t, baseDir: (path as NSString).deletingLastPathComponent)
                return ["ok": true, "name": name, "paths": dedup(paths), "kind": ext]
            }
            paths = parseListText(text, baseDir: (path as NSString).deletingLastPathComponent)
        }
        return ["ok": true, "name": name, "paths": dedup(paths), "kind": ext]
    }

    private func parseListText(_ text: String, baseDir: String) -> [String] {
        var out: [String] = []
        for raw in text.split(separator: "\n") {
            var line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#") { continue }          // m3u 注释/EXTINF
            if line.hasPrefix("File") {                  // fpl 文本格式
                line = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            }
            if line.hasPrefix("file://") { line = String(line.dropFirst(7)) }
            if line.hasPrefix("/") {
                out.append(line)
            } else if !baseDir.isEmpty {
                out.append((baseDir as NSString).appendingPathComponent(line))
            }
        }
        return out
    }

    private func dedup(_ a: [String]) -> [String] {
        var seen = Set<String>(); var out: [String] = []
        for p in a where !seen.contains(p) { seen.insert(p); out.append(p) }
        return out
    }

    /// 导出歌单为 m3u（返回写入的文件路径）
    func exportM3U(name: String, paths: [String]) -> [String: Any] {
        #if os(macOS)
        let dir = NSSearchPathForDirectoriesInDomains(.musicDirectory, .userDomainMask, true).first
            ?? NSTemporaryDirectory()
        #else
        // iOS 没有 ~/Music（.musicDirectory 写了会失败）→ 落到 App Documents
        let dir = Platform.documentsDir().path
        #endif
        let safe = name.replacingOccurrences(of: "/", with: "_")
        let file = (dir as NSString).appendingPathComponent("\(safe).m3u8")
        var text = "#EXTM3U\n"
        for p in paths {
            let base = (p as NSString).lastPathComponent
            let noExt = (base as NSString).deletingPathExtension
            text += "#EXTINF:-1,\(noExt)\n\(p)\n"
        }
        do {
            try text.write(toFile: file, atomically: true, encoding: .utf8)
            return ["ok": true, "path": file, "count": paths.count]
        } catch {
            return ["ok": false, "reason": error.localizedDescription]
        }
    }
}

// MARK: - 媒体库体检（H1–H12）+ 重复清理
//
// 2026-11-16 重写（以前只有「按码率猜假无损」，healthFix 只从报告里删一行、撤销是空桩）。
// 现在：
//   · 体检按前端契约（settings.js hcRenderReport）输出 cats/totals/report；
//   · 深度体检（deep）逐首探测缺封面 / 不可解码（ffprobe 优先，缺失时 AVFoundation 兜底）；
//   · 修复逐项确认（歌单死引用 / 收藏死引用 / 孤儿缓存 / 已删除文件夹），修复前存 undo 快照；
//   · healthUndo 真正恢复；导出报告 / 导出清单都落盘。
// 安全：体检本身只读；修复只动「引用/缓存键/文件夹索引」，零字节和坏文件走
//       Bridge 的 libDeleteFiles（系统回收站）。

final class HealthScan {
    static let shared = HealthScan()

    private let lock = NSLock()
    private var cancelling = false
    private var lastReport: [String: Any] = [:]
    private let undoKey = "annie.health.undo"
    private let statsKey = "annie.stats"
    private let loudKey = "annie.loudness"
    private let bpmKey = "annie.bpm"
    private let coverCacheSub = "AnnieMac/covers"
    private let itemLimit = 500

    // MARK: 体检入口（兼容旧签名）

    /// 旧接口：Bridge 目前传 paths 数组
    func scan(paths: [String]) async -> [String: Any] {
        await scan(paths: paths, deep: false)
    }

    func scan(paths: [String], deep: Bool) async -> [String: Any] {
        lock.lock(); cancelling = false; lock.unlock()
        let started = Date()

        let snapTracks = (LibraryStore.shared.librarySnapshot()["tracks"] as? [[String: Any]]) ?? []
        let targets: [String] = paths.isEmpty
            ? snapTracks.compactMap { $0["path"] as? String }
            : paths
        let indexSet = Set(snapTracks.compactMap { $0["path"] as? String })

        var h1: [[String: Any]] = []        // 曲目文件不存在
        var h6: [[String: Any]] = []        // 零字节
        var h7: [[String: Any]] = []        // 缺基础标签
        var h10: [[String: Any]] = []       // 缺封面（deep）
        var h11: [[String: Any]] = []       // 不可解码（deep）
        var filesStated = 0
        var deadSet = Set<String>()

        pushEvent(["type": "start", "total": max(targets.count, 1)])
        for (i, p) in targets.enumerated() {
            lock.lock(); let cancel = cancelling; lock.unlock()
            if cancel {
                pushEvent(["type": "end", "canceled": true])
                return ["ok": true, "canceled": true]
            }
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue
            if !exists {
                deadSet.insert(p)
                if h1.count < itemLimit {
                    h1.append(Self.item(p, detail: "文件不存在"))
                }
                continue
            }
            filesStated += 1
            let size = Self.fileSize(p)
            if size == 0 {
                if h6.count < itemLimit { h6.append(Self.item(p)) }
                continue
            }
            // 标签（AudioMetaService 有缓存；标题艺人同时为空才算缺）
            let meta = AudioMetaService.shared.meta(path: p)
            let title = (meta["title"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            let artist = (meta["artist"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            let failed = (meta["fail"] as? Bool) ?? false
            if !failed, title.isEmpty, artist.isEmpty {
                if h7.count < itemLimit { h7.append(Self.item(p)) }
            }
            if deep {
                if !failed, (meta["cover"] as? String) == nil, !Self.hasSidecarCover(p) {
                    if h10.count < itemLimit { h10.append(Self.item(p)) }
                }
                if Self.looksUndecodable(p) {
                    if h11.count < itemLimit { h11.append(Self.item(p)) }
                }
            }
            if (i + 1) % 20 == 0 {
                pushEvent(["type": "progress", "phase": deep ? "deep" : "files",
                           "done": i + 1, "total": max(targets.count, 1)])
                await Task.yield()
            }
        }
        pushEvent(["type": "progress", "phase": "files",
                   "done": targets.count, "total": max(targets.count, 1)])

        // ---- H2 歌单死引用 / H3 收藏死引用 ----
        let pls = LibraryStore.shared.playlistsFull()
        var h2: [[String: Any]] = []
        var h2Count = 0
        for pl in pls {
            let plId = (pl["id"] as? String) ?? ""
            let plName = (pl["name"] as? String) ?? "未命名歌单"
            for path in (pl["paths"] as? [String]) ?? [] {
                guard FileManager.default.fileExists(atPath: path) == false else { continue }
                h2Count += 1
                if h2.count < itemLimit {
                    let it = Self.item(path)
                    h2.append(["plId": plId, "plName": plName,
                               "path": path, "name": it["name"] ?? "",
                               "dir": it["dir"] ?? ""])
                }
            }
        }
        let favs = LibraryStore.shared.favorites()
        var h3: [[String: Any]] = []
        var h3Count = 0
        for path in favs where !FileManager.default.fileExists(atPath: path) {
            h3Count += 1
            if h3.count < itemLimit { h3.append(Self.item(path)) }
        }

        // ---- H4 孤儿缓存（统计 / 标签 / 流媒体）----
        var h4: [[String: Any]] = []
        var statsCount = 0, metaCount = 0
        let stats = UserDefaults.standard.dictionary(forKey: statsKey) ?? [:]
        if let plays = stats["plays"] as? [String: Any] {
            for key in plays.keys where !Self.isKnown(key, index: indexSet) {
                statsCount += 1
                if h4.count < itemLimit {
                    h4.append(["kind": "stats", "key": key,
                               "name": (key as NSString).lastPathComponent,
                               "dir": (key as NSString).deletingLastPathComponent])
                }
            }
        }
        for key in Self.allCacheKeys() where !Self.isKnown(key, index: indexSet) {
            metaCount += 1
            if h4.count < itemLimit {
                h4.append(["kind": "meta", "key": key,
                           "name": (key as NSString).lastPathComponent,
                           "dir": (key as NSString).deletingLastPathComponent])
            }
        }

        // ---- H5 不可达媒体库文件夹 ----
        var h5: [[String: Any]] = []
        var missingFolders = 0
        for f in LibraryScanner.shared.folders where !FileManager.default.fileExists(atPath: f) {
            let kind = Self.folderOfflineKind(f)
            if kind == "missing" { missingFolders += 1 }
            h5.append(["kind": kind, "path": f])
        }

        // ---- H8 重复（按大小 + 指纹）----
        let dupReport = await duplicatesReport()
        let dupGroups = (dupReport["groups"] as? [[[String: Any]]])?.count ?? 0
        let dupRemovable = (dupReport["removable"] as? Int) ?? 0

        // ---- H9 分析覆盖 ----
        let loudCount = (UserDefaults.standard.dictionary(forKey: loudKey) ?? [:]).count
        let bpmCount = (UserDefaults.standard.dictionary(forKey: bpmKey) ?? [:]).count
        let trackCount = snapTracks.count

        // ---- H12 封面缓存 ----
        let cache = Self.coverCacheUsage()

        let cats: [String: Any] = [
            "h1DeadTracks": ["count": h1.count + max(0, deadSet.count - h1.count), "items": h1,
                             "truncated": deadSet.count > itemLimit],
            "h2PlaylistRefs": ["count": h2Count, "items": h2, "truncated": h2Count > itemLimit],
            "h3Favorites": ["count": h3Count, "items": h3, "truncated": h3Count > itemLimit],
            "h4Orphans": ["count": statsCount + metaCount, "items": h4,
                          "statsCount": statsCount, "metaCount": metaCount, "streamCount": 0,
                          "truncated": (statsCount + metaCount) > itemLimit],
            "h5Folders": ["count": h5.count, "items": h5, "missingCount": missingFolders],
            "h6ZeroByte": ["count": h6.count, "items": h6, "truncated": h6.count >= itemLimit],
            "h7MissingTags": ["count": h7.count, "items": h7, "truncated": h7.count >= itemLimit],
            "h8Duplicates": ["groups": dupGroups, "removable": dupRemovable],
            "h9Analysis": ["loudnessMissing": max(0, trackCount - loudCount),
                           "bpmMissing": max(0, trackCount - bpmCount)],
            "h10NoCover": ["count": h10.count, "items": h10, "truncated": h10.count >= itemLimit],
            "h11Undecodable": ["count": h11.count, "items": h11, "truncated": h11.count >= itemLimit],
            "h12CoverCache": ["count": cache.count, "bytes": cache.bytes],
        ]
        let report: [String: Any] = [
            "cats": cats,
            "totals": ["tracks": trackCount, "playlists": pls.count,
                        "favorites": favs.count, "filesStated": filesStated],
            "durationMs": Int(Date().timeIntervalSince(started) * 1000),
            "deep": deep,
        ]
        lock.lock(); lastReport = report; lock.unlock()
        pushEvent(["type": "end", "report": report])
        fputs("[HEALTH] 体检完成：曲目 \(trackCount) 首，失效 \(h1.count)，零字节 \(h6.count)，"
              + "歌单死链 \(h2Count)，收藏死链 \(h3Count)，孤儿缓存 \(statsCount + metaCount)，"
              + "耗时 \(report["durationMs"] ?? 0)ms，deep=\(deep)\n", stderr)
        return ["ok": true, "report": report]
    }

    func cancel() -> [String: Any] {
        lock.lock(); cancelling = true; lock.unlock()
        return ["ok": true]
    }

    // MARK: - 修复（逐项确认）+ 撤销

    /// 旧接口：把条目从上一个报告里移除（保留兼容，不做真实修复）
    func fix(_ paths: [String]) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        var report = lastReport
        guard var cats = report["cats"] as? [String: Any] else {
            return ["ok": true, "fixed": 0]
        }
        var fixed = 0
        for key in ["h1DeadTracks", "h6ZeroByte", "h7MissingTags"] where paths.isEmpty == false {
            guard var c = cats[key] as? [String: Any], var items = c["items"] as? [[String: Any]] else { continue }
            let before = items.count
            items.removeAll { paths.contains(($0["path"] as? String) ?? "") }
            fixed += before - items.count
            c["items"] = items
            c["count"] = max(0, ((c["count"] as? Int) ?? before) - (before - items.count))
            cats[key] = c
        }
        report["cats"] = cats
        lastReport = report
        return ["ok": true, "fixed": fixed, "reason": "旧版 healthFix：只从报告移除；请用 action 形式调用真正修复"]
    }

    /// 新接口：前端 healthFix({action, playlistItems / favoriteItems / items})
    func fix(_ d: [String: Any]) -> [String: Any] {
        let action = (d["action"] as? String) ?? ""
        switch action {
        case "pruneRefs":
            return pruneRefs(d)
        case "pruneOrphans":
            return pruneOrphans(d)
        case "removeFolders":
            return removeFolders(d)
        default:
            return ["ok": false, "reason": "未知修复动作：\(action.isEmpty ? "(空)" : action)"]
        }
    }

    private func pruneRefs(_ d: [String: Any]) -> [String: Any] {
        let plItems = (d["playlistItems"] as? [[String: Any]]) ?? []
        let favItems = (d["favoriteItems"] as? [[String: Any]]) ?? []
        guard !plItems.isEmpty || !favItems.isEmpty else {
            return ["ok": false, "reason": "没有勾选要清理的死引用"]
        }
        var removedPL = 0, removedFav = 0, skipped = 0
        var undonePL: [String: [String]] = [:]     // plId → [path]
        var undoneFav: [String] = []

        // 歌单：按 plId 分组，删除前确认引用确实还在（复检时可能已被别处修掉）
        let current = LibraryStore.shared.playlistsFull()
        var byPL: [String: [String]] = [:]
        for it in plItems {
            guard let plId = it["plId"] as? String, let p = it["path"] as? String else { continue }
            byPL[plId, default: []].append(p)
        }
        for (plId, paths) in byPL {
            guard let cur = current.first(where: { ($0["id"] as? String) == plId }) else {
                skipped += paths.count
                continue
            }
            let curPaths = Set((cur["paths"] as? [String]) ?? [])
            let really = paths.filter { curPaths.contains($0) }
            skipped += paths.count - really.count
            guard !really.isEmpty else { continue }
            undonePL[plId, default: []].append(contentsOf: really)
            _ = LibraryStore.shared.playlistRemove(plId: plId, paths: really)
            removedPL += really.count
        }

        // 收藏
        let favSet = Set(LibraryStore.shared.favorites())
        for it in favItems {
            guard let p = it["path"] as? String else { continue }
            guard favSet.contains(p) else { skipped += 1; continue }
            _ = LibraryStore.shared.toggleFavorite(p)
            undoneFav.append(p)
            removedFav += 1
        }

        let saved = saveUndo(actions: ["pruneRefs"],
                             payload: ["playlists": undonePL, "favorites": undoneFav])
        fputs("[HEALTH] 清理死引用：歌单 \(removedPL) 条，收藏 \(removedFav) 条，跳过 \(skipped) 条\n", stderr)
        let removedInfo: [String: Any] = ["playlist": removedPL, "favorite": removedFav]
        let skippedList: [Int] = skipped > 0 ? [skipped] : []
        let out: [String: Any] = ["ok": true, "removed": removedInfo,
                                  "skipped": skippedList, "undoAvailable": saved]
        return out
    }

    private func pruneOrphans(_ d: [String: Any]) -> [String: Any] {
        let items = (d["items"] as? [[String: Any]]) ?? []
        guard !items.isEmpty else { return ["ok": false, "reason": "没有勾选要清理的孤儿缓存"] }
        var rmStats = 0, rmMeta = 0, skipped = 0
        var savedStats: [String: Any] = [:]
        var savedLoud: [String: Any] = [:]
        var savedBpm: [String: Any] = [:]

        var stats = UserDefaults.standard.dictionary(forKey: statsKey) ?? [:]
        var plays = (stats["plays"] as? [String: Any]) ?? [:]
        var loud = UserDefaults.standard.dictionary(forKey: loudKey) ?? [:]
        var bpm = UserDefaults.standard.dictionary(forKey: bpmKey) ?? [:]

        for it in items {
            guard let kind = it["kind"] as? String, let key = it["key"] as? String else {
                skipped += 1; continue
            }
            switch kind {
            case "stats":
                if let v = plays[key] {
                    savedStats[key] = v
                    plays.removeValue(forKey: key)
                    rmStats += 1
                } else { skipped += 1 }
            case "meta":
                var hit = false
                if let v = loud[key] { savedLoud[key] = v; loud.removeValue(forKey: key); hit = true }
                if let v = bpm[key] { savedBpm[key] = v; bpm.removeValue(forKey: key); hit = true }
                if hit { rmMeta += 1 } else { skipped += 1 }
            default:
                skipped += 1   // 流媒体统计当前没有后端存储
            }
        }
        stats["plays"] = plays
        UserDefaults.standard.set(stats, forKey: statsKey)
        UserDefaults.standard.set(loud, forKey: loudKey)
        UserDefaults.standard.set(bpm, forKey: bpmKey)

        let saved = saveUndo(actions: ["pruneOrphans"],
                             payload: ["stats": savedStats, "loud": savedLoud, "bpm": savedBpm])
        fputs("[HEALTH] 清理孤儿缓存：统计 \(rmStats)，标签 \(rmMeta)，跳过 \(skipped)\n", stderr)
        return ["ok": true, "removed": ["stats": rmStats, "meta": rmMeta],
                "skipped": skipped > 0 ? Array(repeating: skipped, count: 1) : [],
                "undoAvailable": saved]
    }

    private func removeFolders(_ d: [String: Any]) -> [String: Any] {
        let items = (d["items"] as? [[String: Any]]) ?? []
        let targets = items.compactMap { $0["path"] as? String }.filter { !$0.isEmpty }
        guard !targets.isEmpty else { return ["ok": false, "reason": "没有勾选要移除的文件夹"] }
        var oldFolders = LibraryScanner.shared.folders
        let snapshotTracks = (LibraryStore.shared.librarySnapshot()["tracks"] as? [[String: Any]]) ?? []
        var savedTracks: [[String: Any]] = []
        var removedFolders = 0, removedTracks = 0
        for dir in targets {
            guard oldFolders.contains(dir) else { continue }
            oldFolders.removeAll { $0 == dir }
            let prefix = dir.hasSuffix("/") ? dir : dir + "/"
            for t in snapshotTracks {
                guard let p = t["path"] as? String, p.hasPrefix(prefix) else { continue }
                savedTracks.append(t)
                LibraryStore.shared.removeTrack(path: p)
                removedTracks += 1
            }
            removedFolders += 1
        }
        LibraryScanner.shared.folders = oldFolders
        LibraryScanner.shared.startWatching()

        let saved = saveUndo(actions: ["removeFolders"],
                             payload: ["folders": oldFolders, "tracks": savedTracks])
        fputs("[HEALTH] 移除媒体库文件夹 \(removedFolders) 个、曲目索引 \(removedTracks) 首（文件未删）\n", stderr)
        let removedInfo: [String: Any] = ["folder": removedFolders, "tracks": removedTracks]
        var out: [String: Any] = ["ok": true, "removed": removedInfo,
                                  "skipped": [], "undoAvailable": saved]
        return out
    }

    // MARK: - 撤销

    private func saveUndo(actions: [String], payload: [String: Any]) -> Bool {
        let snap: [String: Any] = [
            "time": Int(Date().timeIntervalSince1970),
            "actions": actions,
            "payload": payload,
        ]
        guard JSONSerialization.isValidJSONObject(snap),
              let data = try? JSONSerialization.data(withJSONObject: snap) else { return false }
        // 快照过大（几万条）不存，避免把 UserDefaults 撑爆；前端会提示导出清单
        if data.count > 2_000_000 { return false }
        UserDefaults.standard.set(data, forKey: undoKey)
        return true
    }

    func undoInfo() -> [String: Any] {
        guard let data = UserDefaults.standard.data(forKey: undoKey),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["ok": true, "count": 0, "actions": []]
        }
        return ["ok": true, "count": 1,
                "time": obj["time"] ?? 0,
                "actions": obj["actions"] ?? []]
    }

    func undo() -> [String: Any] {
        guard let data = UserDefaults.standard.data(forKey: undoKey),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else {
            return ["ok": false, "reason": "没有可撤销的清理快照"]
        }
        var restored = 0

        // 歌单引用（JSON 反序列化后嵌套数组是 [Any]，不能直接 as? [String:[String]]）
        if let plsObj = payload["playlists"] as? [String: Any] {
            let existing = Set(LibraryStore.shared.playlistsFull().compactMap { $0["id"] as? String })
            for (plId, v) in plsObj where existing.contains(plId) {
                let paths = (v as? [Any])?.compactMap { $0 as? String } ?? (v as? [String]) ?? []
                guard !paths.isEmpty else { continue }
                _ = LibraryStore.shared.playlistAdd(plId: plId, paths: paths, dedupe: true)
                restored += paths.count
            }
        }
        // 收藏
        if let favObj = payload["favorites"] {
            let favs = (favObj as? [Any])?.compactMap { $0 as? String } ?? (favObj as? [String]) ?? []
            let cur = Set(LibraryStore.shared.favorites())
            for p in favs where !cur.contains(p) {
                _ = LibraryStore.shared.toggleFavorite(p)
                restored += 1
            }
        }
        // 孤儿缓存键
        if let s = payload["stats"] as? [String: Any], !s.isEmpty {
            var stats = UserDefaults.standard.dictionary(forKey: statsKey) ?? [:]
            var plays = (stats["plays"] as? [String: Any]) ?? [:]
            for (k, v) in s { plays[k] = v; restored += 1 }
            stats["plays"] = plays
            UserDefaults.standard.set(stats, forKey: statsKey)
        }
        if let l = payload["loud"] as? [String: Any], !l.isEmpty {
            var loud = UserDefaults.standard.dictionary(forKey: loudKey) ?? [:]
            for (k, v) in l { loud[k] = v; restored += 1 }
            UserDefaults.standard.set(loud, forKey: loudKey)
        }
        if let b = payload["bpm"] as? [String: Any], !b.isEmpty {
            var bpm = UserDefaults.standard.dictionary(forKey: bpmKey) ?? [:]
            for (k, v) in b { bpm[k] = v; restored += 1 }
            UserDefaults.standard.set(bpm, forKey: bpmKey)
        }
        // 文件夹 + 曲目索引
        if let foldersObj = payload["folders"] {
            let folders = (foldersObj as? [Any])?.compactMap { $0 as? String } ?? (foldersObj as? [String]) ?? []
            LibraryScanner.shared.folders = folders
            LibraryScanner.shared.startWatching()
        }
        if let tracks = payload["tracks"] as? [[String: Any]], !tracks.isEmpty {
            let added = LibraryStore.shared.addTracks(tracks)
            restored += added
        }
        UserDefaults.standard.removeObject(forKey: undoKey)
        fputs("[HEALTH] 撤销完成，恢复 \(restored) 项\n", stderr)
        return ["ok": true, "restored": restored]
    }

    // MARK: - 导出

    func exportReport() -> [String: Any] {
        lock.lock(); let report = lastReport; lock.unlock()
        guard !report.isEmpty else { return ["ok": false, "reason": "还没有体检报告"] }
        let path = NSTemporaryDirectory() + "annie-health-\(Int(Date().timeIntervalSince1970)).json"
        if let d = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted]),
           (try? d.write(to: URL(fileURLWithPath: path))) != nil {
            #if os(iOS)
            Platform.shareFile(path: path)
            #endif
            return ["ok": true, "path": path,
                    "count": ((report["cats"] as? [String: Any])?.count ?? 0)]
        }
        return ["ok": false, "reason": "报告写入失败"]
    }

    func saveJSON(name: String, body: Any?) -> [String: Any] {
        let safe = name.isEmpty ? "annie-health-manifest.json" : name
        let data: Data
        if let body, JSONSerialization.isValidJSONObject(body),
           let d = try? JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted]) {
            data = d
        } else {
            return ["ok": false, "reason": "清单内容不是合法 JSON"]
        }
        let tmp = NSTemporaryDirectory() + safe
        if (try? data.write(to: URL(fileURLWithPath: tmp))) != nil {
            #if os(iOS)
            Platform.shareFile(path: tmp)
            #endif
            return ["ok": true, "path": tmp]
        }
        return ["ok": false, "reason": "写入失败"]
    }

    func clearCoverCache() -> [String: Any] {
        let usage = Self.coverCacheUsage()
        let dir = Self.coverCacheDir()
        try? FileManager.default.removeItem(at: dir)
        fputs("[HEALTH] 清空封面缓存：\(usage.count) 个文件 / \(usage.bytes) 字节\n", stderr)
        return ["ok": true, "count": usage.count, "bytes": usage.bytes]
    }

    // MARK: - 重复清理

    /// 按「大小 + 时长 + 内容指纹」分组。每组按大小降序（默认保留第一个）。
    /// 返回 [[track...]]，字段与前端 renderDupGroups 对齐：path/name/title/artist/size/dir。
    func duplicates() async -> [[[String: Any]]] {
        let report = await duplicatesReport()
        return (report["groups"] as? [[[String: Any]]]) ?? []
    }

    func duplicatesReport() async -> [String: Any] {
        let tracks = (LibraryStore.shared.librarySnapshot()["tracks"] as? [[String: Any]]) ?? []
        struct Row { let path: String; let name: String; let title: String
                     let artist: String; let size: Int64; let dur: Double; let dir: String }
        var bySize: [Int64: [Row]] = [:]
        for t in tracks {
            guard let p = t["path"] as? String, (t["missing"] as? Bool) != true else { continue }
            let size = (t["size"] as? Int64) ?? Self.fileSize(p)
            guard size >= 64 * 1024 else { continue }
            let name = (t["name"] as? String) ?? (p as NSString).lastPathComponent
            var dur = (t["dur"] as? Double) ?? 0
            if dur <= 0 { dur = (AudioMetaService.shared.meta(path: p)["duration"] as? Double) ?? 0 }
            let row = Row(path: p, name: name,
                          title: (t["title"] as? String) ?? "",
                          artist: (t["artist"] as? String) ?? "",
                          size: size, dur: dur,
                          dir: (p as NSString).deletingLastPathComponent)
            bySize[size, default: []].append(row)
            if bySize.count % 200 == 0 { await Task.yield() }
        }

        var groups: [[[String: Any]]] = []
        var removable = 0
        for (_, rows) in bySize where rows.count >= 2 {
            var byFP: [String: [Row]] = [:]
            for r in rows {
                let fp = Self.fingerprint(r.path)
                let key = fp.isEmpty ? "fp-fail-\(r.path)" : fp
                byFP[key, default: []].append(r)
            }
            for (fp, same) in byFP where same.count >= 2 && !fp.hasPrefix("fp-fail-") {
                // 同一内容指纹还要求时长接近（±2s），避免同前缀的假命中
                var buckets: [[Row]] = []
                for r in same.sorted(by: { $0.size > $1.size }) {
                    if let bi = buckets.firstIndex(where: { abs(($0.first?.dur ?? 0) - r.dur) <= 2 || r.dur <= 0 || ($0.first?.dur ?? 0) <= 0 }) {
                        buckets[bi].append(r)
                    } else {
                        buckets.append([r])
                    }
                }
                for b in buckets where b.count >= 2 {
                    let arr: [[String: Any]] = b.map { r in
                        ["path": r.path, "name": r.name, "title": r.title,
                         "artist": r.artist, "size": r.size, "dur": r.dur, "dir": r.dir]
                    }
                    groups.append(arr)
                    removable += b.count - 1
                }
            }
        }
        groups.sort { ($0.reduce(Int64(0)) { $0 + (($1["size"] as? Int64) ?? 0) })
                    > ($1.reduce(Int64(0)) { $0 + (($1["size"] as? Int64) ?? 0) }) }
        fputs("[DUP] 重复扫描：\(groups.count) 组，理论可清理 \(removable) 个\n", stderr)
        return ["ok": true, "groups": groups, "groupCount": groups.count, "removable": removable]
    }

    /// 采样内容指纹（首/中/尾各 256KB，FNV-1a 64 位）。
    /// 采样而不是全文件哈希：大库全读太慢；同长度的两个文件几乎不可能三段都撞。
    static func fingerprint(_ path: String) -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? fh.close() }
        let size = fileSize(path)
        guard size > 0 else { return "" }
        func mix(_ data: Data, _ h: inout UInt64) {
            for b in data { h ^= UInt64(b); h = h &* 0x100_0000_01b3 }
        }
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        let chunk: Int64 = 256 * 1024
        var offsets: [Int64] = [0]
        if size > chunk * 3 {
            let mid = max(0, (size / 2) - chunk / 2)
            offsets = [0, mid, max(0, size - chunk)]
        }
        for off in offsets {
            let want = Int(min(chunk, max(1, size - off)))
            do {
                try fh.seek(toOffset: UInt64(off))
                if let d = try fh.read(upToCount: want) { mix(d, &h) }
            } catch { return "" }
        }
        return String(format: "%016llx", h)
    }

    // MARK: - 工具

    private static func item(_ path: String, detail: String? = nil) -> [String: Any] {
        var d: [String: Any] = [
            "path": path,
            "name": (path as NSString).lastPathComponent,
            "dir": (path as NSString).deletingLastPathComponent,
        ]
        if let detail { d["detail"] = detail }
        return d
    }

    private static func fileSize(_ path: String) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0
    }

    private static func isKnown(_ key: String, index: Set<String>) -> Bool {
        if index.contains(key) { return true }
        if FileManager.default.fileExists(atPath: key) { return true }
        // cue 虚拟分轨的统计键是整轨源文件（#cue 后缀被前端剥离）
        if let r = key.range(of: "#cue"), index.contains(String(key[..<r.lowerBound])) { return true }
        return false
    }

    private static func allCacheKeys() -> [String] {
        let loud = UserDefaults.standard.dictionary(forKey: "annie.loudness") ?? [:]
        let bpm = UserDefaults.standard.dictionary(forKey: "annie.bpm") ?? [:]
        return Array(Set(loud.keys).union(bpm.keys))
    }

    private static func folderOfflineKind(_ path: String) -> String {
        let fm = FileManager.default
        if path.hasPrefix("/Volumes/") {
            let comps = path.split(separator: "/")
            if comps.count >= 2, !fm.fileExists(atPath: "/Volumes/\(comps[1])") { return "offline" }
        }
        let parent = (path as NSString).deletingLastPathComponent
        if fm.fileExists(atPath: parent) { return "missing" }   // 父目录在、它不在 → 已删除
        return "offline"
    }

    private static func hasSidecarCover(_ path: String) -> Bool {
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        let names = ["cover", "folder", "front", "album", "AlbumArt"]
        let exts = ["jpg", "jpeg", "png", "webp", "JPG", "PNG"]
        for n in names {
            for e in exts {
                if fm.fileExists(atPath: "\(dir)/\(n).\(e)") { return true }
            }
        }
        return false
    }

    private static func looksUndecodable(_ path: String) -> Bool {
        #if os(macOS)
        if let ffprobe = FFmpegTool.shared.ffprobePath(), !ffprobe.isEmpty {
            let info = FFmpegTool.shared.probe(path)
            if info.isEmpty { return true }
            let dur = (info["duration"] as? Double) ?? 0
            return dur <= 0 && (info["codec"] == nil)
        }
        #endif
        // 没装 ffmpeg：用系统解码器粗判（不能判断 APE/WV 等，报告里已注明）
        let dur = CMTimeGetSeconds(AVURLAsset(url: URL(fileURLWithPath: path)).duration)
        return !(dur.isFinite && dur > 0)
    }

    private static func coverCacheDir() -> URL {
        Platform.cachesDir().appendingPathComponent("AnnieMac/covers")
    }

    private static func coverCacheUsage() -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        let dir = Self.coverCacheDir()
        guard let en = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                     options: [], errorHandler: { _, _ in true }) else { return (0, 0) }
        var count = 0
        var bytes: Int64 = 0
        for case let f as URL in en {
            guard let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  v.isRegularFile == true else { continue }
            count += 1
            bytes += Int64(v.fileSize ?? 0)
        }
        return (count, bytes)
    }

    private func pushEvent(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let js = String(data: d, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            let call = "try{window.mine.__emit_onHealthEvent(\(js));}catch(e){}"
                + "try{window.mine.__emit_onFakeScanEvent(\(js));}catch(e){}"
                + "try{window.mine.__emit_onLoudnessEvent(\(js));}catch(e){}"
            Bridge.shared.webView?.evaluateJavaScript(call) { _, _ in }
        }
    }
}

// MARK: - 响度分析（简化；2026-11-16 补备份导出/导入用的读写接口）

final class LoudnessService {
    static let shared = LoudnessService()
    private let key = "annie.loudness"
    private let lock = NSLock()
    private let targetLUFS = -16.0
    private let truePeakCeiling = -1.0
    private var cancelFlag = false

    private var data: [String: Any] { (UserDefaults.standard.dictionary(forKey: key)) ?? [:] }

    func set(_ map: [String: Any]) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        var d = data
        for (k, v) in map { d[k] = v }
        UserDefaults.standard.set(d, forKey: key)
        return ["ok": true]
    }

    /// 真实 EBU R128 / True Peak 分析（ffmpeg ebur128 滤镜）。
    /// ffmpeg 不可用或解析失败时才退回旧的码率估算，并在结果里标 estimated=true。
    func analyze(paths: [String]) async -> [String: Any] {
        var d = data
        var out: [[String: Any]] = []
        for p in paths {
            guard FileManager.default.fileExists(atPath: p) else { continue }
            var item = await Self.measure(path: p, target: targetLUFS, peakCeiling: truePeakCeiling)
            item["i"] = item["lufs"] ?? 0.0
            item["tp"] = item["truePeak"] ?? -1.0
            d[p] = item
            out.append(item)
        }
        lock.lock()
        var cur = data
        for (k, v) in d { cur[k] = v }
        UserDefaults.standard.set(cur, forKey: key)
        lock.unlock()
        return ["ok": true, "count": out.count, "items": out,
                "targetLUFS": targetLUFS, "analyzer": "ffmpeg-ebur128"]
    }

    /// 单曲分析：前端 player.js 直接读 .i / .tp
    func analyzeSingle(path: String) async -> [String: Any] {
        var item = await Self.measure(path: path, target: targetLUFS, peakCeiling: truePeakCeiling)
        item["i"] = item["lufs"] ?? 0.0
        item["tp"] = item["truePeak"] ?? -1.0
        var d = data
        d[path] = item
        lock.lock(); UserDefaults.standard.set(d, forKey: key); lock.unlock()
        return item
    }

    /// 批量补算：推 onLoudnessEvent(progress/end)，可取消
    @discardableResult
    func batchStart(paths: [String]) -> [String: Any] {
        lock.lock(); cancelFlag = false; lock.unlock()
        let list = paths.filter { !$0.isEmpty }
        let total = list.count
        if total == 0 { return ["ok": true, "total": 0] }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var ok = 0
            var d = self.data
            for (idx, p) in list.enumerated() {
                let canceled = self.isCanceled()
                if canceled {
                    self.emitLoudness(["type": "end", "total": total, "ok": ok, "canceled": true])
                    return
                }
                let item = await Self.measure(path: p, target: self.targetLUFS, peakCeiling: self.truePeakCeiling)
                d[p] = item
                ok += 1
                self.emitLoudness(["type": "progress", "done": idx + 1, "total": total,
                                   "path": p, "ok": ok, "i": item["lufs"] ?? 0.0])
                self.lock.lock(); UserDefaults.standard.set(d, forKey: self.key); self.lock.unlock()
            }
            self.emitLoudness(["type": "end", "total": total, "ok": ok, "canceled": false])
        }
        return ["ok": true, "total": total]
    }

    func cancelBatch() -> [String: Any] {
        lock.lock(); cancelFlag = true; lock.unlock()
        return ["ok": true]
    }

    private func isCanceled() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelFlag
    }

    private func emitLoudness(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let js = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            let code = "try{window.mine.__emit_onLoudnessEvent(\(js));}catch(e){}"
            Bridge.shared.webView?.evaluateJavaScript(code) { _, _ in }
        }
    }

    private static func measure(path: String, target: Double, peakCeiling: Double) async -> [String: Any] {
        #if os(macOS)
        let fallback = estimate(path: path, target: target)
        guard let ff = FFmpegTool.shared.ffmpegPath() else {
            var f = fallback; f["estimated"] = true; f["analyzer"] = "bitrate-fallback"
            f["reason"] = "未找到 ffmpeg，无法做 EBU R128 分析，已退回码率估算"
            return f
        }
        let r = await Task.detached(priority: .utility) { runEbur128(ffmpeg: ff, path: path) }.value
        guard let lufs = r.lufs else {
            var f = fallback; f["estimated"] = true; f["analyzer"] = "bitrate-fallback"
            f["reason"] = r.error ?? "ffmpeg ebur128 没有解析到 Integrated loudness"
            return f
        }
        let peak = r.truePeak ?? -1.0
        var gainDb = target - lufs
        if peak + gainDb > peakCeiling { gainDb = peakCeiling - peak }
        let gain = pow(10.0, gainDb / 20.0)
        return [
            "path": path,
            "lufs": lufs,
            "integrated": lufs,
            "truePeak": peak,
            "gain": gain,
            "gainDb": gainDb,
            "estimated": false,
            "analyzer": "ffmpeg-ebur128",
            "targetLUFS": target,
        ]
        #else
        // iOS 没有 Process，也不能调外部 ffmpeg → 直接用码率估算，并明确标注原因（不静默）
        var f = estimate(path: path, target: target)
        f["reason"] = "iOS 不支持外部 ffmpeg（EBU R128 需要子进程），已按码率估算"
        return f
        #endif
    }

    private struct MeasureResult { var lufs: Double?; var truePeak: Double?; var error: String? }

    #if os(macOS)
    private static func runEbur128(ffmpeg: String, path: String) -> MeasureResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-hide_banner", "-nostats", "-i", path,
                       "-af", "ebur128=peak=true", "-f", "null", "-"]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = Pipe()
        do { try p.run() } catch { return MeasureResult(error: "启动 ffmpeg 失败：\(error.localizedDescription)") }
        let deadline = Date().addingTimeInterval(180)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); return MeasureResult(error: "ffmpeg 分析超时（180 秒）") }
        let data = err.fileHandleForReading.readDataToEndOfFile()
        let text = String(decoding: data, as: UTF8.self)
        var lufs: Double?
        var peak: Double?
        for line in text.split(separator: "\n") {
            let s = String(line)
            if let r = s.range(of: "I:"), s[r.upperBound...].contains("LUFS") {
                if let v = firstDouble(in: String(s[r.upperBound...])) { lufs = v }
            } else if let r = s.range(of: "Peak:"), s[r.upperBound...].contains("dBFS") {
                if let v = firstDouble(in: String(s[r.upperBound...])) { peak = v }
            }
        }
        if lufs == nil {
            return MeasureResult(error: "ffmpeg 退出码 \(p.terminationStatus)，没有读到 Integrated loudness")
        }
        return MeasureResult(lufs: lufs, truePeak: peak)
    }
    #endif

    private static func firstDouble(in s: String) -> Double? {
        guard let re = try? NSRegularExpression(pattern: "-?\\d+(?:\\.\\d+)?") else { return nil }
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return Double(ns.substring(with: m.range))
    }

    /// 旧逻辑：没有 ffmpeg 时的兜底（明确标记 estimated）
    private static func estimate(path: String, target: Double) -> [String: Any] {
        let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let dur = CMTimeGetSeconds(asset.duration)
        guard size > 0, dur.isFinite, dur > 1 else {
            return ["path": path, "lufs": 0.0, "integrated": 0.0, "truePeak": -1.0,
                    "gain": 1.0, "estimated": true]
        }
        let kbps = Double(size) * 8.0 / dur / 1000.0
        let lufs = -18.0 + min(10.0, max(-6.0, (kbps - 128.0) / 40.0))
        let gainDb = target - lufs
        return ["path": path, "lufs": lufs, "integrated": lufs, "truePeak": -1.0,
                "gain": pow(10.0, gainDb / 20.0), "gainDb": gainDb, "estimated": true]
    }

    func cancel() -> [String: Any] { cancelBatch() }
    func snapshot() -> [String: Any] { ["ok": true, "items": data] }

    // 备份/迁移用
    func rawData() -> [String: Any] { data }
    func replaceData(_ d: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        UserDefaults.standard.set(d, forKey: key)
    }
    func mergeData(_ d: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        var cur = data
        for (k, v) in d where cur[k] == nil { cur[k] = v }
        UserDefaults.standard.set(cur, forKey: key)
    }
}

// MARK: - 曲库备份 / 迁移 2.0
//
// 2026-11-16 重写（以前 backupExport 只能整目录拷贝，backupApply/backupRematch 恒返回 0）。
//
// 备份文件：单个 `.anniebak`（JSON），schemaVersion 2。
// 导出：按内容勾选（settings/folders/playlists/streamPlaylists/favorites/stats/analysis，
//        listenStats 由网页 localStorage 透传）。
// 导入：摘要 → 路径重映射 → 覆盖/合并；导入前自动给 library.json / 设置留 .bak；
//        路径对不上的曲目存成「待二次匹配」，重启后按五级匹配补齐（见 startRematchIfNeeded）。
// 安全：导出**不含** Qobuz token / 遥控配对码；导入不覆盖 qobuz 登录态。

final class BackupService {
    static let shared = BackupService()
    private let pendingKey = "annie.backup.pendingRematch"
    private let schemaVersion = 2
    private let lock = NSLock()

    private var appSupport: URL { Platform.appSupportDir() }

    private func stamp() -> String {
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date())
    }

    // MARK: 旧接口（Bridge 目前仍在调）

    /// 导出到 Documents 目录（旧行为，保留兼容）
    func export() -> [String: Any] {
        let src = appSupport
        let dst = Platform.documentsDir().appendingPathComponent("AnnieBackup-\(stamp())").path
        do {
            try FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
            for name in ["library.json", "downloads.json", "resume.json", "source-backends.json"] {
                let f = src.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: f.path) {
                    try? FileManager.default.copyItem(
                        at: f, to: URL(fileURLWithPath: (dst as NSString).appendingPathComponent(name)))
                }
            }
            let count = (try? FileManager.default.contentsOfDirectory(atPath: dst).count) ?? 0
            return ["ok": true, "path": dst, "files": count]
        } catch {
            return ["ok": false, "reason": error.localizedDescription]
        }
    }

    func estimate() -> [String: Any] { estimate(nil) }

    /// 旧接口：选择备份保存目录（Bridge 的 backupPickDir 仍在调）
    func pickDir() async -> String? {
        await Platform.pickDirectory(prompt: "选择备份保存目录")
    }

    func inspect(_ path: String) -> [String: Any] {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            return ["ok": false, "reason": "目录不存在"]
        }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return ["ok": true, "path": path, "files": files]
    }

    // MARK: 导出

    /// opts: {sections:[String], listenStats:{...}}
    func export(_ opts: [String: Any]) async -> [String: Any] {
        let sections = Set((opts["sections"] as? [String])
            ?? ["settings", "folders", "playlists", "streamPlaylists", "favorites", "stats"])
        guard !sections.isEmpty else { return ["ok": false, "reason": "请至少勾选一项内容"] }

        var payload: [String: Any] = [
            "app": "annie-player-lite",
            "schemaVersion": schemaVersion,
            "ver": UpdateChecker.appVersion(),
            "time": Int(Date().timeIntervalSince1970),
            "sections": Array(sections).sorted(),
        ]
        var counts: [String: Any] = [:]

        if sections.contains("settings") {
            let s = Self.collectSettings()
            payload["settings"] = s
            counts["settings"] = s.count
        }
        if sections.contains("folders") {
            let f = LibraryScanner.shared.folders
            payload["folders"] = f
            counts["folders"] = f.count
        }
        let allPLs = LibraryStore.shared.playlistsFull()
        if sections.contains("playlists") {
            let local = allPLs.filter { (($0["songs"] as? [[String: Any]]) ?? []).isEmpty }
            payload["playlists"] = local
            counts["playlists"] = local.count
        }
        if sections.contains("streamPlaylists") {
            let online = allPLs.filter { !((($0["songs"] as? [[String: Any]]) ?? []).isEmpty) }
            payload["streamPlaylists"] = online
            counts["streamPlaylists"] = online.count
        }
        if sections.contains("favorites") {
            let f = LibraryStore.shared.favorites()
            payload["favorites"] = f
            counts["favorites"] = f.count
        }
        if sections.contains("stats") {
            let st = PlayStats.shared.rawData()
            payload["stats"] = st
            counts["stats"] = ((st["plays"] as? [String: Any]) ?? [:]).count
        }
        if sections.contains("analysis") {
            let a: [String: Any] = [
                "loudness": LoudnessService.shared.rawData(),
                "bpm": MiscExtras.shared.bpmAll(),
            ]
            payload["analysis"] = a
            counts["analysis"] = ((a["loudness"] as? [String: Any]) ?? [:]).count
                + ((a["bpm"] as? [String: Any]) ?? [:]).count
        }
        if let ls = opts["listenStats"], JSONSerialization.isValidJSONObject(ls) {
            payload["listenStats"] = ls
            let lsDict = ls as? [String: Any]
            counts["listenStats"] = ((lsDict?["songs"] as? [String: Any])?.count) ?? 1
        }

        // 曲目索引（不含文件本体）：导入后重建/二次匹配用
        let snapTracks = (LibraryStore.shared.librarySnapshot()["tracks"] as? [[String: Any]]) ?? []
        payload["tracks"] = snapTracks.map { t -> [String: Any] in
            var m: [String: Any] = [:]
            for k in ["path", "name", "title", "artist", "album", "dur", "size"] where t[k] != nil {
                m[k] = t[k]
            }
            return m
        }
        counts["tracks"] = snapTracks.count
        payload["roots"] = Self.roots(of: snapTracks)
        payload["counts"] = counts

        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) else {
            return ["ok": false, "reason": "备份数据编码失败"]
        }
        let name = "AnnieBackup-\(stamp()).anniebak"
        guard let saved = await Platform.saveFile(suggestedName: name, data: data,
                                                  prompt: "保存曲库备份（.anniebak）") else {
            return ["ok": false, "reason": "canceled"]
        }
        fputs("[BACKUP] 导出成功：\(saved)（\(data.count) 字节，分区 \(Array(sections).sorted())）\n", stderr)
        return ["ok": true, "path": saved, "bytes": data.count, "counts": counts]
    }

    /// 前端 backupEstimate(listenStats)：返回各分区条数/体积
    func estimate(_ opts: Any?) -> [String: Any] {
        let ls = opts as? [String: Any]
        func size(_ v: Any) -> Int {
            (try? JSONSerialization.data(withJSONObject: v))?.count ?? 0
        }
        let settings = Self.collectSettings()
        let folders = LibraryScanner.shared.folders
        let pls = LibraryStore.shared.playlistsFull()
        let local = pls.filter { (($0["songs"] as? [[String: Any]]) ?? []).isEmpty }
        let online = pls.filter { !((($0["songs"] as? [[String: Any]]) ?? []).isEmpty) }
        let favs = LibraryStore.shared.favorites()
        let stats = PlayStats.shared.rawData()
        let analysis: [String: Any] = ["loudness": LoudnessService.shared.rawData(),
                                       "bpm": MiscExtras.shared.bpmAll()]
        return [
            "ok": true,
            "settings": ["count": settings.count, "bytes": size(settings)],
            "folders": ["count": folders.count, "bytes": size(folders)],
            "playlists": ["count": local.count, "bytes": size(local)],
            "streamPlaylists": ["count": online.count, "bytes": size(online)],
            "favorites": ["count": favs.count, "bytes": size(favs)],
            "stats": ["count": ((stats["plays"] as? [String: Any]) ?? [:]).count, "bytes": size(stats)],
            "analysis": ["count": ((analysis["loudness"] as? [String: Any])?.count ?? 0)
                            + ((analysis["bpm"] as? [String: Any])?.count ?? 0),
                         "bytes": size(analysis)],
            "listenStats": ls == nil ? ["count": 0, "bytes": 0] : ["count": 1, "bytes": size(ls!)],
        ]
    }

    // MARK: 导入第 1 步：选文件 + 摘要

    func pickInspect() async -> [String: Any] {
        let files = await Platform.pickFiles(prompt: "选择备份文件（.anniebak / .json）",
                                             allowAny: true, multiple: false,
                                             allowedExtensions: ["anniebak", "json"])
        guard let path = files.first else { return ["ok": false, "reason": "canceled"] }
        return Self.summary(path: path)
    }

    static func summary(path: String) -> [String: Any] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            return ["ok": false, "reason": "读取备份文件失败：\(path)"]
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["ok": false, "reason": "不是有效的备份文件（JSON 解析失败）"]
        }
        guard let tracks = obj["tracks"] as? [[String: Any]], obj["schemaVersion"] != nil
                || obj["sections"] != nil || obj["settings"] != nil else {
            return ["ok": false, "reason": "不是安妮播放器的曲库备份（缺少 schemaVersion/tracks）"]
        }
        let c = (obj["counts"] as? [String: Any]) ?? [:]
        var counts: [String: Any] = [:]
        for k in ["settings", "folders", "playlists", "streamPlaylists",
                  "favorites", "stats", "analysis", "listenStats"] {
            if let v = c[k] { counts[k] = v }
        }
        // counts 缺失时从数据本身推算
        if counts.isEmpty {
            counts["tracks"] = tracks.count
            if let s = obj["settings"] as? [String: Any] { counts["settings"] = s.count }
            if let f = obj["folders"] as? [String] { counts["folders"] = f.count }
            if let p = obj["playlists"] as? [[String: Any]] { counts["playlists"] = p.count }
            if let p = obj["streamPlaylists"] as? [[String: Any]] { counts["streamPlaylists"] = p.count }
            if let f = obj["favorites"] as? [String] { counts["favorites"] = f.count }
            if let s = obj["stats"] as? [String: Any] {
                counts["stats"] = ((s["plays"] as? [String: Any]) ?? [:]).count
            }
            if let a = obj["analysis"] as? [String: Any] {
                counts["analysis"] = ((a["loudness"] as? [String: Any]) ?? [:]).count
            }
            if let l = obj["listenStats"] as? [String: Any] { counts["listenStats"] = l.isEmpty ? 0 : 1 }
        }
        let roots = (obj["roots"] as? [String]) ?? BackupService.roots(of: tracks)
        return ["ok": true,
                "path": path,
                "ver": obj["ver"] ?? "",
                "schemaVersion": obj["schemaVersion"] ?? 1,
                "time": obj["time"] ?? 0,
                "fileBytes": data.count,
                "counts": counts,
                "roots": roots,
                "trackCount": tracks.count]
    }

    // MARK: 导入第 2 步：路径重映射检查

    func rootCheck(_ d: [String: Any]) -> [String: Any] {
        let path = (d["path"] as? String) ?? ""
        guard !path.isEmpty else { return ["ok": false, "reason": "缺少备份文件路径"] }
        let sum = Self.summary(path: path)
        guard (sum["ok"] as? Bool) == true else { return sum }
        let rootMap = (d["rootMap"] as? [String: String]) ?? [:]
        let roots = (sum["roots"] as? [String]) ?? []
        var out: [[String: Any]] = []
        for r in roots {
            var row: [String: Any] = ["root": r,
                                      "exists": FileManager.default.fileExists(atPath: r)]
            if let m = rootMap[r] {
                row["mapped"] = m
                row["mappedExists"] = FileManager.default.fileExists(atPath: m)
            }
            if (row["exists"] as? Bool) != true && (row["mappedExists"] as? Bool) != true {
                row["exists"] = false
            }
            out.append(row)
        }
        // 预计匹配数
        let backup = Self.load(path) ?? [:]
        let tracks = (backup["tracks"] as? [[String: Any]]) ?? []
        var matched = 0
        for t in tracks {
            guard let p = t["path"] as? String else { continue }
            if FileManager.default.fileExists(atPath: p) { matched += 1; continue }
            if let mapped = Self.remap(p, rootMap: rootMap),
               FileManager.default.fileExists(atPath: mapped) { matched += 1 }
        }
        return ["ok": true, "roots": out, "total": tracks.count, "matched": matched]
    }

    // MARK: 导入第 3 步：应用（覆盖/合并）

    func apply(_ d: [String: Any]) async -> [String: Any] {
        let path = (d["path"] as? String) ?? ""
        guard !path.isEmpty, let backup = Self.load(path) else {
            return ["ok": false, "reason": "备份文件不存在或已损坏"]
        }
        let mode = ((d["mode"] as? String) ?? "overwrite").lowercased()
        let sections = Set((d["sections"] as? [String])
            ?? ["settings", "folders", "playlists", "streamPlaylists", "favorites", "stats"])
        let rootMap = (d["rootMap"] as? [String: String]) ?? [:]
        let smart = (d["smartMatch"] as? Bool) ?? true
        guard !sections.isEmpty else { return ["ok": false, "reason": "请至少勾选一项内容"] }

        // 安全：先留 .bak
        if let err = backupCurrentConfig(stamp: stamp()) {
            return ["ok": false, "reason": "导入前备份现有配置失败，已中止（未改动任何数据）：\(err)"]
        }

        var remapped = 0
        var pending: [[String: Any]] = []
        var addedTracks = 0

        // ---- 曲目索引（总是处理：导入后曲库要能对上）----
        let importedTracks = (backup["tracks"] as? [[String: Any]]) ?? []
        var toAdd: [[String: Any]] = []
        for t in importedTracks {
            guard var p = t["path"] as? String else { continue }
            var info = t
            if !FileManager.default.fileExists(atPath: p) {
                if let m = Self.remap(p, rootMap: rootMap), m != p {
                    p = m
                    remapped += 1
                }
            }
            info["path"] = p
            if FileManager.default.fileExists(atPath: p) {
                toAdd.append(info)
            } else {
                pending.append(info)
            }
        }
        if !toAdd.isEmpty {
            var clean: [[String: Any]] = []
            for var t in toAdd {
                t["provider"] = t["provider"] ?? "local"
                clean.append(t)
            }
            addedTracks = LibraryStore.shared.addTracks(clean)
        }
        // 未匹配的先标 missing（若有同名记录），重启后二次匹配
        if !pending.isEmpty {
            Self.savePending(pending, rootMap: rootMap, smart: smart)
        }

        // ---- 设置 ----
        if sections.contains("settings"), let s = backup["settings"] as? [String: Any] {
            let cur = UserDefaults.standard.dictionaryRepresentation()
            for (k, v) in s where k.hasPrefix("annie.") {
                if mode == "merge", cur[k] != nil { continue }
                UserDefaults.standard.set(v, forKey: k)
            }
        }

        // ---- 媒体库文件夹 ----
        if sections.contains("folders"), let f = backup["folders"] as? [String] {
            let mapped = f.map { Self.remap($0, rootMap: rootMap) ?? $0 }
            if mode == "merge" {
                var cur = LibraryScanner.shared.folders
                for m in mapped where !cur.contains(m) { cur.append(m) }
                LibraryScanner.shared.folders = cur
            } else {
                LibraryScanner.shared.folders = mapped
            }
            LibraryScanner.shared.startWatching()
        }

        // ---- 歌单（自建 + 在线）----
        var plRemoved = 0
        if sections.contains("playlists") || sections.contains("streamPlaylists") {
            var imported: [[String: Any]] = []
            if sections.contains("playlists") { imported += (backup["playlists"] as? [[String: Any]]) ?? [] }
            if sections.contains("streamPlaylists") { imported += (backup["streamPlaylists"] as? [[String: Any]]) ?? [] }
            if mode == "overwrite" && sections.contains("playlists") {
                // 覆盖模式：先清掉本机自建歌单（在线歌单只有在也勾选时才清）
                for pl in LibraryStore.shared.playlistsFull() {
                    let hasSongs = !(((pl["songs"] as? [[String: Any]]) ?? []).isEmpty)
                    if hasSongs && !sections.contains("streamPlaylists") { continue }
                    if let id = pl["id"] as? String { _ = LibraryStore.shared.playlistDelete(plId: id); plRemoved += 1 }
                }
            }
            for src in imported {
                let name = (src["name"] as? String) ?? "导入歌单"
                let paths = ((src["paths"] as? [String]) ?? []).map { Self.remap($0, rootMap: rootMap) ?? $0 }
                let songs = (src["songs"] as? [[String: Any]]) ?? []
                var plId = LibraryStore.shared.playlistsFull()
                    .first { ($0["name"] as? String) == name }?["id"] as? String
                if plId == nil {
                    _ = LibraryStore.shared.playlistCreate(name)
                    plId = LibraryStore.shared.playlistsFull()
                        .last { ($0["name"] as? String) == name }?["id"] as? String
                }
                guard let id = plId else { continue }
                if !paths.isEmpty {
                    _ = LibraryStore.shared.playlistAdd(plId: id, paths: paths, dedupe: diffMode(mode))
                }
                if !songs.isEmpty {
                    _ = LibraryStore.shared.playlistAddMixed(plId: id, paths: [], songs: songs)
                }
            }
        }

        // ---- 收藏 ----
        if sections.contains("favorites"), let favs = backup["favorites"] as? [String] {
            let mapped = favs.map { Self.remap($0, rootMap: rootMap) ?? $0 }
            if mode == "overwrite" {
                for p in LibraryStore.shared.favorites() { _ = LibraryStore.shared.toggleFavorite(p) }
            }
            for p in mapped { _ = LibraryStore.shared.toggleFavorite(p) }
        }

        // ---- 听歌统计（PlayStats）----
        if sections.contains("stats"), let st = backup["stats"] as? [String: Any] {
            if mode == "merge" { PlayStats.shared.mergeData(st) }
            else { PlayStats.shared.replaceData(st) }
        }

        // ---- 分析数据 ----
        if sections.contains("analysis"), let a = backup["analysis"] as? [String: Any] {
            if let l = a["loudness"] as? [String: Any] {
                if mode == "merge" { LoudnessService.shared.mergeData(l) }
                else { LoudnessService.shared.replaceData(l) }
            }
            if let b = a["bpm"] as? [String: Any] { MiscExtras.shared.bpmMerge(b, overwrite: mode != "merge") }
        }

        let listenStats = backup["listenStats"]

        fputs("[BACKUP] 导入完成（\(mode)）：曲目新增 \(addedTracks)，路径改写 \(remapped)，"
              + "待二次匹配 \(pending.count)，歌单清理 \(plRemoved)\n", stderr)
        var out: [String: Any] = [
            "ok": true,
            "mode": mode,
            "remapped": remapped,
            "addedTracks": addedTracks,
            "pending": pending.count,
            "needsRescan": false,
            "removedPlaylists": plRemoved,
        ]
        if let ls = listenStats, JSONSerialization.isValidJSONObject(ls) { out["listenStats"] = ls }
        return out
    }

    private func diffMode(_ mode: String) -> Bool { true }

    // MARK: 重启后五级二次匹配

    func startRematchIfNeeded() {
        guard let raw = UserDefaults.standard.data(forKey: pendingKey),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let tracks = obj["tracks"] as? [[String: Any]], !tracks.isEmpty else { return }
        fputs("[REMATCH] 启动二次匹配：\(tracks.count) 首待匹配\n", stderr)
        Task.detached(priority: .utility) {
            let r = BackupService.shared.rematch()
            fputs("[REMATCH] 完成：重接 \(r["relinked"] ?? 0)，新增 \(r["adopted"] ?? 0)，"
                  + "仍缺 \(r["missing"] ?? 0)\n", stderr)
        }
    }

    /// 五级匹配：
    ///  L1 原路径还在（无需处理）
    ///  L2 rootMap 前缀重映射
    ///  L3 媒体库内同文件名（唯一）
    ///  L4 同文件名 + 同大小
    ///  L5 同文件名 + 标题/艺人或时长接近
    func rematch() -> [String: Any] {
        guard let raw = UserDefaults.standard.data(forKey: pendingKey),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let tracks = obj["tracks"] as? [[String: Any]] else {
            return ["ok": true, "relinked": 0, "adopted": 0, "missing": 0]
        }
        let rootMap = (obj["rootMap"] as? [String: String]) ?? [:]
        let fm = FileManager.default

        // 候选索引：媒体库文件夹 + 下载目录
        var dirs = LibraryScanner.shared.folders
        dirs.append(DownloadManager.shared.dir.path)
        var byName: [String: [String]] = [:]
        for d in Set(dirs) where fm.fileExists(atPath: d) {
            for f in LibraryScanner.shared.collectAudioPaths(d) {
                byName[(f as NSString).lastPathComponent.lowercased(), default: []].append(f)
            }
        }

        var relinked = 0, adopted = 0, missing = 0
        var still: [[String: Any]] = []
        for t in tracks {
            guard let old = t["path"] as? String else { continue }
            if fm.fileExists(atPath: old) {
                _ = LibraryStore.shared.setMissing(paths: [old], missing: false)
                continue
            }
            let name = (t["name"] as? String) ?? (old as NSString).lastPathComponent
            let size = (t["size"] as? Int64) ?? ((t["size"] as? NSNumber)?.int64Value ?? 0)
            let title = ((t["title"] as? String) ?? "").lowercased()
            let artist = ((t["artist"] as? String) ?? "").lowercased()
            var match: String?

            // L2 rootMap
            if let m = Self.remap(old, rootMap: rootMap), m != old, fm.fileExists(atPath: m) {
                match = m
            }
            // L3/L4 文件名
            if match == nil, let cands = byName[name.lowercased()] {
                if cands.count == 1 { match = cands[0] }
                else if cands.count > 1 {
                    if let exact = cands.first(where: { Self.size($0) == size }) { match = exact }
                }
            }
            // L5 标题/艺人或时长
            if match == nil {
                let all = byName.values.flatMap { $0 }
                let stem = ((name as NSString).deletingPathExtension).lowercased()
                if !title.isEmpty || !artist.isEmpty {
                    match = all.first { f in
                        let s = ((f as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
                        return s.contains(title) && (artist.isEmpty || s.contains(artist))
                    }
                }
                if match == nil, stem.count >= 6 {
                    match = all.first {
                        ((($0 as NSString).lastPathComponent as NSString).deletingPathExtension).lowercased() == stem
                    }
                }
            }

            guard let newPath = match else {
                missing += 1
                still.append(t)
                continue
            }
            _ = LibraryStore.shared.setMissing(paths: [old], missing: true)
            if size > 0, LibraryStore.shared.relinkMissing(name: name, size: size, newPath: newPath) {
                relinked += 1
            } else {
                var info = t
                info["path"] = newPath
                info["name"] = (newPath as NSString).lastPathComponent
                info["provider"] = info["provider"] ?? "local"
                _ = LibraryStore.shared.addTracks([info])
                LibraryStore.shared.removeTrack(path: old)
                adopted += 1
            }
        }

        if still.isEmpty {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        } else {
            var o = obj
            o["tracks"] = still
            if let d = try? JSONSerialization.data(withJSONObject: o) {
                UserDefaults.standard.set(d, forKey: pendingKey)
            }
        }
        // 推一次让网页刷新
        DispatchQueue.main.async {
            Bridge.shared.webView?.evaluateJavaScript(
                "try{window.__scanEvent && window.__scanEvent({\"type\":\"done\",\"fallback\":true,\"rematch\":true});}catch(e){}"
            ) { _, _ in }
        }
        return ["ok": true, "relinked": relinked, "adopted": adopted, "missing": missing]
    }

    /// 手动触发（返回本次结果）
    func rematchNow() -> [String: Any] { rematch() }

    // MARK: 工具

    private static func load(_ path: String) -> [String: Any]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    private func backupCurrentConfig(stamp: String) -> String? {
        let fm = FileManager.default
        do {
            let lib = appSupport.appendingPathComponent("library.json")
            if fm.fileExists(atPath: lib.path) {
                let bak = appSupport.appendingPathComponent("library.json.bak-\(stamp)")
                try? fm.removeItem(at: bak)
                try fm.copyItem(at: lib, to: bak)
            }
            let ud = UserDefaults.standard.dictionaryRepresentation()
            var settings: [String: Any] = [:]
            for (k, v) in ud where k.hasPrefix("annie.") { settings[k] = v }
            if JSONSerialization.isValidJSONObject(settings),
               let d = try? JSONSerialization.data(withJSONObject: settings) {
                try d.write(to: appSupport.appendingPathComponent("settings.bak-\(stamp).json"))
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private static func savePending(_ tracks: [[String: Any]], rootMap: [String: String], smart: Bool) {
        guard smart else { return }
        let payload: [String: Any] = ["tracks": tracks, "rootMap": rootMap,
                                      "time": Int(Date().timeIntervalSince1970)]
        if let d = try? JSONSerialization.data(withJSONObject: payload) {
            UserDefaults.standard.set(d, forKey: "annie.backup.pendingRematch")
        }
    }

    /// 路径前缀重映射（按 root 从长到短匹配，避免子目录被父目录抢先）
    static func remap(_ path: String, rootMap: [String: String]) -> String? {
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        var best: (String, String)?
        for (old, new) in rootMap {
            let base = old.hasSuffix("/") ? old : old + "/"
            if std == old || std.hasPrefix(base) {
                if best == nil || old.count > best!.0.count { best = (old, new) }
            }
        }
        guard let (old, new) = best else { return nil }
        if std == old { return new }
        return new + String(std.dropFirst(old.count))
    }

    static func roots(of tracks: [[String: Any]]) -> [String] {
        var roots = Set<String>()
        let folders = LibraryScanner.shared.folders
        for t in tracks {
            guard let p = t["path"] as? String, !p.isEmpty else { continue }
            if let f = folders.first(where: {
                let base = $0.hasSuffix("/") ? $0 : $0 + "/"
                return p == $0 || p.hasPrefix(base)
            }) { roots.insert(f); continue }
            if p.hasPrefix("/Volumes/") {
                let comps = p.split(separator: "/")
                if comps.count >= 3 { roots.insert("/Volumes/\(comps[1])/\(comps[2])") }
            } else {
                roots.insert((p as NSString).deletingLastPathComponent)
            }
        }
        return roots.sorted()
    }

    private static func size(_ path: String) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0
    }

    /// 可导出的设置（过滤凭据类）
    static func collectSettings() -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in UserDefaults.standard.dictionaryRepresentation() where k.hasPrefix("annie.") {
            let low = k.lowercased()
            if low.contains("token") || low.contains("qobuz") { continue }   // 不导出登录凭据
            if low == "annie.remote" { continue }                            // 不含遥控配对码
            if low.hasPrefix("annie.update.") { continue }                   // 更新缓存
            if low == "annie.health.undo" || low == "annie.backup.pendingrematch" { continue }
            if low == "annie.library.folderbookmarks" { continue }           // 书签绑容器
            out[k] = v
        }
        return out
    }
}

// MARK: - 杂项

final class MiscExtras {
    static let shared = MiscExtras()
    private let hotkeysKey = "annie.hotkeys"
    private let bpmKey = "annie.bpm"
    private let sourcesKey = "annie.stream.sources"
    private let remoteKey = "annie.remote"
    private let dlyricsKey = "annie.dlyrics"
    private let lock = NSLock()

    // 全局快捷键（2026-11-16：真的注册/注销系统热键，不再是只存设置）
    // iOS 没有系统级全局热键 → 明确回原因，不做假开关
    func hotkeysGet() -> [String: Any] {
        #if os(macOS)
        return GlobalHotkeys.shared.get()
        #else
        return ["ok": false, "supported": false, "enabled": false, "keys": [],
                "reason": "iOS 不支持系统级全局快捷键"]
        #endif
    }
    func hotkeysSet(_ patch: [String: Any]) -> [String: Any] {
        #if os(macOS)
        if let on = patch["enabled"] as? Bool {
            return GlobalHotkeys.shared.setEnabled(on)
        }
        // 兼容旧调用（只传 keys 等字段）：合并保存后按当前 enabled 重新注册
        var d = (UserDefaults.standard.dictionary(forKey: hotkeysKey)) ?? [:]
        for (k, v) in patch { d[k] = v }
        UserDefaults.standard.set(d, forKey: hotkeysKey)
        if (d["enabled"] as? Bool) ?? true {
            GlobalHotkeys.shared.start()
        }
        return GlobalHotkeys.shared.get()
        #else
        return hotkeysGet()
        #endif
    }

    // BPM 缓存
    func bpmGet(_ paths: [String]) -> [String: Any] {
        let d = (UserDefaults.standard.dictionary(forKey: bpmKey)) ?? [:]
        var out: [String: Any] = [:]
        for p in paths { if let v = d[p] { out[p] = v } }
        return ["ok": true, "map": out]
    }
    func bpmSet(_ map: [String: Any]) -> [String: Any] {
        var d = (UserDefaults.standard.dictionary(forKey: bpmKey)) ?? [:]
        for (k, v) in map { d[k] = v }
        UserDefaults.standard.set(d, forKey: bpmKey)
        return ["ok": true, "count": d.count]
    }
    func bpmAll() -> [String: Any] {
        (UserDefaults.standard.dictionary(forKey: bpmKey)) ?? [:]
    }
    /// 备份导入：overwrite=true 直接替换，否则只补缺省键
    func bpmMerge(_ map: [String: Any], overwrite: Bool) {
        var d = overwrite ? [:] : ((UserDefaults.standard.dictionary(forKey: bpmKey)) ?? [:])
        for (k, v) in map where d[k] == nil || overwrite { d[k] = v }
        UserDefaults.standard.set(d, forKey: bpmKey)
    }

    // 音源管理
    func sourcesList() -> [String: Any] {
        let d = (UserDefaults.standard.dictionary(forKey: sourcesKey)) ?? [:]
        return ["ok": true, "sources": (d["list"] as? [[String: Any]]) ?? []]
    }
    func sourcesImport(_ items: [[String: Any]]) -> [String: Any] {
        var d = (UserDefaults.standard.dictionary(forKey: sourcesKey)) ?? [:]
        var list = (d["list"] as? [[String: Any]]) ?? []
        for item in items {
            if let id = item["id"] as? String,
               let idx = list.firstIndex(where: { ($0["id"] as? String) == id }) {
                list[idx] = item
            } else {
                list.append(item)
            }
        }
        d["list"] = list
        UserDefaults.standard.set(d, forKey: sourcesKey)
        return ["ok": true, "count": list.count]
    }
    func sourcesRemove(_ ids: [String]) -> [String: Any] {
        var d = (UserDefaults.standard.dictionary(forKey: sourcesKey)) ?? [:]
        var list = (d["list"] as? [[String: Any]]) ?? []
        list.removeAll { item in
            guard let id = item["id"] as? String else { return false }
            return ids.contains(id)
        }
        d["list"] = list
        UserDefaults.standard.set(d, forKey: sourcesKey)
        return ["ok": true, "count": list.count]
    }
    func sourcesSetEnabled(_ id: String, _ on: Bool) -> [String: Any] {
        var d = (UserDefaults.standard.dictionary(forKey: sourcesKey)) ?? [:]
        var list = (d["list"] as? [[String: Any]]) ?? []
        if let idx = list.firstIndex(where: { ($0["id"] as? String) == id }) {
            list[idx]["enabled"] = on
        } else {
            list.append(["id": id, "enabled": on])
        }
        d["list"] = list
        UserDefaults.standard.set(d, forKey: sourcesKey)
        return ["ok": true]
    }

    // 手机遥控（2026-11-16：/remote 页面 + 配对码 + 局域网地址，桩已移除）
    // iOS 版没有 RemoteControl（那是给 macOS 主端被手机遥控用的）→ 明确回原因
    #if os(macOS)
    func remoteGetInfo() -> [String: Any] { RemoteControl.shared.info() }
    func remoteSetEnabled(_ on: Bool) -> [String: Any] { RemoteControl.shared.setEnabled(on) }
    func remoteRegenCode() -> [String: Any] { RemoteControl.shared.regenCode() }

    /// 网页 remote.js 每 700ms 推状态（Bridge 转发到 RemoteControl）
    func remotePushState(_ d: [String: Any]) -> [String: Any] {
        RemoteControl.shared.pushState(d)
        return ["ok": true]
    }
    func remotePushLib(_ rows: [[String: Any]]) -> [String: Any] {
        RemoteControl.shared.pushLib(rows)
        return ["ok": true]
    }
    /// 手机指令（Bridge 侧若需要同步执行）
    func remoteCommand(_ cmd: String, value: Any?) async -> [String: Any] {
        await RemoteControl.shared.command(cmd, value: value)
    }
    #else
    private func remoteUnsupported() -> [String: Any] {
        ["ok": false, "supported": false, "enabled": false,
         "reason": "手机遥控只在 macOS 版提供"]
    }
    func remoteGetInfo() -> [String: Any] { remoteUnsupported() }
    func remoteSetEnabled(_ on: Bool) -> [String: Any] { remoteUnsupported() }
    func remoteRegenCode() -> [String: Any] { remoteUnsupported() }
    func remotePushState(_ d: [String: Any]) -> [String: Any] { remoteUnsupported() }
    func remotePushLib(_ rows: [[String: Any]]) -> [String: Any] { remoteUnsupported() }
    func remoteCommand(_ cmd: String, value: Any?) async -> [String: Any] { remoteUnsupported() }
    #endif

    // 动态歌词
    func dlyricsGet() -> [String: Any] {
        let d = (UserDefaults.standard.dictionary(forKey: dlyricsKey)) ?? [:]
        return ["ok": true, "enabled": (d["enabled"] as? Bool) ?? true,
                "compat": (d["compat"] as? Bool) ?? false]
    }
    func dlyricsSet(_ patch: [String: Any]) -> [String: Any] {
        var d = (UserDefaults.standard.dictionary(forKey: dlyricsKey)) ?? [:]
        for (k, v) in patch { d[k] = v }
        UserDefaults.standard.set(d, forKey: dlyricsKey)
        return dlyricsGet()
    }

    // 图片转换：读 jpg 并转 data URI（供前端预览）
    func readJpg(_ path: String) -> [String: Any] {
        /* 2026-11-15 修「更新版本后自制壁纸丢失」（双端）：
         *   壁纸文件的路径是按**容器 UUID** 写死的；覆盖安装时 iOS 把数据迁进新容器，
         *   老绝对路径失效 → 这里原来直接返回 ok:false（网页只看到"壁纸读取失败"）。
         *   现在按三级解析：① 原样；② 相对沙盒路径（Library/Themes/x.jpg）；
         *   ③ 同名文件到当前沙盒 Library/Themes 找一次。 */
        let fm = FileManager.default
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.hasPrefix("file://"), let u = URL(string: p) { p = u.path }
        let home = NSHomeDirectory()
        var candidates: [String] = []
        if p.hasPrefix("/") { candidates.append(p) } else if !p.isEmpty { candidates.append(home + "/" + p) }
        let base = (p as NSString).lastPathComponent
        if !base.isEmpty { candidates.append(home + "/Library/Themes/" + base) }
        guard !p.isEmpty,
              let found = candidates.first(where: { fm.fileExists(atPath: $0) }),
              let data = try? Data(contentsOf: URL(fileURLWithPath: found)),
              // 2026-11-14 用户反馈「裁切页预览图糊」：
              //   这里原来复用专辑封面的缩略图参数（最长边 320px / 质量 0.72），
              //   用户壁纸被压成 320px → 裁切页放大后必然糊。
              //   壁纸走独立参数：最长边 2400、质量 0.88。
              let uri = AudioMetaService.makeCoverDataURI(data, maxSide: 2400, quality: 0.88) else {
            return ["ok": false]
        }
        return ["ok": true, "dataUri": uri]
    }

    // 拖拽文件解析：音频 / 文件夹 / 其他
    func dropClassify(_ paths: [String]) -> [String: Any] {
        var audio: [String] = []
        var folders: [String] = []
        var others: [String] = []
        for p in paths {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if isDir.boolValue { folders.append(p); continue }
            let ext = (p as NSString).pathExtension.lowercased()
            if LibraryScanner.audioExts.contains(ext) { audio.append(p) } else { others.append(p) }
        }
        return ["ok": true, "audio": audio, "folders": folders, "others": others]
    }

    // 拖拽展开：文件夹递归 + 音频列表
    func dropExpand(_ paths: [String]) -> [String: Any] {
        var out: [[String: Any]] = []
        for p in paths {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let files = LibraryScanner.shared.collectAudioPaths(p)
                for f in files {
                    out.append(["path": f, "name": (f as NSString).lastPathComponent])
                }
            } else {
                let ext = (p as NSString).pathExtension.lowercased()
                if LibraryScanner.audioExts.contains(ext) {
                    out.append(["path": p, "name": (p as NSString).lastPathComponent])
                }
            }
        }
        return ["ok": true, "tracks": out]
    }

    // 诊断导出
    func diagExport() -> [String: Any] {
        let tmp = NSTemporaryDirectory() + "annie-diag-\(Int(Date().timeIntervalSince1970)).txt"
        var lines: [String] = [
            "安妮播放器 诊断报告",
            "时间: \(Date())",
            "系统: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "App: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")",
            "",
        ]
        // 曲库
        let lib = LibraryStore.shared.librarySnapshot()
        lines.append("曲库曲目数: \((lib["tracks"] as? [[String: Any]])?.count ?? 0)")
        lines.append("歌单数: \((lib["localPLs"] as? [[String: Any]])?.count ?? 0)")
        // 关键路径
        let appsupport = Platform.appSupportDir().path
        lines.append("应用数据目录: \(appsupport)")
        lines.append("缓存目录: \(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].path)")
        try? lines.joined(separator: "\n").write(toFile: tmp, atomically: true, encoding: .utf8)
        #if os(iOS)
        // iOS 上 tmp 在沙盒里，用户看不到 → 弹分享面板让它真的能被拿走
        Platform.shareFile(path: tmp)
        #endif
        return ["ok": true, "path": tmp]
    }

    // 重启 App
    func relaunch() -> [String: Any] {
        #if os(macOS)
        Platform.relaunchApp()
        return ["ok": true]
        #else
        // iOS 不允许 App 自己重启（沙盒里没有 open/launchd 权限）
        return ["ok": false, "reason": "iOS 不允许 App 自重启"]
        #endif
    }


}

// MARK: - 存储信息 / 目录 / 缓存文件（2026-11-15）
//
// 网页侧契约（名字不能改）：
//   storageInfo      → {ok,totalBytes,freeBytes,usedBytes,appBytes,cacheBytes,downloadBytes,lyricBytes,docPath,dlPath,cachePath}
//   openFolder(kind) → kind = downloads / cache / documents，{ok,path,opened}
//   cacheFileWrite   {rel,text} → {ok,bytes}
//   cacheFileRead    {rel}      → {ok,text}
//   cacheFileDelete  {rel}      → {ok}
//   cacheFileClear   ()         → {ok,freedBytes}
//
// 目标：iOS 上「文件」App 能看到下载目录 / 歌词缓存（Documents 跨版本更新保留）。

final class StorageService {
    static let shared = StorageService()

    /// storageInfo：目录统计比较慢（几千个文件），放到后台队列算，不卡主线程。
    func info() async -> [String: Any] {
        await withCheckedContinuation { (cont: CheckedContinuation<[String: Any], Never>) in
            DispatchQueue.global(qos: .utility).async {
                cont.resume(returning: StorageService.computeInfo())
            }
        }
    }

    static func computeInfo() -> [String: Any] {
        let docDir = Platform.documentsDir()
        let dlDir = DownloadManager.shared.dir
        let cacheDir = Platform.cacheRootDir()
        let lyricDir = Platform.lyricsCacheDir()
        let legacyCaches = Platform.cachesDir().appendingPathComponent("AnnieMac")

        var total: Int64 = 0
        var free: Int64 = 0
        if let cap = Platform.volumeCapacity() {
            total = cap.total
            free = cap.free
        }
        // appBytes：iOS = 整个数据容器（Documents + Library + tmp）；
        //           macOS = 只算 Application Support/AnnieMac（别去枚举用户整个 Home）
        #if os(macOS)
        let appBytes = Platform.directorySize(Platform.appSupportDir())
        #else
        let appBytes = Platform.directorySize(Platform.appContainerDir())
        #endif
        var cacheBytes = Platform.directorySize(cacheDir)
        if legacyCaches.standardizedFileURL.path != cacheDir.standardizedFileURL.path {
            cacheBytes += Platform.directorySize(legacyCaches)
        }
        return [
            "ok": true,
            "totalBytes": total,
            "freeBytes": free,
            "usedBytes": max(0, total - free),
            "appBytes": appBytes,
            "cacheBytes": cacheBytes,
            "downloadBytes": Platform.directorySize(dlDir),
            "lyricBytes": Platform.directorySize(lyricDir),
            "docPath": docDir.path,
            "dlPath": dlDir.path,
            "cachePath": cacheDir.path,
        ]
    }

    /* ============================================================================
     * 2026-11-15 用户要求：存储空间页要统计「软件内的垃圾文件」，并给一键清除按钮。
     *
     * 只认**确定没用**的东西，宁少勿错（删错 = 把用户的歌删了，绝对不能发生）：
     *   ① tmp 目录（系统临时文件，App 重启/系统随时会清）
     *   ② 下载目录 / 缓存目录里的半成品：*.part *.tmp *.partial *.crdownload *.download
     *   ③ Documents/rotcap：开发者模式「旋转轨迹录制」留下的截图帧（纯调试产物）
     *   ④ 散落的系统杂项：.DS_Store / Thumbs.db
     * 不算垃圾：下载的歌曲/封面/歌词、library.json、迁移日志、用户壁纸。
     * ========================================================================== */
    struct JunkGroup {
        let name: String
        let bytes: Int64
        let count: Int
    }

    static let junkSuffixes = [".part", ".tmp", ".partial", ".crdownload", ".download", ".downloadtemp"]
    static let junkNames = [".DS_Store", "Thumbs.db"]

    private static func isJunkFileName(_ n: String) -> Bool {
        let low = n.lowercased()
        if junkNames.contains(n) { return true }
        for suf in junkSuffixes where low.hasSuffix(suf) { return true }
        return false
    }

    /// 各个垃圾来源（name, url, 是否整目录删）
    private static func junkRoots() -> [(String, URL, Bool)] {
        var out: [(String, URL, Bool)] = []
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        out.append(("临时文件", tmp, true))
        let rotcap = Platform.documentsDir().appendingPathComponent("rotcap")
        if FileManager.default.fileExists(atPath: rotcap.path) {
            out.append(("调试录制帧", rotcap, true))
        }
        return out
    }

    /// 统计垃圾文件（按分组返回，给界面显示用）
    static func junkScan() -> [String: Any] {
        let fm = FileManager.default
        var groups: [[String: Any]] = []
        var totalBytes: Int64 = 0
        var totalCount = 0

        // ① tmp / ③ rotcap：整目录都算垃圾
        for (name, url, _) in junkRoots() {
            guard fm.fileExists(atPath: url.path) else { continue }
            // tmp 里排除我们自己正在写的下载临时目录以外的系统内容？tmp 全算，但跳过软链
            var count = 0
            var bytes: Int64 = 0
            if let en = fm.enumerator(at: url,
                                      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                                      options: [.skipsHiddenFiles],
                                      errorHandler: { _, _ in true }) {
                for case let f as URL in en {
                    guard let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { continue }
                    if v.isSymbolicLink == true { continue }
                    if v.isRegularFile == true { count += 1; bytes += Int64(v.fileSize ?? 0) }
                }
            }
            // .skipsHiddenFiles 会漏掉 .DS_Store，单独扫一遍顶层隐藏杂项
            let hidden = hiddenJunk(in: url)
            count += hidden.count
            bytes += hidden.bytes
            if count > 0 {
                groups.append(["name": name, "bytes": bytes, "count": count])
                totalBytes += bytes
                totalCount += count
            }
        }

        // ② 下载 / 缓存目录里的半成品 + 系统杂项（只删命中的文件，不碰正常文件）
        //    多个目录会互相包含（缓存根 → 歌词 / 流缓存），用 seen 去重，别重复计数
        var partialCount = 0
        var partialBytes: Int64 = 0
        var seen = Set<String>()
        for dir in [DownloadManager.shared.dir, Platform.cacheRootDir(), Platform.lyricsCacheDir(), Platform.streamCacheDir()] {
            guard fm.fileExists(atPath: dir.path) else { continue }
            if let en = fm.enumerator(at: dir,
                                      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                                      options: [],
                                      errorHandler: { _, _ in true }) {
                for case let f as URL in en {
                    guard let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { continue }
                    if v.isSymbolicLink == true || v.isRegularFile != true { continue }
                    if isJunkFileName(f.lastPathComponent), !seen.contains(f.path) {
                        seen.insert(f.path)
                        partialCount += 1
                        partialBytes += Int64(v.fileSize ?? 0)
                    }
                }
            }
        }
        if partialCount > 0 {
            groups.append(["name": "半成品下载 / 系统杂项", "bytes": partialBytes, "count": partialCount])
            totalBytes += partialBytes
            totalCount += partialCount
        }

        return ["ok": true, "junkBytes": totalBytes, "junkCount": totalCount, "groups": groups]
    }

    /// 顶层隐藏杂项（.DS_Store 等）——.skipsHiddenFiles 扫不到，单独处理
    private static func hiddenJunk(in dir: URL) -> (count: Int, bytes: Int64) {
        let fm = FileManager.default
        var count = 0
        var bytes: Int64 = 0
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: []) {
            for f in items where junkNames.contains(f.lastPathComponent) {
                count += 1
                if let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true {
                    bytes += Int64(v.fileSize ?? 0)
                }
            }
        }
        return (count, bytes)
    }

    /// 清除垃圾文件（用户点了按钮就直接清，不再二次确认）
    static func junkClear() -> [String: Any] {
        let fm = FileManager.default
        var freed: Int64 = 0
        var removed = 0
        var failed: [String] = []

        for (name, url, whole) in junkRoots() where whole {
            guard fm.fileExists(atPath: url.path) else { continue }
            let size = Platform.directorySize(url)
            do {
                try fm.removeItem(at: url)
                try? fm.createDirectory(at: url, withIntermediateDirectories: true)   // tmp 目录本身还在
                freed += size
                removed += 1
            } catch {
                failed.append(name)
            }
        }

        for dir in [DownloadManager.shared.dir, Platform.cacheRootDir(), Platform.lyricsCacheDir(), Platform.streamCacheDir()] {
            guard fm.fileExists(atPath: dir.path) else { continue }
            if let en = fm.enumerator(at: dir,
                                      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                                      options: [],
                                      errorHandler: { _, _ in true }) {
                for case let f as URL in en {
                    guard let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else { continue }
                    if v.isSymbolicLink == true || v.isRegularFile != true { continue }
                    guard isJunkFileName(f.lastPathComponent) else { continue }
                    let size = Int64(v.fileSize ?? 0)
                    do {
                        try fm.removeItem(at: f)
                        freed += size
                        removed += 1
                    } catch {
                        failed.append(f.lastPathComponent)
                    }
                }
            }
        }

        return ["ok": failed.isEmpty,
                "freedBytes": freed,
                "removed": removed,
                "failed": Array(failed.prefix(5))]
    }

    /// kind → 目录（"downloads" / "cache" / "documents"）
    static func folder(for kind: String) -> URL? {
        switch kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "downloads", "download", "dl":
            return DownloadManager.shared.dir
        case "cache", "caches":
            return Platform.cacheRootDir()
        case "documents", "doc", "docs":
            return Platform.documentsDir()
        default:
            return nil
        }
    }

    /// openFolder：先确保目录存在，再让「文件」App 打开。
    func open(kind: String) async -> [String: Any] {
        guard let dir = StorageService.folder(for: kind) else {
            return ["ok": false, "error": "未知目录类型：\(kind)（只支持 downloads / cache / documents）"]
        }
        #if os(iOS)
        guard Platform.ensureDirectory(dir) else {
            return ["ok": false, "path": dir.path, "error": "目录不可写：\(dir.path)"]
        }
        /* 2026-11-15 三次修正（真机实测）：
         *   ① shareddocuments:// + 目录绝对路径 → 「文件」App 直接落在该文件夹（首选）；
         *   ② 上一步不行才用文档选择器（directoryURL 在部分系统版本会被忽略，
         *      实测「下载」能落对、「缓存」有时落到 App 根目录，所以只当兜底）。 */
        let opened = await Platform.openInFilesApp(dir)
        if opened {
            return ["ok": true, "path": dir.path, "opened": true]
        }
        let presented = await MainActor.run { Platform.browseFolderInFiles(dir) }
        return ["ok": true, "path": dir.path, "opened": presented]
        #else
        return ["ok": false, "path": dir.path, "opened": false,
                "error": "仅 iOS 支持在「文件」App 里打开目录"]
        #endif
    }
}

// MARK: - 缓存文件（歌词等，Documents/缓存 下）

final class CacheFiles {
    static let shared = CacheFiles()
    private let lock = NSLock()

    static var rootDir: URL { Platform.cacheRootDir() }

    /// 把 rel 解析成 Documents/缓存 下的绝对路径。
    /// 安全：拒绝空、绝对路径、含 `..` 的路径；解析后再确认落在缓存根目录内。
    private func resolve(_ rel: String) -> URL? {
        var r = rel.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.isEmpty { return nil }
        if r.hasPrefix("/") || r.hasPrefix("~") { return nil }
        if r.contains("..") { return nil }
        if r.contains("\0") || r.contains("://") { return nil }
        while r.hasPrefix("./") { r = String(r.dropFirst(2)) }
        guard !r.isEmpty else { return nil }
        let root = CacheFiles.rootDir.standardizedFileURL
        let target = root.appendingPathComponent(r).standardizedFileURL
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard target.path.hasPrefix(rootPath) else { return nil }
        return target
    }

    /// cacheFileWrite({rel,text}) → {ok,bytes}
    func write(_ d: [String: Any]) -> [String: Any] {
        guard let rel = d["rel"] as? String else { return ["ok": false, "error": "缺少 rel"] }
        guard let text = d["text"] as? String else { return ["ok": false, "error": "缺少 text"] }
        guard let url = resolve(rel) else {
            return ["ok": false, "error": "非法路径：\(rel)（不允许绝对路径或 ..）"]
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = Data(text.utf8)
            lock.lock()
            try data.write(to: url, options: .atomic)
            lock.unlock()
            return ["ok": true, "bytes": data.count]
        } catch {
            return ["ok": false, "error": "写入失败：\(error.localizedDescription)"]
        }
    }

    /// cacheFileRead({rel}) → {ok,text}（不存在 → ok:false）
    func read(_ d: [String: Any]) -> [String: Any] {
        guard let rel = d["rel"] as? String else { return ["ok": false, "error": "缺少 rel"] }
        guard let url = resolve(rel) else {
            return ["ok": false, "error": "非法路径：\(rel)（不允许绝对路径或 ..）"]
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ["ok": false, "error": "文件不存在"]
        }
        guard let data = try? Data(contentsOf: url) else {
            return ["ok": false, "error": "读取失败"]
        }
        return ["ok": true, "text": String(decoding: data, as: UTF8.self),
                "bytes": data.count]
    }

    /// cacheFileDelete({rel}) → {ok}
    func delete(_ d: [String: Any]) -> [String: Any] {
        guard let rel = d["rel"] as? String else { return ["ok": false, "error": "缺少 rel"] }
        guard let url = resolve(rel) else {
            return ["ok": false, "error": "非法路径：\(rel)（不允许绝对路径或 ..）"]
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return ["ok": true] }
        do {
            lock.lock()
            try fm.removeItem(at: url)
            lock.unlock()
            return ["ok": true]
        } catch {
            return ["ok": false, "error": "删除失败：\(error.localizedDescription)"]
        }
    }

    /// cacheFileClear() → {ok,freedBytes}
    /// 只清 Documents/缓存/*（歌词、流缓存都在里面）；绝不碰 Documents/下载、Library/Themes。
    func clear() -> [String: Any] {
        let fm = FileManager.default
        let root = CacheFiles.rootDir.standardizedFileURL
        // 兜底：缓存根必须是一个「缓存容器」内部的子目录，绝不是 Documents / Caches 本身
        #if os(iOS)
        let docPath = Platform.documentsDir().standardizedFileURL.path
        guard root.path != docPath, root.path.hasPrefix(docPath + "/") else {
            return ["ok": false, "error": "缓存目录异常，拒绝清理：\(root.path)"]
        }
        #else
        let cachesPath = Platform.cachesDir().standardizedFileURL.path
        guard root.path != cachesPath, root.path.hasPrefix(cachesPath + "/") else {
            return ["ok": false, "error": "缓存目录异常，拒绝清理：\(root.path)"]
        }
        #endif
        guard let items = try? fm.contentsOfDirectory(at: root,
                                                      includingPropertiesForKeys: nil,
                                                      options: []) else {
            return ["ok": true, "freedBytes": 0, "removed": 0]
        }
        var freed: Int64 = 0
        var removed = 0
        for item in items {
            freed += Platform.directorySize(item)
            do {
                try fm.removeItem(at: item)
                removed += 1
            } catch {
                fputs("[CacheFiles] 清理失败 \(item.lastPathComponent): \(error.localizedDescription)\n", stderr)
            }
        }
        /* 2026-11-15 用户反馈「点了清理缓存，统计数字没动」：
         *   根因是「缓存」这行算的是 Documents/缓存 + Library/Caches/AnnieMac，
         *   而这里原来只清 Documents/缓存（几十 KB），占大头的响度分析缓存（几百 MB~GB）
         *   在 Library/Caches/AnnieMac 里没被清 → 数字当然不动。
         *   现在两边一起清；Library/Themes（用户壁纸）和 Documents/下载 都不碰。 */
        #if os(iOS)
        let cachesRoot = Platform.cachesDir().appendingPathComponent("AnnieMac").standardizedFileURL
        /* 安全边界用「Caches 根」判断（原来误用了 Library 根，条件永远为假 → 这段整个没执行，
         *   所以用户点了清缓存，那几个 GB 的响度分析缓存一分都没动）。 */
        let cachesBase = Platform.cachesDir().standardizedFileURL.path
        if cachesRoot.path.hasPrefix(cachesBase + "/"),
           let sub = try? fm.contentsOfDirectory(at: cachesRoot,
                                                 includingPropertiesForKeys: nil,
                                                 options: []) {
            for item in sub {
                freed += Platform.directorySize(item)
                do {
                    try fm.removeItem(at: item)
                    removed += 1
                } catch {
                    fputs("[CacheFiles] 清理失败 \(item.lastPathComponent): \(error.localizedDescription)\n", stderr)
                }
            }
        }
        #endif
        return ["ok": true, "freedBytes": freed, "removed": removed]
    }
}

// MARK: - 目录迁移（下载目录 → Documents/下载）
//
// 2026-11-15：iOS 原下载目录 Application Support/AnnieMac/Downloads 在「文件」App 里看不到。
// 迁移到 Documents/下载（Documents 跨版本保留、「文件」App 可见）。
//
// 安全约束（破坏性操作，按顺序走，任何一步失败就停在那一步、保留旧文件）：
//   ① 复制（先复制，不删）
//   ② 逐文件校验大小一致（不一致 → 中止，什么都不删）
//   ③ 备份 library.json → library.json.bak-<时间戳>，再改其中指向旧目录的 path
//   ④ UserDefaults 的 dl.dir 指向旧目录时改成新目录
//   ⑤ 最后才删旧文件（只删已校验搬过去的；删失败只记日志，不抛）
// 幂等：目标已存在且大小一致的文件直接跳过；重复跑不会重复搬、不会丢文件。
// 失败原因追加写 Documents/迁移日志.txt（带时间戳）。

enum StorageMigration {
    private static let lock = NSLock()
    private static var started = false
    private static let logLock = NSLock()

    static func logURL() -> URL {
        Platform.documentsDir().appendingPathComponent("迁移日志.txt")
    }

    /// 追加一行带时间戳的日志（同时打到 stderr）
    static func log(_ msg: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let line = "[\(f.string(from: Date()))] \(msg)\n"
        fputs("[MIGRATE] \(line)", stderr)
        let fm = FileManager.default
        let url = logURL()
        logLock.lock()
        defer { logLock.unlock() }
        try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
        guard let data = line.data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            defer { try? h.close() }
            h.seekToEndOfFile()
            h.write(data)
        } else {
            try? data.write(to: url)
        }
    }

    /// 启动时调用一次：只在 iOS 上、旧目录里确实还有文件时才跑（后台线程，不卡启动）
    static func startIfNeeded() {
        #if os(iOS)
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            run()
        }
        #endif
    }

    private struct OldFile {
        let rel: String
        let url: URL
        let size: Int64
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }

    private static func enumerateOld(_ dir: URL) -> [OldFile] {
        let fm = FileManager.default
        var out: [OldFile] = []
        guard let en = fm.enumerator(at: dir,
                                     includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                                     options: [],
                                     errorHandler: { _, _ in true }) else { return [] }
        for case let f as URL in en {
            guard let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { continue }
            if v.isSymbolicLink == true { continue }
            guard v.isRegularFile == true else { continue }
            /* 2026-11-15：原来用 `f.path.dropFirst(dir.path.count + 1)` 硬切。
             *   enumerator 给的路径和 dir 的路径可能前缀不同（/private/var 与 /var），
             *   切错就会把文件搬到 `Documents/下载/wnloads/…` 这种畸形目录里（实测出现过）。
             *   现在先按「带斜杠的标准前缀」匹配，匹配不上再用 pathComponents 反推。 */
            let base = dir.standardizedFileURL.path.hasSuffix("/")
                ? dir.standardizedFileURL.path
                : dir.standardizedFileURL.path + "/"
            let fpath = f.standardizedFileURL.path
            var rel = ""
            if fpath.hasPrefix(base) {
                rel = String(fpath.dropFirst(base.count))
            } else {
                let baseCount = URL(fileURLWithPath: base).pathComponents.count
                let comps = f.pathComponents
                if comps.count > baseCount {
                    rel = comps.dropFirst(baseCount).joined(separator: "/")
                }
            }
            guard !rel.isEmpty, !rel.hasPrefix("/") else { continue }
            out.append(OldFile(rel: rel, url: f, size: Platform.fileSize(f)))
        }
        return out
    }

    /// 清掉历史 bug 留下的空目录 Documents/下载/wnloads（迁移路径计算错位产生的，里面空的）
    private static func cleanupStrayDirs(in dir: URL) {
        let fm = FileManager.default
        let stray = dir.appendingPathComponent("wnloads")
        guard fm.fileExists(atPath: stray.path) else { return }
        let contents = (try? fm.contentsOfDirectory(atPath: stray.path)) ?? ["?"]
        if contents.isEmpty {
            try? fm.removeItem(at: stray)
            log("清理遗留空目录：\(stray.path)")
        }
    }

    static func run() {
        #if os(iOS)
        let fm = FileManager.default
        let oldDir = Platform.legacyDownloadDir()
        let newDir = Platform.documentsDir().appendingPathComponent("下载")
        cleanupStrayDirs(in: newDir)

        // 0a) 清掉历史 bug 留下的空目录 Documents/下载/wnloads（迁移路径计算错位产生的，里面空的）
        let junk = newDir.appendingPathComponent("wnloads")
        if let left = try? fm.contentsOfDirectory(atPath: junk.path), left.isEmpty {
            try? fm.removeItem(at: junk)
            log("清理残留空目录 Documents/下载/wnloads")
        }

        // 0) 旧目录不存在 / 没有文件 → 无需迁移
        var oldFiles: [OldFile] = []
        if fm.fileExists(atPath: oldDir.path) {
            oldFiles = enumerateOld(oldDir)
        }
        guard !oldFiles.isEmpty else {
            log("检查：旧下载目录为空或不存在（\(oldDir.path)），无需迁移")
            return
        }
        log("开始迁移：\(oldDir.path) → \(newDir.path)，旧目录共 \(oldFiles.count) 个文件")

        // 1) 目标目录
        guard Platform.ensureDirectory(newDir) else {
            log("步骤1 失败：无法创建新下载目录 \(newDir.path)，停在这一步，旧文件全部保留")
            return
        }

        // 2) 先复制（不删任何东西）
        var copied = 0
        var skipped = 0
        var conflicts: [String] = []
        for f in oldFiles {
            let dest = newDir.appendingPathComponent(f.rel)
            let destSize = Platform.fileSize(dest)
            if destSize == f.size {          // 幂等：上次已经搬过
                skipped += 1
                continue
            }
            if destSize > 0 {                // 目标已有同名不同大小的文件 → 不覆盖，保留两个
                conflicts.append(f.rel)
                continue
            }
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try fm.copyItem(at: f.url, to: dest)
                copied += 1
            } catch {
                log("步骤2 失败：复制 \(f.rel) 出错（\(error.localizedDescription)），停在这一步，旧文件全部保留")
                return
            }
        }
        if !conflicts.isEmpty {
            log("注意：\(conflicts.count) 个同名文件在目标目录已存在且大小不同，未覆盖（保留目标文件，旧文件也不删）："
                + conflicts.prefix(5).joined(separator: "、"))
        }

        // 3) 逐文件校验大小（任何一个不一致就中止，不删任何东西）
        for f in oldFiles {
            let dest = newDir.appendingPathComponent(f.rel)
            let destSize = Platform.fileSize(dest)
            if destSize != f.size {
                log("步骤3 校验失败：\(f.rel) 大小不一致（旧 \(f.size) 字节 / 新 \(destSize) 字节），"
                    + "停在这一步，旧文件全部保留")
                return
            }
        }
        log("步骤2/3 完成：新复制 \(copied) 个、已存在跳过 \(skipped) 个、冲突跳过 \(conflicts.count) 个；"
            + "全部 \(oldFiles.count) 个文件大小校验通过")

        // 4) library.json：先备份，再改所有指向旧目录的 path
        let libURL = Platform.appSupportDir().appendingPathComponent("library.json")
        if fm.fileExists(atPath: libURL.path) {
            let bak = Platform.appSupportDir()
                .appendingPathComponent("library.json.bak-\(timestamp())")
            do {
                if fm.fileExists(atPath: bak.path) { try? fm.removeItem(at: bak) }
                try fm.copyItem(at: libURL, to: bak)
                log("步骤4：library.json 已备份为 \(bak.lastPathComponent)")
            } catch {
                log("步骤4 失败：备份 library.json 出错（\(error.localizedDescription)），停在这一步，旧文件全部保留")
                return
            }
            let changed = LibraryStore.shared.remapDownloadPrefix(from: oldDir.path, to: newDir.path)
            log("步骤4 完成：library.json 中 \(changed) 条路径已改到新目录")
        } else {
            log("步骤4 跳过：没有 library.json")
        }

        // 5) 其它记录文件（downloads.json 下载队列 / resume.json 续播）也改路径。
        //    这只是「记录指向」，失败不影响文件，也不影响迁移继续。
        for name in ["downloads.json", "resume.json"] {
            let u = Platform.appSupportDir().appendingPathComponent(name)
            guard fm.fileExists(atPath: u.path) else { continue }
            if remapJSONFile(u, from: oldDir.path, to: newDir.path) {
                log("步骤5：\(name) 里的路径已改到新目录")
            } else {
                log("步骤5：\(name) 路径改写失败（只影响记录显示，文件不受影响）")
            }
        }

        // 6) UserDefaults dl.dir
        let ud = UserDefaults.standard
        if let cur = ud.string(forKey: "dl.dir"), !cur.isEmpty {
            let curStd = URL(fileURLWithPath: cur).standardizedFileURL.path
            let oldStd = oldDir.standardizedFileURL.path
            if curStd == oldStd || curStd.hasPrefix(oldStd + "/") {
                ud.set(newDir.path, forKey: "dl.dir")
                log("步骤6：dl.dir 已从 \(cur) 改为 \(newDir.path)")
            } else {
                log("步骤6：dl.dir 指向自定义目录 \(cur)，未改动")
            }
        } else {
            log("步骤6：dl.dir 为空（默认下载目录已是 Documents/下载），无需改动")
        }

        /* 7) 旧文件**不再直接删除**（2026-11-15 01:5x 事故后改）：
         *   上一次迁移把 3 个文件复制到 Documents/下载 后删掉了旧目录，用户反馈本地曲库变成 0 首可播。
         *   现在改成「移动到回收站」：Documents/缓存/迁移回收站/<时间戳>/，任何时候都能捞回来。
         *   删/移失败只记日志，绝不阻塞，也绝不因为「新目录有副本」就 assumed 安全。 */
        let recycleRoot = Platform.cacheRootDir().appendingPathComponent("迁移回收站")
        let recycleDir = recycleRoot.appendingPathComponent(timestamp())
        var moved = 0
        var failed = 0
        for f in oldFiles {
            guard Platform.fileSize(f.url) > 0 else { continue }   // 空文件直接留着，不做判断
            let dest = recycleDir.appendingPathComponent(f.rel)
            do {
                try fm.createDirectory(at: dest.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                if fm.fileExists(atPath: dest.path) { try? fm.removeItem(at: dest) }
                try fm.moveItem(at: f.url, to: dest)     // 同一卷内是 rename，不产生第二份拷贝
                moved += 1
            } catch {
                failed += 1
                log("移到回收站失败（文件原样保留，下次启动会重试）：\(f.rel) — \(error.localizedDescription)")
            }
        }
        removeEmptyDirs(oldDir)
        let leftover = (try? fm.contentsOfDirectory(atPath: oldDir.path)) ?? []
        if leftover.isEmpty {
            try? fm.removeItem(at: oldDir)
            log("步骤7 完成：旧文件已移入回收站 \(moved) 个（失败 \(failed) 个），旧目录已空并移除；回收站在 \(recycleDir.path)")
        } else {
            log("步骤7：移入回收站 \(moved) 个（失败 \(failed) 个）；"
                + "旧目录仍有 \(leftover.count) 个项目未迁移，已保留：\(leftover.prefix(5).joined(separator: "、"))")
        }
        log("迁移完成，下载目录现在是 \(newDir.path)")
        #endif
    }

    /// 递归删掉空子目录（不动任何文件）
    private static func removeEmptyDirs(_ dir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir,
                                                      includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: []) else { return }
        for item in items {
            guard let v = try? item.resourceValues(forKeys: [.isDirectoryKey]),
                  v.isDirectory == true else { continue }
            removeEmptyDirs(item)
            if let left = try? fm.contentsOfDirectory(atPath: item.path), left.isEmpty {
                try? fm.removeItem(at: item)
            }
        }
    }

    /// JSON 文件里所有字符串值的前缀改写（old → new），原子写回。
    private static func remapJSONFile(_ url: URL, from old: String, to new: String) -> Bool {
        let fm = FileManager.default
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return false }
        let bak = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).bak-\(timestamp())")
        if fm.fileExists(atPath: bak.path) { try? fm.removeItem(at: bak) }
        guard (try? fm.copyItem(at: url, to: bak)) != nil else { return false }
        let mapped = remapAny(obj, from: old, to: new)
        guard JSONSerialization.isValidJSONObject(mapped),
              let out = try? JSONSerialization.data(withJSONObject: mapped) else { return false }
        return (try? out.write(to: url, options: .atomic)) != nil
    }

    /// 递归把字典/数组里的字符串值按前缀替换
    private static func remapAny(_ v: Any, from old: String, to new: String) -> Any {
        if let s = v as? String {
            if s == old { return new }
            if s.hasPrefix(old + "/") { return new + s.dropFirst(old.count) }
            return s
        }
        if let d = v as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, val) in d { out[k] = remapAny(val, from: old, to: new) }
            return out
        }
        if let a = v as? [Any] {
            return a.map { remapAny($0, from: old, to: new) }
        }
        return v
    }
}
