// 下载管理 —— 把歌曲下载到本地
//
// 支持两种来源：
//   1. 在线音源：酷我 / 酷狗 / 网易云 / 咪咕（由 SourceAPI 处理）
//   2. 其他平台：走音源脚本拿直接下载地址，HTTP 下载
//
// 功能：
//   · 进度回调（推给 UI）
//   · **真断点续传**（.part 文件 + HTTP Range；暂停/继续/重启 App 都能接上）
//   · 链接过期自动重新取址（403/404/410/416 时回调上层重新解析）
//   · 文件头校验（别把 HTML 错误页当歌曲存下来）
//   · 歌词保存（.lrc 同名文件，UTF-8 / GBK 可选）
//   · 封面保存（.jpg 同名文件）
//
// ⚠️ 2026-11-16（Windows 功能对齐）重点改动：
//   原来下载是「先攒在内存、下载完再落盘」+ 断点续传只靠删文件重下，
//   App 一退出 / 网络一断就全白费。现在：
//     · 数据直接流式写 `<目标>.part`，退出前都在盘上；
//     · 再次开始同一任务时用 `Range: bytes=<已有字节>-` 续传；
//     · 用 `If-Range` + ETag/Last-Modified 防止「换成别的歌」还接着写；
//     · 服务器不支持 Range（回 200）时自动从 0 重下，不会写坏文件。

import Foundation

/// 下载进度
struct DownloadProgress {
    let received: Int64
    let total: Int64
    let percent: Int
}

/// 一次「下载到本地文件」的结果（2026-11-16）
struct DownloadFileResult {
    /// 最终文件（已从 .part 改名）
    var url: URL
    /// 是否因为「同名文件已存在」而跳过（没有重新下载）
    var skipped: Bool = false
    /// 最终大小（字节）
    var bytes: Int64 = 0
    /// 本次是接着已有 .part 续传的起始字节
    var resumedFrom: Int64 = 0
}

/// 单次下载尝试的结果（2026-11-16）
enum DlAttemptOutcome {
    case completed(total: Int64, etag: String?, lastModified: String?)
    case needsRestart(String)
    case expired(Int, String)
    case httpError(Int, String)
}

/// 下载请求参数（2026-11-16：参数太多，改成结构体，避免位置参数写错）
struct DlRequest {
    var url: String
    var name: String
    var singer: String = ""
    var album: String = ""
    var albumArtist: String = ""
    var ext: String = "mp3"
    var headers: [String: String] = [:]
    /// 目标目录（nil = 下载目录 / 设置里的下载目录）
    var targetDir: URL? = nil
    /// 文件名主干（nil = 按「命名方式」设置自动生成）
    var baseName: String? = nil
    /// 同名同扩展名且非空时跳过（不重下）
    var skipExisting: Bool = false
    /// 旁挂歌词（主歌词）
    var sidecarLrc: String? = nil
    /// 旁挂歌词（翻译，仅当设置要求合并时由上层拼进 sidecarLrc）
    var coverURL: String? = nil
    /// 封面下载需要的 Referer（酷我 CDN 必需）
    var coverReferer: String? = nil
    var cancelToken: DlCancelToken? = nil
    /// 链接过期时重新取址（返回新 URL）；为 nil 时过期直接报错
    var refetchURL: (() async throws -> String)? = nil
    /// 是否做文件头校验（默认做）
    var verifyHeader: Bool = true
    var progress: ((DownloadProgress) -> Void)? = nil
}

/// 下载取消令牌（2026-11-13 新增，2026-11-16 增加「暂停时保留半成品」）
///
/// 背景：DownloadQueue 之前只有「从队列里删记录」，底层请求还在跑，
/// 真正的中断没有出口 → 用户点了取消任务照样下完。
/// 这个对象把底层 URLSessionTask 挂出来，队列调 cancel() 就能真正断流。
final class DlCancelToken {
    private let lock = NSLock()
    private var cancelled = false
    private var keepPartial = false
    private var task: URLSessionTask?

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// 暂停：保留 .part（下次继续能续传）
    var preservesPartial: Bool {
        lock.lock(); defer { lock.unlock() }
        return keepPartial
    }

    /// 绑定底层任务（任务开始前调用；如果此前已经取消，立即中断）
    func bind(_ t: URLSessionTask) {
        lock.lock()
        task = t
        let already = cancelled
        lock.unlock()
        if already { t.cancel() }
    }

    /// 任务结束（成功/失败）后解绑，避免持有已结束的任务
    func unbind() {
        lock.lock()
        task = nil
        lock.unlock()
    }

    /// 真正取消：置标志 + 中断底层请求（丢弃半成品）
    func cancel() {
        cancel(keepPartial: false)
    }

    /// 取消但保留 .part（用于「暂停」）
    func cancel(keepPartial: Bool) {
        lock.lock()
        cancelled = true
        self.keepPartial = keepPartial
        let t = task
        lock.unlock()
        t?.cancel()
    }
}

final class DownloadManager {
    static let shared = DownloadManager()

    /// 下载目录
    ///
    /// ⚠️ 2026-11-11 iOS 移植：iOS 没有 ~/Music，目录必须在沙盒内
    ///   （Application Support/Downloads）。用户自己设的目录如果不可写
    ///   （越权目录 / 被回收的 security-scoped 目录），回落到沙盒并打日志，
    ///   避免「所有下载全部失败」这种静默失败。
    var dir: URL {
        if let s = UserDefaults.standard.string(forKey: "dl.dir"), !s.isEmpty {
            let u = URL(fileURLWithPath: s)
            #if os(macOS)
            return u
            #else
            if Platform.ensureDirectory(u) { return u }
            fputs("[DL] 下载目录不可写，回落到沙盒: \(s)\n", stderr)
            return Platform.defaultDownloadDir()
            #endif
        }
        return Platform.defaultDownloadDir()
    }

    private init() {}

    /// 设下载目录
    func setDir(_ path: String) {
        #if os(iOS)
        // iOS 只能写沙盒内，否则下次启动就失效 → 明确拒绝而不是静默存进去
        guard Platform.isInsideAppContainer(path) || Platform.ensureDirectory(URL(fileURLWithPath: path)) else {
            fputs("[DL] iOS 下载目录不可写，已忽略: \(path)\n", stderr)
            return
        }
        #endif
        UserDefaults.standard.set(path, forKey: "dl.dir")
        try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    /// 计算下载目录里的唯一目标路径（供 AM 等「已经拿到文件」的流程复用命名规则）
    func uniqueTarget(name: String, singer: String, ext: String) -> URL {
        let safeName = sanitize(name)
        let safeArtist = sanitize(singer)
        var baseName = safeArtist.isEmpty ? safeName : "\(safeArtist) - \(safeName)"
        if baseName.isEmpty { baseName = "未命名" }
        return uniqueURL(baseName: baseName, ext: ext)
    }

    // MARK: - 兼容旧接口

    /// 下载一首歌（旧签名，保留给 SourceAPI 等调用方）
    func download(url: String, name: String, singer: String, album: String = "",
                  ext: String = "mp3", headers: [String: String] = [:],
                  lrc: String? = nil, coverURL: String? = nil,
                  cancelToken: DlCancelToken? = nil,
                  progress: ((DownloadProgress) -> Void)? = nil) async throws -> URL {
        var req = DlRequest(url: url, name: name, singer: singer, album: album,
                            ext: ext, headers: headers)
        req.sidecarLrc = lrc
        req.coverURL = coverURL
        req.cancelToken = cancelToken
        req.progress = progress
        let r = try await download(req)
        return r.url
    }

    // MARK: - 主下载流程（断点续传）

    /// 下载到本地：流式写 `.part`，可续传、可暂停、链接过期自动重取。
    func download(_ reqIn: DlRequest) async throws -> DownloadFileResult {
        var req = reqIn
        try checkCancelled(req.cancelToken)

        // ATS：http → https（个别 CDN 只给 http，改成 https 会失败，所以只在非 CDN 域名上改）
        if req.url.hasPrefix("http://"), !Self.isPlainHTTPOnlyHost(req.url) {
            req.url = "https://" + req.url.dropFirst(7)
        }

        let name = req.name, singer = req.singer
        let ext = req.ext.isEmpty ? "mp3" : req.ext.lowercased()

        // 1. 目标路径
        let baseName: String
        if let b = req.baseName, !b.isEmpty {
            baseName = sanitize(b)
        } else {
            baseName = Self.composeBaseName(name: name, singer: singer,
                                            format: DownloadSettings.shared.fileNameFmt)
        }
        let dir = req.targetDir ?? self.dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent("\(baseName).\(ext)")

        // 2. 同名跳过（只跳过「同名 + 同扩展名 + 非空」，换音质仍会覆盖）
        if req.skipExisting, let sz = Self.fileSize(target.path), sz > 4096 {
            fputs("[DL] 已存在，跳过下载: \(target.path)\n", stderr)
            return DownloadFileResult(url: target, skipped: true, bytes: sz)
        }

        // 3. 覆盖语义：同名的旧音频 / 歌词 / 封面清掉（但 .part 必须保留！）
        cleanSameStem(in: dir, baseName: baseName, ext: ext)

        // 4. .part 续传
        let part = dir.appendingPathComponent("\(baseName).\(ext).part")
        let metaURL = dir.appendingPathComponent("\(baseName).\(ext).part.json")
        var meta = Self.loadPartMeta(metaURL)
        var offset: Int64 = Self.fileSize(part.path) ?? 0
        if offset < 0 { offset = 0 }
        if offset > 0, meta["url"] as? String != req.url {
            // 换了链接但同一个任务：可以续（同一首歌），不过 If-Range 用不上 ETag → 清掉 ETag
            meta.removeValue(forKey: "etag")
            meta.removeValue(forKey: "lastModified")
        }
        let resumedFrom = offset

        var attempts = 0
        var refetchCount = 0
        var finalTotal: Int64 = (meta["total"] as? Int64) ?? 0

        do {
        while true {
            try checkCancelled(req.cancelToken)
            attempts += 1
            if attempts > 4 {
                throw dlError("下载重试次数过多（已尝试 \(attempts - 1) 次），已保存 \(Self.humanSize(offset)) 半成品，可稍后继续")
            }

            let outcome: DlAttemptOutcome
            do {
                outcome = try await attemptDownload(
                    url: req.url, part: part, offset: &offset,
                    etag: meta["etag"] as? String,
                    lastModified: meta["lastModified"] as? String,
                    extraHeaders: req.headers,
                    cancelToken: req.cancelToken,
                    progress: req.progress, resumeFrom: resumedFrom)
            } catch {
                // 网络层直接抛错（例如无法建连 / 中途断网）
                if req.cancelToken?.isCancelled == true { throw Self.cancelledError() }
                let done = Self.fileSize(part.path) ?? 0
                if attempts >= 3 {
                    throw dlError(Self.networkErrorMessage(error, done: done))
                }
                fputs("[DL] 第 \(attempts) 次失败（已有 \(Self.humanSize(done))），重试："
                      + "\(error.localizedDescription)\n", stderr)
                try await Task.sleep(nanoseconds: 700_000_000)
                continue
            }

            switch outcome {
            case .completed(let totalExpected, let etag, let lastModified):
                if let e = etag { meta["etag"] = e }
                if let lm = lastModified { meta["lastModified"] = lm }
                meta["url"] = req.url
                finalTotal = totalExpected > 0 ? max(totalExpected, offset) : offset
                meta["total"] = finalTotal
                Self.savePartMeta(metaURL, meta)
                // 大小校验：服务器给了总长但实际不够 → 不落成正式文件，留 .part 继续
                let actual = Self.fileSize(part.path) ?? 0
                if finalTotal > 0, actual < finalTotal {
                    throw dlError("下载不完整（\(Self.humanSize(actual)) / \(Self.humanSize(finalTotal))），已保留半成品，可点继续续传")
                }
                if finalTotal > 0, actual > finalTotal + 1024 {
                    // 多出来的字节说明是脏数据（例如 200 全量写进了已有 .part）
                    throw dlError("下载数据异常（实际 \(Self.humanSize(actual)) > 预期 \(Self.humanSize(finalTotal))），已删除半成品")
                }
                // 5. 文件头校验
                if req.verifyHeader {
                    if let bad = Self.headerValidationFailure(path: part.path, expectedExt: ext) {
                        let size = Self.fileSize(part.path) ?? 0
                        if refetchCount < 1, let refetch = req.refetchURL, size > 0 {
                            refetchCount += 1
                            try? FileManager.default.removeItem(at: part)
                            try? FileManager.default.removeItem(at: metaURL)
                            offset = 0
                            fputs("[DL] 文件头异常，重新取址重试: \(bad)\n", stderr)
                            req.url = try await refetch()
                            meta = [:]
                            continue
                        }
                        try? FileManager.default.removeItem(at: part)
                        try? FileManager.default.removeItem(at: metaURL)
                        throw dlError(bad)
                    }
                }
                // 6. .part → 正式文件
                let fm = FileManager.default
                try? fm.removeItem(at: target)
                do {
                    try fm.moveItem(at: part, to: target)
                } catch {
                    throw dlError("写入失败：\(error.localizedDescription)")
                }
                try? fm.removeItem(at: metaURL)
                let size = Self.fileSize(target.path) ?? 0

                // 7. 旁挂歌词
                if let lrc = req.sidecarLrc, !lrc.isEmpty {
                    let lrcURL = target.deletingPathExtension().appendingPathExtension("lrc")
                    let enc = DownloadSettings.shared.lrcEncoding
                    if let why = Self.writeLRC(lrc, to: lrcURL, encoding: enc) {
                        fputs("[DL] 歌词写入失败（\(enc)）: \(why)\n", stderr)
                    }
                }
                // 8. 旁挂封面
                if let coverURL = req.coverURL, !coverURL.isEmpty,
                   let data = await Self.fetchCover(coverURL, referer: req.coverReferer),
                   data.count > 1000 {
                    let isPNG = data.count > 8 && data[data.startIndex] == 0x89
                        && data[data.startIndex + 1] == 0x50
                    let coverFile = target.deletingPathExtension()
                        .appendingPathExtension(isPNG ? "png" : "jpg")
                    try? data.write(to: coverFile)
                }

                return DownloadFileResult(url: target, skipped: false,
                                          bytes: size, resumedFrom: resumedFrom)

            case .needsRestart(let why):
                // 服务器不接受 Range / 文件已变：清半成品从头来
                fputs("[DL] 需要从头下载: \(why)\n", stderr)
                try? FileManager.default.removeItem(at: part)
                try? FileManager.default.removeItem(at: metaURL)
                offset = 0
                meta = [:]
                if attempts >= 4 {
                    throw dlError("下载失败：\(why)")
                }
                continue

            case .expired(let code, let msg):
                if req.cancelToken?.isCancelled == true { throw Self.cancelledError() }
                guard refetchCount < 2, let refetch = req.refetchURL else {
                    throw dlError("下载链接已失效（HTTP \(code)\(msg.isEmpty ? "" : "：\(msg)")），"
                                  + "重新获取地址失败，已保留 \(Self.humanSize(offset)) 半成品")
                }
                refetchCount += 1
                fputs("[DL] 链接失效（HTTP \(code)），重新取址第 \(refetchCount) 次\n", stderr)
                do {
                    req.url = try await refetch()
                } catch {
                    throw dlError("下载链接已失效（HTTP \(code)），重新获取地址失败：\(error.localizedDescription)")
                }
                continue

            case .httpError(let code, let msg):
                if req.cancelToken?.isCancelled == true { throw Self.cancelledError() }
                throw dlError(Self.httpErrorMessage(code: code, msg: msg))
            }
        }
        } catch {
            // 真取消（不是暂停）→ 丢弃半成品；暂停则保留 .part 供续传
            let partBytes = Self.fileSize(part.path) ?? 0
            if let token = req.cancelToken, token.isCancelled, !token.preservesPartial {
                try? FileManager.default.removeItem(at: part)
                try? FileManager.default.removeItem(at: metaURL)
            } else if partBytes == 0 {
                // 一个字节都没下到 → 没有续传价值，别把空 .part 留在目录里
                try? FileManager.default.removeItem(at: part)
                try? FileManager.default.removeItem(at: metaURL)
            }
            throw error
        }
    }

    // MARK: - 单次尝试

    private func attemptDownload(url: String, part: URL, offset: inout Int64,
                                 etag: String?, lastModified: String?,
                                 extraHeaders: [String: String],
                                 cancelToken: DlCancelToken?,
                                 progress: ((DownloadProgress) -> Void)?,
                                 resumeFrom: Int64) async throws -> DlAttemptOutcome {
        guard let u = URL(string: url) else { throw dlError("无效地址") }
        var req = URLRequest(url: u)
        req.timeoutInterval = 60
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                         forHTTPHeaderField: "User-Agent")
        }
        if offset > 0 {
            req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
            if let etag { req.setValue(etag, forHTTPHeaderField: "If-Range") }
            else if let lastModified { req.setValue(lastModified, forHTTPHeaderField: "If-Range") }
        }

        let delegate = DlPartDelegate(partURL: part, startOffset: offset, progress: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        delegate.session = session
        let task = session.dataTask(with: req)
        let outcome = try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<DlAttemptOutcome, Error>) in
            delegate.cont = cont
            cancelToken?.bind(task)
            task.resume()
        }
        cancelToken?.unbind()
        offset = delegate.bytesWritten
        return outcome
    }

    // MARK: - 工具

    /// 取消时统一抛这个错误（队列据此把状态标成 cancelled 而不是 error）
    static func cancelledError() -> NSError {
        NSError(domain: "Download", code: -999,
                userInfo: [NSLocalizedDescriptionKey: "已取消下载"])
    }

    private func dlError(_ msg: String) -> NSError {
        NSError(domain: "Download", code: 9, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    private func checkCancelled(_ token: DlCancelToken?) throws {
        if token?.isCancelled == true { throw Self.cancelledError() }
    }

    /// 网络层错误 → 中文原因（别把 "The network connection was lost" 直接甩给用户）
    static func networkErrorMessage(_ error: Error, done: Int64) -> String {
        let ns = error as NSError
        let suffix = done > 0 ? "（已下载 \(humanSize(done))，已保留半成品，可点继续续传）" : ""
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return "下载超时：服务器长时间没有响应\(suffix)"
            case NSURLErrorNetworkConnectionLost:
                return "下载中断：网络连接断开\(suffix)"
            case NSURLErrorNotConnectedToInternet:
                return "下载失败：当前没有网络连接\(suffix)"
            case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost:
                return "下载失败：连不上下载服务器（域名或端口不可达）\(suffix)"
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
                return "下载失败：HTTPS 证书/加密连接失败\(suffix)"
            case NSURLErrorCancelled:
                return "已取消下载"
            default:
                return "下载失败：网络错误（\(ns.localizedDescription)）\(suffix)"
            }
        }
        return "下载失败：\(error.localizedDescription)\(suffix)"
    }

    /// HTTP 状态码 → 中文原因（按「下载」场景写清楚，不糊成一句「出问题了」）
    static func httpErrorMessage(code: Int, msg: String) -> String {
        let extra = msg.isEmpty ? "" : "（\(msg)）"
        switch code {
        case 401, 403:
            return "服务器拒绝下载（HTTP \(code)）：链接已过期或需要会员/vip 权限"
        case 404:
            return "下载地址不存在（HTTP 404）：链接可能已过期"
        case 410:
            return "下载地址已失效（HTTP 410）：需要重新获取"
        case 416:
            return "服务器不接受断点续传（HTTP 416），已重新开始"
        case 429:
            return "请求过于频繁（HTTP 429）：请稍后再试"
        case 500...599:
            return "音源服务器错误（HTTP \(code)）：暂时不可用"
        default:
            return "下载失败（HTTP \(code)）\(extra)"
        }
    }

    /// 这些地址必须保持 http：强行升级 https 会 404/连不上
    ///   · 各平台老 CDN（酷我/酷狗/网易云/咪咕）
    ///   · 本机 / 内网地址（本地 HTTP 服务器、用户自建音源、调试用；升级 https 必然 TLS 失败）
    private static func isPlainHTTPOnlyHost(_ url: String) -> Bool {
        if ProcessInfo.processInfo.environment["ANNIE_ALLOW_HTTP"] == "1" { return true }
        let hosts = ["kuwo.cn", "kugou.com", "music.163.com", "migu.cn", "qq.com",
                     "kwcdn", "kglh", "126.net", "bdstatic"]
        let lower = url.lowercased()
        if hosts.contains(where: { lower.contains($0) }) { return true }
        for local in ["127.0.0.1", "localhost", "0.0.0.0", "[::1]",
                      "192.168.", "10.", "172.16.", "172.17.", "172.18.", "172.19.",
                      "172.2", "172.30.", "172.31."] {
            if lower.hasPrefix("http://" + local) || lower.contains("//" + local) { return true }
        }
        return false
    }

    /// 按设置拼文件名主干
    static func composeBaseName(name: String, singer: String, format: String) -> String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = singer.trimmingCharacters(in: .whitespacesAndNewlines)
        var base: String
        switch format {
        case "name-artist":
            base = a.isEmpty ? n : "\(n) - \(a)"
        case "name":
            base = n
        default: // artist-name
            base = a.isEmpty ? n : "\(a) - \(n)"
        }
        base = base.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")).joined()
        base = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty ? "未命名" : base
    }

    private func sanitize(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
        return s.components(separatedBy: bad).joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 清掉同名（不限扩展名）的音频 / 歌词 / 封面，避免「歌名 (1).flac」这种副本。
    /// **不动 `.part` / `.part.json`**（断点续传靠它们）。
    private func cleanSameStem(in dir: URL, baseName: String, ext: String) {
        let fm = FileManager.default
        guard let all = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        for f in all {
            let url = dir.appendingPathComponent(f)
            let stem = url.deletingPathExtension().lastPathComponent
            let fext = url.pathExtension.lowercased()
            guard stem == baseName else { continue }
            if ["flac", "m4a", "mp3", "aac", "wav", "ape", "ogg", "dsf", "dff",
                "lrc", "jpg", "jpeg", "png"].contains(fext) {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// 兼容旧逻辑：返回目标路径并清理同名文件
    private func uniqueURL(baseName: String, ext: String) -> URL {
        let target = dir.appendingPathComponent("\(baseName).\(ext)")
        cleanSameStem(in: dir, baseName: baseName, ext: ext)
        return target
    }

    static func fileSize(_ path: String) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64
    }

    static func humanSize(_ bytes: Int64) -> String {
        if bytes >= 1_048_576 { return String(format: "%.1f MB", Double(bytes) / 1_048_576.0) }
        if bytes >= 1024 { return String(format: "%.0f KB", Double(bytes) / 1024.0) }
        return "\(bytes) 字节"
    }

    // MARK: - .part 元数据（断点续传校验用）

    static func loadPartMeta(_ url: URL) -> [String: Any] {
        guard let d = try? Data(contentsOf: url),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
        return o
    }

    static func savePartMeta(_ url: URL, _ obj: [String: Any]) {
        guard !obj.isEmpty,
              let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? d.write(to: url)
    }

    // MARK: - 歌词编码

    /// 写旁挂歌词。encoding: "utf8" / "gbk"。
    /// - Returns: 失败原因（nil = 成功）
    @discardableResult
    static func writeLRC(_ text: String, to url: URL, encoding: String) -> String? {
        let enc = encoding.lowercased()
        if enc == "gbk" || enc == "gb2312" || enc == "gb18030" {
            let gbk = CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
            if let data = text.data(using: String.Encoding(rawValue: gbk)) {
                do { try data.write(to: url, options: .atomic); return nil }
                catch { return "写入失败：\(error.localizedDescription)" }
            }
            // 有 GBK 编不了的字符（生僻字/emoji）→ 不静默存成乱码，退回 UTF-8
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                return "歌词含 GBK 无法表示的字符，已改存 UTF-8"
            } catch { return "写入失败：\(error.localizedDescription)" }
        }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return nil
        } catch {
            return "写入失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 封面

    /// 下载封面数据（酷我 / 酷狗 CDN 要 UA & Referer）
    static func fetchCover(_ urlStr: String, referer: String? = nil,
                           timeout: TimeInterval = 20) async -> Data? {
        guard let u = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: u)
        req.timeoutInterval = timeout
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                     + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        guard let (d, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, http.statusCode == 200, d.count > 1000 else {
            return nil
        }
        return d
    }

    // MARK: - 文件头

    /// 共享版文件头嗅探（iOS 也能用；macOS 的 TagWriter 复用同一套判断）
    static func sniffHeader(path: String) -> String {
        guard let fh = FileHandle(forReadingAtPath: path) else { return "unreadable" }
        defer { try? fh.close() }
        let head = (try? fh.read(upToCount: 32)) ?? Data()
        guard head.count >= 4 else { return "empty" }
        func ascii(_ r: Range<Int>) -> String {
            guard head.count >= r.upperBound else { return "" }
            return String(data: head.subdata(in: r), encoding: .ascii) ?? ""
        }
        let b = [UInt8](head)
        if b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, b[3] == 0x43 { return "flac" }
        if b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return "mp3" }
        if b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 {
            return (b[1] & 0xF6) == 0xF0 ? "aac" : "mp3"
        }
        if ascii(4..<8) == "ftyp" { return "m4a" }
        if ascii(0..<4) == "RIFF" { return "wav" }
        if ascii(0..<4) == "FORM" { return "aiff" }
        if ascii(0..<4) == "MAC " { return "ape" }
        if ascii(0..<4) == "OggS" { return "ogg" }
        if ascii(0..<4) == "wvpk" { return "wv" }
        if ascii(0..<4) == "DSD " { return "dsf" }
        if ascii(0..<4) == "FRM8" { return "dff" }
        let text = String(data: head, encoding: .utf8) ?? ""
        if text.hasPrefix("<!") || text.lowercased().hasPrefix("<html") { return "html" }
        if text.hasPrefix("{") || text.hasPrefix("[") { return "json" }
        return "unknown"
    }

    /// 校验「扩展名 ↔ 文件头」
    /// - Returns: nil 通过；否则中文原因
    static func headerValidationFailure(path: String, expectedExt: String) -> String? {
        let ext = expectedExt.lowercased()
        let s = sniffHeader(path: path)
        switch s {
        case "html": return "文件头校验失败：下载到的不是音频，而是一个网页（链接多半已过期或需要会员）"
        case "json": return "文件头校验失败：下载到的不是音频，而是接口返回的 JSON"
        case "empty": return "文件头校验失败：文件为空"
        case "unreadable": return "文件头校验失败：文件无法读取"
        case "unknown": return "文件头校验失败：无法识别的数据（不是已知音频格式）"
        default: break
        }
        let group: [String: Set<String>] = [
            "flac": ["flac"],
            "mp3": ["mp3", "aac"],
            "m4a": ["m4a"], "mp4": ["m4a"], "aac": ["aac", "mp3"],
            "wav": ["wav"], "aiff": ["aiff"], "aif": ["aiff"],
            "ape": ["ape"], "ogg": ["ogg"], "opus": ["ogg"],
            "wv": ["wv"], "dsf": ["dsf"], "dff": ["dff"],
        ]
        if let allowed = group[ext], !allowed.contains(s) {
            return "文件头校验失败：扩展名是 .\(ext)，实际是 \(s.uppercased()) 数据"
        }
        return nil
    }
}

/// 下载进度采集器 + 流式写盘（2026-11-16 重写）
///
/// 为什么不用 downloadTask 的 task.progress：
///   真机（iOS 18）实测 KVO 一次都不回调，导致进度条 / MB 永远不动。
/// 为什么不再攒在内存里：
///   之前 `data.append(chunk)` + 下载完再落盘，App 退出/断网就全丢，也做不了续传。
///   现在每收到一块就 append 到 `.part`，进度 = 已有偏移 + 本次写入字节。
final class DlPartDelegate: NSObject, URLSessionDataDelegate {
    var cont: CheckedContinuation<DlAttemptOutcome, Error>?
    var session: URLSession?
    private let partURL: URL
    private(set) var bytesWritten: Int64
    private var handle: FileHandle?
    private let progress: ((DownloadProgress) -> Void)?
    private var expected: Int64 = 0
    private var lastReport = Date.distantPast
    private let lock = NSLock()
    private var totalFromRange: Int64 = 0

    init(partURL: URL, startOffset: Int64, progress: ((DownloadProgress) -> Void)?) {
        self.partURL = partURL
        self.bytesWritten = startOffset
        self.progress = progress
        super.init()
        let fm = FileManager.default
        if !fm.fileExists(atPath: partURL.path) {
            fm.createFile(atPath: partURL.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: partURL)
        _ = try? handle?.seekToEnd()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finish(.failure(NSError(domain: "Download", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "非 HTTP 响应"])))
            return
        }
        let code = http.statusCode
        if code == 206 {
            // 解析 Content-Range: bytes 1234-5678/9999
            var start: Int64 = -1
            var total: Int64 = 0
            if let cr = http.value(forHTTPHeaderField: "Content-Range") {
                let parts = cr.replacingOccurrences(of: "bytes ", with: "").split(separator: "/")
                if let range = parts.first {
                    let se = range.split(separator: "-")
                    if let s0 = se.first, let v = Int64(s0) { start = v }
                }
                if parts.count > 1, let t = Int64(parts[1]) { total = t }
            }
            if start >= 0, start != bytesWritten {
                finishOutcome(.needsRestart("服务器返回的续传起点 \(start) 与本地已有 \(bytesWritten) 不一致"))
                completionHandler(.cancel)
                return
            }
            totalFromRange = total
            expected = total
            completionHandler(.allow)
            return
        }
        if code == 200 {
            // 服务器忽略了 Range：从 0 重写，避免把整文件追加到半成品后面
            if bytesWritten > 0 {
                try? handle?.truncate(atOffset: 0)
                try? handle?.seek(toOffset: 0)
                bytesWritten = 0
                fputs("[DL] 服务器不支持范围续传，从头写\n", stderr)
            }
            expected = max(0, response.expectedContentLength)
            completionHandler(.allow)
            return
        }
        if code == 416 {
            finishOutcome(.needsRestart("HTTP 416：服务器不接受断点续传"))
            completionHandler(.cancel)
            return
        }
        if code == 401 || code == 403 || code == 404 || code == 410 || code == 451 {
            finishOutcome(.expired(code, ""))
            completionHandler(.cancel)
            return
        }
        finishOutcome(.httpError(code, ""))
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard let handle else {
            finish(.failure(NSError(domain: "Download", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "无法写入临时文件"])))
            return
        }
        do {
            try handle.write(contentsOf: chunk)
        } catch {
            finish(.failure(NSError(domain: "Download", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "写入失败：\(error.localizedDescription)"])))
            return
        }
        bytesWritten += Int64(chunk.count)
        let now = Date()
        guard now.timeIntervalSince(lastReport) > 0.2 else { return }
        lastReport = now
        let total = expected > 0 ? expected : totalFromRange
        progress?(DownloadProgress(received: bytesWritten,
                                   total: max(0, total),
                                   percent: total > 0 ? Int(min(100, Double(bytesWritten) / Double(total) * 100)) : 0))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        if let error {
            if (error as NSError).code == NSURLErrorCancelled {
                finish(.failure(DownloadManager.cancelledError()))
            } else {
                finish(.failure(error))
            }
            return
        }
        // 完成时把总大小定下来（拿不到就是已有字节数）
        let total = expected > 0 ? expected : max(bytesWritten, totalFromRange)
        progress?(DownloadProgress(received: bytesWritten,
                                   total: max(total, bytesWritten),
                                   percent: 100))
        let etag = (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
        let lm = (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Last-Modified")
        finishOutcome(.completed(total: total, etag: etag, lastModified: lm))
    }

    // MARK: - 收尾

    private func finishOutcome(_ o: DlAttemptOutcome) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        guard let c else { return }
        session?.finishTasksAndInvalidate()
        session = nil
        c.resume(returning: o)
    }

    private func finish(_ result: Result<DlAttemptOutcome, Error>) {
        lock.lock()
        let c = cont
        cont = nil
        lock.unlock()
        guard let c else { return }
        session?.finishTasksAndInvalidate()
        session = nil
        switch result {
        case .success(let o): c.resume(returning: o)
        case .failure(let e): c.resume(throwing: e)
        }
    }
}
