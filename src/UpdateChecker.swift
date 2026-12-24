// 检查更新（macOS/iOS）—— 读 GitHub Release / 版本文件，比较版本，展示说明并打开下载页
//
// 2026-11-16 新增。之前 `checkUpdate` 在 Bridge 里恒返回 {hasUpdate:false}，
// 「检查更新」按钮永远显示已是最新；`getReleaseNotes` 也是写死的一段旧文案。
//
// 原则：**不做静默安装**。只做三件事：
//   ① 查 GitHub 最新 Release（失败再退到仓库里的「更新日志.md」）；
//   ② 用语义化版本比较，明确告诉有没有新版本（含更新说明/下载页）；
//   ③ 用户点「检查更新」发现新版本时，打开浏览器到 Release 页（用户可自己下载）。
//
// 失败不静默：返回 {ok:false, error:"中文原因"}，前端会直接显示。

import Foundation

final class UpdateChecker {
    static let shared = UpdateChecker()

    /// GitHub 仓库（和「关于」页里的仓库按钮一致）
    static let repo = "Zhou1019-1/AnniePlayer-LXversion"
    private let apiLatest = "https://api.github.com/repos/Zhou1019-1/AnniePlayer-LXversion/releases/latest"
    private let apiReleases = "https://api.github.com/repos/Zhou1019-1/AnniePlayer-LXversion/releases?per_page=5"
    private let rawNotes = "https://raw.githubusercontent.com/Zhou1019-1/AnniePlayer-LXversion/main/%E6%9B%B4%E6%96%B0%E6%97%A5%E5%BF%97.md"
    private let cacheKey = "annie.update.last"
    private let encoder = JSONEncoder()

    private var checking = false

    private init() {}

    // MARK: - 当前版本

    static func appVersion() -> String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            return v
        }
        return "1.0.4"
    }

    /// 版本比较：返回 true 表示 remote 比 local 新
    /// 支持 "1.0.5beta2" 这种：数字段逐个比；beta < 正式；beta 数字比大小。
    static func isNewer(_ remote: String, than local: String) -> Bool {
        let (rn, rpre) = parse(remote)
        let (ln, lpre) = parse(local)
        for i in 0..<max(rn.count, ln.count) {
            let a = i < rn.count ? rn[i] : 0
            let b = i < ln.count ? ln[i] : 0
            if a != b { return a > b }
        }
        // 数字段相同：正式版 > 预发布版
        if lpre.isEmpty && !rpre.isEmpty { return false }
        if !lpre.isEmpty && rpre.isEmpty { return true }
        if lpre != rpre {
            return rpre.compare(lpre, options: .numeric) == .orderedDescending
        }
        return false
    }

    /// "v1.0.5beta2" → ([1,0,5], "beta2")
    /// ⚠️ 关键：预发布号后面的数字（beta**2** 的 2）不能当成版本号第 4 段，
    ///   否则 "1.0.4beta2" 会被判成比 "1.0.4" 新（之前实测就是错的）。
    private static func parse(_ raw: String) -> ([Int], String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("v") { s = String(s.dropFirst()) }
        let numericPrefix = String(s.prefix(while: { $0.isNumber || $0 == "." }))
        let nums = numericPrefix.split(separator: ".")
            .compactMap { Int($0) }
        var pre = String(s.dropFirst(numericPrefix.count))
        pre = pre.trimmingCharacters(in: CharacterSet(charactersIn: ".-_ +"))
        return (nums.isEmpty ? [0] : nums, pre)
    }

    // MARK: - 检查更新

    /// - Parameter openPage: 发现新版本时是否打开 Release 下载页（默认开，用户点按钮触发）
    func check(openPage: Bool = true) async -> [String: Any] {
        if checking { return ["ok": false, "error": "正在检查中，请稍候"] }
        checking = true
        defer { checking = false }

        emit(status: "checking", data: "")
        let current = Self.appVersion()

        // ① GitHub API
        if let rel = await fetchLatestRelease() {
            // ⚠️ 2026-11-16 实测发现：仓库最新 Release 是 Windows 版 V5.0.0（只有 .exe），
            //    mac Lite 版本号是 1.0.4 —— 直接比较会把 Windows 版当成本机更新，还会
            //    打开 Windows 安装包下载页（错误结果）。所以**只认带 .dmg 的 Release**。
            guard rel.hasMacAsset else {
                let latest = current
                cacheRelease(rel)
                emit(status: "latest", data: latest)
                fputs("[UPDATE] 仓库最新 Release V\(rel.version) 没有 macOS 安装包（Windows 版），"
                      + "不作为本机更新\n", stderr)
                return [
                    "ok": true,
                    "hasUpdate": false,
                    "latest": latest,
                    "current": current,
                    "notes": "",
                    "url": rel.url,
                    "source": "github-release",
                    "reason": "仓库最新发布是 V\(rel.version)（Windows 安装包），没有 macOS 版本；"
                        + "本机 V\(current) 暂无可用的 mac 更新",
                ]
            }
            let latest = rel.version
            let notes = rel.notes
            let url = rel.url
            cacheRelease(rel)
            let hasUpdate = Self.isNewer(latest, than: current)
            emit(status: hasUpdate ? "available" : "latest", data: latest)
            var out: [String: Any] = [
                "ok": true,
                "hasUpdate": hasUpdate,
                "latest": latest,
                "current": current,
                "notes": notes,
                "url": url,
                "source": "github-release",
            ]
            if hasUpdate {
                out["reason"] = "发现新版本 V\(latest)（当前 V\(current)），下载页已打开，请在浏览器里下载安装"
                if openPage, let u = URL(string: url) {
                    Platform.openExternal(u)
                }
            } else {
                out["reason"] = "已是最新版本（V\(current)）"
            }
            return out
        }

        // ② 仓库里的「更新日志.md」是 Windows 版更新日志，不能拿来当 mac 更新源
        //    （之前会因此把 Windows 版本号报成 mac 更新）。连不上 Release 就明确报错。
        let err = "检查更新失败：连不上 GitHub（网络被墙或离线），请稍后重试"
        emit(status: "error", data: err)
        return ["ok": false, "error": err, "current": current]
    }

    /// 更新说明（getReleaseNotes(ver) 用）：优先 GitHub Release，其次更新日志.md 里该版本的段落
    func notes(for version: String) async -> String {
        // ① GitHub Release：只认带 macOS 安装包的发布，避免把 Windows 版更新说明
        //    当成 mac 版的更新内容。
        if let rel = await fetchLatestRelease(), rel.hasMacAsset, !rel.notes.isEmpty {
            if version.isEmpty || Self.sameVersion(rel.version, version) {
                return rel.notes
            }
        }
        // ② 随包附带的 CHANGELOG.md（构建脚本把「更新日志-Lite.md」拷成它）
        if let url = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
           let md = try? String(contentsOf: url, encoding: .utf8), !md.isEmpty {
            if version.isEmpty { return md }
            if let body = Self.section(in: md, version: version) { return body }
            return String(md.prefix(20000))
        }
        return ""
    }

    private static func sameVersion(_ a: String, _ b: String) -> Bool {
        let (an, ap) = parse(a)
        let (bn, bp) = parse(b)
        return an == bn && ap == bp
    }

    // MARK: - 网络

    private struct Release {
        let version: String
        let notes: String
        let url: String
        let publishedAt: String
        /// 是否带 macOS 安装包（.dmg）。只有带 mac 包的 Release 才算本机更新。
        let hasMacAsset: Bool
    }

    private func fetchLatestRelease() async -> Release? {
        guard let data = await get(apiLatest) else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let tag = (obj["tag_name"] as? String) ?? (obj["name"] as? String) ?? ""
        var version = tag
        if version.lowercased().hasPrefix("v") { version = String(version.dropFirst()) }
        guard !version.isEmpty else { return nil }
        let body = (obj["body"] as? String) ?? ""
        var url = (obj["html_url"] as? String) ?? ""
        var hasMacAsset = false
        // 优先找 .dmg 资产直链（用户点开就是下载）；找不到就给 Release 页。
        // 同时记录「这个 Release 到底有没有 mac 安装包」——没有就不是本机更新。
        if let assets = obj["assets"] as? [[String: Any]] {
            for a in assets {
                let name = ((a["name"] as? String) ?? "").lowercased()
                if name.hasSuffix(".dmg") {
                    hasMacAsset = true
                    if let u = a["browser_download_url"] as? String, url.isEmpty {
                        url = u
                    }
                }
            }
        }
        if url.isEmpty { url = "https://github.com/\(Self.repo)/releases/latest" }
        return Release(version: version, notes: body, url: url,
                       publishedAt: (obj["published_at"] as? String) ?? "",
                       hasMacAsset: hasMacAsset)
    }

    /// 拉不到 Release 就拉更新日志（可能被缓存过）
    private func fetchRawNotes() async -> String? {
        if let d = await get(rawNotes), let s = String(data: d, encoding: .utf8), !s.isEmpty {
            cacheNotes(s)
            return s
        }
        if let cached = UserDefaults.standard.string(forKey: "annie.update.notes"), !cached.isEmpty {
            return cached
        }
        return nil
    }

    private func get(_ urlString: String) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.setValue("AnniePlayer-Lite/\(Self.appVersion()) (macOS)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return nil }
            if http.statusCode == 404 { return nil }
            guard (200..<300).contains(http.statusCode) else { return nil }
            return data
        } catch {
            fputs("[UPDATE] 请求失败 \(urlString): \(error.localizedDescription)\n", stderr)
            return nil
        }
    }

    // MARK: - 缓存 & 解析

    private func cacheRelease(_ r: Release) {
        let d: [String: Any] = ["version": r.version, "notes": r.notes,
                                "url": r.url, "at": r.publishedAt]
        if let data = try? JSONSerialization.data(withJSONObject: d) {
            UserDefaults.standard.set(data, forKey: cacheKey)
        }
        cacheNotes(r.notes)
    }

    private func cacheNotes(_ s: String) {
        guard !s.isEmpty else { return }
        UserDefaults.standard.set(String(s.prefix(200_000)), forKey: "annie.update.notes")
    }

    /// 从更新日志取 `## V1.0.5（...）` 段落（到下一个 `## V` 为止）
    static func section(in md: String, version: String) -> String? {
        let lines = md.components(separatedBy: "\n")
        var collecting = false
        var out: [String] = []
        for line in lines {
            if line.hasPrefix("## ") {
                if collecting { break }
                let head = line.dropFirst(3)
                if head.contains(version) { collecting = true }
                continue
            }
            if collecting { out.append(line) }
        }
        let body = out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    static func firstVersion(in md: String) -> String? {
        for line in md.components(separatedBy: "\n") where line.hasPrefix("## ") {
            let head = line.dropFirst(3)
            if let r = head.range(of: #"[0-9]+\.[0-9]+(\.[0-9]+)?"#, options: .regularExpression) {
                return String(head[r])
            }
            if let r = head.range(of: #"V[0-9][^\s（(]*"#, options: .regularExpression) {
                return String(head[r].dropFirst())
            }
        }
        return nil
    }

    // MARK: - 事件

    private func emit(status: String, data: String) {
        let payload: [String: Any] = ["status": status, "data": data]
        guard let d = try? JSONSerialization.data(withJSONObject: payload),
              let js = String(data: d, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            Bridge.shared.webView?.evaluateJavaScript(
                "try{window.mine&&window.mine.__emit_onUpdateStatus&&window.mine.__emit_onUpdateStatus(\(js));}catch(e){}"
            ) { _, _ in }
        }
    }
}
