// 音源后端配置 —— 多后端优先级 + 自动回退
//
// ⚠️ 2026-10-22 现状：
//   · 原第三方聚合后端 yy.zddyr.top / zrcdy.dpdns.org 已失效（403 / 410）
//   · 各平台官方接口拿不到 FLAC（免费额度只有 mp3，平台付费墙）
//   · Apple Music ALAC 是当前唯一的无损路径
//
// 设计目标：拿到新后端地址后，**只改这里就能全平台恢复无损**，不用动业务代码。
//
// 用法：
//   1. 用户在「设置 → 音源后端」里填地址（存 UserDefaults + 文件），或
//   2. 直接改下面的 lxBackends 默认值。
//
// 后端协议（兼容原洛雪 lx api）：
//   GET {base}/lx/api/?source=<kw|kg|tx|wy|mg>&quality=<128k|320k|flac|hires>&songmid=<id>&hash=<hash>&mainHash=<hash>
//   返回 JSON：
//     { "url": "https://...", "quality": "flac", "headers": {...} }
//   或纯文本 URL
//
// 也支持 GD Studio 风格：
//   GET {base}/api.php?types=url&source=<kw|kg|...>&id=<id>&br=<999|320|128>

import Foundation

final class SourceBackendConfig {
    static let shared = SourceBackendConfig()
    private init() { load() }

    /// 内置默认后端列表（用户拿到新地址后自动生效）
    /// 格式：(名称, baseURL, 协议)
    /// 协议："lx" = 洛雪 lx/api；"gd" = gdstudio api.php
    static let lxBackends: [(String, String, String)] = [
        // ⚠️ 2026-10-22 修正：这个后端**一直可用**！
        //    之前我传了假 songmid=test 测试，被后端当恶意请求返回 403，误判为「已封」。
        //    实际上必须带**完整参数**（songmid + albumId + mainHash + hash）才会正常响应。
        // 2026-11-17：旧域名 yy.zddyr.top 在部分地区被 DNS 拦截（解析到 0.0.0.0），
        //   作者当天发 v3.2.20 把主域名换成 yy1.zddyr.top，这里同步跟上。
        ("zddyr 主", "https://yy1.zddyr.top", "lx"),
        ("zddyr 备", "https://yy.zddyr.top", "lx"),
    ]

    /// 用户自定义后端（设置里填的）
    private(set) var custom: [(String, String, String)] = []

    private var cfgURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
            .appendingPathComponent("AnnieMac")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("source-backends.json")
    }

    private func load() {
        guard let d = try? Data(contentsOf: cfgURL),
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
        custom = arr.compactMap { o in
            guard let name = o["name"] as? String,
                  let url = o["url"] as? String else { return nil }
            return (name, url, (o["kind"] as? String) ?? "lx")
        }
    }

    func save(_ list: [(String, String, String)]) {
        custom = list
        let arr: [[String: Any]] = list.map { ["name": $0.0, "url": $0.1, "kind": $0.2] }
        if let d = try? JSONSerialization.data(withJSONObject: arr) { try? d.write(to: cfgURL) }
    }

    /// 全部后端（自定义优先，然后内置）
    var all: [(String, String, String)] { custom + Self.lxBackends }

    func snapshot() -> [[String: Any]] {
        all.map { ["name": $0.0, "url": $0.1, "kind": $0.2] }
    }
}

// MARK: - 通过第三方后端取播放地址

final class SourceBackend {
    static let shared = SourceBackend()
    private init() {}

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15",
        ]
        return URLSession(configuration: cfg, delegate: ATSBypassDelegate.shared, delegateQueue: nil)
    }()

    /// 依次尝试所有后端，返回第一个成功的地址
    /// - Parameters:
    ///   - provider: kw / kg / tx / wy / mg
    ///   - quality: 128k / 320k / flac / hires / atmos / master
    ///   - songmid: 平台 ID
    ///   - hash: 酷狗等平台的 hash
    /// - Returns: ["url":..., "quality":..., "headers":...] 或 nil
    func songURL(provider: String, quality: String,
                 songmid: String, hash: String = "",
                 albumId: String = "", typesHash: String = "") async -> [String: Any]? {
        let backends = SourceBackendConfig.shared.all
        guard !backends.isEmpty else { return nil }
        for (name, base, kind) in backends {
            let r: [String: Any]?
            if kind == "gd" {
                r = await gdQuery(base: base, provider: provider,
                                  songmid: songmid, quality: quality)
            } else {
                r = await lxQuery(base: base, provider: provider, quality: quality,
                                  songmid: songmid, hash: hash,
                                  albumId: albumId, typesHash: typesHash)
            }
            if let r = r, let u = r["url"] as? String, !u.isEmpty {
                fputs("[Backend] \(name) 命中 \(provider)/\(quality)\n", stderr)
                return r
            }
            fputs("[Backend] \(name) 未命中 \(provider)/\(quality)\n", stderr)
        }
        return nil
    }

    // MARK: 洛雪协议

    private func lxQuery(base: String, provider: String, quality: String,
                         songmid: String, hash: String,
                         albumId: String = "", typesHash: String = "") async -> [String: Any]? {
        var b = base.hasSuffix("/") ? String(base.dropLast()) : base
        if !b.contains("/lx/api") { b += "/lx/api/" }
        var comp = URLComponents(string: b)
        var items: [URLQueryItem] = [
            .init(name: "source", value: provider),
            .init(name: "quality", value: quality),
            .init(name: "songmid", value: songmid),
        ]
        // ⚠️ 酷狗后端要求完整参数，缺任何一个都可能被判为非授权请求
        if !albumId.isEmpty { items.append(.init(name: "albumId", value: albumId)) }
        if !hash.isEmpty {
            items.append(.init(name: "mainHash", value: hash))
            // 该音质档位的 hash（酷狗各档 hash 不同，优先用它）
            items.append(.init(name: "hash", value: typesHash.isEmpty ? hash : typesHash))
        }
        comp?.queryItems = items
        guard let url = comp?.url else { return nil }
        return await parseResponse(url: url, wantQuality: quality)
    }

    // MARK: GD Studio 协议

    private func gdQuery(base: String, provider: String,
                         songmid: String, quality: String) async -> [String: Any]? {
        var b = base.hasSuffix("/") ? String(base.dropLast()) : base
        if !b.contains("/api.php") { b += "/api.php" }
        // 音质映射：999=flac, 320, 128
        let br: String
        let q = quality.lowercased()
        if q.contains("flac") || q.contains("hires") || q.contains("master") { br = "999" }
        else if q.contains("320") { br = "320" }
        else { br = "128" }
        let srcMap = ["kw": "kuwo", "kg": "kugou", "tx": "tencent",
                      "wy": "netease", "mg": "migu"]
        var comp = URLComponents(string: b)
        comp?.queryItems = [
            .init(name: "types", value: "url"),
            .init(name: "source", value: srcMap[provider] ?? provider),
            .init(name: "id", value: songmid),
            .init(name: "br", value: br),
        ]
        guard let url = comp?.url else { return nil }
        return await parseResponse(url: url, wantQuality: quality)
    }

    // MARK: 响应解析

    private func parseResponse(url: URL, wantQuality: String) async -> [String: Any]? {
        guard let (data, resp) = try? await session.data(from: url) else { return nil }
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let text = (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // 1. 纯文本 URL
        if text.hasPrefix("http") {
            return ["url": normalize(text), "playable": true,
                    "quality": wantQuality, "format": guessFormat(text)]
        }
        // 2. JSON
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var urlStr = ""
        if let u = obj["url"] as? String { urlStr = u }
        else if let arr = obj["url"] as? [String], let u = arr.first { urlStr = u }
        else if let d = obj["data"] as? [String: Any], let u = d["url"] as? String { urlStr = u }
        guard !urlStr.isEmpty else { return nil }

        // ⚠️ 后端会明确返回真实格式/音质，以及是否降级（quality_fallback）
        var out: [String: Any] = ["url": normalize(urlStr), "playable": true]
        // 优先用后端给的 format（比猜 URL 扩展名可靠）
        if let f = obj["format"] as? String, !f.isEmpty {
            out["format"] = f.lowercased()
        } else if let t = obj["type"] as? String, !t.isEmpty {
            out["format"] = t.lowercased()
        } else {
            out["format"] = guessFormat(urlStr)
        }
        // quality 用后端实际返回的档位
        if let q = obj["quality"] as? String, !q.isEmpty { out["quality"] = q }
        else { out["quality"] = wantQuality }
        // 是否降级（后端明确字段）
        if let fb = obj["quality_fallback"] as? Int { out["quality_fallback"] = fb }
        if let qr = obj["quality_requested"] as? String { out["quality_requested"] = qr }
        if let h = obj["headers"] as? [String: Any] { out["headers"] = h }
        // 是否有无损（供前端判定）
        let fmt = (out["format"] as? String) ?? ""
        out["lossless"] = fmt.contains("flac") || fmt.contains("alac")
        return out
    }

    private func normalize(_ u: String) -> String {
        // 统一升级 https（ATS + 稳定性）
        u.hasPrefix("http://") ? "https://" + u.dropFirst(7) : u
    }

    private func guessFormat(_ u: String) -> String {
        let l = u.lowercased()
        if l.contains(".flac") { return "flac" }
        if l.contains(".m4a") || l.contains(".mp4") { return "m4a" }
        if l.contains(".aac") { return "aac" }
        return "mp3"
    }
}

// MARK: - 自定义音源脚本管理（洛雪 lx 格式，2026-11-16）
//
// ⚠️ 为什么需要：
//   设置页 / 在线音乐页有「导入音源脚本」（本地 .js / 在线 URL）、启用 / 停用 / 删除，
//   但后端只把 JSON 塞进 UserDefaults（ExtrasServices.sourcesImport），
//   既不读文件、也不校验、也不给页面脚本内容 → 导入等于没导入。
//
// 职责（本类）：
//   1. 本地 .js 文件选择 / 在线 URL 拉取 → 读取内容 → 校验 → 落盘到
//      ~/Library/Application Support/AnnieMac/custom-sources/<id>.js
//   2. 索引 index.json（名称/版本/作者/描述/启用/顺序/来源/大小/时间）
//   3. 启用 / 停用 / 删除
//   4. 给页面提供「按顺序回退」所需的启用脚本清单（页面用 mine.readFile 读内容）
//
// 安全边界（脚本是外部不可信代码）：
//   · 绝不在这里执行脚本 —— 只做语法检查（JavaScriptCore 的 JSCheckScriptSyntax，
//     不运行任何代码）和结构检查（洛雪 lx 标记）。
//   · 真正执行发生在网页里的独立沙箱（web/index.html：每个脚本一份 lx 实例 +
//     globalThis 代理，屏蔽 window.mine / webkit 等原生入口），见那里的注释。
//   · 不落盘可执行路径外的任何东西；删除只删本目录里的文件。

import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif
#if os(macOS)
import AppKit
#endif

final class SourceStore {
    static let shared = SourceStore()
    private init() { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }

    /// 单个自定义音源
    struct Item {
        var id: String
        var name: String
        var version: String
        var author: String
        var desc: String
        var homepage: String
        var enabled: Bool
        var file: String          // 相对 dir 的文件名
        var size: Int
        var importedAt: Double
        var origin: String        // "local" / "url:<host>"

        var dict: [String: Any] {
            ["id": id, "name": name, "version": version, "author": author,
             "description": desc, "homepage": homepage, "enabled": enabled,
             "size": size, "importedAt": importedAt, "origin": origin]
        }
        func toJSON() -> [String: Any] {
            var d = dict
            d["file"] = file
            return d
        }
    }

    /// 上限：2 MB（洛雪脚本一般 20–400 KB；超过就是拉错了东西）
    static let maxBytes = 2 * 1024 * 1024

    private var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
            .appendingPathComponent("AnnieMac/custom-sources")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
    private var indexURL: URL { dir.appendingPathComponent("index.json") }
    private let lock = NSLock()

    // MARK: 索引读写

    private func readIndex() -> [Item] {
        guard let d = try? Data(contentsOf: indexURL),
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return [] }
        return arr.compactMap { o in
            guard let id = o["id"] as? String, !id.isEmpty else { return nil }
            return Item(id: id,
                        name: (o["name"] as? String) ?? id,
                        version: (o["version"] as? String) ?? "",
                        author: (o["author"] as? String) ?? "",
                        desc: (o["description"] as? String) ?? "",
                        homepage: (o["homepage"] as? String) ?? "",
                        enabled: (o["enabled"] as? Bool) ?? true,
                        file: (o["file"] as? String) ?? "\(id).js",
                        size: (o["size"] as? Int) ?? 0,
                        importedAt: (o["importedAt"] as? Double) ?? 0,
                        origin: (o["origin"] as? String) ?? "local")
        }
    }

    private func writeIndex(_ list: [Item]) {
        let arr = list.map { $0.toJSON() }
        if let d = try? JSONSerialization.data(withJSONObject: arr, options: [.prettyPrinted]) {
            try? d.write(to: indexURL)
        }
    }

    private func path(of item: Item) -> URL { dir.appendingPathComponent(item.file) }

    // MARK: 对外：列表（前端 streamSourcesList 期望**数组**）

    func list() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return readIndex().map { it in
            var d = it.dict
            let p = path(of: it).path
            let exists = FileManager.default.fileExists(atPath: p)
            d["path"] = p
            // loaded = 启用 + 文件还在 + 校验通过（校验在导入时做过，这里只查文件）
            d["loaded"] = it.enabled && exists
            if it.enabled && !exists { d["error"] = "脚本文件丢失，请重新导入" }
            return d
        }
    }

    /// 启用脚本清单（按用户顺序；给页面做「按顺序回退」）
    func enabledScripts() -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        var out: [[String: Any]] = []
        for it in readIndex() where it.enabled {
            let p = path(of: it)
            guard FileManager.default.fileExists(atPath: p.path) else { continue }
            out.append(["id": it.id, "name": it.name, "version": it.version,
                        "path": p.path, "order": out.count])
        }
        return out
    }

    // MARK: 对外：导入

    /// 本地文件选择 → 读取 → 校验 → 落盘。
    /// 返回：{canceled:true} / {error:"中文原因"} / {ok:true, source:{...}, replaced:Bool}
    func importLocal() async -> [String: Any] {
        let picked = await Platform.pickFiles(prompt: "选择洛雪音源脚本（.js）",
                                              allowAny: false, multiple: false,
                                              allowedExtensions: ["js"])
        guard let p = picked.first, !p.isEmpty else { return ["canceled": true] }
        return importPath(p)
    }

    /// 已经把文件选出来之后的公共路径（选择器与调试口共用）
    func importPath(_ p: String) -> [String: Any] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: p) else {
            return ["ok": false, "error": "文件不存在：\(p)"]
        }
        let attrs = try? fm.attributesOfItem(atPath: p)
        let size = (attrs?[.size] as? Int) ?? 0
        if size > Self.maxBytes {
            return ["ok": false,
                    "error": String(format: "脚本太大（%.1f MB，上限 2 MB）", Double(size) / 1048576.0)]
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: p)) else {
            return ["ok": false, "error": "读取文件失败（权限或文件损坏）"]
        }
        return ingest(data: data,
                      fallbackName: ((p as NSString).lastPathComponent as NSString).deletingPathExtension,
                      origin: "local")
    }

    /// 在线 URL 拉取。
    /// 返回同 importLocal
    func importURL(_ args: [Any]) async -> [String: Any] {
        let d = (args.first as? [String: Any]) ?? [:]
        let raw = ((d["url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return ["ok": false, "error": "没有填写音源脚本链接"] }
        guard let u = URL(string: raw), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return ["ok": false, "error": "链接格式不正确（只支持 http / https）"]
        }
        var req = URLRequest(url: u)
        req.timeoutInterval = 25
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                     + "(KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            let ns = error as NSError
            var why = "网络请求失败（\(error.localizedDescription)）"
            if ns.domain == NSURLErrorDomain {
                switch ns.code {
                case NSURLErrorNotConnectedToInternet: why = "网络未连接，无法下载音源脚本"
                case NSURLErrorTimedOut: why = "下载超时（服务器 25 秒无响应）"
                case NSURLErrorCannotFindHost: why = "域名解析失败：\(u.host ?? raw)"
                case NSURLErrorCannotConnectToHost: why = "连不上服务器：\(u.host ?? raw)"
                case NSURLErrorNetworkConnectionLost: why = "网络连接中断，请重试"
                default: break
                }
            }
            return ["ok": false, "error": why]
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            return ["ok": false,
                    "error": code == 404
                        ? "链接失效（服务器返回 404，音源脚本不存在）"
                        : "下载失败：服务器返回 HTTP \(code)"]
        }
        if data.count > Self.maxBytes {
            return ["ok": false,
                    "error": String(format: "脚本太大（%.1f MB，上限 2 MB）", Double(data.count) / 1048576.0)]
        }
        let nameHint = (u.lastPathComponent as NSString).deletingPathExtension
        return ingest(data: data, fallbackName: nameHint.isEmpty ? "在线音源" : nameHint,
                      origin: "url:\(u.host ?? "")")
    }

    /// 校验 + 落盘（本地导入 / 在线导入共用）
    private func ingest(data: Data, fallbackName: String, origin: String) -> [String: Any] {
        guard !data.isEmpty else { return ["ok": false, "error": "脚本内容为空（0 字节）"] }
        // 编码：UTF-8 → 系统探测（GB18030 的脚本极少，但别静默失败）
        var code = String(data: data, encoding: .utf8) ?? ""
        if code.isEmpty {
            // 少数老脚本是 GB18030（洛雪桌面端用 UTF-8 为主，这里只兜底不静默失败）
            let gb = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            code = String(data: data, encoding: String.Encoding(rawValue: gb)) ?? ""
        }
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ["ok": false, "error": "脚本编码无法识别（需要 UTF-8 文本 .js）"]
        }
        if let err = Self.validate(code: code) { return ["ok": false, "error": err] }
        let meta = Self.scriptInfo(code, fallbackName: fallbackName)
        let name = meta["name"] ?? fallbackName

        lock.lock(); defer { lock.unlock() }
        var list = readIndex()
        // 同名 → 覆盖更新（保留原启用状态与顺序）
        var replaced = false
        var idx = -1
        if let i = list.firstIndex(where: { $0.name == name }) { idx = i; replaced = true }
        let id: String
        if idx >= 0 { id = list[idx].id } else {
            id = "src_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        }
        let file = "\(id).js"
        let target = dir.appendingPathComponent(file)
        do { try data.write(to: target) } catch {
            return ["ok": false, "error": "保存脚本失败：\(error.localizedDescription)"]
        }
        let item = Item(id: id, name: name,
                        version: meta["version"] ?? "",
                        author: meta["author"] ?? "",
                        desc: meta["description"] ?? "",
                        homepage: meta["homepage"] ?? "",
                        enabled: idx >= 0 ? list[idx].enabled : true,
                        file: file, size: data.count,
                        importedAt: Date().timeIntervalSince1970,
                        origin: origin)
        if idx >= 0 { list[idx] = item } else { list.append(item) }
        writeIndex(list)
        fputs("[SourceStore] 导入音源 \(name) v\(item.version) \(data.count) 字节 → \(target.path)\n", stderr)
        return ["ok": true, "replaced": replaced, "source": item.toJSON()]
    }

    // MARK: 对外：启停 / 删除

    func setEnabled(_ args: [Any]) -> [String: Any] {
        let d = (args.first as? [String: Any]) ?? [:]
        let id = (d["id"] as? String) ?? ""
        guard !id.isEmpty else { return ["ok": false, "error": "缺少音源 id"] }
        let on = (d["enabled"] as? Bool) ?? true
        lock.lock(); defer { lock.unlock() }
        var list = readIndex()
        guard let i = list.firstIndex(where: { $0.id == id }) else {
            return ["ok": false, "error": "没有这个音源（可能已删除）"]
        }
        list[i].enabled = on
        writeIndex(list)
        return ["ok": true, "enabled": on]
    }

    func remove(_ args: [Any]) -> [String: Any] {
        // 前端传 {id}；也兼容 ["id1","id2"] 的旧调用
        var ids: [String] = []
        if let d = args.first as? [String: Any], let id = d["id"] as? String, !id.isEmpty {
            ids = [id]
        } else if let arr = args.first as? [String] {
            ids = arr
        }
        guard !ids.isEmpty else { return ["ok": false, "error": "缺少音源 id"] }
        lock.lock(); defer { lock.unlock() }
        var list = readIndex()
        var removed = 0
        for id in ids {
            guard let i = list.firstIndex(where: { $0.id == id }) else { continue }
            let p = path(of: list[i])
            try? FileManager.default.removeItem(at: p)
            list.remove(at: i)
            removed += 1
        }
        writeIndex(list)
        return ["ok": true, "removed": removed, "count": list.count]
    }

    // MARK: 校验（不执行脚本）

    /// 结构 + 语法校验。返回 nil 表示通过，否则中文原因。
    static func validate(code: String) -> String? {
        let head = String(code.prefix(4096))
        let lower = head.lowercased()
        if lower.contains("<!doctype") || lower.contains("<html")
            || lower.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<") {
            return "该内容是一段网页（HTML），不是洛雪音源脚本（链接可能失效或需要登录）"
        }
        if !code.contains("EVENT_NAMES") || !code.contains("on(") {
            return "不是洛雪音源脚本：缺少 lx 事件注册（EVENT_NAMES / on(...)）"
        }
        if !code.contains("globalThis.lx") && !code.contains("this.lx") && !code.contains("lx.") {
            return "不是洛雪音源脚本：没有使用 globalThis.lx"
        }
        // 语法检查：JavaScriptCore 只解析不执行
        #if canImport(JavaScriptCore)
        if let err = syntaxError(code) {
            return "脚本语法错误，无法导入：\(err)"
        }
        #endif
        return nil
    }

    #if canImport(JavaScriptCore)
    private static func syntaxError(_ code: String) -> String? {
        guard let ctx = JSContext() else { return "无法初始化 JS 解析器" }
        var exRef: JSValueRef?
        let ok = JSCheckScriptSyntax(ctx.jsGlobalContextRef,
                                     JSStringCreateWithCFString(code as NSString),
                                     nil, 1, &exRef)
        if ok { return nil }
        if let e = exRef, let v = JSValue(jsValueRef: e, in: ctx) {
            var s = v.toString() ?? "语法错误"
            if let line = v.forProperty("line")?.toInt32(), line > 0 { s += "（第 \(line) 行）" }
            return s
        }
        return "语法错误"
    }
    #endif

    /// 从脚本头注释里抽 @name/@version/@author/@description/@homepage
    static func scriptInfo(_ code: String, fallbackName: String) -> [String: String] {
        var out: [String: String] = ["name": fallbackName]
        let head = String(code.prefix(3000))
        func pick(_ key: String) -> String? {
            // 形如 " * @name 星海音乐源" / "// @name xxx"
            guard let r = head.range(of: "@\(key)") else { return nil }
            let rest = head[r.upperBound...]
            guard let nl = rest.firstIndex(where: { $0 == "\n" }) else { return nil }
            var v = String(rest[..<nl]).trimmingCharacters(in: .whitespaces)
            v = v.replacingOccurrences(of: "*/", with: "").trimmingCharacters(in: .whitespaces)
            return v.isEmpty ? nil : v
        }
        for k in ["name", "version", "author", "description", "homepage"] {
            if let v = pick(k) { out[k] = v }
        }
        if let n = out["name"], n.isEmpty { out["name"] = fallbackName }
        return out
    }
}
