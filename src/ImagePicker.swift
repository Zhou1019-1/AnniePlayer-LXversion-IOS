// 图片选择（仅 iOS）—— 主题背景图 / 自定义封面用
//
// 网页调用 window.mine.pickImage() → Bridge 先弹来源选择（actionSheet）：
//   · 从相册选择 → PHPickerViewController（filter = .images / limit = 1，不申请相册权限）
//   · 从文件选择 → UIDocumentPickerViewController（UTType.image / asCopy）
// 选中的图片统一写进 App 沙盒 `Library/Themes/<uuid>.<ext>`，返回绝对路径。
//
// 返回值语义（Bridge 转成 JSON）：
//   成功 {ok:true, path}；用户取消 {ok:false, cancelled:true}；失败 {ok:false, error}
//
// ⚠️ 整个文件用 #if os(iOS) 包住：macOS target 也编同一份 src/，不能让它看到 UIKit。
// ⚠️ iPad 上 actionSheet 必须给 popoverPresentationController 设 sourceView/sourceRect，
//    否则 present 时直接崩。

#if os(iOS)

import Foundation
import UIKit
import UniformTypeIdentifiers
import PhotosUI

enum ImagePicker {

    // MARK: - 沙盒目录

    /// 主题图片目录：`<App 沙盒>/Library/Themes/`
    /// 绝对路径形如：
    ///   /var/mobile/Containers/Data/Application/<UUID>/Library/Themes/<UUID>.jpg
    static var themesDirectory: URL {
        let fm = FileManager.default
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
        return library.appendingPathComponent("Themes", isDirectory: true)
    }

    /// 确保目录存在（首次选图时创建）
    @discardableResult
    static func ensureThemesDirectory() throws -> URL {
        let dir = themesDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 选择图片

    /// 保活 picker delegate（否则回调还没来 delegate 就被回收）
    private static var activeDelegate: AnyObject?

    /// 打开图片来源选择。
    /// - Parameters:
    ///   - presenter: 用来 present 的顶层 UIViewController
    ///   - completion: 成功返回沙盒内绝对路径；用户取消返回 nil
    static func pickImage(from presenter: UIViewController,
                          completion: @escaping (String?) -> Void) {
        pickImage(from: presenter, onResult: { path, _ in completion(path) })
    }

    /// 带错误原因的版本（Bridge 用它区分「取消」和「失败」）
    /// - onResult: (沙盒绝对路径 | nil, 错误原因 | nil)；取消时两者都是 nil
    static func pickImage(from presenter: UIViewController,
                          onResult: @escaping (String?, String?) -> Void) {
        let show = {
            let host = topMost(from: presenter)
            let sheet = UIAlertController(title: "选择图片来源",
                                          message: nil,
                                          preferredStyle: .actionSheet)

            // 相册（PHPicker：系统进程内选图，不需要相册权限）
            sheet.addAction(UIAlertAction(title: "从相册选择", style: .default) { _ in
                presentAfterSheetDismissal(from: presenter) { target in
                    presentPhotoPicker(from: target, onResult: onResult)
                }
            })

            // 文件（保留原有能力：iCloud / 本地 / 第三方网盘）
            sheet.addAction(UIAlertAction(title: "从文件选择", style: .default) { _ in
                presentAfterSheetDismissal(from: presenter) { target in
                    presentDocumentPicker(from: target, onResult: onResult)
                }
            })

            sheet.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in
                onResult(nil, nil)
            })

            // iPad：actionSheet 走 popover，必须给锚点，否则崩溃
            if let pop = sheet.popoverPresentationController {
                pop.sourceView = host.view
                let bounds = host.view.bounds
                pop.sourceRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }

            host.present(sheet, animated: true)
        }
        if Thread.isMainThread {
            show()
        } else {
            DispatchQueue.main.async(execute: show)
        }
    }

    /// 从 presenter 出发找最上层的 VC（跳过正在关闭的 actionSheet 之外的所有 modal）
    private static func topMost(from presenter: UIViewController) -> UIViewController {
        var host = presenter
        while let presented = host.presentedViewController {
            host = presented
        }
        return host
    }

    /// actionSheet 收起点选后会先做关闭动画，等它真正消失再 present 下一个 picker，
    /// 否则会报 "Attempt to present ... while a presentation is in progress" 而弹不出来。
    private static func presentAfterSheetDismissal(from presenter: UIViewController,
                                                   attempts: Int = 0,
                                                   _ body: @escaping (UIViewController) -> Void) {
        let host = topMost(from: presenter)
        if host is UIAlertController {
            if attempts < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    presentAfterSheetDismissal(from: presenter, attempts: attempts + 1, body)
                }
            } else {
                // 兜底：实在没消失就从它的父级弹
                body(host.presentingViewController ?? presenter)
            }
            return
        }
        body(host)
    }

    // MARK: - 相册（PHPicker）

    private static func presentPhotoPicker(from host: UIViewController,
                                           onResult: @escaping (String?, String?) -> Void) {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        // 尽量拿原图，避免系统二次转码
        config.preferredAssetRepresentationMode = .current

        let picker = PHPickerViewController(configuration: config)
        let delegate = PhotoDelegate(onResult: onResult)
        activeDelegate = delegate
        picker.delegate = delegate
        host.present(picker, animated: true)
    }

    // MARK: - 文件（UIDocumentPicker）

    private static func presentDocumentPicker(from host: UIViewController,
                                              onResult: @escaping (String?, String?) -> Void) {
        // ⚠️ asCopy: true：由系统先把文件拷进 App 的临时目录，
        //    避免 iCloud/网盘文件需要异步下载、security-scope 失效等坑。
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.image],
                                                    asCopy: true)
        picker.allowsMultipleSelection = false
        let delegate = DocumentDelegate(onResult: onResult)
        activeDelegate = delegate
        picker.delegate = delegate
        host.present(picker, animated: true)
    }

    // MARK: - 落盘

    /// 把用户选中的 URL 拷进 Library/Themes，返回沙盒内绝对路径
    static func copyIntoThemes(_ source: URL) throws -> String {
        try copyFile(at: source, extensionOverride: nil)
    }

    /// 文件拷贝落盘（ext 为空时沿用源文件扩展名）
    private static func copyFile(at source: URL,
                                 extensionOverride: String?) throws -> String {
        let dir = try ensureThemesDirectory()
        var ext = (extensionOverride ?? source.pathExtension).lowercased()
        if ext.isEmpty { ext = "jpg" }
        let name = UUID().uuidString + ".\(ext)"
        let target = dir.appendingPathComponent(name, isDirectory: false)

        // asCopy 的副本不需要 security scope，但外部 URL 需要；统一尝试一次
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        // 极端情况下选中的是目录（UTType.image 理论上不会）→ 拒绝
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir),
              !isDir.boolValue else {
            throw NSError(domain: "ImagePicker", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "选中的不是有效文件"])
        }
        try FileManager.default.copyItem(at: source, to: target)

        let attrs = try? FileManager.default.attributesOfItem(atPath: target.path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        if size <= 0 {
            try? FileManager.default.removeItem(at: target)
            throw NSError(domain: "ImagePicker", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "图片为空或读取失败"])
        }
        return target.path
    }

    /// 原始数据写入 Library/Themes（PHPicker 拿不到可靠文件 URL 时走这条路）
    static func saveData(_ data: Data, extension ext: String) throws -> String {
        guard !data.isEmpty else {
            throw NSError(domain: "ImagePicker", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "图片为空或读取失败"])
        }
        let dir = try ensureThemesDirectory()
        var suffix = ext.lowercased()
        if suffix.isEmpty { suffix = "jpg" }
        let target = dir.appendingPathComponent("\(UUID().uuidString).\(suffix)",
                                                isDirectory: false)
        try data.write(to: target, options: .atomic)
        return target.path
    }

    // MARK: - 删除主题图片

    /// iOS 沙盒里 `/var/mobile/...` 与 `/private/var/mobile/...` 是同一处，
    /// 但 `resolvingSymlinksInPath()` 两侧解不解得到 `/private` 前缀并不保证一致，
    /// 所以比较前先统一剥掉 `/private` 前缀（只处理 `/private/var/`，其它路径不动）。
    private static func normalizeSandboxPath(_ p: String) -> String {
        if p.hasPrefix("/private/var/") { return String(p.dropFirst("/private".count)) }
        return p
    }

    /// 只允许删除 `Library/Themes/` 下的文件（防止网页传任意路径误删用户数据）
    static func deleteTheme(path: String) -> (ok: Bool, error: String?) {
        let raw = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return (false, "path 为空") }

        let fm = FileManager.default
        let dirPath = normalizeSandboxPath(
            themesDirectory.standardizedFileURL.resolvingSymlinksInPath().path)
        let target = URL(fileURLWithPath: raw, isDirectory: false)
            .standardizedFileURL.resolvingSymlinksInPath()
        // 比对用归一化路径；真正落盘操作仍用解析后的 target
        let targetPath = normalizeSandboxPath(target.path)

        // 必须严格位于 Themes 目录内，且不能是目录本身
        let prefix = dirPath.hasSuffix("/") ? dirPath : dirPath + "/"
        guard targetPath.hasPrefix(prefix), targetPath != prefix else {
            return (false, "只允许删除 Library/Themes/ 下的文件")
        }
        guard fm.fileExists(atPath: targetPath) else {
            return (false, "文件不存在")
        }
        var isDir: ObjCBool = false
        fm.fileExists(atPath: targetPath, isDirectory: &isDir)
        guard !isDir.boolValue else { return (false, "目标是目录，拒绝删除") }

        do {
            try fm.removeItem(atPath: targetPath)
            return (true, nil)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: - 扩展名推断

    /// 从 item provider 的类型标识推断扩展名（优先已注册的 image 类型）
    fileprivate static func preferredExtension(for provider: NSItemProvider) -> String {
        for id in provider.registeredTypeIdentifiers {
            guard let type = UTType(id), type.conforms(to: .image),
                  let ext = type.preferredFilenameExtension, !ext.isEmpty else { continue }
            return ext.lowercased()
        }
        if let type = UTType(UTType.image.identifier),
           let ext = type.preferredFilenameExtension {
            return ext.lowercased()
        }
        return "jpg"
    }

    // MARK: - UIDocumentPickerDelegate

    private final class DocumentDelegate: NSObject, UIDocumentPickerDelegate {
        private let onResult: (String?, String?) -> Void
        private var finished = false

        init(onResult: @escaping (String?, String?) -> Void) {
            self.onResult = onResult
        }

        private func finish(_ path: String?, _ error: String?) {
            guard !finished else { return }
            finished = true
            onResult(path, error)
        }

        func documentPicker(_ controller: UIDocumentPickerViewController,
                            didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                finish(nil, nil)   // 没拿到文件按取消处理
                return
            }
            do {
                finish(try ImagePicker.copyIntoThemes(url), nil)
            } catch {
                fputs("[ImagePicker] 拷贝失败: \(error.localizedDescription)\n", stderr)
                finish(nil, error.localizedDescription)
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish(nil, nil)
        }
    }

    // MARK: - PHPickerViewControllerDelegate

    private final class PhotoDelegate: NSObject, PHPickerViewControllerDelegate {
        private let onResult: (String?, String?) -> Void
        private var finished = false

        init(onResult: @escaping (String?, String?) -> Void) {
            self.onResult = onResult
        }

        private func finish(_ path: String?, _ error: String?) {
            let deliver = {
                guard !self.finished else { return }
                self.finished = true
                self.onResult(path, error)
            }
            if Thread.isMainThread {
                deliver()
            } else {
                DispatchQueue.main.async(execute: deliver)
            }
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)

            // 没选任何图 = 用户取消
            guard let provider = results.first?.itemProvider else {
                finish(nil, nil)
                return
            }

            // 优先 loadFileRepresentation：拿系统给的原文件副本，
            // ⚠️ 该临时文件在回调返回后即被删除，必须在回调内同步拷完。
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, error in
                if let url {
                    let ext = ImagePicker.preferredExtension(for: provider)
                    do {
                        let path = try ImagePicker.copyFile(at: url, extensionOverride: ext)
                        self.finish(path, nil)
                        return
                    } catch {
                        fputs("[ImagePicker] 相册文件拷贝失败: \(error.localizedDescription)\n", stderr)
                        // 落到 loadDataRepresentation 再试一次
                    }
                } else if let error {
                    fputs("[ImagePicker] loadFileRepresentation 失败: \(error.localizedDescription)\n", stderr)
                }

                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, dataError in
                    if let data {
                        do {
                            let path = try ImagePicker.saveData(
                                data,
                                extension: ImagePicker.preferredExtension(for: provider))
                            self.finish(path, nil)
                        } catch {
                            fputs("[ImagePicker] 相册数据写入失败: \(error.localizedDescription)\n", stderr)
                            self.finish(nil, error.localizedDescription)
                        }
                    } else {
                        let reason = dataError?.localizedDescription ?? "读取相册图片失败"
                        fputs("[ImagePicker] 读取相册图片失败: \(reason)\n", stderr)
                        self.finish(nil, reason)
                    }
                }
            }
        }
    }
}

#endif
