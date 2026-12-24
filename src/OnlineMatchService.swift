// 在线匹配歌词 / 封面 / 标签服务（2026-11-16 重写：Windows 对齐）
//
// ⚠️ 为什么需要（2026-10-23，2026-11-16 扩写）：
//   歌曲右键菜单「🔎 在线匹配歌词 / 封面…」调用 matchSearch / matchApply；
//   播放页在没歌词时会调 matchAutoLyric 自动补（只回显不写盘）；
//   曲库/文件夹右键「批量匹配歌词」调用 matchBatchStart / matchBatchCancel。
//
// 覆盖源：
//   · 国内五平台：酷我 / 酷狗 / QQ / 网易云 / 咪咕（走网页里的洛雪 SDK，各平台自己解析）
//   · LRCLIB（开放歌词 API，自带 syncedLyrics）
//   · MusicBrainz（录音检索，写全套标签）
//   · Cover Art Archive（MusicBrainz 封面）
//
// 打分：标题 / 艺人 / 时长 / 专辑 加权 → 0~100，≥80 前端高亮；宁缺勿错的取舍：
//   时长差 > 15 秒直接判为不同录音（不给高分），批量匹配只认 ≥80。
//
// 应用选项（matchApply）：
//   saveLrc     写旁挂 .lrc（同名）
//   overwriteLrc 已有 .lrc 是否覆盖（默认 true）
//   saveCover   写同目录 cover.jpg/png（专辑共享）
//   overwriteCover 已有封面是否覆盖（默认 false）
//   embed       把封面/标签嵌进音频文件（ffmpeg -c copy）
//   writeTags   写文本标签（MusicBrainz 候选写全套：标题/艺人/专辑/专辑艺人/日期/曲号/碟号/流派/ISRC）

import Foundation

final class OnlineMatchService {
    static let shared = OnlineMatchService()

    private init() {}

    // 平台表（provider → 中文名）
    static let platforms: [(String, String)] = [
        ("kw", "酷我音乐"), ("kg", "酷狗音乐"), ("tx", "QQ音乐"),
        ("wy", "网易云"), ("mg", "咪咕音乐"),
    ]

    // MARK: - 本地元数据

    private func localInfo(path: String) -> [String: Any] {
        let m = AudioMetaService.shared.meta(path: path)
        var out: [String: Any] = [:]
        out["title"] = (m["title"] as? String) ?? ""
        out["artist"] = (m["artist"] as? String) ?? ""
        out["album"] = (m["album"] as? String) ?? ""
        out["duration"] = (m["duration"] as? Double) ?? 0
        return out
    }

    // MARK: - 搜索候选

    /// 返回 {ok, local, keyword, candidates, providers}
    ///   providers: [{id,label,ok,count,error}] —— 哪个源失败，原因写中文
    func matchSearch(path: String, keyword: String, intl: Bool) async -> [String: Any] {
        let local = localInfo(path: path)
        let localTitle = (local["title"] as? String) ?? ""
        let localArtist = (local["artist"] as? String) ?? ""
        let localDur = (local["duration"] as? Double) ?? 0
        let localAlbum = (local["album"] as? String) ?? ""

        var kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if kw.isEmpty {
            kw = [localTitle, localArtist].filter { !$0.isEmpty }.joined(separator: " ")
        }
        guard !kw.isEmpty else {
            return ["ok": false, "reason": "文件里没有可用的标题/艺人标签，请输入关键词", "local": local]
        }

        // 搜索词：有关键词就按关键词分词（关键词里通常已含歌手），否则用本地标签
        let qTitle = localTitle.isEmpty ? kw : localTitle
        let qArtist = localArtist

        var cands: [[String: Any]] = []
        var status: [[String: Any]] = []

        // ---- 1. 国内五平台（并行）----
        let plat = await Self.platformSearch(keyword: kw, limit: 8)
        status.append(contentsOf: plat.status)
        cands.append(contentsOf: plat.candidates.map {
            var c = $0
            c["score"] = Self.score(name: (c["name"] as? String) ?? "",
                                    artist: (c["artist"] as? String) ?? "",
                                    album: (c["album"] as? String) ?? "",
                                    dur: (c["duration"] as? Double) ?? 0,
                                    wantTitle: qTitle, wantArtist: qArtist, wantDur: localDur,
                                    wantAlbum: localAlbum)
            return c
        })

        if intl {
            // ---- 2. LRCLIB：歌词候选（带同步歌词正文，应用时不用再请求）----
            let lr = await MatchSources.lrclibCandidates(title: qTitle, artist: qArtist,
                                                         dur: localDur, limit: 6)
            status.append(["id": "lrclib", "label": "LRCLIB", "ok": lr.error == nil,
                           "count": lr.list.count, "error": lr.error ?? ""])
            for e in lr.list {
                let name = (e["name"] as? String) ?? ""
                let artist = (e["artist"] as? String) ?? ""
                let dur = (e["duration"] as? Double) ?? 0
                let c: [String: Any] = [
                    "name": name, "artist": artist,
                    "album": (e["album"] as? String) ?? "",
                    "cover": "", "duration": dur,
                    "provider": "lrclib", "providerLabel": "LRCLIB 歌词",
                    "song": e["song"] ?? [:],
                    "_lrclib": e,
                    "score": Self.score(name: name, artist: artist, album: "",
                                        dur: dur, wantTitle: qTitle,
                                        wantArtist: qArtist, wantDur: localDur,
                                        wantAlbum: localAlbum),
                ]
                cands.append(c)
            }

            // ---- 3. MusicBrainz（标签 + Cover Art Archive 封面）----
            let mb = await MatchSources.musicBrainz(title: qTitle, artist: qArtist, dur: localDur,
                                                    localAlbum: (local["album"] as? String) ?? "")
            status.append(["id": "mb", "label": "MusicBrainz", "ok": mb.error == nil,
                           "count": mb.list.count, "error": mb.error ?? ""])
            for e in mb.list {
                let name = (e["name"] as? String) ?? ""
                let artist = (e["artist"] as? String) ?? ""
                let dur = (e["duration"] as? Double) ?? 0
                cands.append([
                    "name": name, "artist": artist,
                    "album": (e["album"] as? String) ?? "",
                    "cover": (e["cover"] as? String) ?? "",
                    "duration": dur,
                    "provider": "mb", "providerLabel": "MusicBrainz 全标签",
                    "song": e["song"] ?? [:],
                    "_mb": e["_mb"] ?? [:],
                    "score": Self.score(name: name, artist: artist,
                                        album: (e["album"] as? String) ?? "",
                                        dur: dur, wantTitle: qTitle,
                                        wantArtist: qArtist, wantDur: localDur,
                                        wantAlbum: localAlbum),
                ])
            }
        }

        // ---- 4. 去重（同标题 + 同艺人只留最高分；多来源合并 provider 列表）----
        var seen: [String: Int] = [:]
        var out: [[String: Any]] = []
        for var c in cands.sorted(by: { (($0["score"] as? Int) ?? 0) > (($1["score"] as? Int) ?? 0) }) {
            let key = Self.norm((c["name"] as? String) ?? "")
                + "|" + Self.norm((c["artist"] as? String) ?? "")
            if key == "|" { continue }
            if let i = seen[key] {
                var froms = (out[i]["alsoFrom"] as? [String]) ?? []
                let p = (c["provider"] as? String) ?? ""
                if !p.isEmpty && !froms.contains(p) { froms.append(p) }
                out[i]["alsoFrom"] = froms
                // 有封面的优先保留封面
                if ((out[i]["cover"] as? String) ?? "").isEmpty,
                   let cv = c["cover"] as? String, !cv.isEmpty {
                    out[i]["cover"] = cv
                }
                continue
            }
            seen[key] = out.count
            if (c["alsoFrom"] == nil) { c["alsoFrom"] = [String]() }
            out.append(c)
            if out.count >= 40 { break }
        }

        let failed = status.filter { (($0["ok"] as? Bool) ?? false) == false }
        if out.isEmpty {
            let why = failed.isEmpty
                ? "各平台都没有搜到（换个关键词试试）"
                : "全部源都没搜到：" + failed.map {
                    "\($0["label"] ?? "") \($0["error"] ?? "无结果")"
                  }.joined(separator: "；")
            return ["ok": false, "reason": why, "local": local,
                    "keyword": kw, "providers": status]
        }

        return ["ok": true, "local": local, "keyword": kw,
                "candidates": Array(out.prefix(30)),
                "providers": status]
    }

    // MARK: 五平台搜索

    private static func platformSearch(keyword: String, limit: Int)
        async -> (candidates: [[String: Any]], status: [[String: Any]]) {
        var cands: [[String: Any]] = []
        var status: [[String: Any]] = []
        await withTaskGroup(of: (String, String, [[String: Any]], String?).self) { group in
            for (id, label) in platforms {
                group.addTask {
                    let r = await Bridge.shared.searchViaLxSDK(
                        provider: id, keyword: keyword, page: 1, limit: limit)
                    guard let d = r as? [String: Any] else {
                        return (id, label, [[String: Any]](), "搜索接口没有返回数据")
                    }
                    let songs = (d["songs"] as? [[String: Any]]) ?? []
                    let err = (d["error"] as? String) ?? ""
                    var list: [[String: Any]] = []
                    for s in songs {
                        let c = convert(s, provider: id, label: label)
                        if (c["name"] as? String)?.isEmpty ?? true { continue }
                        list.append(c)
                    }
                    if list.isEmpty {
                        return (id, label, [[String: Any]](), err.isEmpty ? "没有结果" : err)
                    }
                    return (id, label, list, nil)
                }
            }
            for await (id, label, list, err) in group {
                status.append(["id": id, "label": label, "ok": err == nil,
                               "count": list.count, "error": err ?? ""])
                cands.append(contentsOf: list)
            }
        }
        // 保持平台顺序稳定（taskGroup 返回顺序不定）
        let order = platforms.map { $0.0 }
        status.sort { (order.firstIndex(of: ($0["id"] as? String) ?? "") ?? 99)
                    < (order.firstIndex(of: ($1["id"] as? String) ?? "") ?? 99) }
        return (cands, status)
    }

    /// 各平台 search 结果 → 匹配候选
    private static func convert(_ s: [String: Any], provider: String, label: String) -> [String: Any] {
        let name = (s["name"] as? String) ?? (s["songname"] as? String) ?? ""
        let artist = (s["artist"] as? String) ?? (s["singer"] as? String) ?? ""
        let album = (s["album"] as? String) ?? (s["albumName"] as? String) ?? ""
        let cover = (s["cover"] as? String) ?? (s["img"] as? String) ?? (s["pic"] as? String) ?? ""
        var dur: Double = 0
        if let d = s["duration"] as? Double { dur = d }
        else if let d = s["duration"] as? Int { dur = Double(d) }
        else if let d = s["interval"] as? Double { dur = d }
        else if let d = s["interval"] as? Int { dur = Double(d) }
        else if let iv = s["interval"] as? String {
            if let d = Double(iv) { dur = d }
            else if iv.contains(":") {
                let p = iv.split(separator: ":")
                if p.count == 2, let m = Int(p[0]), let sec = Int(p[1]) { dur = Double(m * 60 + sec) }
            }
        }
        var c: [String: Any] = [
            "name": name, "artist": artist, "album": album,
            "cover": cover, "duration": dur,
            "provider": provider, "providerLabel": label,
            "song": s, "score": 0,
        ]
        if let rid = s["rid"] as? String { c["rid"] = rid }
        return c
    }

    // MARK: 归一化 + 打分

    /// 歌名/艺人归一化：繁→简、去空格标点、全角转半角、小写
    static func norm(_ s: String) -> String {
        if s.isEmpty { return "" }
        var t = ZhSimplify.hasTraditional(s) ? ZhSimplify.simplify(s) : s
        t = t.lowercased()
        // 全角 → 半角
        var ascii = ""
        ascii.reserveCapacity(t.count)
        for ch in t {
            if let v = ch.unicodeScalars.first?.value, ch.unicodeScalars.count == 1,
               v >= 0xFF01, v <= 0xFF5E, let sc = Unicode.Scalar(v - 0xFEE0) {
                ascii.append(Character(sc))
            } else {
                ascii.append(ch)
            }
        }
        let drop = CharacterSet(charactersIn:
            " \t\n-_·・.。,，()（）[]【】《》<>!！?？'\"’“”/\\&+|~:：;；*#＃@")
        var out = ""
        out.unicodeScalars.append(contentsOf: ascii.unicodeScalars.filter { !drop.contains($0) })
        return out
    }

    /// 相似度打分（0~100）。宁缺勿错：时长差 > 15 秒直接判为不同录音。
    static func score(name: String, artist: String, album: String, dur: Double,
                      wantTitle: String, wantArtist: String, wantDur: Double,
                      wantAlbum: String = "") -> Int {
        let n = norm(name), t = norm(wantTitle)
        let a = norm(artist), wa = norm(wantArtist)
        var s = 0

        // 标题：50
        if !t.isEmpty && !n.isEmpty {
            if n == t { s += 50 }
            else if n.contains(t) || t.contains(n) { s += 34 }
            else {
                // 前 4 字相同也算一点（「晴天」vs「晴天(电影版)」）
                let p = min(4, min(n.count, t.count))
                if p >= 2 && n.prefix(p) == t.prefix(p) { s += 18 }
            }
        }
        // 艺人：28（多艺人用 / 、 & 分隔，有交集即算）
        if !wa.isEmpty {
            if a == wa { s += 28 }
            else if !a.isEmpty {
                let aset = Set(a.split(whereSeparator: { "/、&,，".contains($0) }).map(String.init))
                let wset = Set(wa.split(whereSeparator: { "/、&,，".contains($0) }).map(String.init))
                if !aset.isDisjoint(with: wset) { s += 22 }
                else if a.contains(wa) || wa.contains(a) { s += 15 }
            }
        }
        // 时长：18。差 15 秒以上当不同录音，不给时长分
        if wantDur > 5 && dur > 5 {
            let d = abs(dur - wantDur)
            if d <= 2 { s += 18 }
            else if d <= 5 { s += 14 }
            else if d <= 10 { s += 7 }
            else if d <= 15 { s += 3 }
        } else if wantDur <= 5 {
            // 本地读不到时长时，不惩罚（最多扣分无意义）
            s += 6
        }
        // 专辑：本地专辑标签能对上 → +8（同标题同艺人的现场版/精选集靠这一项区分）
        if !album.isEmpty && !wantAlbum.isEmpty {
            let x = norm(album), y = norm(wantAlbum)
            if x == y { s += 8 }
            else if x.contains(y) || y.contains(x) { s += 4 }
        }
        // ⚠️ 宁缺勿错：时长差得多说明不是同一个录音（现场版/伴奏/翻唱），
        //    即使标题+艺人 100% 一样也压到 80 以下，不让它进自动落盘。
        if wantDur > 5 && dur > 5 {
            let d = abs(dur - wantDur)
            if d > 30 { s = min(s, 50) }
            else if d > 20 { s = min(s, 65) }
            else if d > 15 { s = min(s, 79) }
        }
        return min(100, s)
    }

    // MARK: - 应用匹配

    /// 返回 {ok, lrc, cover, embedded, tagged, notes, lrcPath, coverPath}
    func matchApply(_ payload: [String: Any]) async -> [String: Any] {
        guard let path = payload["path"] as? String, !path.isEmpty else {
            return ["ok": false, "reason": "缺少文件路径"]
        }
        guard FileManager.default.fileExists(atPath: path) else {
            return ["ok": false, "reason": "文件不存在：\(path)"]
        }
        let provider = (payload["provider"] as? String) ?? "kw"
        let song = (payload["song"] as? [String: Any]) ?? [:]
        let lrInfo = (payload["_lrclib"] as? [String: Any]) ?? [:]
        let mbInfo = (payload["_mb"] as? [String: Any]) ?? [:]

        let saveLrc = (payload["saveLrc"] as? Bool) ?? true
        let saveCover = (payload["saveCover"] as? Bool) ?? true
        let embed = (payload["embed"] as? Bool) ?? false
        let writeTags = (payload["writeTags"] as? Bool) ?? false
        let overwriteLrc = (payload["overwriteLrc"] as? Bool) ?? true
        let overwriteCover = (payload["overwriteCover"] as? Bool) ?? false

        let dir = (path as NSString).deletingLastPathComponent
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let fm = FileManager.default
        let lrcPath = (dir as NSString).appendingPathComponent("\(stem).lrc")

        var notes: [String] = []
        var wroteLrc = false
        var wroteCover = false
        var coverFile: String? = nil

        // ---- 1. 歌词 ----
        var lrcText: String? = nil
        if saveLrc {
            if fm.fileExists(atPath: lrcPath) && !overwriteLrc {
                notes.append("已存在 \(stem).lrc，未覆盖")
            } else {
                lrcText = await fetchLyricText(provider: provider, song: song,
                                               lr: lrInfo, mb: mbInfo)
                if let lrc = lrcText, !lrc.isEmpty {
                    do {
                        try lrc.write(toFile: lrcPath, atomically: true, encoding: .utf8)
                        wroteLrc = true
                        notes.append("歌词已存 .lrc")
                    } catch {
                        notes.append("歌词写入失败：\(error.localizedDescription)")
                    }
                } else {
                    notes.append("没能拿到歌词（该平台无版权或接口失败）")
                }
            }
        }

        // ---- 2. 封面 ----
        if saveCover {
            var coverURL = ((song["cover"] as? String) ?? (song["img"] as? String)
                            ?? (song["pic"] as? String) ?? "")
            // MusicBrainz 候选：优先 Cover Art Archive
            if provider == "mb", let c = mbInfo["cover"] as? String, !c.isEmpty {
                coverURL = c
            } else if provider == "mb" {
                if let u = await MatchSources.caaCover(
                    releaseGroup: (mbInfo["releaseGroupId"] as? String) ?? "",
                    release: (mbInfo["releaseId"] as? String) ?? ""), !u.isEmpty {
                    coverURL = u
                }
            } else if coverURL.isEmpty {
                // 平台候选没封面：走 SourceAPI 的官方大图
                let picArgs: [String: Any] = ["provider": provider, "song": song]
                if let pc = await SourceAPI.shared.picture(args: [picArgs]) as? [String: Any],
                   let cu = pc["url"] as? String, !cu.isEmpty {
                    coverURL = cu
                }
            }
            let coverTarget = (dir as NSString).appendingPathComponent("cover.jpg")
            let coverTargetPNG = (dir as NSString).appendingPathComponent("cover.png")
            let existing = [coverTarget, coverTargetPNG].first { fm.fileExists(atPath: $0) }
            if existing != nil && !overwriteCover {
                notes.append("目录已有封面（\(((existing! as NSString).lastPathComponent))），未覆盖")
                coverFile = existing
            } else if !coverURL.isEmpty {
                if let (data, ext) = await Self.fetchImage(coverURL), data.count > 1000 {
                    let target = ext == "png" ? coverTargetPNG : coverTarget
                    if (try? data.write(to: URL(fileURLWithPath: target))) != nil {
                        wroteCover = true
                        coverFile = target
                        if let old = existing, old != target { try? fm.removeItem(atPath: old) }
                        notes.append("封面已存 \(ext == "png" ? "cover.png" : "cover.jpg")")
                    } else {
                        notes.append("封面写入失败（目录不可写）")
                    }
                } else {
                    notes.append("没能拿到封面（封面源不可达）")
                }
            } else {
                notes.append("这个候选没有封面")
            }
        }

        // ---- 3. 写标签 / 嵌入 ----
        var tagged = false
        if writeTags || embed {
            var fields: [String: Any] = ["path": path]
            if provider == "mb" && !mbInfo.isEmpty {
                // MusicBrainz：全套标签
                if let v = mbInfo["title"] as? String, !v.isEmpty { fields["title"] = v }
                if let v = mbInfo["artist"] as? String, !v.isEmpty { fields["artist"] = v }
                if let v = mbInfo["album"] as? String, !v.isEmpty { fields["album"] = v }
                if let v = mbInfo["albumArtist"] as? String, !v.isEmpty { fields["albumArtist"] = v }
                if let v = mbInfo["date"] as? String, !v.isEmpty { fields["date"] = v }
                if let v = mbInfo["track"] as? String, !v.isEmpty { fields["track"] = v }
                if let v = mbInfo["disc"] as? String, !v.isEmpty { fields["disc"] = v }
                if let v = mbInfo["genre"] as? String, !v.isEmpty { fields["genre"] = v }
                if let v = mbInfo["isrc"] as? String, !v.isEmpty {
                    fields["comment"] = "ISRC: \(v)"
                }
            } else {
                if let v = song["name"] as? String, !v.isEmpty { fields["title"] = v }
                if let v = song["artist"] as? String, !v.isEmpty { fields["artist"] = v }
                if let v = song["album"] as? String, !v.isEmpty { fields["album"] = v }
            }
            if let cf = coverFile { fields["coverFile"] = cf }
            let r = await MediaTagService.shared.tagEdit(fields)
            tagged = (r["ok"] as? Bool) ?? false
            if !tagged {
                let why = (r["reason"] as? String) ?? (r["error"] as? String) ?? "未知原因"
                notes.append("标签写入失败：\(why)")
            } else {
                notes.append(provider == "mb" ? "已写入全套标签（MusicBrainz）" : "已写入曲目标签")
            }
        }

        if provider == "mb" {
            let localAlbum = (AudioMetaService.shared.meta(path: path)["album"] as? String) ?? ""
            let mbAlbum = (mbInfo["album"] as? String) ?? ""
            if !localAlbum.isEmpty && !mbAlbum.isEmpty
                && Self.norm(localAlbum) != Self.norm(mbAlbum) {
                notes.append("专辑按 MusicBrainz 写入「\(mbAlbum)」（本地是「\(localAlbum)」）")
            }
        }

        // 回填资料库记录（下载的裸音频常常没有专辑标签）
        if provider == "mb" && !mbInfo.isEmpty {
            LibraryStore.shared.updateTrackMeta(
                path: path,
                title: mbInfo["title"] as? String,
                artist: mbInfo["artist"] as? String,
                album: mbInfo["album"] as? String)
        } else {
            LibraryStore.shared.updateTrackMeta(
                path: path,
                title: song["name"] as? String,
                artist: song["artist"] as? String,
                album: song["album"] as? String)
        }

        return ["ok": true, "lrc": wroteLrc, "cover": wroteCover,
                "tagged": tagged, "embedded": tagged && embed,
                "lrcPath": wroteLrc ? lrcPath : NSNull(),
                "coverPath": (coverFile ?? "") as Any,
                "notes": notes]
    }

    /// 按来源拿歌词正文
    private func fetchLyricText(provider: String, song: [String: Any],
                                lr: [String: Any], mb: [String: Any]) async -> String? {
        // 1. LRCLIB 候选自带同步歌词正文
        if provider == "lrclib" {
            if let s = lr["lrc"] as? String, !s.isEmpty { return s }
            return nil
        }
        // 2. MusicBrainz 候选：LRCLIB 按标签再查一次
        if provider == "mb" {
            let title = (mb["title"] as? String) ?? ""
            let artist = (mb["artist"] as? String) ?? ""
            let dur = (mb["duration"] as? Double) ?? 0
            if let h = await MatchSources.lrclibLyric(title: title, artist: artist, dur: dur) {
                return h
            }
        }
        // 3. 五平台：走已验过的平台歌词链路
        let args: [String: Any] = ["provider": provider, "song": song]
        if provider == "mb" {
            // 平台候选不在地；用 SourceAPI 外部源兜底（LRCLIB + AMLL）
            let t = (mb["title"] as? String) ?? ""
            let a = (mb["artist"] as? String) ?? ""
            let d = (mb["duration"] as? Double) ?? 0
            if let r = await SourceAPI.shared.lyricExternal(
                args: [["title": t, "artist": a, "duration": d]]) as? [String: Any],
               let lrc = r["lrc"] as? String, !lrc.isEmpty {
                return lrc
            }
            return nil
        }
        if let ly = await SourceAPI.shared.lyric(args: [args]) as? [String: Any],
           let lrc = ly["lrc"] as? String, !lrc.isEmpty {
            return lrc
        }
        return nil
    }

    /// 下图片，返回 (data, "jpg"|"png")
    static func fetchImage(_ urlStr: String) async -> (Data, String)? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                     + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        // 平台封面 CDN 要 Referer
        if url.host?.contains("kuwo") == true {
            req.setValue("https://www.kuwo.cn/", forHTTPHeaderField: "Referer")
        } else if url.host?.contains("kugou") == true {
            req.setValue("https://www.kugou.com/", forHTTPHeaderField: "Referer")
        }
        guard let (d, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200, d.count > 500 else { return nil }
        let isPNG = d.count > 8 && d[0] == 0x89 && d[1] == 0x50
        let isJPG = d.count > 4 && d[0] == 0xFF && d[1] == 0xD8
        if !isPNG && !isJPG { return nil }      // 不是图片（多半是错误页）
        return (d, isPNG ? "png" : "jpg")
    }

    // MARK: - 自动补歌词（播放无歌词本地曲，仅回显不写盘）

    /// mine.matchAutoLyric(path) 或 matchAutoLyric({path, enabled})
    /// 返回 {ok, lrc, tlyric, provider, providerLabel, score, cover}
    ///   ok=false 时带 reason（中文），前端直接显示「暂无歌词」
    func matchAutoLyric(_ args: Any) async -> [String: Any] {
        var path = ""
        var enabledOverride: Bool? = nil
        if let s = args as? String { path = s }
        else if let d = args as? [String: Any] {
            path = (d["path"] as? String) ?? ""
            enabledOverride = d["enabled"] as? Bool
        }
        guard !path.isEmpty else { return ["ok": false, "reason": "缺少文件路径"] }

        // 开关：设置中心「自动补歌词」（默认开）
        let enabled = enabledOverride
            ?? ((UserDefaults.standard.object(forKey: "annieplayer.lrc.autofetch") as? Bool) ?? true)
        guard enabled else { return ["ok": false, "reason": "自动补歌词已关闭", "disabled": true] }

        // 会话缓存（同一首不重复请求；负缓存防止每次切歌都打接口）
        let cacheKey = "\(path)|\(Self.mtime(path))"
        AutoCache.lock.lock()
        if let hit = AutoCache.map[cacheKey] {
            AutoCache.lock.unlock()
            return hit
        }
        if AutoCache.inFlight.contains(cacheKey) {
            AutoCache.lock.unlock()
            return ["ok": false, "reason": "正在匹配中"]
        }
        AutoCache.inFlight.insert(cacheKey)
        AutoCache.lock.unlock()

        let result = await autoLyricLookup(path: path)
        AutoCache.lock.lock()
        AutoCache.inFlight.remove(cacheKey)
        if AutoCache.map.count > 120 { AutoCache.map.removeAll() }
        AutoCache.map[cacheKey] = result
        AutoCache.lock.unlock()
        return result
    }

    private func autoLyricLookup(path: String) async -> [String: Any] {
        let local = localInfo(path: path)
        let title = (local["title"] as? String) ?? ""
        let artist = (local["artist"] as? String) ?? ""
        let dur = (local["duration"] as? Double) ?? 0
        guard !title.isEmpty else {
            return ["ok": false, "reason": "没有标题标签，无法自动匹配"]
        }
        // 本地已有 .lrc → 不需要在线补
        let dir = (path as NSString).deletingLastPathComponent
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let lrcPath = (dir as NSString).appendingPathComponent("\(stem).lrc")
        if let t = try? String(contentsOfFile: lrcPath, encoding: .utf8), !t.isEmpty {
            return ["ok": false, "reason": "本地已有歌词", "local": true]
        }

        // 1. LRCLIB（最快、结果最干净）
        if let lrc = await MatchSources.lrclibLyric(title: title, artist: artist, dur: dur),
           !lrc.isEmpty {
            return ["ok": true, "lrc": lrc, "tlyric": "",
                    "provider": "lrclib", "providerLabel": "LRCLIB",
                    "score": 90, "cover": ""]
        }

        // 2. 国内五平台（并行，取最高分且 ≥80）
        let kw = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        let plat = await Self.platformSearch(keyword: kw, limit: 6)
        var best: [String: Any]? = nil
        var bestScore = 0
        for c in plat.candidates {
            let s = Self.score(name: (c["name"] as? String) ?? "",
                               artist: (c["artist"] as? String) ?? "",
                               album: (c["album"] as? String) ?? "",
                               dur: (c["duration"] as? Double) ?? 0,
                               wantTitle: title, wantArtist: artist, wantDur: dur,
                               wantAlbum: (local["album"] as? String) ?? "")
            if s > bestScore { bestScore = s; best = c }
        }
        if let b = best, bestScore >= 80 {
            let provider = (b["provider"] as? String) ?? ""
            let song = (b["song"] as? [String: Any]) ?? [:]
            if let lrc = await fetchLyricText(provider: provider, song: song, lr: [:], mb: [:]),
               !lrc.isEmpty {
                return ["ok": true, "lrc": lrc, "tlyric": "",
                        "provider": provider,
                        "providerLabel": (b["providerLabel"] as? String) ?? provider,
                        "score": bestScore,
                        "cover": (b["cover"] as? String) ?? ""]
            }
        }

        // 3. 兜底：外部歌词库（LRCLIB 精确 + AMLL 逐词库）
        if let r = await SourceAPI.shared.lyricExternal(
            args: [["title": title, "artist": artist, "duration": dur,
                    "providers": ["lrclib", "amll"]]]) as? [String: Any],
           let lrc = r["lrc"] as? String, !lrc.isEmpty {
            return ["ok": true, "lrc": lrc, "tlyric": "",
                    "provider": (r["source"] as? String) ?? "external",
                    "providerLabel": "外部歌词库", "score": 85,
                    "cover": (best?["cover"] as? String) ?? ""]
        }

        return ["ok": false,
                "reason": bestScore > 0 ? "候选匹配度只有 \(bestScore)%，未采用" : "各源都没有这首歌的歌词",
                "score": bestScore,
                "cover": (best?["cover"] as? String) ?? ""]
    }

    private static func mtime(_ path: String) -> Int {
        Int((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate]
            .flatMap { ($0 as? Date)?.timeIntervalSince1970 } ?? 0)
    }

    // MARK: - 批量匹配（真实进度 / 可取消 / 覆盖选项）

    private let batchLock = NSLock()
    private var batchRunning = false
    private var batchCanceled = false

    /// matchBatchStart(paths, {overwrite})
    func batchStart(_ args: [Any]) -> [String: Any] {
        var paths: [String] = []
        if let arr = args.first as? [String] { paths = arr }
        else if let arr = args.first as? [[String: Any]] {
            paths = arr.compactMap { ($0["path"] as? String) }
        }
        var opts: [String: Any] = [:]
        if args.count > 1, let o = args[1] as? [String: Any] { opts = o }
        // 有些调用把 paths 放在 {paths:[...]} 里
        if paths.isEmpty, let o = args.first as? [String: Any],
           let arr = o["paths"] as? [String] {
            paths = arr
            opts = o
        }
        paths = paths.filter { !$0.isEmpty && !$0.contains("#") }
        guard !paths.isEmpty else { return ["ok": false, "reason": "没有可匹配的曲目"] }

        let overwrite = (opts["overwrite"] as? Bool) ?? false

        batchLock.lock()
        if batchRunning {
            batchLock.unlock()
            return ["ok": false, "reason": "已有批量匹配在进行中"]
        }
        batchRunning = true
        batchCanceled = false
        batchLock.unlock()

        fputs("[MATCH] 批量匹配开始：\(paths.count) 首，覆盖=\(overwrite)\n", stderr)
        Task.detached { [weak self] in
            await self?.runBatch(paths: paths, overwrite: overwrite)
        }
        return ["ok": true, "total": paths.count]
    }

    func batchCancel() -> [String: Any] {
        batchLock.lock()
        let running = batchRunning
        batchCanceled = true
        batchLock.unlock()
        fputs("[MATCH] 批量匹配取消请求（running=\(running)）\n", stderr)
        return ["ok": true, "running": running]
    }

    private func isCanceled() -> Bool {
        batchLock.lock(); defer { batchLock.unlock() }
        return batchCanceled
    }

    private func runBatch(paths: [String], overwrite: Bool) async {
        var done = 0, matched = 0, skipped = 0, failed = 0
        let total = paths.count
        let fm = FileManager.default

        for p in paths {
            if isCanceled() { break }
            let local = localInfo(path: p)
            let title = (local["title"] as? String) ?? ""
            let artist = (local["artist"] as? String) ?? ""
            let dur = (local["duration"] as? Double) ?? 0

            var result = "failed"
            var note = ""

            if !fm.fileExists(atPath: p) {
                note = "文件不存在"
            } else if title.isEmpty && artist.isEmpty {
                note = "没有标题/艺人标签，无法匹配"
            } else {
                // 已有 .lrc 且不覆盖 → 跳过（不计入成功/失败）
                let dir = (p as NSString).deletingLastPathComponent
                let stem = ((p as NSString).lastPathComponent as NSString).deletingPathExtension
                let lrcPath = (dir as NSString).appendingPathComponent("\(stem).lrc")
                if fm.fileExists(atPath: lrcPath) && !overwrite {
                    result = "skipped"
                    note = "已有 .lrc（未勾选覆盖）"
                } else {
                    let kw = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
                    var all = await Self.platformSearch(keyword: kw, limit: 6)
                    if isCanceled() { break }
                    // 平台没结果时补 LRCLIB（歌词源，通常最快命中）
                    var lrCands: [[String: Any]] = []
                    if all.candidates.isEmpty || !artist.isEmpty {
                        let lr = await MatchSources.lrclibCandidates(
                            title: title, artist: artist, dur: dur, limit: 4)
                        for e in lr.list {
                            lrCands.append([
                                "name": (e["name"] as? String) ?? "",
                                "artist": (e["artist"] as? String) ?? "",
                                "album": (e["album"] as? String) ?? "",
                                "duration": (e["duration"] as? Double) ?? 0,
                                "provider": "lrclib",
                                "providerLabel": "LRCLIB",
                                "song": e["song"] ?? [:],
                                "_lrclib": e,
                            ])
                        }
                    }
                    all.candidates.append(contentsOf: lrCands)
                    if isCanceled() { break }

                    var best: [String: Any]? = nil
                    var bestScore = 0
                    for c in all.candidates {
                        let s = Self.score(name: (c["name"] as? String) ?? "",
                                           artist: (c["artist"] as? String) ?? "",
                                           album: (c["album"] as? String) ?? "",
                                           dur: (c["duration"] as? Double) ?? 0,
                                           wantTitle: title, wantArtist: artist, wantDur: dur,
                                           wantAlbum: (local["album"] as? String) ?? "")
                        if s > bestScore { bestScore = s; best = c }
                    }
                    if let b = best, bestScore >= 80 {
                        let provider = (b["provider"] as? String) ?? ""
                        let song = (b["song"] as? [String: Any]) ?? [:]
                        let lr = (b["_lrclib"] as? [String: Any]) ?? [:]
                        let lrc = await fetchLyricText(provider: provider, song: song, lr: lr, mb: [:])
                        if let lrc = lrc, !lrc.isEmpty {
                            do {
                                try lrc.write(toFile: lrcPath, atomically: true, encoding: .utf8)
                                result = "matched"
                                note = "\(provider) \(bestScore)%"
                            } catch {
                                note = "写 .lrc 失败：\(error.localizedDescription)"
                            }
                        } else {
                            note = "匹配到候选（\(bestScore)%）但没拿到歌词"
                        }
                    } else if best != nil {
                        note = "匹配度只有 \(bestScore)%，未采用"
                    } else {
                        note = "各源均无结果"
                    }
                }
            }

            if result == "matched" { matched += 1 }
            else if result == "skipped" { skipped += 1 }
            else { failed += 1 }
            done += 1

            emitBatch(["type": "progress", "done": done, "total": total,
                       "matched": matched, "skipped": skipped, "failed": failed,
                       "path": p, "result": result, "note": note])
            // 限速：避免把平台接口打爆
            try? await Task.sleep(nanoseconds: 150_000_000)
        }

        let canceled = isCanceled()
        batchLock.lock()
        batchRunning = false
        batchCanceled = false
        batchLock.unlock()
        emitBatch(["type": "end", "done": done, "total": total,
                   "matched": matched, "skipped": skipped, "failed": failed,
                   "canceled": canceled])
        fputs("[MATCH] 批量匹配结束：done=\(done)/\(total) matched=\(matched) "
              + "skipped=\(skipped) failed=\(failed) canceled=\(canceled)\n", stderr)
    }

    private func emitBatch(_ ev: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: ev),
              let js = String(data: d, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            let call = "try{if(window.mine&&window.mine.__emit_onMatchBatchEvent)"
                + "{window.mine.__emit_onMatchBatchEvent(\(js));}}catch(e){}"
            Bridge.shared.webView?.evaluateJavaScript(call) { _, _ in }
        }
    }
}

// MARK: - 自动补歌词会话缓存

enum AutoCache {
    static let lock = NSLock()
    static var map: [String: [String: Any]] = [:]
    static var inFlight: Set<String> = []
}

// MARK: - 在线元数据源（LRCLIB / MusicBrainz / Cover Art Archive）
//
// 只依赖 Foundation，方便单独跑测试。

enum MatchSources {
    static let ua = "AnniePlayer/1.0.4 ( macOS; +https://github.com/annieplayer )"

    private static func getJSON(_ urlStr: String, timeout: TimeInterval = 12,
                                mb: Bool = false) async -> (Any?, String?) {
        guard let url = URL(string: urlStr) else { return (nil, "URL 格式错误") }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 503 { return (nil, mb ? "MusicBrainz 限流（503），请 1 秒后重试" : "接口限流（503）") }
            if code == 404 { return (nil, "没有找到结果（404）") }
            guard code == 200 else { return (nil, "接口返回 HTTP \(code)") }
            let obj = try? JSONSerialization.jsonObject(with: d)
            if obj == nil { return (nil, "返回的不是 JSON（可能被拦截）") }
            return (obj, nil)
        } catch {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain {
                switch ns.code {
                case NSURLErrorTimedOut: return (nil, "请求超时")
                case NSURLErrorNotConnectedToInternet: return (nil, "网络未连接")
                case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost:
                    return (nil, "连不上服务器")
                default: break
                }
            }
            return (nil, error.localizedDescription)
        }
    }

    // MARK: LRCLIB

    /// 歌词候选：{id,name,artist,album,duration,song,lrc(同步歌词)}
    static func lrclibCandidates(title: String, artist: String, dur: Double,
                                 limit: Int = 6) async -> (list: [[String: Any]], error: String?) {
        guard !title.isEmpty else { return ([], "没有标题") }
        var comp = URLComponents(string: "https://lrclib.net/api/search")
        var items: [URLQueryItem] = [.init(name: "track_name", value: title)]
        if !artist.isEmpty { items.append(.init(name: "artist_name", value: artist)) }
        if dur >= 20 { items.append(.init(name: "duration", value: String(Int(dur.rounded())))) }
        comp?.queryItems = items
        guard let u = comp?.url else { return ([], "搜索参数错误") }
        var (obj, err) = await getJSON(u.absoluteString)
        if (obj as? [[String: Any]])?.isEmpty ?? true {
            // 单参数搜不到时退化为 q=
            var c2 = URLComponents(string: "https://lrclib.net/api/search")
            c2?.queryItems = [.init(name: "q", value: "\(title) \(artist)".trimmingCharacters(in: .whitespaces))]
            if let u2 = c2?.url {
                let r2 = await getJSON(u2.absoluteString)
                if (r2.0 as? [[String: Any]])?.isEmpty == false { obj = r2.0; err = nil }
            }
        }
        guard let arr = obj as? [[String: Any]] else {
            return ([], err ?? "LRCLIB 没有返回结果")
        }
        var out: [[String: Any]] = []
        for e in arr {
            let synced = (e["syncedLyrics"] as? String) ?? ""
            guard !synced.isEmpty else { continue }        // 纯文本歌词对播放页没用
            let name = (e["trackName"] as? String) ?? (e["name"] as? String) ?? ""
            let a = (e["artistName"] as? String) ?? ""
            let alb = (e["albumName"] as? String) ?? ""
            let d = (e["duration"] as? Double) ?? 0
            let id = (e["id"] as? Int).map(String.init) ?? ""
            var item: [String: Any] = [
                "name": name, "artist": a, "album": alb, "duration": d,
                "lrc": ZhSimplify.hasTraditional(synced) ? ZhSimplify.simplify(synced) : synced,
                "instrumental": (e["instrumental"] as? Bool) ?? false,
                "song": ["track_name": name, "artist_name": a,
                         "album_name": alb, "duration": d, "id": id,
                         "provider": "lrclib", "source": "lrclib"],
            ]
            item["id"] = id
            out.append(item)
            if out.count >= limit { break }
        }
        if out.isEmpty {
            // 有结果但都没有时间轴 → 不算失败（播放页用不了纯文本歌词）
            return ([], arr.isEmpty ? (err ?? "LRCLIB 没有返回结果") : nil)
        }
        return (out, nil)
    }

    /// 直接取一份同步歌词（自动补歌词用）：先 /api/get 精确，再 /api/search 最接近时长
    static func lrclibLyric(title: String, artist: String, dur: Double) async -> String? {
        guard !title.isEmpty, !artist.isEmpty else { return nil }
        var comp = URLComponents(string: "https://lrclib.net/api/get")
        var items: [URLQueryItem] = [.init(name: "track_name", value: title),
                                     .init(name: "artist_name", value: artist)]
        if dur >= 20 { items.append(.init(name: "duration", value: String(Int(dur.rounded())))) }
        comp?.queryItems = items
        if let u = comp?.url {
            let (obj, _) = await getJSON(u.absoluteString)
            if let o = obj as? [String: Any],
               let s = o["syncedLyrics"] as? String, !s.isEmpty {
                return ZhSimplify.hasTraditional(s) ? ZhSimplify.simplify(s) : s
            }
        }
        // 搜索兜底：时长最接近且差 ≤ 6 秒
        let r = await lrclibCandidates(title: title, artist: artist, dur: dur, limit: 5)
        var best: (String, Double)? = nil
        for e in r.list {
            let ed = (e["duration"] as? Double) ?? 0
            let diff = (dur >= 20 && ed > 0) ? abs(ed - dur) : 0
            if diff > 6 { continue }
            if best == nil || diff < best!.1 { best = ((e["lrc"] as? String) ?? "", diff) }
        }
        return best?.0.isEmpty == false ? best?.0 : nil
    }

    // MARK: MusicBrainz

    /// 录音检索 → 候选（含全套标签 + CAA 封面地址）
    static func musicBrainz(title: String, artist: String, dur: Double,
                            localAlbum: String = "")
        async -> (list: [[String: Any]], error: String?) {
        guard !title.isEmpty else { return ([], "没有标题") }
        var q = "recording:\"\(title)\""
        if !artist.isEmpty { q += " AND artist:\"\(artist)\"" }
        var comp = URLComponents(string: "https://musicbrainz.org/ws/2/recording")
        comp?.queryItems = [.init(name: "query", value: q),
                            .init(name: "fmt", value: "json"),
                            .init(name: "limit", value: "8")]
        guard let u = comp?.url else { return ([], "查询参数错误") }
        let (obj, err) = await getJSON(u.absoluteString, timeout: 18, mb: true)
        guard let d = obj as? [String: Any] else { return ([], err ?? "MusicBrainz 无响应") }
        if let e = d["error"] as? String {
            return ([], "MusicBrainz 暂时不可用：\(e)")
        }
        guard let recs = d["recordings"] as? [[String: Any]], !recs.isEmpty else {
            return ([], "MusicBrainz 没有匹配的录音")
        }
        var out: [[String: Any]] = []
        for r in recs {
            let recTitle = normZh((r["title"] as? String) ?? "")
            guard !recTitle.isEmpty else { continue }
            // 艺人
            var artists: [String] = []
            var artistIds: [String] = []
            if let ac = r["artist-credit"] as? [[String: Any]] {
                for a in ac {
                    if let n = a["name"] as? String { artists.append(n) }
                    if let ar = a["artist"] as? [String: Any], let id = ar["id"] as? String {
                        artistIds.append(id)
                    }
                }
            }
            let artistStr = normZh(artists.joined(separator: " / "))
            let durSec = Double((r["length"] as? Int) ?? 0) / 1000.0
            let recId = (r["id"] as? String) ?? ""
            let isrc = ((r["isrcs"] as? [String])?.first) ?? ""
            // 选发行版：宁可没有，不要错 —— 现场版/合辑的曲号专辑写进去就是错标签
            guard let rel = pickRelease(r, preferAlbum: localAlbum) else { continue }
            let relTitle = normZh((rel["title"] as? String) ?? "")
            let rg = rel["release-group"] as? [String: Any]
            let rgTitle = normZh((rg?["title"] as? String) ?? "")
            let rgId = (rg?["id"] as? String) ?? ""
            let relId = (rel["id"] as? String) ?? ""
            let date = (rel["date"] as? String) ?? (r["first-release-date"] as? String) ?? ""
            let media = (rel["media"] as? [[String: Any]]) ?? []
            var trackNo = ""
            var trackCount = ""
            var discNo = ""
            if let m = media.first {
                discNo = (m["position"] as? Int).map(String.init) ?? ""
                trackCount = (m["track-count"] as? Int).map(String.init) ?? ""
                if let t = (m["track"] as? [[String: Any]])?.first,
                   let n = t["number"] as? String, !n.isEmpty {
                    trackNo = n
                }
            }
            let album = relTitle.isEmpty ? rgTitle : relTitle
            let coverURL = caaURL(releaseGroup: rgId, release: relId)
            let mb: [String: Any] = [
                "recordingId": recId,
                "releaseId": relId,
                "releaseGroupId": rgId,
                "title": recTitle,
                "artist": artistStr,
                "artistIds": artistIds,
                "album": album,
                "albumArtist": artistStr,
                "date": date,
                "track": trackNo,
                "trackCount": trackCount,
                "disc": discNo,
                "isrc": isrc,
                "duration": durSec,
                "cover": coverURL,
                "genre": "",
            ]
            out.append([
                "name": recTitle,
                "artist": artistStr,
                "album": album,
                "cover": coverURL,
                "duration": durSec,
                "song": ["name": recTitle, "artist": artistStr, "album": album,
                         "cover": coverURL, "duration": durSec,
                         "provider": "mb", "source": "mb",
                         "recordingId": recId],
                "_mb": mb,
            ])
        }
        if out.isEmpty { return ([], "MusicBrainz 返回的录音没有可用发行信息") }
        return (out, nil)
    }

    /// 在录音的所有发行版里挑一个「写标签最合适」的：
    ///   官方 > 非现场/非合辑 > 专辑类 > 有完整日期；本地专辑标签能对上的大幅加权。
    /// 返回 nil 表示没有一个发行版带曲目信息（此时不给候选，免得写错标签）。
    static func pickRelease(_ rec: [String: Any], preferAlbum: String) -> [String: Any]? {
        let releases = (rec["releases"] as? [[String: Any]]) ?? []
        var best: [String: Any]? = nil
        var bestScore = Int.min
        for rel in releases {
            let media = (rel["media"] as? [[String: Any]]) ?? []
            let hasTrack = media.contains { (($0["track"] as? [[String: Any]]) ?? []).isEmpty == false }
            if !hasTrack { continue }
            var sc = 0
            let status = (rel["status"] as? String) ?? ""
            if status == "Official" { sc += 40 }
            else if !status.isEmpty { sc -= 10 }
            let rg = (rel["release-group"] as? [String: Any]) ?? [:]
            let ptype = (rg["primary-type"] as? String) ?? ""
            if ptype == "Album" { sc += 30 }
            else if ptype == "EP" { sc += 18 }
            else if ptype == "Single" { sc += 8 }
            let sec = (rg["secondary-types"] as? [String]) ?? []
            if sec.contains("Live") || sec.contains("Compilation")
                || sec.contains("Soundtrack") || sec.contains("Remix")
                || sec.contains("Demo") { sc -= 60 }
            let date = (rel["date"] as? String) ?? ""
            if date.count >= 10 { sc += 8 } else if date.count >= 4 { sc += 4 }
            // 同一录音常出现在再版/精选里：越早越接近原始发行（日期/曲号别按 2026 再版写）
            if let y = Int(date.prefix(4)), y > 1950 {
                sc += max(0, min(25, 2026 - y))
            }
            let relTitle = (rel["title"] as? String) ?? ""
            if !preferAlbum.isEmpty {
                let a = OnlineMatchService.norm(preferAlbum)
                let b = OnlineMatchService.norm(relTitle)
                let rgTitle = OnlineMatchService.norm((rg["title"] as? String) ?? "")
                if !a.isEmpty && (a == b || a == rgTitle) { sc += 120 }
                else if !a.isEmpty && (b.contains(a) || rgTitle.contains(a)) { sc += 40 }
            }
            if sc > bestScore { bestScore = sc; best = rel }
        }
        return best
    }

    /// CAA 封面地址（release-group 优先，前端 <img> 直接加载；下载时跟随 307）
    static func caaURL(releaseGroup: String, release: String) -> String {
        if !releaseGroup.isEmpty {
            return "https://coverartarchive.org/release-group/\(releaseGroup)/front-500"
        }
        if !release.isEmpty {
            return "https://coverartarchive.org/release/\(release)/front-500"
        }
        return ""
    }

    /// 探测 CAA 封面是否存在（返回 200/307 的地址，否则 nil）
    static func caaCover(releaseGroup: String, release: String) async -> String? {
        let url = caaURL(releaseGroup: releaseGroup, release: release)
        guard !url.isEmpty, let u = URL(string: url) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = 12
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        // 不自动跟随：307 目标就是真实图片地址
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        let sess = URLSession(configuration: cfg)
        guard let (_, resp) = try? await sess.data(for: req) else { return nil }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 200 || code == 307 { return url }
        return nil
    }

    /// 繁→简（MB 数据多为繁体）
    static func normZh(_ s: String) -> String {
        ZhSimplify.hasTraditional(s) ? ZhSimplify.simplify(s) : s
    }
}
