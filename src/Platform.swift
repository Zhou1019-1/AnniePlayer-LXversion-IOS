// 平台抽象层（macOS / iOS 单源码共用）
//
// ⚠️ 2026-11-11 iOS 移植：
//   本文件把原来散落在各处的 macOS 专有 API（NSOpenPanel / NSSavePanel /
//   NSWorkspace / NSPasteboard / NSApp / Process() / trashItem）收拢到一处，
//   其它文件只调 Platform.xxx，靠内部 #if 分支区分平台。
//
//   原则：
//     · macOS 行为逐字保留（用户在用 macOS 版，不能误伤）
//     · iOS 不支持的功能必须返回明确的失败原因，不允许静默成功

import Foundation

#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#else
import UIKit
import UniformTypeIdentifiers
#endif

enum Platform {

    // MARK: - 选择目录

    /// 选一个目录（macOS: NSOpenPanel；iOS: UIDocumentPicker + UTType.folder + asCopy=false）
    static func pickDirectory(prompt: String) async -> String? {
        #if os(macOS)
        return await withCheckedContinuation { cont in
            DispatchQueue.main.async {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.canCreateDirectories = true
                if !prompt.isEmpty { panel.message = prompt }
                if panel.runModal() == .OK {
                    cont.resume(returning: panel.url?.path)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
        #else
        // ⚠️ 选文件夹必须 asCopy=false（拷整个目录不现实），
        //    拿到的 URL 是 security-scoped → startAccessing 后本轮会话内有效。
        let urls = await presentDocumentPicker(
            types: [.folder], asCopy: false, multiple: false)
        guard let u = urls.first else { return nil }
        retainSecurityScoped(u)
        return u.path
        #endif
    }

    // MARK: - 选择文件

    /// 选文件。
    /// - allowImages: 只允许图片（等价 macOS 的 .image）
    /// - allowAny: 不限制类型
    /// - multiple: 允许多选
    /// - allowedExtensions: 指定扩展名（macOS 用 UTType(filenameExtension:) 过滤；
    ///   iOS 的动态 UTI 在「文件」App 里匹配不到自定义后缀，故不做过渡过滤）
    static func pickFiles(prompt: String,
                          allowImages: Bool = false,
                          allowAny: Bool = false,
                          multiple: Bool = true,
                          allowedExtensions: [String]? = nil) async -> [String] {
        #if os(macOS)
        return await withCheckedContinuation { cont in
            DispatchQueue.main.async {
                let panel = NSOpenPanel()
                panel.canChooseFiles = true
                panel.canChooseDirectories = false
                panel.allowsMultipleSelection = multiple
                if !prompt.isEmpty { panel.message = prompt }
                if #available(macOS 11.0, *) {
                    if let exts = allowedExtensions, !exts.isEmpty {
                        panel.allowedContentTypes = exts.compactMap {
                            UTType(filenameExtension: $0)
                        }
                    } else if allowImages {
                        panel.allowedContentTypes = [.image]
                    } else if !allowAny {
                        panel.allowedContentTypes = [.item]
                    }
                } else if let exts = allowedExtensions, !exts.isEmpty {
                    panel.allowedFileTypes = exts
                }
                if panel.runModal() == .OK {
                    cont.resume(returning: panel.urls.map { $0.path })
                } else {
                    cont.resume(returning: [])
                }
            }
        }
        #else
        // ⚠️ asCopy=true：文件先拷进 App 沙盒再读，避免 security-scoped 时序问题
        //    （导入 .anniespl / 选封面都是「读一次」的用法，拷贝最稳）。
        var types: [UTType] = [.item]
        if allowImages {
            types = [.image]
        } else if let exts = allowedExtensions, !exts.isEmpty {
            // 2026-11-15：按扩展名收窄「文件」里可选的类型（导入音乐文件用）
            let mapped = exts.compactMap { UTType(filenameExtension: $0) }
            if !mapped.isEmpty { types = mapped }
        }
        let urls = await presentDocumentPicker(
            types: types, asCopy: true, multiple: multiple)
        return urls.map { $0.path }
        #endif
    }

    /// 选单张图片（取消返回 nil）
    static func pickImageFile(prompt: String) async -> String? {
        let files = await pickFiles(prompt: prompt, allowImages: true,
                                    allowAny: false, multiple: false)
        return files.first
    }

    // MARK: - 保存文件

    /// 保存数据到用户指定的位置，返回最终路径；取消返回 nil。
    /// macOS: NSSavePanel（原 SplIO 的保存逻辑）。
    /// iOS: 没有「保存到任意位置」的系统面板 → 写入 App 的 Documents 目录
    ///      （开 UIFileSharingEnabled 后「文件」App 可见），返回真实路径。
    static func saveFile(suggestedName: String, data: Data,
                         prompt: String = "") async -> String? {
        #if os(macOS)
        let dest: URL? = await withCheckedContinuation { cont in
            DispatchQueue.main.async {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = suggestedName
                panel.canCreateDirectories = true
                if !prompt.isEmpty { panel.message = prompt }
                if panel.runModal() == .OK {
                    cont.resume(returning: panel.url)
                } else {
                    cont.resume(returning: nil)
                }
            }
        }
        guard let url = dest else { return nil }
        do {
            try data.write(to: url)
            return url.path
        } catch {
            fputs("[Platform] 保存失败: \(error.localizedDescription)\n", stderr)
            return nil
        }
        #else
        do {
            let dir = documentsDir()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = suggestedName.isEmpty ? "未命名" : suggestedName
            let target = uniqueURL(in: dir, name: name)
            try data.write(to: target)
            return target.path
        } catch {
            fputs("[Platform] 保存失败: \(error.localizedDescription)\n", stderr)
            return nil
        }
        #endif
    }

    // MARK: - 文件管理器 / 分享

    /// 在文件管理器中显示（macOS: Finder 选中；iOS: 无此能力，返回 false）
    @discardableResult
    static func revealInFileManager(path: String) -> Bool {
        #if os(macOS)
        DispatchQueue.main.async {
            NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
        }
        return true
        #else
        return false
        #endif
    }

    /// 分享文件（iOS: UIActivityViewController；macOS: no-op，保持原行为）
    static func shareFile(path: String) {
        #if os(iOS)
        DispatchQueue.main.async {
            guard let top = topViewController() else {
                fputs("[Platform] shareFile: 没有可用的顶层 VC\n", stderr)
                return
            }
            let url = URL(fileURLWithPath: path)
            let av = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            if let pop = av.popoverPresentationController {
                pop.sourceView = top.view
                pop.sourceRect = CGRect(x: top.view.bounds.midX,
                                        y: top.view.bounds.midY, width: 0, height: 0)
                pop.permittedArrowDirections = []
            }
            top.present(av, animated: true)
        }
        #endif
    }

    /// 打开目录（macOS: Finder 打开该目录；iOS: 用分享面板兜底）
    static func openDirectory(path: String) {
        #if os(macOS)
        DispatchQueue.main.async {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
        #else
        shareFile(path: path)
        #endif
    }

    // MARK: - 剪贴板 / 外部打开

    static func copyToClipboard(_ text: String) {
        #if os(macOS)
        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        #else
        DispatchQueue.main.async {
            UIPasteboard.general.string = text
        }
        #endif
    }

    static func openExternal(_ url: URL) {
        #if os(macOS)
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        #else
        DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { ok in
                if !ok { fputs("[Platform] openExternal 失败: \(url.absoluteString)\n", stderr) }
            }
        }
        #endif
    }

    // MARK: - 删除

    /// macOS: 移入废纸篓（可恢复）；iOS: 永久删除（沙盒里没有废纸篓）
    static func trashItem(path: String) throws {
        #if os(macOS)
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path),
                                          resultingItemURL: nil)
        #else
        try FileManager.default.removeItem(atPath: path)
        #endif
    }

    // MARK: - 重启

    /// macOS: 重启 App（原 ExtrasServices.relaunch 的逻辑，逐字保留）
    /// iOS: 系统不允许，no-op（调用方必须自己返回明确的失败原因）
    static func relaunchApp() {
        #if os(macOS)
        let url = Bundle.main.bundleURL
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        task.arguments = ["-n", url.path]
        try? task.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSApp.terminate(nil)
        }
        #endif
    }

    // MARK: - 目录

    /// App 数据目录（Application Support/AnnieMac，两平台同名）
    static func appSupportDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("AnnieMac")
    }

    /// App 文档目录（iOS 上若开 UIFileSharingEnabled 则「文件」App 可见）
    static func documentsDir() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    /// Library/Caches 根（iOS 会被系统清理，不做持久数据）
    static func cachesDir() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    /// App 数据容器根（iOS: 沙盒容器 Home；macOS: 用户 Home）
    static func appContainerDir() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
    }

    /// 默认下载目录
    /// macOS: ~/Music/安妮播放器（与改造前完全一致）
    /// iOS: Documents/下载（2026-11-15 起；Documents 跨版本保留、「文件」App 可见）
    static func defaultDownloadDir() -> URL {
        #if os(macOS)
        let base = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        let u = base.appendingPathComponent("安妮播放器")
        #else
        let u = documentsDir().appendingPathComponent("下载")
        #endif
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// 旧版 iOS 下载目录（Application Support/AnnieMac/Downloads）
    /// 2026-11-15 起迁到 Documents/下载；这个函数只给迁移逻辑用。
    static func legacyDownloadDir() -> URL {
        appSupportDir().appendingPathComponent("Downloads")
    }

    /// 缓存根目录
    /// iOS: Documents/缓存（跨版本保留、「文件」App 可见）
    /// macOS: Library/Caches/AnnieMac/缓存（保持原 Caches 行为，不往用户 ~/Documents 里写）
    static func cacheRootDir() -> URL {
        #if os(macOS)
        let u = cachesDir().appendingPathComponent("AnnieMac/缓存")
        #else
        let u = documentsDir().appendingPathComponent("缓存")
        #endif
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// 歌词缓存目录（Documents/缓存/歌词）
    static func lyricsCacheDir() -> URL {
        let u = cacheRootDir().appendingPathComponent("歌词")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// 流缓存默认目录
    /// iOS: Documents/缓存/流缓存（旧的 Library/Caches 缓存可丢弃，可再生）
    /// macOS: Library/Caches/AnnieMac/stream-cache（保持原样）
    static func streamCacheDir() -> URL {
        #if os(macOS)
        return cachesDir().appendingPathComponent("AnnieMac/stream-cache")
        #else
        return cacheRootDir().appendingPathComponent("流缓存")
        #endif
    }

    // MARK: - 容量统计

    /// 设备总容量 / 可用容量（拿不到返回 nil，调用方按 0 处理）
    /// 2026-11-15 修正（用户反馈「已用容量统计不对」）：
    ///   原来用 attributesOfFileSystem 的 .systemFreeSize —— 它不包含「可清理(purgeable)」空间，
    ///   真机 iPhone 上比系统设置里的「可用」少约 30 GB，于是「已用」被算大了 30 GB。
    ///   现在改用 URLResourceValues.volumeAvailableCapacityForImportantUsage（苹果推荐的
    ///   「重要数据可用的容量」，跟「设置 → 通用 → iPhone 储存空间」的口径一致）。
    ///   总容量用 volumeTotalCapacity（就是那个「256 GB」）。
    static func volumeCapacity() -> (total: Int64, free: Int64)? {
        let url = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        if let v = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey,
                                                     .volumeAvailableCapacityForImportantUsageKey,
                                                     .volumeAvailableCapacityKey]),
           let total = v.volumeTotalCapacity, total > 0 {
            var free: Int64? = v.volumeAvailableCapacityForImportantUsage
            if free == nil { free = v.volumeAvailableCapacity.map { Int64($0) } }
            if free == nil {
                free = (try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()))
                    .flatMap { ($0[.systemFreeSize] as? NSNumber)?.int64Value }
            }
            if let f = free { return (Int64(total), max(0, f)) }
        }
        // 兜底：老办法
        guard let a = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
              let total = (a[.systemSize] as? NSNumber)?.int64Value,
              let free = (a[.systemFreeSize] as? NSNumber)?.int64Value else { return nil }
        return (total, free)
    }

    /// 单个文件大小（不存在 / 是目录 → 0）
    static func fileSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { return 0 }
        let n = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber) ?? nil
        return n?.int64Value ?? 0
    }

    /// 目录里所有普通文件的大小总和。
    /// 只累加普通文件；软链接直接跳过（永不跟随，避免环路 / 重复计数）。
    static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return fileSize(url) }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let en = fm.enumerator(at: url,
                                     includingPropertiesForKeys: keys,
                                     options: [.skipsHiddenFiles],
                                     errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in en {
            guard let v = try? f.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isSymbolicLink == true { continue }
            if v.isRegularFile == true {
                total += Int64(v.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: - 在「文件」App 里打开目录（iOS）

    /// 用「文件」App 打开某个目录。
    /// 先尝试直接 open 目录 URL；completion 回 false（iOS 通常如此，系统没有
    /// 「打开指定目录」的公开能力）就回落 shareddocuments://（「文件」App 根目录）。
    /// - Returns: 是否至少成功发起了一次打开
    /* 2026-11-15 用户反馈「缓存路径和下载路径没开对」：
     *   UIApplication.open(目录URL) 对**目录**基本不生效，所以之前一直掉到 shareddocuments://，
     *   用户看到的是「文件」App 根目录，不是我们那个文件夹。
     *   iOS 没有「打开指定目录」的公开 API，最接近的做法是：用「文件」App 的文档选择器
     *   （UIDocumentPickerViewController）把 directoryURL 钉到目标目录 —— 界面就是「文件」的浏览界面，
     *   打开后就停在这个文件夹里，可以直接看/分享文件。
     *   仍然保留 open() 直开，成功就用系统那一套（个别系统版本能直接跳）。 */
    @MainActor
    static func browseFolderInFiles(_ dir: URL) -> Bool {
        #if os(iOS)
        guard let top = topViewController() else { return false }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder, .item], asCopy: false)
        picker.directoryURL = dir
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        top.present(picker, animated: true)
        return true
        #else
        return false
        #endif
    }

    static func openInFilesApp(_ url: URL) async -> Bool {
        #if os(iOS)
        /* 2026-11-15：真机实测（iPhone Air / iOS 26）
         *   1) UIApplication.open(fileURL 目录) → 基本都返回 false，什么都打不开；
         *   2) 「文件」App 的 shareddocuments:// 支持**带路径**：
         *      把 file:///var/.../Documents/下载 换成 shareddocuments:///var/.../Documents/下载，
         *      「文件」会直接停在那个文件夹里（此前只传裸 shareddocuments:// 所以停在根目录）。
         *   3) 仍然失败才用文档选择器把目录钉住当兜底。 */
        func openURL(_ u: URL) async -> Bool {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                DispatchQueue.main.async {
                    UIApplication.shared.open(u, options: [:]) { ok in cont.resume(returning: ok) }
                }
            }
        }
        let abs = url.standardizedFileURL.absoluteString
        if abs.hasPrefix("file://"), let deep = URL(string: "shareddocuments://" + abs.dropFirst("file://".count)) {
            if await openURL(deep) { return true }
        }
        if await openURL(url) { return true }
        guard let root = URL(string: "shareddocuments://") else { return false }
        fputs("[Platform] 无法定位到目录，回落「文件」App 根目录：\(url.path)\n", stderr)
        return await openURL(root)
        #else
        return false
        #endif
    }

    /// 目录是否可写（不存在则尝试创建）
    static func ensureDirectory(_ url: URL) -> Bool {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            return isDir.boolValue && fm.isWritableFile(atPath: url.path)
        }
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return fm.isWritableFile(atPath: url.path)
        } catch {
            return false
        }
    }

    /// 路径是否在 App 自身的沙盒容器内（iOS 下载目录判断用）
    static func isInsideAppContainer(_ path: String) -> Bool {
        let home = NSHomeDirectory()
        let std = URL(fileURLWithPath: path).standardizedFileURL.path
        return std == home || std.hasPrefix(home + "/")
    }

    // MARK: - 窗口（macOS 专有，iOS no-op）

    static func windowMinimize() {
        #if os(macOS)
        NSApp.windows.first?.miniaturize(nil)
        #endif
    }

    static func windowZoom() {
        #if os(macOS)
        NSApp.windows.first?.zoom(nil)
        #endif
    }

    static func windowClose() {
        #if os(macOS)
        NSApp.windows.first(where: { $0.isKeyWindow })?.performClose(nil)
        #endif
    }

    #if os(macOS)
    /// 窗口内全屏前的 frame（用于还原），原来是 Bridge.savedFrame
    private static var savedFrame: NSRect?
    #endif

    /// 窗口内全屏（不是系统全屏）。macOS 逻辑逐字保留；iOS no-op。
    static func windowFullScreen(_ on: Bool) {
        #if os(macOS)
        guard let w = NSApp.windows.first(where: { $0.isVisible }) else { return }
        if on {
            if savedFrame == nil { savedFrame = w.frame }
            if let screen = w.screen ?? NSScreen.main {
                w.setFrame(screen.visibleFrame, display: true, animate: true)
            }
        } else if let f = savedFrame {
            w.setFrame(f, display: true, animate: true)
            savedFrame = nil
        }
        #endif
    }

    // MARK: - iOS 辅助

    #if os(iOS)
    /// 从当前最顶层的 VC 取 window（WKWebView 场景下必须从 keyWindow 往上找）
    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })
            ?? scenes.first?.windows.first
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController { vc = presented }
        if let nav = vc as? UINavigationController { vc = nav.visibleViewController }
        else if let tab = vc as? UITabBarController { vc = tab.selectedViewController }
        return vc
    }

    /// 保活的 picker delegate（否则回调还没来 delegate 就被回收）
    private static var activePickerDelegate: AnyObject?
    /// 保活 security-scoped URL（本会话内保持访问权限；重启后失效）
    private static var scopedURLs: [URL] = []

    private static func retainSecurityScoped(_ url: URL) {
        if url.startAccessingSecurityScopedResource() {
            scopedURLs.append(url)
        }
    }

    /// 给别的模块用：把已经解析出来的 security-scoped URL 申请成可访问，
    /// 并在本会话内一直留着（文件夹书签恢复走这里，见 LibraryScanner.restoreScopedIfNeeded）
    static func adoptSecurityScoped(_ url: URL) {
        retainSecurityScoped(url)
    }

    /// 通用 async/await 包装的 UIDocumentPickerViewController
    /// - 取消时返回 []（不会卡住 continuation）
    private static func presentDocumentPicker(types: [UTType],
                                              asCopy: Bool,
                                              multiple: Bool) async -> [URL] {
        await withCheckedContinuation { (cont: CheckedContinuation<[URL], Never>) in
            DispatchQueue.main.async {
                guard let top = topViewController() else {
                    fputs("[Platform] 没有可用的顶层 VC，无法弹出文件选择器\n", stderr)
                    cont.resume(returning: [])
                    return
                }
                let picker = UIDocumentPickerViewController(forOpeningContentTypes: types,
                                                            asCopy: asCopy)
                picker.allowsMultipleSelection = multiple
                let del = PlatformDocumentPickerDelegate { urls in
                    cont.resume(returning: urls)
                }
                activePickerDelegate = del
                picker.delegate = del
                top.present(picker, animated: true)
            }
        }
    }

    /// 同名文件已存在时加 (1)(2)… 后缀
    private static func uniqueURL(in dir: URL, name: String) -> URL {
        let fm = FileManager.default
        let first = dir.appendingPathComponent(name)
        if !fm.fileExists(atPath: first.path) { return first }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 1
        while true {
            let candidate = ext.isEmpty
                ? "\(base) (\(n))"
                : "\(base) (\(n)).\(ext)"
            let u = dir.appendingPathComponent(candidate)
            if !fm.fileExists(atPath: u.path) { return u }
            n += 1
        }
    }
    #endif
}

#if os(iOS)
/// UIDocumentPicker 的 delegate：选中/取消都只回调一次
private final class PlatformDocumentPickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let onFinish: ([URL]) -> Void
    private var finished = false

    init(onFinish: @escaping ([URL]) -> Void) {
        self.onFinish = onFinish
    }

    private func finish(_ urls: [URL]) {
        guard !finished else { return }
        finished = true
        onFinish(urls)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        finish(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish([])
    }
}
#endif
