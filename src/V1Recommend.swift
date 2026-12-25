import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 喜好推荐（P0：埋点 + 规则打分 + 队列续推）
//
// 设计依据：records 里的《自制推送算法-设计-20261204》。
// 这一版只做三件事：
//   1) 记录曝光/播放/跳过/循环（后面调权重的唯一依据）；
//   2) 用「本地画像 + 平台公开数据」出候选并打分（同艺人 / 同专辑 / 榜单 / 探索）；
//   3) 给队列续推一批，凑不够就不推（宁可没有，不要错）。
//
// 所有数据只在本机，不上传。

enum V1RecKind: String {
    case exposure          // 推荐批次曝光
    case play              // 真的开始播了
    case skip              // 起播 < 20 秒就切走
    case repeatPlay = "repeat"
    case dislike
}

struct V1RecEvent {
    var kind: V1RecKind
    var title: String
    var artist: String
    var provider: String
    var strategy: String
    var batch: String
    var at: Double
}

/// 一条候选（song 是播放器认识的 song dict，带 reason/strategy 供列表展示）
struct V1RecItem {
    var song: [String: Any]
    var reason: String
    var strategy: String
    var score: Double
}

enum V1RecNorm {
    /// 标题归一化：小写、去括号内容、去空格与标点（与 AM / XY 的口径一致）
    static func text(_ s: String) -> String {
        var t = s.lowercased()
        t = t.replacingOccurrences(of: "（[^）]*）", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "【[^】]*】", with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: "\\[[^\\]]*\\]", with: "", options: .regularExpression)
        let dropSet: Set<Character> = [" ", "'", "\u{2019}", "`", "·", "・", "~", "～", "!", "！", "?", "？", ".", "。", ",", "，", "、"]
        t = String(t.filter { ch in !dropSet.contains(ch) && !ch.isWhitespace })
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 取第一歌手：`/ 、 , &` 切分
    static func artist(_ s: String) -> String {
        for sep in ["/", "、", ",", "&"] {
            if let r = s.range(of: sep) { return String(s[..<r.lowerBound]).trimmingCharacters(in: .whitespaces) }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    static func title(of song: [String: Any]) -> String {
        (song["title"] as? String) ?? (song["name"] as? String) ?? ""
    }
    static func artist(of song: [String: Any]) -> String {
        (song["artist"] as? String) ?? (song["singer"] as? String) ?? ""
    }
    static func provider(of song: [String: Any]) -> String {
        (song["provider"] as? String) ?? (song["source"] as? String) ?? "kg"
    }
    static func key(title: String, artist: String) -> String {
        "\(text(title))|\(text(self.artist(artist)))"
    }
    static func key(_ song: [String: Any]) -> String {
        key(title: title(of: song), artist: artist(of: song))
    }
    static func seconds(of song: [String: Any]) -> Double {
        if let d = song["duration"] as? Double { return d }
        if let d = song["duration"] as? Int { return Double(d) }
        if let n = song["duration"] as? NSNumber { return n.doubleValue }
        return 0
    }
}

/// 埋点与负反馈存储（UserDefaults，最多 2000 条）
final class V1RecStore {
    static let shared = V1RecStore()

    private let eventsKey = "v1.rec.events"
    private let blockKey = "v1.rec.blockedRules"
    private let maxEvents = 2000

    private(set) var events: [V1RecEvent] = []

    /// 负反馈规则（LX 同款三态）：
    ///   `歌名` → 屏蔽同名；`歌名␟歌手` → 屏蔽特定一首；`␟歌手` → 屏蔽该歌手
    private var blockRules: [String] = []

    private init() {
        loadEvents()
        blockRules = UserDefaults.standard.stringArray(forKey: blockKey) ?? []
    }

    // MARK: 记录

    func record(_ kind: V1RecKind, song: [String: Any], strategy: String = "", batch: String = "") {
        let t = V1RecNorm.title(of: song)
        guard !t.isEmpty else { return }
        events.append(V1RecEvent(kind: kind, title: t, artist: V1RecNorm.artist(of: song),
                                 provider: V1RecNorm.provider(of: song),
                                 strategy: strategy, batch: batch, at: Date().timeIntervalSince1970))
        if events.count > maxEvents { events.removeFirst(events.count - maxEvents) }
        saveEvents()
    }

    // MARK: 查询

    func keys(_ kind: V1RecKind, days: Double = 7) -> Set<String> {
        let since = Date().timeIntervalSince1970 - days * 86400
        var out = Set<String>()
        for e in events where e.kind == kind && e.at >= since {
            out.insert(V1RecNorm.key(title: e.title, artist: e.artist))
        }
        return out
    }

    /// 7 天里被跳过的歌手次数（v1 里用于降权 + 硬过滤阈值）
    func skipCountByArtist(days: Double = 7) -> [String: Int] {
        let since = Date().timeIntervalSince1970 - days * 86400
        var out: [String: Int] = [:]
        for e in events where e.kind == .skip && e.at >= since {
            out[V1RecNorm.text(V1RecNorm.artist(e.artist)), default: 0] += 1
        }
        return out
    }

    /// 某首播放了多少次（循环标记用）
    func playCount(_ song: [String: Any], days: Double = 30) -> Int {
        let since = Date().timeIntervalSince1970 - days * 86400
        let k = V1RecNorm.key(song)
        return events.filter { $0.kind == .play && $0.at >= since && V1RecNorm.key(title: $0.title, artist: $0.artist) == k }.count
    }

    // MARK: 负反馈规则

    var rules: [String] { blockRules }

    func addRule(title: String, artist: String) {
        let t = title.trimmingCharacters(in: .whitespaces)
        let a = artist.trimmingCharacters(in: .whitespaces)
        let rule: String
        if !t.isEmpty && !a.isEmpty { rule = "\(t)\u{241F}\(a)" }
        else if !t.isEmpty { rule = t }
        else if !a.isEmpty { rule = "\u{241F}\(a)" }
        else { return }
        if !blockRules.contains(rule) { blockRules.append(rule) }
        UserDefaults.standard.set(blockRules, forKey: blockKey)
    }

    func removeRule(at index: Int) {
        guard blockRules.indices.contains(index) else { return }
        blockRules.remove(at: index)
        UserDefaults.standard.set(blockRules, forKey: blockKey)
    }

    /// 命中任一条规则就返回 true
    func isBlocked(_ song: [String: Any]) -> Bool {
        guard !blockRules.isEmpty else { return false }
        let t = V1RecNorm.text(V1RecNorm.title(of: song))
        let a = V1RecNorm.text(V1RecNorm.artist(of: song))
        for line in blockRules {
            let parts = line.components(separatedBy: "\u{241F}")
            let nt = V1RecNorm.text(parts.first ?? "")
            let na = V1RecNorm.text(parts.count > 1 ? parts[1] : "")
            if !nt.isEmpty && !na.isEmpty {
                if t == nt && a == na { return true }
            } else if !nt.isEmpty {
                if t == nt { return true }
            } else if !na.isEmpty {
                if a == na { return true }
            }
        }
        return false
    }

    /// 老版本只存过艺人名（v1.rec.blockedArtists），迁移进规则
    func migrateLegacyBlockedArtists() {
        let key = "v1.rec.blockedArtists"
        let arr = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !arr.isEmpty else { return }
        for a in arr where !a.isEmpty { addRule(title: "", artist: a) }
        UserDefaults.standard.removeObject(forKey: key)
    }

    /// 清空最近播放/推荐事件（设置里「清除缓存」也会清它）
    func clearEvents() {
        events = []
        UserDefaults.standard.removeObject(forKey: eventsKey)
    }

    // MARK: 持久化

    private func loadEvents() {
        guard let d = UserDefaults.standard.data(forKey: eventsKey),
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
        events = arr.compactMap { o in
            guard let raw = o["k"] as? String, let k = V1RecKind(rawValue: raw) else { return nil }
            return V1RecEvent(kind: k,
                              title: (o["t"] as? String) ?? "",
                              artist: (o["a"] as? String) ?? "",
                              provider: (o["p"] as? String) ?? "",
                              strategy: (o["s"] as? String) ?? "",
                              batch: (o["b"] as? String) ?? "",
                              at: (o["at"] as? Double) ?? 0)
        }
    }

    private func saveEvents() {
        let arr: [[String: Any]] = events.map {
            ["k": $0.kind.rawValue, "t": $0.title, "a": $0.artist,
             "p": $0.provider, "s": $0.strategy, "b": $0.batch, "at": $0.at]
        }
        if let d = try? JSONSerialization.data(withJSONObject: arr) {
            UserDefaults.standard.set(d, forKey: eventsKey)
        }
    }
}

/// 画像：Top 艺人 / Top 歌 / 近 7 天听过
struct V1RecProfile {
    var artistWeight: [String: Double] = [:]     // 归一化后的艺人名 → 权重
    var topSongs: [[String: Any]] = []
    var recentKeys: Set<String> = []
    var recentArtists: Set<String> = []

    static func build(days: Double = 7) -> V1RecProfile {
        var p = V1RecProfile()
        let recent = V1NowPlaying.shared.recentSongs
        // 最近播放：越靠前权重越高
        for (i, s) in recent.enumerated() {
            let a = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: s)))
            guard !a.isEmpty else { continue }
            p.artistWeight[a, default: 0] += max(0.2, 1.0 - Double(i) * 0.05)
            p.recentKeys.insert(V1RecNorm.key(s))
            p.recentArtists.insert(a)
            if i < 10 { p.topSongs.append(s) }
        }
        // 收藏：权重 3
        for s in LibraryStore.shared.favoriteSongs() {
            let a = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: s)))
            guard !a.isEmpty else { continue }
            p.artistWeight[a, default: 0] += 3.0
            if p.topSongs.count < 20 { p.topSongs.append(s) }
        }
        // 跳过惩罚
        let skips = V1RecStore.shared.skipCountByArtist(days: days)
        for (a, n) in skips { p.artistWeight[a, default: 0] -= Double(n) * 0.5 }
        // 归一化到 0…1
        if let maxW = p.artistWeight.values.max(), maxW > 0 {
            for (k, v) in p.artistWeight { p.artistWeight[k] = max(0, v / maxW) }
        }
        p.artistWeight = p.artistWeight.filter { $0.value > 0 }
        return p
    }

    /// 权重最高的艺人（已归一化名字在前，原始名字用 recent 里的拼写）
    func topArtists(_ n: Int) -> [(name: String, weight: Double)] {
        var display: [String: String] = [:]
        for s in V1NowPlaying.shared.recentSongs {
            let raw = V1RecNorm.artist(V1RecNorm.artist(of: s))
            let norm = V1RecNorm.text(raw)
            if !norm.isEmpty { display[norm] = raw }
        }
        for s in LibraryStore.shared.favoriteSongs() {
            let raw = V1RecNorm.artist(V1RecNorm.artist(of: s))
            let norm = V1RecNorm.text(raw)
            if !norm.isEmpty { display[norm] = raw }
        }
        return artistWeight
            .sorted { $0.value > $1.value }
            .prefix(n)
            .map { (display[$0.key] ?? $0.key, $0.value) }
    }
}

/// 推荐服务：出候选 + 打分 + 选出这一批
/// 只在带 -v1-demorec 调试参数时打日志（正式使用不刷屏）
func recDebug(_ msg: @autoclosure () -> String) {
    guard ProcessInfo.processInfo.arguments.contains("-v1-demorec") else { return }
    NSLog("[REC] " + msg())
}

final class V1RecommendService {
    static let shared = V1RecommendService()

    private let session = URLSession.shared
    private let ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// 一批推荐
    /// - Parameters:
    ///   - seedSong: 当前/刚落地的歌（同专辑从这里来）
    ///   - excludeKeys: 队列里已有的歌（不重复推）
    ///   - limit: 出几首
    /// - Returns: 候选（已排序、已去重、已过滤）；空 = 这批推不出来
    func makeBatch(seedSong: [String: Any]?,
                   excludeKeys: Set<String>,
                   limit: Int = 10,
                   relaxed: Bool = false) async -> [V1RecItem] {
        let profile = V1RecProfile.build()
        let store = V1RecStore.shared
        let sat = V1HomeRanker.saturation()
        let skipCounts = store.skipCountByArtist()
        var pool: [V1RecItem] = []
        var seen = Set<String>()

        let blocked: ([String: Any]) -> Bool = { song in
            store.isBlocked(song)
        }
        let acceptable: ([String: Any]) -> Bool = { song in
            let title = V1RecNorm.title(of: song)
            let artist = V1RecNorm.artist(of: song)
            guard !title.isEmpty, !artist.isEmpty else { return false }
            let key = V1RecNorm.key(song)
            if seen.contains(key) { return false }
            if excludeKeys.contains(key) { return false }
            if blocked(song) { return false }
            if !relaxed {                                              // ∞ 电台续播: relaxed 放宽近期/曝光过滤
                if profile.recentKeys.contains(key) { return false }    // 近 7 天听过
                if store.keys(.exposure).contains(key) { return false } // 近 7 天推过
                let a = V1RecNorm.text(V1RecNorm.artist(artist))
                if (skipCounts[a] ?? 0) >= 2 { return false }           // 连着跳过的艺人当天不再推
            }
            let dur = V1RecNorm.seconds(of: song)
            if dur > 0 && dur < 60 { return false }
            return true
        }
        let add: ([String: Any], String, String, Double) -> Void = { song, reason, strategy, score in
            guard acceptable(song) else { return }
            seen.insert(V1RecNorm.key(song))
            var s = V1SongNorm.norm(song)
            s["fromRecommend"] = true
            s["recReason"] = reason
            s["recStrategy"] = strategy
            pool.append(V1RecItem(song: s, reason: reason, strategy: strategy, score: score))
        }

        let topArtists = profile.topArtists(3)

        // ① 同专辑（最强关系）
        if let seed = seedSong,
           let albumId = (seed["albumId"] as? String) ?? ((seed["albumId"] as? Int).map(String.init)),
           !albumId.isEmpty, albumId != "0" {
            let rows = await albumTracks(albumId: albumId, limit: 30)
            recDebug("album rows=\(rows.count)")
            for song in rows {
                add(song, "同专辑", "album", 0.50)
            }
        }

        // ② 同艺人（Top3 各搜一页）
        for (idx, a) in topArtists.enumerated() {
            let weight = a.weight * (idx == 0 ? 1.0 : 0.85)
            let rows = await KugouService.shared.search(keyword: a.name, page: 1, limit: 30)
            // 酷狗搜索会混进「标题里含这个艺人名」的别人的歌，这里必须核对歌手
            let want = V1RecNorm.text(a.name)
            let mine = rows.filter { row in
                V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: row))).contains(want)
            }
            recDebug("artist \(a.name) rows=\(rows.count) matched=\(mine.count)")
            for (rank, row) in mine.enumerated() {
                let heat = 1.0 - Double(rank) / max(1.0, Double(mine.count))
                add(row, "同艺人 · \(a.name)", "artist",
                    0.45 * weight + 0.10 * heat)
            }
        }

        // ③ 榜单热度（冷启动/兜底）
        for (rankId, name) in [(8888, "TOP500"), (6666, "飙升榜")] {
            let rows = await rankSongs(rankId: rankId, limit: 40)
            recDebug("rank \(name) rows=\(rows.count)")
            for (rank, row) in rows.enumerated() {
                let heat = 1.0 - Double(rank) / 40.0
                add(row, "榜单 · \(name)", "rank", 0.20 * heat)
            }
        }

        // ④ 探索位：榜单里画像外的艺人，最多 2 首
        let profileArtists = Set(profile.artistWeight.keys)
        var explore = pool.filter {
            !profileArtists.contains(V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: $0.song))))
                && $0.strategy == "rank"
        }
        explore.sort { $0.score > $1.score }
        for var it in explore.prefix(2) {
            it.reason = "探索 · 你可能没听过"
            pool.append(V1RecItem(song: it.song, reason: it.reason, strategy: "explore", score: it.score + 0.01))
        }

        recDebug("pool before dedupe=\(pool.count) artists=\(topArtists.map { $0.name }.joined(separator: ","))")
        // 去重 + 排序
        var best: [String: V1RecItem] = [:]
        for it in pool {
            let k = V1RecNorm.key(it.song)
            if let prev = best[k], prev.score >= it.score { continue }
            best[k] = it
        }
        var ranked = best.values.sorted { $0.score > $1.score }

        // 多样性：同艺人 ≤3 首、同名（不同版本）≤2 首
        var perArtist: [String: Int] = [:]
        var perTitle: [String: Int] = [:]
        var picked: [V1RecItem] = []
        for it in ranked {
            let a = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: it.song)))
            let t = V1RecNorm.text(V1RecNorm.title(of: it.song))
            if perArtist[a, default: 0] >= 3 { continue }
            if perTitle[t, default: 0] >= 2 { continue }
            perArtist[a, default: 0] += 1
            perTitle[t, default: 0] += 1
            picked.append(it)
            if picked.count >= limit * 2 { break }
        }

        // 日种子洗牌，取前 limit
        var rand = V1RecRandom(seed: V1RecommendService.daySeed())
        picked.shuffle(using: &rand)
        let batch = Array(picked.prefix(limit))
        return batch
    }

    /// 当天种子：同一天顺序稳定，隔天变
    static func daySeed() -> UInt32 {
        let day = Int(Date().timeIntervalSince1970 / 86400)
        var x = UInt32(truncatingIfNeeded: day) &* 2654435761
        x ^= UInt32(V1NowPlaying.shared.recentSongs.count) &* 97
        return x
    }

    // MARK: - 平台数据（酷狗，全部公开接口）

    private func albumTracks(albumId: String, limit: Int = 30) async -> [[String: Any]] {
        let u = "http://mobilecdn.kugou.com/api/v3/album/song?albumid=\(albumId)&page=1&pagesize=\(limit)"
        guard let obj = await getJSON(u),
              let d = obj["data"] as? [String: Any],
              let list = d["info"] as? [[String: Any]] else { return [] }
        return list.compactMap { kugouSong($0) }
    }

    private func rankSongs(rankId: Int, limit: Int = 40) async -> [[String: Any]] {
        let u = "http://mobilecdnbj.kugou.com/api/v3/rank/song?version=9108&ranktype=1&plat=0"
            + "&pagesize=\(limit)&page=1&rankid=\(rankId)&with_res_tag=0"
        guard let obj = await getJSON(u),
              let d = obj["data"] as? [String: Any],
              let list = d["info"] as? [[String: Any]] else { return [] }
        return list.compactMap { kugouSong($0) }
    }

    /// 酷狗行 → 播放器 song dict（只要播放页认识的字段）
    private func kugouSong(_ raw: [String: Any]) -> [String: Any]? {
        let hash = (raw["hash"] as? String) ?? ""
        guard !hash.isEmpty else { return nil }
        var title = (raw["songname"] as? String) ?? ""
        var singer = (raw["singername"] as? String) ?? ""
        if title.isEmpty {
            let fn = (raw["filename"] as? String) ?? ""
            if let r = fn.range(of: " - ") {
                if singer.isEmpty { singer = String(fn[..<r.lowerBound]) }
                title = String(fn[r.upperBound...])
            } else { title = fn }
        }
        guard !title.isEmpty else { return nil }
        var dur = 0.0
        if let v = raw["duration"] as? Int { dur = Double(v) }
        else if let v = raw["duration"] as? Double { dur = v }
        else if let v = raw["duration"] as? String { dur = Double(v) ?? 0 }

        var cover = ""
        if let tp = raw["trans_param"] as? [String: Any],
           let uc = tp["union_cover"] as? String, !uc.isEmpty {
            cover = uc.replacingOccurrences(of: "{size}", with: "240")
            if cover.hasPrefix("http://") { cover = "https://" + cover.dropFirst(7) }
        }
        var extra: [String: Any] = [:]
        if let h = raw["320hash"] as? String, !h.isEmpty { extra["hash_320"] = h }
        if let h = raw["sqhash"] as? String, !h.isEmpty { extra["hash_flac"] = h }

        return [
            "provider": "kg",
            "hash": hash, "songmid": hash,
            "name": title, "title": title,
            "artist": singer, "singer": singer,
            "album": (raw["album_name"] as? String) ?? "",
            "albumName": (raw["album_name"] as? String) ?? "",
            "albumId": String(describing: raw["album_id"] ?? ""),
            "cover": cover, "img": cover,
            "duration": dur, "interval": String(Int(dur)),
            "_kg": extra,
        ]
    }

    private func getJSON(_ urlStr: String, timeout: TimeInterval = 8) async -> [String: Any]? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.kugou.com/", forHTTPHeaderField: "Referer")
        guard let (data, _) = try? await session.data(for: req) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// 可复现的伪随机（不依赖系统随机，保证同一天同一批）
struct V1RecRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt32) {
        state = UInt64(seed == 0 ? 0x9E3779B9 : seed)
    }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        var x = state
        x ^= x >> 33
        x = x &* 0xff51afd7ed558ccd
        x ^= x >> 33
        return x
    }
}

// MARK: - 首页推荐排序（H06 实施，2026-12-04）
//
// 权重与 H06 一致：
//   score = 0.45*artistAffinity + 0.20*genreAffinity(此处并入 artist) + 0.15*freshness
//         + 0.10*libraryMatch + 0.10*popularity − 0.40*alreadyShown − 0.60*disliked
// 约束：同艺人每段 ≤2、同曲目本次不重复、被"不感兴趣"的整条剔除。

struct V1RecRanked {
    var song: [String: Any]
    var score: Double
    var reason: String
}

enum V1HomeRanker {
    /// 新鲜度：date 字符串（yyyy-MM-dd 或时间戳）→ 0..1，30 天内线性衰减
    static func freshness(_ dateString: String?) -> Double {
        guard let s = dateString, !s.isEmpty else { return 0.3 }
        let fmts = ["yyyy-MM-dd", "yyyy/MM/dd", "yyyyMMdd"]
        var date: Date?
        for f in fmts {
            let df = DateFormatter()
            df.dateFormat = f
            df.locale = Locale(identifier: "en_US_POSIX")
            if let d = df.date(from: String(s.prefix(10))) { date = d; break }
        }
        guard let d = date else { return 0.3 }
        let days = Date().timeIntervalSince(d) / 86400
        return max(0, min(1, 1 - days / 30))
    }

    /// 对一批候选排序；会就地维护 shownKeys / shownArtists 以满足多样性
    static func rank(_ songs: [[String: Any]],
                     profile: V1RecProfile,
                     limit: Int,
                     shownKeys: inout Set<String>,
                     shownArtists: inout [String: Int],
                     perArtistCap: Int = 2,
                     popularity: Double = 0.5) -> [V1RecRanked] {
        let store = V1RecStore.shared
        let sat = V1HomeRanker.saturation()
        let favPaths = Set(LibraryStore.shared.favorites())
        var out: [V1RecRanked] = []

        for s in songs {
            let artist = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: s)))
            let title = V1RecNorm.text(V1RecNorm.title(of: s))
            let key = V1RecNorm.key(title: V1RecNorm.title(of: s), artist: V1RecNorm.artist(of: s))
            guard !key.isEmpty, !shownKeys.contains(key) else { continue }
            if store.isBlocked(s) { continue }
            if V1HomeRanker.isSaturated(s, sat) { continue }     // 几乎天天听的艺人：首页不再推他本人
            if profile.recentKeys.contains(key) { continue }          // 最近听过的不再推
            let cap = perArtistCap
            if (shownArtists[artist] ?? 0) >= cap { continue }

            let affinity = profile.artistWeight[artist] ?? 0
            let fresh = freshness(s["date"] as? String)
            let inLib: Double = {
                let p = (s["path"] as? String) ?? ""
                return !p.isEmpty && favPaths.contains(p) ? 1 : 0
            }()
            var score = 0.45 * affinity + 0.15 * fresh + 0.10 * inLib + 0.10 * popularity
            let played = store.playCount(s, days: 30)
            if played > 0 { score -= 0.10 }                            // 已播内容适当降权
            if played > 5 { score -= 0.10 }
            let reason: String
            if affinity > 0.6 { reason = "你很常听 \(V1RecNorm.artist(V1RecNorm.artist(of: s)))" }
            else if fresh > 0.7 { reason = "新发行" }
            else if affinity > 0 { reason = "和你常听的相近" }
            else { reason = "探索" }

            out.append(V1RecRanked(song: s, score: score, reason: reason))
        }

        out.sort { $0.score > $1.score }
        var picked: [V1RecRanked] = []
        for r in out {
            guard picked.count < limit else { break }
            let artist = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: r.song)))
            if (shownArtists[artist] ?? 0) >= perArtistCap { continue }
            let key = V1RecNorm.key(r.song)
            guard !shownKeys.contains(key) else { continue }
            shownKeys.insert(key)
            shownArtists[artist, default: 0] += 1
            picked.append(r)
        }
        return picked
    }

    /// 冷启动：没有画像时按热度出，并明确标注来源（不伪装成个性化）
    static func coldStart(_ songs: [[String: Any]], limit: Int) -> [V1RecRanked] {
        var seen = Set<String>()
        var out: [V1RecRanked] = []
        for s in songs {
            let key = V1RecNorm.key(s)
            guard !key.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(V1RecRanked(song: s, score: 0, reason: "热门"))
            if out.count >= limit { break }
        }
        return out
    }
}

// MARK: - 饱和降权（2026-12-04 19:30 规则）
//
// 规则：某个艺人在最近听歌里占比越高，首页越要少推他本人，改推「同风格/同语种/同分类」。
// 判定：近 20 条最近播放里该艺人占比 → 0…1；≥0.35 视为"几乎天天听"。

extension V1HomeRanker {
    /// 艺人饱和分（0…1）
    static func saturation() -> [String: Double] {
        let recent = V1NowPlaying.shared.recentSongs
        guard recent.count >= 6 else { return [:] }
        var hits: [String: Int] = [:]
        for s in recent {
            let a = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: s)))
            guard !a.isEmpty else { continue }
            hits[a, default: 0] += 1
        }
        let total = max(recent.count, 1)
        var out: [String: Double] = [:]
        for (a, n) in hits {
            let share = Double(n) / Double(total)
            if share >= 0.20 { out[a] = min(1, share) }
        }
        return out
    }

    /// 语种/风格分类（粗分，用于"换同类"）
    static func category(of artist: String) -> String {
        let hasCJK = artist.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        if hasCJK { return "华语流行" }
        return "英文流行"
    }

    /// 该内容是否属于"饱和艺人"（用于剔除/降权）
    static func isSaturated(_ song: [String: Any], _ sat: [String: Double]) -> Bool {
        let a = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: song)))
        return (sat[a] ?? 0) >= 0.35
    }
}

// MARK: - 艺人关系图（2026-12-04，补"相关艺人"这一层）
//
// 边从"同歌单共现"得到：用艺人名搜歌单 → 取前两个歌单的曲目 → 其中的其他艺人视为相关艺人。
// 缓存 1 天，避免每次进主页都打网络。

final class V1ArtistGraph {
    static let shared = V1ArtistGraph()
    private let key = "v1.artist.graph.v1"
    private var cache: [String: (Date, [String])] = [:]
    private let lock = NSLock()

    private init() { load() }

    private func load() {
        guard let d = UserDefaults.standard.data(forKey: key),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: [String]] else { return }
        let now = Date()
        for (k, v) in obj { cache[k] = (now, v) }
    }

    private func save() {
        var obj: [String: [String]] = [:]
        for (k, v) in cache { obj[k] = v.1 }
        if let d = try? JSONSerialization.data(withJSONObject: obj) {
            UserDefaults.standard.set(d, forKey: key)
        }
    }

    /// 相关艺人（同歌单共现，去掉自己；最多 n 个）
    func related(to artist: String, limit: Int = 6) async -> [String] {
        guard !artist.isEmpty else { return [] }
        lock.lock()
        if let (at, list) = cache[artist], Date().timeIntervalSince(at) < 86400, !list.isEmpty {
            lock.unlock()
            return Array(list.prefix(limit))
        }
        lock.unlock()

        // 首选：MusicBrainz 同标签相似艺人（免费、无需登录）
        let mb = await V1MusicBrainz.similarArtists(to: artist, limit: limit)
        if !mb.isEmpty {
            lock.lock(); cache[artist] = (Date(), mb); lock.unlock()
            save()
            return mb
        }

        var counts: [String: Int] = [:]
        var display: [String: String] = [:]
        let seedType = V1ArtistType.of(artist)
        let playlists = await KugouService.shared.searchSpecial(keyword: artist, limit: 3, page: 1)
        for p in playlists.prefix(2) {
            let id = (p["id"] as? String) ?? ""
            guard !id.isEmpty else { continue }
            let songs = await KugouService.shared.specialSongs(id: id, limit: 30)
            for s in songs {
                let a = V1RecNorm.artist(V1RecNorm.artist(of: s))
                let k = V1RecNorm.text(a)
                guard !k.isEmpty, k != V1RecNorm.text(artist) else { continue }
                if V1ArtistGraph.noisy(a) { continue }                 // 去噪：DJ/翻唱/串烧
                if V1ArtistType.of(a) != seedType { continue }          // 同类型才连边
                counts[k, default: 0] += 1
                display[k] = a
            }
        }
        // 共同出现 ≥2 次才算有关系（单次共现噪声太大）
        var edges = counts.filter { $0.value >= 2 }
            .sorted { $0.value > $1.value }
            .compactMap { display[$0.key] }
        lock.lock(); cache[artist] = (Date(), edges); lock.unlock()
        save()
        return Array(edges.prefix(limit))
    }
}

// MARK: - 歌手类型 + 关系图去噪（2026-12-04 最终版）

enum V1ArtistType: String {
    case songwriter = "唱作人"
    case band = "乐队/组合"
    case vocal = "歌手"
    case rap = "说唱"
    case instrumental = "器乐演奏"
    case classical = "古典"
    case electronic = "电子/DJ"
    case unknown = "艺人"

    static func of(_ artist: String) -> V1ArtistType {
        let s = artist.lowercased()
        if s.contains("dj") || s.contains("remix") || s.contains("producer") { return .electronic }
        if s.contains("orchestra") || s.contains("philharmonic") || s.contains("quartet")
            || s.contains("ensemble") || s.contains("爱乐") || s.contains("管弦") { return .classical }
        if s.contains("钢琴") || s.contains("小提琴") || s.contains("大提琴") || s.contains("piano")
            || s.contains("violin") || s.contains("cello") || s.contains("trio") { return .instrumental }
        if s.contains("说唱") || s.contains("rap") || s.contains("hiphop") || s.contains("hip-hop") { return .rap }
        if s.contains("乐队") || s.contains("乐团") || s.contains("合唱")
            || s.contains("band") || s.contains("&") || s.contains("、") || s.contains(",") { return .band }
        return .songwriter      // 单人艺人先按唱作人处理（后续可用作品信息细分）
    }
}

extension V1ArtistGraph {
    static func noisy(_ name: String) -> Bool {
        let s = name.lowercased()
        let bad = ["dj", "remix", "cover", "翻唱", "伴奏", "广场舞", "铃声", "抖音", "慢摇", "串烧"]
        return bad.contains { s.contains($0) }
    }
}

// MARK: - MusicBrainz：免费、无需登录的"相似艺人"来源（2026-12-04）
//
// 做法：艺人名 → MB 搜到 mbid → 取标签（如 mandopop / singer-songwriter）
//      → 用标签再查同类艺人。实测郭顶 → 李荣浩 / 韦礼安 / 汪苏泷 / 李健。
// 约束：1 次/秒、UA 必填；失败/无结果时回落到"同歌单共现"。

enum V1MusicBrainz {
    private static let ua = "AnniePlayer/1.0 ( local@annie.app )"
    private static var lastCall = Date.distantPast
    private static let lock = NSLock()

    private static func throttle() async {
        lock.lock()
        let wait = max(0, 1.05 - Date().timeIntervalSince(lastCall))
        lastCall = Date().addingTimeInterval(wait)
        lock.unlock()
        if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
    }

    private static func get(_ urlStr: String) async -> [String: Any]? {
        await throttle()
        guard let enc = urlStr.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let u = URL(string: enc) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 10
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return obj
    }

    /// 相似艺人（同标签），失败返回空
    static func similarArtists(to artist: String, limit: Int = 6) async -> [String] {
        guard !artist.isEmpty else { return [] }
        // 1) 搜艺人拿 mbid + 标签
        guard let s = await get("https://musicbrainz.org/ws/2/artist/?query=artist:%22\(artist)%22&fmt=json&limit=1"),
              let first = (s["artists"] as? [[String: Any]])?.first,
              let mbid = first["id"] as? String else { return [] }
        guard let t = await get("https://musicbrainz.org/ws/2/artist/\(mbid)?inc=tags&fmt=json"),
              let tags = (t["tags"] as? [[String: Any]])?.compactMap({ $0["name"] as? String }),
              !tags.isEmpty else { return [] }
        // 2) 取前两个标签做“与”查询
        let used = Array(tags.prefix(2))
        let q = used.map { "tag:\($0)" }.joined(separator: " AND ")
        guard let r = await get("https://musicbrainz.org/ws/2/artist/?query=\(q)&fmt=json&limit=\(limit + 4)"),
              let list = r["artists"] as? [[String: Any]] else { return [] }
        let norm = V1RecNorm.text(artist)
        var out: [String] = []
        for a in list {
            guard let n = a["name"] as? String, V1RecNorm.text(n) != norm else { continue }
            if V1ArtistGraph.noisy(n) { continue }
            out.append(n)
            if out.count >= limit { break }
        }
        return out
    }
}

// MARK: - 最近打开（歌单 / 电台 / 活动，带自己的封面）
// 最近播放不只放单曲：打开过的歌单、电台、活动也要进最近播放，并用它们自己的封面。
final class V1RecentOpen {
    static let shared = V1RecentOpen()
    private let key = "v1.recent.open.v1"
    private let cap = 8

    struct Entry {
        var id: String
        var title: String
        var subtitle: String
        var artwork: String
        var tintHex: String
        var kind: String
        var ts: Double
    }

    func record(id: String, title: String, subtitle: String, artwork: String, tintHex: String, kind: String) {
        guard !id.isEmpty, !title.isEmpty else { return }
        var list = load()
        list.removeAll { $0.id == id }
        list.insert(Entry(id: id, title: title, subtitle: subtitle, artwork: artwork,
                          tintHex: tintHex, kind: kind,
                          ts: Date().timeIntervalSince1970), at: 0)
        if list.count > cap { list = Array(list.prefix(cap)) }
        let arr = list.map { ["id": $0.id, "title": $0.title, "subtitle": $0.subtitle,
                             "artwork": $0.artwork, "tint": $0.tintHex, "kind": $0.kind,
                             "ts": $0.ts] }
        UserDefaults.standard.set(arr, forKey: key)
    }

    func items(limit: Int = 4) -> [Entry] {
        Array(load().prefix(limit))
    }

    private func load() -> [Entry] {
        let arr = (UserDefaults.standard.array(forKey: key) as? [[String: Any]]) ?? []
        return arr.compactMap { d in
            guard let id = d["id"] as? String, let t = d["title"] as? String else { return nil }
            return Entry(id: id, title: t,
                         subtitle: (d["subtitle"] as? String) ?? "",
                         artwork: (d["artwork"] as? String) ?? "",
                         tintHex: (d["tint"] as? String) ?? "",
                         kind: (d["kind"] as? String) ?? "",
                         ts: (d["ts"] as? Double) ?? 0)
        }
    }

    static func hex(_ h: String) -> String { h }
    #if canImport(UIKit)
    static func hex(_ c: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(r * 255), Int(g * 255), Int(b * 255))
    }

    static func color(_ hex: String) -> UIColor? {
        guard hex.count >= 7 else { return nil }
        let s = hex.dropFirst()
        guard let v = UInt32(s, radix: 16) else { return nil }
        return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255,
                       green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
    #endif
}

// MARK: - 艺人头像（唱作人卡 / 艺人电台用；一次取好存在本机）
final class V1ArtistPic {
    static let shared = V1ArtistPic()
    private let key = "v1.artist.pic.v1"
    private var mem: [String: String] = [:]
    private var loading = Set<String>()

    private init() {
        mem = (UserDefaults.standard.dictionary(forKey: key) as? [String: String]) ?? [:]
    }

    func cached(_ name: String) -> String? {
        let k = V1RecNorm.text(name)
        guard !k.isEmpty else { return nil }
        return mem[k]
    }

    func fetch(_ names: [String]) async {
        let todo = names.filter { !$0.isEmpty && mem[V1RecNorm.text($0)] == nil && !loading.contains(V1RecNorm.text($0)) }
        guard !todo.isEmpty else { return }
        for n in todo { loading.insert(V1RecNorm.text(n)) }
        await withTaskGroup(of: (String, String).self) { group in
            for n in todo {
                group.addTask {
                    let rows = await KugouService.shared.searchArtists(keyword: n)
                    let hit = rows.first { (($0["name"] as? String) ?? "") == n } ?? rows.first
                    return (n, (hit?["pic"] as? String) ?? "")
                }
            }
            for await (n, pic) in group {
                loading.remove(V1RecNorm.text(n))
                guard !pic.isEmpty else { continue }
                mem[V1RecNorm.text(n)] = pic
            }
        }
        UserDefaults.standard.set(mem, forKey: key)
    }
}
