// 音频后处理（macOS）：高质量重采样预转换 / 整轨预载 / DSD DoP 打包
//
// 2026-11-17（Windows 对齐第二阶段）：
//   · resample.set：Windows 版有「标准 / 高质量(SRC 算法)」两档。macOS 上引擎内部
//     重采样由 AVAudioEngine 主混音器完成，质量档位不可调 —— 所以这里做真实实现：
//     hq=true 且确实需要重采样时，先把整轨用 AVAudioConverter（高质量算法）预转成
//     设备采样率并缓存，播放的是「不再需要重采样」的文件；hq=false 保持系统混音器
//     的默认重采样。两档是两条真实不同的处理路径，不是假开关。
//   · preload：把整轨顺序读一遍，把文件内容读进系统文件缓存（真实内存驻留），
//     之后 AVAudioFile 的读取全部命中缓存 —— 机械盘/网络盘切歌不再踩盘。
//     （不复制进 App 堆：避免 24/192 大文件把内存吃爆；语义与 Windows「预载到内存」
//      在效果上一致：读盘代价提前付掉。报告里会写清这个差别。）
//   · DSD DoP：把 DSD 位流按 DoP 规范打包成 24bit PCM（176.4/352.8/705.6kHz），
//     交给独占输出；设备不支持目标采样率时明确回落 PCM 软解。
//     Native DSD 在 macOS CoreAudio 没有标准格式，resample/dsd.setMode 会如实
//     applied:false，不假装。

import Foundation
import AVFoundation

#if os(macOS)

// MARK: - 高质量重采样预转换

final class ResampleCache {
    final class Result {
        var ok = false
        var path = ""
        var rate: Double = 0
        var error: String?
        var fromCache = false
    }

    static let shared = ResampleCache()
    private init() {}

    static var cacheDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AnnieMac/resample", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cachePath(src: String, rate: Double, hq: Bool) -> String {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: src)) ?? [:]
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? Int64) ?? 0
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ s: String) { for by in s.utf8 { h ^= UInt64(by); h = h &* 0x100_0000_01b3 } }
        mix(src); mix("|\(mtime)|\(size)|\(Int(rate))|\(hq ? "hq" : "std")")
        return cacheDir.appendingPathComponent(String(format: "rs-%016llx.caf", h)).path
    }

    /// 命中缓存直接返回；否则用 AVAudioConverter 预转整轨（标准/高质量算法由 hq 决定）
    func convert(src: String, targetRate: Double, hq: Bool,
                 progress: ((Double) -> Void)? = nil) -> Result {
        let r = Result()
        r.rate = targetRate
        let outPath = Self.cachePath(src: src, rate: targetRate, hq: hq)
        if let sz = (try? FileManager.default.attributesOfItem(atPath: outPath))?[.size] as? Int64,
           sz > 4096 {
            r.ok = true
            r.path = outPath
            r.fromCache = true
            return r
        }

        let srcURL = URL(fileURLWithPath: src)
        let inFile: AVAudioFile
        do { inFile = try AVAudioFile(forReading: srcURL) } catch {
            r.error = "打不开源文件：\(error.localizedDescription)"
            return r
        }
        let srcFmt = inFile.processingFormat
        let srcFrames = inFile.length
        guard srcFmt.sampleRate > 0, srcFrames > 0 else {
            r.error = "源文件没有音频数据"
            return r
        }
        guard let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: targetRate, channels: 2,
                                         interleaved: false) else {
            r.error = "无法创建 \(Int(targetRate))Hz 输出格式"
            return r
        }
        guard let conv = AVAudioConverter(from: srcFmt, to: outFmt) else {
            r.error = "无法创建重采样转换器"
            return r
        }
        // 质量档位：hq = 最高质量 + mastering 算法；标准 = 中等质量 + normal
        if hq {
            conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
        } else {
            conv.sampleRateConverterQuality = AVAudioQuality.medium.rawValue
            conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
        }

        let tmpPath = outPath + ".part-\(getpid())-\(UInt32.random(in: 0..<UInt32.max))"
        try? FileManager.default.removeItem(atPath: tmpPath)
        let outFile: AVAudioFile
        do {
            outFile = try AVAudioFile(forWriting: URL(fileURLWithPath: tmpPath),
                                      settings: outFmt.settings,
                                      commonFormat: .pcmFormatFloat32,
                                      interleaved: false)
        } catch {
            r.error = "无法创建输出文件：\(error.localizedDescription)"
            return r
        }

        let ratio = targetRate / srcFmt.sampleRate
        let block: AVAudioFrameCount = 16384
        let outCap = AVAudioFrameCount(Double(block) * ratio) + 4096
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: block),
              let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCap) else {
            r.error = "无法分配重采样缓冲"
            try? FileManager.default.removeItem(atPath: tmpPath)
            return r
        }

        var done = false
        while !done {
            inBuf.frameLength = 0
            do { try inFile.read(into: inBuf, frameCount: block) } catch {
                r.error = "读取源文件失败：\(error.localizedDescription)"
                try? FileManager.default.removeItem(atPath: tmpPath)
                return r
            }
            let got = inBuf.frameLength
            if got == 0 { break }
            let last = got < block || inFile.framePosition >= srcFrames

            outBuf.frameLength = 0
            var supplied = false
            var convErr: NSError?
            let status = conv.convert(to: outBuf, error: &convErr) { _, statusPtr in
                if supplied {
                    statusPtr.pointee = last ? .endOfStream : .noDataNow
                    return nil
                }
                supplied = true
                statusPtr.pointee = .haveData
                return inBuf
            }
            if status == .error {
                r.error = "重采样失败：\(convErr?.localizedDescription ?? "未知错误")"
                try? FileManager.default.removeItem(atPath: tmpPath)
                return r
            }
            if outBuf.frameLength > 0 {
                do { try outFile.write(from: outBuf) } catch {
                    r.error = "写入重采样文件失败：\(error.localizedDescription)"
                    try? FileManager.default.removeItem(atPath: tmpPath)
                    return r
                }
            }
            if let p = progress {
                let frac = srcFrames > 0 ? Double(inFile.framePosition) / Double(srcFrames) : 1
                p(min(1, frac))
            }
            if last { done = true }
        }
        // 冲掉转换器尾部延迟
        outBuf.frameLength = 0
        var tailErr: NSError?
        _ = conv.convert(to: outBuf, error: &tailErr) { _, statusPtr in
            statusPtr.pointee = .endOfStream
            return nil
        }
        if outBuf.frameLength > 0 { try? outFile.write(from: outBuf) }

        try? FileManager.default.removeItem(atPath: outPath)
        do { try FileManager.default.moveItem(atPath: tmpPath, toPath: outPath) } catch {
            r.error = "保存重采样缓存失败：\(error.localizedDescription)"
            return r
        }
        progress?(1.0)
        r.ok = true
        r.path = outPath
        return r
    }
}

// MARK: - 整轨预载（读进系统文件缓存）

final class FilePreloader {
    static let shared = FilePreloader()
    private init() {}

    /// 已预载的 path → (size, mtime)
    private var warmed: [String: String] = [:]
    private let lock = NSLock()

    private func key(_ path: String) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (a[.size] as? Int64) ?? 0
        let mtime = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)|\(mtime)"
    }

    func isWarm(_ path: String) -> Bool {
        guard let k = key(path) else { return false }
        lock.lock(); defer { lock.unlock() }
        return warmed[path] == k
    }

    /// 顺序读完整个文件（1MB 一块），把内容读进系统文件缓存。返回是否成功。
    @discardableResult
    func warm(path: String, progress: ((Double) -> Void)? = nil) -> Bool {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path),
              let size = a[.size] as? Int64, size > 0, size <= 3 * 1024 * 1024 * 1024,
              let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }
        var read: Int64 = 0
        let chunk = 1024 * 1024
        while true {
            let d = (try? fh.read(upToCount: chunk)) ?? nil
            guard let data = d, !data.isEmpty else { break }
            read += Int64(data.count)
            if let p = progress { p(min(1, Double(read) / Double(size))) }
            if data.count < chunk { break }
        }
        guard read >= size else { return false }
        if let k = key(path) {
            lock.lock(); warmed[path] = k; lock.unlock()
        }
        return true
    }
}

// MARK: - DSD DoP 打包

/// DoP（DSD over PCM）1.0：每帧 24bit，最高字节是标记（0x05/0xFA 逐帧交替），
/// 低 16bit 是该帧的 DSD 数据（每声道 2 字节）。DSD64 → 176.4kHz，DSD128 → 352.8kHz，
/// DSD256 → 705.6kHz。落在 24bit PCM 容器里，因此要求输出链路是整数 PCM 直通。
final class DsdDoP {
    static let shared = DsdDoP()
    private init() {}

    final class Result {
        var ok = false
        var path = ""
        var rate: Double = 0
        var duration: Double = 0
        var error: String?
        var fromCache = false
    }

    static var cacheDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AnnieMac/dop", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func targetRate(for info: DsdFileInfo) -> Double {
        // DSD 采样率 / 16（每 16 个 1bit 装一个 24bit 帧）
        Double(info.sampleRate) / 16.0
    }

    static func cachePath(src: String, info: DsdFileInfo) -> String {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: src)) ?? [:]
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? Int64) ?? 0
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ s: String) { for by in s.utf8 { h ^= UInt64(by); h = h &* 0x100_0000_01b3 } }
        mix(src); mix("|\(mtime)|\(size)|dop|\(info.sampleRate)|\(info.sampleCount)")
        return cacheDir.appendingPathComponent(String(format: "dop-%016llx.wav", h)).path
    }

    /// 写一个 DoP 帧：24bit / 两声道 / 小端序。marker<<16 | b0<<8 | b1（b0 为位流前 8 位）
    private func putFrame(_ batch: inout [UInt8], _ marker: UInt32,
                          _ l0: UInt8, _ l1: UInt8, _ r0: UInt8, _ r1: UInt8) {
        let lw: UInt32 = (marker << 16) | (UInt32(l0) << 8) | UInt32(l1)
        let rw: UInt32 = (marker << 16) | (UInt32(r0) << 8) | UInt32(r1)
        batch.append(UInt8(lw & 0xFF)); batch.append(UInt8((lw >> 8) & 0xFF)); batch.append(UInt8((lw >> 16) & 0xFF))
        batch.append(UInt8(rw & 0xFF)); batch.append(UInt8((rw >> 8) & 0xFF)); batch.append(UInt8((rw >> 16) & 0xFF))
    }

    /// 把 DSD 文件打包成 DoP WAV（24bit / 目标采样率 / 立体声）
    func pack(src: String, info: DsdFileInfo, progress: ((Double) -> Void)? = nil) -> Result {
        let r = Result()
        r.rate = Self.targetRate(for: info)
        r.duration = info.duration
        let outPath = Self.cachePath(src: src, info: info)
        if let sz = (try? FileManager.default.attributesOfItem(atPath: outPath))?[.size] as? Int64,
           sz > 44 {
            r.ok = true; r.path = outPath; r.fromCache = true
            return r
        }
        guard info.level <= 4 else {
            r.error = "DSD512 的 DoP 需要 1411kHz 输出，当前不尝试"
            return r
        }
        guard let fh = FileHandle(forReadingAtPath: src) else {
            r.error = "打不开 DSD 文件"
            return r
        }
        defer { try? fh.close() }
        try? fh.seek(toOffset: UInt64(info.dataOffset))

        let ch = info.channels
        let blockSize = max(1, info.blockSize)
        let bytesPerCh = info.dataBytes / ch
        let frames = bytesPerCh / 2                 // 每帧 2 字节 DSD/声道
        guard frames > 0 else { r.error = "DSD 数据为空"; return r }

        let tmp = outPath + ".part-\(getpid())-\(UInt32.random(in: 0..<UInt32.max))"
        try? FileManager.default.removeItem(atPath: tmp)
        guard FileManager.default.createFile(atPath: tmp, contents: nil),
              let out = try? FileHandle(forWritingTo: URL(fileURLWithPath: tmp)) else {
            r.error = "无法创建 DoP 输出文件"
            return r
        }
        var ok = false
        defer {
            try? out.close()
            if !ok { try? FileManager.default.removeItem(atPath: tmp) }
        }
        // 先写占位头，最后回填
        try? out.write(contentsOf: Self.wavHeader24(rate: Int(r.rate), dataBytes: Int64(frames * 6)))

        // DSF：每声道 blockSize 字节一块，块内连续；DFF（blockSize==1）：逐字节按声道交错。
        // 每帧 = 每声道 2 字节 DSD。DSF 的位序是「字节内 LSB 在前」，DoP 载荷要求
        // 按位流顺序（MSB 在前）呈现，所以 DSF 每字节先做位反转。
        let framesPerRead = 2048
        var frameIdx = 0
        var written: Int64 = 0
        var batch = [UInt8]()
        batch.reserveCapacity(1 << 20)
        let blocked = blockSize > 1
        let blockFrames = max(1, blockSize / 2)
        let reverseBits: (UInt8) -> UInt8 = { b in
            var v = b
            var r: UInt8 = 0
            for _ in 0..<8 { r = (r << 1) | (v & 1); v >>= 1 }
            return r
        }
        let fix = { (x: UInt8) -> UInt8 in info.lsbFirst ? reverseBits(x) : x }

        while frameIdx < frames {
            let nf = min(blocked ? blockFrames : framesPerRead, frames - frameIdx)
            let needBytes = blocked ? blockSize * ch : nf * 2 * ch
            guard let d = try? fh.read(upToCount: needBytes), !d.isEmpty else { break }
            let bytes = [UInt8](d)
            if blocked {
                guard bytes.count >= blockSize * ch else { break }
                for f in 0..<nf {
                    let marker: UInt32 = (frameIdx & 1) == 0 ? 0x05 : 0xFA
                    let o = f * 2
                    let l0 = fix(bytes[o])
                    let l1 = fix(bytes[o + 1])
                    let rIdx = blockSize
                    let r0 = fix(bytes[rIdx + o])
                    let r1 = fix(bytes[rIdx + o + 1])
                    putFrame(&batch, marker, l0, l1, r0, r1)
                    frameIdx += 1
                }
            } else {
                let got = bytes.count / (2 * ch)
                let n = min(nf, got)
                guard n > 0 else { break }
                for f in 0..<n {
                    let marker: UInt32 = (frameIdx & 1) == 0 ? 0x05 : 0xFA
                    let o0 = f * 2 * ch
                    let o1 = o0 + ch
                    let l0 = fix(bytes[o0])
                    let l1 = fix(bytes[o1])
                    let r0 = fix(bytes[o0 + 1])
                    let r1 = fix(bytes[o1 + 1])
                    putFrame(&batch, marker, l0, l1, r0, r1)
                    frameIdx += 1
                }
            }
            written = Int64(frameIdx * 6)
            if batch.count >= (1 << 20) {
                try? out.write(contentsOf: batch)
                batch.removeAll(keepingCapacity: true)
                if let p = progress { p(min(1, Double(frameIdx) / Double(frames))) }
            }
        }
        if !batch.isEmpty { try? out.write(contentsOf: batch) }
        try? out.seek(toOffset: 0)
        try? out.write(contentsOf: Self.wavHeader24(rate: Int(r.rate), dataBytes: written))
        try? out.synchronize()
        try? out.close()
        try? FileManager.default.removeItem(atPath: outPath)
        do { try FileManager.default.moveItem(atPath: tmp, toPath: outPath) } catch {
            r.error = "保存 DoP 文件失败：\(error.localizedDescription)"
            return r
        }
        ok = true
        progress?(1.0)
        r.ok = true
        r.path = outPath
        return r
    }

    static func wavHeader24(rate: Int, dataBytes: Int64) -> Data {
        var h = Data()
        func le32(_ v: UInt32) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
        }
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)] }
        let byteRate = UInt32(rate * 2 * 3)
        h.append(contentsOf: Array("RIFF".utf8))
        h.append(contentsOf: le32(UInt32(36 + dataBytes)))
        h.append(contentsOf: Array("WAVEfmt ".utf8))
        h.append(contentsOf: le32(16))
        h.append(contentsOf: le16(1))          // PCM
        h.append(contentsOf: le16(2))          // 2ch
        h.append(contentsOf: le32(UInt32(rate)))
        h.append(contentsOf: le32(byteRate))
        h.append(contentsOf: le16(6))          // block align
        h.append(contentsOf: le16(24))         // bits
        h.append(contentsOf: Array("data".utf8))
        h.append(contentsOf: le32(UInt32(dataBytes)))
        return h
    }

    /// 反向解包（只用于自测/诊断：把 DoP WAV 还原成 DSD 位流）
    func unpack(dopPath: String) -> (ok: Bool, sampleRate: Double, bytesPerCh: [[UInt8]], error: String?) {
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: dopPath)) else {
            return (false, 0, [], "打不开 DoP 文件")
        }
        let fmt = f.processingFormat
        let n = Int(f.length)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)) else {
            return (false, 0, [], "无法分配缓冲")
        }
        do { try f.read(into: buf) } catch { return (false, 0, [], "读取失败") }
        guard let fc = buf.floatChannelData else { return (false, 0, [], "没有 float 数据") }
        var l = [UInt8](repeating: 0, count: n * 2)
        var r = [UInt8](repeating: 0, count: n * 2)
        for i in 0..<n {
            // float32 ↔ 24bit 整数：engine 内部就是 float32，往返可验证是否无损
            let li = Int32((fc[0][i] * 8_388_607.0).rounded())
            let ri = Int32((fc[1][i] * 8_388_607.0).rounded())
            // 还原成位流顺序：word 的 bit15..8 是前 8 位（b0），bit7..0 是后 8 位（b1）
            l[i * 2] = UInt8(truncatingIfNeeded: (li >> 8) & 0xFF)
            l[i * 2 + 1] = UInt8(truncatingIfNeeded: li & 0xFF)
            r[i * 2] = UInt8(truncatingIfNeeded: (ri >> 8) & 0xFF)
            r[i * 2 + 1] = UInt8(truncatingIfNeeded: ri & 0xFF)
        }
        return (true, fmt.sampleRate, [l, r], nil)
    }
}

#endif
