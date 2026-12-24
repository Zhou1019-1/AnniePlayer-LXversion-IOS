// 媒体库文件夹扫描
//
// ⚠️ 为什么需要（2026-10-23）：
//   「添加歌曲文件夹」功能此前是坏的 —— Bridge.pickFolder 只返回一个路径**字符串**，
//   而前端期望 `state.library = await window.mine.pickFolder()` 得到一个 library 对象
//   （含 tracks），于是 state.library 被赋成字符串 → 曲库直接空掉。
//   而且没有任何「把文件夹里的音频入库」的逻辑：
//     · scanStart / rescan / removeFolder 全部没实现
//     · onScanEvent 进度事件也没有
//
// 本文件实现：
//   · 选择文件夹 → 递归扫描音频文件 → 写入曲库 → 返回 library snapshot
//   · 记住已添加的文件夹（UserDefaults），重启后 rescan / 启动自动补扫
//   · 扫描进度通过 onScanEvent 推给前端

import Foundation
import AVFoundation
#if os(macOS)
import CoreServices
#endif

final class LibraryScanner {
    static let shared = LibraryScanner()

    /// 已添加的媒体库文件夹（UserDefaults 持久化）
    private let foldersKey = "annie.library.folders"
    private let lock = NSLock()
    private var scanning = false
    private var cancelling = false

    // 文件夹自动监听（FSEvents，2026-11-16）
    // 需求：新增/删除约 3 秒刷新，后台执行、限频、大库不卡 UI。
    private let watchQueue = DispatchQueue(label: "annie.library.fsevents", qos: .utility)
    private let watchLock = NSLock()
#if os(macOS)
    private var eventStream: FSEventStreamRef?
#endif
    private var watchPaths: [String] = []
    private var watching = false
    private var debounceItem: DispatchWorkItem?
    private var autoScanRunning = false
    private var autoScanPending = false
    private var lastAutoScan = Date.distantPast
    private var lastWatchEvent = Date.distantPast
    private var watchError = ""

    // ISO 探测缓存（path → size+mtime 指纹 + 分轨 + warnings）。
    // 原因：SACDISO.probe 要跑 sacd_extract（最多 60s），FSEvents 每次刷新都重跑会拖死大库。
    // 只在 ISO 大小/修改时间变化时重新探测；失败结果也缓存（避免缺 sacd_extract 时反复起进程）。
    private let isoCacheLock = NSLock()
    private var isoCache: [String: (stamp: String, tracks: [[String: Any]], warnings: [String])] = [:]

    // 下载目录补登记（2026-11-13）状态
    private let rLock = NSLock()
    private var reconciling = false
    private var startupStarted = false
    private var lastStats: [String: Any] = [:]

    /// 启动补登记还在跑 / 还没跑完 → 网页据此决定是否重新拉一次曲库
    var reconcilePending: Bool {
        rLock.lock(); defer { rLock.unlock() }
        return reconciling || (startupStarted && lastStats.isEmpty)
    }

    /// 支持的音频扩展名
    static let audioExts: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "flac", "wav", "aif", "aiff",
        "ogg", "opus", "ape", "wv", "tta", "tak", "dsf", "dff", "wma", "mp4",
    ]

    private init() {}

    // MARK: - 文件夹自动监听（FSEvents）
    //
    // macOS 用 FSEvents 递归监听；iOS 没有 FSEvents（且 App 在后台会被挂起），
    // 明确返回「不支持」，不做假监听。
    //
    // 节奏：
    //   · 文件系统事件 → 防抖 3 秒（连续拷贝一堆文件只扫一次）
    //   · 两次自动扫描之间至少间隔 6 秒（大库限频）
    //   · 扫描在后台队列，扫描期间再来的事件只记 pending，不并发扫
    //   · 扫完推一次 {type:"done", fallback:true} 让网页重新拉曲库（删除/失联也能反映）

    func watcherStatus() -> [String: Any] {
        #if os(macOS)
        return ["ok": true, "watching": watching, "paths": watchPaths,
                "pending": autoScanPending, "scanning": autoScanRunning,
                "lastEventAt": Int(lastWatchEvent.timeIntervalSince1970),
                "lastScanAt": Int(lastAutoScan.timeIntervalSince1970),
                "reason": watchError]
        #else
        return ["ok": false, "watching": false, "paths": [],
                "reason": "iOS 不支持文件夹自动监听（系统会挂起后台 App）"]
        #endif
    }

    /// 开始/重启监听（幂等：路径没变就跳过）
    func startWatching() {
        #if os(macOS)
        let dirs = folders
        watchLock.lock()
        let already = watching && Set(dirs) == Set(watchPaths)
        watchLock.unlock()
        if already { return }
        guard !dirs.isEmpty else { stopWatching(); return }
        stopWatching()
        let paths = dirs
        var context = FSEventStreamContext(version: 0,
                                           info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes
                           | kFSEventStreamCreateFlagFileEvents
                           | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, Self.fsCallback, &context,
                                               paths as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               1.0, flags) else {
            watchLock.lock(); watchError = "FSEvents 创建失败，文件夹自动刷新不可用"; watchLock.unlock()
            fputs("[WATCH] ❌ FSEvents 创建失败（\(paths.count) 个目录）\n", stderr)
            return
        }
        FSEventStreamSetDispatchQueue(stream, watchQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
            watchLock.lock(); watchError = "FSEvents 启动失败（目录权限不足？）"; watchLock.unlock()
            fputs("[WATCH] ❌ FSEvents 启动失败\n", stderr)
            return
        }
        watchLock.lock()
        eventStream = stream
        watching = true
        watchPaths = paths
        watchError = ""
        watchLock.unlock()
        fputs("[WATCH] 开始监听 \(paths.count) 个媒体库文件夹（防抖 3s / 限频 6s）\n", stderr)
        #endif
    }

    func stopWatching() {
        #if os(macOS)
        watchLock.lock()
        let stream = eventStream
        eventStream = nil
        watching = false
        watchPaths = []
        watchLock.unlock()
        watchQueue.sync {
            debounceItem?.cancel(); debounceItem = nil
        }
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        #endif
    }

    #if os(macOS)
    /// FSEvents 回调：只做「记一笔 + 防抖」，真正的扫描在后台
    private static let fsCallback: FSEventStreamCallback = { _, info, _, _, _, _ in
        guard let info else { return }
        Unmanaged<LibraryScanner>.fromOpaque(info).takeUnretainedValue().noteFileSystemChange()
    }

    fileprivate func noteFileSystemChange() {
        watchQueue.async { [weak self] in
            guard let self else { return }
            self.watchLock.lock()
            self.lastWatchEvent = Date()
            self.debounceItem?.cancel()
            let item = DispatchWorkItem { [weak self] in self?.fireAutoScan() }
            self.debounceItem = item
            self.watchLock.unlock()
            self.watchQueue.asyncAfter(deadline: .now() + 3.0, execute: item)
        }
    }

    /// 3 秒防抖到点：限频 + 防并发
    private func fireAutoScan() {
        watchLock.lock()
        if autoScanRunning {
            autoScanPending = true
            watchLock.unlock()
            return
        }
        let since = Date().timeIntervalSince(lastAutoScan)
        if since < 6 {
            // 限频：再等 3 秒重试（不丢事件）
            let item = DispatchWorkItem { [weak self] in self?.fireAutoScan() }
            debounceItem = item
            watchLock.unlock()
            watchQueue.asyncAfter(deadline: .now() + 3.0, execute: item)
            return
        }
        autoScanRunning = true
        lastAutoScan = Date()
        let dirs = watchPaths
        watchLock.unlock()

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let stats = await self.refreshFromDisk(watchedPaths: dirs)
            let added = (stats["added"] as? Int) ?? 0
            let removed = (stats["removed"] as? Int) ?? 0
            fputs("[WATCH] 自动刷新完成: 新增 \(added) 首，失联 \(removed) 条，扫描 \(stats["scanned"] ?? 0) 个文件\n", stderr)
            // fallback:true → 网页重新拉曲库快照（删除/失联也一起刷新）
            var evt: [String: Any] = ["type": "done", "found": added, "fallback": true,
                                      "watch": true, "removed": removed]
            if let w = stats["warnings"] as? [String], !w.isEmpty { evt["warnings"] = w }
            self.pushScanEvent(evt)
            self.watchQueue.async {
                self.watchLock.lock()
                self.autoScanRunning = false
                let pending = self.autoScanPending
                self.autoScanPending = false
                self.watchLock.unlock()
                if pending { self.fireAutoScan() }
            }
        }
    }
    #endif

    /// 只按磁盘现状刷新：新文件入库、失联记录标 missing。
    /// 不删记录、不删文件、不动歌单（失联引用交给体检里逐项确认）。
    func refreshFromDisk(watchedPaths: [String]) async -> [String: Any] {
        let dirs = watchedPaths.isEmpty ? folders : watchedPaths
        guard !dirs.isEmpty else { return ["added": 0, "removed": 0, "scanned": 0] }
        let fm = FileManager.default

        func underWatchers(_ p: String) -> Bool {
            dirs.contains { d in
                let base = d.hasSuffix("/") ? d : d + "/"
                return p == d || p.hasPrefix(base)
            }
        }

        // 1) 现有曲目：watched 目录下的，检查文件是否还在
        let all = LibraryStore.shared.librarySnapshot()["tracks"] as? [[String: Any]] ?? []
        var alive = Set<String>()
        var gone = Set<String>()
        for t in all {
            guard let p = t["path"] as? String, !p.isEmpty, underWatchers(p) else { continue }
            if fm.fileExists(atPath: p) { alive.insert(p) } else { gone.insert(p) }
        }
        if !gone.isEmpty { _ = LibraryStore.shared.setMissing(paths: gone, missing: true) }
        if !alive.isEmpty { _ = LibraryStore.shared.setMissing(paths: alive, missing: false) }

        // 2) 枚举磁盘（大目录每 200 个让出一次，避免占满后台队列）
        var files: [String] = []
        for d in dirs where fm.fileExists(atPath: d) {
            for f in collectAudioFiles(d) {
                files.append(f)
                if files.count % 200 == 0 { await Task.yield() }
            }
        }

        // 3) CUE 分轨先算（整轨源文件要从普通入库里排除，不能先加再删）
        let cueExp = await expandSidecarTracks(directories: dirs, audioFiles: files)

        // 4) 新文件入库（跳过被 CUE 引用的整轨源）
        let known = LibraryStore.shared.existingPathSet()
        var fresh: [[String: Any]] = []
        for f in files where !known.contains(f) && !cueExp.skipSources.contains(f) {
            fresh.append(makeTrackInfo(f))
            if fresh.count % 100 == 0 { await Task.yield() }
        }
        let added = LibraryStore.shared.addTracks(fresh)
        if !fresh.isEmpty {
            // 分批推给网页（增量显示，不整表重绘）
            var batch: [[String: Any]] = []
            for info in fresh {
                batch.append(info)
                if batch.count >= 40 {
                    pushScanEvent(["type": "batch", "tracks": batch, "found": added])
                    batch.removeAll()
                }
            }
            if !batch.isEmpty {
                pushScanEvent(["type": "batch", "tracks": batch, "found": added])
            }
        }

        // 5) CUE 虚拟分轨入库；旧的「整轨」记录移除，避免同一张专辑出现两遍
        var vAdded = 0
        if !cueExp.tracks.isEmpty {
            for src in cueExp.skipSources {
                if LibraryStore.shared.track(path: src) != nil {
                    LibraryStore.shared.removeTrack(path: src)
                }
            }
            vAdded = LibraryStore.shared.addTracks(cueExp.tracks)
            pushScanEvent(["type": "batch", "tracks": cueExp.tracks, "found": vAdded])
        }

        return ["added": added, "removed": gone.count, "scanned": files.count,
                "virtual": vAdded, "warnings": cueExp.warnings]
    }

    /// 由路径组装一条曲目记录（标题/歌手从「歌手 - 歌名」解析；补同名歌词/封面）
    func makeTrackInfo(_ path: String) -> [String: Any] {
        let fm = FileManager.default
        let name = (path as NSString).lastPathComponent
        let noExt = (name as NSString).deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var title = noExt
        var artist = ""
        if let r = noExt.range(of: " - ") {
            artist = String(noExt[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            title = String(noExt[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        if title.isEmpty { title = noExt }
        let size = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int64 ?? 0
        var info: [String: Any] = [
            "path": path, "name": name, "title": title, "artist": artist,
            "album": "", "dur": 0, "size": size,
            "addedAt": Int(Date().timeIntervalSince1970), "provider": "local",
        ]
        let base = (path as NSString).deletingPathExtension
        for e in ["lrc", "LRC", "txt"] where fm.fileExists(atPath: base + "." + e) {
            info["lrc"] = base + "." + e
            break
        }
        for e in ["jpg", "jpeg", "png", "webp", "JPG", "JPEG", "PNG"]
        where fm.fileExists(atPath: base + "." + e) {
            info["coverPath"] = base + "." + e
            break
        }
        return info
    }

    /// CUE / SACD ISO 分轨钩子（2026-11-16：CUE 已接，现补 SACD ISO）。
    ///   · `.cue` → CueSheet 生成虚拟分轨（path = xxx.cue#tN，cue.src 才是真文件）；
    ///   · `.iso` → SACDISO.probe 探测（需要 sacd_extract；同步可能慢，放 detached 后台），
    ///     按 Area/Track 生成虚拟分轨：path = xxx.iso#tN，字段
    ///     `iso:{src,no,dur,area,start}`（前端 player.js 用 iso.src / iso.no / iso.dur 解轨播放）；
    ///   · 整轨/整盘源文件从普通入库里排除（skipSources，同 CUE）；
    ///   · 失败/缺工具只记 warning（中文原因进扫描事件和 stderr），绝不冒充成功，
    ///     也绝不把整张 ISO 当普通音频入库。
    func expandSidecarTracks(directories: [String],
                             audioFiles: [String]) async -> (tracks: [[String: Any]],
                                                              skipSources: Set<String>,
                                                              warnings: [String]) {
        let fm = FileManager.default
        var cues: [String] = []
        var seenCue = Set<String>()
        for d in directories {
            for c in CueSheet.findCues(in: d) where !seenCue.contains(c) {
                seenCue.insert(c); cues.append(c)
            }
        }

        var tracks: [[String: Any]] = []
        var skip = Set<String>()
        var warnings: [String] = []

        // ---- CUE ----
        for cue in cues {
            let cueName = (cue as NSString).lastPathComponent
            do {
                // 先解析一遍拿 FILE 列表，再补整轨时长（最后一轨 end 需要）
                let probe = try CueSheet.parse(cuePath: cue)
                var durations: [String: Double] = [:]
                for t in probe.tracks where durations[t.src] == nil {
                    guard fm.fileExists(atPath: t.src) else { continue }
                    let sec = CMTimeGetSeconds(AVURLAsset(url: URL(fileURLWithPath: t.src)).duration)
                    if sec.isFinite, sec > 0 { durations[t.src] = sec }
                }
                let result = try CueSheet.parse(cuePath: cue, fileDurations: durations)
                guard !result.tracks.isEmpty else {
                    warnings.append("CUE 没有可用分轨：\(cueName)")
                    fputs("[CUE] ⚠️ \(cueName)：没有可用分轨\n", stderr)
                    continue
                }
                for w in result.warnings {
                    warnings.append("CUE 警告（\(cueName)）：\(w)")
                }
                tracks.append(contentsOf: CueSheet.trackDictionaries(for: result))
                for t in result.tracks { skip.insert(t.src) }
                fputs("[CUE] \(cueName)：\(result.tracks.count) 轨，跳过整轨源 "
                      + "\(Set(result.tracks.map { ($0.src as NSString).lastPathComponent }).sorted().joined(separator: "、"))\n",
                      stderr)
            } catch {
                let msg = "CUE 解析失败（\(cueName)）：\(error.localizedDescription)"
                warnings.append(msg)
                fputs("[CUE] ❌ \(msg)\n", stderr)
            }
        }

        // ---- SACD ISO（macOS 专属：要调 sacd_extract 子进程，iOS 没有 Process）----
        #if os(macOS)
        var isos: [String] = []
        var seenIso = Set<String>()
        for d in directories where fm.fileExists(atPath: d) {
            guard let en = fm.enumerator(atPath: d) else { continue }
            while let rel = en.nextObject() as? String {
                let name = (rel as NSString).lastPathComponent
                if name.hasPrefix(".") { continue }
                guard (name as NSString).pathExtension.lowercased() == "iso" else { continue }
                let full = (d as NSString).appendingPathComponent(rel)
                if seenIso.insert(full).inserted { isos.append(full) }
            }
        }
        for iso in isos {
            let isoName = (iso as NSString).lastPathComponent
            let stamp = Self.isoStamp(iso)
            isoCacheLock.lock()
            let cached = isoCache[iso]
            isoCacheLock.unlock()
            if let cached, cached.stamp == stamp {
                tracks.append(contentsOf: cached.tracks)
                warnings.append(contentsOf: cached.warnings)
                if !cached.tracks.isEmpty { skip.insert(iso) }
                continue
            }
            do {
                // probe 会调 sacd_extract -P（最多 60 秒），必须离开当前线程
                let result = try await Task.detached(priority: .utility) {
                    try SACDISO.probe(isoPath: iso)
                }.value
                var localTracks: [[String: Any]] = []
                var localWarnings: [String] = []
                // 只取双声道区：播放链路（Bridge isoExtract）固定按 stereo 解轨；
                // 若入库多声道轨，点播放会报「没有双声道区」——宁可明确不入库，也不给不能播的条目。
                guard let area = result.areas.first(where: { $0.kind == .stereo && !$0.tracks.isEmpty }) else {
                    let hasMulti = result.areas.contains { $0.kind == .multichannel && !$0.tracks.isEmpty }
                    let msg = hasMulti
                        ? "SACD ISO 只有多声道区（\(isoName)），当前播放链路只支持双声道，未生成曲目；可用 sacd_extract 手动导出"
                        : "SACD ISO 没有可用分轨：\(isoName)"
                    localWarnings.append(msg)
                    fputs("[ISO] ⚠️ \(msg)\n", stderr)
                    isoCacheLock.lock()
                    isoCache[iso] = (stamp, [], localWarnings)
                    isoCacheLock.unlock()
                    warnings.append(msg)
                    continue
                }
                for w in result.warnings {
                    localWarnings.append("SACD ISO 警告（\(isoName)）：\(w)")
                }
                let album = result.discTitle.isEmpty ? result.albumTitle : result.discTitle
                let albumArtist = result.discArtist.isEmpty ? result.albumArtist : result.discArtist
                for t in area.tracks {
                    let title = t.title.isEmpty ? "\(isoName) - Track \(t.number)" : t.title
                    let artist = t.performer.isEmpty ? albumArtist : t.performer
                    var info: [String: Any] = [
                        "path": "\(iso)#t\(t.number)",
                        "name": title,
                        "title": title,
                        "artist": artist,
                        "album": album,
                        "track": t.number,
                        "disc": 1,
                        "dur": t.duration,
                        "duration": t.duration,
                        "size": 0,
                        "dir": (iso as NSString).deletingLastPathComponent,
                        "provider": "iso",
                        "iso": [
                            "src": iso,
                            "no": t.number,
                            "dur": t.duration,
                            "area": area.kind.rawValue,
                            "start": t.start,
                        ] as [String: Any],
                    ]
                    if !result.genre.isEmpty { info["genre"] = result.genre }
                    localTracks.append(info)
                }
                isoCacheLock.lock()
                isoCache[iso] = (stamp, localTracks, localWarnings)
                isoCacheLock.unlock()
                tracks.append(contentsOf: localTracks)
                warnings.append(contentsOf: localWarnings)
                skip.insert(iso)
                fputs("[ISO] \(isoName)：\(area.tracks.count) 轨（\(area.kind.displayName)），"
                      + "工具 \(result.toolName)\n", stderr)
            } catch {
                let msg = "SACD ISO 无法读取（\(isoName)）：\(error.localizedDescription)"
                isoCacheLock.lock()
                isoCache[iso] = (stamp, [], [msg])
                isoCacheLock.unlock()
                warnings.append(msg)
                fputs("[ISO] ❌ \(msg)\n", stderr)
            }
        }

        #endif

        // 只跳过多余的「整轨源」（被 CUE 引用 / 整张 ISO）
        skip = skip.filter {
            audioFiles.contains($0) || ($0 as NSString).pathExtension.lowercased() == "iso"
        }
        return (tracks, skip, warnings)
    }

    /// ISO 缓存指纹：文件大小 + 修改时间（秒）。文件被替换/补传后会重新探测。
    private static func isoStamp(_ path: String) -> String {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return "0-0" }
        let size = (a[.size] as? Int64) ?? 0
        let mtime = ((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return "\(size)-\(Int(mtime))"
    }

    // MARK: - 文件夹列表

    var folders: [String] {
        get {
            restoreScopedIfNeeded()          // 先把「文件」里选的目录重新申请成可访问
            lock.lock(); defer { lock.unlock() }
            return (UserDefaults.standard.stringArray(forKey: foldersKey) ?? [])
                .filter { FileManager.default.fileExists(atPath: $0) }
        }
        set {
            lock.lock(); defer { lock.unlock() }
            UserDefaults.standard.set(newValue, forKey: foldersKey)
        }
    }

    // MARK: - 选择文件夹 + 扫描入库

    /// 打开选择框选文件夹，扫描并入库，返回最新 library snapshot
    /// 前端用法：`window.mine.pickFolder()` → { ok, cancelled, found, dir, error }
    ///
    /// ⚠️ 2026-11-15 修复「添加音乐文件夹」的三处静默失败：
    ///   ① 选的目录读不到（iCloud 未下载 / 权限没拿到）时以前直接 `continue`，前端只收到
    ///      一个曲库快照 → 用户看到「已扫描」但一首都没有；
    ///   ② iOS 的 security-scoped 访问权限只在**本次会话**有效，重启后目录读不到
    ///      （曲目全部失效），现在把书签存进 UserDefaults，重启时重新申请；
    ///   ③ 扫描结果（找到几首）以前不返回，前端没法告诉用户到底发生了什么。
    func pickAndScan() async -> [String: Any] {
        let dir = await Platform.pickDirectory(
            prompt: "选择音乐文件夹（会递归扫描其中的音频文件）")
        guard let dir = dir else {
            // 用户取消 → 什么都不动，前端据此不提示
            return ["ok": false, "cancelled": true, "found": 0,
                    "library": LibraryStore.shared.librarySnapshot()]
        }
        // 1) 先确认这个目录读得到（读不到就把原因带回前端，别再装成功）
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            fputs("[SCAN] ❌ 选中的目录读不到: \(dir)\n", stderr)
            return ["ok": false, "cancelled": false, "found": 0,
                    "error": "读不到这个文件夹（可能不在本机、还没下载，或系统没给访问权限）",
                    "library": LibraryStore.shared.librarySnapshot()]
        }
        // 2) 存 security-scoped 书签：App 重启后还能访问（iOS 只给本会话的临时权限）
        saveBookmark(for: dir)
        // 3) 记住这个文件夹
        var fs = folders
        if !fs.contains(dir) { fs.append(dir); folders = fs }
        // 4) 扫描（入库 + 推送进度）
        let found = await scan(folders: [dir], replaceAll: false)
        startWatching()
        fputs("[SCAN] 添加文件夹完成: \(dir) 找到 \(found) 首\n", stderr)
        return ["ok": true, "cancelled": false, "found": found, "dir": dir,
                "library": LibraryStore.shared.librarySnapshot()]
    }

    // MARK: - 文件夹书签（iOS security-scoped 持久化）

    private let bookmarkKey = "annie.library.folderBookmarks"   // [path: base64 bookmark]
    private let scLock = NSLock()
    private var scopedRestored = false

    /// 保存书签（只在 iOS 上有意义；macOS 直接返回路径权限固定，不需要）
    private func saveBookmark(for path: String) {
        #if os(iOS)
        let url = URL(fileURLWithPath: path)
        guard let data = try? url.bookmarkData(options: [],
                                              includingResourceValuesForKeys: nil,
                                              relativeTo: nil) else {
            fputs("[SCAN] ⚠️ 书签保存失败（重启后可能读不到）: \(path)\n", stderr)
            return
        }
        var all = UserDefaults.standard.dictionary(forKey: bookmarkKey) as? [String: String] ?? [:]
        all[path] = data.base64EncodedString()
        UserDefaults.standard.set(all, forKey: bookmarkKey)
        #endif
    }

    /// 启动后第一次访问文件夹列表时，把所有书签重新申请成可访问
    private func restoreScopedIfNeeded() {
        #if os(iOS)
        scLock.lock()
        if scopedRestored { scLock.unlock(); return }
        scopedRestored = true
        scLock.unlock()
        let all = UserDefaults.standard.dictionary(forKey: bookmarkKey) as? [String: String] ?? [:]
        for (path, b64) in all {
            guard let data = Data(base64Encoded: b64) else { continue }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [],
                                     relativeTo: nil, bookmarkDataIsStale: &stale) else {
                fputs("[SCAN] ⚠️ 书签解析失败: \(path)\n", stderr)
                continue
            }
            Platform.adoptSecurityScoped(url)
            fputs("[SCAN] 恢复文件夹访问权限: \(path) stale=\(stale)\n", stderr)
        }
        #endif
    }

    // MARK: - 导入本地音乐文件（2026-11-15 用户要求）

    /// 从「文件」里多选音频文件 → 拷进 App 的 `Documents/本地音乐` → 入库并扫描。
    /// 之前只有「添加文件夹」，没有单文件导入，用户找不到入口。
    func importFilesAndScan() async -> [String: Any] {
        // 只认音频类型：iOS 的「文件」用动态 UTI 过滤自定义后缀不靠谱，
        //   所以选完再按扩展名二次过滤（见下面的过滤逻辑）。
        let picked = await Platform.pickFiles(prompt: "选择要导入的音乐文件（可多选）",
                                             allowAny: false, multiple: true,
                                             allowedExtensions: Array(Self.audioExts))
        guard !picked.isEmpty else {
            return ["imported": 0, "added": 0, "library": LibraryStore.shared.librarySnapshot()]
        }
        let fm = FileManager.default
        let destDir = Platform.documentsDir().appendingPathComponent("本地音乐")
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        var imported = 0
        for path in picked {
            let ext = (path as NSString).pathExtension.lowercased()
            guard Self.audioExts.contains(ext) else { continue }
            let src = URL(fileURLWithPath: path)
            var dest = destDir.appendingPathComponent(src.lastPathComponent)
            // 重名不覆盖：自动加「 2」「 3」…
            var n = 2
            while fm.fileExists(atPath: dest.path) {
                let base = (src.lastPathComponent as NSString).deletingPathExtension
                let ext2 = (src.lastPathComponent as NSString).pathExtension
                dest = destDir.appendingPathComponent("\(base) \(n)\(ext2.isEmpty ? "" : ".\(ext2)")")
                n += 1
                if n > 999 { break }
            }
            // security-scoped 文件要先申请访问权限（「文件」里选的 URL 是受沙盒保护的）
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            do {
                try fm.copyItem(at: src, to: dest)
                imported += 1
            } catch {
                fputs("[IMPORT] 复制失败 \(src.lastPathComponent)：\(error.localizedDescription)\n", stderr)
            }
        }
        guard imported > 0 else {
            return ["imported": 0, "added": 0, "error": "没有可导入的音频文件",
                    "library": LibraryStore.shared.librarySnapshot()]
        }
        var fs = folders
        if !fs.contains(destDir.path) { fs.append(destDir.path); folders = fs }
        await scan(folders: [destDir.path], replaceAll: false)
        fputs("[IMPORT] 导入 \(imported) 个文件到 \(destDir.path)\n", stderr)
        return ["imported": imported, "added": imported,
                "dir": destDir.path, "library": LibraryStore.shared.librarySnapshot()]
    }

    /// 扫描全部已添加的文件夹（rescan / 启动补扫）
    func rescanAll() async -> [String: Any] {
        startWatching()
        await scan(folders: folders, replaceAll: false)
        return LibraryStore.shared.librarySnapshot()
    }

    // MARK: - 下载目录自动补登记（2026-11-13）
    //
    // 背景：iOS 重装 App 后沙盒容器 UUID 变了，library.json 里记的还是旧容器
    //       的绝对路径 → 下载目录里的文件一条都不在曲库 → 「已下载」页永远空。
    // 做法：启动时（getLibrary 首次调用）在**后台**只扫下载目录，把路径不在库里的
    //       音频补登记（歌名/歌手从「歌手 - 歌名」解析），并补上同名 .lrc / 封面；
    //       库里指向已不存在文件的记录标 missing（不删记录、不删文件）。
    // 安全：只读枚举 + 只写 library.json，绝不删除/移动用户的任何文件。

    /// 启动时调用一次（幂等）：后台补登记，完成后推事件让网页重新拉曲库。
    ///
    /// 2026-11-16：这里同时拉起三个「后台常驻」能力（都在 App 首次 getLibrary 时触发，
    /// 不需要改 App.swift）：
    ///   · 媒体库文件夹 FSEvents 自动监听
    ///   · 全局快捷键注册（默认开，可关）
    ///   · 手机遥控（上次开着就恢复轮询/服务）
    ///   · 备份导入后的「重启二次匹配」
    func noteStartupReconcile() {
        rLock.lock()
        if startupStarted { rLock.unlock(); return }
        startupStarted = true
        rLock.unlock()

        startWatching()
        #if os(macOS)
        // 全局热键 / 手机遥控：只有 macOS 目标里有实现（iOS 无系统级热键）
        GlobalHotkeys.shared.startIfNeeded()
        RemoteControl.shared.startIfNeeded()
        #endif
        BackupService.shared.startRematchIfNeeded()

        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            let stats = await self.reconcileDownloadDir()
            fputs("[SCAN] 启动补登记完成: 扫描 \(stats["scanned"] ?? 0) 个音频，"
                  + "补登记 \(stats["added"] ?? 0) 条，重接 \(stats["relinked"] ?? 0) 条，"
                  + "标记失联 \(stats["missing"] ?? 0) 条（\(stats["dir"] ?? "")）\n", stderr)
            self.pushScanEvent(["type": "reconcile", "added": stats["added"] ?? 0,
                                "relinked": stats["relinked"] ?? 0,
                                "missing": stats["missing"] ?? 0,
                                "scanned": stats["scanned"] ?? 0])
        }
    }

    /// 扫描下载目录，补登记库里没有的音频 / 标记失联记录。
    /// 只扫下载目录（不递归全盘），文件枚举在后台线程，不占主线程。
    /// - Returns: {dir, scanned, added, missing}
    @discardableResult
    func reconcileDownloadDir() async -> [String: Any] {
        rLock.lock()
        if reconciling {                       // 同一个补登记不并行跑两遍
            let s = lastStats
            rLock.unlock()
            return s
        }
        reconciling = true
        rLock.unlock()
        defer {
            rLock.lock(); reconciling = false; rLock.unlock()
        }

        let fm = FileManager.default
        let dirPath = DownloadManager.shared.dir.path

        // 1) 枚举下载目录（只在这里扫，不碰别的目录）
        var audio: [String] = []
        if let en = fm.enumerator(atPath: dirPath) {
            while let rel = en.nextObject() as? String {
                let name = (rel as NSString).lastPathComponent
                if name.hasPrefix(".") { continue }
                let full = (dirPath as NSString).appendingPathComponent(rel)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
                let ext = (name as NSString).pathExtension.lowercased()
                if LibraryScanner.audioExts.contains(ext) { audio.append(full) }
                // 大目录分批让出线程，避免长时间占满后台队列
                if audio.count % 200 == 0 { await Task.yield() }
            }
        }

        // 2) 组装补登记信息（标题/歌手从「歌手 - 歌名」解析，解析不出用文件名）
        func sidecar(_ base: String, _ exts: [String]) -> String? {
            for e in exts {
                let p = base + "." + e
                if fm.fileExists(atPath: p) { return p }
            }
            return nil
        }
        let now = Int(Date().timeIntervalSince1970)
        var infos: [[String: Any]] = []
        infos.reserveCapacity(audio.count)
        for f in audio {
            let base = (f as NSString).deletingPathExtension
            let fileName = (f as NSString).lastPathComponent
            let noExt = (fileName as NSString).deletingPathExtension
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var title = noExt
            var artist = ""
            if let r = noExt.range(of: " - ") {
                artist = String(noExt[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                title = String(noExt[r.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            if title.isEmpty { title = noExt }
            let size = (try? fm.attributesOfItem(atPath: f))?[.size] as? Int64 ?? 0
            var info: [String: Any] = [
                "path": f, "name": fileName, "title": title,
                "artist": artist, "album": "",
                "dur": 0, "size": size, "addedAt": now,
                "provider": "local",
            ]
            // 同名歌词 / 封面（下载时就是同名落盘的）
            if let l = sidecar(base, ["lrc", "LRC", "txt"]) { info["lrc"] = l }
            if let c = sidecar(base, ["jpg", "jpeg", "png", "webp",
                                      "JPG", "JPEG", "PNG"]) { info["coverPath"] = c }
            infos.append(info)
        }

        // 3) 对账：库里文件已不存在的先标 missing（不删记录），文件回来了清掉标记。
        //    先标再补登记，这样同一次扫描里「换容器」的旧记录就能被重接（见第 4 步）。
        let libPaths = LibraryStore.shared.allTrackPaths()
        var goneSet = Set<String>()
        var aliveSet = Set<String>()
        for p in libPaths {
            if fm.fileExists(atPath: p) { aliveSet.insert(p) } else { goneSet.insert(p) }
        }
        _ = LibraryStore.shared.setMissing(paths: goneSet, missing: true)
        _ = LibraryStore.shared.setMissing(paths: aliveSet, missing: false)

        // 4) 补登记：先尝试把「同名同大小、文件已不存在」的旧记录接到新路径上
        //    （重装后容器 UUID 变了，这样收藏/歌单的路径引用不会失效、库也不会重复）
        var known = LibraryStore.shared.existingPathSet()
        var toAdd: [[String: Any]] = []
        var relinked = 0
        for info in infos {
            guard let p = info["path"] as? String else { continue }
            if !known.contains(p) {
                let nm = (info["name"] as? String) ?? ""
                let sz = (info["size"] as? Int64) ?? 0
                if LibraryStore.shared.relinkMissing(name: nm, size: sz, newPath: p) {
                    relinked += 1
                }
                known.insert(p)
            }
            toAdd.append(info)      // 已存在/刚重接的只补 lrc、封面等空字段
        }
        let added = LibraryStore.shared.addTracks(toAdd)

        // 重接过的记录路径已经换了 → 按「现在还在不在库里」重算失联数
        let finalMissing = goneSet.filter { LibraryStore.shared.track(path: $0) != nil }.count

        let stats: [String: Any] = [
            "dir": dirPath,
            "scanned": audio.count,
            "added": added,
            "relinked": relinked,
            "missing": finalMissing,
            "marked": goneSet.count,
        ]
        rLock.lock(); lastStats = stats; rLock.unlock()
        fputs("[SCAN] 下载目录对账: \(dirPath) 扫描 \(audio.count) 首，"
              + "补登记 \(added) 条，重接 \(relinked) 条，失联 \(finalMissing) 条\n", stderr)
        return stats
    }

    /// 移除某个媒体库文件夹（不删文件，只把该目录下曲目移出曲库）
    func removeFolder(_ dir: String) async -> [String: Any] {
        var fs = folders
        fs.removeAll { $0 == dir }
        folders = fs
        // 从曲库里移除该目录下的曲目
        let snapshot = LibraryStore.shared.librarySnapshot()
        let tracks = (snapshot["tracks"] as? [[String: Any]]) ?? []
        let prefix = dir.hasSuffix("/") ? dir : dir + "/"
        var removed = 0
        for t in tracks {
            guard let p = t["path"] as? String else { continue }
            if p.hasPrefix(prefix) {
                LibraryStore.shared.removeTrack(path: p)
                removed += 1
            }
        }
        fputs("[SCAN] 移除文件夹: \(dir)（移除 \(removed) 首）\n", stderr)
        startWatching()
        return LibraryStore.shared.librarySnapshot()
    }

    /// 扫描（只负责扫，返回新发现的曲目数）
    /// - replaceAll: 是否先清空曲库再扫（当前不用，保留参数）
    @discardableResult
    func scan(folders: [String], replaceAll: Bool) async -> Int {
        lock.lock()
        if scanning { lock.unlock(); return 0 }
        scanning = true
        cancelling = false
        lock.unlock()
        defer {
            lock.lock(); scanning = false; lock.unlock()
        }

        var found = 0
        var cancelled = false
        // CUE 分轨先算（整轨源文件不重复加）
        var cueTracks: [[String: Any]] = []
        var cueSkip = Set<String>()
        var cueWarnings: [String] = []
        for dir in folders where FileManager.default.fileExists(atPath: dir) {
            let files = collectAudioFiles(dir)
            let exp = await expandSidecarTracks(directories: [dir], audioFiles: files)
            cueTracks.append(contentsOf: exp.tracks)
            cueSkip.formUnion(exp.skipSources)
            cueWarnings.append(contentsOf: exp.warnings)
        }
        for dir in folders {
            guard FileManager.default.fileExists(atPath: dir) else {
                fputs("[SCAN] ⚠️ 跳过不存在的目录: \(dir)\n", stderr)
                continue
            }
            fputs("[SCAN] 扫描: \(dir)\n", stderr)
            let files = collectAudioFiles(dir)
            fputs("[SCAN] 发现 \(files.count) 个音频文件\n", stderr)
            // 分批入库 + 推送进度（每 40 首一批）
            var batch: [[String: Any]] = []
            for f in files where !cueSkip.contains(f) {
                lock.lock(); let cancel = cancelling; lock.unlock()
                if cancel { cancelled = true; break }
                let info = makeTrackInfo(f)
                LibraryStore.shared.addTrack(info)
                batch.append(info)
                found += 1
                if batch.count >= 40 {
                    pushScanEvent(["type": "batch", "tracks": batch, "found": found])
                    batch.removeAll()
                    // 让出事件循环，避免卡 UI
                    await Task.yield()
                }
            }
            if !batch.isEmpty {
                pushScanEvent(["type": "batch", "tracks": batch, "found": found])
            }
            if cancelled { break }
        }
        // CUE 虚拟分轨入库（先清掉同一整轨的旧记录，避免重复）
        if !cancelled, !cueTracks.isEmpty {
            for src in cueSkip {
                if LibraryStore.shared.track(path: src) != nil {
                    LibraryStore.shared.removeTrack(path: src)
                }
            }
            let vAdded = LibraryStore.shared.addTracks(cueTracks)
            pushScanEvent(["type": "batch", "tracks": cueTracks, "found": vAdded])
            found += vAdded
        }
        for w in cueWarnings { fputs("[CUE] ⚠️ \(w)\n", stderr) }
        fputs("[SCAN] 扫描完成，共 \(found) 首\(cancelled ? "（已取消）" : "")\n", stderr)
        var doneEvt: [String: Any] = ["type": cancelled ? "cancelled" : "done", "found": found]
        if !cueWarnings.isEmpty { doneEvt["warnings"] = cueWarnings }
        pushScanEvent(doneEvt)
        return found
    }

    /// 取消扫描（下一次循环检查时退出）
    func cancelScan() {
        lock.lock(); cancelling = true; lock.unlock()
    }

    /// 公开入口（给拖拽展开等外部模块用）
    func collectAudioPaths(_ dir: String) -> [String] { collectAudioFiles(dir) }

    /// 递归收集音频文件（跳过隐藏目录/资源分支）
    private func collectAudioFiles(_ dir: String) -> [String] {
        var out: [String] = []
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: dir) else { return out }
        while let rel = en.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            if name.hasPrefix(".") { continue }
            let full = (dir as NSString).appendingPathComponent(rel)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                // 跳过资源分支 / 包目录
                if name.hasSuffix(".app") || name == "Library" { en.skipDescendants() }
                continue
            }
            let ext = (name as NSString).pathExtension.lowercased()
            if LibraryScanner.audioExts.contains(ext) {
                out.append(full)
            }
        }
        return out
    }

    /// 推送扫描进度事件给前端（onScanEvent）
    ///
    /// ⚠️ 2026-11-08 修复「扫描进度条不动」：index.html 监听 window.__scanEvent，
    ///    之前推的是注入层空通道 mine.__emit_onScanEvent → 事件丢失。
    private func pushScanEvent(_ obj: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: obj),
              let js = String(data: d, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            Bridge.shared.webView?.evaluateJavaScript(
                "try{window.__scanEvent && window.__scanEvent(\(js));}catch(e){}") { _, _ in }
        }
    }
}
