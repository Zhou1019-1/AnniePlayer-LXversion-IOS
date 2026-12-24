// 全局快捷键（macOS）—— ⌘⌥Space 播放/暂停、⌘⌥←/→ 上一首/下一首、⌘⌥↑/↓ 音量
//
// 2026-11-16 新增。之前 hotkeysGet/hotkeysSetEnabled 只往 UserDefaults 存一个开关，
// 从没注册过系统级热键 → 设置页是假开关，后台按了也没反应。
//
// 实现选择：Carbon `RegisterEventHotKey`（不是 NSEvent global monitor）。
//   · 后台/前台都生效（不要求窗口在前台）；
//   · **不需要辅助功能/输入监控权限**，不会弹系统授权框；
//   · 被别的 App 占用时 RegisterEventHotKey 仍可能成功但系统优先给占用方，
//     这种情况无法可靠探测，报告里明确写了这个限制。
//
// iOS 没有全局热键概念，全部返回明确原因。

import Foundation

#if os(macOS)
import Carbon.HIToolbox
import AppKit
#endif

final class GlobalHotkeys {
    static let shared = GlobalHotkeys()

    private let key = "annie.hotkeys"
    private let lock = NSLock()
    private var registeredKeys: [String] = []
    private var started = false
    private var lastError = ""

    #if os(macOS)
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var handlerRef: EventHandlerRef?
    #endif

    private init() {}

    private var conf: [String: Any] { UserDefaults.standard.dictionary(forKey: key) ?? [:] }

    var enabled: Bool { (conf["enabled"] as? Bool) ?? true }

    /// 当前是否真的注册上了（设置页据此判断「已生效」）
    var active: Bool {
        #if os(macOS)
        return enabled && !registeredKeys.isEmpty
        #else
        return false
        #endif
    }

    var keysDesc: [String: Any] {
        ["space": "⌘⌥Space（播放/暂停）",
         "left": "⌘⌥←（上一首）",
         "right": "⌘⌥→（下一首）",
         "up": "⌘⌥↑（音量 +5%）",
         "down": "⌘⌥↓（音量 -5%）"]
    }

    // MARK: - 对外接口

    func get() -> [String: Any] {
        var out: [String: Any] = [
            "ok": true,
            "enabled": enabled,
            "active": active,
            "registered": registeredKeys,
            "keys": keysDesc,
        ]
        #if !os(macOS)
        out["ok"] = false
        out["reason"] = "iOS 不支持系统级全局快捷键（没有跨 App 后台热键能力）"
        #endif
        if active == false, enabled, !lastError.isEmpty { out["reason"] = lastError }
        return out
    }

    func setEnabled(_ on: Bool) -> [String: Any] {
        var d = conf
        d["enabled"] = on
        UserDefaults.standard.set(d, forKey: key)
        if on { start() } else { stop() }
        return get()
    }

    /// App 启动时调用（getLibrary 首次）；默认开启，失败不阻塞启动
    func startIfNeeded() {
        #if os(macOS)
        guard enabled, !started else { return }
        start()
        #else
        return
        #endif
    }

    // MARK: - 注册 / 注销

    func start() {
        #if os(macOS)
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()
        installHandlerIfNeeded()
        // 先清掉可能残留的注册，避免重复
        unregisterAll()
        let mods = UInt32(cmdKey | optionKey)
        let defs: [(String, Int)] = [("space", kVK_Space), ("left", kVK_LeftArrow),
                                     ("right", kVK_RightArrow), ("up", kVK_UpArrow),
                                     ("down", kVK_DownArrow)]
        var ok: [String] = []
        var err = ""
        for (idx, def) in defs.enumerated() {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: OSType(0x414E4E49), id: UInt32(idx + 1)) // 'ANNI'
            let status = RegisterEventHotKey(UInt32(def.1), mods, hkID,
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                hotKeyRefs.append(ref)
                ok.append(def.0)
            } else {
                err = "快捷键注册失败（\(def.0)）：组合可能已被其他应用占用"
                fputs("[HOTKEY] \(err) status=\(status)\n", stderr)
            }
        }
        lastError = err
        lock.lock(); registeredKeys = ok; lock.unlock()
        fputs("[HOTKEY] 注册完成：\(ok.joined(separator: ","))（⌘⌥ 组合，后台生效）\n", stderr)
        #endif
    }

    func stop() {
        #if os(macOS)
        lock.lock(); started = false; lock.unlock()
        unregisterAll()
        lock.lock(); registeredKeys = []; lock.unlock()
        fputs("[HOTKEY] 已注销全部全局快捷键\n", stderr)
        #endif
    }

    #if os(macOS)
    private func unregisterAll() {
        for ref in hotKeyRefs { UnregisterEventHotKey(ref) }
        hotKeyRefs.removeAll()
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let handler: EventHandlerUPP = { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let st = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID), nil,
                                       MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            guard st == noErr else { return OSStatus(eventNotHandledErr) }
            GlobalHotkeys.shared.perform(id: Int(hkID.id))
            return noErr
        }
        let st = InstallEventHandler(GetApplicationEventTarget(), handler, 1, &spec, nil, &handlerRef)
        if st != noErr {
            lastError = "快捷键事件处理器安装失败（系统接口错误 \(st)）"
            fputs("[HOTKEY] \(lastError)\n", stderr)
        }
    }
    #endif

    /// 1 Space / 2 ← / 3 → / 4 ↑ / 5 ↓
    private func perform(id: Int) {
        #if os(macOS)
        switch id {
        case 1:
            Task { _ = await RemoteControl.shared.command("playpause", value: nil) }
        case 2:
            Task { _ = await RemoteControl.shared.command("prev", value: nil) }
        case 3:
            Task { _ = await RemoteControl.shared.command("next", value: nil) }
        case 4:
            adjustVolume(+0.05)
        case 5:
            adjustVolume(-0.05)
        default:
            break
        }
        #endif
    }

    private func adjustVolume(_ delta: Double) {
        #if os(macOS)
        // ⚠️ 不能在这里阻塞主线程等 evaluateJavaScript（回调本身要主线程 → 会卡 1.5 秒），
        //    全部异步：读网页音量条 → 算新值 → 下命令。
        DispatchQueue.main.async {
            Bridge.shared.webView?.evaluateJavaScript(
                "(function(){try{var a=window.__annieAMInternal||{};if(a.R&&a.R.vol)return (+a.R.vol.value)/100;var el=document.querySelector('#volume');if(el)return (+el.value)/100;}catch(e){}return 1;})()"
            ) { r, _ in
                var cur: Double = 1
                if let n = r as? NSNumber { cur = n.doubleValue }
                else if let d = r as? Double { cur = d }
                let next = min(1, max(0, cur + delta))
                Task { _ = await RemoteControl.shared.command("volume", value: next) }
            }
        }
        #endif
    }
}
