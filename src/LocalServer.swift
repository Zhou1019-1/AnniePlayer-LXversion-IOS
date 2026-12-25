// 本地 HTTP 服务器 —— 给 WKWebView 提供 http:// 协议
//
// 为什么需要（2026-10-21）：
//   WKWebView 用 loadFileURL 加载本地文件时，file:// 协议下
//   ES module 的 import 会被 CORS 拦截（"Importing a module script failed"），
//   而洛雪 SDK 是纯 ESM 模块。
//   解法：起一个本地 HTTP 服务，让页面通过 http://127.0.0.1:PORT 访问，
//       ES module 就能正常加载了。

import Foundation
import Network

final class LocalServer {
    static let shared = LocalServer()
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private var rootDir: URL!

    private init() {}

    /// 启动服务器，返回端口号
    func start(rootDir: URL) throws -> UInt16 {
        self.rootDir = rootDir
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        // ⚠️ 2026-11-13 修「设置重启后全部不生效」：
        //   页面 origin 是 http://127.0.0.1:PORT，而 localStorage 是按 origin 隔离的。
        //   以前用 .any（每次启动随机端口）→ 每次都是新 origin → 主题/音质/播放模式/歌词校准
        //   全部写进了上次那个 origin 的存储里，重启自然读不到。
        //   改成**固定端口**；只有端口被占（极少，比如旧进程还没退干净）才回落到随机端口。
        if let fixed = NWEndpoint.Port(rawValue: 52718), let p = try? bind(params: params, on: fixed) {
            port = p
            return p
        }
        let p = try bind(params: params, on: .any)
        port = p
        return p
    }

    /// 在指定端口上起监听，成功返回实际端口；失败抛错
    private func bind(params: NWParameters, on endpoint: NWEndpoint.Port) throws -> UInt16 {
        let l = try NWListener(using: params, on: endpoint)
        listener = l
        let sem = DispatchSemaphore(value: 0)
        var assigned: UInt16 = 0
        l.stateUpdateHandler = { state in
            if case .ready = state {
                if let p = l.port { assigned = p.rawValue }
                sem.signal()
            } else if case .failed = state {
                sem.signal()
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        l.start(queue: .global())
        _ = sem.wait(timeout: .now() + 3)
        guard assigned > 0 else {
            l.cancel()
            throw NSError(domain: "LocalServer", code: 1)
        }
        return assigned
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global())
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, !data.isEmpty else { conn.cancel(); return }
            let req = String(data: data, encoding: .utf8) ?? ""
            // 解析第一行：GET /path HTTP/1.1
            let first = req.split(separator: "\r\n").first.map(String.init) ?? ""
            let parts = first.split(separator: " ")
            guard parts.count >= 2 else { conn.cancel(); return }
            let method = String(parts[0])
            let rawPath = String(parts[1])
            let path = rawPath.split(separator: "?").first.map(String.init) ?? rawPath
            let query = Self.parseQuery(rawPath)

            // 手机遥控（2026-11-16）：/remote 页面 + /remote/api/*
            #if os(macOS)
            if RemoteControl.shared.canHandle(rawPath) {
                RemoteControl.shared.handle(method: method, path: path, query: query,
                                            clientHost: Self.clientHost(conn), conn: conn)
                return
            }
            #elseif os(iOS)
            if V1RemoteServer.shared.canHandle(rawPath) {
                V1RemoteServer.shared.handle(method: method, path: path, query: query,
                                             clientHost: Self.clientHost(conn), conn: conn)
                return
            }
            #endif
            if path == "/__test/eval" || path.hasPrefix("/__test/") {
                if ProcessInfo.processInfo.environment["ANNIE_TEST"] == "1" {
                    self.handleTestRoute(String(rawPath), on: conn)
                    return
                }
            }
            var filePath = path
            if filePath == "/" { filePath = "/index.html" }
            let fileURL = self.rootDir.appendingPathComponent(String(filePath.dropFirst()))
            self.sendFile(fileURL, on: conn)
        }
    }

    // MARK: - 请求解析 / 响应（RemoteControl 也用）

    /// ?a=1&b=2 → [a:1, b:2]（URL 解码）
    static func parseQuery(_ raw: String) -> [String: String] {
        var out: [String: String] = [:]
        guard let qIdx = raw.firstIndex(of: "?") else { return out }
        let query = String(raw[raw.index(after: qIdx)...])
        for kv in query.split(separator: "&") {
            let p = kv.split(separator: "=", maxSplits: 1)
            guard p.count >= 1 else { continue }
            let k = String(p[0]).removingPercentEncoding ?? String(p[0])
            let v = p.count == 2 ? (String(p[1]).removingPercentEncoding ?? String(p[1])) : ""
            out[k] = v
        }
        return out
    }

    /// 从连接端点取客户端 IP（NWConnection 的 endpoint 是远端，形如 192.168.1.5:52344 / [::1]:52344）
    static func clientHost(_ conn: NWConnection) -> String {
        let s = String(describing: conn.endpoint)
        if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
            return String(s[s.index(after: s.startIndex)..<close])
        }
        if let r = s.range(of: ":", options: .backwards) {
            return String(s[..<r.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        }
        return s
    }

    /// 通用 HTTP 响应（RemoteControl 复用；CORS + 禁缓存）
    func sendHTTP(status: Int, contentType: String, body: Data,
                  extraHeaders: [String: String] = [:], on conn: NWConnection) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        case 500: reason = "Internal Server Error"
        default: reason = "OK"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Cache-Control: no-store, no-cache, must-revalidate\r\n"
        head += "Pragma: no-cache\r\n"
        head += "Connection: close\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    /// JSON 响应（失败也不会静默：调用方自己带上 ok/reason）
    func respondJSON(_ obj: Any, on conn: NWConnection, status: Int = 200) {
        let data: Data
        if JSONSerialization.isValidJSONObject(obj),
           let d = try? JSONSerialization.data(withJSONObject: obj) {
            data = d
        } else {
            data = Data("{\"ok\":false,\"reason\":\"响应编码失败\"}".utf8)
        }
        sendHTTP(status: status, contentType: "application/json; charset=utf-8", body: data, on: conn)
    }

    // MARK: 自动化验证（仅 ANNIE_TEST=1）

    private func handleTestRoute(_ rawPath: String, on conn: NWConnection) {
        let comps = rawPath.split(separator: "/")
        // /__test/engine?play=<path>  或  /__test/eval?js=<urlencoded>
        guard comps.count >= 2 else { respond("bad", on: conn); return }
        let route = String(comps[1]).components(separatedBy: "?").first ?? ""
        let query = rawPath.components(separatedBy: "?").dropFirst().joined(separator: "?")
        var params: [String: String] = [:]
        for kv in query.split(separator: "&") {
            let p = kv.split(separator: "=", maxSplits: 1)
            if p.count == 2 {
                params[String(p[0])] = String(p[1]).removingPercentEncoding ?? String(p[1])
            }
        }
        switch route {
        case "engine":
            let cmd = params["cmd"] ?? "state"
            let path = params["play"] ?? ""
            Task {
                if cmd == "play", !path.isEmpty {
                    _ = await AudioEngine.shared.handle(args: ["play", ["path": path]])
                } else if cmd != "state" {
                    var d: [String: Any] = [:]
                    if let j = params["json"], let data = j.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        d = obj
                    }
                    _ = await AudioEngine.shared.handle(args: [cmd, d])
                }
                let st = await AudioEngine.shared.handle(args: ["state"])
                self.respond(jsonString(st), on: conn)
            }
        case "eval":
            let js = params["js"] ?? ""
            DispatchQueue.main.async {
                Bridge.shared.webView?.evaluateJavaScript(js) { r, e in
                    self.respond(e.map { "ERR: \($0.localizedDescription)" } ?? String(describing: r ?? "nil"), on: conn)
                }
            }
        default:
            respond("bad-route", on: conn)
        }
    }

    private func jsonString(_ v: Any?) -> String {
        guard let v, JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v) else { return "null" }
        return String(data: d, encoding: .utf8) ?? "null"
    }

    private func respond(_ text: String, on conn: NWConnection) {
        let body = Data(text.utf8)
        var head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8); out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendFile(_ url: URL, on conn: NWConnection) {
        guard let body = try? Data(contentsOf: url) else {
            let msg = "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found"
            conn.send(content: Data(msg.utf8), completion: .contentProcessed { _ in conn.cancel() })
            return
        }
        let mime = Self.mimeType(for: url.pathExtension)
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: \(mime)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Cache-Control: no-store, no-cache, must-revalidate\r\n"
        head += "Pragma: no-cache\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs":   return "text/javascript; charset=utf-8"
        case "css":         return "text/css; charset=utf-8"
        case "json":        return "application/json; charset=utf-8"
        case "png":         return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "svg":         return "image/svg+xml"
        case "woff", "woff2": return "font/woff2"
        case "wasm":        return "application/wasm"
        case "bin", "dat":  return "application/octet-stream"
        case "mp3":         return "audio/mpeg"
        case "m4a":         return "audio/mp4"
        default:            return "application/octet-stream"
        }
    }
}
