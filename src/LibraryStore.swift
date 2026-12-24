// 音乐库数据层 —— 收藏 + 歌单（本地 / 在线）
//
// UI 契约（从 am-dom.js / am-stream.js 反推）：
//   收藏
//     toggleFavorite(path)        → [String]  返回**收藏路径数组**（UI 直接 new Set(...)）
//     favorites()                 → [String]
//   本地歌单（路径列表）
//     playlistCreate(name)        → [Playlist]  名字重复时返回已有
//     playlists()                 → [Playlist]
//     playlistAdd(plId, paths, before?, dedupe?)  → [Playlist]
//     playlistRemove(plId, paths) → [Playlist]
//     playlistRename(plId, name)  → [Playlist]
//     playlistDelete(plId)        → [Playlist]
//     playlistReorder(plId, from, to)        → [Playlist]
//     playlistReorderList(ids)    → [Playlist]
//   Playlist = { id, name, paths: [String], count }
//   在线歌单（歌曲对象列表）
//     splCreate(name) / splAdd(plId, songs) / splRemove / splRename / splDelete / splList
//
// 持久化：Application Support/AnnieMac/library.json

import Foundation
import CryptoKit

/// 歌单（本地：存路径；在线：存歌曲对象）
struct LibraryPlaylist {
    let id: String
    var name: String
    var paths: [String]        // 本地歌单
    var songs: [[String: Any]] // 在线歌单
    var cover: String = ""     // 自定义封面（App 沙盒 Library/Themes 里的绝对路径）

    func toJSON() -> [String: Any] {
        ["id": id, "name": name, "paths": paths,
         "songs": songs, "cover": cover, "count": paths.count + songs.count]
    }
    /// 给本地歌单 UI 用（paths 为主；在线歌曲也算进 count，否则加进来的在线歌单在列表里会是 0 首/像没加）
    func toLocalJSON() -> [String: Any] {
        ["id": id, "name": name, "paths": paths, "cover": cover,
         "count": paths.count + songs.count, "onlineCount": songs.count]
    }
    /// ⚠️ 2026-10-22：在线歌单 UI 期望 items = [{song: {...}, provider: "..."}]
    ///   （am-stream.js 里到处是 pl.items[i].song / pl.items.map(x => x.song)）
    ///   之前只返回 songs，导致 openSplPicker 里 pl.items.length 抛异常 → 收藏弹窗打不开。
    func toSplJSON() -> [String: Any] {
        let items: [[String: Any]] = songs.map { s in
            ["song": s, "provider": (s["provider"] as? String) ?? ""]
        }
        return ["id": id, "name": name, "items": items,
                "songs": songs, "cover": cover, "count": items.count]
    }
}

/// 底层规则（2026-12-08）：每一首歌都必须能算出五类标记 —— 专辑 / 艺人 / 下载 / 播放列表 / 喜欢。
/// 后续所有分类（资料库、搜索、筛选）都只读这份 meta，不要各自去猜字段。
struct V1SongMeta {
    let id: String
    let title: String
    let artist: String
    let album: String
    let cover: String
    let albumId: String
    let artistId: String
    let downloaded: Bool      // 已下载 / 在下载登记里
    let liked: Bool           // 在「喜爱的歌曲」里
    let playlists: [String]   // 所属资料库歌单（名字）
    var inAnyPlaylist: Bool { !playlists.isEmpty }
}

final class LibraryStore {
    static let shared = LibraryStore()

    private var favPaths: [String] = []          // 收藏的本地路径
    private var favSongs: [[String: Any]] = []    // 收藏的在线歌曲
    private var tracks: [[String: Any]] = []       // 已下载的曲目（资料库）
    private var localPLs: [LibraryPlaylist] = []  // 本地歌单
    private var onlinePLs: [LibraryPlaylist] = [] // 在线歌单
    /// 歌曲身份 → 把它带进资料库的歌单 id 列表（用于「歌单删除时连带清理」）
    private var songProviders: [String: [String]] = [:]
    /// 歌曲身份 → 用户「自己动手」收藏过的（区别于被歌单带进来的）。
    /// R4 第 3 条：删歌单时这类歌必须保留，不能当孤儿删掉。
    private var manualFavs: Set<String> = []
    /// 喜爱：可包含 专辑/歌单/单曲（kind = album|playlist|song），加入喜爱默认同时进资料库
    private var favItems: [[String: Any]] = []
    /// 下载内容：可包含 专辑/歌单/单曲（下载队列的登记表）
    private var downloadEntries: [[String: Any]] = []
    /// 歌单听歌统计：歌单 id → ["plays": Int, "seconds": Double, "last": TimeInterval]
    private var playlistStats: [String: [String: Any]] = [:]
    /// 当前正在从哪个歌单播放（用于累计听歌时长）
    private var activePlaylistId: String?
    private var pendingListenSeconds: Double = 0
    private let lock = NSLock()
    private var seq = 0

    private init() {
        load()
        migrateOnlinePlaylistsIntoLocal()
    }

    // MARK: - 持久化

    private var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
            .appendingPathComponent("AnnieMac")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("library.json")
    }

    private func load() {
        guard let d = try? Data(contentsOf: fileURL),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        favPaths = (o["favorites"] as? [String]) ?? []
        favSongs = (o["favSongs"] as? [[String: Any]]) ?? []
        // ⚠️ 2026-11-13：同一路径只能有一条（历史数据里可能有重复，
        //    会让 UI 列表出现重复行 / 删除只删掉一条）。
        var seenPaths = Set<String>()
        tracks = ((o["tracks"] as? [[String: Any]]) ?? []).filter { tr in
            guard let p = tr["path"] as? String, !p.isEmpty else { return false }
            if seenPaths.contains(p) { return false }
            seenPaths.insert(p)
            return true
        }
        localPLs = decodePLs(o["localPlaylists"])
        onlinePLs = decodePLs(o["onlinePlaylists"])
        songProviders = (o["songProviders"] as? [String: [String]]) ?? [:]
        manualFavs = Set((o["manualFavs"] as? [String]) ?? [])
        // 老数据没有 manualFavs：按「收藏了但没有任何歌单带进来」反推成手动收藏
        if manualFavs.isEmpty {
            for sg in favSongs {
                let sid = Bridge.songIdentity(sg)
                if !sid.isEmpty, (songProviders[sid] ?? []).isEmpty { manualFavs.insert(sid) }
            }
        }
        favItems = (o["favItems"] as? [[String: Any]]) ?? []
        // 老数据补封面：在线歌单没有 cover 时，用第一首歌的封面顶上
        for i in localPLs.indices where localPLs[i].cover.isEmpty {
            if let c = localPLs[i].songs.first(where: { (($0["cover"] as? String) ?? "").isEmpty == false })?["cover"] as? String {
                localPLs[i].cover = c
            }
        }
        downloadEntries = (o["downloadItems"] as? [[String: Any]]) ?? []
        playlistStats = (o["playlistStats"] as? [String: [String: Any]]) ?? [:]
        seq = (o["seq"] as? Int) ?? 0
    }

    private func decodePLs(_ v: Any?) -> [LibraryPlaylist] {
        guard let arr = v as? [[String: Any]] else { return [] }
        return arr.compactMap { d in
            guard let id = d["id"] as? String, let name = d["name"] as? String else { return nil }
            return LibraryPlaylist(id: id, name: name,
                                   paths: (d["paths"] as? [String]) ?? [],
                                   songs: (d["songs"] as? [[String: Any]]) ?? [],
                                   cover: (d["cover"] as? String) ?? "")
        }
    }

    private func save() {
        let o: [String: Any] = [
            "favorites": favPaths,
            "favSongs": favSongs,
            "tracks": tracks,
            "localPlaylists": localPLs.map { $0.toJSON() },
            "onlinePlaylists": onlinePLs.map { $0.toJSON() },
            "songProviders": songProviders,
            "manualFavs": Array(manualFavs),
            "favItems": favItems,
            "downloadItems": downloadEntries,
            "playlistStats": playlistStats,
            "seq": seq,
        ]
        if let d = try? JSONSerialization.data(withJSONObject: o) {
            try? d.write(to: fileURL)
        }
    }

    private func nextId(_ prefix: String) -> String {
        seq += 1
        return "\(prefix)-\(Int(Date().timeIntervalSince1970))-\(seq)"
    }

    // MARK: - 音乐库快照（getLibrary）
    //
    // UI（player.js:57）启动时调 getLibrary() 拿到整个库对象，从中读：
    //   favorites / tracks / folders / metaCache / volume / backend / ui ...
    // 我们目前只支持「在线音乐」，不扫描本地文件夹，所以 tracks/folders 为空，
    // 但 favorites 必须返回，否则「喜爱歌曲」界面永远是空的。
    func librarySnapshot() -> [String: Any] {
        // ⚠️ 2026-11-08 修复：folders / ui 之前写死为空 →
        //    侧栏文件夹入口失效、设置中心「保存了但重启不恢复」。
        let folders = LibraryScanner.shared.folders
        let savedUI = (Settings.shared.get()["ui"] as? [String: Any]) ?? [:]
        lock.lock(); defer { lock.unlock() }
        // ⚠️ 2026-10-24：旧版本入库的曲目没有 dir 字段（前端会崩），
        //   返回快照时统一补齐（只改返回值，不改磁盘数据）。
        let fixedTracks: [[String: Any]] = tracks.map { tr in
            var m = tr
            if (m["dir"] as? String) == nil, let p = m["path"] as? String {
                m["dir"] = (p as NSString).deletingLastPathComponent
            }
            // ⚠️ 2026-11-13：给网页一个明确的失效标记（文件已不存在的记录不删，
            //    只标 missing，网页侧过滤/置灰；下次文件回来会被补登记清掉）。
            if (m["missing"] as? Bool) == nil { m["missing"] = false }
            return m
        }
        return [
            "favorites": favPaths,
            "tracks": fixedTracks,
            "folders": folders,
            "metaCache": [:] as [String: Any],
            "volume": 0.8,
            "backend": "avplayer",
            "ui": savedUI,
            "_pendingMigration": false,
            "_pendingRescan": false,
            "_pendingReconcile": LibraryScanner.shared.reconcilePending,
        ]
    }

    // MARK: - 资料库曲目（下载完成后入库）

    /// 把下载好的文件加入资料库。已存在同 path 则更新。
    /// track 结构（与 UI 期望一致）：
    ///   {path, name, title, artist, album, dur, size, addedAt}
    func addTrack(_ d: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        guard let path = d["path"] as? String, !path.isEmpty else { return }
        // ⚠️ 2026-10-24 修复「FB2K 曲目列表空白」：
        //   前端 tagOf() 用 t.dir 推导艺术家/专辑，缺 dir 会抛 TypeError
        //   → 整个列表渲染中断。必须在入库时就带上 dir（文件所在目录）。
        let dir = (path as NSString).deletingLastPathComponent
        var info: [String: Any] = [
            "path": path,
            "name": d["name"] ?? "",
            "title": d["title"] ?? d["name"] ?? "",
            "artist": d["artist"] ?? "",
            "album": d["album"] ?? "",
            "dur": d["dur"] ?? 0,
            "size": d["size"] ?? 0,
            "addedAt": Int(Date().timeIntervalSince1970),
            "provider": d["provider"] ?? "",
            "dir": dir,
        ]
        if let i = tracks.firstIndex(where: { ($0["path"] as? String) == path }) {
            tracks[i] = info
        } else {
            tracks.append(info)
        }
        save()
    }

    /// 移除资料库曲目（不删文件）
    func removeTrack(path: String) {
        lock.lock(); defer { lock.unlock() }
        tracks.removeAll { ($0["path"] as? String) == path }
        save()
    }

    // MARK: - 磁盘补登记（2026-11-13）
    //
    // 背景：iOS 重装 / 换容器后，Application Support 里的 library.json 记的是
    //       旧容器的绝对路径，下载目录里的文件一条都不在库里 → 「已下载」页全空。
    // 这里只做两件事，绝不删用户的文件：
    //   1) 把下载目录里「路径不在库里」的音频补进曲库（同 path 不会重复）
    //   2) 把库里「文件已不存在」的记录标 missing=true（不删除记录）

    /// 一次性批量补登记：同一路径只保留一条，全部写完只落盘一次。
    /// - Returns: 新增条数（已存在的路径会被更新，不计数）
    @discardableResult
    func addTracks(_ list: [[String: Any]]) -> Int {
        guard !list.isEmpty else { return 0 }
        lock.lock(); defer { lock.unlock() }
        var added = 0
        var changed = false
        for d in list {
            guard let path = d["path"] as? String, !path.isEmpty else { continue }
            let dir = (path as NSString).deletingLastPathComponent
            var info: [String: Any] = [
                "path": path,
                "name": d["name"] ?? "",
                "title": d["title"] ?? d["name"] ?? "",
                "artist": d["artist"] ?? "",
                "album": d["album"] ?? "",
                "dur": d["dur"] ?? 0,
                "size": d["size"] ?? 0,
                "addedAt": d["addedAt"] ?? Int(Date().timeIntervalSince1970),
                "provider": d["provider"] ?? "local",
                "dir": dir,
                "missing": false,
            ]
            if let l = d["lrc"] as? String, !l.isEmpty { info["lrc"] = l }
            if let c = d["coverPath"] as? String, !c.isEmpty { info["coverPath"] = c }

            if let i = tracks.firstIndex(where: { ($0["path"] as? String) == path }) {
                // 已存在：合并而不是覆盖（保住库里已有的标题/专辑等人工信息）
                tracks[i]["missing"] = false
                for k in ["title", "artist", "album", "lrc", "coverPath"] {
                    if let v = info[k] as? String, !v.isEmpty,
                       ((tracks[i][k] as? String) ?? "").isEmpty {
                        tracks[i][k] = v
                    }
                }
                if ((tracks[i]["size"] as? Int64) ?? 0) == 0 { tracks[i]["size"] = info["size"] }
                changed = true
            } else {
                tracks.append(info)
                added += 1
                changed = true
            }
        }
        if changed { save() }
        return added
    }

    /// 当前库里所有路径（补登记前查重、扫完对账用）
    func allTrackPaths() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return tracks.compactMap { $0["path"] as? String }
    }

    /// 本次补登记时新发现的路径集合（受锁保护的快照）
    func existingPathSet() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(tracks.compactMap { $0["path"] as? String })
    }

    private func int64(_ v: Any?) -> Int64 {
        if let n = v as? NSNumber { return n.int64Value }
        if let i = v as? Int { return Int64(i) }
        return 0
    }

    /// 容器 UUID 变了（重装/升级）时，把「同名同大小、文件已不存在」的旧记录
    /// 直接接到新路径上 —— 这样收藏 / 歌单里按路径存的引用不会失效，
    /// 也不会因为换个容器就在库里多出一份重复曲目。
    /// - Returns: 是否成功重接
    @discardableResult
    func relinkMissing(name: String, size: Int64, newPath: String) -> Bool {
        guard !name.isEmpty, size > 0, !newPath.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard !tracks.contains(where: { ($0["path"] as? String) == newPath }) else { return false }
        guard let i = tracks.firstIndex(where: { tr in
            let p = (tr["path"] as? String) ?? ""
            guard p != newPath, ((tr["missing"] as? Bool) ?? false) else { return false }
            guard ((tr["name"] as? String) ?? "") == name else { return false }
            return int64(tr["size"]) == size
        }) else { return false }
        let old = (tracks[i]["path"] as? String) ?? ""
        tracks[i]["path"] = newPath
        tracks[i]["dir"] = (newPath as NSString).deletingLastPathComponent
        tracks[i]["missing"] = false
        if !old.isEmpty, old != newPath {
            for j in favPaths.indices where favPaths[j] == old { favPaths[j] = newPath }
            for j in localPLs.indices {
                localPLs[j].paths = localPLs[j].paths.map { $0 == old ? newPath : $0 }
            }
            for j in favSongs.indices where (favSongs[j]["path"] as? String) == old {
                favSongs[j]["path"] = newPath
            }
        }
        save()
        return true
    }

    /// 标记 / 取消标记「文件已不存在」。只改标志位，不删记录、不碰磁盘文件。
    /// - Returns: 状态真正发生变化的条数
    @discardableResult
    func setMissing(paths: Set<String>, missing: Bool) -> Int {
        guard !paths.isEmpty else { return 0 }
        lock.lock(); defer { lock.unlock() }
        var changed = 0
        for i in tracks.indices {
            guard let p = tracks[i]["path"] as? String, paths.contains(p) else { continue }
            let cur = (tracks[i]["missing"] as? Bool) ?? false
            if cur != missing {
                tracks[i]["missing"] = missing
                changed += 1
            }
        }
        if changed > 0 { save() }
        return changed
    }

    /// 按路径查一条记录（补登记日志用）
    func track(path: String) -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        return tracks.first { ($0["path"] as? String) == path }
    }

    /// 更新曲目元信息（在线匹配后回填专辑/歌手/标题）
    func updateTrackMeta(path: String, title: String?, artist: String?, album: String?) {
        lock.lock(); defer { lock.unlock() }
        guard let i = tracks.firstIndex(where: { ($0["path"] as? String) == path }) else { return }
        if let v = title, !v.isEmpty { tracks[i]["title"] = v; tracks[i]["name"] = v }
        if let v = artist, !v.isEmpty { tracks[i]["artist"] = v }
        if let v = album, !v.isEmpty { tracks[i]["album"] = v }
        save()
    }

    /// 从所有歌单中移除指定路径（删除/隐藏歌曲时调用，避免歌单里留下死引用）
    func purgeFromPlaylists(paths: [String]) {
        lock.lock(); defer { lock.unlock() }
        guard !paths.isEmpty else { return }
        var changed = false
        for i in localPLs.indices {
            let before = localPLs[i].paths.count
            localPLs[i].paths.removeAll { paths.contains($0) }
            if localPLs[i].paths.count != before { changed = true }
        }
        if changed { save() }
    }

    /// 全部已下载曲目（只读快照，供搜索页「我的」使用）
    func tracksSnapshot() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return tracks
    }

    func trackCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return tracks.count
    }

    // MARK: - 清空（已下载歌曲 / 资料库）

    /// 删除本地文件（音频 + 同目录同名 .lrc/.txt/.jpg/.png）
    private func deleteFilesFor(paths: [String]) {
        let fm = FileManager.default
        for p in paths {
            let base = URL(fileURLWithPath: p).deletingPathExtension()
            for ext in ["", "lrc", "LRC", "txt", "jpg", "jpeg", "png"] {
                let target = ext.isEmpty ? p : base.appendingPathExtension(ext).path
                try? fm.removeItem(atPath: target)
            }
        }
    }

    /// 清空已下载歌曲：本地文件 + tracks + 下载登记（ge 单/专辑/歌单）+ 指向已删文件的收藏路径
    @discardableResult
    func clearDownloadedSongs() -> Int {
        lock.lock()
        let paths = tracks.compactMap { $0["path"] as? String }
        let n = paths.count
        deleteFilesFor(paths: paths)
        let set = Set(paths)
        tracks.removeAll()
        downloadEntries.removeAll()
        favPaths.removeAll { set.contains($0) || !FileManager.default.fileExists(atPath: $0) }
        playlistStats.removeAll()
        lock.unlock()
        save()
        return n
    }

    /// 从已下载歌曲里删除指定歌曲（文件 + 曲库记录 + 指向它的收藏路径）
    @discardableResult
    func removeDownloadedSongs(_ songs: [[String: Any]]) -> Int {
        lock.lock()
        var paths: [String] = []
        let keys = Set(songs.map { Self.matchKey($0) }.filter { !$0.isEmpty })
        for s in songs {
            if let p = s["path"] as? String, !p.isEmpty { paths.append(p); continue }
            let k = Self.matchKey(s)
            if !k.isEmpty, let t = tracks.first(where: { Self.matchKey($0) == k }),
               let p = t["path"] as? String, !p.isEmpty { paths.append(p) }
        }
        for t in tracks where keys.contains(Self.matchKey(t)) {
            if let p = t["path"] as? String, !p.isEmpty { paths.append(p) }
        }
        let set = Set(paths)
        let n = tracks.filter { set.contains(($0["path"] as? String) ?? "") }.count
        deleteFilesFor(paths: Array(set))
        tracks.removeAll { set.contains(($0["path"] as? String) ?? "") }
        favPaths.removeAll { set.contains($0) }
        lock.unlock()
        save()
        return n
    }

    /// 清空资料库：歌曲 / 已下载文件 / 收藏 / 歌单 / 下载登记 / 听歌统计 全部清掉
    func clearAllLibrary() {
        lock.lock()
        deleteFilesFor(paths: tracks.compactMap { $0["path"] as? String })
        favPaths = []
        favSongs = []
        tracks = []
        localPLs = []
        onlinePLs = []
        songProviders = [:]
        manualFavs = []
        favItems = []
        downloadEntries = []
        playlistStats = [:]
        activePlaylistId = nil
        pendingListenSeconds = 0
        lock.unlock()
        save()
    }

    // MARK: - 收藏

    /// toggleFavorite(path) → [String] 收藏路径数组
    /// 也支持传入在线歌曲对象 {song: {...}} 或 {path, name, artist...}
    /// 每首歌的五类标记（唯一入口）
    // MARK: - 歌单听歌统计

    /// 从某张歌单开始播放：次数 +1，并把它设为当前的统计目标
    func startPlaylistPlay(_ playlistId: String) {
        guard !playlistId.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var st = playlistStats[playlistId] ?? [:]
        st["plays"] = ((st["plays"] as? Int) ?? 0) + 1
        st["last"] = Date().timeIntervalSince1970
        if st["seconds"] == nil { st["seconds"] = 0.0 }
        playlistStats[playlistId] = st
        activePlaylistId = playlistId
        save()
    }

    /// 播放过程中累计「真正听了多久」（由播放器每帧喂进来）
    func tickPlaylistListening(_ delta: Double) {
        guard delta > 0, delta < 5 else { return }          // 跳转/seek 造成的跳变不算
        lock.lock(); defer { lock.unlock() }
        guard let id = activePlaylistId else { return }
        pendingListenSeconds += delta
        guard pendingListenSeconds >= 10 else { return }    // 每 10 秒落一次盘
        var st = playlistStats[id] ?? [:]
        st["plays"] = (st["plays"] as? Int) ?? 0
        st["seconds"] = ((st["seconds"] as? Double) ?? 0) + pendingListenSeconds
        st["last"] = Date().timeIntervalSince1970
        playlistStats[id] = st
        pendingListenSeconds = 0
        save()
    }

    /// 停止统计（离开歌单 / 换队列）
    func endPlaylistListening() {
        lock.lock(); defer { lock.unlock() }
        flushPendingLocked()
        activePlaylistId = nil
    }

    private func flushPendingLocked() {
        guard pendingListenSeconds > 0, let id = activePlaylistId else { pendingListenSeconds = 0; return }
        var st = playlistStats[id] ?? [:]
        st["plays"] = (st["plays"] as? Int) ?? 0
        st["seconds"] = ((st["seconds"] as? Double) ?? 0) + pendingListenSeconds
        playlistStats[id] = st
        pendingListenSeconds = 0
        save()
    }

    /// 读统计（次数 / 秒）
    func playlistStat(_ playlistId: String) -> (plays: Int, seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        let st = playlistStats[playlistId] ?? [:]
        return ((st["plays"] as? Int) ?? 0, (st["seconds"] as? Double) ?? 0)
    }

    /// 歌曲「标题|歌手」归一化 key：已下载的曲目入库时只有 path/title/artist，
    /// 没有 hash，所以光靠 songIdentity 匹配不到，必须再按标题+歌手兜一层
    static func matchKey(_ s: [String: Any]) -> String {
        func norm(_ v: Any?) -> String {
            ((v as? String) ?? "")
                .lowercased()
                .replacingOccurrences(of: " ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let t = norm(s["title"] ?? s["name"])
        let a = norm(s["artist"] ?? s["singer"])
        return t.isEmpty ? "" : t + "|" + a
    }

    /// 这首歌是否已下载（hash 对得上、或标题+歌手对得上、或在下载登记里）
    func isDownloadedSong(_ song: [String: Any]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return isDownloadedSongLocked(song)
    }

    /// 已经持有 lock 时用的版本（NSLock 不可重入，meta(for:) 里必须走这个）
    private func isDownloadedSongLocked(_ song: [String: Any]) -> Bool {
        let sid = Bridge.songIdentity(song)
        let key = Self.matchKey(song)
        if !sid.isEmpty, tracks.contains(where: { Bridge.songIdentity($0) == sid }) { return true }
        if !key.isEmpty, tracks.contains(where: { Self.matchKey($0) == key }) { return true }
        if !sid.isEmpty, downloadEntries.contains(where: {
            (($0["kind"] as? String) ?? "") == "song" && (($0["id"] as? String) ?? "") == sid
        }) { return true }
        return false
    }

    func meta(for song: [String: Any]) -> V1SongMeta {
        let sid = Bridge.songIdentity(song)
        lock.lock()
        let liked = favSongs.contains { Bridge.songIdentity($0) == sid }
        let inPLs = localPLs.filter { $0.songs.contains { Bridge.songIdentity($0) == sid } }.map { $0.name }
        let downloaded = isDownloadedSongLocked(song)
        lock.unlock()
        func str(_ a: String, _ b: String) -> String {
            let x = (song[a] as? String) ?? ""
            return x.isEmpty ? ((song[b] as? String) ?? "") : x
        }
        return V1SongMeta(id: sid,
                          title: str("title", "name"),
                          artist: str("artist", "singer"),
                          album: str("album", "albumName"),
                          cover: str("cover", "img"),
                          albumId: str("albumId", "album_id"),
                          artistId: str("artistId", "singerId"),
                          downloaded: downloaded,
                          liked: liked,
                          playlists: inPLs)
    }

    /// 资料库里的全部歌曲：收藏 + 所有资料库歌单里的歌 + 已下载曲目（按身份去重）    /// 资料库里的全部歌曲：收藏 + 所有资料库歌单里的歌 + 已下载曲目（按身份去重）
    func librarySongs() -> [[String: Any]] {
        lock.lock()
        var out: [[String: Any]] = []
        var seen = Set<String>()
        // 去重键：有 songIdentity 用它；下载入库的曲目没有 id/hash → 用 标题|歌手，再不行用 path。
        // （以前直接拿 songIdentity，空串会把第 2 首以后的下载曲目全当重复丢掉 → “已下载”页只剩 1 首）
        func dedupeKey(_ s: [String: Any]) -> String {
            let sid = Bridge.songIdentity(s)
            if !sid.isEmpty { return "id:" + sid }
            let mk = Self.matchKey(s)
            if !mk.isEmpty { return "mk:" + mk }
            let path = (s["path"] as? String) ?? ""
            return path.isEmpty ? "" : "path:" + path
        }
        for s in favSongs {
            let k = dedupeKey(s)
            if !k.isEmpty, seen.insert(k).inserted { out.append(s) }
        }
        for pl in localPLs {
            for s in pl.songs {
                let k = dedupeKey(s)
                if !k.isEmpty, seen.insert(k).inserted { out.append(s) }
            }
        }
        let downloaded = tracks
        lock.unlock()
        for s in downloaded {
            let k = dedupeKey(s)
            if !k.isEmpty, seen.insert(k).inserted { out.append(s) }
        }
        return out
    }

    // MARK: 已下载歌曲的本地文件（播放/歌词/封面优先用本地）

    /// 已下载的本地音频路径（有 songIdentity 用它，否则 标题|歌手；文件必须存在）
    func downloadedPath(for song: [String: Any]) -> String? {
        lock.lock(); defer { lock.unlock() }
        let sid = Bridge.songIdentity(song)
        let key = Self.matchKey(song)
        for tr in tracks {
            let p = (tr["path"] as? String) ?? ""
            if p.isEmpty || !FileManager.default.fileExists(atPath: p) { continue }
            if !sid.isEmpty, Bridge.songIdentity(tr) == sid { return p }
            if !key.isEmpty, Self.matchKey(tr) == key { return p }
        }
        return nil
    }

    /// 已下载歌曲的旁挂 .lrc 文本（同目录同名 .lrc）
    func downloadedLyrics(for song: [String: Any]) -> String? {
        guard let p = downloadedPath(for: song) else { return nil }
        let lrcURL = URL(fileURLWithPath: p).deletingPathExtension().appendingPathExtension("lrc")
        if let t = try? String(contentsOf: lrcURL, encoding: .utf8), !t.isEmpty { return t }
        if let data = try? Data(contentsOf: lrcURL) {
            let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            if let t = String(data: data, encoding: .utf16) ?? String(data: data, encoding: gb), !t.isEmpty { return t }
        }
        return nil
    }

    /// 已下载歌曲的旁挂封面图路径（同目录同名 .jpg / .png）
    func downloadedCoverPath(for song: [String: Any]) -> String? {
        guard let p = downloadedPath(for: song) else { return nil }
        let base = URL(fileURLWithPath: p).deletingPathExtension()
        for ext in ["jpg", "jpeg", "png"] {
            let c = base.appendingPathExtension(ext).path
            if FileManager.default.fileExists(atPath: c) { return c }
        }
        return nil
    }

    /// 把一批歌加进「喜爱的歌曲」（去重）
    @discardableResult
    func addSongsToFavorites(_ songs: [[String: Any]]) -> Int {
        lock.lock(); defer { lock.unlock() }
        var added = 0
        for s in songs {
            let sid = Bridge.songIdentity(s)
            guard !sid.isEmpty else { continue }
            if !favSongs.contains(where: { Bridge.songIdentity($0) == sid }) {
                favSongs.append(s); added += 1
                manualFavs.insert(sid)
            }
        }
        if added > 0 { save() }
        return added
    }

    /// 从「喜爱的歌曲」里移除一首
    @discardableResult
    func removeSongFromFavorites(_ song: [String: Any]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let sid = Bridge.songIdentity(song)
        let key = Self.matchKey(song)
        guard !sid.isEmpty || !key.isEmpty else { return false }
        let before = favSongs.count
        // hash 对得上 或 标题+歌手对得上都算同一首（在线歌很多没 hash）
        favSongs.removeAll {
            (!sid.isEmpty && Bridge.songIdentity($0) == sid) || (!key.isEmpty && Self.matchKey($0) == key)
        }
        if !sid.isEmpty { manualFavs.remove(sid) }
        if favSongs.count != before { save(); return true }
        return false
    }

    // MARK: - 喜爱（可含 专辑/歌单/单曲；加入喜爱默认同时进资料库）

    static func itemKey(kind: String, id: String) -> String { "\(kind):\(id)" }

    func containsFavoriteItem(kind: String, id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let k = Self.itemKey(kind: kind, id: id)
        return favItems.contains { LibraryStore.itemKey(kind: ($0["kind"] as? String) ?? "",
                                                        id: ($0["id"] as? String) ?? "") == k }
    }

    /// 加入/移除喜爱。加入时自动进资料库（专辑/歌单会建库条目，单曲会进收藏）
    @discardableResult
    func toggleFavoriteItem(kind: String, id: String, title: String, subtitle: String,
                            artwork: String) -> Bool {
        lock.lock()
        let key = Self.itemKey(kind: kind, id: id)
        let existing = favItems.firstIndex { LibraryStore.itemKey(kind: ($0["kind"] as? String) ?? "",
                                                                  id: ($0["id"] as? String) ?? "") == key }
        let nowOn: Bool
        if let i = existing {
            favItems.remove(at: i)
            nowOn = false
        } else {
            favItems.append(["kind": kind, "id": id, "title": title,
                             "subtitle": subtitle, "artwork": artwork])
            nowOn = true
        }
        save()
        lock.unlock()
        return nowOn
    }

    func favoriteItems() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return favItems
    }

    // MARK: - 下载内容（专辑/歌单/单曲的登记表）

    func addDownloadItem(kind: String, id: String, title: String, subtitle: String, artwork: String) {
        lock.lock(); defer { lock.unlock() }
        let key = Self.itemKey(kind: kind, id: id)
        guard !downloadEntries.contains(where: { LibraryStore.itemKey(kind: ($0["kind"] as? String) ?? "",
                                                                       id: ($0["id"] as? String) ?? "") == key }) else { return }
        downloadEntries.append(["kind": kind, "id": id, "title": title,
                                "subtitle": subtitle, "artwork": artwork])
        save()
    }

    func downloadRegistry() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return downloadEntries
    }

    /// 歌单加入资料库：同远程 id 已存在就把歌曲并进去，否则新建一个本地歌单
    @discardableResult
    func addPlaylist(remoteId: String, name: String, songs: [[String: Any]],
                     cover: String = "") -> (plId: String, added: Int, existed: Bool) {
        lock.lock(); defer { lock.unlock() }
        let key = remoteId.isEmpty ? name : remoteId
        func adoptSongs(_ list: [[String: Any]]) {
            for sg in list {
                let sid = Bridge.songIdentity(sg)
                guard !sid.isEmpty else { continue }
                if !favSongs.contains(where: { Bridge.songIdentity($0) == sid }) {
                    favSongs.append(sg)
                    if songProviders[sid] == nil { songProviders[sid] = [] }
                }
                if var arr = songProviders[sid], !arr.contains(key) {
                    arr.append(key)
                    songProviders[sid] = arr
                }
            }
        }
        let autoCover: String = {
            if !cover.isEmpty { return cover }
            for sg in songs {
                if let c = sg["cover"] as? String, !c.isEmpty { return c }
            }
            return ""
        }()
        if let i = localPLs.firstIndex(where: { $0.id == key }) {
            let before = localPLs[i].songs.count
            for sg in songs where !localPLs[i].songs.contains(where: { Bridge.songIdentity($0) == Bridge.songIdentity(sg) }) {
                localPLs[i].songs.append(sg)
            }
            if !autoCover.isEmpty { localPLs[i].cover = autoCover }
            adoptSongs(songs)
            save()
            return (localPLs[i].id, localPLs[i].songs.count - before, true)
        }
        let pl = LibraryPlaylist(id: key, name: name, paths: [], songs: songs, cover: autoCover)
        localPLs.append(pl)
        adoptSongs(songs)
        save()
        return (pl.id, songs.count, false)
    }

    @discardableResult
    func removePlaylist(remoteId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let i = localPLs.firstIndex(where: { $0.id == remoteId }) else { return false }
        let gone = localPLs[i]
        let stillInOtherPLs = localPLs.enumerated()
            .filter { $0.offset != i }
            .flatMap { $0.element.songs.map { Bridge.songIdentity($0) } }
        localPLs.remove(at: i)
        // 只由这张歌单带进来的歌，跟着一起从资料库移除；其他歌单里也有的 / 用户自己收藏的保留
        for sg in gone.songs {
            let sid = Bridge.songIdentity(sg)
            guard !sid.isEmpty else { continue }
            guard var prov = songProviders[sid], prov.contains(remoteId) else { continue }
            prov.removeAll { $0 == remoteId }
            songProviders[sid] = prov.isEmpty ? nil : prov
            // R4-3：只有「仅由这张歌单带进来、且用户没亲手收藏过、其他歌单也没有」的才算孤儿
            if prov.isEmpty && !stillInOtherPLs.contains(sid) && !manualFavs.contains(sid) {
                favSongs.removeAll { Bridge.songIdentity($0) == sid }
            }
        }
        save()
        return true
    }

    /// 把单曲移出资料库：连带它所在的资料库歌单一起移除，歌单里其他歌不受影响
    @discardableResult
    func removeSongFromLibrary(_ song: [String: Any]) -> String? {
        let sid = Bridge.songIdentity(song)
        guard !sid.isEmpty else { return nil }
        var cascaded: String?
        lock.lock()
        if let pl = localPLs.first(where: { $0.songs.contains { Bridge.songIdentity($0) == sid } }) {
            cascaded = pl.id
        }
        favSongs.removeAll { Bridge.songIdentity($0) == sid }
        manualFavs.remove(sid)
        songProviders[sid] = nil
        let toRemove = cascaded
        if let id = toRemove, let i = localPLs.firstIndex(where: { $0.id == id }) {
            localPLs.remove(at: i)
        }
        save()
        lock.unlock()
        return cascaded
    }

    func containsPlaylist(remoteId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return localPLs.contains { $0.id == remoteId }
    }

    func toggleFavorite(_ arg: Any?) -> [String] {
        lock.lock(); defer { lock.unlock() }
        if let s = arg as? String, !s.isEmpty {
            if let i = favPaths.firstIndex(of: s) {
                favPaths.remove(at: i)
            } else {
                favPaths.append(s)
            }
        } else if let d = arg as? [String: Any] {
            let path = (d["path"] as? String) ?? ""
            let song = (d["song"] as? [String: Any]) ?? d
            let sid = Bridge.songIdentity(song)
            if !path.isEmpty {
                if let i = favPaths.firstIndex(of: path) { favPaths.remove(at: i) }
                else { favPaths.append(path) }
            } else if !sid.isEmpty {
                if let i = favSongs.firstIndex(where: { Bridge.songIdentity($0) == sid }) {
                    favSongs.remove(at: i)
                    manualFavs.remove(sid)
                } else {
                    favSongs.append(song)
                    manualFavs.insert(sid)
                }
            }
        }
        save()
        return favPaths
    }

    func favorites() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return favPaths
    }

    func favoriteSongs() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return favSongs
    }

    // MARK: - 本地歌单

    /// 2026-11-12：本地歌单 / 在线歌单统一 —— 把历史上分开的在线歌单并入本地歌单。
    /// 只在启动时跑一次（onlinePLs 清空后自然不再执行）。
    func migrateOnlinePlaylistsIntoLocal() {
        lock.lock()
        guard !onlinePLs.isEmpty else { lock.unlock(); return }
        for op in onlinePLs {
            if let i = localPLs.firstIndex(where: { $0.name == op.name }) {
                for s in op.songs {
                    let sid = Bridge.songIdentity(s)
                    if !sid.isEmpty, localPLs[i].songs.contains(where: { Bridge.songIdentity($0) == sid }) { continue }
                    localPLs[i].songs.append(s)
                }
                for p in op.paths where !localPLs[i].paths.contains(p) {
                    localPLs[i].paths.append(p)
                }
            } else {
                localPLs.append(LibraryPlaylist(id: op.id, name: op.name,
                                                paths: op.paths, songs: op.songs))
            }
        }
        let merged = onlinePLs.count
        onlinePLs.removeAll()
        save()
        lock.unlock()
        fputs("[LIB] 已把 \(merged) 个在线歌单并入本地歌单（统一歌单体系）\n", stderr)
    }

    func playlistCreate(_ name: String) -> [[String: Any]] {
        lock.lock()
        let trim = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trim.isEmpty ? "新建歌单" : trim
        // 同名已存在 → 直接返回（UI 期望这样）
        if !localPLs.contains(where: { $0.name == finalName }) {
            localPLs.append(LibraryPlaylist(id: nextId("pl"), name: finalName,
                                            paths: [], songs: []))
            save()
        }
        let snap = localPLs.map { $0.toLocalJSON() }
        lock.unlock()
        return snap
    }

    func playlists() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return localPLs.map { $0.toLocalJSON() }
    }

    /// playlistAdd(plId, paths, beforePath?, dedupe?)
    func playlistAdd(plId: String, paths: [String], before: String? = nil,
                     dedupe: Bool = false) -> [[String: Any]] {
        lock.lock()
        if let i = localPLs.firstIndex(where: { $0.id == plId }) {
            var cur = localPLs[i].paths
            var toAdd = paths
            if dedupe { toAdd = toAdd.filter { !cur.contains($0) } }
            if let b = before, let bi = cur.firstIndex(of: b) {
                cur.insert(contentsOf: toAdd, at: bi)
            } else {
                cur.append(contentsOf: toAdd)
            }
            localPLs[i].paths = cur
            save()
        }
        let snap = localPLs.map { $0.toLocalJSON() }
        lock.unlock()
        return snap
    }

    /// 2026-11-12：本地歌单 / 在线歌单互通 —— 任意歌单都能同时存本地文件和在线歌。
    /// payload: { id, paths: [String], songs: [[String:Any]] }
    func playlistAddMixed(plId: String, paths: [String], songs: [[String: Any]]) -> [String: Any] {
        lock.lock()
        var addedPaths = 0, addedSongs = 0
        if let li = localPLs.firstIndex(where: { $0.id == plId }) {
            for p in paths where !localPLs[li].paths.contains(p) {
                localPLs[li].paths.append(p); addedPaths += 1
            }
            for s in songs {
                let sid = Bridge.songIdentity(s)
                if !sid.isEmpty, localPLs[li].songs.contains(where: { Bridge.songIdentity($0) == sid }) { continue }
                localPLs[li].songs.append(s); addedSongs += 1
            }
        } else if let oi = onlinePLs.firstIndex(where: { $0.id == plId }) {
            for p in paths where !onlinePLs[oi].paths.contains(p) {
                onlinePLs[oi].paths.append(p); addedPaths += 1
            }
            for s in songs {
                let sid = Bridge.songIdentity(s)
                if !sid.isEmpty, onlinePLs[oi].songs.contains(where: { Bridge.songIdentity($0) == sid }) { continue }
                onlinePLs[oi].songs.append(s); addedSongs += 1
            }
        }
        save()
        lock.unlock()
        return ["ok": true, "addedPaths": addedPaths, "addedSongs": addedSongs]
    }

    /// 完整歌单（含在线歌曲对象），给手机端统一歌单用
    func playlistsFull() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return localPLs.map { $0.toJSON() }
    }

    func playlistRemove(plId: String, paths: [String]) -> [[String: Any]] {
        lock.lock()
        if let i = localPLs.firstIndex(where: { $0.id == plId }) {
            localPLs[i].paths.removeAll { paths.contains($0) }
            save()
        }
        let snap = localPLs.map { $0.toLocalJSON() }
        lock.unlock()
        return snap
    }

    /// 从本地歌单里移除在线歌曲（按 songIdentity 匹配对象数组 songs）
    /// 返回 {ok:true, removed:N}；歌单不存在返回 {ok:false, error}
    func playlistRemoveSongs(plId: String, songIds: [String]) -> [String: Any] {
        let ids = Set(songIds.filter { !$0.isEmpty })
        guard !ids.isEmpty else { return ["ok": false, "error": "没有要移除的歌曲 id"] }
        lock.lock()
        guard let i = localPLs.firstIndex(where: { $0.id == plId }) else {
            lock.unlock()
            return ["ok": false, "error": "歌单不存在：\(plId)"]
        }
        let before = localPLs[i].songs.count
        localPLs[i].songs.removeAll { s in
            let sid = Bridge.songIdentity(s)
            return !sid.isEmpty && ids.contains(sid)
        }
        let removed = before - localPLs[i].songs.count
        save()
        lock.unlock()
        return ["ok": true, "removed": removed]
    }

    /// 设置歌单自定义封面（传空字符串 = 清除封面）
    /// 返回 {ok:true} 或 {ok:false, error}
    func playlistSetCover(plId: String, cover: String) -> [String: Any] {
        lock.lock()
        guard let i = localPLs.firstIndex(where: { $0.id == plId }) else {
            lock.unlock()
            return ["ok": false, "error": "歌单不存在：\(plId)"]
        }
        localPLs[i].cover = cover
        save()
        lock.unlock()
        return ["ok": true]
    }

    /// 2026-11-15：把一张网络封面（专辑封面）下载到本地并设为歌单封面。
    /// 专辑页的「＋ 存为播放列表」要求「播放列表用专辑封面和专辑名」，而歌单封面字段只认本地路径。
    func playlistSetCoverFromURL(plId: String, urlString: String) async -> [String: Any] {
        /* ⚠️ 2026-11-16：酷狗封面是 http://imge.kugou.com/…，URLSession 的 ATS 会直接 -1022，
         *   所以统一升级成 https（该域名支持 https）。 */
        var fixed = urlString
        if fixed.hasPrefix("http://") { fixed = "https://" + fixed.dropFirst(7) }
        guard let u = URL(string: fixed), !fixed.isEmpty else {
            return ["ok": false, "error": "封面地址无效"]
        }
        var req = URLRequest(url: u)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200, data.count > 512 else {
            return ["ok": false, "error": "封面下载失败"]
        }
        let dir = Platform.documentsDir().appendingPathComponent("歌单封面")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 2026-12-20：内容寻址命名（同 FrontAM）：文件名是图片字节的 SHA256，同一张图只存一份；
        // 旧歌单封面还是 <id>.jpg 绝对路径，照旧能读（主色缓存也能从 <hex64>.image 反解哈希）
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let dest = dir.appendingPathComponent("\(digest).image")
        guard (try? data.write(to: dest, options: .atomic)) != nil else {
            return ["ok": false, "error": "封面写入失败"]
        }
        fputs("[PL] 歌单封面已下载 \(dest.path) \(data.count) 字节\n", stderr)
        /* ⚠️ 2026-11-16：这里原来只下载、忘了真正写进歌单 → playlistsFull 里 cover 还是空的。 */
        let setResult = playlistSetCover(plId: plId, cover: dest.path)
        guard (setResult["ok"] as? Bool) == true else { return setResult }
        return ["ok": true, "cover": dest.path, "bytes": data.count]
    }

    func playlistRename(plId: String, name: String) -> [[String: Any]] {
        lock.lock()
        let trim = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trim.isEmpty, let i = localPLs.firstIndex(where: { $0.id == plId }) {
            localPLs[i].name = trim
            save()
        }
        let snap = localPLs.map { $0.toLocalJSON() }
        lock.unlock()
        return snap
    }

    func playlistDelete(plId: String) -> [[String: Any]] {
        lock.lock()
        localPLs.removeAll { $0.id == plId }
        save()
        let snap = localPLs.map { $0.toLocalJSON() }
        lock.unlock()
        return snap
    }

    func playlistReorder(plId: String, from: Int, to: Int) -> [[String: Any]] {
        lock.lock()
        if let i = localPLs.firstIndex(where: { $0.id == plId }) {
            var p = localPLs[i].paths
            if from >= 0, from < p.count, to >= 0, to <= p.count {
                let item = p.remove(at: from)
                p.insert(item, at: min(to, p.count))
                localPLs[i].paths = p
                save()
            }
        }
        let snap = localPLs.map { $0.toLocalJSON() }
        lock.unlock()
        return snap
    }

    func playlistReorderList(_ ids: [String]) -> [[String: Any]] {
        lock.lock()
        var map: [String: LibraryPlaylist] = [:]
        for p in localPLs { map[p.id] = p }
        var ordered: [LibraryPlaylist] = ids.compactMap { map[$0] }
        for p in localPLs where !ids.contains(p.id) { ordered.append(p) }
        localPLs = ordered
        save()
        let snap = localPLs.map { $0.toLocalJSON() }
        lock.unlock()
        return snap
    }

    // MARK: - 在线歌单

    func splCreate(_ name: String) -> [[String: Any]] {
        lock.lock()
        let trim = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trim.isEmpty ? "新建在线歌单" : trim
        if !onlinePLs.contains(where: { $0.name == finalName }) {
            onlinePLs.append(LibraryPlaylist(id: nextId("spl"), name: finalName,
                                             paths: [], songs: []))
            save()
        }
        let snap = onlinePLs.map { $0.toSplJSON() }
        lock.unlock()
        return snap
    }

    func splList() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return onlinePLs.map { $0.toSplJSON() }
    }

    func splAdd(plId: String, songs: [[String: Any]]) -> [String: Any] {
        lock.lock()
        guard let i = onlinePLs.firstIndex(where: { $0.id == plId }) else {
            lock.unlock()
            return ["ok": false, "added": 0]
        }
        var cur = onlinePLs[i].songs
        var added = 0, skipped = 0
        for s in songs {
            let id = Bridge.songIdentity(s)
            if !id.isEmpty, cur.contains(where: { Bridge.songIdentity($0) == id }) {
                skipped += 1
            } else {
                cur.append(s); added += 1
            }
        }
        onlinePLs[i].songs = cur
        save()
        let pl = onlinePLs[i]
        lock.unlock()
        return ["ok": true, "added": added, "skipped": skipped,
                "id": pl.id, "name": pl.name,
                "playlists": onlinePLs.map { $0.toSplJSON() }]
    }

    func splRemove(plId: String, ids: [String]) -> [[String: Any]] {
        lock.lock()
        if let i = onlinePLs.firstIndex(where: { $0.id == plId }) {
            onlinePLs[i].songs.removeAll { Bridge.songIdentity($0).isEmpty ? false : ids.contains(Bridge.songIdentity($0)) }
            save()
        }
        let snap = onlinePLs.map { $0.toSplJSON() }
        lock.unlock()
        return snap
    }

    func splRename(plId: String, name: String) -> [[String: Any]] {
        lock.lock()
        let trim = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trim.isEmpty, let i = onlinePLs.firstIndex(where: { $0.id == plId }) {
            onlinePLs[i].name = trim
            save()
        }
        let snap = onlinePLs.map { $0.toSplJSON() }
        lock.unlock()
        return snap
    }

    func splDelete(plId: String) -> [[String: Any]] {
        lock.lock()
        onlinePLs.removeAll { $0.id == plId }
        save()
        let snap = onlinePLs.map { $0.toSplJSON() }
        lock.unlock()
        return snap
    }

    // MARK: - 下载目录迁移（2026-11-15）

    /// 把库里（内存 + 磁盘）所有指向旧下载目录的路径改成新目录。
    ///
    /// 为什么需要：下载目录从 Application Support/AnnieMac/Downloads 迁到 Documents/下载，
    /// 如果只在磁盘上改 library.json，而 LibraryStore 已经把旧路径读进内存了，
    /// 之后任何一次 save() 都会把旧路径写回去 → 曲库/收藏/歌单全指向不存在的文件。
    /// 所以迁移时同步把内存里的路径一起改掉。
    /// - Returns: 改动的路径条数（0 表示没有变化）
    @discardableResult
    func remapDownloadPrefix(from oldPath: String, to newPath: String) -> Int {
        guard !oldPath.isEmpty, !newPath.isEmpty, oldPath != newPath else { return 0 }

        func map(_ s: String) -> String {
            if s == oldPath { return newPath }
            if s.hasPrefix(oldPath + "/") { return newPath + s.dropFirst(oldPath.count) }
            return s
        }
        func mapDict(_ d: [String: Any]) -> [String: Any] {
            var out = d
            for (k, v) in d {
                if let s = v as? String {
                    let m = map(s)
                    if m != s { out[k] = m }
                }
            }
            return out
        }

        lock.lock(); defer { lock.unlock() }
        var changed = 0

        for i in favPaths.indices {
            let m = map(favPaths[i])
            if m != favPaths[i] { favPaths[i] = m; changed += 1 }
        }
        for i in tracks.indices {
            let beforePath = tracks[i]["path"] as? String
            tracks[i] = mapDict(tracks[i])
            if beforePath != (tracks[i]["path"] as? String) { changed += 1 }
            // dir 字段跟着 path 一起改（前端用 dir 推导艺术家/专辑，不能留旧值）
            if let p = tracks[i]["path"] as? String {
                let d = (p as NSString).deletingLastPathComponent
                if (tracks[i]["dir"] as? String) != d { tracks[i]["dir"] = d }
            }
        }
        for i in favSongs.indices {
            favSongs[i] = mapDict(favSongs[i])
        }
        for i in localPLs.indices {
            let before = localPLs[i].paths
            localPLs[i].paths = before.map(map)
            if localPLs[i].paths != before { changed += 1 }
            let songsBefore = localPLs[i].songs
            localPLs[i].songs = songsBefore.map(mapDict)
        }
        for i in onlinePLs.indices {
            let before = onlinePLs[i].paths
            onlinePLs[i].paths = before.map(map)
            if onlinePLs[i].paths != before { changed += 1 }
            let songsBefore = onlinePLs[i].songs
            onlinePLs[i].songs = songsBefore.map(mapDict)
        }
        if changed > 0 { save() }
        return changed
    }
}
