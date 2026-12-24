// 音频 DSP 链（macOS）
//
// 2026-11-16（对齐 Windows 版 A 节）：
//   前端 web/js/local/eq.js、settings.js、player.js 一直在发
//   engine('eq.set' / 'dsp.set' / 'peq.set' / 'loud.set' / 'channel.set' /
//          'crossfade.set' / 'gapless.set' / 'buffer.set' / 'resample.set' / 'dsd.setMode')
//   后端此前全部落到 AudioEngine.handle 的 default 分支 → 全是假开关，音频没有任何变化。
//
// 这里给出真实实现：
//   · 15 段图示 EQ（32Hz–16kHz，每段 peaking biquad，±12dB）
//   · 8 段参量 PEQ（自由 f/g/q，peaking biquad，与 EQ 串联）
//   · 自动前级补偿（按 EQ/PEQ 最大正增益取负）+ 手动前级（eq.set 的 preamp，单位 dB）
//   · 响度增益（loud.set，线性倍数，前端按 EBU R128/ReplayGain 算好推过来）
//   · 2×2 声道矩阵（stereo / 左右互换 / 单声道合并 / 左反相 / 右反相 + 平衡）
//   · 软限幅（0dBFS 封顶，平滑拐点，无前瞻）
//
// 实现方式：一个进程内自定义 AudioUnit（AUAudioUnit 子类），插在
//   playerNode → 混音器 → [本 DSP 单元] → 主混音器 → 输出设备
// 的链路里，所有处理在音频渲染线程按块完成，UI 改参数下一块就生效。
//
// 线程模型（重要）：
//   主线程写 DspParams 里的标量 / 定长缓冲；渲染线程只读。定长缓冲用
//   UnsafeMutablePointer 预先分配，避免 Array 的引用计数与边界检查。
//   标量写入不加锁：最坏情况是某个渲染块读到一两个字段的新旧混合值，
//   下一块自动纠正（不会崩、不会破音）。这是音频参数常用的 lock-free 做法。

import Foundation
import AVFoundation
import AudioToolbox

#if os(macOS)

// MARK: - 渲染线程共享参数

final class DspParams {
    static let eqBandCount = 15
    static let peqBandCount = 8

    /// 15 段 EQ 增益（dB，写只由主线程，读只在渲染线程）
    let eqGains: UnsafeMutablePointer<Float>
    /// 8 段 PEQ：频率 Hz / 增益 dB / Q
    let peqFreq: UnsafeMutablePointer<Float>
    let peqGain: UnsafeMutablePointer<Float>
    let peqQ: UnsafeMutablePointer<Float>

    var eqEnabled = false
    var peqEnabled = false
    var peqCount = 0
    /// 前级合计（自动补偿 + 手动，dB）
    var preampDb: Float = 0
    /// 响度增益（线性）
    var loudGain: Float = 1
    var limiter = true
    /// 0=stereo 1=swap 2=mono 3=invertL 4=invertR
    var channelMode: Int32 = 0
    var balance: Float = 0
    /// 限幅器触发块数（渲染线程 +1，主线程读）
    var limiterClipBlocks: UInt64 = 0

    init() {
        let n1 = DspParams.eqBandCount
        let n2 = DspParams.peqBandCount
        eqGains = UnsafeMutablePointer<Float>.allocate(capacity: n1)
        eqGains.initialize(repeating: 0, count: n1)
        peqFreq = UnsafeMutablePointer<Float>.allocate(capacity: n2)
        peqFreq.initialize(repeating: 1000, count: n2)
        peqGain = UnsafeMutablePointer<Float>.allocate(capacity: n2)
        peqGain.initialize(repeating: 0, count: n2)
        peqQ = UnsafeMutablePointer<Float>.allocate(capacity: n2)
        peqQ.initialize(repeating: 1, count: n2)
    }

    deinit {
        eqGains.deallocate()
        peqFreq.deallocate()
        peqGain.deallocate()
        peqQ.deallocate()
    }
}

// MARK: - 双二阶滤波器 + 处理核

/// RBJ Audio EQ Cookbook 的 peaking biquad（转置直接 II 型，左右声道共用系数、各自状态）
private struct DspBiquad {
    var b0: Float = 1
    var b1: Float = 0
    var b2: Float = 0
    var a1: Float = 0
    var a2: Float = 0
    var z1l: Float = 0
    var z2l: Float = 0
    var z1r: Float = 0
    var z2r: Float = 0
    var active = false
}

final class DspKernel {
    private var eq = [DspBiquad](repeating: DspBiquad(), count: DspParams.eqBandCount)
    private var peq = [DspBiquad](repeating: DspBiquad(), count: DspParams.peqBandCount)

    /// 整块处理（左右声道分开的 float32 非交织指针）
    func process(l: UnsafeMutablePointer<Float>,
                 r: UnsafeMutablePointer<Float>,
                 count: Int,
                 sampleRate: Double,
                 params: DspParams) {
        guard count > 0 else { return }
        let fs = Float(max(8000, sampleRate))

        // 系数按块重算：15 + 8 段，每块几十次三角函数（约 2µs/10ms 块），开销可忽略。
        // 好处是参数改动下一块必然生效，不需要跨线程通知。
        if params.eqEnabled {
            for i in 0..<DspParams.eqBandCount {
                let g = params.eqGains[i]
                eq[i].active = abs(g) > 0.01
                if eq[i].active {
                    Self.setPeaking(&eq[i], fs: fs, f: DspChain.eqFrequencies[i],
                                    q: 1.2, gainDb: g)
                }
            }
        } else {
            for i in 0..<DspParams.eqBandCount { eq[i].active = false }
        }

        let peqCount = params.peqEnabled ? min(max(params.peqCount, 0), DspParams.peqBandCount) : 0
        for i in 0..<DspParams.peqBandCount {
            guard i < peqCount else { peq[i].active = false; continue }
            let g = params.peqGain[i]
            peq[i].active = abs(g) > 0.01
            if peq[i].active {
                let f = min(max(params.peqFreq[i], 20), fs * 0.48)
                let q = min(max(params.peqQ[i], 0.1), 20)
                Self.setPeaking(&peq[i], fs: fs, f: f, q: q, gainDb: g)
            }
        }

        for i in 0..<DspParams.eqBandCount where eq[i].active {
            Self.applyBand(&eq[i], l, r, count)
        }
        for i in 0..<DspParams.peqBandCount where peq[i].active {
            Self.applyBand(&peq[i], l, r, count)
        }

        // 前级 + 响度
        var gain = params.loudGain
        if abs(params.preampDb) > 0.001 { gain *= powf(10, params.preampDb / 20) }
        if abs(gain - 1) > 1e-6 && gain >= 0 {
            for i in 0..<count { l[i] *= gain; r[i] *= gain }
        }

        // 声道矩阵（先模式、后平衡）
        if params.channelMode != 0 || abs(params.balance) > 0.001 {
            Self.applyChannel(l, r, count, mode: params.channelMode, balance: params.balance)
        }

        // 软限幅（最后一级，0dBFS 封顶）
        if params.limiter {
            Self.applyLimiter(l, r, count, params: params)
        }
    }

    // MARK: 系数

    private static func setPeaking(_ b: inout DspBiquad, fs: Float, f: Float, q: Float, gainDb: Float) {
        let A = powf(10, gainDb / 40)
        let w0 = 2 * Float.pi * f / fs
        let cw = cosf(w0)
        let sw = sinf(w0)
        let alpha = sw / (2 * max(0.1, q))
        let a0 = 1 + alpha / A
        let inv = 1 / a0
        b.b0 = (1 + alpha * A) * inv
        b.b1 = (-2 * cw) * inv
        b.b2 = (1 - alpha * A) * inv
        b.a1 = (-2 * cw) * inv
        b.a2 = (1 - alpha / A) * inv
    }

    // MARK: 逐段滤波（按段整块处理，缓存友好）

    private static func applyBand(_ b: inout DspBiquad,
                                  _ l: UnsafeMutablePointer<Float>,
                                  _ r: UnsafeMutablePointer<Float>,
                                  _ n: Int) {
        let b0 = b.b0, b1 = b.b1, b2 = b.b2, a1 = b.a1, a2 = b.a2
        var z1l = b.z1l, z2l = b.z2l, z1r = b.z1r, z2r = b.z2r
        for i in 0..<n {
            let xl = l[i]
            let yl = b0 * xl + z1l
            z1l = b1 * xl - a1 * yl + z2l
            z2l = b2 * xl - a2 * yl
            l[i] = yl

            let xr = r[i]
            let yr = b0 * xr + z1r
            z1r = b1 * xr - a1 * yr + z2r
            z2r = b2 * xr - a2 * yr
            r[i] = yr
        }
        b.z1l = z1l; b.z2l = z2l
        b.z1r = z1r; b.z2r = z2r
    }

    // MARK: 声道矩阵

    private static func applyChannel(_ l: UnsafeMutablePointer<Float>,
                                     _ r: UnsafeMutablePointer<Float>,
                                     _ n: Int, mode: Int32, balance: Float) {
        let bal = min(max(balance, -1), 1)
        let lg = min(1, 1 - max(0, bal))
        let rg = min(1, 1 + min(0, bal))
        for i in 0..<n {
            var xl = l[i]
            var xr = r[i]
            switch mode {
            case 1: let t = xl; xl = xr; xr = t
            case 2: let m = (xl + xr) * 0.5; xl = m; xr = m
            case 3: xl = -xl
            case 4: xr = -xr
            default: break
            }
            l[i] = xl * lg
            r[i] = xr * rg
        }
    }

    // MARK: 软限幅

    @inline(__always)
    private static func softClip(_ v: Float) -> Float {
        let a = abs(v)
        if a <= 0.95 { return v }
        let sign: Float = v < 0 ? -1 : 1
        let over = a - 0.95
        return sign * (0.95 + 0.0499 * tanhf(over / 0.0499))
    }

    private static func applyLimiter(_ l: UnsafeMutablePointer<Float>,
                                     _ r: UnsafeMutablePointer<Float>,
                                     _ n: Int, params: DspParams) {
        var clipped = false
        for i in 0..<n {
            let xl = l[i]
            let xr = r[i]
            if xl > 0.95 || xl < -0.95 || xr > 0.95 || xr < -0.95 { clipped = true }
            l[i] = softClip(xl)
            r[i] = softClip(xr)
        }
        if clipped { params.limiterClipBlocks &+= 1 }
    }
}

// MARK: - 渲染状态（避免渲染块捕获 self 形成强循环）

private final class DspRenderState {
    var inputABL: UnsafeMutablePointer<AudioBufferList>?
    var inL: UnsafeMutablePointer<Float>?
    var inR: UnsafeMutablePointer<Float>?
    var maxFrames: AVAudioFrameCount = 4096
    var sampleRate: Double = 44100

    func allocate(count: Int) {
        free()
        maxFrames = AVAudioFrameCount(max(1, count))
        let n = Int(maxFrames)
        inL = UnsafeMutablePointer<Float>.allocate(capacity: n)
        inL?.initialize(repeating: 0, count: n)
        inR = UnsafeMutablePointer<Float>.allocate(capacity: n)
        inR?.initialize(repeating: 0, count: n)

        let byteCount = MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
        let abl = raw.assumingMemoryBound(to: AudioBufferList.self)
        abl.pointee.mNumberBuffers = 2
        let bufs = UnsafeMutableAudioBufferListPointer(abl)
        bufs[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0,
                              mData: inL.map { UnsafeMutableRawPointer($0) })
        bufs[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0,
                              mData: inR.map { UnsafeMutableRawPointer($0) })
        inputABL = abl
    }

    func free() {
        if let abl = inputABL {
            let raw = UnsafeMutableRawPointer(abl)
            raw.deallocate()
            inputABL = nil
        }
        inL?.deallocate(); inL = nil
        inR?.deallocate(); inR = nil
    }

    deinit { free() }
}

// MARK: - 自定义 AudioUnit（效果器，1 in / 1 out，立体声）

final class DspAudioUnit: AUAudioUnit {
    private let params: DspParams
    private let kernel = DspKernel()
    private let renderState = DspRenderState()
    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!
    private var defaultFormat: AVAudioFormat

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        self.params = DspChain.shared.params
        guard let f = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) else {
            throw NSError(domain: "AnnieDsp", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建 DSP 默认音频格式"])
        }
        self.defaultFormat = f
        try super.init(componentDescription: componentDescription, options: options)
        let inBus = try AUAudioUnitBus(format: defaultFormat)
        let outBus = try AUAudioUnitBus(format: defaultFormat)
        inBus.maximumChannelCount = 8
        outBus.maximumChannelCount = 8
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inBus])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outBus])
    }

    override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    override var outputBusses: AUAudioUnitBusArray { _outputBusses }
    override var canProcessInPlace: Bool { true }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        renderState.sampleRate = outputBusses[0].format.sampleRate
        renderState.allocate(count: Int(maximumFramesToRender))
        // VST3：按真实采样率/最大块 prepare（引擎尚未开始处理，安全）
        VST3Chain.shared.enginePrepare(sampleRate: renderState.sampleRate,
                                       maxBlock: Int(maximumFramesToRender))
    }

    override func deallocateRenderResources() {
        // 先停插件处理，再释放渲染资源
        VST3Chain.shared.engineRelease()
        renderState.free()
        super.deallocateRenderResources()
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let params = self.params
        let kernel = self.kernel
        let state = self.renderState
        return { actionFlags, timestamp, frameCount, outputBusNumber, outputData, renderEvents, pullInputBlock in
            guard let pullInputBlock = pullInputBlock else { return kAudioUnitErr_NoConnection }
            guard let abl = state.inputABL, let inL = state.inL, let inR = state.inR,
                  frameCount <= state.maxFrames else {
                return kAudioUnitErr_TooManyFramesToProcess
            }
            // 从上游拉取音频到自己的 scratch（不用宿主缓冲，避免 in-place 语义差异）
            let input = UnsafeMutableAudioBufferListPointer(abl)
            input[0].mDataByteSize = frameCount * 4
            input[1].mDataByteSize = frameCount * 4
            var inFlags = AudioUnitRenderActionFlags()
            let err = pullInputBlock(&inFlags, timestamp, frameCount, 0, abl)
            if err != noErr { return err }

            let out = UnsafeMutableAudioBufferListPointer(outputData)
            if inFlags.contains(.unitRenderAction_OutputIsSilence) {
                for b in 0..<out.count {
                    if let p = out[b].mData {
                        memset(p, 0, Int(frameCount) * 4)
                    }
                }
                actionFlags.pointee.insert(.unitRenderAction_OutputIsSilence)
                return noErr
            }

            // 处理（左右声道就地写回 scratch）
            kernel.process(l: inL, r: inR, count: Int(frameCount),
                           sampleRate: state.sampleRate, params: params)

            // VST3 效果器链：DSP kernel 之后、写输出之前（与集成文档允许的顺序一致）。
            // process_in_render 内不分配、不加锁、不打印；失败自动旁通。
            let vstSlots = VST3Chain.shared.renderSlotsUnsafe()
            if !vstSlots.isEmpty {
                VST3Chain.shared.processInRender(slots: vstSlots, l: inL, r: inR,
                                                 frames: Int(frameCount),
                                                 sampleRate: state.sampleRate)
            }

            let n = Int(frameCount)
            if out.count >= 2 {
                if let d0 = out[0].mData, let d1 = out[1].mData {
                    memcpy(d0, inL, n * 4)
                    memcpy(d1, inR, n * 4)
                }
            } else if out.count == 1, let d0 = out[0].mData {
                if Int(out[0].mNumberChannels) >= 2 {
                    // 交织立体声
                    let p = d0.assumingMemoryBound(to: Float.self)
                    for i in 0..<n {
                        p[i * 2] = inL[i]
                        p[i * 2 + 1] = inR[i]
                    }
                } else {
                    memcpy(d0, inL, n * 4)
                }
            }
            return noErr
        }
    }
}

// MARK: - DSP 设置与状态（主线程单例，AudioEngine / BitPerfectEngine 共用）

final class DspChain {
    static let shared = DspChain()

    /// 15 段图示 EQ 的中心频率（与 web/js/local/eq.js 的 FREQS 保持一致）
    static let eqFrequencies: [Float] = [
        32, 50, 80, 125, 200, 315, 500, 800, 1250, 2000, 3150, 5000, 8000, 12500, 16000,
    ]

    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x616E6473,        // 'ands'
        componentManufacturer: 0x414E4E49,   // 'ANNI'
        componentFlags: 0,
        componentFlagsMask: 0)

    let params = DspParams()

    // MARK: 设置状态（主线程）
    private(set) var eqGains = [Float](repeating: 0, count: 15)
    private(set) var eqEnabled = false
    private(set) var autoPreamp = true
    private(set) var limiter = true
    private(set) var manualPreampDb: Float?
    private(set) var peqBands: [[String: Any]] = []   // [{f,g,q}]
    private(set) var peqEnabled = false
    private(set) var loudGain: Float = 1
    private(set) var channelModeName = "stereo"
    private(set) var balance: Float = 0
    private(set) var crossfadeSec: Double = 0
    private(set) var gapless = true
    private(set) var bufferMs = 150
    private(set) var preload = false
    private(set) var resampleHq = false
    private(set) var dsdMode = "pcm"
    /// 前级合计（自动补偿 + 手动，dB）
    private(set) var preampDb: Float = 0
    /// DoP 直通时旁路整条 DSP（DoP 的 24bit 标记位不能被任何处理破坏）
    private(set) var dopBypass = false

    /// 参数变化后回调（AudioEngine 用它重推 format，让 bit-perfect 圆点立刻变黄/变绿）
    var onChange: (() -> Void)?

    /// 确保进程内 AudioUnit 已注册（创建 AVAudioUnitEffect 前必须调用；
    /// 幂等，不会重复注册）
    static func ensureAudioUnitRegistered() {
        _ = shared
    }

    private var auRegistered = false

    private init() {
        registerAudioUnit()
        // 提前触发静态数组初始化，避免首次访问发生在音频渲染线程（lazy global 的 dispatch_once）
        _ = DspChain.eqFrequencies.count
        syncParams()
    }

    // MARK: AudioUnit 注册

    private func registerAudioUnit() {
        guard !auRegistered else { return }
        auRegistered = true
        AUAudioUnit.registerSubclass(DspAudioUnit.self,
                                     as: DspChain.componentDescription,
                                     name: "AnnieDsp",
                                     version: 1)
    }

    // MARK: 派生状态

    private var channelModeIndex: Int32 {
        switch channelModeName {
        case "swap": return 1
        case "mono": return 2
        case "invertL": return 3
        case "invertR": return 4
        default: return 0
        }
    }

    /// 15 段 EQ 是否真的在改变声音
    var eqActive: Bool { eqEnabled && eqGains.contains { abs($0) > 0.01 } }
    var peqActive: Bool { peqEnabled && !peqBands.isEmpty }
    var channelActive: Bool { channelModeIndex != 0 || abs(balance) > 0.001 }
    var loudActive: Bool { abs(loudGain - 1) > 0.005 }
    var preampActive: Bool { preampDb < -0.01 }
    /// 有任何会改变音频的 DSP（限幅器只在削波时介入，不计入；否则默认开限幅就永远黄点）
    /// 只算 DspKernel 里的处理（EQ/PEQ/声道/响度/前级）——AVPlayer tap 只能接这些
    var kernelDspActive: Bool { eqActive || peqActive || channelActive || loudActive || preampActive }
    /// 整条链是否有处理（含 VST3）
    var anyDspActive: Bool { kernelDspActive || VST3Chain.shared.activeCount > 0 }

    /// DspKernel 内的处理名（不含 VST；AVPlayer tap 路径用这个）
    var kernelDSPNames: String {
        var names: [String] = []
        if eqActive { names.append("15 段 EQ") }
        if peqActive { names.append("PEQ") }
        if channelActive { names.append("声道矩阵") }
        if loudActive { names.append("响度增益") }
        if preampActive { names.append("前级补偿") }
        return names.isEmpty ? "无" : names.joined(separator: "、")
    }

    var activeDSPNames: String {
        var names: [String] = []
        if kernelDspActive { names.append(kernelDSPNames) }
        if VST3Chain.shared.activeCount > 0 { names.append("VST3 ×\(VST3Chain.shared.activeCount)") }
        return names.isEmpty ? "无" : names.joined(separator: "、")
    }

    /// DoP 播放期间旁路 DSP：标记位是数据的一部分，任何增益/滤波都会破坏 DoP
    func setDoPBypass(_ on: Bool) {
        guard dopBypass != on else { return }
        dopBypass = on
        changed()
        fputs("[DSP] DoP 旁路 → \(on)\n", stderr)
    }

    private func syncParams() {
        if dopBypass {
            // 全部直通（用户设置保留在 DspChain 状态里，退出 DoP 后自动恢复）
            for i in 0..<15 { params.eqGains[i] = 0 }
            params.eqEnabled = false
            params.peqEnabled = false
            params.peqCount = 0
            params.preampDb = 0
            params.loudGain = 1
            params.channelMode = 0
            params.balance = 0
            params.limiter = false
            return
        }
        for i in 0..<15 { params.eqGains[i] = eqGains[i] }
        params.eqEnabled = eqActive

        // PEQ：最多 8 段，按前端顺序写进定长缓冲
        let bands = peqEnabled ? Array(peqBands.prefix(8)) : []
        params.peqCount = bands.count
        params.peqEnabled = peqEnabled && !bands.isEmpty
        for (i, b) in bands.enumerated() {
            params.peqFreq[i] = Float((b["f"] as? Double) ?? 1000)
            params.peqGain[i] = Float((b["g"] as? Double) ?? 0)
            params.peqQ[i] = Float((b["q"] as? Double) ?? 1)
        }

        // 前级：按 EQ/PEQ 最大正增益自动取负，再叠加手动前级
        var maxPositive: Float = 0
        if eqEnabled { maxPositive = max(maxPositive, eqGains.max() ?? 0) }
        if peqEnabled {
            for b in bands {
                if let g = b["g"] as? Double, Float(g) > maxPositive { maxPositive = Float(g) }
            }
        }
        let autoDb: Float = autoPreamp ? -max(0, maxPositive) : 0
        preampDb = (manualPreampDb ?? 0) + autoDb
        params.preampDb = preampDb

        params.loudGain = max(0, loudGain)
        params.limiter = limiter
        params.channelMode = channelModeIndex
        params.balance = min(max(balance, -1), 1)
    }

    private func changed() {
        syncParams()
        onChange?()
    }

    // MARK: 响度增益（play 参数 / loud.set 都走这里）

    func setLoudGain(_ gain: Float) {
        let g = min(max(gain, 0.01), 8)
        guard abs(g - loudGain) > 0.0005 else { return }
        loudGain = g
        changed()
    }

    // MARK: 命令处理（AudioEngine.handle 转发进来）

    func handle(cmd: String, args: [String: Any]) -> [String: Any] {
        switch cmd {
        case "eq.set":
            var gains = eqGains
            if let arr = args["gains"] as? [Any] {
                if arr.count != 15 {
                    return ["ok": false, "reason": "eq.set 需要 15 段增益（收到 \(arr.count) 段）"]
                }
                for i in 0..<15 { gains[i] = Self.clampDb(Float(Self.double(arr[i]))) }
            }
            if let en = args["enabled"] as? Bool { eqEnabled = en }
            if let p = args["preamp"] as? Double { manualPreampDb = Self.clampPreamp(Float(p)) }
            if let l = args["limiter"] as? Bool { limiter = l }
            eqGains = gains
            changed()
            return ["ok": true, "gains": eqGains.map { Double($0) },
                    "enabled": eqEnabled, "preampDb": Double(preampDb),
                    "limiter": limiter]

        case "dsp.set":
            if let ap = args["autoPreamp"] as? Bool { autoPreamp = ap }
            if let l = args["limiter"] as? Bool { limiter = l }
            changed()
            return ["ok": true, "autoPreamp": autoPreamp, "limiter": limiter,
                    "preampDb": Double(preampDb)]

        case "peq.set":
            if let en = args["enabled"] as? Bool { peqEnabled = en }
            if let raw = args["bands"] as? [[String: Any]] {
                if raw.count > 8 {
                    return ["ok": false, "reason": "PEQ 最多 8 段（收到 \(raw.count) 段）"]
                }
                var out: [[String: Any]] = []
                for b in raw {
                    let f = min(max(Self.double(b["f"]), 20), 20000)
                    let g = min(max(Self.double(b["g"]), -24), 24)
                    let q = min(max(Self.double(b["q"]), 0.1), 20)
                    out.append(["f": f, "g": g, "q": q])
                }
                peqBands = out
            }
            changed()
            return ["ok": true, "enabled": peqEnabled,
                    "bands": peqBands, "count": peqBands.count]

        case "loud.set":
            let g = Self.double(args["gain"])
            loudGain = Float(min(max(g, 0.01), 8))
            changed()
            return ["ok": true, "gain": Double(loudGain)]

        case "channel.set":
            if let m = args["mode"] as? String,
               ["stereo", "swap", "mono", "invertL", "invertR"].contains(m) {
                channelModeName = m
            }
            if let b = args["balance"] as? Double {
                balance = Float(min(max(b, -1), 1))
            }
            changed()
            return ["ok": true, "mode": channelModeName, "balance": Double(balance)]

        case "crossfade.set":
            let s = Self.double(args["seconds"])
            crossfadeSec = min(max(s, 0), 10)
            changed()
            return ["ok": true, "seconds": crossfadeSec]

        case "gapless.set":
            if let on = args["on"] as? Bool { gapless = on }
            changed()
            return ["ok": true, "on": gapless]

        case "buffer.set":
            if let ms = args["ms"] as? Double { bufferMs = Int(min(max(ms, 50), 500)) }
            if let ms = args["ms"] as? Int { bufferMs = min(max(ms, 50), 500) }
            if let p = args["preload"] as? Bool { preload = p }
            changed()
            return ["ok": true, "ms": bufferMs, "preload": preload]

        case "resample.set":
            if let hq = args["hq"] as? Bool { resampleHq = hq }
            changed()
            // 第二阶段：hq=true 时下一曲起，对「需要重采样」的本地文件用
            // AVAudioConverter（max + mastering）预转成设备采样率（有缓存）；
            // hq=false 保持系统混音器默认重采样。两档是真实不同的处理路径。
            return ["ok": true, "hq": resampleHq, "applied": true,
                    "note": resampleHq
                        ? "高质量重采样已启用：下一曲起对需要 SRC 的本地文件预转换（在线流仍用系统重采样）"
                        : "使用系统混音器默认重采样"]

        case "dsd.setMode":
            let mode = (args["mode"] as? String) ?? "pcm"
            dsdMode = ["pcm", "dop", "native"].contains(mode) ? mode : "pcm"
            changed()
            switch dsdMode {
            case "dop":
                return ["ok": true, "mode": dsdMode, "effective": "dop", "applied": true,
                        "note": "DoP 需要独占输出且设备支持 176.4/352.8kHz 24bit；不支持时播放阶段自动回落 PCM 并提示"]
            case "native":
                // macOS CoreAudio 没有标准 DSD 采样格式（属性里没有 DSD 位深/打包方式），
                // 无法做真正的 Native 直推。如实返回 applied=false，不假装。
                return ["ok": true, "mode": dsdMode, "effective": "pcm", "applied": false,
                        "reason": "macOS CoreAudio 没有标准 Native DSD 格式，已回落 PCM 软解（DoP 可用）"]
            default:
                return ["ok": true, "mode": "pcm", "effective": "pcm", "applied": true]
            }

        case "vst.list", "vst.add", "vst.remove", "vst.move", "vst.enable", "vst.params",
             "vst.setParam", "vst.state", "vst.setState", "vst.openEditor", "vst.closeEditor",
             "vst.scan":
            // 正常路径由 AudioEngine 转发给 VST3Chain；走到这里说明路由缺失
            return ["ok": false, "slots": [], "error": "VST 命令未路由到 VST3Chain（内部错误）"]

        default:
            return ["ok": false, "reason": "未知 DSP 命令：\(cmd)"]
        }
    }

    // MARK: 状态输出

    /// 供 AudioEngine.statusDict / engine.info / stats 合并
    func statusDict() -> [String: Any] {
        [
            "eqEnabled": eqEnabled,
            "eqActive": eqActive,
            "eqGains": eqGains.map { Double($0) },
            "peqEnabled": peqEnabled,
            "peqActive": peqActive,
            "peqBands": peqBands.count,
            "peqBandList": peqBands,
            "autoPreamp": autoPreamp,
            "limiter": limiter,
            "preamp": Double(powf(10, preampDb / 20)),
            "preampDb": Double(preampDb),
            "loudGain": Double(loudGain),
            "channelMode": channelModeName,
            "channelBalance": Double(balance),
            "crossfadeSec": crossfadeSec,
            "gapless": gapless,
            "bufferMs": bufferMs,
            "preload": preload,
            "resampleHq": resampleHq,
            "dsdMode": dsdMode,
            "dopBypass": dopBypass,
            "limiterClipBlocks": Int(params.limiterClipBlocks),
            "dspActive": anyDspActive,
            "vstActive": VST3Chain.shared.activeCount,
            "vstSlots": VST3Chain.shared.slotDicts(),
            "vstAvailable": VST3Chain.shared.available,
        ]
    }

    /// 链路各段（PLAN §3 约定的 chain）
    func chainInfo(sourceRate: Double, outputRate: Double, bitDepth: Int,
                   resampled: Bool, exclusive: Bool) -> [[String: Any]] {
        var out: [[String: Any]] = []
        out.append(["id": "source", "name": "源", "active": sourceRate > 0,
                    "detail": sourceRate > 0 ? "\(Int(sourceRate))Hz/\(bitDepth)bit" : "-"])
        let vstActive = VST3Chain.shared.activeCount
        out.append(["id": "vst", "name": "VST", "active": vstActive > 0,
                    "detail": vstActive > 0 ? VST3Chain.shared.activeNames : "未挂接"])
        out.append(["id": "eq", "name": "EQ", "active": eqActive,
                    "detail": eqActive ? "15 段生效" : (eqEnabled ? "全 0dB" : "关闭")])
        out.append(["id": "peq", "name": "PEQ", "active": peqActive,
                    "detail": peqActive ? "\(peqBands.count) 段" : "关闭"])
        out.append(["id": "channel", "name": "声道", "active": channelActive,
                    "detail": channelActive ? "\(channelModeName)/\(String(format: "%.2f", balance))" : "直通"])
        out.append(["id": "loud", "name": "响度", "active": loudActive,
                    "detail": "\(String(format: "%.1f", 20.0 * log10(Double(max(Float(1e-6), loudGain)))))dB"])
        out.append(["id": "preamp", "name": "前级/限幅", "active": preampActive || limiter,
                    "detail": preampActive ? "\(String(format: "%.1f", preampDb))dB" : "0dB"])
        out.append(["id": "resample", "name": "重采样", "active": resampled,
                    "detail": resampled
                        ? "\(Int(sourceRate))→\(Int(outputRate))Hz \(resampleHq ? "高质量预转换" : "系统混音器")"
                        : "直通"])
        var outDetail = outputRate > 0 ? "\(Int(outputRate))Hz · \(exclusive ? "独占" : "共享")" : "未打开"
        if dopBypass { outDetail += " · DoP 直通（DSP 旁路）" }
        out.append(["id": "output", "name": "输出", "active": true, "detail": outDetail])
        return out
    }

    // MARK: 工具

    private static func clampDb(_ v: Float) -> Float { min(max(v, -12), 12) }
    private static func clampPreamp(_ v: Float) -> Float { min(max(v, -24), 12) }
    private static func double(_ v: Any?) -> Double {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let n = v as? NSNumber { return n.doubleValue }
        return 0
    }
}

#endif
