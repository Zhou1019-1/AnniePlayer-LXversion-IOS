// 下载任务设置（settings.js「下载任务」分组用）
//
// ⚠️ 为什么需要（2026-10-23）：
//   设置页的「同时下载任务数 / 同名跳过 / 文件命名 / 嵌入封面歌词」等
//   调用 dlGetSettings / dlSetSettings，但 Bridge 里这两个方法没实现 →
//   设置项显示默认值、修改后不保存、并发数永远是硬编码的 2。
//
// ⚠️ 2026-11-16（Windows 功能对齐）：原来这些开关只存不读（假开关），
//   下载链路根本不看。现在全部提供**强类型访问器**，DownloadQueue / DownloadManager /
//   QobuzService 都从这里读，保证「设置页点一下，下载行为真的变」。
//
// 键名（前端 settings.js 使用，已与 frontend-ux 对齐，不要随意改名）：
//   concurrency      同时下载任务数（1–10，即时生效）
//   skipExisting     同名同扩展名已存在时跳过（不重下；换音质仍覆盖）
//   fileNameFmt      文件命名：artist-name | name-artist | name
//   embedCover       封面嵌入音频文件标签
//   embedLrc         主歌词嵌入音频文件标签
//   embedTLrc        翻译歌词一并嵌入
//   embedAwlrc       逐字歌词（awlrc）一并嵌入
//   saveLrcFile      在下载目录生成旁挂 .lrc
//   saveCoverFile    在下载目录另存封面图片（同名 jpg/png）
//   lrcTLrc          生成旁挂 .lrc 时把翻译歌词并入同一文件
//   lrcEncoding      旁挂 .lrc 编码：utf8 | gbk
//   lockQuality      锁定音质：拿不到所选音质时报错，不静默降级保存
//   verifyHeader     下载完成后校验文件头（防止把错误页当歌曲）

import Foundation

final class DownloadSettings {
    static let shared = DownloadSettings()
    private let key = "annie.dl.settings"

    private let defaults: [String: Any] = [
        "concurrency": 3,
        "skipExisting": true,
        "fileNameFmt": "artist-name",
        "embedCover": true,
        "embedLrc": true,
        "embedTLrc": true,
        "embedAwlrc": true,
        "saveLrcFile": true,
        "saveCoverFile": true,
        "lrcTLrc": true,
        "lrcEncoding": "utf8",
        "lockQuality": true,
        "verifyHeader": true,
    ]

    private var data: [String: Any] {
        var d = defaults
        if let saved = UserDefaults.standard.dictionary(forKey: key) {
            for (k, v) in saved { d[k] = v }
        }
        return d
    }

    private init() {}

    func snapshot() -> [String: Any] {
        data
    }

    func update(_ patch: [String: Any]) -> [String: Any] {
        var d = data
        for (k, v) in patch where !(v is NSNull) {
            // 只接受已知键，避免前端笔误写进一堆垃圾键（写进去也不会生效，反而误导）
            guard defaults.keys.contains(k) else { continue }
            d[k] = v
        }
        UserDefaults.standard.set(d, forKey: key)
        // 并发数即时应用到下载队列
        if let c = d["concurrency"] as? Int {
            DownloadQueue.shared.setConcurrency(c)
        } else if let c = d["concurrency"] as? NSNumber {
            DownloadQueue.shared.setConcurrency(c.intValue)
        }
        return d
    }

    // MARK: - 强类型访问器（UserDefaults 回读可能是 NSNumber / String，统一在这里收口）

    private func bool(_ k: String) -> Bool {
        let v = data[k]
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String { return !["0", "false", "no", "off"].contains(s.lowercased()) }
        return (defaults[k] as? Bool) ?? true
    }

    private func int(_ k: String) -> Int {
        let v = data[k]
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String, let i = Int(s) { return i }
        return (defaults[k] as? Int) ?? 0
    }

    private func str(_ k: String) -> String {
        if let s = data[k] as? String, !s.isEmpty { return s }
        return (defaults[k] as? String) ?? ""
    }

    /// 当前并发数（DownloadQueue 初始化/更新时用）
    var concurrency: Int { max(1, min(10, int("concurrency"))) }

    var skipExisting: Bool { bool("skipExisting") }

    /// artist-name | name-artist | name
    var fileNameFmt: String {
        let f = str("fileNameFmt")
        return ["artist-name", "name-artist", "name"].contains(f) ? f : "artist-name"
    }

    var embedCover: Bool { bool("embedCover") }
    var embedLrc: Bool { bool("embedLrc") }
    var embedTLrc: Bool { bool("embedTLrc") }
    var embedAwlrc: Bool { bool("embedAwlrc") }

    /// 生成旁挂 .lrc
    var saveLrcFile: Bool { bool("saveLrcFile") }
    /// 另存封面图片文件
    var saveCoverFile: Bool { bool("saveCoverFile") }
    /// 旁挂 .lrc 是否并入翻译
    var lrcTLrc: Bool { bool("lrcTLrc") }
    /// utf8 | gbk
    var lrcEncoding: String {
        let e = str("lrcEncoding").lowercased()
        return (e == "gbk" || e == "gb2312" || e == "gb18030") ? "gbk" : "utf8"
    }
    /// 锁定音质（拿不到就报错，不降级）
    var lockQuality: Bool { bool("lockQuality") }
    /// 下载后校验文件头
    var verifyHeader: Bool { bool("verifyHeader") }
}

// MARK: - 音质判定 / 严格换源匹配（2026-11-16）
//
// 为什么单独抽出来（不塞在 DownloadQueue 里）：
//   · 这两组规则是「宁缺勿错」的硬约束，必须能被独立测试（本工程没有 XCTest，
//     但可以用 swiftc 单独编一个小 harness 跑真实用例）；
//   · 下载队列、Qobuz 下载、以后别的入口都要用同一套判断，避免各写一份口径不一。
enum DlRules {

    // MARK: 音质档位

    /// 音质档位：0 未知 / 1 128k / 2 320k / 3 无损 / 4 Hi-Res
    static func qualityTier(_ q: String) -> Int {
        let s = q.lowercased()
        if s.isEmpty { return 0 }
        if s.contains("alac") || s.contains("master") || s.contains("hires")
            || s.contains("hi-res") || s.contains("24bit") || s.contains("24/") { return 4 }
        if s.contains("flac") || s.contains("lossless") || s == "sq" { return 3 }
        if s.contains("320") { return 2 }
        if s.contains("128") { return 1 }
        return 0
    }

    /// 从服务端返回里判断实际拿到的档位（拿不到信息返回 0 = 不做判断，避免误报）
    static func resolvedTier(_ info: [String: Any], url: String) -> Int {
        if let bd = info["bit_depth"] as? Int, bd > 0 { return bd > 16 ? 4 : 3 }
        if let lossless = info["lossless"] as? Bool {
            if lossless { return max(3, qualityTier((info["quality"] as? String) ?? "")) }
            return 2
        }
        let lower = url.lowercased()
        let q = (info["quality"] as? String) ?? ""
        let fromQ = qualityTier(q)
        if fromQ == 4 { return 4 }
        if lower.contains(".flac") { return max(3, fromQ) }
        if lower.contains(".mp3") {
            // 明确的低码率标签优先（128k 不能当 320k）；但「声称无损、链接却是 mp3」
            // 以链接为准（实际拿到的是有损，锁定音质要报错）
            if fromQ >= 3 { return 2 }
            return fromQ > 0 ? fromQ : 2
        }
        if lower.contains(".m4a") || lower.contains(".mp4") { return fromQ > 0 ? fromQ : 3 }
        if fromQ > 0 { return fromQ }
        let fmt = ((info["format"] as? String) ?? (info["type"] as? String) ?? "").lowercased()
        if fmt.contains("flac") { return 3 }
        if fmt.contains("mp3") || fmt.contains("aac") { return 2 }
        return 0
    }

    static func qualityLabel(_ info: [String: Any]) -> String {
        if let bd = info["bit_depth"] as? Int, bd > 0 {
            let rate = (info["sampling_rate"] as? Double) ?? 0
            return "\(bd)bit/\(Int(rate / 1000))kHz"
        }
        if let q = info["quality"] as? String, !q.isEmpty { return q }
        if let f = info["format"] as? String, !f.isEmpty { return f.uppercased() }
        return ""
    }

    // MARK: 文本归一化

    static func normText(_ s: String) -> String {
        let lower = s.lowercased()
        let drop = CharacterSet(charactersIn:
            " \t\n\u{3000}-_·・.。,，()（）[]【】《》!！?？'\"’“”/&+~～")
        return String(lower.unicodeScalars.filter { !drop.contains($0) })
    }

    static func artistSet(_ s: String) -> Set<String> {
        var work = s.lowercased()
        for sep in ["/", "、", ",", "，", "&", "feat.", "ft.", "with", "vs", "·", ";", "；", " x "] {
            work = work.replacingOccurrences(of: sep, with: "\u{1}")
        }
        let parts = work.split(separator: "\u{1}").map { normText(String($0)) }.filter { !$0.isEmpty }
        return Set(parts)
    }

    static func duration(of song: [String: Any]) -> Double {
        if let v = song["interval"] as? Int { return Double(v) }
        if let v = song["interval"] as? String, let d = Double(v) { return d }
        if let v = song["interval"] as? NSNumber { return v.doubleValue }
        if let v = song["duration"] as? Double { return v }
        if let v = song["duration"] as? Int { return Double(v) }
        if let v = song["duration"] as? NSNumber { return v.doubleValue }
        return 0
    }

    /// 严格换源匹配：同名 + 同艺人（集合相等）+ 双方都有时长且 ±3 秒内。
    /// 任何一项无法证明 → 返回 false（宁可不换，也不下错版本）。
    static func isStrictMatch(name: String, artist: String, duration: Double,
                              candidate: [String: Any]) -> Bool {
        let wantTitle = normText(name)
        let candTitle = normText((candidate["name"] as? String)
            ?? (candidate["songname"] as? String) ?? "")
        guard !wantTitle.isEmpty, candTitle == wantTitle else { return false }

        let wantArtists = artistSet(artist)
        let candArtists = artistSet((candidate["artist"] as? String)
            ?? (candidate["singer"] as? String) ?? "")
        guard !wantArtists.isEmpty, !candArtists.isEmpty,
              wantArtists == candArtists else { return false }

        let candDur = self.duration(of: candidate)
        guard duration > 0, candDur > 0 else { return false }
        return abs(duration - candDur) <= 3.0
    }
}
