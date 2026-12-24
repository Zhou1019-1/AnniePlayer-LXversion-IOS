// 酷狗音乐官方接口
//
// ⚠️ 背景（2026-10-22）：
//   第三方聚合后端 yy.zddyr.top 已 403，酷狗需要改走官方接口。
//
// 用到的接口（来自 LxSDK 的 kg 实现，已验证可用）：
//   1. 搜索   http://mobilecdn.kugou.com/api/v3/search/song
//            ?format=json&keyword=<kw>&page=1&pagesize=30&showtype=1
//            → data.info[{hash, sqhash, 320hash, songname, singername, album_name, duration}]
//   2. 音频信息 POST http://gateway.kugou.com/v3/album_audio/audio
//            特殊头：KG-THash/KG-RC/KG-Fake/KG-RF + x-router
//            → data[0][0].audio_info.{hash, hash_320, hash_flac, ...}
//   3. 播放地址 http://trackercdn.kugou.com/i/v2/?hash=<hash>&key=<md5(hash+"kgcloudv2")>
//            → status=1 时返回 urls[]
//
// 说明：酷狗对部分歌曲需要付费/会员，此时各接口都返回空地址，属于正常现象。

import Foundation
import CommonCrypto

final class KugouService {
    static let shared = KugouService()
    private init() {}

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        // ⚠️ ATS：Info.plist 的 NSAllowsArbitraryLoads 只影响 WKWebView，
        //    URLSession 仍然拒绝 http://（错误 -1022）。
        //    URLSessionConfiguration 没有直接绕过开关，但用 ephemeral + 允许代理
        //    仍然受限 —— 因此这里把 URL 统一升级到 https（gateway/trackercdn 支持），
        //    搜索域名 mobilecdn 只支持 http，改走 URLSession 的「仅此一次」豁免：
        //    URLRequest 上设 allowsCellularAccess 没用，真正管用的是
        //    Info.plist 的 NSExceptionDomains（见下方注释）。
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: ATSBypassDelegate.shared, delegateQueue: nil)
    }()

    // MARK: - 搜索

    // 搜索结果内存缓存：电台/主页反复搜同一批艺人时直接命中，省掉网络往返
    private static var searchCache: [String: (time: Date, rows: [[String: Any]])] = [:]
    private static let searchCacheTTL: TimeInterval = 300

    func search(keyword: String, page: Int = 1, limit: Int = 30) async -> [[String: Any]] {
        let cacheKey = "\(keyword)|p\(page)|l\(limit)"
        if let hit = Self.searchCache[cacheKey], Date().timeIntervalSince(hit.time) < Self.searchCacheTTL {
            fputs("Kugou 搜索命中缓存: \(keyword)\n", stderr)
            return hit.rows
        }
        let rows = await searchUncached(keyword: keyword, page: page, limit: limit)
        if !rows.isEmpty {
            if Self.searchCache.count > 40 { Self.searchCache.removeAll() }
            Self.searchCache[cacheKey] = (Date(), rows)
        }
        return rows
    }

    private func searchUncached(keyword: String, page: Int = 1, limit: Int = 30) async -> [[String: Any]] {
        var comp = URLComponents(string: "http://mobilecdn.kugou.com/api/v3/search/song")
        comp?.queryItems = [
            .init(name: "format", value: "json"),
            .init(name: "keyword", value: keyword),
            .init(name: "page", value: String(page)),
            .init(name: "pagesize", value: String(limit)),
            .init(name: "showtype", value: "1"),
        ]
        guard let url = comp?.url else { return [] }
        var req = URLRequest(url: url)
        // ⚠️ 2026-10-22：完整 UA —— 简写的 Mozilla/5.0 会被酷狗 CDN 返回 502
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.kugou.com/", forHTTPHeaderField: "Referer")
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            fputs("Kugou 搜索 HTTP \(code) 字节 \(data.count)\n", stderr)
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let d = obj["data"] as? [String: Any],
                  let info = d["info"] as? [[String: Any]] else {
                fputs("Kugou 搜索解析失败: \(String(data: data.prefix(200), encoding: .utf8) ?? "")\n", stderr)
                return []
            }
            return Self.mapList(info)
        } catch {
            fputs("Kugou 搜索异常: \(error)\n", stderr)
            return []
        }
    }

    private static func mapList(_ info: [[String: Any]]) -> [[String: Any]] {
        return info.compactMap { it -> [String: Any]? in
            let hash = (it["hash"] as? String) ?? ""
            guard !hash.isEmpty else { return nil }
            let name = (it["songname"] as? String) ?? ""
            let artist = (it["singername"] as? String) ?? ""
            let album = (it["album_name"] as? String) ?? ""
            let albumId = Self.str(it["album_id"])
            var dur = 0.0
            if let v = it["duration"] as? Int { dur = Double(v) }
            else if let v = it["duration"] as? Double { dur = v }
            else if let v = it["duration"] as? String, let x = Double(v) { dur = x }
            // 各档位 hash（取播放地址时按音质挑）
            var extra: [String: Any] = [:]
            if let h = it["320hash"] as? String, !h.isEmpty { extra["hash_320"] = h }
            if let h = it["sqhash"] as? String, !h.isEmpty { extra["hash_flac"] = h }
            // ⚠️ 2026-10-22 修正：之前用 album_id 拼 /stdmusic/240/<album_id>.jpg，
            //    结果**所有歌都返回同一张占位图**（酷狗对无效路径返回固定 17853 字节图片）。
            //    真正的封面在 trans_param.union_cover，格式：
            //      http://imge.kugou.com/stdmusic/{size}/20230920/xxx.jpg
            //    把 {size} 替换成 240/480 即可。
            var cover = ""
            if let trans = it["trans_param"] as? [String: Any],
               let uc = trans["union_cover"] as? String, !uc.isEmpty {
                cover = uc.replacingOccurrences(of: "{size}", with: "240")
                if cover.hasPrefix("http://") {
                    cover = "https://" + cover.dropFirst(7)
                }
            }
            return [
                "provider": "kg",
                "hash": hash,
                "songmid": hash,     // UI 统一用 songmid 匹配
                "name": name, "title": name,
                "artist": artist, "singer": artist,
                "album": album, "albumName": album,
                "albumId": albumId,
                "cover": cover, "img": cover,
                "duration": dur, "interval": String(Int(dur)),
                "_kg": extra,
            ]
        }
    }

    // MARK: - 取各音质 hash（v3 album_audio/audio）

    /// 返回 ["320k": hash, "flac": hash, ...]
    private func audioHashes(_ hash: String) async -> [String: String] {
        guard let url = URL(string: "http://gateway.kugou.com/v3/album_audio/audio") else { return [:] }
        let body: [String: Any] = [
            "area_code": "1", "show_privilege": 1, "show_album_info": "1", "is_publish": "",
            "appid": 1005, "clientver": 11451, "mid": "1", "dfid": "-",
            "clienttime": Int(Date().timeIntervalSince1970 * 1000),
            "key": "OIlwieks28dk2k092lksi2UIkp",
            "fields": "album_info,author_name,audio_info,ori_audio_name,base,songname,classification",
            "data": [["hash": hash, "audio_id": 0, "album_id": "0"]],
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: body) else { return [:] }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = d
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("13a3164", forHTTPHeaderField: "KG-THash")
        req.setValue("1", forHTTPHeaderField: "KG-RC")
        req.setValue("0", forHTTPHeaderField: "KG-Fake")
        req.setValue("00869891", forHTTPHeaderField: "KG-RF")
        req.setValue("kmr.service.kugou.com", forHTTPHeaderField: "x-router")
        req.setValue("Android712-AndroidPhone-11451-376-0-FeeCacheUpdate-wifi",
                     forHTTPHeaderField: "User-Agent")
        guard let (raw, _) = try? await session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let arr = obj["data"] as? [[[String: Any]]],
              let first = arr.first?.first,
              let ai = first["audio_info"] as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in [("128k", "hash"), ("320k", "hash_320"), ("flac", "hash_flac")] {
            if let h = ai[v] as? String, !h.isEmpty { out[k] = h }
        }
        return out
    }

    // MARK: - 播放地址

    func songURL(hash: String, quality: String, extra: [String: Any] = [:]) async -> [String: Any] {
        // 1. 先挑该音质对应的 hash（搜索里可能已有）
        var candidates: [String] = []
        let q = quality.lowercased()
        if q.contains("flac") || q.contains("sq") || q.contains("hires") {
            if let h = extra["hash_flac"] as? String { candidates.append(h) }
        } else if q.contains("320") {
            if let h = extra["hash_320"] as? String { candidates.append(h) }
        }
        candidates.append(hash)   // 原 hash 兜底

        // 2. 若搜索没带档位 hash，去 gateway 查
        if candidates.count == 1 {
            let hs = await audioHashes(hash)
            if q.contains("flac") || q.contains("sq") || q.contains("hires"),
               let h = hs["flac"] { candidates.insert(h, at: 0) }
            else if q.contains("320"), let h = hs["320k"] { candidates.insert(h, at: 0) }
            if let h = hs["320k"] { candidates.append(h) }
            if let h = hs["128k"] { candidates.append(h) }
        } else {
            // 补全兜底档位
            if let h = extra["hash_320"] as? String, h != hash { candidates.append(h) }
        }

        var seen = Set<String>()
        for h in candidates {
            if seen.contains(h) { continue }
            seen.insert(h)
            if let (url, br) = await trackerURLInfo(h) {
                let https = url.replacingOccurrences(of: "http://", with: "https://")
                let isFlac = url.lowercased().contains(".flac")
                let ext = isFlac ? "FLAC" : "MP3"
                // 实际音质标签：flac 用 FLAC，mp3 用码率
                let realQuality = isFlac ? "FLAC" : (br > 0 ? "\(br)k" : "MP3")
                return ["url": https, "playable": true,
                        "type": ext, "format": ext.lowercased(),
                        "bitrate": br, "quality": realQuality,
                        "lossless": isFlac, "expire": 3600]
            }
        }
        // ⚠️ 2026-10-22：trackercdn 对热门版权歌返回 status=0（需会员）。
        //    最后兜底试移动端旧接口 —— 它常能给出 128k mp3，让「完全不能播」变成「能播但音质低」。
        if let m = await mobileSongInfo(hash) {
            return m
        }
        return ["url": "", "error": "酷狗：该曲目需要会员或已下架"]
    }

    /// 移动端旧接口兜底（https://m.kugou.com/app/i/getSongInfo.php）
    /// 只给 128k mp3，但覆盖面比 trackercdn 广得多。
    private func mobileSongInfo(_ hash: String) async -> [String: Any]? {
        var comp = URLComponents(string: "https://m.kugou.com/app/i/getSongInfo.php")
        comp?.queryItems = [
            .init(name: "cmd", value: "playInfo"),
            .init(name: "hash", value: hash),
        ]
        guard let url = comp?.url else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let u = obj["url"] as? String, !u.isEmpty, !u.hasPrefix("None") else { return nil }
        let https = u.hasPrefix("http://") ? "https://" + u.dropFirst(7) : u
        var br = 0
        if let b = obj["bitRate"] as? Int { br = b }
        else if let b = obj["bitRate"] as? String, let v = Int(b) { br = v }
        let ext = (obj["extName"] as? String)?.lowercased() ?? "mp3"
        fputs("Kugou 移动端兜底命中 hash=\(hash.prefix(10)) \(br)k \(ext)\n", stderr)
        return ["url": https, "playable": true,
                "type": ext.uppercased(), "format": ext,
                "bitrate": br, "quality": br > 0 ? "\(br)k" : "MP3",
                "lossless": false, "expire": 3600]
    }

    /// 返回 (url, bitrate)。bitrate 来自酷狗响应，用于判定实际音质。
    private func trackerURLInfo(_ hash: String) async -> (String, Int)? {
        /* ⚠️ 2026-11-15 修「专辑页播放失败」：
         *   key 必须用**原样大小写**的 hash 算 md5(hash+"kgcloudv2")。
         *   以前统一 lowercased()，搜索链路拿到的 hash 恰好是小写所以没暴露；
         *   专辑/歌手接口返回的是大写 hash → 一律 "Bad key"，播放直接失败。
         *   现在先按原样算，失败再试小写（两种来源都兼容）。 */
        if let r = await trackerURLInfo(hash: hash, key: Self.md5(hash + "kgcloudv2")) { return r }
        return await trackerURLInfo(hash: hash, key: Self.md5(hash.lowercased() + "kgcloudv2"))
    }

    /// tracker 真正发请求的那一半（key 由调用方按 hash 大小写算好）
    private func trackerURLInfo(hash: String, key: String) async -> (String, Int)? {
        var comp = URLComponents(string: "http://trackercdn.kugou.com/i/v2/")
        comp?.queryItems = [
            .init(name: "hash", value: hash),
            .init(name: "key", value: key),
            .init(name: "pid", value: "3"),
            .init(name: "behavior", value: "play"),
            .init(name: "cmd", value: "25"),
            .init(name: "appid", value: "1005"),
            .init(name: "version", value: "9108"),
        ]
        guard let url = comp?.url else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            fputs("Kugou tracker 请求失败 hash=\(hash.prefix(10))\n", stderr)
            return nil
        }
        // 酷狗返回 {"status":1,"url":["http://..."],"bitrate":320,...}
        if let status = obj["status"] as? Int, status == 1 {
            var found: String?
            if let urls = obj["url"] as? [String], let u = urls.first, !u.isEmpty { found = u }
            if found == nil, let u = obj["url"] as? String, !u.isEmpty { found = u }
            if let f = found {
                var br = 0
                if let b = obj["bitrate"] as? Int { br = b }
                else if let b = obj["bitrate"] as? String, let v = Int(b) { br = v }
                return (f, br)
            }
        }
        let err = (obj["error"] as? String) ?? (obj["status"] as? Int == 2 ? "无版权/需会员" : "未知")
        fputs("Kugou tracker 无地址 hash=\(hash.prefix(10)) status=\(obj["status"] ?? "?") err=\(err)\n", stderr)
        return nil
    }

    // MARK: - 歌手 / 专辑（2026-11-15 歌手页、专辑页的数据层）
    //
    // 走酷狗的 mobilecdn 官方接口（和搜索同一个域名、同一个 ATS 豁免）：
    //   · 歌手搜索   /api/v3/search/singer?keyword=
    //   · 歌手详情   /api/v3/singer/info?singerid=          （图、简介）
    //   · 歌手单曲   /api/v3/singer/song?singerid=&sort=1   （sort=1 按热度，就是「歌曲排行」）
    //   · 歌手专辑   /api/v3/singer/album?singerid=
    //   · 专辑详情   /api/v3/album/info?albumid=
    //   · 专辑曲目   /api/v3/album/song?albumid=
    // 返回的歌曲统一转换成**洛雪格式**（和搜索结果同形），这样播放/封面/歌词
    // 全部走现有的 streamSongUrl/streamLyric 链路，不需要新写取流逻辑。

    private func getJSON(_ urlStr: String) async -> [String: Any]? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    /// 酷狗字段 → 洛雪歌曲对象（搜索结果里那个形状）
    private static func lxSong(_ raw: [String: Any]) -> [String: Any]? {
        let hash = str(raw["hash"])
        guard !hash.isEmpty else { return nil }
        var title = str(raw["songname"]).isEmpty ? "" : str(raw["songname"])
        var singer = str(raw["singername"])
        if title.isEmpty {
            // 歌手单曲接口只给 filename（"歌手 - 歌名"）
            let fn = str(raw["filename"])
            if let r = fn.range(of: " - ") {
                if singer.isEmpty { singer = String(fn[..<r.lowerBound]) }
                title = String(fn[r.upperBound...])
            } else {
                title = fn
            }
        }
        if title.isEmpty { return nil }
        let dur = (raw["duration"] as? Int) ?? Int(str(raw["duration"])) ?? 0

        // 封面：专辑接口的 trans_param.union_cover 带 {size} 占位
        var img = ""
        if let tp = raw["trans_param"] as? [String: Any],
           let uc = tp["union_cover"] as? String, !uc.isEmpty {
            img = Self.httpsify(uc.replacingOccurrences(of: "{size}", with: "240"))
        }

        var types: [[String: Any]] = []
        let h128 = hash
        let h320 = str(raw["320hash"])
        let hflac = str(raw["sqhash"])
        if !h128.isEmpty { types.append(["type": "128k", "hash": h128]) }
        if !h320.isEmpty { types.append(["type": "320k", "hash": h320]) }
        if !hflac.isEmpty { types.append(["type": "flac", "hash": hflac]) }

        var out: [String: Any] = [
            "songmid": raw["album_audio_id"] ?? raw["album_id"] ?? 0,
            "hash": hash,
            "name": title,
            "singer": singer,
            "albumName": str(raw["album_name"]),
            "albumId": str(raw["album_id"]),
            "source": "kg",
            "_interval": dur,
            "interval": dur > 0 ? String(format: "%02d:%02d", dur / 60, dur % 60) : "",
            "types": types,
            "_types": types.reduce(into: [String: Any]()) { acc, t in
                if let ty = t["type"] as? String {
                    acc[ty] = ["hash": t["hash"] ?? ""]
                }
            },
        ]
        if !img.isEmpty { out["img"] = img }
        return out
    }

    /// 歌手搜索：给「点歌手名 → 歌手页」用；精确到同名歌手优先
    ///
    /// ⚠️ 2026-11-16 主人反馈「搜索-歌手的结果没加载头像」：
    ///   酷狗 `search/singer` 只回 singername + singerid，**没有头像字段**。
    ///   所以这里对前 5 个歌手并发补一次 `singer/info` 拿 imgurl（并发跑，总耗时约 300~500ms）。
    func searchArtists(keyword: String) async -> [[String: Any]] {
        var comp = URLComponents(string: "http://mobilecdn.kugou.com/api/v3/search/singer")
        comp?.queryItems = [.init(name: "keyword", value: keyword),
                            .init(name: "page", value: "1"),
                            .init(name: "pagesize", value: "8")]
        guard let u = comp?.url?.absoluteString, let obj = await getJSON(u),
              let data = obj["data"] as? [[String: Any]] else { return [] }
        var base: [[String: Any]] = data.compactMap { d in
            let name = Self.str(d["singername"])
            let id = Self.str(d["singerid"])
            guard !name.isEmpty, !id.isEmpty else { return nil }
            var out: [String: Any] = ["id": id, "name": name]
            if let pic = d["imgurl"] as? String, !pic.isEmpty { out["pic"] = pic }
            return out
        }
        // 没头像的补一次（只补前 8 个，且并发）
        let need = base.enumerated().filter { ($0.element["pic"] as? String ?? "").isEmpty }.map { $0.offset }
        if !need.isEmpty {
            var pics: [Int: String] = [:]
            await withTaskGroup(of: (Int, String).self) { group in
                for idx in need {
                    let sid = Self.str(base[idx]["id"])
                    group.addTask { [weak self] in
                        guard let info = await self?.singerInfo(id: sid),
                              let pic = info["pic"] as? String else { return (idx, "") }
                        return (idx, pic)
                    }
                }
                for await (idx, pic) in group where !pic.isEmpty { pics[idx] = pic }
            }
            for (idx, pic) in pics { base[idx]["pic"] = pic }
        }
        fputs("[KG] 歌手搜索 \(keyword)：\(base.count) 个，带图 \(base.filter { ($0["pic"] as? String ?? "").isEmpty == false }.count)\n", stderr)
        return base
    }

    /// 专辑搜索（搜索页「专辑」分栏用）
    func searchAlbums(keyword: String, page: Int = 1, limit: Int = 30) async -> [[String: Any]] {
        var comp = URLComponents(string: "http://mobilecdn.kugou.com/api/v3/search/album")
        comp?.queryItems = [.init(name: "keyword", value: keyword),
                            .init(name: "page", value: String(page)),
                            .init(name: "pagesize", value: String(limit))]
        guard let u = comp?.url?.absoluteString, let obj = await getJSON(u),
              let d = obj["data"] as? [String: Any],
              let info = d["info"] as? [[String: Any]] else { return [] }
        return info.compactMap { a in
            let id = Self.str(a["albumid"])
            let name = Self.str(a["albumname"])
            guard !id.isEmpty, !name.isEmpty else { return nil }
            var out: [String: Any] = ["id": id, "name": name,
                                      "artist": Self.str(a["singername"])]
            if let img = a["imgurl"] as? String, !img.isEmpty {
                out["pic"] = Self.httpsify(img.replacingOccurrences(of: "{size}", with: "480"))
            }
            let pt = Self.str(a["publishtime"])
            if !pt.isEmpty { out["date"] = String(pt.prefix(10)) }
            if let n = a["songcount"] as? Int { out["songCount"] = n }
            if let sid = a["singerid"] as? Int, sid > 0 { out["singerId"] = String(sid) }
            return out
        }
    }

    /// 歌手详情（图 / 简介）
    func singerInfo(id: String) async -> [String: Any]? {
        guard let obj = await getJSON(
            "http://mobilecdn.kugou.com/api/v3/singer/info?singerid=\(id)"),
              let d = obj["data"] as? [String: Any] else { return nil }
        var out: [String: Any] = ["id": id, "name": Self.str(d["singername"])]
        if let img = d["imgurl"] as? String, !img.isEmpty {
            out["pic"] = Self.httpsify(img.replacingOccurrences(of: "{size}", with: "480"))
        }
        let intro = Self.str(d["intro"])
        if !intro.isEmpty { out["desc"] = intro }
        if let n = d["songcount"] as? Int { out["songCount"] = n }
        if let n = d["albumcount"] as? Int { out["albumCount"] = n }
        return out
    }

    /// 歌手单曲（按热度 = 歌曲排行）
    func singerSongs(id: String, page: Int = 1, limit: Int = 30) async -> [[String: Any]] {
        let u = "http://mobilecdn.kugou.com/api/v3/singer/song?singerid=\(id)"
            + "&page=\(page)&pagesize=\(limit)&sort=1"
        guard let obj = await getJSON(u),
              let d = obj["data"] as? [String: Any],
              let info = d["info"] as? [[String: Any]] else { return [] }
        return info.compactMap { Self.lxSong($0) }
    }

    /// 歌手专辑列表
    func singerAlbums(id: String, page: Int = 1, limit: Int = 30) async -> [[String: Any]] {
        let u = "http://mobilecdn.kugou.com/api/v3/singer/album?singerid=\(id)"
            + "&page=\(page)&pagesize=\(limit)"
        guard let obj = await getJSON(u),
              let d = obj["data"] as? [String: Any],
              let info = d["info"] as? [[String: Any]] else { return [] }
        return info.compactMap { a in
            let aid = Self.str(a["albumid"])
            let name = Self.str(a["albumname"])
            guard !aid.isEmpty, !name.isEmpty else { return nil }
            var out: [String: Any] = ["id": aid, "name": name,
                                      "artist": Self.str(a["singername"])]
            if let img = a["imgurl"] as? String, !img.isEmpty {
                out["pic"] = Self.httpsify(img.replacingOccurrences(of: "{size}", with: "480"))
            }
            let pt = Self.str(a["publishtime"])
            if !pt.isEmpty { out["date"] = String(pt.prefix(10)) }
            if let n = a["songcount"] as? Int { out["songCount"] = n }
            return out
        }
    }

    /// 专辑详情 + 曲目
    func albumFull(id: String) async -> [String: Any] {
        var info: [String: Any] = ["id": id]
        if let obj = await getJSON("http://mobilecdn.kugou.com/api/v3/album/info?albumid=\(id)"),
           let d = obj["data"] as? [String: Any] {
            info["name"] = Self.str(d["albumname"])
            info["artist"] = Self.str(d["singername"])
            info["singerId"] = Self.str(d["singerid"])
            let pt = Self.str(d["publishtime"])
            if !pt.isEmpty { info["date"] = String(pt.prefix(10)) }
            if let tp = d["trans_param"] as? [String: Any],
               let uc = tp["union_cover"] as? String {
                info["pic"] = Self.httpsify(uc.replacingOccurrences(of: "{size}", with: "480"))
            }
            if let intro = d["intro"] as? String, !intro.isEmpty { info["desc"] = intro }
        }

        var songs: [[String: Any]] = []
        var page = 1
        while page <= 8 {                       // 最多 8 页 × 30 首，防超大专辑
            let u = "http://mobilecdn.kugou.com/api/v3/album/song?albumid=\(id)"
                + "&page=\(page)&pagesize=30"
            guard let obj = await getJSON(u),
                  let d = obj["data"] as? [String: Any],
                  let list = d["info"] as? [[String: Any]], !list.isEmpty else { break }
            songs.append(contentsOf: list.compactMap { Self.lxSong($0) })
            let total = (d["total"] as? Int) ?? songs.count
            if songs.count >= total { break }
            page += 1
        }
        // 封面兜底：专辑接口有时不给 union_cover，用第一首歌的封面顶上
        if (info["pic"] as? String ?? "").isEmpty,
           let first = songs.first, let img = first["img"] as? String, !img.isEmpty {
            info["pic"] = img.replacingOccurrences(of: "/240/", with: "/480/")
        }
        info["songs"] = songs
        info["trackCount"] = songs.count
        fputs("[KG] 专辑 \(id) 曲目 \(songs.count) 首\n", stderr)
        return info
    }

    /// 歌手页一次性数据：详情 + 单曲（前 50）+ 专辑（前 30）
    func artistFull(id: String, name: String = "") async -> [String: Any] {
        var out: [String: Any] = ["id": id, "name": name]
        if let info = await singerInfo(id: id) {
            for (k, v) in info { out[k] = v }
        }
        async let songs = singerSongs(id: id, page: 1, limit: 50)
        async let albums = singerAlbums(id: id, page: 1, limit: 30)
        out["songs"] = await songs
        out["albums"] = await albums
        fputs("[KG] 歌手 \(id) \(name) 单曲 \((out["songs"] as? [Any])?.count ?? 0) 张专辑 \((out["albums"] as? [Any])?.count ?? 0)\n", stderr)
        return out
    }

    // MARK: - 工具

    /// 图片地址统一升到 https：WKWebView 里 http 图会被 ATS 拦掉（实测 naturalWidth=0，页面只剩空框）
    static func httpsify(_ u: String) -> String {
        if u.hasPrefix("http://") { return "https://" + u.dropFirst(7) }
        return u
    }

    static func md5(_ s: String) -> String {
        guard let data = s.data(using: .utf8) else { return "" }
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
}

extension KugouService {
    /// 歌单搜索（推荐歌单用）
    func searchSpecial(keyword: String, limit: Int = 10, page: Int = 1) async -> [[String: Any]] {
        var comp = URLComponents(string: "http://mobilecdn.kugou.com/api/v3/search/special")
        comp?.queryItems = [.init(name: "keyword", value: keyword),
                            .init(name: "page", value: "\(page)"),
                            .init(name: "pagesize", value: "\(limit)")]
        guard let u = comp?.url?.absoluteString, let obj = await getJSON(u),
              let data = obj["data"] as? [String: Any],
              let info = data["info"] as? [[String: Any]] else { return [] }
        return info.compactMap { d in
            let name = (d["specialname"] as? String) ?? ""
            let id = "\(d["specialid"] ?? "")"
            guard !name.isEmpty, !id.isEmpty else { return nil }
            var out: [String: Any] = ["id": id, "name": name]
            if let pic = d["imgurl"] as? String, !pic.isEmpty {
                out["pic"] = pic.replacingOccurrences(of: "{size}", with: "240")
            }
            if let c = d["playcount"] as? Int { out["count"] = c }
            return out
        }
    }

    /// 封面：和 mapList 一样优先用 trans_param.union_cover（{size}→240，http 升 https）。
    /// 不能用 album_id 拼 /stdmusic/240/<id>.jpg——酷狗对无效路径返回固定占位图（黑胶唱片），所有歌同一张。
    static func unionCover(_ d: [String: Any], size: Int = 240) -> String {
        if let trans = d["trans_param"] as? [String: Any],
           let uc = trans["union_cover"] as? String, !uc.isEmpty {
            var c = uc.replacingOccurrences(of: "{size}", with: "\(size)")
            if c.hasPrefix("http://") { c = "https://" + c.dropFirst(7) }
            return c
        }
        return ""
    }

    /// 歌单里的歌
    func specialSongs(id: String, limit: Int = 30) async -> [[String: Any]] {
        var comp = URLComponents(string: "http://mobilecdn.kugou.com/api/v3/special/song")
        comp?.queryItems = [.init(name: "specialid", value: id),
                            .init(name: "page", value: "1"),
                            .init(name: "pagesize", value: "\(limit)"),
                            .init(name: "version", value: "8000")]
        guard let u = comp?.url?.absoluteString, let obj = await getJSON(u),
              let data = obj["data"] as? [String: Any],
              let info = data["info"] as? [[String: Any]] else { return [] }
        return info.compactMap { d in
            let filename = (d["filename"] as? String) ?? ""
            let parts = filename.components(separatedBy: " - ")
            let artist = parts.count > 1 ? parts[0] : ""
            let title = parts.count > 1 ? parts[1] : filename
            let hash = (d["hash"] as? String) ?? ""
            guard !title.isEmpty, !hash.isEmpty else { return nil }
            var out: [String: Any] = ["title": title, "artist": artist,
                                      "name": title, "singer": artist,
                                      "hash": hash, "provider": "kg"]
            if let aid = d["album_id"], "\(aid)" != "0" { out["albumId"] = "\(aid)" }
            let uc = Self.unionCover(d)
            if !uc.isEmpty { out["cover"] = uc }
            return out
        }
    }
}

extension KugouService {
    /// 新歌榜（找 rank 列表里名字含「新歌」的榜，再拉歌曲）
    func newSongs(limit: Int = 30) async -> [[String: Any]] {
        guard let listURL = "http://mobilecdn.kugou.com/api/v3/rank/list?withsong=0&page=1&pagesize=50".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let obj = await getJSON(listURL),
              let data = obj["data"] as? [String: Any],
              let info = data["info"] as? [[String: Any]] else { return [] }
        let hit = info.first { ((($0["rankname"] as? String) ?? "")).contains("新歌") }
        guard let rankId = hit?["rankid"] else { return [] }
        let url = "http://mobilecdn.kugou.com/api/v3/rank/song?rankid=\(rankId)&page=1&pagesize=\(limit)&version=8000"
        guard let obj2 = await getJSON(url),
              let d2 = obj2["data"] as? [String: Any],
              let songs = d2["info"] as? [[String: Any]] else { return [] }
        return songs.compactMap { d in
            let filename = (d["filename"] as? String) ?? (d["songname"] as? String) ?? ""
            let parts = filename.components(separatedBy: " - ")
            let artist = (d["singername"] as? String) ?? (parts.count > 1 ? parts[0] : "")
            let title = (d["songname"] as? String) ?? (parts.count > 1 ? parts[1] : filename)
            let hash = (d["hash"] as? String) ?? ""
            guard !title.isEmpty, !hash.isEmpty else { return nil }
            var out: [String: Any] = ["title": title, "artist": artist, "name": title,
                                      "singer": artist, "hash": hash, "provider": "kg"]
            if let aid = d["album_id"], "\(aid)" != "0" { out["albumId"] = "\(aid)" }
            let uc = Self.unionCover(d)
            if !uc.isEmpty { out["cover"] = uc }
            return out
        }
    }
}

extension KugouService {
    /// 官方榜单列表
    func ranks(limit: Int = 10) async -> [[String: Any]] {
        let url = "http://mobilecdn.kugou.com/api/v3/rank/list?withsong=0&page=1&pagesize=\(limit)"
        guard let obj = await getJSON(url),
              let data = obj["data"] as? [String: Any],
              let info = data["info"] as? [[String: Any]] else { return [] }
        return info.compactMap { d in
            let name = (d["rankname"] as? String) ?? ""
            let id = "\(d["rankid"] ?? "")"
            guard !name.isEmpty, !id.isEmpty else { return nil }
            var out: [String: Any] = ["id": id, "name": name]
            if let pic = d["imgurl"] as? String, !pic.isEmpty {
                out["pic"] = pic.replacingOccurrences(of: "{size}", with: "240")
            }
            return out
        }
    }

    /// 榜单歌曲
    func rankSongs(rankId: String, limit: Int = 40) async -> [[String: Any]] {
        let url = "http://mobilecdn.kugou.com/api/v3/rank/song?rankid=\(rankId)&page=1&pagesize=\(limit)&version=8000"
        guard let obj = await getJSON(url),
              let d = obj["data"] as? [String: Any],
              let info = d["info"] as? [[String: Any]] else { return [] }
        return info.compactMap { d in
            let filename = (d["filename"] as? String) ?? (d["songname"] as? String) ?? ""
            let parts = filename.components(separatedBy: " - ")
            let artist = (d["singername"] as? String) ?? (parts.count > 1 ? parts[0] : "")
            let title = (d["songname"] as? String) ?? (parts.count > 1 ? parts[1] : filename)
            let hash = (d["hash"] as? String) ?? ""
            guard !title.isEmpty, !hash.isEmpty else { return nil }
            var out: [String: Any] = ["title": title, "artist": artist, "name": title,
                                      "singer": artist, "hash": hash, "provider": "kg"]
            if let aid = d["album_id"], "\(aid)" != "0" { out["albumId"] = "\(aid)" }
            let uc = Self.unionCover(d)
            if !uc.isEmpty { out["cover"] = uc }
            return out
        }
    }

    /// 过滤抖音/DJ/车载类低质歌单
    static func looksLowQualitySpecial(_ name: String) -> Bool {
        let bad = ["DJ", "dj", "车载", "抖音", "串烧", "慢摇", "喊麦", "AI", "ai", "伴奏"]
        return bad.contains { name.contains($0) }
    }
}
