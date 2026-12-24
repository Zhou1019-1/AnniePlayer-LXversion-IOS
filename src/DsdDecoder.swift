// DSD 原生软解码（DSF / DFF → PCM）
//
// ⚠️ 为什么需要（2026-11-13）：
//   Lite 版音频后端只有 AVFoundation。实测 AVURLAsset 打开 .dsf/.dff 直接
//   "This media format is not supported"（AVError -11828），所以以前点 DSD 文件
//   不播放、也不报错（静默失败）。ffmpeg 能解，但 Lite 的原则是不依赖外部工具。
//   这里用纯 Swift 实现「解析 + 1bit 流 → 抽取滤波 → PCM」，把 DSD 解成一份
//   临时 PCM（WAV），再交给原来的 AVPlayer 播放链路，进度/seek/歌词逻辑不用改。
//
// 算法：
//   · DSF：LSB-first 1bit；每 4096 字节一块，多声道按块交错
//   · DFF：FRM8 容器，MSB-first 1bit；多声道按字节交错（blockSize = 1）
//   · 1bit → ±1.0 float，Kaiser 窗低通 FIR 抽取到 176.4kHz（DSD64 16:1，
//     DSD128/256 自动 32:1 / 64:1，输出采样率始终 176.4k）
//   · 写 24bit PCM WAV；按「源文件路径+mtime+大小」缓存，二次播放秒开

import Foundation
#if canImport(AppKit)
import AppKit
#endif

// MARK: - 文件信息

struct DsdFileInfo {
    /// 声道数（>2 时只取前两个声道播放）
    var channels: Int
    /// DSD 基础采样率（2822400 / 5644800 / 11289600 …）
    var sampleRate: Int
    /// true = 每字节 LSB 在前（DSF），false = MSB 在前（DFF）
    var lsbFirst: Bool
    /// 每声道总 bit 数
    var sampleCount: Int
    /// DSF 的交错块大小（字节）；DFF 为 1
    var blockSize: Int
    /// 音频数据起始偏移
    var dataOffset: Int
    /// 音频数据总字节数（含所有声道）
    var dataBytes: Int
    /// DSD 等级：1 = DSD64，2 = DSD128，4 = DSD256，8 = DSD512
    var level: Int

    var duration: Double { sampleRate > 0 ? Double(sampleCount) / Double(sampleRate) : 0 }
    /// 解码后 PCM 采样率（DSD64/128/256… 统一 176.4k）
    var pcmRate: Int { 176_400 }
    /// 抽取比
    var decimation: Int { max(1, sampleRate / 176_400) }
    var formatName: String {
        switch level {
        case 1: return "DSD64"
        case 2: return "DSD128"
        case 4: return "DSD256"
        case 8: return "DSD512"
        default: return "DSD"
        }
    }
}

// MARK: - 解码器

final class DsdDecoder {
    static let shared = DsdDecoder()
    private init() {}

    struct Result {
        var ok: Bool
        var pcmPath: String = ""
        var pcmRate: Int = 176_400
        var channels: Int = 2
        var duration: Double = 0
        var info: DsdFileInfo?
        var error: String?
    }

    static func isDsd(path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "dsf" || ext == "dff"
    }

    // MARK: 解析

    /// 只读文件头，拿格式/时长（资料库/元数据用，不触发解码）
    func probe(path: String) -> DsdFileInfo? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 512 * 1024), head.count >= 16 else { return nil }
        return Self.parseHead(head)
    }

    private static func parseHead(_ head: Data) -> DsdFileInfo? {
        let b = [UInt8](head)
        guard b.count >= 16 else { return nil }
        let magic = String(bytes: b[0..<4], encoding: .ascii) ?? ""
        if magic == "DSD " { return parseDSF(b) }
        if magic == "FRM8" { return parseDFF(b) }
        return nil
    }

    private static func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= b.count else { return 0 }
        return UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    private static func le64(_ b: [UInt8], _ o: Int) -> UInt64 {
        guard o + 8 <= b.count else { return 0 }
        return UInt64(le32(b, o)) | UInt64(le32(b, o + 4)) << 32
    }
    private static func be64(_ b: [UInt8], _ o: Int) -> UInt64 {
        guard o + 8 <= b.count else { return 0 }
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(b[o + i]) }
        return v
    }
    private static func u32be(_ b: [UInt8], _ o: Int) -> UInt32 {
        guard o + 4 <= b.count else { return 0 }
        return UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
    }
    private static func ascii4(_ b: [UInt8], _ o: Int) -> String {
        guard o + 4 <= b.count else { return "" }
        return String(bytes: b[o..<o + 4], encoding: .ascii) ?? ""
    }

    /// DSF（Sony DSD Stream File）：DSD chunk(28) → fmt chunk(52) → data chunk
    private static func parseDSF(_ b: [UInt8]) -> DsdFileInfo? {
        guard b.count >= 96, ascii4(b, 0) == "DSD ", le64(b, 4) == 28 else { return nil }
        guard ascii4(b, 28) == "fmt " else { return nil }
        let chunkSize = Int(le64(b, 32))
        guard chunkSize >= 48, chunkSize <= 1024 else { return nil }
        let version = le32(b, 40)
        guard version == 1 || version == 2, le32(b, 44) == 0 else { return nil }
        let channels = Int(le32(b, 52))
        let rate = Int(le32(b, 56))
        let bits = le32(b, 60)
        let sampleCount = Int(le64(b, 64))
        let blockSize = Int(le32(b, 72))
        guard channels > 0, channels <= 8, rate >= 2_822_400, rate <= 45_158_400,
              blockSize > 0, sampleCount > 0, bits == 1 else { return nil }

        var dataOffset = -1
        var dataBytes = 0
        var scan = 28 + chunkSize
        while scan + 12 <= b.count {
            let tag = ascii4(b, scan)
            let sz = Int(le64(b, scan + 4))
            if tag == "data" { dataOffset = scan + 12; dataBytes = sz; break }
            if sz <= 0 || sz > 1 << 40 { break }
            scan += sz
        }
        guard dataOffset > 0, dataBytes > 0 else { return nil }
        return DsdFileInfo(channels: channels, sampleRate: rate, lsbFirst: true,
                           sampleCount: sampleCount, blockSize: blockSize,
                           dataOffset: dataOffset, dataBytes: dataBytes,
                           level: max(1, rate / 2_822_400))
    }

    /// DFF（FRM8 容器）：PROP（FS / CHNL / CMPR）+ DSD data
    private static func parseDFF(_ b: [UInt8]) -> DsdFileInfo? {
        guard ascii4(b, 0) == "FRM8", ascii4(b, 12) == "DSD " else { return nil }
        var p = 16
        var rate = 2_822_400
        var channels = 2
        var dataOffset = -1
        var dataBytes = 0
        while p + 12 <= b.count {
            let tag = ascii4(b, p)
            let sz = Int(be64(b, p + 4))
            p += 12
            if tag == "PROP" {
                let propEnd = p + sz
                guard p + 4 <= b.count else { break }
                p += 4   // "SND "
                while p + 12 <= b.count && p < propEnd {
                    let st = ascii4(b, p)
                    let ssz = Int(be64(b, p + 4))
                    let body = p + 12
                    if st == "FS  " {
                        rate = Int(u32be(b, body))
                    } else if st == "CHNL" {
                        let n = Int(u32be(b, body)) & 0xFFFF
                        if n > 0, n <= 8 { channels = n }
                    } else if st == "CMPR" {
                        if ascii4(b, body) != "DSD " { return nil }   // DST 压缩不支持
                    }
                    p += 12 + ssz + (ssz & 1)
                }
                p = propEnd
            } else if tag == "DSD " {
                dataOffset = p
                dataBytes = sz
                break
            } else {
                if sz <= 0 || sz > 1 << 40 { break }
                p += sz + (sz & 1)
            }
        }
        guard dataOffset > 0, dataBytes > 0, channels > 0,
              rate >= 2_822_400, rate <= 45_158_400 else { return nil }
        return DsdFileInfo(channels: channels, sampleRate: rate, lsbFirst: false,
                           sampleCount: (dataBytes / channels) * 8, blockSize: 1,
                           dataOffset: dataOffset, dataBytes: dataBytes,
                           level: max(1, rate / 2_822_400))
    }

    // MARK: 解码入口

    /// 解码为 PCM WAV（24bit）。命中缓存直接返回。
    /// - progress: 0…1 回调（在后台线程调用）
    func decodeToPCM(path: String, progress: ((Double) -> Void)? = nil) -> Result {
        guard let info = probe(path: path) else {
            return Result(ok: false, error: "不是有效的 DSF/DFF 文件（文件头解析失败）")
        }
        let source = URL(fileURLWithPath: path)
        let cachePath = Self.cachePath(for: source, info: info)
        if let size = (try? FileManager.default.attributesOfItem(atPath: cachePath))?[.size] as? Int64,
           size > 44 {
            return Result(ok: true, pcmPath: cachePath, pcmRate: info.pcmRate,
                          channels: 2, duration: info.duration, info: info)
        }
        let tmp = cachePath + ".part-\(getpid())-\(UInt32.random(in: 0..<UInt32.max))"
        do {
            try writePCM(src: source, info: info, to: tmp, progress: progress)
            try? FileManager.default.removeItem(atPath: cachePath)
            try FileManager.default.moveItem(atPath: tmp, toPath: cachePath)
        } catch {
            try? FileManager.default.removeItem(atPath: tmp)
            return Result(ok: false, info: info, error: "DSD 解码失败：\(error.localizedDescription)")
        }
        return Result(ok: true, pcmPath: cachePath, pcmRate: info.pcmRate,
                      channels: 2, duration: info.duration, info: info)
    }

    // MARK: 缓存

    static var cacheDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("AnnieMac/dsd", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cachePath(for url: URL, info: DsdFileInfo) -> String {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: url.path)) ?? [:]
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? Int64) ?? 0
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ s: String) { for by in s.utf8 { h ^= UInt64(by); h = h &* 0x100_0000_01b3 } }
        mix(url.path); mix("|\(mtime)|\(size)|\(info.sampleRate)|\(info.sampleCount)")
        return cacheDir.appendingPathComponent(String(format: "dsd-%016llx.wav", h)).path
    }

    /// 缓存超过 maxBytes 时删最旧的（保留一半）
    static func trimCache(maxBytes: Int64 = 2 * 1024 * 1024 * 1024) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        var items: [(URL, Date, Int64)] = []
        var total: Int64 = 0
        for f in files where f.pathExtension == "wav" || f.lastPathComponent.contains(".part-") {
            let v = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let size = Int64(v?.fileSize ?? 0)
            items.append((f, v?.contentModificationDate ?? Date.distantPast, size))
            total += size
        }
        guard total > maxBytes else { return }
        items.sort { $0.1 < $1.1 }
        for it in items {
            if total <= maxBytes / 2 { break }
            try? fm.removeItem(at: it.0)
            total -= it.2
        }
    }

    // MARK: 核心：读 → 滤波 → 写

    private func writePCM(src: URL, info: DsdFileInfo, to outPath: String,
                          progress: ((Double) -> Void)?) throws {
        let fm = FileManager.default
        try? fm.removeItem(atPath: outPath)
        guard fm.createFile(atPath: outPath, contents: nil) else {
            throw NSError(domain: "DsdDecoder", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建临时 PCM 文件"])
        }
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let fh = try FileHandle(forReadingFrom: src)
        var ok = false
        defer {
            try? fh.close()
            if !ok { try? out.close(); try? fm.removeItem(atPath: outPath) }
        }

        try out.write(contentsOf: Self.wavHeader(sampleRate: info.pcmRate, channels: 2, dataBytes: 0))

        let playCh = min(info.channels, 2)
        let bitsPerCh = info.sampleCount
        let D = info.decimation
        let taps = 8 * D
        let half = taps / 2
        let h = Self.makeFIR(taps: taps, cutoffNorm: 0.47 / Double(D))
        let outCount = bitsPerCh / D
        let reader = ChannelBytesReader(fh: fh, info: info, playCh: playCh)

        // 16bit 块查表（每块独立的 tap 子集）
        let blockTable = Self.makeBlockTable(h: h, taps: taps)
        let sumAllH = h.reduce(Float(0), +)

        let batchOut = 65_536
        var outBuf = [UInt8]()
        outBuf.reserveCapacity(batchOut * playCh * 3 + 64)
        var writtenSamples = 0
        var lastProgress = -1.0

        // 输出样本 i 的中心 = i * D（绝对 bit）
        var outIndex = 0
        while outIndex < outCount {
            let nOut = min(batchOut, outCount - outIndex)
            let firstCenter = outIndex * D
            let lastCenter = (outIndex + nOut - 1) * D
            // 窗口：覆盖 [firstCenter-half, lastCenter+half)
            let winStart = max(0, firstCenter - half)
            let winEnd = min(bitsPerCh, lastCenter + half + D)
            guard let chans = reader.bytes(fromBit: winStart, toBit: winEnd) else { break }
            // 读者从「包含 winStart 的字节」开始返回 → 数据首 bit = winStart 向下取到 8 的倍数
            let dataStartBit = (winStart / 8) * 8
            for i in 0..<nOut {
                let center = (outIndex + i) * D
                for c in 0..<playCh {
                    let x = chans[c]
                    var v = Self.firWordLUT(bytes: x, dataStartBit: dataStartBit, center: center,
                                            taps: taps, lsbFirst: info.lsbFirst,
                                            table: blockTable, sumAll: sumAllH)
                    if v > 1 { v = 1 } else if v < -1 { v = -1 }
                    let iv = v >= 1 ? 8_388_607.0 : (v <= -1 ? -8_388_608.0 : v * 8_388_607.0)
                    let s = Int32(iv.rounded())
                    outBuf.append(UInt8(truncatingIfNeeded: s & 0xFF))
                    outBuf.append(UInt8(truncatingIfNeeded: (s >> 8) & 0xFF))
                    outBuf.append(UInt8(truncatingIfNeeded: (s >> 16) & 0xFF))
                }
            }
            outIndex += nOut
            writtenSamples += nOut
            if outBuf.count >= 1 << 20 {
                try out.write(contentsOf: outBuf)
                outBuf.removeAll(keepingCapacity: true)
            }
            let p = Double(outIndex) / Double(max(1, outCount))
            if p - lastProgress > 0.02 { lastProgress = p; progress?(p) }
        }
        if !outBuf.isEmpty { try out.write(contentsOf: outBuf) }

        let dataBytes = writtenSamples * 2 * 3
        try out.seek(toOffset: 0)
        try out.write(contentsOf: Self.wavHeader(sampleRate: info.pcmRate, channels: 2, dataBytes: dataBytes))
        try out.synchronize()
        try out.close()
        ok = true
        progress?(1.0)
    }

    // MARK: 块查表 FIR

    /// 用 16bit 块查表算一个输出样本：
    /// 中心位 c 的滤波窗口 = [c-half, c+half)，按 16bit 切成 taps/16 个块，
    /// 每块查 table[块值] 得到该块的贡献并累加。
    /// 要求 c 是 16 的倍数（D=16/32/64 时输出中心天然满足）。
    @inline(__always)
    private static func firWordLUT(bytes: [UInt8], dataStartBit: Int, center: Int,
                                   taps: Int, lsbFirst: Bool, table: [Float],
                                   sumAll: Float) -> Float {
        // 数据首 bit = dataStartBit；center = 绝对 bit
        let absStart = center - taps / 2
        guard absStart >= dataStartBit else { return 0 }
        guard absStart + taps <= dataStartBit + bytes.count * 8 else { return 0 }
        // bytes[0] 对应绝对 bit = dataStartBit（已字节对齐）
        let byteBase = (absStart - dataStartBit) / 8
        let bitSkip = absStart % 8
        guard byteBase + taps / 8 + 1 <= bytes.count else { return 0 }
        var acc: Float = -sumAll
        if bitSkip == 0 {
            var b = byteBase
            let blocks = taps / 16
            var blk = 0
            while blk < blocks {
                let word = lsbFirst ? (Int(bytes[b]) | Int(bytes[b + 1]) << 8)
                                    : (Int(bytes[b]) << 8 | Int(bytes[b + 1]))
                acc += table[blk * 65_536 + word]
                b += 2
                blk += 1
            }
        } else {
            // 未对齐兜底（正常 D=16/32/64 且从 0 开始时不会走到这里）
            acc = 0
            let base = byteBase
            for k in 0..<taps {
                let absBit = absStart + k
                let bi = absBit / 8 - base
                guard bi >= 0, bi < bytes.count else { continue }
                let bit = absBit % 8
                let set = lsbFirst ? ((bytes[bi] >> bit) & 1) != 0
                                   : ((bytes[bi] >> (7 - bit)) & 1) != 0
                acc += set ? 1 : -1
            }
        }
        return acc
    }

    /// 每块一张表：table[blk][16bit 值] = Σ_{k:bit=1} 2*h[blk*16+k]（0 位不计入，
    /// 全局基线 -Σh 在 firWordLUT 里只扣一次）
    private static func makeBlockTable(h: [Float], taps: Int) -> [Float] {
        let blocks = taps / 16
        var table = [Float](repeating: 0, count: blocks * 65_536)
        for blk in 0..<blocks {
            let hb = Array(h[(blk * 16)..<(blk * 16 + 16)])
            let base = blk * 65_536
            for v in 0..<65_536 {
                var acc: Float = 0
                for k in 0..<16 where ((v >> k) & 1) != 0 { acc += 2 * hb[k] }
                table[base + v] = acc
            }
        }
        return table
    }

    // MARK: FIR / WAV

    /// Kaiser 窗低通（dc gain = 1）
    private static func makeFIR(taps: Int, cutoffNorm: Double) -> [Float] {
        var h = [Float](repeating: 0, count: taps)
        let M = taps - 1
        let fc = cutoffNorm
        let beta = 0.1102 * (70.0 - 8.7)     // ~70dB 阻带
        let i0b = besi0(beta)
        var sum = 0.0
        for n in 0...max(0, M) {
            let x = Double(n) - Double(M) / 2
            let sinc = (x == 0) ? 2 * fc : sin(2 * .pi * fc * x) / (.pi * x)
            let r = x / (Double(M) / 2)
            let w = abs(r) > 1 ? 0 : besi0(beta * (1 - r * r).squareRoot()) / i0b
            h[n] = Float(sinc * w)
            sum += sinc * w
        }
        if sum != 0 { for i in 0..<taps { h[i] = Float(Double(h[i]) / sum) } }
        return h
    }

    private static func besi0(_ x: Double) -> Double {
        var s = 1.0, t = 1.0
        for k in 1...40 {
            let q = x / (2 * Double(k))
            t *= q * q
            s += t
            if t < 1e-12 * s { break }
        }
        return s
    }

    private static func wavHeader(sampleRate: Int, channels: Int, dataBytes: Int) -> Data {
        var d = Data()
        func le32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func le16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let byteRate = sampleRate * channels * 3
        d.append(contentsOf: Array("RIFF".utf8))
        le32(UInt32(36 + dataBytes))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        le32(16); le16(1); le16(UInt16(channels))
        le32(UInt32(sampleRate)); le32(UInt32(byteRate))
        le16(UInt16(channels * 3)); le16(24)
        d.append(contentsOf: Array("data".utf8))
        le32(UInt32(dataBytes))
        return d
    }
}

// MARK: - 按声道取字节

/// 把 DSF（块交错）/ DFF（字节交错）统一成「每声道连续字节」窗口。
/// 窗口直接按绝对 bit 范围从文件读（大块缓存，不逐块 seek）。
private final class ChannelBytesReader {
    private let fh: FileHandle
    private let info: DsdFileInfo
    private let playCh: Int
    private let frameBytes: Int        // 所有声道的同一块 = channels * blockSize
    private let blockSize: Int
    private let totalFrames: Int

    init(fh: FileHandle, info: DsdFileInfo, playCh: Int) {
        self.fh = fh
        self.info = info
        self.playCh = playCh
        self.blockSize = max(1, info.blockSize)
        self.frameBytes = max(1, info.channels * self.blockSize)
        self.totalFrames = max(0, info.dataBytes / self.frameBytes)
    }

    /// 返回每声道 [fromBit, toBit) 的字节（从 fromBit 所在字节开始，首字节含 fromBit 之前 bit）。
    /// 一次性顺序读整帧区间，不做小块 seek（DFF 逐字节交错时尤其关键）。
    func bytes(fromBit: Int, toBit: Int) -> [[UInt8]]? {
        guard toBit > fromBit, fromBit >= 0 else { return nil }
        let fromByte = fromBit / 8
        let toByte = min((toBit + 7) / 8, info.dataBytes / info.channels)
        guard toByte > fromByte else { return nil }
        let nBytes = toByte - fromByte

        // DSF 每帧 = 每个声道各一块；声道字节偏移 b 的块号就是帧号
        let firstFrame = fromByte / blockSize
        let lastFrame = max(firstFrame, (toByte - 1) / blockSize)
        guard let raw = readFrames(from: firstFrame, count: lastFrame - firstFrame + 1) else { return nil }
        let baseFrameByte = firstFrame * frameBytes

        var out = [[UInt8]]()
        out.reserveCapacity(playCh)
        for c in 0..<playCh {
            var f = [UInt8]()
            f.reserveCapacity(nBytes + 1)
            var b = fromByte
            while b < toByte {
                let blockIdx = b / blockSize
                let inBlock = b % blockSize
                let n = min(blockSize - inBlock, toByte - b)
                let rel = blockIdx * frameBytes - baseFrameByte + c * blockSize + inBlock
                let avail = min(n, max(0, raw.count - rel))
                if rel < 0 || avail <= 0 { break }
                f.append(contentsOf: raw[rel..<(rel + avail)])
                if avail < n { break }
                b += avail
            }
            out.append(f)
        }
        return out
    }

    /// 顺序读 [firstFrame, firstFrame+count) 帧
    private func readFrames(from firstFrame: Int, count: Int) -> [UInt8]? {
        guard firstFrame >= 0, count > 0 else { return nil }
        let n = min(count, totalFrames - firstFrame)
        guard n > 0 else { return nil }
        let offset = info.dataOffset + firstFrame * frameBytes
        let want = n * frameBytes
        do {
            try fh.seek(toOffset: UInt64(offset))
            var d = [UInt8]()
            d.reserveCapacity(want)
            var remain = want
            while remain > 0 {
                guard let part = try fh.read(upToCount: remain), !part.isEmpty else { break }
                d.append(contentsOf: part)
                remain -= part.count
            }
            return d.isEmpty ? nil : d
        } catch {
            return nil
        }
    }
}
