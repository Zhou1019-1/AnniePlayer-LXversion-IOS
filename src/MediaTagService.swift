// 媒体标签编辑服务（编辑标签 / 选择封面 / 在 Finder 中显示 / BPM）
//
// ⚠️ 为什么需要（2026-10-23）：
//   歌曲右键菜单（「歌曲操作」）里的多项功能都调了 Bridge 方法，但这些方法
//   只在前端存在调用、后端 dispatch 里**完全没有实现**，点击后落到 default 返回空：
//     · 编辑标签…          → tagEdit / tagEditBatch / tagPickCover
//     · 打开文件位置        → showItemInFolder（连 allMethods 都没注册）
//     · 在线匹配歌词/封面…  → matchSearch / matchApply / matchBatchStart
//   macOS 用 ffmpeg 写标签（支持 mp3 / m4a / flac / wav 等，-c copy 不重新编码，无损）。
//
// ⚠️ 2026-11-11 iOS 移植：
//   iOS 不能起子进程、没有 ffmpeg → 改用 AVFoundation（AVAssetExportSession +
//   AVMutableMetadataItem）写 m4a / mp4 的标题/艺术家/专辑/年份/流派/曲号/封面。
//   其它格式（mp3/flac/wav…）明确返回「iOS 版暂不支持写该格式标签」，不静默成功。

import Foundation
import AVFoundation
#if os(macOS)
import AppKit
#else
import CoreMedia
#endif

/// 媒体标签编辑
final class MediaTagService {
    static let shared = MediaTagService()

    private init() {}

    // MARK: - 在 Finder / 文件 App 中显示

    func showItemInFolder(path: String) -> [String: Any] {
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else {
            return ["ok": false, "reason": "文件不存在"]
        }
        #if os(macOS)
        Platform.revealInFileManager(path: path)
        #else
        // iOS 没有 Finder → 用分享面板兜底（用户可存到「文件」或发给别人）
        Platform.shareFile(path: path)
        #endif
        return ["ok": true]
    }

    // MARK: - 选择封面文件

    /// 打开文件选择框，返回选中图片的路径（取消返回空字符串）
    func pickCover() async -> String {
        await Platform.pickImageFile(prompt: "选择封面图片（jpg / png / webp）") ?? ""
    }

    // MARK: - 编辑标签

    /// 单个文件写标签
    /// payload: {path, title, artist, album, albumArtist, genre, date,
    ///           track, disc, composer, publisher, comment, coverFile}
    func tagEdit(_ payload: [String: Any]) async -> [String: Any] {
        guard let path = payload["path"] as? String, !path.isEmpty else {
            return ["ok": false, "reason": "缺少文件路径"]
        }
        guard FileManager.default.fileExists(atPath: path) else {
            return ["ok": false, "reason": "文件不存在：\(path)"]
        }
        #if os(macOS)
        let result = writeTags(path: path, fields: payload,
                               coverFile: payload["coverFile"] as? String)
        return result
        #else
        return await writeTagsAVFoundation(path: path, fields: payload,
                                           coverFile: payload["coverFile"] as? String)
        #endif
    }

    /// 批量写标签
    /// payload: {paths:[...], fields:{...}, coverFile}
    func tagEditBatch(_ payload: [String: Any]) async -> [String: Any] {
        let paths = (payload["paths"] as? [String]) ?? []
        let fields = (payload["fields"] as? [String: Any]) ?? [:]
        let coverFile = payload["coverFile"] as? String
        guard !paths.isEmpty else { return ["ok": false, "reason": "没有选中文件", "results": []] }
        #if os(macOS)
        // ffmpeg 一个都没有 → 整批明确失败（不要逐首报同一个错，前端只显示第一条）
        if FFmpegTool.shared.ffmpegPath() == nil {
            let reason = "缺少 ffmpeg，无法写入标签。请先安装 ffmpeg（brew install ffmpeg），"
                + "或使用内置 ffmpeg 的安装包。"
            return ["ok": false, "reason": reason,
                    "results": paths.map { ["path": $0, "ok": false, "reason": reason] },
                    "okCount": 0]
        }
        #endif
        var results: [[String: Any]] = []
        var okCount = 0
        for p in paths {
            guard FileManager.default.fileExists(atPath: p) else {
                results.append(["path": p, "ok": false, "reason": "文件不存在"])
                continue
            }
            #if os(macOS)
            let r = writeTags(path: p, fields: fields, coverFile: coverFile)
            #else
            let r = await writeTagsAVFoundation(path: p, fields: fields, coverFile: coverFile)
            #endif
            var item: [String: Any] = ["path": p, "ok": (r["ok"] as? Bool) ?? false]
            if let reason = r["reason"] as? String { item["reason"] = reason }
            if item["ok"] as? Bool == true { okCount += 1 }
            results.append(item)
        }
        return ["ok": okCount > 0, "results": results, "okCount": okCount]
    }

    #if os(macOS)

    // MARK: - 写标签（macOS：ffmpeg -c copy，交给 TagWriter 统一下载/编辑器两条链路）

    /// 单个文件写标签
    ///
    /// 与下载嵌入共用 `TagWriter`：同一个实现、同样的格式支持、同样的文件头校验。
    /// - 11 字段：title / artist / album / albumArtist / genre / date / track / disc /
    ///   composer / publisher / comment
    /// - 封面：payload["coverFile"] 指向图片；不传则保留文件原有封面
    /// - CUE / ISO：明确拒绝（分轨索引 / 镜像不能直接写标签）
    private func writeTags(path: String, fields: [String: Any],
                           coverFile: String?) -> [String: Any] {
        // 明确拒绝的容器（在 TagWriter 里也挡一道，这里先给更具体的提示）
        let ext = (path as NSString).pathExtension.lowercased()
        if let why = TagWriter.rejectedExts[ext] {
            return ["ok": false, "reason": why, "path": path]
        }
        guard FFmpegTool.shared.ffmpegPath() != nil else {
            return ["ok": false, "path": path,
                    "reason": "缺少 ffmpeg，无法写入标签。请先安装 ffmpeg（brew install ffmpeg），"
                        + "或使用内置 ffmpeg 的安装包。"]
        }
        let r = TagWriter.write(path: path, fields: fields, coverFile: coverFile)
        var out: [String: Any] = ["ok": r.ok, "path": path]
        if let why = r.reason { out["reason"] = why }
        if let d = r.detail, !d.isEmpty { out["detail"] = d }
        out["changed"] = r.changed
        return out
    }

    #else

    // MARK: - AVFoundation 写标签（iOS）

    /// iOS 用 AVAssetExportSession 重新导出并写入元数据。
    ///
    /// 支持容器：m4a（音频）/ mp4（含视频）
    /// 支持字段：标题 / 艺术家 / 专辑 / 年份 / 流派 / 曲号 / 封面
    /// ⚠️ 已知代价：m4a 走 AVAssetExportPresetAppleM4A，音频会被转成 AAC
    ///    （iOS 没有无损 copy 写标签的公开 API）；mp4 走 passthrough。
    private func writeTagsAVFoundation(path: String, fields: [String: Any],
                                       coverFile: String?) async -> [String: Any] {
        let fm = FileManager.default
        let ext = (path as NSString).pathExtension.lowercased()
        guard ext == "m4a" || ext == "mp4" else {
            return ["ok": false,
                    "reason": "iOS 版暂不支持写该格式标签（仅支持 m4a / mp4，当前 .\(ext)）"]
        }

        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let hasVideo = !asset.tracks(withMediaType: .video).isEmpty
        let values = Self.metadataFields(fields, coverFile: coverFile)
        guard !values.isEmpty else {
            return ["ok": false, "reason": "没有要写入的字段"]
        }

        let preset = (hasVideo && ext == "mp4")
            ? AVAssetExportPresetPassthrough
            : AVAssetExportPresetAppleM4A
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            return ["ok": false, "reason": "无法创建导出会话（该文件不支持 \(preset)）"]
        }

        let dir = (path as NSString).deletingLastPathComponent
        let outExt = (preset == AVAssetExportPresetAppleM4A) ? "m4a" : "mp4"
        let tmpPath = (dir as NSString).appendingPathComponent(
            ".tagtmp-\(UUID().uuidString).\(outExt)")
        let tmpURL = URL(fileURLWithPath: tmpPath)
        try? fm.removeItem(at: tmpURL)

        session.outputURL = tmpURL
        session.outputFileType = (outExt == "m4a") ? .m4a : .mp4
        session.metadata = Self.buildMetadataItems(values)
        session.shouldOptimizeForNetworkUse = false

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { cont.resume() }
        }

        guard session.status == .completed, fm.fileExists(atPath: tmpPath) else {
            try? fm.removeItem(at: tmpURL)
            let reason = session.error?.localizedDescription
                ?? "导出未完成（status=\(session.status.rawValue)）"
            return ["ok": false, "reason": "写标签失败：\(reason)"]
        }
        // 替换原文件（原路径可能是 .mp4，输出扩展名不同也不影响覆盖）
        do {
            _ = try fm.replaceItemAt(URL(fileURLWithPath: path),
                                     withItemAt: tmpURL,
                                     backupItemName: nil, options: [])
            return ["ok": true, "path": path]
        } catch {
            do {
                try fm.removeItem(atPath: path)
                try fm.moveItem(atPath: tmpPath, toPath: path)
                return ["ok": true, "path": path]
            } catch {
                try? fm.removeItem(at: tmpURL)
                return ["ok": false, "reason": "写入失败：\(error.localizedDescription)"]
            }
        }
    }

    /// 收集要写的字段（UI 字段名 → 值），空值跳过
    private static func metadataFields(_ fields: [String: Any],
                                       coverFile: String?) -> [String: Any] {
        var out: [String: Any] = [:]
        for key in ["title", "artist", "album", "genre", "date", "track"] {
            if let v = fields[key] as? String, !v.isEmpty { out[key] = v }
        }
        if let cover = coverFile, !cover.isEmpty,
           FileManager.default.fileExists(atPath: cover),
           let data = try? Data(contentsOf: URL(fileURLWithPath: cover)) {
            out["coverData"] = data
        }
        return out
    }

    /// 组 AVMutableMetadataItem（common keys + iTunes trkn + 封面）
    private static func buildMetadataItems(_ values: [String: Any]) -> [AVMetadataItem] {
        var items: [AVMutableMetadataItem] = []
        let commonSpace = AVMetadataKeySpace.common

        func addCommon(_ key: AVMetadataKey, _ text: String) {
            let m = AVMutableMetadataItem()
            m.keySpace = commonSpace
            m.key = key.rawValue as NSString
            m.value = text as NSString
            items.append(m)
        }
        let keyMap: [(String, AVMetadataKey)] = [
            ("title", .commonKeyTitle),
            ("artist", .commonKeyArtist),
            ("album", .commonKeyAlbumName),
            ("genre", .commonKeyType),
            ("date", .commonKeyCreationDate),
        ]
        for (ui, key) in keyMap {
            if let v = values[ui] as? String, !v.isEmpty { addCommon(key, v) }
        }

        // 曲号：iTunes 原子 "trkn"（8 字节：00 00 序 序 总 总 00 00）
        if let trackStr = values["track"] as? String,
           let n = Int(trackStr.trimmingCharacters(in: .whitespaces)), n > 0, n < 65536 {
            let m = AVMutableMetadataItem()
            m.keySpace = AVMetadataKeySpace.iTunes
            m.key = "trkn" as NSString
            m.value = Data([0x00, 0x00,
                            UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF),
                            0x00, 0x00, 0x00, 0x00]) as NSData
            m.dataType = kCMMetadataBaseDataType_UInt8 as String
            items.append(m)
        }

        // 封面
        if let cover = values["coverData"] as? Data {
            let m = AVMutableMetadataItem()
            m.keySpace = commonSpace
            m.key = AVMetadataKey.commonKeyArtwork.rawValue as NSString
            m.value = cover as NSData
            m.dataType = kCMMetadataBaseDataType_JPEG as String
            items.append(m)
        }
        return items
    }

    #endif

    // MARK: - BPM

    private var bpmStore: [String: Double] = [:]
    private let bpmLock = NSLock()

    func bpmSet(_ map: [String: Double]) {
        bpmLock.lock(); defer { bpmLock.unlock() }
        for (k, v) in map { bpmStore[k] = v }
    }

    func bpmGet(_ path: String) -> Double {
        bpmLock.lock(); defer { bpmLock.unlock() }
        return bpmStore[path] ?? 0
    }
}
