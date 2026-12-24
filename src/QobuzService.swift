// Qobuz 音源服务
//
// UI（am-qobuz.js）需要的接口：
//   qobuzStatus()          → {loggedIn, hasSavedCreds, userName, subscription}
//   qobuzLogin(params)     → 同上（params: {email, password, appId?, appSecret?}）
//   qobuzLogout()          → {ok}
//   qobuzSearch({query, type, limit, offset}) → {albums:[], tracks:[], artists:[]}
//   qobuzAlbumGet({albumId})      → 专辑详情（含 tracks）
//   qobuzPlaylistGet({playlistId})→ 歌单详情
//   qobuzUserPlaylists()          → 用户歌单
//   qobuzFavorites(type)          → 收藏列表
//   qobuzFav({type, id, add})     → 加/取消收藏
//   qobuzFileUrl({trackId, formatId}) → {url}
//   qobuzParseUrl({url})          → 解析 qobuz 链接
//   qobuzDownload({items, quality}) → 下载
//   qobuzDlCancel / qobuzPickDlDir / qobuzLyricMatch / onQobuzDlEvent
//
// ⚠️ 网络：Qobuz 域名在部分地区被墙，走代理。
//    Lite 版不写死代理端口：按「系统代理 → 本机 127.0.0.1:65532 → 直连」自动选择。
//    （2026-11-07：原来写死 65532，换到别人电脑上没有该代理时 Qobuz 会全部失败）

import Foundation
import CommonCrypto
import Network

final class QobuzService {
    static let shared = QobuzService()

    // ⚠️ 2026-10-22：app_id 选择
    //   · 798273057（用户提供的）→ 匿名访问被拦（401），且其 token 已被封
    //   · 312369995 → 匿名可访问，但只能搜到艺术家（账号无订阅权限）
    //   目前所有公开 token 都被 Qobuz 封禁（USER_BLOCKED），
    //   只能搜艺术家名。等有真实订阅账号登录后会自动走 user/login 拿全权限。
    // 默认内置凭据；用户可在登录页填写自己的 app_id / app_secret（随时会变，不能写死）
    private var appId = "312369995"
    private var appSecret = "e79f8b9be485692b0e5f9dd895826368"
    /// 代理设置：auto（系统/本机 65532/直连 自动）| manual | direct
    private var proxyMode = "auto"
    private var proxyHost = ""
    private var proxyPort = 0

    private var session: URLSession!
    /// 内置公开 token（写死在代码里，会过期）
    /// ⚠️ 2026-10-22：这些 token 来自公开渠道，过期后需要换新的。
    ///    · 用户在界面里填的自定义 token 优先于内置的
    ///    · 全部 token 失效时，界面引导用户去填新的
    // 开源版：不再内置任何个人 token（曾内置的已移除）。
    // app_id / app_secret 会从 play.qobuz.com 的 JS 包自动提取；登录用用户自己的账号 / token。
    private let builtinTokens: [(String, String)] = []    /// 用户自定义 token（界面填写，存盘，优先使用）
    private var customToken = ""
    private var customTokenRegion = ""
    /// 批量填入的多地区 token（按顺序轮换；登录页可一次贴多行）
    private var extraTokens: [(region: String, token: String)] = []
    /// 记录各 token 的失效状态（避免反复重试已失效的）
    private var failedTokens: Set<String> = []
    /// 最近一次 token 校验结果
    private(set) var tokenValid: Bool? = nil
    private(set) var tokenError = ""
    private var userToken = ""
    private var userName = ""
    private var subscription = ""
    private var savedEmail = ""

    private var cfgURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
            .appendingPathComponent("AnnieMac")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return base.appendingPathComponent("qobuz.json")
    }

    private init() {
        loadCreds()
        rebuildSession()
    }

    /// 按当前代理设置重建 session（改代理后调用）
    private func rebuildSession() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        let cands = Self.proxyCandidates(mode: proxyMode, host: proxyHost, port: proxyPort)
        if let p = cands.first(where: { $0.1 != nil })?.1 { cfg.connectionProxyDictionary = p }
        session = URLSession(configuration: cfg, delegate: ATSBypassDelegate.shared,
                             delegateQueue: nil)
    }

    private static func manualProxyDict(host: String, port: Int) -> [AnyHashable: Any] {
        [kCFNetworkProxiesHTTPEnable as String: 1,
         kCFNetworkProxiesHTTPProxy as String: host,
         kCFNetworkProxiesHTTPPort as String: port,
         "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port]
    }

    /// 可选代理列表（标签, 代理字典；nil=直连），按顺序尝试
    static func proxyCandidates(mode: String, host: String, port: Int) -> [(String, [AnyHashable: Any]?)] {
        if mode == "direct" { return [("直连", nil)] }
        if mode == "manual", !host.isEmpty, port > 0 {
            return [("手动 \(host):\(port)", manualProxyDict(host: host, port: port))]
        }
        var out: [(String, [AnyHashable: Any]?)] = []
        if let s = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            let httpOn = (s[kCFNetworkProxiesHTTPEnable as String] as? Int) ?? 0
            let h = (s[kCFNetworkProxiesHTTPProxy as String] as? String) ?? ""
            let p = (s[kCFNetworkProxiesHTTPPort as String] as? Int) ?? 0
            if httpOn == 1, !h.isEmpty, p > 0 {
                out.append(("系统代理 \(h):\(p)", manualProxyDict(host: h, port: p)))
            }
        }
        if isLocalPortOpen(65532) {
            out.append(("本机 127.0.0.1:65532", manualProxyDict(host: "127.0.0.1", port: 65532)))
        }
        out.append(("直连", nil))
        return out
    }

    /// 测试每个可选代理能否连上 Qobuz（返回每项 ok/耗时/错误）
    func testProxy() async -> [[String: Any]] {
        var out: [[String: Any]] = []
        let cands = Self.proxyCandidates(mode: proxyMode, host: proxyHost, port: proxyPort)
        // 没检测到系统/Wi-Fi 代理时也单独报一行，让用户知道要先去 设置→Wi-Fi→配置代理
        if !cands.contains(where: { $0.0.hasPrefix("系统代理") }) && proxyMode != "manual" {
            out.append(["label": "系统代理（未检测到）", "ok": false, "code": 0, "ms": 0,
                        "error": "设置→Wi-Fi→配置代理 里没有 HTTP 代理"])
        }
        for (label, proxy) in cands {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 8
            if let proxy { cfg.connectionProxyDictionary = proxy }
            let s = URLSession(configuration: cfg, delegate: ATSBypassDelegate.shared, delegateQueue: nil)
            let t0 = Date()
            var ok = false, code = 0
            var err = ""
            if var comp = URLComponents(string: "https://www.qobuz.com/api.json/0.2/catalog/search") {
                comp.queryItems = [URLQueryItem(name: "query", value: "a"),
                                   URLQueryItem(name: "limit", value: "1"),
                                   URLQueryItem(name: "app_id", value: appId)]
                if let url = comp.url {
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 8
                    req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    do {
                        let (_, resp) = try await s.data(for: req)
                        code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        ok = code == 200
                    } catch { err = error.localizedDescription }
                }
            }
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            barLog("[QZ] proxyTest \(label) ok=\(ok) code=\(code) ms=\(ms) err=\(err)")
            out.append(["label": label, "ok": ok, "code": code, "ms": ms, "error": err])
            s.invalidateAndCancel()
        }
        return out
    }

    /// 诊断：逐项测代理 + 逐个验证 token（排查登录失败用）
    func diagnostics() async -> [String: Any] {
        var out: [String: Any] = [:]
        out["status"] = status()
        out["proxy"] = await testProxy()
        var toks: [[String: Any]] = []
        for (label, tk) in allTokens {
            let v = await verifyToken(tk)
            barLog("[QZ] tokenTest \(label) ok=\(v["ok"] ?? false) err=\(v["error"] ?? "")")
            toks.append(["region": label, "ok": v["ok"] ?? false,
                         "user": v["userName"] ?? "", "sub": v["subscription"] ?? "",
                         "error": v["error"] ?? ""])
        }
        out["tokens"] = toks
        return out
    }

    /// 设置代理（mode: auto | manual | direct）
    @discardableResult
    func setProxy(mode: String, host: String, port: Int) -> [String: Any] {
        proxyMode = mode
        proxyHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        proxyPort = port
        persistCreds()
        rebuildSession()
        return ["ok": true, "mode": proxyMode]
    }

    /// 代理选择：系统代理（Clash / V2Ray 等）→ 本机 127.0.0.1:65532 → 直连。
    private static func effectiveProxy() -> [AnyHashable: Any]? {
        if let s = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] {
            let httpOn = (s[kCFNetworkProxiesHTTPEnable as String] as? Int) ?? 0
            let host = (s[kCFNetworkProxiesHTTPProxy as String] as? String) ?? ""
            let port = (s[kCFNetworkProxiesHTTPPort as String] as? Int) ?? 0
            if httpOn == 1, !host.isEmpty, port > 0 {
                return [kCFNetworkProxiesHTTPEnable as String: 1,
                        kCFNetworkProxiesHTTPProxy as String: host,
                        kCFNetworkProxiesHTTPPort as String: port,
                        "HTTPSEnable": 1, "HTTPSProxy": host, "HTTPSPort": port]
            }
            // ⚠️ 2026-11-11 iOS 移植：SOCKS 三个常量只在 macOS SDK 可用（iOS 标记 unavailable），
            //    iOS 的 URLSession 走系统代理配置，不需要也没法手工指定 SOCKS。
            #if os(macOS)
            let socksOn = (s[kCFNetworkProxiesSOCKSEnable as String] as? Int) ?? 0
            let sHost = (s[kCFNetworkProxiesSOCKSProxy as String] as? String) ?? ""
            let sPort = (s[kCFNetworkProxiesSOCKSPort as String] as? Int) ?? 0
            if socksOn == 1, !sHost.isEmpty, sPort > 0 {
                return [kCFNetworkProxiesSOCKSEnable as String: 1,
                        kCFNetworkProxiesSOCKSProxy as String: sHost,
                        kCFNetworkProxiesSOCKSPort as String: sPort]
            }
            #endif
        }
        if isLocalPortOpen(65532) {
            return [kCFNetworkProxiesHTTPEnable as String: 1,
                    kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                    kCFNetworkProxiesHTTPPort as String: 65532,
                    "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 65532]
        }
        return nil
    }

    private static func isLocalPortOpen(_ port: UInt16) -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let sem = DispatchSemaphore(value: 0)
        var ready = false
        let conn = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        conn.stateUpdateHandler = { st in
            switch st {
            case .ready: ready = true; sem.signal()
            case .failed, .cancelled: sem.signal()
            default: break
            }
        }
        conn.start(queue: .global())
        _ = sem.wait(timeout: .now() + 0.3)
        conn.cancel()
        return ready
    }

    // MARK: - 凭据持久化

    // ⚠️ 安全（2026-11-07）：
    //   · 不再把 Qobuz 密码写盘（旧版本写过，启动时自动清洗）
    //   · 凭据文件 0600，目录 0700
    //   · 退出登录 = 直接删除文件，不留 token
    //   · 备份导出不包含 qobuz.json
    private func loadCreds() {
        guard let d = try? Data(contentsOf: cfgURL),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        savedEmail = (o["email"] as? String) ?? ""
        userToken = (o["token"] as? String) ?? ""
        userName = (o["userName"] as? String) ?? ""
        subscription = (o["subscription"] as? String) ?? ""
        customToken = (o["customToken"] as? String) ?? ""
        customTokenRegion = (o["customTokenRegion"] as? String) ?? ""
        if let a = o["appId"] as? String, !a.isEmpty { appId = a }
        if let sec = o["appSecret"] as? String, !sec.isEmpty { appSecret = sec }
        proxyMode = (o["proxyMode"] as? String) ?? "auto"
        proxyHost = (o["proxyHost"] as? String) ?? ""
        proxyPort = (o["proxyPort"] as? Int) ?? 0
        if let arr = o["extraTokens"] as? [[String: String]] {
            extraTokens = arr.compactMap { d in
                let tk = (d["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return tk.isEmpty ? nil : ((d["region"] ?? ""), tk)
            }
        }
        // 旧版遗留的明文密码 → 立刻清洗掉
        if o.keys.contains("password") { persistCreds() }
    }

    private func persistCreds() {
        // 没有任何凭据 → 不留文件
        if userToken.isEmpty && customToken.isEmpty && extraTokens.isEmpty && savedEmail.isEmpty
            && appId == "312369995" && appSecret == "e79f8b9be485692b0e5f9dd895826368"
            && proxyMode == "auto" && proxyHost.isEmpty && proxyPort == 0 {
            try? FileManager.default.removeItem(at: cfgURL)
            return
        }
        let o: [String: Any] = [
            "email": savedEmail,
            "token": userToken, "userName": userName, "subscription": subscription,
            "customToken": customToken, "customTokenRegion": customTokenRegion,
            "extraTokens": extraTokens.map { ["region": $0.region, "token": $0.token] },
            "appId": appId, "appSecret": appSecret,
            "proxyMode": proxyMode, "proxyHost": proxyHost, "proxyPort": proxyPort,
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted]) else { return }
        let dir = cfgURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? d.write(to: cfgURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: cfgURL.path)
    }

    // MARK: - 请求

    /// 当前生效的 token 优先级：
    ///   1. 用户登录的 token（邮箱密码登录）
    ///   2. 用户手动填写的自定义 token
    ///   3. 内置公开 token 中第一个未失效的
    private var activeToken: String {
        if !userToken.isEmpty { return userToken }
        if !customToken.isEmpty { return customToken }
        if let t = extraTokens.first(where: { !failedTokens.contains($0.token) }) { return t.token }
        return builtinTokens.first(where: { !failedTokens.contains($0.1) })?.1 ?? ""
    }

    /// 全部 token（供遍历重试）
    private var allTokens: [(String, String)] {
        var list: [(String, String)] = []
        if !userToken.isEmpty { list.append(("登录账号", userToken)) }
        if !customToken.isEmpty { list.append((customTokenRegion.isEmpty ? "自定义" : customTokenRegion, customToken)) }
        list.append(contentsOf: extraTokens.map { ($0.region, $0.token) })
        list.append(contentsOf: builtinTokens)
        return list
    }

    private func request(_ path: String, _ query: [String: String] = [:]) async -> [String: Any]? {
        var comp = URLComponents(string: "https://www.qobuz.com/api.json/0.2/\(path)")
        var items = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        items.append(URLQueryItem(name: "app_id", value: appId))
        comp?.queryItems = items
        guard let url = comp?.url else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        req.setValue(appId, forHTTPHeaderField: "X-App-Id")   // QBDLX 同款：除了 query 还带 X-App-Id
        // ⚠️ 2026-10-22：token 失效自动切换
        //    401/403 时把当前 token 标记失效，换下一个重试（最多试完所有 token）
        var sawNetworkError = false
        for candidate in allTokens where !failedTokens.contains(candidate.1) {
            req.setValue(candidate.1, forHTTPHeaderField: "X-User-Auth-Token")
            guard let (data, resp) = try? await session.data(for: req),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                sawNetworkError = true
                continue
            }
            let httpCode = (resp as? HTTPURLResponse)?.statusCode ?? 200
            let apiCode = (obj["code"] as? Int) ?? httpCode
            let errMsg = (obj["message"] as? String) ?? ""
            // token 失效判定
            let isAuthFail = (httpCode == 401 || httpCode == 403 || apiCode == 401
                              || errMsg.contains("authentication")
                              || errMsg.contains("Invalid")
                              || errMsg.contains("BLOCKED"))
            if isAuthFail {
                failedTokens.insert(candidate.1)
                tokenValid = false
                tokenError = "Token 已失效（\(candidate.0)）"
                fputs("Qobuz token 失效 [\(candidate.0)]: \(errMsg)\n", stderr)
                continue   // 换下一个 token
            }
            if apiCode >= 400 {
                fputs("Qobuz \(path) 错误: \(errMsg)\n", stderr)
                return nil
            }
            tokenValid = true
            tokenError = ""
            return obj
        }
        // 所有 token 都失败：区分「网络不通」和「token 都失效」，别再拿失效糊弄
        tokenValid = false
        if tokenError.isEmpty {
            tokenError = sawNetworkError ? "连不上 Qobuz（需要网络代理）" : "所有 Qobuz Token 均已失效"
        }
        return nil
    }

    static func md5(_ s: String) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        if let data = s.data(using: .utf8) {
            data.withUnsafeBytes { ptr in
                _ = CC_MD5(ptr.baseAddress, CC_LONG(data.count), &digest)
            }
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 状态 / 登录

    func status() -> [String: Any] {
        // ⚠️ 2026-10-22：loggedIn 反映「当前是否有可用 token」。
        //    · 有登录账号 / 自定义 token / 未失效的内置 token → true
        //    · 全部失效 → false，界面会退回登录页让用户填新 token
        let hasUsable = !activeToken.isEmpty
        let userNameShown: String
        if !userName.isEmpty { userNameShown = userName }
        else if !customToken.isEmpty { userNameShown = "自定义 Token（\(customTokenRegion.isEmpty ? "未知" : customTokenRegion)）" }
        else if !userToken.isEmpty { userNameShown = "登录账号" }
        else if hasUsable { userNameShown = "内置 Token（\(builtinTokens.first(where: { !failedTokens.contains($0.1) })?.0 ?? "")）" }
        else { userNameShown = "" }
        return [
            "loggedIn": hasUsable,
            "hasSavedCreds": !userToken.isEmpty || !customToken.isEmpty || !extraTokens.isEmpty,
            "userName": userNameShown,
            "subscription": subscription.isEmpty ? (hasUsable ? "Studio" : "") : subscription,
            "appId": appId,
            "tokenValid": tokenValid.map { $0 ? 1 : 0 } ?? -1,
            "tokenError": tokenError,
            "needToken": !hasUsable,
        ]
    }

    func login(_ p: [String: Any]) async -> [String: Any] {
        let email = (p["email"] as? String) ?? ""
        let password = (p["password"] as? String) ?? ""
        guard !email.isEmpty, !password.isEmpty else {
            return ["ok": false, "error": "请输入邮箱和密码"]
        }
        var comp = URLComponents(string: "https://www.qobuz.com/api.json/0.2/user/login")
        comp?.queryItems = [
            URLQueryItem(name: "email", value: email),
            URLQueryItem(name: "password", value: password),
            URLQueryItem(name: "app_id", value: appId),
        ]
        guard let url = comp?.url else { return ["ok": false, "error": "URL 构造失败"] }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        req.setValue(appId, forHTTPHeaderField: "X-App-Id")
        guard let (data, _) = try? await session.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ["ok": false, "error": "网络失败（需代理）"]
        }
        if let tok = obj["user_auth_token"] as? String {
            userToken = tok
            savedEmail = email
            if let u = obj["user"] as? [String: Any] {
                userName = (u["display_name"] as? String) ?? (u["email"] as? String) ?? email
            } else { userName = email }
            if let sub = obj["user"] as? [String: Any],
               let cred = sub["credential"] as? [String: Any],
               let label = cred["label"] as? String {
                subscription = label
            }
            persistCreds()
            return status()
        }
        return ["ok": false, "error": (obj["message"] as? String) ?? "登录失败"]
    }

    /// 退出登录：清掉登录 token 和自定义 token。
    /// ⚠️ 2026-10-22：同时把**所有内置 token 标记失效**，
    ///    这样界面会退回登录页（用户要求「token 失效时退回登录页」）。
    func logout() -> [String: Any] {
        // ⚠️ 安全（2026-11-07）：退出登录必须干净 —— 内存清空 + 直接删凭据文件。
        userToken = ""; userName = ""; subscription = ""; savedEmail = ""
        customToken = ""; customTokenRegion = ""
        extraTokens = []
        // 让 status() 返回 loggedIn=false
        for (_, tk) in builtinTokens { failedTokens.insert(tk) }
        tokenValid = false
        tokenError = "已退出登录，请填入 Token 或重新登录"
        try? FileManager.default.removeItem(at: cfgURL)
        return ["ok": true]
    }

    // MARK: - Token 管理

    /// 设置自定义 token（界面填写）
    func setCustomToken(_ p: [String: Any]) -> [String: Any] {
        let tk = ((p["token"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let region = (p["region"] as? String) ?? ""
        customToken = tk
        customTokenRegion = region
        failedTokens.removeAll()          // 重置失效标记，重新尝试
        tokenValid = nil
        tokenError = ""
        persistCreds()
        // 立即验证
        Task { _ = await request("catalog/search", ["query": "test", "limit": "1"]) }
        return ["ok": true, "hasCustomToken": !customToken.isEmpty]
    }

    /// 批量设置多地区 token（登录页多行粘贴：地区\nToken\n地区\nToken…）
    func setCustomTokens(_ pairs: [[String: String]]) -> [String: Any] {
        extraTokens = pairs.compactMap { d in
            let tk = (d["token"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return tk.isEmpty ? nil : ((d["region"] ?? "").uppercased(), tk)
        }
        failedTokens.removeAll()
        tokenValid = nil
        tokenError = ""
        persistCreds()
        Task { _ = await request("catalog/search", ["query": "test", "limit": "1"]) }
        return ["ok": true, "count": extraTokens.count]
    }

    /// 从 Qobuz 官方网页版（play.qobuz.com/login）的 JS 包里提取 app_id / app_secret。
    /// 和 QobuzDownloaderX（QBDLX）的做法一致：官方 web 播放器的 appId/appSecret 写在 bundleJS 里。
    @discardableResult
    func refreshAppCredentialsFromWeb() async -> Bool {
        guard let loginURL = URL(string: "https://play.qobuz.com/login") else { return false }
        var req = URLRequest(url: loginURL)
        req.timeoutInterval = 20
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (htmlData, http) = try? await session.data(for: req),
              let html = String(data: htmlData, encoding: .utf8) else {
            barLog("[QZ] appCreds: play.qobuz.com/login 取不到页面")
            return false
        }
        barLog("[QZ] appCreds: login page bytes=\(htmlData.count) http=\((http as? HTTPURLResponse)?.statusCode ?? 0)")
        // 路径带版本子目录：/resources/8.4.1-b002/bundle.js
        let resPattern = #"/resources/[A-Za-z0-9._/-]+\.js"#
        guard let r = html.range(of: resPattern, options: .regularExpression) else {
            barLog("[QZ] appCreds: 页面里没找到 /resources/*.js")
            return false
        }
        let bundle = String(html[r])
        guard let bURL = URL(string: "https://play.qobuz.com" + bundle) else { return false }
        var breq = URLRequest(url: bURL)
        breq.timeoutInterval = 25
        guard let (jsData, _) = try? await session.data(for: breq),
              let js = String(data: jsData, encoding: .utf8) else { return false }
        func cap(_ pattern: String) -> String {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return "" }
            let ns = js as NSString
            guard let m = re.firstMatch(in: js, range: NSRange(location: 0, length: ns.length)), m.numberOfRanges > 1 else { return "" }
            return ns.substring(with: m.range(at: 1))
        }
        let newId = cap(#"appId:\s*"(\d+)"#)
        let newSecret = cap(#"appSecret:\s*"([A-Za-z0-9]+)"#)
        guard !newId.isEmpty, !newSecret.isEmpty else {
            fputs("[QZ] bundle 里没找到 appId/appSecret\n", stderr)
            return false
        }
        appId = newId
        appSecret = newSecret
        failedTokens.removeAll()
        tokenValid = nil
        tokenError = ""
        persistCreds()
        fputs("[QZ] 已从 play.qobuz.com 提取 appId=\(newId)\n", stderr)
        return true
    }

    /// 设置用户自己的 app_id / app_secret（可选；空则保留当前值）
    @discardableResult
    func setAppCredentials(appId: String, appSecret: String) -> [String: Any] {
        let a = appId.trimmingCharacters(in: .whitespacesAndNewlines)
        let sec = appSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !a.isEmpty { self.appId = a }
        if !sec.isEmpty { self.appSecret = sec }
        failedTokens.removeAll()
        tokenValid = nil
        tokenError = ""
        persistCreds()
        return ["ok": true, "appId": self.appId]
    }

    /// 用一个 token 调 user/get 真实验证（成功才返回 ok，并带出真实用户名/订阅）
    func verifyToken(_ token: String) async -> [String: Any] {
        let tk = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tk.isEmpty, var comp = URLComponents(string: "https://www.qobuz.com/api.json/0.2/user/get") else {
            return ["ok": false, "error": "Token 为空"]
        }
        comp.queryItems = [URLQueryItem(name: "app_id", value: appId)]
        guard let url = comp.url else { return ["ok": false, "error": "URL 构造失败"] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue(tk, forHTTPHeaderField: "X-User-Auth-Token")
        req.setValue(appId, forHTTPHeaderField: "X-App-Id")
        do {
            let (data, resp) = try await session.data(for: req)
            let http = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let msg = (obj["message"] as? String) ?? ""
            barLog("[QZ] verify http=\(http) appId=\(appId) msg=\(msg) body=\(String(data: data, encoding: .utf8)?.prefix(160) ?? "")")
            if http == 401 || http == 403 || (obj["code"] as? Int) == 401
                || msg.lowercased().contains("authentication") || msg.lowercased().contains("invalid") {
                return ["ok": false, "error": "Token 无效或已失效（HTTP \(http) \(msg)）"]
            }
            if http != 200 || obj.isEmpty { return ["ok": false, "error": "HTTP \(http) \(msg)"] }
            let u = (obj["user"] as? [String: Any]) ?? obj
            let uname = (u["display_name"] as? String) ?? (u["login"] as? String) ?? (u["email"] as? String) ?? ""
            let cred = ((u["credential"] as? [String: Any])?["label"] as? String)
                ?? ((u["subscription"] as? [String: Any])?["label"] as? String) ?? ""
            return ["ok": true, "userName": uname, "subscription": cred]
        } catch {
            return ["ok": false, "error": "网络失败（Qobuz 需要网络代理）"]
        }
    }

    /// 把已通过 user/get 验证的 token 记为登录凭据（真实用户名/订阅写回 status）
    func adoptVerifiedToken(token: String, region: String, userName: String, subscription: String) {
        customToken = token
        customTokenRegion = region
        if !userName.isEmpty { self.userName = userName }
        if !subscription.isEmpty { self.subscription = subscription }
        failedTokens.removeAll()
        tokenValid = true
        tokenError = ""
        persistCreds()
    }

    /// 清除自定义 token（回到内置 token）
    func clearCustomToken() -> [String: Any] {
        customToken = ""
        customTokenRegion = ""
        extraTokens = []
        failedTokens.removeAll()
        tokenValid = nil
        tokenError = ""
        persistCreds()
        return ["ok": true]
    }

    /// token 状态详情（给界面显示）
    func tokenStatus() -> [String: Any] {
        let builtinSet = Set(builtinTokens.map { $0.1 })
        let list: [[String: Any]] = allTokens.map {
            // ⚠️ 安全（2026-11-07）：只显示内置公开 token 的前缀，用户自己的 token 不显示
            let preview = builtinSet.contains($0.1) ? String($0.1.prefix(12)) + "..." : "已保存（不显示）"
            return ["region": $0.0, "preview": preview,
                    "failed": failedTokens.contains($0.1)]
        }
        return [
            "hasCustomToken": !customToken.isEmpty,
            "customRegion": customTokenRegion,
            "tokenValid": tokenValid.map { $0 ? 1 : 0 } ?? -1,
            "error": tokenError,
            "tokens": list,
            "activeIsCustom": !customToken.isEmpty || !userToken.isEmpty || !extraTokens.isEmpty,
            "frontendUrl": "https://www.qobuz.com/us-en/shop",
        ]
    }

    // MARK: - 搜索

    func search(_ p: [String: Any]) async -> [String: Any] {
        let query = (p["query"] as? String) ?? ""
        let limit = (p["limit"] as? Int) ?? 20
        guard !query.isEmpty else { return ["albums": [], "tracks": [], "artists": []] }
        guard let obj = await request("catalog/search", [
            "query": query, "limit": String(limit),
        ]) else {
            return ["albums": [], "tracks": [], "artists": [], "error": "请求失败"]
        }
        func items(_ key: String) -> [[String: Any]] {
            ((obj[key] as? [String: Any])?["items"] as? [[String: Any]]) ?? []
        }
        return ["albums": items("albums"), "tracks": items("tracks"),
                "playlists": items("playlists"), "artists": items("artists")]
    }

    // MARK: - 专辑 / 歌单

    func albumGet(_ p: [String: Any]) async -> [String: Any] {
        let id = (p["albumId"] as? String) ?? (p["id"] as? String) ?? ""
        guard !id.isEmpty else { return ["ok": false] }
        guard let obj = await request("album/get", ["album_id": id]) else { return ["ok": false] }
        return obj
    }

    func playlistGet(_ p: [String: Any]) async -> [String: Any] {
        let id = (p["playlistId"] as? String) ?? ""
        guard !id.isEmpty else { return ["ok": false] }
        return await request("playlist/get", ["playlist_id": id,
                                              "extra": "tracks", "limit": "500"]) ?? ["ok": false]
    }

    func userPlaylists() async -> [[String: Any]] {
        guard !userToken.isEmpty || !customToken.isEmpty else { return [] }
        guard let obj = await request("playlist/getUserPlaylists", ["limit": "100"]) else { return [] }
        return (obj["playlists"] as? [String: Any])?["items"] as? [[String: Any]] ?? []
    }

    // MARK: - 收藏

    func favorites(_ type: String) async -> [[String: Any]] {
        guard !userToken.isEmpty || !customToken.isEmpty else { return [] }
        guard let obj = await request("favorite/getUserFavorites", [
            "type": type, "limit": "100",
        ]) else { return [] }
        let key = type + "s"
        return (obj[key] as? [String: Any])?["items"] as? [[String: Any]] ?? []
    }

    func fav(_ p: [String: Any]) async -> [String: Any] {
        guard !userToken.isEmpty else { return ["ok": false, "error": "未登录"] }
        let type = (p["type"] as? String) ?? "album"
        let id = (p["id"] as? String) ?? ""
        let add = (p["add"] as? Bool) ?? true
        let path = add ? "favorite/create" : "favorite/delete"
        _ = await request(path, ["\(type)_ids": id])
        return ["ok": true]
    }

    // MARK: - 播放地址

    /// qobuzFileUrl({trackId, formatId}) → {url}
    /// formatId: 5=MP3 320, 6=FLAC CD, 7=FLAC 24/96, 27=FLAC 24/192
    ///
    /// ⚠️ 2026-10-22：签名算法（来自 streamrip 实现）
    ///   r_sig = "trackgetFileUrlformat_id{fmt}intentstreamtrack_id{trackId}{ts}{secret}"
    ///   request_sig = md5(r_sig)
    ///   拼接格式是「endpoint + key1value1 + key2value2 ... + ts + secret」，
    ///   不是简单的 path+appid+ts+secret。
    /// 界面音质档位（1–4）→ Qobuz format_id
    ///   1 = MP3 320     → 5
    ///   2 = FLAC 16/44  → 6
    ///   3 = FLAC 24/96  → 7
    ///   4 = FLAC 24/192 → 27
    static func formatId(forQuality q: Int) -> String {
        switch q {
        case 1: return "5"
        case 2: return "6"
        case 3: return "7"
        case 4: return "27"
        default: return "27"
        }
    }

    func fileUrl(_ p: [String: Any]) async -> [String: Any] {
        let trackId = (p["trackId"] as? String) ?? (p["id"] as? String) ?? ""
        // ⚠️ 2026-11-16：前端播放/下载传的是 quality=1..4（不是 format_id）。
        //    之前只认 formatId → 播放永远拿 16bit/44.1k，下载也没按所选音质。
        var fmt = (p["formatId"] as? String) ?? ""
        if fmt.isEmpty {
            if let q = p["quality"] as? Int { fmt = Self.formatId(forQuality: q) }
            else if let q = p["quality"] as? NSNumber { fmt = Self.formatId(forQuality: q.intValue) }
            else if let q = p["quality"] as? String, let n = Int(q) {
                fmt = Self.formatId(forQuality: n)
            } else { fmt = "27" }
        }
        let strict = (p["strict"] as? Bool) ?? false
        guard !trackId.isEmpty else { return ["url": "", "error": "缺少 trackId"] }

        let tk = activeToken
        guard !tk.isEmpty else { return ["url": "", "error": "无可用 Qobuz token"] }

        // 按音质挑 format_id；strict（下载锁定音质）时**不降级**，失败就明确报错
        var attempts: [String] = []
        let requested = fmt
        attempts.append(requested)
        if !strict {
            if requested == "27" { attempts.append("7") }
            if requested == "7" { attempts.append("6") }
            if requested == "6" { attempts.append("5") }
            if attempts.last != "5" { attempts.append("5") }
        }

        var lastErr = ""
        for f in attempts {
            let ts = Int(Date().timeIntervalSince1970)
            let raw = "trackgetFileUrlformat_id\(f)intentstreamtrack_id\(trackId)\(ts)\(appSecret)"
            let sig = Self.md5(raw)
            var comp = URLComponents(string: "https://www.qobuz.com/api.json/0.2/track/getFileUrl")
            comp?.queryItems = [
                .init(name: "request_ts", value: String(ts)),
                .init(name: "request_sig", value: sig),
                .init(name: "track_id", value: trackId),
                .init(name: "format_id", value: f),
                .init(name: "intent", value: "stream"),
                .init(name: "app_id", value: appId),
            ]
            guard let url = comp?.url else { continue }
            var req = URLRequest(url: url)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
            req.setValue(tk, forHTTPHeaderField: "X-User-Auth-Token")
            req.setValue(appId, forHTTPHeaderField: "X-App-Id")
            guard let (data, resp) = try? await session.data(for: req) else {
                lastErr = "网络失败"; continue
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let u = obj["url"] as? String, !u.isEmpty else {
                let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
                lastErr = msg ?? "HTTP \(code)"
                continue
            }
            let mime = (obj["mime_type"] as? String) ?? ""
            let bitDepth = (obj["bit_depth"] as? Int) ?? 0
            let rate = (obj["sampling_rate"] as? Double) ?? 0
            let isFlac = mime.contains("flac")
            let qLabel: String
            if isFlac && bitDepth > 16 { qLabel = "\(bitDepth)bit/\(Int(rate/1000))kHz" }
            else if isFlac { qLabel = "FLAC" }
            else { qLabel = "MP3 320k" }
            return ["url": u, "playable": true,
                    "format": isFlac ? "flac" : "mp3",
                    "type": isFlac ? "FLAC" : "MP3",
                    "quality": qLabel,
                    "bit_depth": bitDepth,
                    "sampling_rate": rate,
                    "lossless": isFlac,
                    "expire": 3600]
        }
        if strict {
            let label: String
            switch requested {
            case "27": label = "FLAC 24bit/192kHz"
            case "7": label = "FLAC 24bit/≤96kHz"
            case "6": label = "FLAC 16bit/44.1kHz"
            case "5": label = "MP3 320k"
            default: label = "所选音质"
            }
            return ["url": "", "error": "锁定音质失败：Qobuz 无法提供 \(label)"
                    + "（\(lastErr.isEmpty ? "获取地址失败" : lastErr)），未自动降级"]
        }
        return ["url": "", "error": "Qobuz：\(lastErr.isEmpty ? "获取地址失败" : lastErr)"]
    }

    // MARK: - 链接解析

    func parseUrl(_ p: [String: Any]) async -> [String: Any] {
        let url = (p["url"] as? String) ?? ""
        // https://www.qobuz.com/gb-en/album/xxx/12345678
        if let r = url.range(of: #"/(album|track|playlist|artist)/([^/]+)/([a-z0-9]+)"#,
                             options: .regularExpression) {
            let seg = String(url[r])
            let parts = seg.split(separator: "/")
            if parts.count >= 3 {
                let type = String(parts[1])
                let id = String(parts[3])
                return ["ok": true, "type": type, "id": id]
            }
        }
        return ["ok": false]
    }

    // MARK: - 下载（2026-11-16 重写：全套标签 / 封面 / 歌词 / 专辑目录 / 旧文件只补标签 / 文件头校验）

    /// 取消标记（qobuzDlCancel → Bridge 调 dlCancel()）
    private var dlCancelRequested = false
    private var dlRunning = false

    /// 取消当前 Qobuz 批量下载
    func dlCancel() -> [String: Any] {
        dlCancelRequested = true
        return ["ok": true]
    }

    /// 推事件给前端（am-qobuz.js 监听 onQobuzDlEvent）
    ///
    /// 事件结构（与前端 `window.mine.onQobuzDlEvent` 对齐）：
    ///   {phase:'begin', total}
    ///   {phase:'trackBegin', title}
    ///   {phase:'progress', received, total}
    ///   {phase:'done'|'skip'|'fail', title, error?, stat:{done,skip,fail}}
    ///   {phase:'end', stat:{done,skip,fail}, fill:{tagged,lyric,lyricMiss}, canceled}
    private func emit(_ payload: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: payload),
              let js = String(data: d, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            Bridge.shared.webView?.evaluateJavaScript(
                "window.mine && window.mine.__emit_onQobuzDlEvent && window.mine.__emit_onQobuzDlEvent(\(js));") { _, _ in }
        }
    }

    private struct QzMeta {
        var title = ""
        var artist = ""
        var album = ""
        var albumArtist = ""
        var genre = ""
        var publisher = ""
        var date = ""
        var trackNo = ""
        var duration: Double = 0
        var coverURL = ""
        var trackId = ""
    }

    private func meta(from it: [String: Any]) -> QzMeta {
        var m = QzMeta()
        m.trackId = String((it["id"] as? String) ?? ((it["id"] as? Int).map(String.init) ?? ""))
        m.title = (it["title"] as? String) ?? (it["name"] as? String) ?? "未知曲目"
        if let p = it["performer"] as? [String: Any], let n = p["name"] as? String { m.artist = n }
        if m.artist.isEmpty {
            if let a = it["artist"] as? String { m.artist = a }
            else if let a = it["artist"] as? [String: Any], let n = a["name"] as? String { m.artist = n }
        }
        m.album = (it["albumTitle"] as? String) ?? (it["album"] as? String) ?? ""
        if m.album.isEmpty, let al = it["album"] as? [String: Any], let t = al["title"] as? String {
            m.album = t
        }
        m.albumArtist = (it["albumArtist"] as? String) ?? ""
        if m.albumArtist.isEmpty { m.albumArtist = m.artist }
        m.genre = (it["genre"] as? String) ?? ""
        if m.genre.isEmpty, let g = it["genre"] as? [String: Any], let n = g["name"] as? String {
            m.genre = n
        }
        m.publisher = (it["publisher"] as? String) ?? ((it["label"] as? String) ?? "")
        m.date = (it["releaseDate"] as? String)
            ?? (it["release_date_original"] as? String)
            ?? (it["release_date"] as? String) ?? ""
        if m.date.count > 10 { m.date = String(m.date.prefix(10)) }
        if let n = it["track_number"] as? Int { m.trackNo = String(n) }
        else if let n = it["track_number"] as? String { m.trackNo = n }
        if let d = it["duration"] as? Double { m.duration = d }
        else if let d = it["duration"] as? Int { m.duration = Double(d) }
        m.coverURL = (it["coverUrl"] as? String) ?? ""
        if m.coverURL.isEmpty, let im = it["image"] as? [String: Any] {
            m.coverURL = (im["large"] as? String) ?? (im["small"] as? String)
                ?? (im["thumbnail"] as? String) ?? ""
        }
        if m.coverURL.isEmpty, let al = it["album"] as? [String: Any],
           let im = al["image"] as? [String: Any] {
            m.coverURL = (im["large"] as? String) ?? (im["small"] as? String) ?? ""
        }
        return m
    }

    private static func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        return s.components(separatedBy: bad).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Qobuz 下载总入口
    /// payload: {items:[{id,title,performer,albumTitle,albumArtist,genre,publisher,
    ///                    releaseDate,track_number,duration,coverUrl}], quality:1..4}
    /// → {ok, done, skip, fail, tagged, lyric, lyricMiss, canceled}
    func download(_ p: [String: Any]) async -> [String: Any] {
        let items = (p["items"] as? [[String: Any]]) ?? []
        guard !items.isEmpty else { return ["ok": false, "error": "没有可下载的曲目"] }
        if dlRunning { return ["ok": false, "error": "已有 Qobuz 下载队列在进行中"] }
        dlRunning = true
        dlCancelRequested = false
        defer { dlRunning = false }

        let qualityInt: Int
        if let q = p["quality"] as? Int { qualityInt = q }
        else if let q = p["quality"] as? NSNumber { qualityInt = q.intValue }
        else if let q = p["quality"] as? String, let n = Int(q) { qualityInt = n }
        else { qualityInt = 4 }
        let formatId = Self.formatId(forQuality: qualityInt)
        let strictQuality = DownloadSettings.shared.lockQuality

        var done = 0, skip = 0, fail = 0
        var tagged = 0, lyricOK = 0, lyricMiss = 0
        var lastError = ""

        emit(["phase": "begin", "total": items.count])

        for (idx, it) in items.enumerated() {
            if dlCancelRequested { break }
            let m = meta(from: it)
            emit(["phase": "trackBegin", "title": m.title, "index": idx])

            let r = await downloadOne(m, formatId: formatId, strict: strictQuality,
                                      settings: DownloadSettings.shared) { prog in
                self.emit(["phase": "progress", "title": m.title,
                           "received": prog.received, "total": prog.total])
            }
            if r.canceled {
                lastError = "已取消"
                break
            }
            if r.skipped { skip += 1 } else if r.ok { done += 1 } else { fail += 1 }
            if r.tagged { tagged += 1 }
            if r.lyric { lyricOK += 1 } else { lyricMiss += 1 }
            if !r.ok && !r.skipped { lastError = r.error }
            let stat: [String: Any] = ["done": done, "skip": skip, "fail": fail]
            if r.ok || r.skipped {
                emit(["phase": r.skipped ? "skip" : "done", "title": m.title, "stat": stat,
                      "tagged": r.tagged, "lyric": r.lyric])
            } else {
                emit(["phase": "fail", "title": m.title, "error": r.error, "stat": stat])
            }
        }

        let canceled = dlCancelRequested
        emit(["phase": "end",
              "stat": ["done": done, "skip": skip, "fail": fail],
              "fill": ["tagged": tagged, "lyric": lyricOK, "lyricMiss": lyricMiss],
              "canceled": canceled])
        var out: [String: Any] = ["ok": fail == 0 || done + skip > 0,
                                  "done": done, "skip": skip, "fail": fail,
                                  "tagged": tagged, "lyric": lyricOK,
                                  "lyricMiss": lyricMiss, "canceled": canceled]
        if !lastError.isEmpty && fail > 0 { out["error"] = lastError }
        return out
    }

    private struct QzOneResult {
        var ok = false
        var skipped = false
        var canceled = false
        var tagged = false
        var lyric = false
        var error = ""
    }

    private func downloadOne(_ m: QzMeta, formatId: String, strict: Bool,
                             settings: DownloadSettings,
                             progress: @escaping (DownloadProgress) -> Void) async -> QzOneResult {
        var res = QzOneResult()

        // 1. 专辑目录归档：「艺人 - 专辑 / 序号 - 标题.ext」
        let root = DownloadManager.shared.dir
        var albumDir = root
        if !m.album.isEmpty {
            let folderName = Self.sanitize(
                [m.albumArtist.isEmpty ? m.artist : m.albumArtist, m.album].filter { !$0.isEmpty }
                    .joined(separator: " - "))
            if !folderName.isEmpty {
                albumDir = root.appendingPathComponent(folderName, isDirectory: true)
            }
        }
        try? FileManager.default.createDirectory(at: albumDir, withIntermediateDirectories: true)
        var baseName = Self.sanitize(m.title)
        if let n = Int(m.trackNo), n > 0 {
            baseName = String(format: "%02d - %@", n, baseName)
        }

        // 2. 已有文件 → 只补标签/歌词/封面（不重下）
        //    只在「同一音质对应的扩展名」时才算已有：用户从 MP3 换到 FLAC（或反过来）
        //    应该重新下载，而不是把旧 MP3 打上 FLAC 的标签骗人。
        let expectedExt = (formatId == "5") ? "mp3" : "flac"
        var existing: URL? = nil
        if let all = try? FileManager.default.contentsOfDirectory(atPath: albumDir.path) {
            for f in all {
                let u = albumDir.appendingPathComponent(f)
                let e = u.pathExtension.lowercased()
                guard e == expectedExt else { continue }
                guard u.deletingPathExtension().lastPathComponent == baseName else { continue }
                existing = u
                break
            }
        }

        var fileURL: URL
        var ext: String
        if let ex = existing {
            res.skipped = true
            fileURL = ex
            ext = ex.pathExtension.lowercased()
            fputs("[QOBUZ] 已存在，只补标签: \(ex.path)\n", stderr)
        } else {
            // 3. 取地址（锁定音质时不降级）
            let u = await fileUrl(["trackId": m.trackId, "formatId": formatId,
                                   "strict": strict])
            guard let urlStr = u["url"] as? String, !urlStr.isEmpty else {
                res.error = (u["error"] as? String) ?? "Qobuz：取不到下载地址"
                return res
            }
            ext = ((u["format"] as? String) ?? "flac").lowercased()
            if !["flac", "mp3", "m4a", "wav"].contains(ext) { ext = "flac" }

            var req = DlRequest(url: urlStr, name: m.title, singer: m.artist,
                                album: m.album, albumArtist: m.albumArtist, ext: ext)
            req.targetDir = albumDir
            req.baseName = baseName
            req.skipExisting = false
            req.verifyHeader = true
            req.coverURL = nil
            req.progress = progress
            do {
                // 链接过期（Qobuz 地址有时效）→ 重新签名取址
                req.refetchURL = { [weak self] in
                    guard let self else { throw NSError(domain: "Qobuz", code: 1) }
                    let fresh = await self.fileUrl(["trackId": m.trackId,
                                                    "formatId": formatId, "strict": strict])
                    guard let s = fresh["url"] as? String, !s.isEmpty else {
                        throw NSError(domain: "Qobuz", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: (fresh["error"] as? String)
                                ?? "Qobuz：链接过期后重新取址失败"])
                    }
                    return s
                }
                let r = try await DownloadManager.shared.download(req)
                fileURL = r.url
            } catch {
                let ns = error as NSError
                if ns.code == -999 {
                    res.canceled = true
                    return res
                }
                res.error = error.localizedDescription
                return res
            }
        }

        // 4. 歌词（LRCLIB → 国内五平台），旁挂 + 嵌入
        let ly = await resolveLyrics(title: m.title, artist: m.artist,
                                     album: m.album, duration: m.duration)
        if !ly.lrc.isEmpty {
            res.lyric = true
            if settings.saveLrcFile {
                var text = ly.lrc
                if settings.lrcTLrc, !ly.tlyric.isEmpty { text += "\n" + ly.tlyric }
                let lrcURL = fileURL.deletingPathExtension().appendingPathExtension("lrc")
                if let why = DownloadManager.writeLRC(text, to: lrcURL,
                                                      encoding: settings.lrcEncoding) {
                    fputs("[QOBUZ] 歌词写入失败: \(why)\n", stderr)
                }
            }
        }

        // 5. 封面（专辑目录存一份 + 嵌入标签）
        var coverFile: URL? = nil
        if !m.coverURL.isEmpty {
            let dir = fileURL.deletingLastPathComponent()
            let candidates = ["cover.jpg", "cover.png", "folder.jpg", "folder.png"]
            for c in candidates {
                let p = dir.appendingPathComponent(c)
                if FileManager.default.fileExists(atPath: p.path) { coverFile = p; break }
            }
            if coverFile == nil,
               let data = await DownloadManager.fetchCover(m.coverURL),
               data.count > 1000 {
                let isPNG = data.count > 8 && data[data.startIndex] == 0x89
                    && data[data.startIndex + 1] == 0x50
                let p = dir.appendingPathComponent(isPNG ? "cover.png" : "cover.jpg")
                if settings.saveCoverFile, (try? data.write(to: p)) != nil {
                    coverFile = p
                } else {
                    let tmp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("qz-cover-\(UUID().uuidString).\(isPNG ? "png" : "jpg")")
                    if (try? data.write(to: tmp)) != nil { coverFile = tmp }
                }
            }
        }

        // 6. 写全套标签（旧文件也走这一步 = 「旧文件只补标签」）
        var fields: [String: Any] = ["path": fileURL.path, "title": m.title]
        if !m.artist.isEmpty { fields["artist"] = m.artist }
        if !m.album.isEmpty { fields["album"] = m.album }
        if !m.albumArtist.isEmpty { fields["albumArtist"] = m.albumArtist }
        if !m.genre.isEmpty { fields["genre"] = m.genre }
        if !m.date.isEmpty { fields["date"] = m.date }
        if !m.trackNo.isEmpty { fields["track"] = m.trackNo }
        if !m.publisher.isEmpty { fields["publisher"] = m.publisher }
        if settings.embedLrc, !ly.lrc.isEmpty { fields["lyrics"] = ly.lrc }
        if settings.embedTLrc, !ly.tlyric.isEmpty { fields["lyricsTranslation"] = ly.tlyric }

        #if os(macOS)
        if FFmpegTool.shared.ffmpegPath() != nil {
            let tr = TagWriter.write(path: fileURL.path, fields: fields,
                                     coverFile: settings.embedCover ? coverFile?.path : nil)
            res.tagged = tr.ok
            if !tr.dropped.isEmpty {
                fputs("[QOBUZ] 该格式不支持嵌入 \(tr.dropped.joined(separator: "、"))（已存旁挂 .lrc）\n", stderr)
            }
            if !tr.ok, let why = tr.reason {
                fputs("[QOBUZ] 标签写入失败 \(fileURL.lastPathComponent): \(why)\n", stderr)
                res.error = res.error.isEmpty ? "标签写入失败：\(why)" : res.error
            }
        } else {
            res.error = "缺少 ffmpeg，无法写入标签（已下载音频，歌词/封面未嵌入）"
        }
        #else
        let tr = await MediaTagService.shared.tagEdit(fields)
        res.tagged = (tr["ok"] as? Bool) == true
        #endif

        // 临时封面用完删掉
        if let c = coverFile, c.path.contains("qz-cover-") {
            try? FileManager.default.removeItem(at: c)
        }

        // 7. 入库
        if !res.skipped {
            LibraryStore.shared.addTrack([
                "path": fileURL.path,
                "name": m.title,
                "title": m.title,
                "artist": m.artist,
                "album": m.album,
                "dur": m.duration,
                "size": DownloadManager.fileSize(fileURL.path) ?? 0,
                "provider": "qobuz",
            ])
        }
        res.ok = res.error.isEmpty
        return res
    }

    // MARK: - 歌词（LRCLIB → 国内五平台）

    private struct QzLyric {
        var lrc = ""
        var tlyric = ""
        var source = ""
    }

    private static func norm(_ s: String) -> String {
        let lower = s.lowercased()
        let drop = CharacterSet(charactersIn:
            " \t\n\u{3000}-_·・.。,，()（）[]【】《》!！?？'\"’“”/&+~～")
        return String(lower.unicodeScalars.filter { !drop.contains($0) })
    }

    /// Qobuz 没有官方歌词 → LRCLIB 优先，失败再回退国内五平台逐平台搜+取
    private func resolveLyrics(title: String, artist: String,
                               album: String, duration: Double) async -> QzLyric {
        var out = QzLyric()
        guard !title.isEmpty else { return out }
        // 1. LRCLIB（开放 API，自带时长校验）
        if let raw = await ExternalLyrics.fetch(args: [[
            "title": title, "artist": artist, "duration": duration,
            "providers": ["lrclib"],
        ]]) as? [String: Any],
           let lrc = raw["lrc"] as? String, !lrc.isEmpty {
            out.lrc = lrc
            out.source = "lrclib"
            return out
        }
        // 2. 国内五平台：搜到「同名 + 同艺人（+时长±5 秒）」的候选再取歌词
        let wantTitle = Self.norm(title)
        let wantArtist = Self.norm(artist)
        let keyword = "\(title) \(artist)".trimmingCharacters(in: .whitespaces)
        for p in ["kw", "kg", "wy", "tx", "mg"] {
            if dlCancelRequested { return out }
            let raw = await SourceAPI.shared.search(args: [[
                "provider": p, "keywords": keyword, "page": 1, "limit": 10,
            ]])
            guard let dict = raw as? [String: Any],
                  let songs = dict["songs"] as? [[String: Any]] else { continue }
            var picked: [String: Any]? = nil
            for s in songs {
                let st = Self.norm((s["name"] as? String) ?? (s["songname"] as? String) ?? "")
                guard !wantTitle.isEmpty, st == wantTitle else { continue }
                if !wantArtist.isEmpty {
                    let sa = Self.norm((s["artist"] as? String) ?? (s["singer"] as? String) ?? "")
                    guard !sa.isEmpty,
                          sa.contains(wantArtist) || wantArtist.contains(sa) else { continue }
                }
                if duration > 5 {
                    var cd: Double = 0
                    if let v = s["interval"] as? Int { cd = Double(v) }
                    else if let v = s["interval"] as? String, let d = Double(v) { cd = d }
                    else if let v = s["duration"] as? Double { cd = v }
                    else if let v = s["duration"] as? Int { cd = Double(v) }
                    if cd > 5, abs(cd - duration) > 5 { continue }
                }
                picked = s
                break
            }
            guard let song = picked else { continue }
            if let ly = await SourceAPI.shared.lyric(args: [[
                "provider": p, "source": p, "song": song,
            ]]) as? [String: Any],
               let lrc = ly["lrc"] as? String, !lrc.isEmpty {
                out.lrc = lrc
                out.tlyric = (ly["tlyric"] as? String) ?? ""
                out.source = p
                fputs("[QOBUZ] 歌词命中 \(p): \(title)\n", stderr)
                return out
            }
        }
        return out
    }

    /// 播放时歌词兜底（Bridge: qobuzLyricMatch → 这里）
    /// payload: {title, artist, album, duration} → {ok, lrc, tlyric, source}
    func lyricMatch(_ p: [String: Any]) async -> [String: Any] {
        let title = (p["title"] as? String) ?? ""
        let artist = (p["artist"] as? String) ?? ""
        let album = (p["album"] as? String) ?? ""
        var dur: Double = 0
        if let d = p["duration"] as? Double { dur = d }
        else if let d = p["duration"] as? Int { dur = Double(d) }
        let ly = await resolveLyrics(title: title, artist: artist, album: album, duration: dur)
        if ly.lrc.isEmpty {
            return ["ok": false,
                    "reason": "LRCLIB 与国内五平台都没有找到匹配歌词（同名同艺人校不过就不写，避免错歌词）"]
        }
        return ["ok": true, "lrc": ly.lrc, "tlyric": ly.tlyric, "source": ly.source]
    }
}
