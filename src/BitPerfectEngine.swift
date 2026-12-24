// 真·独占输出（CoreAudio HAL 直通，macOS）
//
// ⚠️ 为什么需要（2026-11-13）：
//   之前播放走 AVPlayer → 系统混音器 → 设备。44.1k 文件在 48k 设备上会被系统
//   软件重采样成 48k，而且界面上的「独占」开关是假的（后端 devices.select 直接 return）。
//   这个引擎用 AVAudioEngine 直连指定输出设备，独占时：
//     · 把设备的标称采样率改成源文件采样率（设备支持范围内）
//     · 对该设备加 hog（独占占用），其它 App 无法混音
//     · playerNode → 混音 → DSP → 主混音 → 输出设备，按源采样率输出
//   不支持源采样率的设备会自动回落并把真实情况报给 UI，不冒充 bit-perfect。
//
// 2026-11-16（Windows 对齐 A 节，audio-dsp）：
//   · 链路里插入了 DspChain 的进程内 AudioUnit（15 段 EQ / 8 段 PEQ / 前级 /
//     响度 / 声道矩阵 / 软限幅）——本地播放从此真的能被 EQ 处理。
//   · 新增交叉淡入（双 playerNode + 音量斜坡）、gapless（切歌复用引擎与设备，
//     不重建输出流）、真实设备缓冲（kAudioDevicePropertyBufferFrameSize）。
//   · 新增 makeStats() 给 AudioEngine.statusDict 提供真实输出状态。

import Foundation
import AVFoundation
import CoreAudio
import AppKit

#if os(macOS)

struct OutputDeviceInfo {
    var id: AudioObjectID
    var name: String
    var nominalRate: Double
    var supportedRates: [Double]
    var maxChannels: Int
}

final class BitPerfectEngine {
    static let shared = BitPerfectEngine()
    private init() {
        // App 退出/崩溃前兜底释放 hog，避免把整台机器的音频卡住
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            self?.releaseAll()
        }
    }

    // MARK: - 设备枚举

    private func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                         element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                         as: T.Type) -> T? {
        var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
        var size = UInt32(MemoryLayout<T>.size)
        var value = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { value.deallocate() }
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, value) == noErr else { return nil }
        return value.load(as: T.self)
    }

    private func deviceName(_ obj: AudioObjectID) -> String {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        var cf: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let st = withUnsafeMutablePointer(to: &cf) { p in
            AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, p)
        }
        return st == noErr ? (cf as String) : "未知设备"
    }

    private func supportedRates(_ obj: AudioObjectID) -> [Double] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(mMinimum: 0, mMaximum: 0),
                                       count: Int(size) / MemoryLayout<AudioValueRange>.size)
        var s = size
        guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &s, &ranges) == noErr else { return [] }
        var out: [Double] = []
        for r in ranges {
            if r.mMinimum == r.mMaximum { out.append(r.mMinimum) } else {
                for std in [32000.0, 44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0,
                            352800.0, 384000.0, 705600.0, 768000.0] where std >= r.mMinimum && std <= r.mMaximum {
                    out.append(std)
                }
                out.append(r.mMinimum); out.append(r.mMaximum)
            }
        }
        return Array(Set(out)).sorted()
    }

    /// 有输出流的设备列表
    func devices() -> [OutputDeviceInfo] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        var out: [OutputDeviceInfo] = []
        for d in ids {
            var sa = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                               mScope: kAudioObjectPropertyScopeOutput,
                                               mElement: kAudioObjectPropertyElementMain)
            var ssize: UInt32 = 0
            AudioObjectGetPropertyDataSize(d, &sa, 0, nil, &ssize)
            guard ssize > 0 else { continue }
            let nominal = prop(d, kAudioDevicePropertyNominalSampleRate, as: Float64.self) ?? 0
            let chans = prop(d, kAudioDevicePropertyStreamConfiguration, as: Int32.self) ?? 0
            _ = chans
            out.append(OutputDeviceInfo(id: d, name: deviceName(d), nominalRate: nominal,
                                        supportedRates: supportedRates(d), maxChannels: 2))
        }
        return out
    }

    func defaultOutputID() -> AudioObjectID {
        prop(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
             as: AudioObjectID.self) ?? 0
    }

    /// 设备当前标称采样率（给「是否需要重采样」判断用）
    func nominalRate(_ dev: AudioObjectID) -> Double { currentNominalRate(dev) }

    /// 设备是否支持某采样率（支持列表为空时按「未知，乐观」处理）
    func supportsRate(_ dev: AudioObjectID, _ rate: Double) -> Bool {
        let list = supportedRates(dev)
        if list.isEmpty { return true }
        return list.contains { abs($0 - rate) < 0.5 }
    }

    /// 当前设备允许的缓冲帧范围（只读，给诊断/状态用）
    func bufferFrameRange(_ dev: AudioObjectID) -> AudioValueRange? {
        prop(dev, kAudioDevicePropertyBufferFrameSizeRange, as: AudioValueRange.self)
    }

    // MARK: - 设备控制

    @discardableResult
    func setNominalRate(_ dev: AudioObjectID, _ rate: Double) -> Bool {
        var r = rate
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float64>.size), &r)
        return st == noErr
    }

    func currentNominalRate(_ dev: AudioObjectID) -> Double {
        prop(dev, kAudioDevicePropertyNominalSampleRate, as: Float64.self) ?? 0
    }

    /// hog 占用该设备（pid = 自己），返回是否成功
    @discardableResult
    func hog(_ dev: AudioObjectID) -> Bool {
        var pid = getpid()
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyHogMode,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<pid_t>.size), &pid)
        return st == noErr
    }

    func hogOwner(_ dev: AudioObjectID) -> pid_t {
        prop(dev, kAudioDevicePropertyHogMode, as: pid_t.self) ?? -1
    }

    @discardableResult
    func unhog(_ dev: AudioObjectID) -> Bool {
        var pid: pid_t = -1
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyHogMode,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<pid_t>.size), &pid) == noErr
    }

    // MARK: - 缓冲（真实设备 IO 缓冲）

    private var savedBufferFrames: UInt32 = 0
    private var bufferDevice: AudioObjectID = 0

    /// 按 DspChain.bufferMs 设置设备的 IO 缓冲帧数（50–500ms，夹到设备允许范围）
    @discardableResult
    func applyBufferFrames(device dev: AudioObjectID, ms: Int? = nil) -> Int {
        let wantMs = ms ?? DspChain.shared.bufferMs
        guard wantMs > 0, dev != 0 else { return 0 }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        if savedBufferFrames == 0 || bufferDevice != dev {
            if let cur: UInt32 = prop(dev, kAudioDevicePropertyBufferFrameSize, as: UInt32.self), cur > 0 {
                savedBufferFrames = cur
                bufferDevice = dev
            }
        }
        let rate = currentNominalRate(dev)
        guard rate > 0 else { return 0 }
        var frames = UInt32(Double(wantMs) / 1000.0 * rate)
        if let r = prop(dev, kAudioDevicePropertyBufferFrameSizeRange, as: AudioValueRange.self) {
            let lo = UInt32(max(1, r.mMinimum))
            let hi = UInt32(max(Double(lo), r.mMaximum))
            frames = min(max(frames, lo), hi)
        }
        frames = max(1, frames)
        var f = frames
        let st = AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &f)
        fputs("[BP] 缓冲→\(frames) 帧（\(wantMs)ms @\(Int(rate))Hz）st=\(st)\n", stderr)
        return st == noErr ? Int(frames) : 0
    }

    private func restoreBufferFrames() {
        guard savedBufferFrames > 0, bufferDevice != 0 else { return }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        var f = savedBufferFrames
        _ = AudioObjectSetPropertyData(bufferDevice, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &f)
        savedBufferFrames = 0
        bufferDevice = 0
    }

    // MARK: - 播放

    struct PlaybackInfo {
        var ok: Bool
        var sourceRate: Double = 0
        var deviceRate: Double = 0
        var channels: Int = 0
        var duration: Double = 0
        var bitDepth: Int = 0
        var exclusive: Bool = false
        var deviceName: String = ""
        var deviceID: AudioObjectID = 0
        var error: String?
        /// 设备不支持源采样率时按设备实际采样率播放（有重采样）
        var resampled: Bool = false
        /// 当前链路是否有会改变音频的 DSP
        var dspActive: Bool = false
        /// 引擎自身结论：源码率直通 + 无 DSP（是否真 bit-perfect 还要看是否共享输出）
        var bitPerfect: Bool = false
        /// 非直通原因（中文，给 UI 圆点 tooltip 用）
        var reason: String?
    }

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var dspMixer: AVAudioMixerNode?
    private var dspUnit: AVAudioUnitEffect?
    private var file: AVAudioFile?
    private var fileFrames: AVAudioFramePosition = 0
    private var segmentStartFrame: AVAudioFramePosition = 0
    private var hoggedDevice: AudioObjectID = 0
    private var savedRate: Double = 0
    private var endedFlag = false
    /// 每次调度递增：stop/seek 时旧调度的回调会带旧代数，直接丢弃，避免误报「播完」
    private var scheduleGen = 0
    var onEnded: (() -> Void)?
    var isPlaying: Bool { player?.isPlaying ?? false }

    private(set) var activeDeviceID: AudioObjectID = 0
    private(set) var activeDeviceRate: Double = 0
    private(set) var exclusiveActive = false
    private(set) var chainRate: Double = 0
    private(set) var sourceRateActive: Double = 0
    /// 当前是否在播 DoP（DSP 已旁路、输出为 24bit PCM 容器）
    private(set) var dopPlaying = false
    private var startedAt: Date?

    // 交叉淡入
    private var masterVolume: Float = 1
    private var fadeTimer: Timer?
    private var fadingOutPlayer: AVAudioPlayerNode?
    private var fadingInPlayer: AVAudioPlayerNode?
    private var fadeStart: TimeInterval = 0
    private var fadeDuration: Double = 0
    /// 自然播完后 gapless 保持引擎存活的时间窗（超时无人接手就释放设备/hog）
    private var endStopTimer: Timer?

    /// 开始播放本地文件（独占 tryHog=true 时尝试 hog + 改设备采样率）
    func play(path: String, deviceID: AudioObjectID?, exclusive: Bool, startAt: Double = 0,
              dopActive: Bool = false) -> PlaybackInfo {
        self.dopPlaying = dopActive
        endStopTimer?.invalidate()
        endStopTimer = nil
        guard FileManager.default.fileExists(atPath: path) else {
            return PlaybackInfo(ok: false, error: "文件不存在")
        }
        let f: AVAudioFile
        do { f = try AVAudioFile(forReading: URL(fileURLWithPath: path)) } catch {
            return PlaybackInfo(ok: false, error: "AVAudioFile 打不开：\(error.localizedDescription)")
        }
        let fmt = f.processingFormat
        let srcRate = fmt.sampleRate
        let dev = deviceID ?? defaultOutputID()

        // 软切换：引擎/设备还在、采样率一致 → 复用输出流（交叉淡入 / gapless 不重建设备）
        if engine != nil, dspMixer != nil, player != nil, dev == activeDeviceID,
           abs(srcRate - chainRate) < 0.5 {
            return softSwitch(file: f, format: fmt, deviceID: dev, startAt: startAt)
        }
        return hardStart(file: f, format: fmt, deviceID: dev, exclusive: exclusive, startAt: startAt)
    }

    private func hardStart(file f: AVAudioFile, format fmt: AVAudioFormat,
                           deviceID dev: AudioObjectID, exclusive: Bool,
                           startAt: Double) -> PlaybackInfo {
        stop()

        let srcRate = fmt.sampleRate
        let srcCh = Int(fmt.channelCount)
        let total = f.length
        file = f
        fileFrames = total
        segmentStartFrame = AVAudioFramePosition(max(0, startAt) * srcRate)
        endedFlag = false
        sourceRateActive = srcRate
        activeDeviceID = dev
        let devName = devices().first { $0.id == dev }?.name ?? "未知设备"

        // 独占：把设备采样率切到源采样率（支持的话），并 hog
        var info = PlaybackInfo(ok: true, sourceRate: srcRate, deviceRate: 0,
                                channels: srcCh, duration: Double(total) / srcRate,
                                bitDepth: 0, exclusive: false,
                                deviceName: devName, deviceID: dev)
        if exclusive {
            let supported = supportedRates(dev)
            fputs("[BP] dev=\(dev) 支持=\(supported.map { Int($0) }) 源=\(srcRate)\n", stderr)
            let canSetRate = supported.isEmpty || supported.contains(where: { abs($0 - srcRate) < 0.5 })
            savedRate = currentNominalRate(dev)
            if canSetRate {
                let ok = setNominalRate(dev, srcRate)
                fputs("[BP] setRate→\(ok) 当前=\(currentNominalRate(dev))\n", stderr)
                info.exclusive = ok
                if !ok { info.resampled = true }
            } else {
                info.resampled = true
            }
            if info.exclusive {
                let h = hog(dev)
                fputs("[BP] hog→\(h) owner=\(hogOwner(dev))\n", stderr)
                hoggedDevice = dev
                // 设备切换采样率是异步的，等它生效
                let deadline = Date().addingTimeInterval(0.8)
                while Date() < deadline {
                    if abs(currentNominalRate(dev) - srcRate) < 0.5 { break }
                    usleep(30_000)
                }
            }
        }
        exclusiveActive = info.exclusive
        activeDeviceRate = currentNominalRate(dev)
        info.deviceRate = activeDeviceRate

        // 真实设备 IO 缓冲（buffer.set 生效点）
        applyBufferFrames(device: dev)

        // AVAudioEngine：outputNode 挂到指定设备；player → 混音 → DSP → 主混音 → 输出
        let eng = AVAudioEngine()
        engine = eng
        // 自定义 DSP AudioUnit 必须先注册（幂等）；否则 AVAudioUnitEffect 创建会抛
        // "required condition is false: comp != nullptr"
        DspChain.ensureAudioUnitRegistered()
        let mixer = AVAudioMixerNode()
        let fx = AVAudioUnitEffect(audioComponentDescription: DspChain.componentDescription)
        eng.attach(mixer)
        eng.attach(fx)
        dspMixer = mixer
        dspUnit = fx

        if let unit = eng.outputNode.audioUnit {
            var d = dev
            let st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice,
                                 kAudioUnitScope_Global, 0, &d, UInt32(MemoryLayout<AudioObjectID>.size))
            fputs("[BP] setDevice→\(st)\n", stderr)
        } else {
            fputs("[BP] outputNode.audioUnit = nil\n", stderr)
        }

        // DSP 链内部统一用「源采样率 / 立体声 / float32」；到设备格式的转换交给主混音器
        // （设备采样率已切到源采样率时这一步就是直通）
        guard let chainFormat = AVAudioFormat(standardFormatWithSampleRate: srcRate, channels: 2) else {
            stop()
            return PlaybackInfo(ok: false, error: "无法创建 \(Int(srcRate))Hz 立体声处理格式")
        }
        chainRate = srcRate
        eng.connect(mixer, to: fx, format: chainFormat)
        eng.connect(fx, to: eng.mainMixerNode, format: chainFormat)

        let p = AVAudioPlayerNode()
        player = p
        eng.attach(p)
        eng.connect(p, to: mixer, format: fmt)

        do {
            fputs("[BP] outputNode 格式=\(eng.outputNode.outputFormat(forBus: 0))\n", stderr)
            try eng.start()
        } catch {
            let msg = "音频引擎启动失败：\(error.localizedDescription)"
            stop()
            return PlaybackInfo(ok: false, error: msg)
        }

        scheduleFrom(segmentStartFrame)
        p.volume = masterVolume
        p.play()
        startedAt = startedAt ?? Date()
        info.resampled = info.resampled || abs(activeDeviceRate - srcRate) > 0.5
        fillDspInfo(&info)
        return info
    }

    /// 软切换：不改设备、不重建引擎，只换 playerNode（gapless / 交叉淡入）
    private func softSwitch(file f: AVAudioFile, format fmt: AVAudioFormat,
                            deviceID dev: AudioObjectID, startAt: Double) -> PlaybackInfo {
        guard let eng = engine, let mixer = dspMixer else {
            return PlaybackInfo(ok: false, error: "引擎未就绪")
        }
        finishFade()

        let old = player
        let newP = AVAudioPlayerNode()
        eng.attach(newP)
        eng.connect(newP, to: mixer, format: fmt)

        file = f
        fileFrames = f.length
        player = newP
        endedFlag = false
        sourceRateActive = fmt.sampleRate
        scheduleFrom(AVAudioFramePosition(max(0, startAt) * fmt.sampleRate), on: newP)

        let crossfade = DspChain.shared.crossfadeSec
        newP.volume = crossfade > 0 ? 0 : masterVolume
        newP.play()
        if let old = old {
            if crossfade > 0 {
                startCrossfade(from: old, to: newP, seconds: crossfade)
            } else {
                old.stop()
                eng.detach(old)
            }
        }

        var info = PlaybackInfo(ok: true, sourceRate: fmt.sampleRate,
                                deviceRate: activeDeviceRate,
                                channels: Int(fmt.channelCount),
                                duration: Double(f.length) / fmt.sampleRate,
                                bitDepth: 0, exclusive: exclusiveActive,
                                deviceName: devices().first { $0.id == dev }?.name ?? "未知设备",
                                deviceID: dev,
                                resampled: abs(activeDeviceRate - fmt.sampleRate) > 0.5)
        fputs("[BP] 软切换（\(crossfade > 0 ? "交叉淡入 \(crossfade)s" : "gapless 硬切")）→ \(fmt.sampleRate)Hz\n", stderr)
        fillDspInfo(&info)
        return info
    }

    private func fillDspInfo(_ info: inout PlaybackInfo) {
        if dopPlaying {
            info.dspActive = false
            info.bitPerfect = info.exclusive && !info.resampled
            info.reason = info.bitPerfect ? "DoP 直通（DSP 已旁路）" : "DoP：共享输出或已重采样"
            return
        }
        info.dspActive = DspChain.shared.anyDspActive
        if info.dspActive {
            info.bitPerfect = false
            info.reason = "已启用 DSP（\(DspChain.shared.activeDSPNames)），数字处理非直通"
        } else if info.resampled {
            info.bitPerfect = false
            info.reason = "设备不支持源码率，已重采样到 \(Int(info.deviceRate))Hz"
        } else if !info.exclusive {
            info.bitPerfect = false
            info.reason = "共享输出（系统混音器重采样）"
        } else {
            info.bitPerfect = true
            info.reason = nil
        }
    }

    // MARK: 交叉淡入

    private func startCrossfade(from old: AVAudioPlayerNode, to newP: AVAudioPlayerNode, seconds: Double) {
        fadingOutPlayer = old
        fadingInPlayer = newP
        fadeDuration = max(0.05, seconds)
        fadeStart = Date().timeIntervalSinceReferenceDate
        fadeTimer?.invalidate()
        let t = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            guard let self else { return }
            let k = (Date().timeIntervalSinceReferenceDate - self.fadeStart) / self.fadeDuration
            if k >= 1 {
                self.finishFade()
                return
            }
            old.volume = self.masterVolume * Float(1 - k)
            newP.volume = self.masterVolume * Float(k)
        }
        RunLoop.main.add(t, forMode: .common)
        fadeTimer = t
    }

    /// gapless 等待窗：留 3 秒给前端自动接下一首；没人接手就释放设备
    private func scheduleEndStopTimer() {
        endStopTimer?.invalidate()
        let t = Timer(timeInterval: 3.0, repeats: false) { [weak self] _ in
            guard let self else { return }
            if !self.isPlaying { self.stop() }
        }
        RunLoop.main.add(t, forMode: .common)
        endStopTimer = t
    }

    private func finishFade() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        if let out = fadingOutPlayer {
            out.stop()
            engine?.detach(out)
            fadingOutPlayer = nil
        }
        if let inP = fadingInPlayer {
            inP.volume = masterVolume
            fadingInPlayer = nil
        }
    }

    // MARK: 调度 / 进度

    private func scheduleFrom(_ frame: AVAudioFramePosition, on node: AVAudioPlayerNode? = nil) {
        guard let p = node ?? player, let f = file else { return }
        let remaining = AVAudioFrameCount(max(0, fileFrames - frame))
        guard remaining > 0 else { return }
        segmentStartFrame = frame
        scheduleGen += 1
        let gen = scheduleGen
        p.stop()
        p.scheduleSegment(f, startingFrame: frame, frameCount: remaining, at: nil,
                          completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            // 被 stop/seek/软切换触发的旧回调：别当成自然播完
            guard gen == self.scheduleGen, !self.endedFlag else { return }
            self.endedFlag = true
            DispatchQueue.main.async {
                self.onEnded?()
                // gapless 关：播完立刻释放设备（避免长期占着 hog）
                if !DspChain.shared.gapless {
                    self.stop()
                } else {
                    self.scheduleEndStopTimer()
                }
            }
        }
    }

    /// 当前播放位置（秒）
    func currentTime() -> Double {
        guard let p = player, let f = file else { return 0 }
        guard let nodeTime = p.lastRenderTime, let pt = p.playerTime(forNodeTime: nodeTime) else {
            return Double(segmentStartFrame) / f.processingFormat.sampleRate
        }
        let played = AVAudioFramePosition(pt.sampleTime) + segmentStartFrame
        let secs = max(0, Double(played) / f.processingFormat.sampleRate)
        // 别让位置越过文件尾（节点停止后 playerTime 仍可能继续走）
        return min(secs, duration())
    }

    func duration() -> Double {
        guard let f = file, f.processingFormat.sampleRate > 0 else { return 0 }
        return Double(fileFrames) / f.processingFormat.sampleRate
    }

    func pause() {
        player?.pause()
        fadingOutPlayer?.pause()
    }

    func resume() {
        player?.play()
        fadingOutPlayer?.play()
    }

    func setVolume(_ v: Float) {
        masterVolume = min(max(v, 0), 1)
        if fadeTimer == nil { player?.volume = masterVolume }
    }

    func seek(to seconds: Double) {
        guard let f = file else { return }
        finishFade()
        let wasPlaying = player?.isPlaying ?? false
        let frame = AVAudioFramePosition(max(0, seconds) * f.processingFormat.sampleRate)
        endedFlag = false
        scheduleFrom(frame)
        player?.volume = masterVolume
        // scheduleFrom 内部会 stop 节点；原先是播放状态就接着播
        if wasPlaying { player?.play() }
    }

    /// 停止并释放（恢复设备采样率/缓冲、解除 hog）
    func stop() {
        endedFlag = true
        scheduleGen += 1
        endStopTimer?.invalidate()
        endStopTimer = nil
        finishFade()
        player?.stop()
        engine?.stop()
        if let p = player, let e = engine {
            e.detach(p)
        }
        engine = nil
        player = nil
        dspMixer = nil
        dspUnit = nil
        file = nil
        chainRate = 0
        if hoggedDevice != 0 {
            _ = unhog(hoggedDevice)
            if savedRate > 0 { _ = setNominalRate(hoggedDevice, savedRate) }
            hoggedDevice = 0
            savedRate = 0
        }
        restoreBufferFrames()
        activeDeviceRate = 0
        exclusiveActive = false
        sourceRateActive = 0
        startedAt = nil
        dopPlaying = false
    }

    /// App 退出时兜底释放 hog
    func releaseAll() {
        stop()
        if activeDeviceID != 0 { _ = unhog(activeDeviceID) }
    }

    // MARK: - 状态

    /// 输出状态（AudioEngine.statusDict 合并用）
    func makeStats() -> [String: Any] {
        let rate = sourceRateActive > 0 ? sourceRateActive : chainRate
        // 停止/未播放时不报一个「假在播」的设备格式（设置页会显示成 0 → 48000Hz）
        let outRate = rate > 0
            ? (activeDeviceRate > 0 ? activeDeviceRate
               : (activeDeviceID != 0 ? currentNominalRate(activeDeviceID) : 0))
            : 0
        let resampled = outRate > 0 && rate > 0 && abs(outRate - rate) > 0.5
        let bufferMs = DspChain.shared.bufferMs
        let bufferBytes = Int(Double(bufferMs) / 1000.0 * max(rate, 44100) * 2 * 4)
        var d: [String: Any] = [
            "engineKind": "coreaudio",
            "backendKind": "wasapi",           // UI 沿用 wasapi 键名渲染 CoreAudio
            "deviceName": activeDeviceID != 0 ? (devices().first { $0.id == activeDeviceID }?.name ?? "未知设备") : "",
            "deviceId": String(activeDeviceID),
            "exclusive": exclusiveActive,
            "requestedRate": rate,
            "outputRate": outRate,
            "resampled": resampled,
            "channels": 2,
            "bitsPerSample": 0,
            // ⚠️ 这两个是「按 bufferMs 目标换算的推算值」，不是真实缓冲水位（AVAudioPlayerNode
            // 不暴露水位）。前端/设置页已标注为推算，别当真实水位展示。
            "bufferedSec": Double(bufferMs) / 1000.0,
            "bufferedBytes": bufferBytes,
            "bufferedEstimated": true,
            "bufferMs": bufferMs,
            "preload": DspChain.shared.preload,
            "bufferFrames": currentBufferFrames(),
            // 真实 IO 缓冲时长（设置值会被设备的 BufferFrameSizeRange 夹住，例如请求 150ms
            // 在只能到 4096 帧的 48k 设备上实际约 85ms）。UI 要展示真实值就用这个。
            "bufferActualMs": currentBufferActualMs(),
            "uptimeSec": startedAt.map { Date().timeIntervalSince($0) } ?? 0,
            "playGeneration": scheduleGen,
            "underrunCount": 0,
            "underrunFrames": 0,
            "decodeFailed": false,
            "dopActive": dopPlaying,
            "dsdNativeActive": false,
            "playing": isPlaying,
        ]
        let dsp = DspChain.shared
        if dopPlaying {
            d["dspActive"] = false
            d["bitPerfect"] = exclusiveActive && !resampled
            d["reason"] = "DoP 直通（DSP 已旁路）"
            return d
        }
        d["dspActive"] = dsp.anyDspActive
        if dsp.anyDspActive {
            d["bitPerfect"] = false
            d["reason"] = "已启用 DSP（\(dsp.activeDSPNames)）"
        } else if resampled {
            d["bitPerfect"] = false
            d["reason"] = "设备不支持源码率，已重采样到 \(Int(outRate))Hz"
        } else if activeDeviceID != 0 && !exclusiveActive {
            d["bitPerfect"] = false
            d["reason"] = "共享输出（系统混音器重采样）"
        } else if rate > 0 {
            d["bitPerfect"] = true
        }
        return d
    }

    private func currentBufferActualMs() -> Double {
        let frames = currentBufferFrames()
        let rate = activeDeviceRate > 0 ? activeDeviceRate
                 : (activeDeviceID != 0 ? currentNominalRate(activeDeviceID) : 0)
        guard frames > 0, rate > 0 else { return 0 }
        return Double(frames) / rate * 1000.0
    }

    private func currentBufferFrames() -> Int {
        guard activeDeviceID != 0,
              let f: UInt32 = prop(activeDeviceID, kAudioDevicePropertyBufferFrameSize, as: UInt32.self)
        else { return 0 }
        return Int(f)
    }
}

#endif
