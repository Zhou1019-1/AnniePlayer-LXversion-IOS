// 下载队列 —— 洛雪式任务管理
//
// UI（am-download.js）需要的接口：
//   dlAdd([{provider, quality, song, saveLrc, saveCover}])  → {added, skipped}
//   dlList()                                                → {items: [...]}
//   dlPause(id) / dlResume(id) / dlRemove(id) / dlRetryAll()
//   dlClear()                                               → 清空已完成
//   dlOpenFolder()                                          → 在 Finder 打开
//   onDlEvent(cb)                                           → 任务状态变化推送
//
// 任务状态：pending → downloading → done | error | paused

import Foundation

/// 下载任务
struct DlTask {
    let id: String
    var provider: String
    var quality: String
    var name: String
    var artist: String
    var album: String
    var cover: String        // 封面 URL / data URI（列表里显示用）
    var songJSON: [String: Any]
    var saveLrc: Bool
    var saveCover: Bool
    var status: String      // pending / downloading / done / error / paused
    var received: Int64
    var total: Int64
    var path: String
    var error: String
    /// 备注（已自动换源 / 已暂停可续传 / 标签嵌入失败等，给用户看的一句话）
    var note: String = ""
    /// 实际拿到的音质标签（如 320k / FLAC / 24bit/96kHz）
    var actualQuality: String = ""
    /// 从哪个平台换源过来的（空 = 没换源）
    var switchedFrom: String = ""

    var percent: Int {
        total > 0 ? Int(Double(received) / Double(total) * 100) : 0
    }

    func toJSON() -> [String: Any] {
        var d: [String: Any] = [
            "id": id, "provider": provider, "quality": quality,
            "name": name, "artist": artist, "album": album, "cover": cover,
            "status": status, "received": received, "total": total,
            // ⚠️ 2026-11-13：网页要显示「已下载 / 总大小（MB）」，
            //    额外给一对语义明确的字节字段（拿不到总大小时 totalBytes = 0）。
            //    received/total 保留，兼容旧前端。
            "receivedBytes": received, "totalBytes": max(0, total),
            "percent": percent,
        ]
        if !path.isEmpty { d["path"] = path }
        if !error.isEmpty { d["error"] = error }
        if !note.isEmpty { d["note"] = note }
        if !actualQuality.isEmpty { d["actualQuality"] = actualQuality }
        if !switchedFrom.isEmpty { d["switchedFrom"] = switchedFrom }
        return d
    }
}

final class DownloadQueue {
    static let shared = DownloadQueue()

    private var tasks: [DlTask] = []
    private var order: [String] = []
    // ⚠️ 2026-11-13：每个正在下载的任务对应一个取消令牌（真正断 URLSession 请求）
    private var cancels: [String: DlCancelToken] = [:]
    // 已请求取消的任务 id（run() 收尾时区分「用户取消」和「真失败」）
    private var cancelledIds = Set<String>()
    private let lock = NSLock()
    private var running = 0
    // ⚠️ 2026-10-23：并发数改为可配置（设置页「同时下载任务数」，默认 3）
    private var maxConcurrent = 3
    private var seq = 0

    private init() {
        loadPersisted()
    }

    // MARK: - 持久化
    //
    // ⚠️ 2026-10-22：队列存盘（用户要求「重启后不丢失」）。
    //    已完成的任务保留记录（显示 ✓ + 路径），未完成的重新排队。
    private var persistURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
            .appendingPathComponent("AnnieMac")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("downloads.json")
    }

    private func persist() {
        lock.lock()
        let arr = snapshotForDiskLocked()
        lock.unlock()
        writeDisk(arr)
    }

    private func writeDisk(_ arr: [[String: Any]]) {
        guard let data = try? JSONSerialization.data(withJSONObject: arr) else { return }
        try? data.write(to: persistURL)
    }

    // MARK: - 队列清洗（去重 / 清理失效记录）
    //
    // ⚠️ 2026-11-13 原生根治：历史脏数据（同一 id 多条、同一文件多任务、
    //    文件已被删掉的 done 记录）一旦进了 downloads.json，每次重启都会被原样恢复：
    //    · 同一 id 多条 → 列表里出现重复的「正在下载」任务
    //    · 文件已删除的 done → 重启后被重新标成 pending，又下载一遍
    //    网页侧按 id合并只是兜底，这里在原生层彻底收敛，并且保存时再挡一道。

    /// 任务「活跃度」：同 id / 同路径冲突时保留分数更高的那条。
    ///
    /// 取舍理由：
    ///   · done 且文件确实存在 = 已经下好的成果，最不该被丢掉（否则会重复下载）→ 最高
    ///   · downloading / pending = 还要干活的 → 次之（恢复后能继续跑）
    ///   · paused = 用户主动暂停，保留暂停意图
    ///   · error = 留着重试入口
    ///   · done 但文件不存在 = 无效记录 → 最低（随后会被清理掉）
    private static func activityScore(_ t: DlTask) -> Int {
        switch t.status {
        case "done":
            if !t.path.isEmpty, FileManager.default.fileExists(atPath: t.path) { return 50 }
            return 0
        case "downloading": return 40
        case "pending":     return 30
        case "paused":      return 20
        case "error":       return 10
        default:            return 0
        }
    }

    private struct SanitizeResult {
        var dupId = 0
        var dupPath = 0
        var missingDone = 0
        var changed: Bool { dupId > 0 || dupPath > 0 || missingDone > 0 }
    }

    /// 原地清洗 tasks / order。**调用方必须已持锁。**
    /// - Parameter dropMissingDone: true 时，把「done 但目标文件不存在」的记录整条移除
    ///   （loadPersisted 用；persist 时不动，避免运行中误删正在用的记录）
    private func sanitizeLocked(dropMissingDone: Bool) -> SanitizeResult {
        var res = SanitizeResult()

        // 1) 按 id 去重：同一 id 只保留「更活跃」的一条（同分保留先出现的，保证顺序稳定）
        var picked: [String: DlTask] = [:]
        var idOrder: [String] = []
        for t in tasks {
            if let prev = picked[t.id] {
                res.dupId += 1
                if Self.activityScore(t) > Self.activityScore(prev) { picked[t.id] = t }
            } else {
                picked[t.id] = t
                idOrder.append(t.id)
            }
        }

        // 2) 按文件路径去重：同一个目标文件只留一条任务（同一首歌别下两遍、别显示两行）
        var kept: [DlTask] = []
        var pathIndex: [String: Int] = [:]
        for id in idOrder {
            guard let t = picked[id] else { continue }
            if t.path.isEmpty {
                kept.append(t)
                continue
            }
            if let i = pathIndex[t.path] {
                res.dupPath += 1
                if Self.activityScore(t) > Self.activityScore(kept[i]) { kept[i] = t }
            } else {
                pathIndex[t.path] = kept.count
                kept.append(t)
            }
        }

        // 3) done 但文件没了 → 整条移除（**不要**重新下载：用户已经删了文件，就是不要了）
        if dropMissingDone {
            let before = kept.count
            kept.removeAll { t in
                guard t.status == "done" else { return false }
                // path 为空也无法证明文件存在 → 同样视为失效记录
                if t.path.isEmpty { return true }
                return !FileManager.default.fileExists(atPath: t.path)
            }
            res.missingDone = before - kept.count
        }

        if res.changed {
            tasks = kept
            order = kept.map { $0.id }
        }
        return res
    }

    private func logSanitize(_ res: SanitizeResult, where stage: String, remaining: Int) {
        guard res.changed else { return }
        let msg = "DownloadQueue[\(stage)]: 去重 id=\(res.dupId) 条, 同路径=\(res.dupPath) 条, "
            + "清理失效 done=\(res.missingDone) 条 → 现有 \(remaining) 个任务"
        NSLog("%@", msg)
        fputs("[DL] \(msg)\n", stderr)
    }

    /// 组装落盘数组。**调用方必须已持锁。** 写盘前再做一次兜底去重（id / 路径），
    /// 保证脏数据不会再被写进 downloads.json。
    private func snapshotForDiskLocked() -> [[String: Any]] {
        let res = sanitizeLocked(dropMissingDone: false)
        logSanitize(res, where: "persist", remaining: tasks.count)

        var out: [[String: Any]] = []
        var usedIds = Set<String>()
        var usedPaths = Set<String>()
        for id in order {
            guard usedIds.insert(id).inserted,
                  let t = tasks.first(where: { $0.id == id }) else { continue }
            if !t.path.isEmpty {
                guard usedPaths.insert(t.path).inserted else { continue }
            }
            var d = t.toJSON()
            d["song"] = t.songJSON      // 恢复时需要完整歌曲信息
            d["saveLrc"] = t.saveLrc
            d["saveCover"] = t.saveCover
            d["note"] = t.note
            d["actualQuality"] = t.actualQuality
            d["switchedFrom"] = t.switchedFrom
            out.append(d)
        }
        return out
    }

    private func loadPersisted() {
        guard let data = try? Data(contentsOf: persistURL),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        var maxSeq = 0
        lock.lock()
        for d in arr {
            guard let id = d["id"] as? String else { continue }
            // 记录历史 id 里的序号，避免重启后新任务撞上老 id（撞了会被判重复）
            if let dash = id.lastIndex(of: "-"), let n = Int(id[id.index(after: dash)...]) {
                maxSeq = max(maxSeq, n)
            }
            let st = (d["status"] as? String) ?? "pending"
            // 上次没跑完的 → 重新排队
            let status = (st == "done" || st == "error") ? st : "pending"
            let task = DlTask(
                id: id,
                provider: (d["provider"] as? String) ?? "",
                quality: (d["quality"] as? String) ?? "",
                name: (d["name"] as? String) ?? "",
                artist: (d["artist"] as? String) ?? "",
                album: (d["album"] as? String) ?? "",
                cover: (d["cover"] as? String) ?? Self.coverFromSong((d["song"] as? [String: Any]) ?? [:]),
                songJSON: (d["song"] as? [String: Any]) ?? [:],
                saveLrc: (d["saveLrc"] as? Bool) ?? true,
                saveCover: (d["saveCover"] as? Bool) ?? true,
                status: status,
                received: (d["received"] as? Int64) ?? 0,
                total: (d["total"] as? Int64) ?? 0,
                path: (d["path"] as? String) ?? "",
                error: (d["error"] as? String) ?? "",
                note: (d["note"] as? String) ?? "",
                actualQuality: (d["actualQuality"] as? String) ?? "",
                switchedFrom: (d["switchedFrom"] as? String) ?? "")
            tasks.append(task)
            order.append(id)
        }
        // ⚠️ 2026-11-13：原来的逻辑是「done 但文件不存在 → 标成 pending 重新下」，
        //    等于用户删过的文件每次重启都被悄悄再下一遍。现在改成直接清理出队列。
        let res = sanitizeLocked(dropMissingDone: true)
        seq = max(seq, maxSeq)
        let needRewrite = res.changed
        let arrForDisk = needRewrite ? snapshotForDiskLocked() : []
        let count = tasks.count
        lock.unlock()

        logSanitize(res, where: "load", remaining: count)
        // 清洗过就把干净数据落盘，否则下次重启又要再洗一遍
        if needRewrite { writeDisk(arrForDisk) }

        if count > 0 {
            fputs("DownloadQueue: 从磁盘恢复了 \(count) 个任务\n", stderr)
            pump()
        }
    }

    // MARK: - 对外接口

    /// 从 song 对象里提取封面地址（各平台字段名不同）
    static func coverFromSong(_ song: [String: Any]) -> String {
        if let c = song["cover"] as? String, !c.isEmpty { return c }
        if let c = song["img"] as? String, !c.isEmpty { return c }
        if let c = song["pic"] as? String, !c.isEmpty { return c }
        if let art = song["artwork"] as? [String: Any],
           let c = art["url"] as? String { return c }
        return ""
    }

    /// 设置并发数（设置页修改后即时生效）
    func setConcurrency(_ n: Int) {
        let v = max(1, min(10, n))
        lock.lock()
        maxConcurrent = v
        lock.unlock()
        emit()
        pump()
    }

    func add(_ items: [[String: Any]]) -> [String: Any] {
        var added = 0, skipped = 0
        lock.lock()
        for it in items {
            let provider = (it["provider"] as? String) ?? ""
            let quality = (it["quality"] as? String) ?? ""
            let song = (it["song"] as? [String: Any]) ?? [:]
            let name = (song["name"] as? String) ?? (it["name"] as? String) ?? ""
            let artist = (song["artist"] as? String)
                ?? (song["singer"] as? String) ?? (it["artist"] as? String) ?? ""
            let album = (song["album"] as? String)
                ?? (song["albumName"] as? String) ?? ""
            // 封面：各平台字段名不同（cover / img / pic / artwork）
            var cover = (song["cover"] as? String)
                ?? (song["img"] as? String) ?? (song["pic"] as? String) ?? ""
            if cover.isEmpty, let art = song["artwork"] as? [String: Any] {
                cover = (art["url"] as? String) ?? ""
            }
            let sid = Bridge.songIdentity(song)
            // 去重：同 provider + 同一个 song id + 同音质 且在队列里未完成
            let dup = tasks.contains {
                $0.provider == provider && $0.quality == quality
                && Bridge.songIdentity($0.songJSON) == sid
                && ($0.status == "pending" || $0.status == "downloading" || $0.status == "done")
            }
            if dup { skipped += 1; continue }
            /* 2026-11-14：同一首歌已经有「已完成」记录（哪怕音质不同）→ 直接替换掉旧记录，
             *   文件由 DownloadManager.uniqueURL 的覆盖逻辑处理，避免「已下载」里出现两条同名。 */
            let replaced = tasks.filter {
                $0.status == "done" && Bridge.songIdentity($0.songJSON) == sid
            }.map { $0.id }
            if !replaced.isEmpty {
                tasks.removeAll { replaced.contains($0.id) }
                order.removeAll { replaced.contains($0) }
            }
            seq += 1
            let id = "dl-\(Int(Date().timeIntervalSince1970))-\(seq)"
            tasks.append(DlTask(
                id: id, provider: provider, quality: quality,
                name: name, artist: artist, album: album, cover: cover,
                songJSON: song,
                saveLrc: (it["saveLrc"] as? Bool) ?? true,
                saveCover: (it["saveCover"] as? Bool) ?? true,
                status: "pending", received: 0, total: 0, path: "", error: ""))
            order.append(id)
            added += 1
        }
        lock.unlock()
        if added > 0 {
            emit()
            persist()
            pump()
        }
        return ["added": added, "skipped": skipped]
    }

    // ⚠️ 返回**裸数组**（2026-10-21）：UI 里 `dlTasks = l || []` 直接当数组用，
    //    之前返回 {items:[...]} 导致下载页永远是空的。
    func list() -> [[String: Any]] {
        lock.lock()
        let snap = order.compactMap { id in tasks.first { $0.id == id } }.map { $0.toJSON() }
        lock.unlock()
        return snap
    }

    /// 暂停任务
    ///
    /// ⚠️ 2026-11-16：原来只处理 `pending`，正在下载的任务点暂停**完全没反应**
    ///   （用户看到的就是「点了没反应」）。现在 downloading 也真正中断请求，
    ///   但**保留 `.part` 半成品**（token.cancel(keepPartial: true)），继续时接着下。
    func pause(_ id: String) {
        var token: DlCancelToken? = nil
        var changed = false
        lock.lock()
        if let i = tasks.firstIndex(where: { $0.id == id }) {
            if tasks[i].status == "pending" {
                tasks[i].status = "paused"
                tasks[i].note = "已暂停"
                changed = true
            } else if tasks[i].status == "downloading" {
                tasks[i].status = "paused"
                tasks[i].note = "正在暂停…"
                token = cancels[id]
                changed = true
            }
        }
        lock.unlock()
        if let token { token.cancel(keepPartial: true) }
        if changed { emit(); persist() }
    }

    /// 恢复/重试任务
    ///
    /// ⚠️ 2026-10-23 修复「重试按钮没反应」：
    ///   原来这里只处理 `paused` 状态，但下载页「重试」按钮（出错任务）调用的是
    ///   同一个 dlResume → 状态是 `error` 不满足条件 → 什么都不做 → 按钮点了没反应。
    ///   现在 error 也允许重试：状态回 pending、清空错误和进度、重新调度。
    ///   注意 run() 的 catch 分支已经把 running 减回 1，pump() 能正常调度。
    func resume(_ id: String) {
        lock.lock()
        if let i = tasks.firstIndex(where: { $0.id == id }),
           tasks[i].status == "paused" || tasks[i].status == "error" {
            tasks[i].status = "pending"
            tasks[i].error = ""
            tasks[i].note = "继续下载（断点续传）"
            // ⚠️ 2026-11-16：不再清零 received/total —— 有 .part 时续传进度要能接着显示；
            //    真的从头下载时 DownloadManager 会用实际字节数覆盖。
        }
        lock.unlock()
        emit(); persist(); pump()
    }

    /// 删除任务
    ///
    /// ⚠️ 2026-11-13 修复：
    ///   原来这里硬性跳过 `downloading`（`$0.status != "downloading"`），但 `order` 照样被删掉
    ///   → 正在下载的任务既删不掉、又从列表里消失，底层还在默默下完（脏数据）。
    ///   现在 downloading 直接走 cancel 链路（真正中断请求 + 不落盘）。
    func remove(_ id: String) {
        lock.lock()
        let st = tasks.first { $0.id == id }?.status
        lock.unlock()
        if st == "downloading" {
            _ = cancel(ids: [id])
            return
        }
        lock.lock()
        let target = tasks.first { $0.id == id }
        tasks.removeAll { $0.id == id }
        order.removeAll { $0 == id }
        lock.unlock()
        // 用户主动移除任务 → 连半成品一起删（暂停/继续才会保留 .part）
        if let target { Self.discardPart(for: target) }
        emit()
        persist()
    }

    /// 删除任务对应的 .part / .part.json（按当前命名设置推算，推算不到就跳过）
    static func discardPart(for t: DlTask) {
        let dir = DownloadManager.shared.dir
        let st = DownloadSettings.shared
        let base = DownloadManager.composeBaseName(name: t.name, singer: t.artist,
                                                   format: st.fileNameFmt)
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for f in files where f.hasPrefix(base + ".") && f.contains(".part") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// 取消下载（2026-11-13 新增，对应桥接方法 dlCancel）
    ///   · pending / paused / error → 还没真正写文件，直接从队列移除
    ///   · downloading             → 真正中断底层 URLSession 请求（token.cancel()）、
    ///                               状态标记 cancelled、半成品由 DownloadManager 删除
    ///   · done                    → 不支持取消，返回明确错误
    func cancel(ids: [String]) -> [String: Any] {
        var tokens: [DlCancelToken] = []
        var removedQueued: [String] = []
        var cancelledRunning: [String] = []
        var rejected: [String] = []
        var missing: [String] = []
        var discarded: [DlTask] = []

        lock.lock()
        for id in ids {
            guard let i = tasks.firstIndex(where: { $0.id == id }) else {
                missing.append(id)
                continue
            }
            let st = tasks[i].status
            if st == "downloading" {
                if let tok = cancels[id] { tokens.append(tok) }
                cancelledIds.insert(id)
                tasks[i].status = "cancelled"   // 先标记，run() 收尾时据此不报错
                tasks.remove(at: i)
                order.removeAll { $0 == id }
                cancelledRunning.append(id)
            } else if st == "done" {
                rejected.append(id)
            } else {
                // pending / paused / error：任务还没在跑，连半成品一起清掉
                let dropped = tasks[i]
                tasks.remove(at: i)
                order.removeAll { $0 == id }
                removedQueued.append(id)
                discarded.append(dropped)
            }
        }
        lock.unlock()

        // 真正中断请求放在锁外，避免 completion handler 回调过来时死锁
        for tok in tokens { tok.cancel() }
        for t in discarded { Self.discardPart(for: t) }

        if !cancelledRunning.isEmpty || !removedQueued.isEmpty {
            emit()
            persist()
            pump()
            return ["ok": true,
                    "cancelled": cancelledRunning,
                    "removed": removedQueued,
                    "missing": missing]
        }
        if !rejected.isEmpty {
            return ["ok": false, "error": "已下载完成的任务不能取消", "rejected": rejected]
        }
        return ["ok": false,
                "error": missing.isEmpty ? "没有可取消的任务"
                                         : "任务不存在：\(missing.joined(separator: ","))"]
    }

    func retryAll() {
        lock.lock()
        for i in tasks.indices where tasks[i].status == "error" {
            tasks[i].status = "pending"
            tasks[i].error = ""
            tasks[i].received = 0
            tasks[i].total = 0
        }
        lock.unlock()
        emit(); persist(); pump()
    }

    func clear() -> [String: Any] {
        lock.lock()
        let before = tasks.count
        let doneIds = Set(tasks.filter { $0.status == "done" || $0.status == "error" }.map { $0.id })
        tasks.removeAll { doneIds.contains($0.id) }
        order.removeAll { doneIds.contains($0) }
        let removed = before - tasks.count
        lock.unlock()
        emit()
        persist()
        return ["ok": true, "removed": removed]
    }

    func openFolder() {
        let dir = DownloadManager.shared.dir
        // macOS: Finder 打开；iOS: 分享面板兜底（沙盒内没有 Finder）
        Platform.openDirectory(path: dir.path)
    }

    // MARK: - 执行

    private func pump() {
        lock.lock()
        var toStart: [DlTask] = []
        while running < maxConcurrent {
            guard let idx = tasks.firstIndex(where: { $0.status == "pending" }) else { break }
            tasks[idx].status = "downloading"
            running += 1
            toStart.append(tasks[idx])
        }
        lock.unlock()
        if toStart.isEmpty { return }
        emit()
        for t in toStart {
            Task.detached { [weak self] in
                await self?.run(t)
            }
        }
    }

    // MARK: - 任务执行（2026-11-16 重写）

    /// 任务级失败：带「是否允许跨平台自动换源」
    private struct DlFailure: LocalizedError {
        let message: String
        var allowSwitch: Bool = true
        var errorDescription: String? { message }
    }

    private struct ResolvedSource {
        var url: String
        var info: [String: Any]
        /// 实际命中的平台（换源后与任务 provider 可能不同）
        var provider: String
    }

    private struct LyricBundle {
        var lrc = ""
        var tlyric = ""
        var awlrc = ""
        var isEmpty: Bool { lrc.isEmpty && tlyric.isEmpty && awlrc.isEmpty }
    }

    private func run(_ t: DlTask) async {
        // ⚠️ 2026-11-13：先挂上取消令牌，dlCancel / dlPause 才能中断这一次下载。
        //    同时处理竞态：pump() 已把状态改成 downloading，但 run 还没开始就被取消
        //    → 直接收尾，别白下载一遍再删文件。
        let token = DlCancelToken()
        lock.lock()
        let preCancelled = cancelledIds.remove(t.id) != nil
        if preCancelled {
            tasks.removeAll { $0.id == t.id }
            order.removeAll { $0 == t.id }
            running -= 1
        } else {
            cancels[t.id] = token
        }
        lock.unlock()
        if preCancelled {
            fputs("[DL] 已取消（尚未开始）: \(t.name)\n", stderr)
            emit()
            persist()
            pump()
            return
        }

        var work = t
        var switched = false
        var downgraded = false
        var finalFile: URL? = nil
        var finalSize: Int64 = 0
        var note = ""
        var lastError = ""

        while true {
            do {
                let r = try await performDownload(work, token: token)
                finalFile = r.file
                finalSize = r.bytes
                note = r.note
                break
            } catch {
                if token.isCancelled { lastError = error.localizedDescription; break }
                let failure = error as? DlFailure
                lastError = failure?.message ?? error.localizedDescription
                let allow = failure?.allowSwitch ?? true
                let switchedFromProvider = work.provider
                if allow, !switched, Self.switchableProviders.contains(work.provider) {
                    if let repl = await findReplacement(for: work, token: token) {
                        if token.isCancelled { break }
                        lock.lock()
                        if let i = tasks.firstIndex(where: { $0.id == t.id }) {
                            tasks[i].provider = repl.provider
                            tasks[i].songJSON = repl.song
                            tasks[i].switchedFrom = work.provider
                            tasks[i].error = ""
                        }
                        lock.unlock()
                        fputs("[DL] 自动换源 \(work.provider) → \(repl.provider): \(work.name)\n", stderr)
                        work.provider = repl.provider
                        work.songJSON = repl.song
                        switched = true
                        note = "已自动换源：\(Self.providerName(switchedFromProvider)) → "
                            + Self.providerName(repl.provider)
                        lastError = ""
                        emit(); persist()
                        continue
                    }
                    lastError = "\(lastError)；\(switchFailureMessage(task: work, tried: Self.switchableProviders.filter { $0 != work.provider }))"
                }
                // 高音质拿不到（锁定音质失败 / VIP 没 flac / 源不给直链）→ 自动降档重试：
                // 无损 → 320k → 128k，至少让能下的歌下下来
                if !downgraded {
                    let tier = Self.qualityTier(work.quality)
                    let next: String? = tier >= 3 ? "320k" : (tier >= 2 ? "128k" : nil)
                    if let next {
                        downgraded = true
                        work.quality = next
                        lock.lock()
                        if let i = tasks.firstIndex(where: { $0.id == t.id }) { tasks[i].quality = next }
                        lock.unlock()
                        lastError = ""
                        note = "高音质不可用，已降档到 \(next)"
                        emit(); persist()
                        continue
                    }
                }
                break
            }
        }

        // ---- 收尾 ----
        lock.lock()
        cancels.removeValue(forKey: t.id)
        let wasCancelled = cancelledIds.remove(t.id) != nil
        let idx = tasks.firstIndex(where: { $0.id == t.id })
        if wasCancelled || (token.isCancelled && !token.preservesPartial) {
            // 用户取消：任务已被移出队列，什么都不留
            tasks.removeAll { $0.id == t.id }
            order.removeAll { $0 == t.id }
        } else if token.isCancelled && token.preservesPartial {
            // 暂停：保留任务 + .part，状态 stopped/paused，下次继续能续传
            if let i = idx {
                tasks[i].status = "paused"
                tasks[i].error = ""
                tasks[i].note = "已暂停，已下载 \(DownloadManager.humanSize(tasks[i].received))，继续可续传"
            }
        } else if let file = finalFile, let i = idx {
            tasks[i].status = "done"
            tasks[i].path = file.path
            if finalSize > 0 {
                tasks[i].total = finalSize
                tasks[i].received = finalSize
            } else {
                if tasks[i].total <= 0 { tasks[i].total = 1 }
                tasks[i].received = tasks[i].total
            }
            if !note.isEmpty { tasks[i].note = note }
            tasks[i].error = ""
        } else if let i = idx {
            tasks[i].status = "error"
            // 换过源还是失败 → 说清楚「换到哪了」，别让用户以为还是原平台的问题
            if switched, !note.isEmpty, !lastError.contains(note) {
                tasks[i].error = "\(note)；\(lastError)"
            } else {
                tasks[i].error = lastError
            }
        }
        running -= 1
        lock.unlock()

        // 取消竞态：文件已落盘但任务已被移除 → 删文件，不入库、不弹「下载完成」
        if wasCancelled, let file = finalFile {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.deletingPathExtension().appendingPathExtension("lrc"))
            for e in ["jpg", "jpeg", "png"] {
                try? FileManager.default.removeItem(
                    at: file.deletingPathExtension().appendingPathExtension(e))
            }
            fputs("[DL] 已取消，删除刚落盘的文件: \(file.path)\n", stderr)
            emit(); persist(); pump()
            return
        }

        if let file = finalFile, !wasCancelled {
            var dur: Double = 0
            if let iv = t.songJSON["interval"] as? String, let v = Double(iv) { dur = v }
            else if let iv = t.songJSON["interval"] as? Int { dur = Double(iv) }
            else if let iv = t.songJSON["duration"] as? Double { dur = iv }
            else if let iv = t.songJSON["duration"] as? Int { dur = Double(iv) }
            LibraryStore.shared.addTrack([
                "path": file.path,
                "name": t.name,
                "title": t.name,
                "artist": t.artist,
                "album": t.album,
                "dur": dur,
                "size": finalSize,
                "provider": work.provider,
            ])
            fputs("\n[DL] 已入库: \(t.name) → \(file.path) (\(finalSize) 字节)\n", stderr)
            emit(); persist(); pump()
            return
        }

        if token.isCancelled {
            fputs("[DL] \(token.preservesPartial ? "已暂停" : "已取消"): \(t.name)\n", stderr)
        } else {
            fputs("[DL] 下载失败: \(t.name) → \(lastError)\n", stderr)
        }
        emit(); persist(); pump()
    }

    // MARK: - 一次下载（可能被换源后重复调用）

    private struct DownloadOutcomeEx {
        var file: URL
        var bytes: Int64
        var note: String = ""
    }

    private func performDownload(_ t: DlTask, token: DlCancelToken) async throws -> DownloadOutcomeEx {
        let st = DownloadSettings.shared

        // 1. 拿播放地址（下载必须和播放走同一套接口）
        let src = try await resolveSource(task: t)
        // 2. 锁定音质：拿不到所选音质就报错，不静默降级保存
        try checkQuality(task: t, src: src)

        // 3. 扩展名：优先「真实链接后缀」，再按服务端返回的 format
        var ext = "mp3"
        let urlLower = src.url.lowercased()
        let fmt = ((src.info["format"] as? String) ?? "").lowercased()
        if fmt == "flac" || urlLower.contains(".flac") { ext = "flac" }
        else if fmt == "aac" || fmt == "m4a" || fmt == "mp4"
             || urlLower.contains(".m4a") || urlLower.contains(".mp4") { ext = "m4a" }
        if (src.info["quality"] as? String) == "alac" { ext = "m4a" }

        // 4. 歌词 / 封面：只有「要嵌入」或「要旁挂」时才去取，省请求
        let needLyric = st.saveLrcFile || st.embedLrc || st.embedTLrc || st.embedAwlrc
        let needCover = st.saveCoverFile || st.embedCover
        var lyrics = LyricBundle()
        if needLyric {
            lyrics = await fetchLyrics(task: t)
        }
        var coverURL = ""
        if needCover {
            if let pc = await SourceAPI.shared.picture(args: [sourceArgs(for: t)])
                as? [String: Any],
               let cu = pc["url"] as? String, !cu.isEmpty {
                coverURL = cu
            } else {
                coverURL = t.cover
            }
        }
        if token.isCancelled { throw DownloadManager.cancelledError() }

        // 5. 下游需要的旁挂歌词文本（主歌词 + 可选翻译）
        var sidecar: String? = nil
        if st.saveLrcFile, !lyrics.lrc.isEmpty {
            var text = lyrics.lrc
            if st.lrcTLrc, !lyrics.tlyric.isEmpty {
                text += "\n" + lyrics.tlyric
            }
            sidecar = text
        }

        // 6. 下载（.part 断点续传 + 链接过期重新取址 + 文件头校验）
        var req = DlRequest(url: src.url, name: t.name, singer: t.artist,
                            album: t.album, ext: ext)
        req.skipExisting = st.skipExisting
        req.sidecarLrc = sidecar
        req.coverURL = (st.saveCoverFile && !coverURL.isEmpty) ? coverURL : nil
        req.coverReferer = Self.referer(for: t.provider)
        req.cancelToken = token
        req.verifyHeader = st.verifyHeader
        req.progress = { [weak self] prog in
            self?.updateProgress(t.id, prog)
        }
        req.refetchURL = { [weak self] in
            guard let self else {
                throw NSError(domain: "DL", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "下载器已释放"])
            }
            let fresh = try await self.resolveSource(task: t)
            self.lock.lock()
            if let i = self.tasks.firstIndex(where: { $0.id == t.id }) {
                self.tasks[i].actualQuality = Self.qualityLabel(fresh.info)
            }
            self.lock.unlock()
            return fresh.url
        }
        let res = try await DownloadManager.shared.download(req)

        // 7. 嵌入标签（封面 / 歌词 / 翻译 / 逐字）；macOS 用 ffmpeg -c copy
        var note = ""
        if res.skipped {
            note = "文件已存在，跳过下载"
            return DownloadOutcomeEx(file: res.url, bytes: res.bytes, note: note)
        }
        if st.embedCover || st.embedLrc || st.embedTLrc || st.embedAwlrc {
            let er = await embedTags(file: res.url, task: t, lyrics: lyrics,
                                     coverURL: coverURL)
            if let why = er.error {
                note = note.isEmpty ? "标签嵌入失败：\(why)" : (note + "；标签嵌入失败：\(why)")
                fputs("[DL] \(note)\n", stderr)
            } else if let n = er.note {
                note = note.isEmpty ? n : (note + "；" + n)
            }
        }
        return DownloadOutcomeEx(file: res.url, bytes: res.bytes, note: note)
    }

    /// 各平台下载地址解析（原 run() 里的地址逻辑，抽出来给「首次」和「重新取址」共用）
    private func resolveSource(task t: DlTask) async throws -> ResolvedSource {
        let urlArgs = sourceArgs(for: t)
        var ur: [String: Any] = [:]
        if Self.switchableProviders.contains(t.provider) {
            var info = t.songJSON
            info["source"] = t.provider
            info["quality"] = t.quality
            if let r = await SourceAPI.shared.songURL(args: [info]) as? [String: Any],
               let u = r["url"] as? String, !u.isEmpty {
                ur = r
            }
        }
        if ur["url"] == nil || ((ur["url"] as? String) ?? "").isEmpty, t.provider == "wy" {
            // 网易云：向网易云要直链
            let sid = (t.songJSON["songmid"] as? String) ?? (t.songJSON["hash"] as? String) ?? (t.songJSON["id"] as? String) ?? ""
            let br: Int = Self.qualityTier(t.quality) >= 3 ? 999000 : (Self.qualityTier(t.quality) >= 2 ? 320000 : 128000)
            if !sid.isEmpty {
                let u = await V1NetEaseService.shared.songURL(id: sid, br: br)
                if !u.isEmpty { ur = ["url": u, "provider": "wy", "quality": t.quality] }
            }
        }
        if ur["url"] == nil || ((ur["url"] as? String) ?? "").isEmpty {
            if t.provider == "kw" {
                let rid = (t.songJSON["rid"] as? String)
                    ?? (t.songJSON["songmid"] as? String)
                    ?? (t.songJSON["hash"] as? String) ?? ""
                guard !rid.isEmpty else {
                    throw DlFailure(message: "酷我：缺少歌曲 ID（rid），无法下载")
                }
                ur = await KuwoService.shared.songURL(rid: rid, quality: t.quality)
            } else if t.provider == "kg" {
                let hash = (t.songJSON["hash"] as? String)
                    ?? (t.songJSON["songmid"] as? String) ?? ""
                guard !hash.isEmpty else {
                    throw DlFailure(message: "酷狗：缺少歌曲 ID（hash），无法下载")
                }
                let extra = (t.songJSON["_kg"] as? [String: Any]) ?? [:]
                ur = await KugouService.shared.songURL(hash: hash, quality: t.quality, extra: extra)
            } else {
                let u = await SourceAPI.shared.songURL(args: [urlArgs])
                ur = (u as? [String: Any]) ?? [:]
            }
        }
        guard let urlStr = ur["url"] as? String, !urlStr.isEmpty else {
            let why = (ur["error"] as? String) ?? (ur["message"] as? String)
            throw DlFailure(message: "\(Self.providerName(t.provider))拿不到下载地址"
                            + (why.map { "：\($0)" } ?? ""))
        }
        lock.lock()
        if let i = tasks.firstIndex(where: { $0.id == t.id }) {
            tasks[i].actualQuality = Self.qualityLabel(ur)
        }
        lock.unlock()
        return ResolvedSource(url: urlStr, info: ur, provider: t.provider)
    }

    private func sourceArgs(for t: DlTask) -> [String: Any] {
        ["provider": t.provider, "source": t.provider,
         "song": t.songJSON, "quality": t.quality]
    }

    // MARK: - 音质锁定

    private static let switchableProviders: Set<String> = ["kw", "kg", "wy", "tx", "mg"]

    private static func providerName(_ p: String) -> String {
        switch p {
        case "kw": return "酷我"
        case "kg": return "酷狗"
        case "wy": return "网易云"
        case "tx": return "QQ 音乐"
        case "mg": return "咪咕"
        case "alac": return "Apple Music"
        case "qobuz": return "Qobuz"
        default: return p.isEmpty ? "音源" : p
        }
    }

    private static func qualityTier(_ q: String) -> Int { DlRules.qualityTier(q) }

    private static func resolvedTier(_ info: [String: Any], url: String) -> Int {
        DlRules.resolvedTier(info, url: url)
    }

    private static func qualityLabel(_ info: [String: Any]) -> String {
        DlRules.qualityLabel(info)
    }

    /// 锁定音质：请求无损/Hi-Res 却只拿到有损 → 明确报错（可换源再试）
    private func checkQuality(task t: DlTask, src: ResolvedSource) throws {
        guard DownloadSettings.shared.lockQuality else { return }
        let want = Self.qualityTier(t.quality)
        guard want >= 2 else { return }               // 128k 不锁（本来就是兜底档）
        let got = Self.resolvedTier(src.info, url: src.url)
        guard got > 0 else { return }                 // 服务端没给音质信息 → 不误判
        if got < want {
            let gotLabel = Self.qualityLabel(src.info)
            let gotText = gotLabel.isEmpty ? (got >= 3 ? "有损音质" : "低音质文件") : gotLabel
            throw DlFailure(
                message: "锁定音质失败：请求 \(t.quality)，平台只返回 \(gotText)"
                    + "（未保存低音质文件）。可在「设置 → 下载 → 锁定音质」关闭后重试",
                allowSwitch: true)
        }
    }

    // MARK: - 跨平台自动换源（严格校验：同名 + 同艺人 + 时长 ±3 秒）

    private struct Replacement {
        var provider: String
        var song: [String: Any]
    }

    private static func duration(of song: [String: Any]) -> Double {
        DlRules.duration(of: song)
    }

    private static func isStrictMatch(original: DlTask, candidate: [String: Any]) -> Bool {
        DlRules.isStrictMatch(name: original.name,
                              artist: original.artist,
                              duration: DlRules.duration(of: original.songJSON),
                              candidate: candidate)
    }

    private func findReplacement(for t: DlTask, token: DlCancelToken) async -> Replacement? {
        guard Self.switchableProviders.contains(t.provider) else { return nil }
        guard !t.name.isEmpty, !t.artist.isEmpty,
              Self.duration(of: t.songJSON) > 0 else { return nil }
        let keyword = "\(t.name) \(t.artist)"
        let providers = ["kg", "wy", "tx", "mg", "kw"].filter { $0 != t.provider }
        for p in providers {
            if token.isCancelled { return nil }
            let raw = await SourceAPI.shared.search(args: [[
                "provider": p, "keywords": keyword, "page": 1, "limit": 20,
            ]])
            guard let dict = raw as? [String: Any],
                  let songs = dict["songs"] as? [[String: Any]], !songs.isEmpty else { continue }
            for s in songs where Self.isStrictMatch(original: t, candidate: s) {
                fputs("[DL] 换源候选命中 \(p): \((s["name"] as? String) ?? "") / "
                      + "\((s["artist"] as? String) ?? "") / \(Self.duration(of: s))s\n", stderr)
                return Replacement(provider: p, song: s)
            }
        }
        return nil
    }

    private func switchFailureMessage(task t: DlTask, tried: [String]) -> String {
        let names = tried.map { Self.providerName($0) }.joined(separator: "、")
        var why = ""
        if t.name.isEmpty || t.artist.isEmpty { why = "（原曲信息缺少歌名或艺人，无法校验）" }
        else if Self.duration(of: t.songJSON) <= 0 { why = "（原曲没有时长信息，无法校验 ±3 秒）" }
        return "自动换源已停止：未找到同名、同艺人且时长相差 ±3 秒以内的曲目"
            + "（原平台：\(Self.providerName(t.provider))；已查：\(names)）\(why)。"
            + "为避免下载到错误版本，未做替换"
    }

    // MARK: - 歌词

    /// 取主歌词 / 翻译 / 逐字（逐字歌词只有少数源给，没有就留空，不编造）
    private func fetchLyrics(task t: DlTask) async -> LyricBundle {
        var bundle = LyricBundle()
        let attempts: [[String: Any]] = [
            sourceArgs(for: t),
            ["provider": t.provider, "source": t.provider, "song": t.songJSON],
            ["provider": t.provider, "song": t.songJSON, "quality": "320k"],
            ["provider": t.provider, "song": t.songJSON],
        ]
        for a in attempts {
            guard let ly = await SourceAPI.shared.lyric(args: [a]) as? [String: Any] else { continue }
            func text(_ keys: [String]) -> String {
                for k in keys {
                    if let v = ly[k] as? String,
                       !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return v
                    }
                }
                return ""
            }
            let lrc = text(["lrc", "lyric", "lyrics"])
            let tl = text(["tlyric", "translation", "lyricsTranslation"])
            let aw = text(["awlrc", "ylrc", "wlyric", "lyricsWord"])
            if !lrc.isEmpty || !tl.isEmpty || !aw.isEmpty {
                bundle.lrc = lrc
                bundle.tlyric = tl
                bundle.awlrc = aw
                return bundle
            }
        }
        return bundle
    }

    // MARK: - 嵌入标签

    private static func referer(for provider: String) -> String? {
        switch provider {
        case "kw": return "https://www.kuwo.cn/"
        case "kg": return "https://www.kugou.com/"
        case "wy": return "https://music.163.com/"
        case "mg": return "https://music.migu.cn/"
        case "tx": return "https://y.qq.com/"
        default: return nil
        }
    }

    private struct EmbedResult {
        var error: String? = nil
        var note: String? = nil
    }

    /// 把封面 / 歌词 / 翻译 / 逐字写进文件标签
    private func embedTags(file: URL, task t: DlTask, lyrics: LyricBundle,
                           coverURL: String) async -> EmbedResult {
        let st = DownloadSettings.shared
        var fields: [String: Any] = [
            "path": file.path,
            "title": t.name,
        ]
        if !t.artist.isEmpty { fields["artist"] = t.artist }
        if !t.album.isEmpty { fields["album"] = t.album }
        if let aa = t.songJSON["albumArtist"] as? String, !aa.isEmpty {
            fields["albumArtist"] = aa
        }
        if let track = t.songJSON["track"] as? String, !track.isEmpty {
            fields["track"] = track
        } else if let track = t.songJSON["track"] as? Int {
            fields["track"] = String(track)
        }
        if let date = t.songJSON["date"] as? String, !date.isEmpty {
            fields["date"] = date
        }
        if st.embedLrc, !lyrics.lrc.isEmpty { fields["lyrics"] = lyrics.lrc }
        if st.embedTLrc, !lyrics.tlyric.isEmpty { fields["lyricsTranslation"] = lyrics.tlyric }
        if st.embedAwlrc, !lyrics.awlrc.isEmpty { fields["lyricsWord"] = lyrics.awlrc }

        // 封面：旁挂已经存了就直接用；没开旁挂就临时下一份
        var coverFile: String? = nil
        var tempCover: URL? = nil
        if st.embedCover, !coverURL.isEmpty {
            let dir = file.deletingLastPathComponent()
            let stem = file.deletingPathExtension().lastPathComponent
            for e in ["jpg", "jpeg", "png"] {
                let p = dir.appendingPathComponent("\(stem).\(e)")
                if FileManager.default.fileExists(atPath: p.path) { coverFile = p.path; break }
            }
            if coverFile == nil,
               let data = await DownloadManager.fetchCover(coverURL, referer: Self.referer(for: t.provider)),
               data.count > 1000 {
                let isPNG = data.count > 8 && data[data.startIndex] == 0x89
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("annie-cover-\(UUID().uuidString).\(isPNG ? "png" : "jpg")")
                if (try? data.write(to: tmp)) != nil {
                    coverFile = tmp.path
                    tempCover = tmp
                }
            }
        }
        let hasLyrics = (fields["lyrics"] != nil) || (fields["lyricsTranslation"] != nil)
            || (fields["lyricsWord"] != nil)
        guard coverFile != nil || hasLyrics || fields["albumArtist"] != nil else {
            if tempCover != nil { try? FileManager.default.removeItem(at: tempCover!) }
            return EmbedResult()
        }

        #if os(macOS)
        let r = TagWriter.write(path: file.path, fields: fields, coverFile: coverFile)
        if tempCover != nil { try? FileManager.default.removeItem(at: tempCover!) }
        if r.ok {
            if !r.dropped.isEmpty {
                return EmbedResult(note: "该格式(.\(file.pathExtension))不支持嵌入"
                                   + r.dropped.joined(separator: "、") + "（旁挂 .lrc 已保留）")
            }
            return EmbedResult()
        }
        return EmbedResult(error: r.reason ?? "未知原因")
        #else
        // iOS：AVFoundation 只认 m4a/mp4，歌词类字段写不进去 → 明确说明
        let r = await MediaTagService.shared.tagEdit(fields)
        if tempCover != nil { try? FileManager.default.removeItem(at: tempCover!) }
        if r["ok"] as? Bool == true { return EmbedResult() }
        return EmbedResult(error: (r["reason"] as? String) ?? "未知原因")
        #endif
    }

    /// 节流时间戳：每个任务最多 10 次/秒的 progress 推送
    private var lastProgressAt: [String: TimeInterval] = [:]

    private func updateProgress(_ id: String, _ p: DownloadProgress) {
        // countOfBytesExpectedToReceive 拿不到总大小时是 -1 → 统一归 0
        let total = max(0, p.total)
        lock.lock()
        if let i = tasks.firstIndex(where: { $0.id == id }) {
            tasks[i].received = p.received
            tasks[i].total = total
        }
        lock.unlock()

        // ⚠️ 2026-10-23 修复「下载中没有实时进度条和百分比」：
        //    原来这里每次收到下载块都调 emit() —— 发的是**全量 tasks 快照**
        //    （序列化所有任务 + 前端 renderView 全量重绘），
        //    频次高达每秒几十次 → IPC 堆积、表格闪烁、进度条根本追不上。
        //    现在改成发轻量 progress 事件（只含 id/received/total），
        //    前端 updateProgress() 原地改进度条宽度和百分比，不重绘表格。
        //    并且做 10 次/秒 节流，避免高频 IPC。
        let now = Date().timeIntervalSince1970
        lock.lock()
        // ⚠️ 2026-10-23：节流放宽到 0.25 秒（4 次/秒）。
        //    用户反馈「如果占用资源比较多就分段显示进度条也可以，至少让人知道」——
        //    4 次/秒足够看出进度在动，IPC 压力也比 10 次/秒小很多。
        if let last = lastProgressAt[id], now - last < 0.25 {
            lock.unlock()
            return
        }
        lastProgressAt[id] = now
        lock.unlock()

        let payload: [String: Any] = [
            "type": "progress", "id": id,
            "received": p.received, "total": total,
            // 2026-11-13：网页显示「已下载 / 总大小（MB）」用这一对
            "receivedBytes": p.received, "totalBytes": total,
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: payload),
              let js = String(data: d, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            // 主下载页事件 + 单曲下载按钮进度事件（am-stream.js 用后者更新 ⬇ 按钮百分比）
            let extra = "var d=" + js + ";"
                + "if(window.mine&&window.mine.__emit_onStreamDownloadProgress){"
                + "window.mine.__emit_onStreamDownloadProgress({key:d.id,received:d.received,total:d.total});}"
            Bridge.shared.webView?.evaluateJavaScript(
                "window.__amDlEvent && window.__amDlEvent(\(js));" + extra) { _, _ in }
        }
    }

    // MARK: - 推送给 UI

    private func emit() {
        let snapshot = list()
        guard let d = try? JSONSerialization.data(withJSONObject: snapshot),
              let js = String(data: d, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            // ⚠️ UI 期望 {type:'tasks', tasks:[...]}（2026-10-21）
            Bridge.shared.webView?.evaluateJavaScript(
                "window.__amDlEvent && window.__amDlEvent({type:'tasks', tasks:\(js)});") { _, _ in }
        }
    }
}

private extension DlTask {
    mutating func percentDone() {
        if total > 0 { received = total }
    }
}
