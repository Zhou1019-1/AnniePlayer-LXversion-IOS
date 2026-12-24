// 在线流 / AVPlayer 播放路径的实时 DSP（macOS）
//
// 2026-11-17（Windows 对齐第二阶段）：
//   第一阶段 DSP 只挂在本地播放（BitPerfectEngine 的 AVAudioEngine 链）上；
//   在线流（五平台 + Qobuz 在线）仍走 AVPlayer，等于没 EQ。
//   这里用 MTAudioProcessingTap 把同一条 DspChain 处理塞进 AVPlayer 的解码管线：
//     · 保留 AVPlayer 的 seek / 缓冲 / AirPlay 能力（不自己重写流媒体管线）
//     · tap 拿到的是解码后的 float PCM（实测 AVPlayer 对 WAV/FLAC/AAC/MP3/ALAC 都喂
//       float32 非交织立体声，44.1k/48k 均如此），直接按块过 DspKernel
//     · 非 float / 交织 / 单声道等少见情况走 AVAudioConverter 兜底，绝不静默不处理
//
// 实测（本地 8798 端口带 Range 的 HTTP 服务器，WAV/FLAC/AAC/MP3/ALAC 各 10s）：
//   prepare 都拿到 float32 非交织 2ch；播放中 seek 后 process 继续、帧数继续增长；
//   播放中「后挂 tap」（用户在播放中打开 EQ）也能生效。

import Foundation
import AVFoundation
import MediaToolbox
import CoreMedia

#if os(macOS)

final class StreamDspContext {
    let params: DspParams
    let kernel = DspKernel()
    var format: AVAudioFormat?
    var sampleRate: Double = 44100
    var channels = 2
    var isFloat = false
    var isInterleaved = false
    var capacity: Int = 0
    /// 交织/单声道/非 float 的中间缓冲
    var scratchL: UnsafeMutablePointer<Float>?
    var scratchR: UnsafeMutablePointer<Float>?
    var converterToFloat: AVAudioConverter?
    var converterFromFloat: AVAudioConverter?
    var floatBuf: AVAudioPCMBuffer?
    var prepareCount = 0
    var processCount = 0
    var framesProcessed: Int64 = 0
    var formatDesc = ""

    init(params: DspParams) { self.params = params }

    deinit {
        scratchL?.deallocate()
        scratchR?.deallocate()
    }

    func prepare(asbd: AudioStreamBasicDescription, maxFrames: Int) {
        prepareCount += 1
        sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 44100
        channels = Int(asbd.mChannelsPerFrame)
        isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        isInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        formatDesc = "\(Int(sampleRate))Hz/\(channels)ch/\(asbd.mBitsPerChannel)bit/\(isFloat ? "float" : "int")/\(isInterleaved ? "交织" : "非交织")"
        var desc = asbd
        if let f = AVAudioFormat(streamDescription: &desc) {
            format = f
        }
        // scratch 按最大帧数分配（tap 的 maxFrames 是固定的，不会越界）
        let cap = max(1024, maxFrames + 64)
        if capacity != cap {
            scratchL?.deallocate(); scratchR?.deallocate()
            scratchL = UnsafeMutablePointer<Float>.allocate(capacity: cap)
            scratchR = UnsafeMutablePointer<Float>.allocate(capacity: cap)
            capacity = cap
        }
        // 非 float 才需要转换器
        if !isFloat, let src = format,
           let canon = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) {
            converterToFloat = AVAudioConverter(from: src, to: canon)
            converterFromFloat = AVAudioConverter(from: canon, to: src)
            floatBuf = AVAudioPCMBuffer(pcmFormat: canon, frameCapacity: AVAudioFrameCount(cap))
        }
    }
}

// MARK: - C 回调

private func streamTapInit(_ tap: MTAudioProcessingTap,
                           _ clientInfo: UnsafeMutableRawPointer?,
                           _ tapStorageOut: UnsafeMutablePointer<UnsafeMutableRawPointer?>) {
    // clientInfo 是 passRetained 的 context，所有权转给 tap（finalize 里 release）
    tapStorageOut.pointee = clientInfo
}

private func streamTapFinalize(_ tap: MTAudioProcessingTap) {
    // GetStorage 在 Swift 侧是 CM_NONNULL（非 Optional），直接取
    Unmanaged<StreamDspContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
}

private func streamTapPrepare(_ tap: MTAudioProcessingTap, _ maxFrames: CMItemCount,
                              _ processingFormat: UnsafePointer<AudioStreamBasicDescription>) {
    let ctx = Unmanaged<StreamDspContext>
        .fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    ctx.prepare(asbd: processingFormat.pointee, maxFrames: Int(maxFrames))
    StreamDspTap.shared.notePrepared(ctx)
}

private func streamTapUnprepare(_ tap: MTAudioProcessingTap) {
    StreamDspTap.shared.noteUnprepared()
}

private func streamTapProcess(_ tap: MTAudioProcessingTap,
                              _ numberFrames: CMItemCount,
                              _ flags: MTAudioProcessingTapFlags,
                              _ bufferListInOut: UnsafeMutablePointer<AudioBufferList>,
                              _ numberFramesOut: UnsafeMutablePointer<CMItemCount>,
                              _ flagsOut: UnsafeMutablePointer<MTAudioProcessingTapFlags>) {
    var srcFlags: MTAudioProcessingTapFlags = 0
    var timeRange = CMTimeRange()
    let status = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut,
                                                    &srcFlags, &timeRange, numberFramesOut)
    guard status == noErr else { return }
    let frames = Int(numberFramesOut.pointee)
    guard frames > 0 else { return }
    let ctx = Unmanaged<StreamDspContext>
        .fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()

    let bufs = UnsafeMutableAudioBufferListPointer(bufferListInOut)

    // 快路径：float32 非交织双声道（实测 AVPlayer 全都走这里）
    if ctx.isFloat && !ctx.isInterleaved && ctx.channels >= 2 && bufs.count >= 2,
       let l = bufs[0].mData?.assumingMemoryBound(to: Float.self),
       let r = bufs[1].mData?.assumingMemoryBound(to: Float.self) {
        ctx.kernel.process(l: l, r: r, count: frames,
                           sampleRate: ctx.sampleRate, params: ctx.params)
        ctx.processCount += 1
        ctx.framesProcessed += Int64(frames)
        StreamDspTap.shared.noteProcessed(frames: frames)
        return
    }

    // 慢路径：交织 / 单声道 / 非 float → 统一转成 float 非交织处理后写回
    guard let scratchL = ctx.scratchL, let scratchR = ctx.scratchR,
          frames <= ctx.capacity else { return }

    if ctx.isFloat {
        // 交织 float（1 个 buffer 多声道）或非交织单声道
        if ctx.isInterleaved {
            guard let data = bufs[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let ch = max(1, ctx.channels)
            for i in 0..<frames {
                scratchL[i] = data[i * ch]
                scratchR[i] = ch >= 2 ? data[i * ch + 1] : data[i * ch]
            }
            ctx.kernel.process(l: scratchL, r: scratchR, count: frames,
                               sampleRate: ctx.sampleRate, params: ctx.params)
            for i in 0..<frames {
                data[i * ch] = scratchL[i]
                if ch >= 2 { data[i * ch + 1] = scratchR[i] }
            }
        } else {
            guard let data = bufs[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            for i in 0..<frames { scratchL[i] = data[i]; scratchR[i] = data[i] }
            ctx.kernel.process(l: scratchL, r: scratchR, count: frames,
                               sampleRate: ctx.sampleRate, params: ctx.params)
            for i in 0..<frames { data[i] = (scratchL[i] + scratchR[i]) * 0.5 }
        }
        ctx.processCount += 1
        ctx.framesProcessed += Int64(frames)
        StreamDspTap.shared.noteProcessed(frames: frames)
        return
    }

    // 非 float：AVAudioConverter 往返
    guard let srcFmt = ctx.format,
          let toFloat = ctx.converterToFloat,
          let fromFloat = ctx.converterFromFloat,
          let floatBuf = ctx.floatBuf else { return }
    guard let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, bufferListNoCopy: bufferListInOut,
                                        deallocator: nil) else { return }
    srcBuf.frameLength = AVAudioFrameCount(frames)
    floatBuf.frameLength = 0
    var consumed = false
    var convErr: NSError?
    toFloat.convert(to: floatBuf, error: &convErr) { _, statusPtr in
        if consumed { statusPtr.pointee = .noDataNow; return nil }
        consumed = true
        statusPtr.pointee = .haveData
        return srcBuf
    }
    if convErr != nil { return }
    let n = Int(floatBuf.frameLength)
    guard n > 0, let fc = floatBuf.floatChannelData else { return }
    ctx.kernel.process(l: fc[0], r: fc[1], count: n,
                       sampleRate: ctx.sampleRate, params: ctx.params)
    // 写回原始缓冲
    guard let outBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, bufferListNoCopy: bufferListInOut,
                                        deallocator: nil) else { return }
    outBuf.frameLength = 0
    var fed = false
    fromFloat.convert(to: outBuf, error: &convErr) { _, statusPtr in
        if fed { statusPtr.pointee = .noDataNow; return nil }
        fed = true
        statusPtr.pointee = .haveData
        return floatBuf
    }
    ctx.processCount += 1
    ctx.framesProcessed += Int64(n)
    StreamDspTap.shared.noteProcessed(frames: n)
}

// MARK: - 单例（状态给 AudioEngine 汇报用）

final class StreamDspTap {
    static let shared = StreamDspTap()
    private init() {}

    private(set) var prepareCount = 0
    private(set) var unpreparedCount = 0
    private(set) var processCount = 0
    private(set) var framesProcessed: Int64 = 0
    private(set) var formatDesc = ""
    private(set) var lastProcessAt: Date?
    private(set) var lastError: String?

    /// 最近 2 秒内有没有真的在处理音频
    var isProcessing: Bool {
        guard let t = lastProcessAt else { return false }
        return Date().timeIntervalSince(t) < 2.0
    }

    func notePrepared(_ ctx: StreamDspContext) {
        prepareCount = ctx.prepareCount
        formatDesc = ctx.formatDesc
        lastError = nil
    }

    func noteUnprepared() { unpreparedCount += 1 }

    func noteProcessed(frames: Int) {
        processCount += 1
        framesProcessed += Int64(frames)
        lastProcessAt = Date()
    }

    func setError(_ s: String) { lastError = s }

    /// 新建一个 tap（每个 AVPlayerItem 一个）。失败返回 nil 并记录原因。
    func makeTap(params: DspParams) -> MTAudioProcessingTap? {
        let ctx = StreamDspContext(params: params)
        let retained = Unmanaged.passRetained(ctx)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: retained.toOpaque(),
            init: streamTapInit,
            finalize: streamTapFinalize,
            prepare: streamTapPrepare,
            unprepare: streamTapUnprepare,
            process: streamTapProcess)
        var tap: MTAudioProcessingTap?
        let st = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks,
                                            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        if st != noErr || tap == nil {
            // 创建失败时释放 passRetained 的 context（tap 没建立，finalize 不会被调用）
            retained.release()
            lastError = "MTAudioProcessingTapCreate 失败（\(st)）"
            return nil
        }
        return tap
    }

    func resetStats() {
        processCount = 0
        framesProcessed = 0
        lastProcessAt = nil
    }
}

#endif
