// VST3 效果器链（macOS）——Swift 侧接入
//
// 2026-11-17（task-9）：C++ 宿主（src/vst/annie_vst3.{h,cpp}，静态库
// build-lite/vst3/lib/libannie_vst3.a）已完成并自测 27 PASS。这里把它接进播放链路：
//   · 控制接口（扫描/加载/参数/state/启停/移除）全部在主线程串行调用；
//   · 实时线程只调用 annie_vst3_process_stereo（该函数保证不分配、不加锁、不打印）；
//   · 渲染线程通过「不可变快照」拿到插件列表，避免边处理边改数组；
//   · 插件处理异常/超时自动旁通（broken/auto），不拖垮播放。
//
// 编译要求（Lead 会接进 build-dmg，手动编译时也要带）：
//   -import-objc-header src/vst/annie_vst3.h -L build-lite/vst3/lib -lannie_vst3
//   -lc++ -framework CoreFoundation -framework Cocoa -framework Foundation

import Foundation
import AVFoundation
import AppKit

#if os(macOS) && ANNIE_VST3

// MARK: - 槽位

final class VSTAudioSlot {
    let id: Int
    let path: String
    let name: String
    let vendor: String
    let version: String
    let classId: String
    let handle: OpaquePointer
    /// 渲染线程读 / 主线程写（Bool 单字，无锁也安全）
    var enabled: Bool = true
    /// 处理失败自动旁通
    var broken: Bool = false
    /// 高负载自动旁通
    var auto: Bool = false
    var perfMs: Double = 0
    var failCount: Int = 0
    var slowBlocks: Int = 0
    var lastError: String?
    var preparedAtRate: Double = 0
    var preparedMaxBlock: Int = 0
    var latencySamples: Int = 0

    init(id: Int, path: String, name: String, vendor: String, version: String,
         classId: String, handle: OpaquePointer) {
        self.id = id
        self.path = path
        self.name = name
        self.vendor = vendor
        self.version = version
        self.classId = classId
        self.handle = handle
    }
}

// MARK: - 链

final class VST3Chain {
    static let shared = VST3Chain()
    private init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        timebaseNumer = UInt64(tb.numer)
        timebaseDenom = UInt64(tb.denom)
    }

    // 主线程控制的槽位数组（按链顺序）
    private(set) var slots: [VSTAudioSlot] = []
    private var nextID = 1

    /// 渲染线程读取的快照（不可变数组，主线程整体替换）
    private var renderSnapshot: [VSTAudioSlot] = []

    /// 渲染线程每处理一块 +1（主线程用它判断「旧快照已失效」）
    private var renderTick: Int = 0
    /// 是否正在处理音频（决定 prepare 是否需要等渲染闸门）
    private var engineProcessing = false

    private var timebaseNumer: UInt64 = 1
    private var timebaseDenom: UInt64 = 1
    private var editorWindows: [Int: NSWindow] = [:]

    private(set) var activeSampleRate: Double = 0
    private(set) var activeMaxBlock: Int = 0
    private(set) var lastScanError: String?

    // MARK: 渲染线程入口

    /// 渲染线程：当前要处理的插件快照。返回数组是 Swift 引用（不复制元素），
    /// 只读；主线程替换快照时旧数组会随后被释放，见 retire() 的 1 秒延迟释放策略。
    @inline(__always)
    func renderSlotsUnsafe() -> [VSTAudioSlot] { renderSnapshot }

    /// 渲染线程处理一块（不分配/不加锁/不打印）。音频为左右声道非交织指针，允许原地。
    @inline(__always)
    func processInRender(slots snapshot: [VSTAudioSlot],
                         l: UnsafeMutablePointer<Float>,
                         r: UnsafeMutablePointer<Float>,
                         frames: Int,
                         sampleRate: Double) {
        renderTick &+= 1
        engineProcessing = true
        guard frames > 0 else { return }
        let blockMs = sampleRate > 0 ? Double(frames) / sampleRate * 1000.0 : 0
        for slot in snapshot {
            guard slot.enabled, !slot.broken else { continue }
            let t0 = mach_absolute_time()
            let rc = annie_vst3_process_stereo(slot.handle, l, r, l, r, Int32(frames))
            let dt = Double(mach_absolute_time() - t0) * Double(timebaseNumer) / Double(timebaseDenom) / 1_000_000.0
            slot.perfMs = slot.perfMs <= 0 ? dt : slot.perfMs * 0.9 + dt * 0.1
            if rc != 0 {
                slot.failCount += 1
                if slot.failCount >= 3 {
                    slot.enabled = false
                    slot.broken = true
                    slot.lastError = "插件处理返回错误码 \(rc)，已自动旁通"
                }
                continue
            }
            slot.failCount = 0
            // 处理耗时超过一个块的两倍 → 连续 20 块后自动旁通
            if blockMs > 0 && slot.perfMs > blockMs * 2.0 {
                slot.slowBlocks += 1
                if slot.slowBlocks >= 20 {
                    slot.enabled = false
                    slot.auto = true
                    slot.lastError = "处理耗时过高（约 \(String(format: "%.1f", slot.perfMs))ms/块），已自动旁通"
                }
            } else {
                slot.slowBlocks = 0
            }
        }
    }

    // MARK: 引擎生命周期钩子（DspAudioUnit 调用）

    /// 引擎启动时（音频渲染资源分配完）调用：把每个槽按真实采样率/块大小 prepare
    func enginePrepare(sampleRate: Double, maxBlock: Int) {
        activeSampleRate = sampleRate
        activeMaxBlock = maxBlock
        for slot in slots {
            _ = prepare(slot: slot, rate: sampleRate, maxBlock: maxBlock)
        }
        engineProcessing = false
    }

    /// 引擎停止时调用：release（不 destroy，用户配置仍在）
    func engineRelease() {
        for slot in slots {
            _ = annie_vst3_release(slot.handle)
            slot.preparedAtRate = 0
            slot.preparedMaxBlock = 0
        }
        engineProcessing = false
        renderTick &+= 1
    }

    @discardableResult
    private func prepare(slot: VSTAudioSlot, rate: Double, maxBlock: Int) -> Int32 {
        guard rate > 0, maxBlock > 0 else { return -2 }
        let rc = annie_vst3_prepare(slot.handle, rate, Int32(maxBlock))
        if rc == 0 {
            slot.preparedAtRate = rate
            slot.preparedMaxBlock = maxBlock
        } else {
            slot.lastError = "prepare 失败（\(rate)Hz / \(maxBlock) 帧）：\(Self.lastErrorText())"
            slot.broken = true
        }
        return rc
    }

    private func publish() {
        // 给渲染线程一个一致的新快照
        renderSnapshot = slots
    }

    /// 等渲染线程至少走过一个块（0–400ms），避免 release/prepare 与 process 并发
    private func waitRenderQuiet() async {
        guard engineProcessing else { return }
        let start = renderTick
        var waited: UInt64 = 0
        while renderTick == start && waited < 400_000_000 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 10_000_000
        }
    }

    /// 主线程移除槽位后延迟 1 秒释放（渲染线程可能还持有旧快照数组的引用）
    private func retire(_ slot: VSTAudioSlot) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            _ = annie_vst3_release(slot.handle)
            annie_vst3_destroy(slot.handle)
        }
    }

    // MARK: 状态

    var available: Bool { true }

    var activeCount: Int { slots.filter { $0.enabled && !$0.broken }.count }

    var activeNames: String {
        let names = slots.filter { $0.enabled && !$0.broken }.map { $0.name }
        return names.isEmpty ? "无" : names.joined(separator: "、")
    }

    func slotDicts() -> [[String: Any]] {
        slots.map { s in
            var d: [String: Any] = [
                "id": s.id,
                "name": s.name,
                "path": s.path,
                "vendor": s.vendor,
                "version": s.version,
                "enabled": s.enabled && !s.broken,
                "broken": s.broken || s.auto,
                "auto": s.auto,
                "perfMs": (s.perfMs * 100).rounded() / 100,
            ]
            let lat = annie_vst3_get_latency(s.handle)
            if lat >= 0 { d["latency"] = Int(lat) }
            if let e = s.lastError { d["error"] = e }
            return d
        }
    }

    // MARK: 命令处理（主线程；AudioEngine.handle 转发）

    func handle(cmd: String, args: [String: Any]) async -> [String: Any] {
        switch cmd {
        case "vst.list":
            return ["ok": true, "slots": slotDicts(), "available": available]

        case "vst.scan":
            let items = await scan()
            return ["ok": true, "items": items]

        case "vst.add":
            guard let path = (args["path"] as? String), !path.isEmpty else {
                return ["ok": false, "error": "缺少插件路径（path）", "reason": "缺少插件路径（path）"]
            }
            if slots.contains(where: { $0.path == path }) {
                return ["ok": false, "error": "该插件已在效果器链中", "reason": "该插件已在效果器链中"]
            }
            guard FileManager.default.fileExists(atPath: path) else {
                return ["ok": false, "error": "插件文件不存在：\(path)", "reason": "插件文件不存在"]
            }
            let classId = (args["classId"] as? String) ?? ""
            // 加载可能耗时（dlopen / 插件 initialize），放到后台，不卡 UI
            let loaded: (OpaquePointer?, String, String) = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    var err = [CChar](repeating: 0, count: 1024)
                    let h: OpaquePointer? = path.withCString { p in
                        classId.withCString { cid in
                            annie_vst3_load(p, cid, &err, Int32(err.count))
                        }
                    }
                    if h == nil {
                        let msg = String(cString: err)
                        cont.resume(returning: (nil, msg.isEmpty ? "加载失败（未知原因）" : msg, ""))
                        return
                    }
                    var info = AnnieVST3PluginInfo()
                    var name = (path as NSString).lastPathComponent
                    var vendor = ""
                    var version = ""
                    var realClass = classId
                    if annie_vst3_plugin_info(h, &info) == 0 {
                        let n = Self.cstr(info.name)
                        if !n.isEmpty { name = n }
                        vendor = Self.cstr(info.vendor)
                        version = Self.cstr(info.version)
                        let cid = Self.cstr(info.class_id)
                        if !cid.isEmpty { realClass = cid }
                    }
                    cont.resume(returning: (h, name, "\(vendor)\u{1}\(version)\u{1}\(realClass)"))
                }
            }
            guard let handle = loaded.0 else {
                return ["ok": false, "error": "插件加载失败：\(loaded.1)", "reason": "插件加载失败：\(loaded.1)"]
            }
            let parts = loaded.2.split(separator: "\u{1}", omittingEmptySubsequences: false).map(String.init)
            let slot = VSTAudioSlot(id: nextID, path: path, name: loaded.1,
                                    vendor: parts.count > 0 ? parts[0] : "",
                                    version: parts.count > 1 ? parts[1] : "",
                                    classId: parts.count > 2 ? parts[2] : classId,
                                    handle: handle)
            nextID += 1
            // 播放中新增：先把新槽排除在快照外，等渲染线程走过一块再 prepare，最后并入
            if engineProcessing, activeSampleRate > 0, activeMaxBlock > 0 {
                publish()   // 仍是不含新槽的旧列表
                await waitRenderQuiet()
                let rc = prepare(slot: slot, rate: activeSampleRate, maxBlock: activeMaxBlock)
                if rc != 0 {
                    _ = annie_vst3_release(handle)
                    annie_vst3_destroy(handle)
                    return ["ok": false, "error": slot.lastError ?? "prepare 失败",
                            "reason": slot.lastError ?? "prepare 失败"]
                }
            }
            slots.append(slot)
            publish()
            fputs("[VST] 已加载 \(slot.name) \(slot.vendor) → slot \(slot.id)\n", stderr)
            return ["ok": true, "slot": slotDicts().last ?? [:], "available": available]

        case "vst.remove":
            guard let id = Self.intID(args["id"]), let idx = slots.firstIndex(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在（id=\(String(describing: args["id"]))）"]
            }
            let slot = slots.remove(at: idx)
            closeEditor(for: slot)
            publish()
            await waitRenderQuiet()
            retire(slot)   // 延迟 1 秒再 destroy，避开可能仍持有旧快照的渲染块
            fputs("[VST] 移除槽位 \(slot.id) \(slot.name)\n", stderr)
            return ["ok": true, "slots": slotDicts()]

        case "vst.enable":
            guard let id = Self.intID(args["id"]), let slot = slots.first(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            let on = (args["on"] as? Bool) ?? true
            slot.enabled = on
            slot.broken = false
            slot.auto = false
            slot.failCount = 0
            slot.slowBlocks = 0
            // 插件自带的 bypass 参数同步（没有的话宿主侧由 enabled 控制 process）
            _ = annie_vst3_set_bypass(slot.handle, on ? 0 : 1)
            if on, activeSampleRate > 0, activeMaxBlock > 0,
               slot.preparedAtRate != activeSampleRate || slot.preparedMaxBlock != activeMaxBlock {
                _ = prepare(slot: slot, rate: activeSampleRate, maxBlock: activeMaxBlock)
            }
            publish()
            return ["ok": true, "slots": slotDicts()]

        case "vst.move":
            guard let id = Self.intID(args["id"]), let idx = slots.firstIndex(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            let dir = (args["dir"] as? Int) ?? ((args["dir"] as? Double).map { Int($0) } ?? 0)
            let j = idx + (dir < 0 ? -1 : 1)
            guard dir != 0, j >= 0, j < slots.count else {
                return ["ok": true, "slots": slotDicts()]   // 到头了，静默不变
            }
            slots.swapAt(idx, j)
            publish()
            return ["ok": true, "slots": slotDicts()]

        case "vst.params":
            guard let id = Self.intID(args["id"]), let slot = slots.first(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            return ["ok": true, "name": slot.name, "params": paramsOf(slot)]

        case "vst.setParam":
            guard let id = Self.intID(args["id"]), let slot = slots.first(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            guard let pid = Self.uint32(args["paramId"]) else {
                return ["ok": false, "error": "缺少参数 id（paramId）"]
            }
            let value = min(max((args["value"] as? Double) ?? 0, 0), 1)
            let rc = annie_vst3_set_param(slot.handle, pid, value)
            guard rc == 0 else {
                return ["ok": false, "error": "设置参数失败：\(Self.lastErrorText())"]
            }
            let readBack = annie_vst3_get_param(slot.handle, pid)
            return ["ok": true, "value": readBack < 0 ? value : readBack,
                    "display": String(format: "%.3g", readBack < 0 ? value : readBack)]

        case "vst.state":
            guard let id = Self.intID(args["id"]), let slot = slots.first(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            var data: UnsafeMutableRawPointer?
            var size: Int32 = 0
            let rc = annie_vst3_get_state(slot.handle, &data, &size)
            guard rc == 0 else {
                return ["ok": false, "error": "读取插件状态失败：\(Self.lastErrorText())"]
            }
            defer { if let d = data { annie_vst3_free(d) } }
            guard let d = data, size > 0 else {
                return ["ok": true, "stateB64": ""]
            }
            let bytes = Data(bytes: d, count: Int(size))
            return ["ok": true, "stateB64": bytes.base64EncodedString()]

        case "vst.setState":
            guard let id = Self.intID(args["id"]), let slot = slots.first(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            guard let b64 = args["stateB64"] as? String, let bytes = Data(base64Encoded: b64) else {
                return ["ok": false, "error": "状态数据不是有效的 base64"]
            }
            if bytes.isEmpty { return ["ok": true] }
            let rc = bytes.withUnsafeBytes { buf -> Int32 in
                guard let base = buf.baseAddress else { return -2 }
                return annie_vst3_set_state(slot.handle, base, Int32(bytes.count))
            }
            guard rc == 0 else {
                return ["ok": false, "error": "恢复插件状态失败：\(Self.lastErrorText())"]
            }
            return ["ok": true]

        case "vst.openEditor":
            guard let id = Self.intID(args["id"]), let slot = slots.first(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            if let win = editorWindows[id] {
                win.makeKeyAndOrderFront(nil)
                return ["ok": true, "width": Int(win.contentView?.frame.width ?? 0),
                        "height": Int(win.contentView?.frame.height ?? 0)]
            }
            var w: Int32 = 0, h: Int32 = 0
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
            let ptr = Unmanaged.passUnretained(container).toOpaque()
            let rc = annie_vst3_open_editor(slot.handle, ptr, &w, &h)
            guard rc == 0 else {
                return ["ok": false, "error": "插件没有可用的 NSView 编辑器：\(Self.lastErrorText())"]
            }
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Int(w), height: Int(h)),
                               styleMask: [.titled, .closable, .miniaturizable],
                               backing: .buffered, defer: false)
            win.title = "VST3 · \(slot.name)"
            win.contentView = container
            win.setContentSize(NSSize(width: Int(w), height: Int(h)))
            win.center()
            win.makeKeyAndOrderFront(nil)
            editorWindows[id] = win
            return ["ok": true, "width": Int(w), "height": Int(h)]

        case "vst.closeEditor":
            guard let id = Self.intID(args["id"]), let slot = slots.first(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            closeEditor(for: slot)
            return ["ok": true]

        case "vst.latency":
            guard let id = Self.intID(args["id"]), let slot = slots.first(where: { $0.id == id }) else {
                return ["ok": false, "error": "槽位不存在"]
            }
            let n = annie_vst3_get_latency(slot.handle)
            slot.latencySamples = max(0, Int(n))
            return ["ok": true, "latency": slot.latencySamples]

        default:
            return ["ok": false, "error": "未知 VST 命令：\(cmd)"]
        }
    }

    // MARK: 编辑器

    private func closeEditor(for slot: VSTAudioSlot) {
        _ = annie_vst3_close_editor(slot.handle)
        if let w = editorWindows.removeValue(forKey: slot.id) {
            w.orderOut(nil)
            w.contentView = nil
            w.close()
        }
    }

    // MARK: 参数

    private func paramsOf(_ slot: VSTAudioSlot) -> [[String: Any]] {
        let n = Int(annie_vst3_param_count(slot.handle))
        guard n > 0 else { return [] }
        var out: [[String: Any]] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            var info = AnnieVST3ParamInfo()
            guard annie_vst3_param_info(slot.handle, Int32(i), &info) == 0 else { continue }
            let id = info.id
            let value = annie_vst3_get_param(slot.handle, id)
            var d: [String: Any] = [
                "id": Int(id),
                "title": Self.cstr(info.title),
                "shortTitle": Self.cstr(info.short_title),
                "units": Self.cstr(info.units),
                "value": value < 0 ? 0 : value,
                "default": info.default_normalized,
                "steps": Int(info.step_count),
                "discrete": info.step_count > 0,
                "readOnly": info.is_read_only != 0,
                "isBypass": info.is_bypass != 0,
            ]
            d["display"] = String(format: "%.3g", value < 0 ? 0 : value)
            out.append(d)
        }
        return out
    }

    // MARK: 扫描

    private func scan() async -> [[String: Any]] {
        // 目录：系统默认 + App 内置 + 环境变量（自动化测试用）
        var dirs: [String] = []
        var buf = [CChar](repeating: 0, count: 4096)
        let n = annie_vst3_default_dirs(&buf, Int32(buf.count))
        if n > 0 {
            let s = String(cString: buf)
            dirs += s.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        }
        if let res = Bundle.main.resourceURL {
            dirs.append(res.appendingPathComponent("VST3", isDirectory: true).path)
        }
        if let extra = ProcessInfo.processInfo.environment["ANNIE_VST3_EXTRA_DIRS"], !extra.isEmpty {
            dirs += extra.split(separator: ":").map(String.init)
        }
        // 去重 + 只保留存在的目录（不存在不报错）
        var seen = Set<String>()
        let existing = dirs.filter { d in
            guard !seen.contains(d) else { return false }
            seen.insert(d)
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: d, isDirectory: &isDir) && isDir.boolValue
        }
        if existing.isEmpty {
            return []
        }
        // 扫描放后台（只 dlopen factory，不实例化）
        let items: [[String: Any]] = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var out: [[String: Any]] = []
                for dir in existing {
                    dir.withCString { dp in
                        var cap: Int32 = 0
                        _ = annie_vst3_scan(dp, nil, 0, &cap)
                        guard cap > 0 else { return }
                        var infos = [AnnieVST3PluginInfo](repeating: AnnieVST3PluginInfo(),
                                                          count: Int(cap))
                        var count: Int32 = 0
                        let rc = infos.withUnsafeMutableBufferPointer { bp -> Int32 in
                            annie_vst3_scan(dp, bp.baseAddress, cap, &count)
                        }
                        guard rc == 0 else { return }
                        let real = min(Int(count), infos.count)
                        for i in 0..<real {
                            let info = infos[i]
                            out.append([
                                "name": Self.cstr(info.name),
                                "vendor": Self.cstr(info.vendor),
                                "version": Self.cstr(info.version),
                                "category": Self.cstr(info.category),
                                "path": Self.cstr(info.path),
                                "classId": Self.cstr(info.class_id),
                            ])
                        }
                    }
                }
                cont.resume(returning: out)
            }
        }
        return items
    }

    // MARK: 工具

    static func lastErrorText() -> String {
        guard let p = annie_vst3_last_error() else { return "未知错误" }
        let s = String(cString: p)
        return s.isEmpty ? "未知错误" : s
    }

    /// C 字符数组（Swift 里是元组）→ String
    static func cstr<T>(_ value: T) -> String {
        var v = value
        return withUnsafePointer(to: &v) { p in
            p.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) {
                String(cString: $0)
            }
        }
    }

    private static func intID(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let d = v as? Double { return Int(d) }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    private static func uint32(_ v: Any?) -> UInt32? {
        if let i = v as? Int, i >= 0 { return UInt32(i) }
        if let d = v as? Double, d >= 0 { return UInt32(d) }
        if let n = v as? NSNumber, n.uint32Value >= 0 { return n.uint32Value }
        if let s = v as? String, let i = UInt32(s) { return i }
        return nil
    }
}

#elseif os(macOS)

// 未链接 VST3 宿主的构建（编译命令没带 -D ANNIE_VST3 / 头文件 / 静态库）：
// 保持接口存在，能力如实回报 false，前端据此禁用 VST 面板，不假装可用。
final class VSTAudioSlot {}

final class VST3Chain {
    static let shared = VST3Chain()
    private init() {}

    let available = false
    var activeCount: Int { 0 }
    var activeNames: String { "无" }

    func slotDicts() -> [[String: Any]] { [] }

    @inline(__always)
    func renderSlotsUnsafe() -> [VSTAudioSlot] { [] }

    @inline(__always)
    func processInRender(slots: [VSTAudioSlot],
                         l: UnsafeMutablePointer<Float>,
                         r: UnsafeMutablePointer<Float>,
                         frames: Int,
                         sampleRate: Double) {}

    func enginePrepare(sampleRate: Double, maxBlock: Int) {}
    func engineRelease() {}

    func handle(cmd: String, args: [String: Any]) async -> [String: Any] {
        ["ok": false, "slots": [], "items": [],
         "error": "本构建未包含 VST3 宿主（编译时缺少 -D ANNIE_VST3 与 libannie_vst3）",
         "reason": "本构建未包含 VST3 宿主"]
    }
}

#endif
