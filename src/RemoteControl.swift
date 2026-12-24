// 手机遥控（局域网）—— /remote 页面 + 配对码 + 播放/进度/音量/歌词/曲库点播
//
// 2026-11-16 新增（Windows 版「手机遥控」的 macOS/iOS 移植）。
//
// 设计：
//   · LocalServer 已经跑在固定端口（52718）上，这里只挂 `/remote` 路由，不另起服务。
//   · 状态来源优先级：
//       ① 网页 remote.js 每 700ms 调 remotePushState（需 Bridge 转发，Lead 合并后生效）；
//       ② 3 秒内没收到 push → 自己从 webview 拉一份同形状快照（兜底，保证总能遥控）。
//   · 指令：playpause/seek/volume 直接走 AudioEngine；next/prev/mode/playpath
//     通过注入层 `__emit_onRemoteCmd` 交给网页（播放队列在网页里），失败明确回中文原因。
//   · 安全：只接受私有网段客户端；API 必须带配对码；页面本身不含任何文件系统能力。
//   · 不做静默失败：未开启/未配对/命令未知/曲库没这首，HTTP 都回 {ok:false,reason:"中文"}。

import Foundation
import Network

final class RemoteControl {
    static let shared = RemoteControl()

    private let key = "annie.remote"
    private let lock = NSLock()
    private let ud = UserDefaults.standard

    // 网页推送来的最新状态 / 曲库
    private var state: [String: Any] = [:]
    private var lib: [[String: Any]] = []
    private var lastPushAt = Date.distantPast
    private var lastCoverPath = ""
    private var lastCover = ""

    private var pollTimer: Timer?
    private var polling = false
    private var lastPolledAt = Date.distantPast

    private init() {}

    // MARK: - 配置

    private var conf: [String: Any] {
        ud.dictionary(forKey: key) ?? [:]
    }

    var enabled: Bool {
        (conf["enabled"] as? Bool) ?? false
    }

    /// 配对码（6 位）。第一次访问时生成并落盘，之后保持不变。
    var code: String {
        lock.lock(); defer { lock.unlock() }
        if let c = conf["code"] as? String, c.count >= 4 { return c }
        let c = String(format: "%06d", Int.random(in: 0...999_999))
        var d = conf; d["code"] = c
        ud.set(d, forKey: key)
        return c
    }

    /// 监听是否真的起来了（LocalServer.start 失败时 port=0）
    var running: Bool { LocalServer.shared.port != 0 }

    /// 给设置页的信息（Lead 要求 url/urls/available，frontend-ux 要 addrs，这里两个都给）
    func info() -> [String: Any] {
        let p = Int(LocalServer.shared.port)
        let urls = Self.lanAddresses().map { "http://\($0):\(p)/remote" }
        var out: [String: Any] = [
            "ok": true,
            "enabled": enabled,
            "code": code,
            "port": p,
            "running": running,
            "url": urls.first ?? "http://127.0.0.1:\(p)/remote",
            "urls": urls,
            "addrs": urls,
            "available": running,
            "keys": ["space", "left", "right", "up", "down"],
        ]
        if !running {
            out["reason"] = "本地服务没起来（端口 52718 可能被占用，或系统禁止监听），遥控页暂时打不开"
        }
        return out
    }

    func setEnabled(_ on: Bool) -> [String: Any] {
        var d = conf
        d["enabled"] = on
        if (d["code"] as? String)?.isEmpty != false {
            d["code"] = String(format: "%06d", Int.random(in: 0...999_999))
        }
        ud.set(d, forKey: key)
        if on {
            startPolling()
            fputs("[REMOTE] 已开启，配对码 \(d["code"] as? String ?? "?")，"
                  + "地址 \(Self.lanAddresses().first.map { "http://\($0):\(LocalServer.shared.port)/remote" } ?? "无局域网地址")\n",
                  stderr)
        } else {
            stopPolling()
            fputs("[REMOTE] 已关闭\n", stderr)
        }
        return info()
    }

    func regenCode() -> [String: Any] {
        var d = conf
        d["code"] = String(format: "%06d", Int.random(in: 0...999_999))
        ud.set(d, forKey: key)
        fputs("[REMOTE] 配对码已重置\n", stderr)
        return info()
    }

    /// App 启动时调用（getLibrary 首次）——上次是开着的就恢复
    func startIfNeeded() {
        guard enabled else { return }
        startPolling()
        fputs("[REMOTE] 启动恢复：遥控开，端口 \(LocalServer.shared.port)\n", stderr)
    }

    // MARK: - 局域网地址

    static func lanAddresses() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            if (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
               let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let r = getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host,
                                    socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                if r == 0 {
                    let ip = String(cString: host)
                    // 只取真正的局域网网段（跳过 169.254 自分配地址）
                    if ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("172.")
                        || ip.hasPrefix("127.") {
                        if !ip.hasPrefix("169.254.") { out.append(ip) }
                    }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        // 过滤 172.x 里不在 16–31 的地址
        out = out.filter { ip in
            guard ip.hasPrefix("172.") else { return true }
            let parts = ip.split(separator: ".")
            guard parts.count >= 2, let second = Int(parts[1]) else { return false }
            return (16...31).contains(second)
        }
        return Array(Set(out)).sorted()
    }

    private func isLANClient(_ host: String) -> Bool {
        var h = host.trimmingCharacters(in: .whitespaces)
        if h.hasPrefix("["), let close = h.firstIndex(of: "]") {
            h = String(h[h.index(after: h.startIndex)..<close])
        }
        if h.contains(":") {   // IPv4-mapped IPv6（::ffff:192.168.x.x）
            if let r = h.range(of: "ffff:", options: .caseInsensitive) {
                h = String(h[r.upperBound...])
            } else if let r = h.range(of: ":", options: .backwards) {
                h = String(h[..<r.lowerBound])
            }
        }
        if h == "localhost" || h == "::1" || h.hasPrefix("127.") { return true }
        if h.hasPrefix("10.") || h.hasPrefix("192.168.") || h.hasPrefix("169.254.") { return true }
        if h.hasPrefix("172.") {
            let parts = h.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]) { return (16...31).contains(second) }
        }
        return false
    }

    // MARK: - 状态推送（网页 remote.js 每 700ms）/ 兜底轮询

    func pushState(_ d: [String: Any]) {
        guard enabled else { return }
        lock.lock()
        state = d
        lastPushAt = Date()
        if let p = d["path"] as? String, p != lastCoverPath {
            lastCoverPath = p
            lastCover = (d["cover"] as? String) ?? ""
        }
        lock.unlock()
    }

    func pushLib(_ rows: [[String: Any]]) {
        guard enabled else { return }
        lock.lock(); lib = rows; lock.unlock()
    }

    private func startPolling() {
        guard !polling else { return }
        polling = true
        DispatchQueue.main.async { [weak self] in
            self?.pollTimer?.invalidate()
            self?.pollTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: true) { _ in
                self?.pollOnce()
            }
        }
    }

    private func stopPolling() {
        polling = false
        DispatchQueue.main.async { [weak self] in
            self?.pollTimer?.invalidate(); self?.pollTimer = nil
        }
    }

    /// 兜底：网页不推（Bridge 还没接）时，自己从 webview 拉
    private func pollOnce() {
        guard enabled else { return }
        lock.lock()
        let fresh = Date().timeIntervalSince(lastPushAt) < 3
        lock.unlock()
        if fresh { return }
        guard Date().timeIntervalSince(lastPolledAt) > 0.8 else { return }
        lastPolledAt = Date()
        #if os(macOS) || os(iOS)
        DispatchQueue.main.async {
            Bridge.shared.webView?.evaluateJavaScript(Self.snapshotJS) { r, e in
                guard e == nil, let s = r as? String, let d = s.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
                else { return }
                self.pushState(obj)
            }
        }
        #endif
    }

    /// 和 remote.js 的 snapshot() 同形状（字段名一致）
    static let snapshotJS = #"""
    (function(){try{
      var st=(typeof state!=='undefined'&&state)?state:(window.state||{});
      var AM=window.__annieAMInternal||{}; var S=AM.S||{};
      var t=st.queue&&st.queue[st.index];
      var m=(t&&t.path&&S.meta)?S.meta[t.path]:null;
      var ok=m&&!m.fail;
      var p=(t&&t.path)||'';
      var nm=p?String(p).split(/[\\/]/).pop():'';
      if(nm){nm=nm.replace(/\.[^.]+$/,'');}
      var cover=(ok&&m.cover)||(t&&t.cover)||'';
      window.__rcFor=window.__rcFor||null; window.__rcCache=window.__rcCache||'';
      if(p!==window.__rcFor){window.__rcFor=p; window.__rcCache=cover;}
      var vol=1;
      try{ if(AM.R&&AM.R.vol) vol=(+AM.R.vol.value)/100; else {var el=document.querySelector('#volume'); if(el) vol=(+el.value)/100;} }catch(e){}
      var lines=[];
      try{ if(S.lyrLines&&S.lyrLines.length){ for(var i=0;i<S.lyrLines.length;i++){var l=S.lyrLines[i]||{}; lines.push({t:l.t,txt:l.txt||l.text||''});} } }catch(e){}
      var mode=null;
      try{ if(window.anniePlayMode){var mi=window.anniePlayMode.info(); if(mi) mode={id:mi.id,icon:mi.icon,label:mi.label};} }catch(e){}
      return JSON.stringify({playing:!!st.playing,title:(ok&&m.title)||(t&&t.title)||nm,
        artist:(ok&&m.artist)||(t&&t.artist)||'',album:(ok&&m.album)||(t&&t.album)||'',
        cover:window.__rcCache,duration:st.duration||0,position:st.position||0,volume:vol,
        mode:mode,lyric:{lines:lines,cur:(S.lyrCur!=null?S.lyrCur:-1)},path:p});
    }catch(e){return '{}'}})()
    """#

    /// 给 /remote/api/state 用
    func currentState() -> [String: Any] {
        lock.lock()
        var s = state
        if (s["cover"] as? String)?.isEmpty != false, !lastCover.isEmpty { s["cover"] = lastCover }
        lock.unlock()
        if s.isEmpty { s = ["playing": false, "position": 0, "duration": 0, "volume": 1] }
        // 网页快照在「手机点歌」路径上可能还没把 playing 置 true；以引擎真实状态兜底，
        // 否则手机页会显示暂停、playpause 还会误报「没有正在播放的歌曲」。
        let eng = engineStatusSnapshot()
        if let d = eng["duration"] as? Double, d > 0 {
            if let p = eng["playing"] as? Bool { s["playing"] = p }
            if let pos = eng["position"] as? Double { s["position"] = pos }
            s["duration"] = d
            if let path = eng["path"] as? String, !path.isEmpty { s["path"] = path }
        }
        return s
    }

    /// AudioEngine 是 @MainActor；HTTP 线程过来要走主线程，主线程上直接读（避免 sync 死锁）。
    private func engineStatusSnapshot() -> [String: Any] {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { AudioEngine.shared.statusDict }
        }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { AudioEngine.shared.statusDict } }
    }

    // MARK: - 指令

    /// 统一命令入口（手机页 / 全局快捷键共用）
    /// - Returns: {ok} 或 {ok:false, reason:"中文"}
    func command(_ cmd: String, value: Any?) async -> [String: Any] {
        switch cmd {
        case "playpause":
            let cur = currentState()
            let playing = (cur["playing"] as? Bool) ?? false
            let path = (cur["path"] as? String) ?? ""
            // 电脑上没选歌时别假装成功（否则手机页按了没反应、还以为坏了）
            if !playing && path.isEmpty {
                return ["ok": false, "reason": "电脑上还没有正在播放的歌曲，请先在电脑端选一首"]
            }
            _ = await AudioEngine.shared.handle(args: [playing ? "pause" : "resume"])
            try? await Task.sleep(nanoseconds: 200_000_000)
            let after = await AudioEngine.shared.handle(args: ["state"]) as? [String: Any]
            let nowPlaying = (after?["playing"] as? Bool) ?? !playing
            return ["ok": true, "playing": nowPlaying]

        case "seek":
            let sec = (value as? Double) ?? Double((value as? Int) ?? 0)
            guard sec.isFinite, sec >= 0 else { return ["ok": false, "reason": "进度参数不对"] }
            _ = await AudioEngine.shared.handle(args: ["seek", ["seconds": sec]])
            return ["ok": true]

        case "volume":
            var v = (value as? Double) ?? Double((value as? Int) ?? -1)
            if v < 0 { return ["ok": false, "reason": "音量参数不对"] }
            v = min(1, max(0, v))
            _ = await AudioEngine.shared.handle(args: ["volume", ["volume": v]])
            // 同步网页音量条（否则界面上的音量会跟实际不一致）
            let pct = Int((v * 100).rounded())
            emitJS("try{var a=window.__annieAMInternal||{};if(a.R&&a.R.vol)a.R.vol.value=\(pct);}catch(e){}"
                   + "try{var el=document.querySelector('#volume');if(el){el.value=\(pct);"
                   + "el.dispatchEvent(new Event('input',{bubbles:true}));}}catch(e){}", nil)
            return ["ok": true, "volume": v]

        case "next", "prev", "mode":
            return emitRemoteCmd(["cmd": cmd], needWeb: true)

        case "playpath":
            guard let p = value as? String, !p.isEmpty else {
                return ["ok": false, "reason": "缺少曲目路径"]
            }
            guard FileManager.default.fileExists(atPath: p)
                || LibraryStore.shared.track(path: p) != nil else {
                return ["ok": false, "reason": "曲库里没有这首（文件可能已被移走）"]
            }
            return emitRemoteCmd(["cmd": "playpath", "value": p], needWeb: true)

        default:
            return ["ok": false, "reason": "未知指令：\(cmd)"]
        }
    }

    /// 通过注入层把命令交给网页（队列/播放模式都在网页侧）
    private func emitRemoteCmd(_ payload: [String: Any], needWeb: Bool) -> [String: Any] {
        guard let d = try? JSONSerialization.data(withJSONObject: payload),
              let js = String(data: d, encoding: .utf8) else {
            return ["ok": false, "reason": "指令编码失败"]
        }
        #if os(macOS) || os(iOS)
        guard Bridge.shared.webView != nil else {
            return ["ok": false, "reason": "播放界面还没加载好，请稍后再试"]
        }
        var err: String?
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            Bridge.shared.webView?.evaluateJavaScript(
                "try{window.mine&&window.mine.__emit_onRemoteCmd&&window.mine.__emit_onRemoteCmd(\(js));}catch(e){}"
            ) { _, e in
                if let e { err = e.localizedDescription }
                sem.signal()
            }
        }
        _ = sem.wait(timeout: .now() + 2)
        if let err { return ["ok": false, "reason": "命令没送到界面：\(err)"] }
        return ["ok": true]
        #else
        return ["ok": false, "reason": "当前平台不支持"]
        #endif
    }

    private func emitJS(_ code: String, _ done: (() -> Void)?) {
        DispatchQueue.main.async {
            Bridge.shared.webView?.evaluateJavaScript(code) { _, _ in done?() }
        }
    }

    // MARK: - HTTP 路由（由 LocalServer 调用）

    func canHandle(_ path: String) -> Bool {
        path == "/remote" || path.hasPrefix("/remote/") || path.hasPrefix("/remote?")
    }

    func handle(method: String, path: String, query: [String: String],
                clientHost: String, conn: NWConnection) {
        // 仅局域网
        guard isLANClient(clientHost) else {
            LocalServer.shared.sendHTTP(status: 403, contentType: "text/plain; charset=utf-8",
                                        body: Data("仅限局域网访问".utf8), on: conn)
            return
        }
        let route = path.split(separator: "?").first.map(String.init) ?? path
        switch route {
        case "/remote", "/remote/", "/remote/index.html":
            LocalServer.shared.sendHTTP(status: 200, contentType: "text/html; charset=utf-8",
                                        body: Data(Self.pageHTML.utf8), on: conn)
            return
        default:
            break
        }

        guard route.hasPrefix("/remote/api/") else {
            LocalServer.shared.sendHTTP(status: 404, contentType: "text/plain; charset=utf-8",
                                        body: Data("Not Found".utf8), on: conn)
            return
        }
        let api = String(route.dropFirst("/remote/api/".count))

        guard enabled else {
            LocalServer.shared.respondJSON(["ok": false, "reason": "手机遥控未开启（请在电脑端 设置 → 手机遥控 打开）"], on: conn)
            return
        }
        guard let c = query["code"], c == code else {
            LocalServer.shared.respondJSON(["ok": false, "needPair": true, "reason": "配对码不对"], on: conn)
            return
        }

        switch api {
        case "state":
            LocalServer.shared.respondJSON(["ok": true, "state": currentState()], on: conn)

        case "lib":
            let q = (query["q"] ?? "").lowercased()
            var rows = libraryRows()
            if !q.isEmpty {
                rows = rows.filter {
                    let t = (($0["title"] as? String) ?? "").lowercased()
                    let a = (($0["artist"] as? String) ?? "").lowercased()
                    let al = (($0["album"] as? String) ?? "").lowercased()
                    return t.contains(q) || a.contains(q) || al.contains(q)
                }
            }
            let off = max(0, Int(query["offset"] ?? "") ?? 0)
            let limit = min(300, max(1, Int(query["limit"] ?? "") ?? 100))
            let page = Array(rows.dropFirst(off).prefix(limit))
            LocalServer.shared.respondJSON(["ok": true, "total": rows.count, "items": page], on: conn)

        case "cmd":
            let cmd = query["cmd"] ?? ""
            var value: Any? = query["value"]
            if cmd == "seek" || cmd == "volume" {
                if let s = value as? String, let n = Double(s) { value = n }
            }
            Task {
                let r = await self.command(cmd, value: value)
                var out = r
                out["ok"] = r["ok"] ?? false
                LocalServer.shared.respondJSON(out, on: conn)
            }

        case "ping":
            LocalServer.shared.respondJSON(["ok": true, "enabled": enabled, "port": Int(LocalServer.shared.port)], on: conn)

        default:
            LocalServer.shared.respondJSON(["ok": false, "reason": "未知接口：\(api)"], on: conn)
        }
    }

    /// 曲库（本地索引）给手机点播用；标题/艺人优先取库里的，空则用文件名
    private func libraryRows() -> [[String: Any]] {
        lock.lock(); let pushed = lib; lock.unlock()
        if !pushed.isEmpty { return pushed }
        let tracks = (LibraryStore.shared.librarySnapshot()["tracks"] as? [[String: Any]]) ?? []
        return tracks.compactMap { t in
            guard let p = t["path"] as? String, !p.isEmpty else { return nil }
            if (t["missing"] as? Bool) == true { return nil }
            var title = (t["title"] as? String) ?? ""
            if title.isEmpty { title = ((p as NSString).lastPathComponent as NSString).deletingPathExtension }
            return ["p": p, "t": title,
                    "ar": (t["artist"] as? String) ?? "",
                    "al": (t["album"] as? String) ?? ""]
        }
    }

    // MARK: - 手机页面（单文件，内联样式/脚本，无外部依赖）
    static let pageHTML = #"""
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#0d0f16">
<title>安妮播放器 · 手机遥控</title>
<style>
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;padding:0;background:#0d0f16;color:#e8eaf2;font-family:-apple-system,"PingFang SC","Microsoft YaHei",sans-serif}
body{padding:14px 14px calc(96px + env(safe-area-inset-bottom));max-width:560px;margin:0 auto}
h1{font-size:15px;font-weight:600;margin:0 0 10px;color:#9aa1b5;display:flex;align-items:center;gap:8px}
.dot{width:8px;height:8px;border-radius:50%;background:#fa2d55;display:inline-block}
.dot.on{background:#3ddc84}
.card{background:#171a24;border-radius:18px;padding:14px;margin-bottom:12px}
.now{display:flex;gap:14px;align-items:center}
.cover{width:96px;height:96px;border-radius:12px;background:#232838;object-fit:cover;flex:none}
.meta{min-width:0;flex:1}
.tt{font-size:17px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.ar{font-size:13px;color:#9aa1b5;margin-top:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.al{font-size:12px;color:#6c7488;margin-top:2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
input[type=range]{width:100%;accent-color:#fac900;height:26px;margin:0}
.time{display:flex;justify-content:space-between;font-size:11px;color:#7d8496;font-variant-numeric:tabular-nums}
.ctrl{display:flex;justify-content:center;align-items:center;gap:26px;margin-top:8px}
.ctrl button{background:#232838;border:none;color:#e8eaf2;width:54px;height:54px;border-radius:50%;font-size:22px;cursor:pointer;display:flex;align-items:center;justify-content:center}
.ctrl button.main{background:#fac900;color:#171a24;width:66px;height:66px;font-size:26px}
.ctrl button:active{transform:scale(.94)}
.row{display:flex;align-items:center;gap:10px;margin-top:6px}
.row span{font-size:12px;color:#7d8496;flex:none}
.ly{border-top:1px solid #232838;margin-top:14px;padding-top:10px}
.ly-cur{font-size:17px;font-weight:600;color:#fac900;min-height:24px;text-align:center;line-height:1.5}
.ly-near{font-size:12px;color:#7d8496;text-align:center;margin-top:4px;line-height:1.6;white-space:pre-line}
.search{display:flex;gap:8px;margin-bottom:8px}
.search input{flex:1;background:#232838;border:none;color:#e8eaf2;border-radius:10px;padding:10px 12px;font-size:14px;outline:none}
.search button{background:#232838;border:none;color:#e8eaf2;border-radius:10px;padding:0 14px;font-size:14px}
.list{max-height:44vh;overflow:auto;margin:0 -14px;padding:0 14px}
.item{display:flex;gap:10px;padding:9px 4px;border-bottom:1px solid #1e2230;cursor:pointer}
.item:active{background:#1e2230}
.item .idx{color:#5b6275;font-size:12px;width:22px;flex:none;text-align:right}
.item .txt{min-width:0}
.item .nm{font-size:14px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.item .sub{font-size:11px;color:#7d8496;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.empty{color:#7d8496;font-size:13px;padding:10px 0;text-align:center}
#ov{position:fixed;inset:0;background:#0d0f16f2;display:none;align-items:center;justify-content:center;padding:24px;z-index:9}
#ov.show{display:flex}
.pair{background:#171a24;border-radius:18px;padding:22px;width:100%;max-width:360px;text-align:center}
.pair h2{font-size:16px;margin:0 0 8px}
.pair p{font-size:13px;color:#9aa1b5;margin:0 0 14px;line-height:1.6}
.pair input{width:100%;background:#232838;border:1px solid #2e3446;color:#e8eaf2;border-radius:12px;padding:12px;font-size:22px;letter-spacing:8px;text-align:center;outline:none}
.pair button{width:100%;margin-top:12px;background:#fac900;color:#171a24;border:none;border-radius:12px;padding:13px;font-size:15px;font-weight:600}
.err{color:#fa2d55;font-size:12px;min-height:16px;margin-top:8px}
</style>
</head>
<body>
<h1><span class="dot" id="dot"></span>安妮播放器 · 手机遥控 <span id="hint" style="margin-left:auto;font-size:11px;color:#5b6275"></span></h1>

<div class="card">
  <div class="now">
    <img class="cover" id="cover" alt="" src="data:image/svg+xml;utf8,%3Csvg xmlns='http://www.w3.org/2000/svg'/%3E">
    <div class="meta">
      <div class="tt" id="tt">—</div>
      <div class="ar" id="ar"></div>
      <div class="al" id="al"></div>
    </div>
  </div>
  <div style="margin-top:12px">
    <input type="range" id="pos" min="0" max="1" step="0.1" value="0">
    <div class="time"><span id="pt">0:00</span><span id="dt">0:00</span></div>
  </div>
  <div class="ctrl">
    <button id="prev" title="上一首">⏮</button>
    <button class="main" id="pp" title="播放/暂停">⏸</button>
    <button id="next" title="下一首">⏭</button>
  </div>
  <div class="row">
    <span>♫</span><input type="range" id="vol" min="0" max="1" step="0.01" value="1">
    <button id="mode" style="background:#232838;border:none;color:#e8eaf2;border-radius:10px;padding:6px 10px;font-size:12px">顺序</button>
  </div>
  <div class="ly">
    <div class="ly-cur" id="lyCur"></div>
    <div class="ly-near" id="lyNear"></div>
  </div>
</div>

<div class="card">
  <div class="search">
    <input id="q" placeholder="搜索曲库（歌名 / 歌手 / 专辑）">
    <button id="go">搜</button>
  </div>
  <div class="list" id="list"><div class="empty">正在加载曲库…</div></div>
</div>

<div id="ov">
  <div class="pair">
    <h2>连接电脑端</h2>
    <p>在电脑上打开「设置 → 手机遥控」，把显示的 6 位配对码填到下面。</p>
    <input id="code" inputmode="numeric" maxlength="6" placeholder="000000">
    <button id="pairBtn">连接</button>
    <div class="err" id="pairErr"></div>
  </div>
</div>

<script>
(function(){
  var code=''; try{code=localStorage.getItem('annie.remote.code')||'';}catch(e){}
  var uq=new URLSearchParams(location.search); if(uq.get('code')){code=uq.get('code'); try{localStorage.setItem('annie.remote.code',code);}catch(e){}}
  var $=function(id){return document.getElementById(id);};
  var st={},dragging=false,libOffset=0,libQuery='',libLoading=false,libDone=false;
  function fmt(s){s=Math.max(0,Math.round(s||0));var m=Math.floor(s/60),x=s%60;return m+':'+(x<10?'0':'')+x;}
  function api(path,extra){
    var u='/remote/api/'+path+'?code='+encodeURIComponent(code)+(extra?('&'+extra):'');
    return fetch(u,{cache:'no-store'}).then(function(r){return r.json();});
  }
  function pairShow(msg){$('ov').classList.add('show'); if(msg) $('pairErr').textContent=msg;}
  $('pairBtn').onclick=function(){
    var c=($('code').value||'').trim();
    if(!/^\d{4,8}$/.test(c)){$('pairErr').textContent='请输入 6 位配对码';return;}
    code=c; localStorage.setItem('annie.remote.code',code); $('pairErr').textContent='';
    api('ping').then(function(r){
      if(r&&r.ok){$('ov').classList.remove('show');poll();}
      else {$('pairErr').textContent=(r&&r.reason)||'连接失败';}
    }).catch(function(){$('pairErr').textContent='连不上电脑，检查是否在同一 Wi-Fi';});
  };
  if(!code) pairShow('');

  function paint(){
    var playing=!!st.playing;
    $('pp').textContent=playing?'⏸':'▶';
    $('dot').className='dot on';
    $('tt').textContent=st.title||'未在播放';
    $('ar').textContent=st.artist||'';
    $('al').textContent=st.album||'';
    if(st.cover){$('cover').src=st.cover;}
    var d=+st.duration||0, p=+st.position||0;
    $('dt').textContent=fmt(d); $('pt').textContent=fmt(p);
    if(!dragging){$('pos').max=d>0?d:1; $('pos').value=Math.min(p,d||1);}
    if(typeof st.volume==='number' && !draggingVol){$('vol').value=Math.max(0,Math.min(1,st.volume));}
    if(st.mode&&st.mode.label){$('mode').textContent=st.mode.label;}
    var L=st.lyric||{}, lines=L.lines||[], cur=+L.cur;
    var txt=''; if(cur>=0&&lines[cur]) txt=lines[cur].txt||'';
    else {for(var i=0;i<lines.length;i++){if(+lines[i].t<=p) txt=lines[i].txt||txt; else break;}}
    $('lyCur').textContent=txt||'';
    var near=[];
    if(lines.length){
      var idx=cur>=0?cur:0;
      for(var k=Math.max(0,idx-1);k<=Math.min(lines.length-1,idx+2);k++){if(k!==idx&&lines[k].txt)near.push(lines[k].txt);}
    }
    $('lyNear').textContent=near.join('\n');
    $('hint').textContent=playing?'正在播放':'已暂停';
  }
  var draggingVol=false;
  function poll(){
    api('state').then(function(r){
      if(!r||!r.ok){ if(r&&r.needPair)pairShow(r.reason||''); $('hint').textContent=(r&&r.reason)||'未连接'; $('dot').className='dot'; return; }
      st=r.state||{}; paint();
    }).catch(function(){ $('hint').textContent='连接中断'; $('dot').className='dot'; });
  }
  function cmd(c,v){
    var q='cmd='+encodeURIComponent(c);
    if(v!==undefined&&v!==null) q+='&value='+encodeURIComponent(v);
    return api('cmd',q).then(function(r){
      if(!r||!r.ok){ toast((r&&r.reason)||'操作失败'); }
      return r;
    }).catch(function(){toast('网络错误');});
  }
  var toastT=0;
  function toast(msg){
    clearTimeout(toastT); $('hint').textContent=msg;
    toastT=setTimeout(function(){$('hint').textContent='';},4000);
  }
  $('pp').onclick=function(){cmd('playpause').then(poll);};
  $('prev').onclick=function(){cmd('prev');};
  $('next').onclick=function(){cmd('next');};
  $('mode').onclick=function(){cmd('mode');};
  $('pos').oninput=function(){dragging=true;};
  $('pos').onchange=function(){dragging=false;cmd('seek',$('pos').value);};
  $('vol').oninput=function(){draggingVol=true;};
  $('vol').onchange=function(){draggingVol=false;cmd('volume',$('vol').value);};
  $('go').onclick=function(){libQuery=$('q').value.trim();libOffset=0;libDone=false;$('list').innerHTML='';loadLib();};
  $('q').onkeydown=function(e){if(e.key==='Enter')$('go').click();};
  function renderLib(r){
    var box=$('list'); if(!r||!r.ok){box.innerHTML='<div class="empty">'+(r&&r.reason||'曲库加载失败')+'</div>';return;}
    var items=r.items||[];
    if(!items.length&&libOffset===0){box.innerHTML='<div class="empty">曲库里没有匹配的歌</div>';return;}
    var frag=document.createDocumentFragment();
    items.forEach(function(it,ix){
      var d=document.createElement('div');d.className='item';
      var idx=document.createElement('div');idx.className='idx';idx.textContent=String(libOffset+ix+1);
      var tx=document.createElement('div');tx.className='txt';
      var nm=document.createElement('div');nm.className='nm';nm.textContent=it.t||'';
      var sub=document.createElement('div');sub.className='sub';sub.textContent=(it.ar||'')+((it.al)?(' · '+it.al):'');
      tx.appendChild(nm);tx.appendChild(sub);d.appendChild(idx);d.appendChild(tx);
      d.onclick=function(){cmd('playpath',it.p).then(function(){toast('已点播：'+(it.t||''));setTimeout(poll,600);});};
      frag.appendChild(d);
    });
    box.appendChild(frag);
    libOffset+=items.length;
    libDone=items.length<100;
  }
  function loadLib(){
    if(libLoading||libDone)return; libLoading=true;
    api('lib','q='+encodeURIComponent(libQuery)+'&offset='+libOffset+'&limit=100').then(function(r){
      renderLib(r);
    }).catch(function(){var b=$('list');b.innerHTML='<div class="empty">曲库加载失败</div>';})
      .then(function(){libLoading=false;});
  }
  $('list').onscroll=function(){
    var b=$('list'); if(b.scrollTop+b.clientHeight>b.scrollHeight-120) loadLib();
  };
  paint(); loadLib(); poll(); setInterval(poll,900);
})();
</script>
</body>
</html>
"""#
}
