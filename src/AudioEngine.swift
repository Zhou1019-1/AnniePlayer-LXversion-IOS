// 音频引擎 —— 用 AVPlayer 替代原来的 AnnieEngine
//
// 他们的 UI 通过 window.mine.engine({cmd: '...', ...}) 控制播放。
// 这里把这些命令翻译成 AVPlayer 操作。
//
// 命令格式（从他们的代码推断）：
//   engine({cmd: 'play', path: '...'})
//   engine({cmd: 'pause'})
//   engine({cmd: 'stop'})
//   engine({cmd: 'seek', position: 12.5})
//   engine({cmd: 'volume', volume: 0.8})

import Foundation
import AVFoundation
import MediaPlayer
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class AudioEngine: ObservableObject {
    static let shared = AudioEngine()

    private var player: AVPlayer?
    /* 2026-11-15：记住用户/前端设定的音量。
     *   原因：playFile 每次都新建 AVPlayer（volume 默认 1），而「切歌时先压到 0 再预载」
     *   只作用在旧 player 上 → 新歌一瞬间以音量 1 出声，随后被躲开，听感就是
     *   「新歌先响一下、停住、加载完再从头播」。现在新 player 建好立刻套上目标音量。 */
    private var desiredVolume: Float = 1
    private var timeObserver: Any?
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var currentPath: String = ""
    /// 一首播完时的原生回调（给播放页做自动下一首 / 循环 / 单曲重播）。
    ///   只读通知，不改任何播放行为：AVPlayer 与 macOS 独占两条路都会调它。
    var onTrackEnded: (() -> Void)?
    // MARK: 交叉淡入（AM 传统 crossfade：两首重叠、一降一升）
    /// 正在淡出的上一首（它仍然是「活的」，只是不再由 player 持有）
    private var fadeOutPlayer: AVPlayer?
    private var fadeTimer: Timer?
    private var xfadeTicks = 0
    /// 正在播放的 DSD 源文件（非空时表示由原生解码转 PCM 播放）
    private var dsdSourcePath: String = ""
    private(set) var dsdInfo: DsdFileInfo?
    /// DSD 解码任务（切歌/停止时作废）
    private var dsdTask: Task<Void, Never>?
    private var dsdToken: UInt64 = 0
    /// AVPlayerItem 状态观察（格式不支持时及时报错，而不是静默无声）
    private var itemStatusObs: NSKeyValueObservation?
    private var loadWatchdog: Task<Void, Never>?
    /// 本次播放已报错（格式不支持/文件坏）——抑制后续 format 事件覆盖错误提示
    private var playFailed = false
    /// ffmpeg 兜底转码任务（APE/WavPack/TTA/TAK/WMA 等系统不解的格式）
    private var ffTask: Task<Void, Never>?
    private var ffToken: UInt64 = 0
    /// 当前播放是不是 ffmpeg 转出来的 FLAC
    private var ffSourcePath: String = ""
    // MARK: 真·独占输出状态（macOS）
    /// 用户选择的输出设备（CoreAudio AudioObjectID，0=跟随系统默认）
    private var selectedDeviceID: UInt32 = 0
    /// 是否启用独占直通（默认开）
    private var exclusiveOutput: Bool = true
    /// 当前是否正由 BitPerfectEngine 播放
    private var usingBitPerfect = false
    /// 独占播放的进度定时器
    private var bpTimer: Timer?
    /// 已经报过「播完」（防完成回调 + 位置兜底重复报）
    private var bpEndEmitted = false
    /// 最近一次独占播放的真实信息（给 UI 显示）
    private var bpInfo: [String: Any] = [:]
    /// 最近一次推给前端的 format 载荷（DSP 开关变化时用它重推，保证 bp 圆点即时更新）
    private var lastFormatPayload: [String: Any] = [:]
    /// 是否刷新系统「正在播放」（控制中心/媒体键）。设置页可关，不影响播放与 AirPlay。
    private var nowPlayingEnabled = true
    /// 起播过程中抑制 DSP 变更触发的 format 重推（loud.set 会先于 play 生效）
    private var suppressDspFormatEmit = false
    /// 整轨预载任务（切歌时作废）
    private var preloadTask: Task<Void, Never>?
    private var preloadToken: UInt64 = 0
    /// 高质量重采样预转换任务（切歌时作废）
    private var resampleTask: Task<Void, Never>?
    private var resampleToken: UInt64 = 0
    /// 当前播放是否为 DoP 直通（DSP 全程旁路）
    private var dopPlaybackActive = false
    /// 最近一次 DoP 回落原因（状态/诊断用）
    private var dopFallbackReason: String?
    #if os(macOS)
    /// AVPlayer 路径（在线流 / 独占引擎回退）的实时 DSP tap
    private var streamTap: MTAudioProcessingTap?
    private var streamTapItem: AVPlayerItem?
    private var streamTapAttached = false
    private var streamTapError: String?
    private var streamTapTask: Task<Void, Never>?
    #endif

    private init() {
        setupRemoteCommands()
        #if os(macOS)
        // DSP 参数一变就让 format 事件重算 bit-perfect 结论（圆点即时变黄/变绿）
        DspChain.shared.onChange = { [weak self] in
            self?.refreshDspState()
        }
        #endif
    }

    // MARK: - 处理 UI 命令

    func handle(args: [Any]) async -> Any? {
        // ⚠️ 他们的调用格式是 engine(method, params, timeout)（2026-10-21）：
        //    第一个参数是**方法名字符串**，第二个是参数对象。
        //    例如：engine('play', {path: '...'}, 30000)
        let cmd = (args.first as? String) ?? ""
        let d = (args.count > 1 ? args[1] as? [String: Any] : nil) ?? [:]
        fputs("AudioEngine.handle: cmd=\(cmd) args=\(String(describing: args).prefix(200))\n", stderr)

        switch cmd {
        case "play", "load", "play.crossfade":
            // ⚠️ 他们还会用 play.crossfade（2026-10-21）：
            //    有交叉淡入设置时走这个方法，参数和 play 一样。
            // 2026-11-16：前端还会带 offsetSec（CUE 分轨/恢复位置）和 loudGain（响度归一化），
            //    以前全被忽略 —— 起播位置永远 0、响度增益永远不生效。
            let path = (d["path"] as? String) ?? (d["url"] as? String) ?? ""
            let startAt = (d["offsetSec"] as? Double) ?? (d["startAt"] as? Double) ?? 0
            #if os(macOS)
            // 响度增益必须在起播前写进 DSP 链，但不要在切歌瞬间用「上一首」的 format 重推
            suppressDspFormatEmit = true
            if let lg = d["loudGain"] as? Double {
                DspChain.shared.setLoudGain(Float(lg))
            }
            suppressDspFormatEmit = false
            #endif
            fputs("AudioEngine play: path=\(path.prefix(80)) offset=\(startAt)\n", stderr)
            if !path.isEmpty { play(path: path, startAt: startAt) }
            return ["ok": true]

        case "pause":
            #if os(macOS)
            if usingBitPerfect { BitPerfectEngine.shared.pause() }
            #endif
            if fadeTimer != nil { finishCrossfade() }
            player?.pause(); isPlaying = false
            emit("state", ["state": "paused"])
            #if os(iOS)
            // 暂停 3 秒还没恢复播放就把音频会话交还（让 Apple Music 等能出声）
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, !self.isPlaying else { return }
                self.deactivateSession()
            }
            #endif
            return ["ok": true]

        case "resume":
            #if os(iOS)
            configureAudioSession()
            #endif
            #if os(macOS)
            if usingBitPerfect { BitPerfectEngine.shared.resume() }
            #endif
            player?.play(); isPlaying = true
            emit("state", ["state": "playing"])
            return ["ok": true]

        case "stop":
            stop()
            emit("state", ["state": "stopped"])
            return ["ok": true]

        case "seek":
            // 真实电平表跟随 seek 重新定位解码器
            let sk = (d["position"] as? Double) ?? (d["seconds"] as? Double) ?? 0
            LRMeter.shared.seek(to: sk)
            // ⚠️ 参数名是 seconds（2026-10-21）：
            //    之前读 position/pos，全是 nil → seek 到 0 → 表现为「点进度条重新播放」。
            var pos = (d["seconds"] as? Double)
                   ?? (d["position"] as? Double) ?? (d["pos"] as? Double) ?? 0
            if pos < 0 { pos = 0 }
            fputs("AudioEngine seek → \(pos)s\n", stderr)
            #if os(macOS)
            if usingBitPerfect { BitPerfectEngine.shared.seek(to: pos) }
            #endif
            await player?.seek(to: CMTime(seconds: pos, preferredTimescale: 600),
                               toleranceBefore: .zero, toleranceAfter: .zero)
            // seek 后立即推一次位置，让歌词/进度条同步
            self.currentTime = pos
            emit("position", ["seconds": pos, "duration": self.duration])
            return ["ok": true]

        case "volume":
            let v = (d["volume"] as? Double) ?? 1.0
            desiredVolume = Float(v)
            #if os(macOS)
            if usingBitPerfect { BitPerfectEngine.shared.setVolume(Float(v)) }
            #endif
            player?.volume = desiredVolume
            return ["ok": true]

        case "volume.set":
            // 2026-11-16：前端所有音量入口（滑块/主题/遥控/AM 界面）发的都是 volume.set，
            // 之前落到 default → 音量滑块是假的。这里和 volume 同义（参数名 gain）。
            let v = (d["gain"] as? Double) ?? (d["volume"] as? Double) ?? 1.0
            desiredVolume = Float(min(max(v, 0), 1))
            #if os(macOS)
            if usingBitPerfect { BitPerfectEngine.shared.setVolume(desiredVolume) }
            #endif
            player?.volume = desiredVolume
            return ["ok": true, "gain": Double(desiredVolume)]

        case "ffmpegCheck":
            // 前端「重新检测」用：装好 ffmpeg 后不用重启 App
            #if os(macOS)
            let ok = FFmpegTool.shared.resetCache()
            let p = FFmpegTool.shared.ffmpegPath() ?? ""
            fputs("[FFMPEG] 重新检测 → \(ok ? "已安装 \(p)" : "未安装")\n", stderr)
            return ["ok": ok, "path": p]
            #else
            return ["ok": false, "path": ""]
            #endif

        case "devices.list", "devices":
            #if os(macOS)
            let list = BitPerfectEngine.shared.devices()
            let defID = BitPerfectEngine.shared.defaultOutputID()
            var arr: [[String: Any]] = list.map {
                ["id": String($0.id), "name": $0.name,
                 "rate": $0.nominalRate, "rates": $0.supportedRates,
                 "default": $0.id == defID,
                 // DoP 能力：设备支持 176.4kHz（DSD64 → 176.4k/24bit）即认为可用；
                 // DSD128/256 需要 352.8/705.6k，播放时再逐次校验，不支持就回落 PCM。
                 "dop": $0.supportedRates.isEmpty
                        || $0.supportedRates.contains { abs($0 - 176_400) < 0.5 }]
            }
            if arr.isEmpty {
                arr = [["id": "0", "name": "系统默认输出", "rate": 0, "rates": [], "default": true, "dop": false]]
            }
            let cur = selectedDeviceID != 0 ? selectedDeviceID : defID
            return [
                // kind 用 wasapi 以兼容现有 UI 的设备选择器（渲染时统一显示 CoreAudio）
                "current": ["kind": "wasapi", "id": String(cur),
                            "exclusive": exclusiveOutput],
                // UI 沿用 wasapi/asio 两组键名；CoreAudio 设备放 wasapi 槽
                "wasapi": arr,
                "asio": [],
            ]
            #else
            return [["id": "default", "name": "系统默认输出", "default": true]]
            #endif

        case "devices.select":
            #if os(macOS)
            let kind = (d["kind"] as? String) ?? "coreaudio"
            _ = kind
            if let idStr = d["id"] as? String, let id = UInt32(idStr) {
                selectedDeviceID = id
            } else if d["id"] is NSNull {
                selectedDeviceID = 0
            }
            if let ex = d["exclusive"] as? Bool { exclusiveOutput = ex }
            fputs("[BP] 设备选择 device=\(selectedDeviceID) exclusive=\(exclusiveOutput)\n", stderr)
            // 正在播就按新设置重开（保持进度）
            if !currentPath.isEmpty, !currentPath.lowercased().hasPrefix("http") {
                let pos = currentTime
                let src = dsdSourcePath.isEmpty ? currentPath : dsdSourcePath
                let wasDSD = !dsdSourcePath.isEmpty
                if wasDSD { playDsd(source: src) } else { play(path: src) }
                if pos > 0 { Task { try? await Task.sleep(nanoseconds: 300_000_000); _ = await self.handle(args: ["seek", ["seconds": pos]]) } }
            }
            return ["ok": true]
            #else
            return ["ok": true]
            #endif

        case "exclusive.set":
            if let on = d["on"] as? Bool { exclusiveOutput = on }
            fputs("[BP] 独占开关 → \(exclusiveOutput)\n", stderr)
            return ["ok": true, "exclusive": exclusiveOutput]

        case "state", "status", "stats", "engine.info", "info":
            fputs("AudioEngine state → playing=\(isPlaying) pos=\(currentTime)\n", stderr)
            return statusDict

        // MARK: 音频 DSP（Windows 对齐 A 节 · 2026-11-16）
        //  前端 eq.js / settings.js / player.js 早就在发这些命令，此前全落到 default
        //  → 全是假开关。现在统一转给 DspChain（macOS 生效；iOS 明确回报未实现）。
        case "eq.set", "dsp.set", "peq.set", "loud.set", "channel.set",
             "crossfade.set", "gapless.set", "buffer.set", "resample.set", "dsd.setMode":
            #if os(macOS)
            let r = DspChain.shared.handle(cmd: cmd, args: d)
            fputs("[DSP] \(cmd) → ok=\((r["ok"] as? Bool) ?? false) \((r["reason"] as? String) ?? "")\n", stderr)
            // 参数一改，DspChain.onChange 会回调 refreshDspState() 重推 format
            // （bit-perfect 圆点马上变黄/变绿），这里不重复推。
            // buffer.set 要真实影响设备 IO 缓冲（播放中立即生效）
            if cmd == "buffer.set", usingBitPerfect {
                let dev = selectedDeviceID == 0 ? BitPerfectEngine.shared.defaultOutputID() : selectedDeviceID
                BitPerfectEngine.shared.applyBufferFrames(device: dev)
            }
            return r
            #else
            return ["ok": false, "error": "iOS 端未实现音频 DSP（\(cmd)）",
                    "reason": "iOS 端未实现音频 DSP（\(cmd)）"]
            #endif

        case "smtcUpdate":
            // macOS 的「正在播放」= MPNowPlayingInfoCenter（控制中心/媒体键）。
            // 关掉只是不再刷新系统媒体信息，播放链路 / AirPlay 完全不受影响。
            if let on = d["enabled"] as? Bool {
                nowPlayingEnabled = on
            } else if let off = d["off"] as? Bool {
                // 兼容前端旧写法：smtcUpdate({off:true})
                nowPlayingEnabled = !off
            }
            if !nowPlayingEnabled {
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
                if #available(macOS 10.12.2, *) {
                    MPNowPlayingInfoCenter.default().playbackState = .stopped
                }
            } else {
                updateNowPlaying()
            }
            fputs("[SMTC] nowPlaying → \(nowPlayingEnabled)\n", stderr)
            return ["ok": true, "enabled": nowPlayingEnabled]

        case "vst.list", "vst.add", "vst.remove", "vst.move", "vst.enable", "vst.params",
             "vst.setParam", "vst.state", "vst.setState", "vst.openEditor", "vst.closeEditor",
             "vst.scan":
            #if os(macOS)
            let r = await VST3Chain.shared.handle(cmd: cmd, args: d)
            // VST 变化会改变 bit-perfect 结论（有插件在链上就变黄），重推 format
            if !suppressDspFormatEmit { refreshDspState() }
            fputs("[VST] \(cmd) → ok=\((r["ok"] as? Bool) ?? false)\n", stderr)
            return r
            #else
            return ["ok": false, "error": "iOS 端不支持 VST3 效果器",
                    "reason": "iOS 端不支持 VST3 效果器"]
            #endif

        case "loud.get":
            return statusDict

        case "output.list":
            return [["id": "default", "name": "系统默认输出", "default": true]]

        default:
            return ["ok": true]
        }
    }

    // MARK: - 播放控制
    /// 按扩展名给音频流声明 MIME（AVURLAsset 的 out-of-band MIME），
    /// 避免 AirPlay 把 http 音频当成视频推给接收端。
    static func mimeForAudio(url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "mp3": return "audio/mpeg"
        case "m4a", "m4b", "mp4": return "audio/mp4"
        case "aac": return "audio/aac"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "aif", "aiff": return "audio/aiff"
        case "caf": return "audio/x-caf"
        default: return nil
        }
    }

    func play(path: String, startAt: Double = 0) {
        #if os(macOS)
        // 非 DSD 播放开始：退出 DoP 旁路（DSP 恢复用户设置）
        dopPlaybackActive = false
        DspChain.shared.setDoPBypass(false)
        #endif
        // ⚠️ 2026-11-13：DSF/DFF 走原生软解（AVFoundation 不支持 DSD，会静默失败）。
        //    解码成 PCM 后交给原来的 AVPlayer 链路，进度/seek/歌词不动。
        if DsdDecoder.isDsd(path: path) {
            playDsd(source: path, startAt: startAt)
            return
        }
        let ext = (path as NSString).pathExtension.lowercased()
        #if os(macOS)
        if AudioEngine.ffmpegOnlyExts.contains(ext) {
            playViaFFmpeg(source: path, startAt: startAt)
            return
        }
        #else
        // iOS 没有 ffmpeg（FFmpegTool 只在 macOS 存在）：这些格式本机解不了。
        // 不静默返回成功、不崩溃，直接给一条明确失败，交给上层的在线音源/换源逻辑接管。
        if AudioEngine.ffmpegOnlyExts.contains(ext) {
            fputs("[FFMPEG] iOS 无 ffmpeg，本地不转码: \(path)\n", stderr)
            currentPath = path
            playFailed = true
            isPlaying = false
            emit("state", ["state": "error",
                           "needFFmpeg": false,
                           "ext": ext,
                           "path": path,
                           "message": AudioEngine.unsupportedMessage(ext: ext)])
            return
        }
        #endif
        dsdSourcePath = ""
        dsdInfo = nil
        ffSourcePath = ""
        playFile(path: path, startAt: startAt)
    }

    // MARK: - 独占直通播放

    #if os(macOS)
    /// 尝试用 BitPerfectEngine 播本地文件；成功返回 true
    private func startBitPerfect(path: String, startAt: Double = 0) -> Bool {
        let dev = selectedDeviceID == 0 ? BitPerfectEngine.shared.defaultOutputID() : selectedDeviceID
        let info = BitPerfectEngine.shared.play(path: path, deviceID: dev,
                                                exclusive: exclusiveOutput, startAt: startAt,
                                                dopActive: DspChain.shared.dopBypass)
        guard info.ok else {
            fputs("[BP] 独占播放失败，回退 AVPlayer：\(info.error ?? "-")\n", stderr)
            return false
        }
        usingBitPerfect = true
        currentPath = path
        duration = info.duration
        isPlaying = true
        bpInfo = [
            "device": info.deviceName, "deviceID": Int(info.deviceID),
            "deviceRate": info.deviceRate, "sourceRate": info.sourceRate,
            "exclusive": info.exclusive, "resampled": info.resampled,
            "channels": info.channels, "dspActive": info.dspActive,
            "bitPerfect": info.bitPerfect, "reason": info.reason ?? "",
        ]
        fputs("[BP] 独占播放 \(path) 源=\(Int(info.sourceRate))Hz 设备=\(Int(info.deviceRate))Hz exclusive=\(info.exclusive) resampled=\(info.resampled) dsp=\(info.dspActive) dev=\(info.deviceName)\n", stderr)

        BitPerfectEngine.shared.onEnded = { [weak self] in
            guard let self, !self.bpEndEmitted else { return }
            self.bpEndEmitted = true
            self.bpTimer?.invalidate(); self.bpTimer = nil
            self.isPlaying = false
            self.emit("state", ["state": "ended"])
            self.onTrackEnded?()
        }
        startBPTimer()
        LRMeter.shared.start(path: path, at: max(0, startAt))

        // 推真实格式（从文件元数据读，不猜）
        let meta = AudioMetaService.shared.metaFullBatch([path])[path] ?? [:]
        let rawCodec = (meta["codec"] as? String) ?? "PCM"
        var payload: [String: Any] = [
            "codec": AudioEngine.friendlyCodec(rawCodec, fallbackExt: (path as NSString).pathExtension.lowercased()),
            "sampleRate": info.sourceRate,
            "requestedRate": info.sourceRate,
            "bitDepth": (meta["bitDepth"] as? Int) ?? 16,
            "channels": info.channels,
            "backend": "coreaudio",
            "device": info.deviceName,
            "exclusive": info.exclusive,
            "resampled": info.resampled,
            "deviceRate": info.deviceRate,
        ]
        if let c = meta["codec"] as? String {
            payload["codec"] = AudioEngine.friendlyCodec(c, fallbackExt: (path as NSString).pathExtension.lowercased())
        }
        // DSD / ffmpeg 转码源：沿用源格式徽标
        if let info2 = dsdInfo {
            payload["codec"] = info2.formatName
            payload["bitDepth"] = 1
            payload["dsd"] = true
            payload["decodedRate"] = info2.pcmRate
        } else if !ffSourcePath.isEmpty {
            let fm = FFmpegTool.shared.probe(ffSourcePath)
            if let c = fm["codec"] as? String, !c.isEmpty { payload["codec"] = c }
            if let b = fm["bitDepth"] as? Int, b > 0 { payload["bitDepth"] = b }
            payload["ffmpeg"] = true
        }
        // DoP 直通：载荷按 DSD 源 + 24bit PCM 容器报
        if DspChain.shared.dopBypass {
            payload["dop"] = true
            payload["dopActive"] = true
        }
        // bit-perfect 结论：独占 + 无重采样 + 非 DSD 转 PCM + 无 DSP 处理
        let bp = bitPerfectState()
        payload["bitPerfect"] = bp.ok
        if let why = bp.reason { payload["reason"] = why }
        if let d = dsdInfo {
            // DSD 已经软解成 PCM 输出，outFormat 必须是 PCM 的真实位深，不能写成 1bit
            payload["outFormat"] = "PCM \(AudioEngine.khzText(Double(d.pcmRate)))/24bit"
        } else {
            payload["outFormat"] = "\(AudioEngine.khzText(info.deviceRate))/\((payload["bitDepth"] as? Int) ?? 16)bit"
        }
        payload["dspActive"] = DspChain.shared.anyDspActive
        lastFormatPayload = payload
        emit("format", payload)
        emit("backend", ["kind": "coreaudio", "name": "CoreAudio", "device": info.deviceName,
                         "exclusive": info.exclusive, "deviceRate": info.deviceRate])
        updateNowPlaying()
        return true
    }

    private func startBPTimer() {
        bpTimer?.invalidate()
        bpEndEmitted = false
        bpTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, self.usingBitPerfect else { return }
            let t = BitPerfectEngine.shared.currentTime()
            // 自己判播完：COM 完成回调在部分设备上不触发，用位置兜底
            if self.duration > 0, t >= self.duration - 0.08, !self.bpEndEmitted {
                self.bpEndEmitted = true
                self.currentTime = self.duration
                self.stopBitPerfect()
                self.isPlaying = false
                self.emit("state", ["state": "ended"])
                self.onTrackEnded?()
                return
            }
            self.currentTime = t
            let lr = LRMeter.shared.tick()
            self.emit("position", ["seconds": t, "duration": self.duration])
            self.emit("lrlevel", ["l": lr.l, "r": lr.r])
            self.pushProgress()
        }
        if let t = bpTimer { RunLoop.main.add(t, forMode: .common) }
    }

    private func stopBitPerfect() {
        bpTimer?.invalidate(); bpTimer = nil
        if usingBitPerfect {
            BitPerfectEngine.shared.onEnded = nil
            BitPerfectEngine.shared.stop()
            usingBitPerfect = false
        }
    }
    #endif

    // MARK: - ffmpeg 兜底（系统不解的格式）

    /// 这些格式 macOS 没有系统解码器，只能借 ffmpeg 转 FLAC 后播放
    static let ffmpegOnlyExts: Set<String> = ["ape", "wv", "tta", "tak", "wma", "mpc", "shn", "ofr"]

    /// 播 ffmpeg-only 格式：有 ffmpeg → 转 FLAC（缓存）再播；没有 → 发引导信号给 UI
    private func playViaFFmpeg(source: String, startAt: Double = 0) {
        #if os(macOS)
        ffToken &+= 1
        let token = ffToken
        ffTask?.cancel()
        stop()
        currentPath = source
        dsdSourcePath = ""
        dsdInfo = nil
        ffSourcePath = source
        isPlaying = false
        playFailed = false

        guard FFmpegTool.shared.isAvailable else {
            // 没装 ffmpeg：明确告诉 UI，让它出「怎么装」的引导
            fputs("[FFMPEG] 未安装，无法播放 \(source)\n", stderr)
            playFailed = true
            isPlaying = false
            emit("state", ["state": "error",
                           "needFFmpeg": true,
                           "ext": (source as NSString).pathExtension.lowercased(),
                           "path": source,
                           "message": "这个格式需要 ffmpeg 才能播放（macOS 自带解码器不支持）"])
            return
        }

        let meta = FFmpegTool.shared.probe(source)
        if let d = meta["duration"] as? Double, d > 0 { duration = d }
        emit("state", ["state": "decoding", "path": source,
                       "reason": "正在用 ffmpeg 转码（首次较慢，之后有缓存）"])

        // 缓存命中直接播
        let cache = FFmpegTool.cachePath(for: source)
        if let sz = (try? FileManager.default.attributesOfItem(atPath: cache))?[.size] as? Int64,
           sz > 1024 {
            fputs("[FFMPEG] 命中缓存 \(cache)\n", stderr)
            playFile(path: cache, startAt: startAt)
            emitFFmpegFormat(meta: meta)
            return
        }

        let srcPath = source
        ffTask = Task.detached(priority: .userInitiated) {
            fputs("[FFMPEG] 开始转码 \(srcPath)\n", stderr)
            let r = FFmpegTool.shared.transcodeToFLAC(source: srcPath) { p in
                guard !Task.isCancelled else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.ffToken == token else { return }
                    self.emit("dsdprogress", ["progress": p, "label": "ffmpeg 转码中"])
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.ffToken == token else { return }
                if r.ok {
                    fputs("[FFMPEG] 转码完成 → \(r.flacPath)\n", stderr)
                    self.playFile(path: r.flacPath, startAt: startAt)
                    self.emitFFmpegFormat(meta: meta)
                } else {
                    fputs("[FFMPEG] 转码失败: \(r.error ?? "-")\n", stderr)
                    self.playFailed = true
                    self.isPlaying = false
                    self.emit("state", ["state": "error",
                                        "message": "转码失败：\(r.error ?? "未知错误")"])
                }
            }
        }
        #else
        // iOS：FFmpegTool 不存在（FFmpegTool.swift 整个文件包在 #if os(macOS) 里）。
        // 防御性降级：明确报失败，绝不静默返回成功，也不崩；让上层的在线音源/换源逻辑继续接管。
        let e = (source as NSString).pathExtension.lowercased()
        fputs("[FFMPEG] iOS 无 ffmpeg，跳过兜底转码 \(source)\n", stderr)
        ffSourcePath = ""
        playFailed = true
        isPlaying = false
        emit("state", ["state": "error",
                       "needFFmpeg": false,
                       "ext": e,
                       "path": source,
                       "message": AudioEngine.unsupportedMessage(ext: e)])
        #endif
    }

    /// 把真实输出状态（设备/独占/是否重采样）并进 format 事件，避免徽标撒谎
    private func withOutputInfo(_ payload: [String: Any]) -> [String: Any] {
        guard !bpInfo.isEmpty else { return payload }
        var p = payload
        p["device"] = bpInfo["device"]
        p["exclusive"] = bpInfo["exclusive"]
        p["resampled"] = bpInfo["resampled"]
        p["deviceRate"] = bpInfo["deviceRate"]
        p["backend"] = "coreaudio"
        return p
    }

    /// ffmpeg 转码后的徽标（显示源文件真实格式）
    private func emitFFmpegFormat(meta: [String: Any]) {
        var payload: [String: Any] = [
            "codec": "FLAC",
            "sampleRate": 44100,
            "requestedRate": 44100,
            "bitDepth": 16,
            "channels": 2,
            "ffmpeg": true,
        ]
        if let c = meta["codec"] as? String, !c.isEmpty { payload["codec"] = c }
        if let r = meta["sampleRate"] as? Double, r > 0 {
            payload["sampleRate"] = r; payload["requestedRate"] = r
        }
        if let b = meta["bitDepth"] as? Int, b > 0 { payload["bitDepth"] = b }
        if let ch = meta["channels"] as? Int, ch > 0 { payload["channels"] = ch }
        // ffmpeg 转码来的 FLAC：源文件本身不是系统能直解的格式，不算 bit-perfect
        let out = withOutputInfo(payload)
        var p2 = out
        let bp = bitPerfectState()
        p2["bitPerfect"] = bp.ok
        if let why = bp.reason { p2["reason"] = why }
        let devRate = (bpInfo["deviceRate"] as? Double) ?? 0
        p2["outFormat"] = "\(AudioEngine.khzText(devRate))/\((p2["bitDepth"] as? Int) ?? 16)bit"
        lastFormatPayload = p2
        emit("format", p2)
    }

    // MARK: - DSD DoP 直通（第二阶段）

    #if os(macOS)
    /// 尝试 DoP：设备支持目标采样率 + 独占输出 → 打包 24bit DoP PCM 后独占直通。
    /// 返回 false 表示条件不满足（调用方回落 PCM 软解），原因已通过 notify 推给 UI。
    private func startDoP(source: String, startAt: Double) -> Bool {
        guard let info = DsdDecoder.shared.probe(path: source) else {
            notifyDoPFallback("DSD 文件头解析失败，无法 DoP，已回落 PCM 软解")
            return false
        }
        guard exclusiveOutput else {
            notifyDoPFallback("DoP 需要独占输出（当前是共享模式），已回落 PCM 软解")
            return false
        }
        let dev = selectedDeviceID == 0 ? BitPerfectEngine.shared.defaultOutputID() : selectedDeviceID
        let target = DsdDoP.targetRate(for: info)
        guard target > 0, BitPerfectEngine.shared.supportsRate(dev, target) else {
            notifyDoPFallback("设备不支持 \(Int(target))Hz/24bit（\(info.formatName) DoP），已回落 PCM 软解")
            return false
        }
        dsdToken &+= 1
        let token = dsdToken
        dsdTask?.cancel()
        stop()
        currentPath = source
        dsdSourcePath = source
        dsdInfo = info
        isPlaying = false
        duration = info.duration
        dopFallbackReason = nil
        emit("state", ["state": "decoding", "path": source,
                       "reason": "DoP 打包中（\(info.formatName) → \(Int(target))Hz/24bit，首次较慢，之后有缓存）"])
        let src = source
        dsdTask = Task.detached(priority: .userInitiated) { [weak self] in
            let r = DsdDoP.shared.pack(src: src, info: info) { p in
                Task { @MainActor [weak self] in
                    guard let self, self.dsdToken == token else { return }
                    self.emit("dsdprogress", ["progress": p, "label": "DoP 打包中"])
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.dsdToken == token else { return }
                guard r.ok else {
                    fputs("[DOP] 打包失败：\(r.error ?? "-")，回落 PCM\n", stderr)
                    self.notifyDoPFallback("DoP 打包失败，已回落 PCM 软解：\(r.error ?? "未知错误")")
                    self.playDsd(source: src, startAt: startAt, allowDoP: false)
                    return
                }
                // 先置旁路，再起播：DoP 的标记位不能被任何 DSP 动
                self.dopPlaybackActive = true
                DspChain.shared.setDoPBypass(true)
                fputs("[DOP] 开始 DoP 播放 \(r.path) target=\(Int(target))Hz cache=\(r.fromCache)\n", stderr)
                self.playFileNow(path: r.path, startAt: startAt)
                self.emitDoPFormat(info: info, targetRate: target)
            }
        }
        return true
    }

    private func notifyDoPFallback(_ msg: String) {
        fputs("[DOP] \(msg)\n", stderr)
        dopFallbackReason = msg
        emit("notify", ["text": msg])
    }

    private func emitDoPFormat(info: DsdFileInfo, targetRate: Double) {
        let payload: [String: Any] = [
            "codec": info.formatName,
            "sampleRate": info.sampleRate,
            "requestedRate": info.sampleRate,
            "bitDepth": 1,
            "channels": 2,
            "dsd": true,
            "dop": true,
            "dopActive": true,
            "decodedRate": info.pcmRate,
            "outFormat": "\(AudioEngine.khzText(targetRate))/24bit DoP",
            "bitPerfect": true,
            "reason": "DoP 直通（DSP 已旁路）",
        ]
        lastFormatPayload = payload
        emit("format", payload)
    }
    #endif

    // MARK: - DSD 播放（原生解码 → PCM 临时文件 → AVPlayer）

    /// 播 DSD：先看缓存，未命中则后台解码（推 state=decoding + progress），完成再播 PCM。
    private func playDsd(source: String, startAt: Double = 0, allowDoP: Bool = true) {
        #if os(macOS)
        if allowDoP, DspChain.shared.dsdMode == "dop" {
            if startDoP(source: source, startAt: startAt) { return }
        }
        #endif
        dsdToken &+= 1
        let token = dsdToken
        dsdTask?.cancel()
        stop()
        currentPath = source
        dsdSourcePath = source
        dsdInfo = DsdDecoder.shared.probe(path: source)
        isPlaying = false
        duration = dsdInfo?.duration ?? 0
        emit("state", ["state": "decoding", "path": source,
                       "reason": "DSD 解码中（首次较慢，之后有缓存）"])
        if let info = dsdInfo {
            fputs("[DSD] 开始解码 \(source) \(info.formatName) \(String(format: "%.1f", info.duration))s\n", stderr)
        }

        // 缓存命中直接播
        if let info = dsdInfo {
            let cached = DsdDecoder.cachePath(for: URL(fileURLWithPath: source), info: info)
            if let sz = (try? FileManager.default.attributesOfItem(atPath: cached))?[.size] as? Int64,
               sz > 44 {
                fputs("[DSD] 命中缓存 \(cached)\n", stderr)
                playFileNow(path: cached, startAt: startAt)
                emitDsdFormat()
                return
            }
        }

        // 解码放后台线程，完成后回主线程接管播放（不持 self，避免跨 actor 访问）
        let srcPath = source
        dsdTask = Task.detached(priority: .userInitiated) {
            fputs("[DSD] 后台任务启动 token=\(token)\n", stderr)
            let result = DsdDecoder.shared.decodeToPCM(path: srcPath) { p in
                guard !Task.isCancelled else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.dsdToken == token else { return }
                    self.emit("dsdprogress", ["progress": p, "label": "DSD 解码中"])
                }
            }
            fputs("[DSD] 后台解码返回 ok=\(result.ok) err=\(result.error ?? "-")\n", stderr)
            await MainActor.run { [weak self] in
                guard let self, self.dsdToken == token else {
                    fputs("[DSD] 结果作废（已切歌）token=\(token) cur=\(self?.dsdToken ?? 0)\n", stderr)
                    return
                }
                if result.ok {
                    fputs("[DSD] 解码完成 → \(result.pcmPath)\n", stderr)
                    self.playFileNow(path: result.pcmPath, startAt: startAt)
                    self.emitDsdFormat()
                } else {
                    let msg = result.error ?? "未知错误"
                    fputs("[DSD] 解码失败: \(msg)\n", stderr)
                    self.isPlaying = false
                    self.emit("state", ["state": "error", "message": msg])
                }
            }
        }
    }

    /// 把 DSD 真实格式推给前端徽标（避免显示成解码后的 PCM/176.4k）
    private func emitDsdFormat() {
        guard let info = dsdInfo else { return }
        let payload: [String: Any] = [
            "codec": info.formatName,
            "sampleRate": info.sampleRate,
            "requestedRate": info.sampleRate,
            "bitDepth": 1,
            "channels": min(info.channels, 8),
            "dsd": true,
            "decodedRate": info.pcmRate,
        ]
        var p2 = withOutputInfo(payload)
        p2["bitPerfect"] = false
        p2["reason"] = "DSD 已解码转 PCM 播放"
        let devRate = (bpInfo["deviceRate"] as? Double) ?? 0
        p2["outFormat"] = "\(AudioEngine.khzText(devRate))/\((p2["bitDepth"] as? Int) ?? 16)bit"
        lastFormatPayload = p2
        emit("format", p2)
    }

    /// 真正的 AVPlayer 播放（普通格式 / DSD 解码后的 PCM 都走这里）
    /// 播放入口：先做「高质量重采样预转换 / 整轨预载」，再走真正的播放逻辑
    private func playFile(path: String, startAt: Double = 0, crossfadeSec: Double = 0) {
        #if os(macOS)
        // 1) 高质量重采样：hq=true 且确实需要 SRC 时，先把整轨转成设备采样率（有缓存）
        if let target = resampleTargetRate(for: path) {
            playViaResample(source: path, targetRate: target, startAt: startAt)
            return
        }
        // 2) 整轨预载：把文件顺序读进系统文件缓存（真实内存驻留，不占 App 堆）
        if DspChain.shared.preload, path.hasPrefix("/"),
           !DsdDecoder.isDsd(path: path),
           !AudioEngine.ffmpegOnlyExts.contains((path as NSString).pathExtension.lowercased()),
           !FilePreloader.shared.isWarm(path) {
            preloadToken &+= 1
            let token = preloadToken
            preloadTask?.cancel()
            playFailed = false
            emit("state", ["state": "decoding", "path": path,
                           "reason": "整轨预载中（读入文件缓存，避免播放时踩盘）"])
            preloadTask = Task.detached(priority: .userInitiated) { [weak self] in
                let ok = FilePreloader.shared.warm(path: path) { p in
                    Task { @MainActor [weak self] in
                        guard let self, self.preloadToken == token else { return }
                        self.emit("dsdprogress", ["progress": p, "label": "整轨预载中"])
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self, self.preloadToken == token else { return }
                    if !ok { fputs("[PRELOAD] 预载失败，直接流式播放 \(path)\n", stderr) }
                    self.playFileNow(path: path, startAt: startAt, crossfadeSec: crossfadeSec)
                }
            }
            return
        }
        #endif
        playFileNow(path: path, startAt: startAt, crossfadeSec: crossfadeSec)
    }

    /// 高质量重采样目标采样率（nil = 不需要/不适用）
    private func resampleTargetRate(for path: String) -> Double? {
        #if os(macOS)
        guard DspChain.shared.resampleHq else { return nil }
        let p = path.replacingOccurrences(of: "file://", with: "")
        guard p.hasPrefix("/") else { return nil }
        let ext = (p as NSString).pathExtension.lowercased()
        if DsdDecoder.isDsd(path: p) || AudioEngine.ffmpegOnlyExts.contains(ext) { return nil }
        // 已经是预转换缓存就不再套娃
        if p.contains("/AnnieMac/resample/") { return nil }
        guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: p)) else { return nil }
        let srcRate = f.processingFormat.sampleRate
        guard srcRate > 0 else { return nil }
        let dev = selectedDeviceID == 0 ? BitPerfectEngine.shared.defaultOutputID() : selectedDeviceID
        // 独占且设备支持源码率：设备会切到源码率，不需要重采样
        if exclusiveOutput, BitPerfectEngine.shared.supportsRate(dev, srcRate) { return nil }
        let target = BitPerfectEngine.shared.nominalRate(dev)
        guard target > 0, abs(target - srcRate) > 0.5 else { return nil }
        return target
        #else
        return nil
        #endif
    }

    /// 高质量重采样：后台预转（缓存）→ 播转换后的文件
    private func playViaResample(source: String, targetRate: Double, startAt: Double = 0) {
        #if os(macOS)
        resampleToken &+= 1
        let token = resampleToken
        resampleTask?.cancel()
        stop()
        currentPath = source
        playFailed = false
        emit("state", ["state": "decoding", "path": source,
                       "reason": "高质量重采样中（\(Int(targetRate))Hz，首次较慢，之后有缓存）"])
        let src = source
        resampleTask = Task.detached(priority: .userInitiated) { [weak self] in
            let r = ResampleCache.shared.convert(src: src, targetRate: targetRate, hq: true) { p in
                Task { @MainActor [weak self] in
                    guard let self, self.resampleToken == token else { return }
                    self.emit("dsdprogress", ["progress": p, "label": "高质量重采样中"])
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.resampleToken == token else { return }
                if r.ok {
                    fputs("[RESAMPLE] hq 预转换完成 → \(r.path) target=\(Int(targetRate))Hz cache=\(r.fromCache)\n", stderr)
                    self.playFileNow(path: r.path, startAt: startAt)
                } else {
                    fputs("[RESAMPLE] hq 失败，回退系统重采样：\(r.error ?? "-")\n", stderr)
                    self.emit("notify", ["text": "高质量重采样失败，已回退系统重采样：\(r.error ?? "未知错误")"])
                    self.playFileNow(path: src, startAt: startAt)
                }
            }
        }
        #endif
    }

    /// 真正的 AVPlayer / 独占引擎播放（普通格式 / DSD 解码后的 PCM 都走这里）
    private func playFileNow(path: String, startAt: Double = 0, crossfadeSec: Double = 0) {
        #if os(iOS)
        UIApplication.shared.beginReceivingRemoteControlEvents()
        // iOS 必须显式配置音频会话，否则会被静音开关 / 其他 App 打断；
        // .playback = 后台也能播（配合 Info.plist 的 UIBackgroundModes: audio）
        // .mixWithOthers = 不打断用户正在听的其他音频（按需）
        configureAudioSession()
        #endif
        let url: URL
        if path.hasPrefix("file://") {
            url = URL(string: path) ?? URL(fileURLWithPath: path)
        } else if path.hasPrefix("/") {
            url = URL(fileURLWithPath: path)
        } else if path.hasPrefix("http") {
            url = URL(string: path) ?? URL(fileURLWithPath: path)
        } else {
            return
        }

        // 交叉淡入：把正在播的旧曲从引擎的追踪里摘掉（但**不暂停**），让新曲和它重叠出声
        let fadingOld: AVPlayer? = crossfadeSec > 0.2 ? player : nil
        if let oldP = fadingOld, isPlaying {
            fadeTimer?.invalidate(); fadeTimer = nil
            fadeOutPlayer?.pause(); fadeOutPlayer?.replaceCurrentItem(with: nil)
            fadeOutPlayer = oldP
            if let o = timeObserver { oldP.removeTimeObserver(o) }
            timeObserver = nil
            itemStatusObs?.invalidate(); itemStatusObs = nil
            loadWatchdog?.cancel(); loadWatchdog = nil
            dsdTask?.cancel(); dsdTask = nil
            player = nil
            isPlaying = false
        } else {
            stop()
        }
        currentPath = path
        playFailed = false

        // ⚠️ 2026-11-12（用户反馈「隔空播放给电脑，电脑当视频播」）：
        //    远程音源是 http 直链，AVPlayer 靠响应头猜类型；猜不到/猜成 mp4 时，
        //    AirPlay 会按**视频**把流推给接收端（电脑弹视频窗口）。
        //    这里按扩展名显式声明音频 MIME，让播放链路从底层就是「音频」。
        // macOS 独占直通：本地文件走 BitPerfectEngine（CoreAudio HAL 直连、按源采样率输出）
        #if os(macOS)
        bpInfo = [:]
        if !path.lowercased().hasPrefix("http") {
            if startBitPerfect(path: path, startAt: startAt) { return }
        }
        #endif

        let mime = AudioEngine.mimeForAudio(url: url)
        let asset: AVURLAsset
        if let mime {
            asset = AVURLAsset(url: url, options: ["AVURLAssetOutOfBandMIMETypeKey": mime])
        } else {
            asset = AVURLAsset(url: url)
        }
        let item = AVPlayerItem(asset: asset)
        let p = AVPlayer(playerItem: item)
        // ⚠️ 2026-11-12 关键：AVPlayer 的 allowsExternalPlayback 是**视频外放**开关。
        //    开着的时候，选电脑会走「AirPlay 视频」通道 → macOS 弹 QuickTime 窗口播。
        //    纯音频 App 必须关掉它，AirPlay 音频交给 AVAudioSession 的路由处理，
        //    电脑那边就是 AirPlay 音频接收（不弹视频窗口）。
        p.allowsExternalPlayback = false
        p.volume = desiredVolume          // 新 player 继承当前音量（否则切歌会闪一下原音量）
        player = p
        #if os(macOS)
        // AVPlayer 路径（在线流 / 独占引擎回退）也接同一条 DSP 链：
        // MTAudioProcessingTap 在解码后实时处理，保留 AVPlayer 自己的 seek/缓冲/AirPlay。
        streamTapTask?.cancel(); streamTapTask = nil
        streamTap = nil; streamTapItem = nil; streamTapAttached = false; streamTapError = nil
        if DspChain.shared.kernelDspActive { ensureStreamTap() }
        #endif

        // ⚠️ 2026-10-23：启动真实 L/R 声道电平表（并行解码 PCM，不影响播放）
        LRMeter.shared.start(path: path, at: 0)

        // ⚠️ 关键（2026-10-21）：必须推送 position 和 state 事件给 UI，
        //    否则播放器页面没有进度条、没有时长、没有歌词滚动。
        //    ⚠️ 0.1 秒（不是 0.25）——推送太慢歌词滚动会一顿一顿的；
        //       他们的 UI 有 rAF 插值，但起点太稀也会显得不自然。
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = p.addPeriodicTimeObserver(forInterval: interval,
                                                 queue: .main) { [weak self] t in
            guard let self else { return }
            // 交叉淡入期间旧 player 的观察者还挂着：只认当前这个，别用旧曲的进度覆盖新曲
            guard self.player === p else { return }
            self.currentTime = t.seconds
            if let d = p.currentItem?.duration.seconds, d.isFinite, d > 0 {
                self.duration = d
            }
            // 每 5 秒刷新一次控制中心的进度（太频繁会浪费 CPU）
            self._npTick = (self._npTick ?? 0) + 1
            if self._npTick ?? 0 >= 50 {
                self._npTick = 0
                self.updateNowPlaying()
            }
            self.emit("position", [
                "seconds": self.currentTime,
                "duration": self.duration,
            ])
            // 真实左右声道电平（每 100ms 随位置事件一起推）
            let lr = LRMeter.shared.tick()
            self._lrTickCount = (self._lrTickCount ?? 0) + 1
            if self._lrTickCount ?? 0 % 20 == 1 {
                fputs("[LR] tick L=\(String(format: "%.3f", lr.l)) R=\(String(format: "%.3f", lr.r))\n", stderr)
            }
            self.emit("lrlevel", ["l": lr.l, "r": lr.r])
            self.pushProgress()
        }

        // 监听播放状态变化
        NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item, queue: .main) { [weak self] _ in
                guard let self else { return }
                guard self.player === p else { return }   // 交叉淡入里被换掉的旧曲不算「播完」
                // 播完不是「暂停」，isPlaying 必须落回 false，否则按钮一直显示暂停中
                self.isPlaying = false
                self.emit("state", ["state": "ended"])
                self.onTrackEnded?()
        }

        // ⚠️ 2026-11-13：格式不支持 / 文件损坏时 AVPlayer 不会报错，只会一直不出声。
        //   这里盯 item.status 和「起播后 4 秒还没动」两种信号，明确推 error 给 UI，
        //   杜绝「点了没反应」。
        itemStatusObs = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard let self else { return }
            if item.status == .failed {
                let reason = (item.error as NSError?)?.localizedDescription ?? "未知原因"
                fputs("[ENGINE] 播放失败: \(reason)\n", stderr)
                DispatchQueue.main.async {
                    self.isPlaying = false
                    // 本地文件且装了 ffmpeg：直接兜底转码重试（有些扩展名不在白名单里的容器也能救）
                    // iOS 没有 ffmpeg：跳过兜底，走下面的明确报错（不静默、不崩）。
                    #if os(macOS)
                    let isLocal = path.hasPrefix("/") || path.hasPrefix("file://")
                    if isLocal, FFmpegTool.shared.isAvailable,
                       !path.contains("ffmpeg-cache"),
                       (self.ffSourcePath.isEmpty || self.ffSourcePath != path) {
                        fputs("[ENGINE] 尝试 ffmpeg 兜底\n", stderr)
                        self.playViaFFmpeg(source: path.replacingOccurrences(of: "file://", with: ""), startAt: startAt)
                        return
                    }
                    #endif
                    self.playFailed = true
                    self.emit("state", ["state": "error",
                                        "message": AudioEngine.decodeErrorMessage(path: path, reason: reason)])
                }
            }
        }

        p.play()
        isPlaying = true
        startLoadWatchdog(path: path, item: item)
        if let oldP = fadingOld {
            let base = max(0.02, desiredVolume)
            p.volume = 0
            oldP.volume = base
            startCrossfade(old: oldP, new: p, base: base, seconds: crossfadeSec)
        }

        // ⚠️ 自动跳过 Apple HLS 的时间轴偏移（2026-10-21）：
        //    Apple 的 ALAC 文件整体时间轴从「首片 tfdt」开始（通常是 14.95 秒），
        //    音频内容本身从那之后才有声音，但 AVPlayer 会先把这 15 秒静音播出来，
        //    表现为「AM 的歌从第 15 秒开始」+ 歌词整体错位。
        //    修法：加载后检测起始时间（item 的 start/首个可播位置），自动 seek 过去。
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let item = self.player?.currentItem else { return }
            let d = item.duration.seconds
            let cur = item.currentTime().seconds
            // 从文件元数据读 startOffset（写入时记录在 XMP 里太复杂，
            // 这里用「时长和实际音频轨道时长对比」推断）
            var offset: Double = 0
            if let asset = item.asset as? AVURLAsset {
                // 读第一个音频轨的 timeRange
                do {
                    let tracks = try await asset.loadTracks(withMediaType: .audio)
                    if let t = tracks.first {
                        let range = try await t.load(.timeRange)
                        offset = range.start.seconds
                    }
                } catch {}
            }
            fputs("播放起点: duration=\(d) current=\(cur) trackStart=\(offset)\n", stderr)
            if offset > 1, cur < offset - 0.3 {
                await self.player?.seek(to: CMTime(seconds: offset, preferredTimescale: 600),
                                        toleranceBefore: .zero, toleranceAfter: .zero)
                fputs("已自动跳转到 \(offset) 秒（跳过时间轴偏移）\n", stderr)
            }
        }
        emit("state", ["state": "playing"])
        // ⚠️ 2026-10-23 修复「资料库显示 FLAC 但播放器显示 MP3」：
        //   原来这里硬编码 codec: "mp3" —— 播放 FLAC/ALAC 也显示 MP3。
        //   现在从文件真实格式读（AVAssetTrack.formatDescriptions），
        //   并补上 requestedRate（前端 refreshBadge 用它显示 kHz）。
        emitRealFormat(path: path)
        emit("backend", ["kind": "coreaudio", "name": "CoreAudio"])
        updateNowPlaying()
    }

    /// 起播看门狗：4 秒后若既没时长也没进度，判定「这个格式/文件放不出来」并明确报错
    private func startLoadWatchdog(path: String, item: AVPlayerItem) {
        loadWatchdog?.cancel()
        // 只对本地文件生效：网络流刚开始缓冲本来就可能是 0 时长 0 进度
        guard !path.lowercased().hasPrefix("http") else { return }
        loadWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self, !Task.isCancelled else { return }
            guard self.player?.currentItem === item else { return }
            guard !self.isPlaying || (self.currentTime < 0.05 && self.duration <= 0) else { return }
            if item.status == .failed { return }   // KVO 已经报过
            let ext = (path as NSString).pathExtension.lowercased()
            fputs("[ENGINE] 起播 4 秒无进度，判定不支持: ext=\(ext) status=\(item.status.rawValue)\n", stderr)
            self.isPlaying = false
            self.playFailed = true
            self.player?.pause()
            self.emit("state", ["state": "error",
                                "message": AudioEngine.unsupportedMessage(ext: ext)])
        }
    }

    /// 格式不支持时的用户可读提示
    static func unsupportedMessage(ext: String) -> String {
        let e = ext.isEmpty ? "该文件" : ".\(ext)"
        switch e {
        case ".ape": return "这台 Mac 的系统解码器不支持 APE（Monkey's Audio），当前版本没有内置 APE 解码"
        case ".wv":  return "这台 Mac 的系统解码器不支持 WavPack，当前版本没有内置 WavPack 解码"
        case ".tta": return "这台 Mac 的系统解码器不支持 TTA（True Audio），当前版本没有内置 TTA 解码"
        case ".tak": return "TAK 格式没有可用的系统解码器，当前版本不支持"
        case ".wma": return "这台 Mac 的系统解码器不支持 WMA，当前版本不支持"
        case ".iso": return "SACD ISO 分轨暂未实现，可用 CUE 分轨或先转成 DSF/DFF"
        default:     return "无法解码这个文件（\(e)）：系统解码器不支持或文件已损坏"
        }
    }

    /// 解码失败提示（AVPlayer 报错时补一句人话）
    static func decodeErrorMessage(path: String, reason: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        let known: Set<String> = ["ape", "wv", "tta", "tak", "wma", "iso"]
        if known.contains(ext) { return unsupportedMessage(ext: ext) }
        return "无法解码这个文件（\(reason)）"
    }

    func stop() {
        #if os(macOS)
        stopBitPerfect()
        #endif
        fadeTimer?.invalidate(); fadeTimer = nil
        fadeOutPlayer?.pause(); fadeOutPlayer?.replaceCurrentItem(with: nil)
        fadeOutPlayer = nil
        ffTask?.cancel()
        ffTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        resampleTask?.cancel()
        resampleTask = nil
        #if os(macOS)
        streamTapTask?.cancel()
        streamTapTask = nil
        streamTap = nil
        streamTapItem = nil
        streamTapAttached = false
        streamTapError = nil
        #endif
        itemStatusObs?.invalidate()
        itemStatusObs = nil
        loadWatchdog?.cancel()
        loadWatchdog = nil
        // 只取消在途解码任务；token 由 playDsd / 新一次播放推进，避免把刚起的任务作废
        dsdTask?.cancel()
        dsdTask = nil
        #if os(macOS)
        // DoP 播放中不清：playFileNow 内部会先 stop() 再起播，清了会把 DSP 打开、破坏 DoP
        if !dopPlaybackActive { DspChain.shared.setDoPBypass(false) }
        #endif
        #if os(iOS)
        deactivateSession()
        #endif
        LRMeter.shared.stop()
        if let o = timeObserver, let p = player {
            p.removeTimeObserver(o)
        }
        timeObserver = nil
        player?.pause()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
    }

    /// 从当前曲目**交叉淡入**到另一首（AM 传统 crossfade：两首重叠、旧降新升）。
    ///   - 只有 AVPlayer 路径（iOS / 非独占）才有意义；macOS 独占输出直接退化成普通切歌。
    ///   - 返回 false = 引擎当前不适合交叉淡入，调用方应按普通切歌处理。
    @discardableResult
    func playCrossfade(path: String, startAt: Double = 0, seconds: Double) -> Bool {
        guard seconds > 0.2, isPlaying, player != nil else {
            play(path: path, startAt: startAt)
            return false
        }
        #if os(macOS)
        if usingBitPerfect {
            play(path: path, startAt: startAt)
            return false
        }
        #endif
        let old = player
        playFileNow(path: path, startAt: startAt, crossfadeSec: seconds)
        // playFileNow 里如果没能进入交叉淡入（例如同一首/异常），旧曲就不会被挂到 fadeOut
        if fadeOutPlayer !== old {
            old?.pause()
        }
        return true
    }

    /// 30Hz 线性交叉：旧曲 base→0，新曲 0→base
    private func startCrossfade(old: AVPlayer, new: AVPlayer, base: Float, seconds: Double) {
        fadeTimer?.invalidate()
        let t0 = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let t = min(1, (CACurrentMediaTime() - t0) / seconds)
            // AutoMix：等功率交叉曲线（cos/sin），两首功率相加恒为 1，过渡中间不会塌音量
            let a = Float(cos(Double(t) * .pi / 2))
            let b = Float(sin(Double(t) * .pi / 2))
            old.volume = base * a
            new.volume = base * b
            // 每 0.5 秒打一行，便于核对曲线（真机上可看 Console）
            self.xfadeTicks += 1
            if self.xfadeTicks % 15 == 0 {
                NSLog("[XFADE] t=\(String(format: "%.2f", t)) oldVol=\(String(format: "%.2f", old.volume)) newVol=\(String(format: "%.2f", new.volume)) oldRate=\(old.rate) newTime=\(String(format: "%.2f", new.currentTime().seconds))")
            }
            if t >= 1 { self.finishCrossfade() }
        }
        fadeTimer = timer
        xfadeTicks = 0
        RunLoop.main.add(timer, forMode: .common)
        NSLog("[XFADE] start \(seconds)s base=\(base) oldRate=\(old.rate)")
    }

    /// 收尾：旧曲停掉、新曲音量归位
    private func finishCrossfade() {
        fadeTimer?.invalidate(); fadeTimer = nil
        if let old = fadeOutPlayer {
            old.pause()
            old.replaceCurrentItem(with: nil)
            fadeOutPlayer = nil
        }
        player?.volume = max(0.02, desiredVolume)
        NSLog("[XFADE] done vol=\(String(format: "%.2f", player?.volume ?? 0))")
    }

    func retry() {
        let p = dsdSourcePath.isEmpty ? currentPath : dsdSourcePath
        if !p.isEmpty { play(path: p) }
    }

    // MARK: - 状态推送

    var statusDict: [String: Any] {
        let nowPlayingOn = nowPlayingEnabled
        // 2026-11-16：`status` / `stats` / `engine.info` 三个命令统一返回这一份。
        // 以前 Mac 后端只回 {ok:true, playing, position, duration}，设置页「输出健康」、
        // 链路图、性能面板读到的全是 undefined —— 这里把真实状态补齐。
        var d: [String: Any] = [
            "ok": true,
            "playing": isPlaying,
            "position": currentTime,
            "duration": duration,
            "path": currentPath,
            "vstSlots": [Any](),
            "vstAvailable": false,
            "dopActive": false,
            "dsdNativeActive": false,
            "nowPlayingEnabled": nowPlayingOn,
        ]
        #if os(macOS)
        d["vstAvailable"] = VST3Chain.shared.available
        d["vstSlots"] = VST3Chain.shared.slotDicts()
        #endif
        #if os(macOS)
        d["ffmpegFound"] = FFmpegTool.shared.ffmpegPath() != nil
        d["ffprobeFound"] = FFmpegTool.shared.ffprobePath() != nil
        if !bpInfo.isEmpty { d["output"] = bpInfo }

        // 输出真实状态（设备/采样率/缓冲/独占/重采样/bit-perfect 结论）
        for (k, v) in BitPerfectEngine.shared.makeStats() { d[k] = v }
        // DSP 状态（eqActive/peqActive/channelMode/loudGain/... 以及 vstSlots 覆盖）
        for (k, v) in DspChain.shared.statusDict() { d[k] = v }

        // 兼容字段：位深/声道取最近一次真实 format
        let fmt = lastFormatPayload.isEmpty ? bpInfo : lastFormatPayload
        if let b = fmt["bitDepth"] as? Int, b > 0 { d["bitsPerSample"] = b }
        if let ch = fmt["channels"] as? Int, ch > 0 { d["channels"] = ch }
        if let r = fmt["requestedRate"] as? Double, r > 0, ((d["requestedRate"] as? Double) ?? 0) <= 0 {
            d["requestedRate"] = r
        }
        // 未播放时不要拿「上次的播放状态」冒充当前
        if !isPlaying && !usingBitPerfect {
            d["requestedRate"] = 0
            d["resampled"] = false
            d.removeValue(forKey: "bitPerfect")
            d.removeValue(forKey: "reason")
        }
        d["chain"] = chainDict()
        d["dsdMode"] = DspChain.shared.dsdMode
        // AVPlayer 路径（在线流 / 回退）的实时 DSP 状态
        d["streamDspAttached"] = streamTapAttached
        d["streamDspProcessing"] = StreamDspTap.shared.isProcessing
        d["streamDspFormat"] = StreamDspTap.shared.formatDesc
        d["streamDspFrames"] = StreamDspTap.shared.framesProcessed
        if let e = streamTapError { d["streamDspError"] = e }
        d["avPlayerActive"] = !usingBitPerfect && player != nil
        if let f = dopFallbackReason { d["dopFallback"] = f }
        d["dopBypass"] = DspChain.shared.dopBypass
        #else
        d["chain"] = [String: Any]()
        d["vstSlots"] = [Any]()
        d["vstAvailable"] = false
        #endif
        return d
    }

    /// 链路对象（source/vst/eq/peq/channel/loud/preamp/resample/output）
    /// 每段同时给 {on,label,detail} 和 {active,name,id} 两套键，前端任选。
    private func chainDict() -> [String: Any] {
        #if os(iOS)
        return [:]
        #else
        let st = BitPerfectEngine.shared.makeStats()
        let rate = (st["requestedRate"] as? Double) ?? 0
        let outRate = (st["outputRate"] as? Double) ?? 0
        let depth = (lastFormatPayload["bitDepth"] as? Int) ?? 0
        let resampled = (st["resampled"] as? Bool) ?? false
        let exclusive = (st["exclusive"] as? Bool) ?? false
        var out: [String: Any] = [:]
        for s in DspChain.shared.chainInfo(sourceRate: rate, outputRate: outRate,
                                           bitDepth: depth, resampled: resampled,
                                           exclusive: exclusive) {
            guard let id = s["id"] as? String else { continue }
            let on = (s["active"] as? Bool) ?? false
            let name = (s["name"] as? String) ?? id
            var detail = (s["detail"] as? String) ?? ""
            // 当前不是 CoreAudio 独占管线（在线流 / 回退 AVPlayer）时，DSP 并不在链上，
            // 必须说清楚，不能让链路图冒充「已生效」。
            if on && !usingBitPerfect && isPlaying {
                if id == "vst" {
                    detail += "（VST3 只在本地播放生效，在线流/AVPlayer 路径不处理）"
                } else {
                    detail += streamTapAttached ? "（在线流/AVPlayer tap 实时处理）"
                                                : "（当前输出未接入 DSP）"
                }
            }
            out[id] = [
                "on": on, "active": on,
                "label": name, "name": name,
                "detail": detail,
                "id": id,
            ]
        }
        return out
        #endif
    }

    /// 当前播放是否 bit-perfect（独占 + 无重采样 + DSD 未转 PCM + 无 DSP）
    private func bitPerfectState() -> (ok: Bool, reason: String?) {
        #if os(iOS)
        return (false, "iOS 音频会话输出")
        #else
        // DoP 直通：DSP 已旁路，只看独占 + 无重采样
        if DspChain.shared.dopBypass {
            let excl = (bpInfo["exclusive"] as? Bool) ?? false
            let resampled = (bpInfo["resampled"] as? Bool) ?? false
            if excl && !resampled { return (true, "DoP 直通（DSP 已旁路）") }
            return (false, "DoP：共享输出或已重采样")
        }
        let dspOn = DspChain.shared.anyDspActive
        if dspOn {
            return (false, "已启用 DSP（\(DspChain.shared.activeDSPNames)），数字处理非直通")
        }
        if !dsdSourcePath.isEmpty {
            return (false, "DSD 已解码转 PCM 播放")
        }
        if !ffSourcePath.isEmpty {
            return (false, "源格式需 ffmpeg 转码（APE/WV 等）")
        }
        guard let excl = bpInfo["exclusive"] as? Bool,
              let resampled = bpInfo["resampled"] as? Bool else {
            return (false, avPlayerReason())
        }
        if !excl { return (false, "共享输出（系统混音器重采样）") }
        if resampled { return (false, "设备不支持源码率，已重采样") }
        return (true, nil)
        #endif
    }

    /// 给当前 AVPlayerItem 挂实时 DSP tap（幂等）。失败会记录原因并推 notify。
    private func ensureStreamTap() {
        #if os(macOS)
        guard DspChain.shared.kernelDspActive else { return }
        guard let item = player?.currentItem, let asset = item.asset as? AVURLAsset else { return }
        if streamTapAttached && streamTapItem === item { return }
        guard let tap = StreamDspTap.shared.makeTap(params: DspChain.shared.params) else {
            streamTapError = StreamDspTap.shared.lastError ?? "无法创建音频处理 tap"
            emit("notify", ["text": "在线流实时 DSP 不可用：\(streamTapError ?? "")"])
            return
        }
        streamTap = tap
        streamTapItem = item
        streamTapError = nil
        let url = asset.url
        streamTapTask?.cancel()
        streamTapTask = Task { [weak self] in
            guard let self else { return }
            do {
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                guard let track = tracks.first else {
                    self.streamTapError = "这个流没有可处理的音频轨"
                    StreamDspTap.shared.setError(self.streamTapError!)
                    self.refreshDspState()
                    self.emit("notify", ["text": "在线流实时 DSP 不可用：没有音频轨"])
                    return
                }
                guard self.player?.currentItem === item else { return }   // 已经切歌
                let params = AVMutableAudioMixInputParameters(track: track)
                params.audioTapProcessor = tap
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                item.audioMix = mix
                self.streamTapAttached = true
                fputs("[TAP] DSP tap 已挂 \(url.lastPathComponent) track=\(track.trackID)\n", stderr)
                self.refreshDspState()
            } catch {
                self.streamTapError = "在线流实时 DSP 不可用：\(error.localizedDescription)"
                StreamDspTap.shared.setError(self.streamTapError!)
                fputs("[TAP] 挂载失败 \(error.localizedDescription)\n", stderr)
                self.refreshDspState()
                self.emit("notify", ["text": "在线流实时 DSP 不可用：\(error.localizedDescription)"])
            }
        }
        #endif
    }

    /// AVPlayer 路径的 bit-perfect 结论 / 原因（含 DSP 是否真的在 tap 里处理）
    private func avPlayerReason() -> String {
        #if os(iOS)
        return currentPath.lowercased().hasPrefix("http")
            ? "网络流播放（iOS 音频会话，未接入 DSP）"
            : "AVPlayer 播放（iOS 音频会话，未接入 DSP）"
        #else
        let isRemote = currentPath.lowercased().hasPrefix("http")
        if DspChain.shared.kernelDspActive {
            if streamTapAttached {
                return "已启用 DSP（\(DspChain.shared.kernelDSPNames)），\(isRemote ? "在线流" : "AVPlayer") 经 tap 实时处理"
            }
            if let e = streamTapError, !e.isEmpty { return "DSP 未接入：\(e)" }
            return "DSP 生效中（等待 tap 挂载）"
        }
        if DspChain.shared.anyDspActive {
            // 只有 VST 在链上：VST 只在本地 AVAudioEngine 管线里处理，AVPlayer 路径不生效
            return "仅 VST3 生效（仅本地播放；在线流/AVPlayer 不经过 VST3）"
        }
        return isRemote ? "网络流播放（AVPlayer，不经过独占管线）"
                        : "AVPlayer 播放（独占引擎未启用）"
        #endif
    }

    /// DSP 参数改动后重推 format：让 bit-perfect 圆点立刻变黄/变绿
    private func refreshDspState() {
        #if os(macOS)
        guard !suppressDspFormatEmit else { return }
        // 在线流 / AVPlayer 回退：DSP 打开时补挂 tap（播放中打开 EQ 也立即生效）
        if !usingBitPerfect && player != nil { ensureStreamTap() }
        guard !lastFormatPayload.isEmpty else { return }
        var p = lastFormatPayload
        let bp = bitPerfectState()
        p["bitPerfect"] = bp.ok
        if usingBitPerfect {
            if let why = bp.reason { p["reason"] = why } else { p.removeValue(forKey: "reason") }
        } else {
            p["bitPerfect"] = false
            p["reason"] = avPlayerReason()
        }
        lastFormatPayload = p
        if usingBitPerfect || player != nil { emit("format", p) }
        #endif
    }

    var progressDict: [String: Any] {
        ["position": currentTime, "duration": duration, "playing": isPlaying]
    }

    /// 推送引擎事件给 UI
    func emit(_ event: String, _ data: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: data),
              let s = String(data: d, encoding: .utf8) else { return }
        let js = "window.__engineEmit && window.__engineEmit(\"\(event)\", \(s));"
        Bridge.shared.webView?.evaluateJavaScript(js) { _, _ in }
    }

    /// 把进度推给 UI
    private func pushProgress() {
        let js = "window.__mineEmit && window.__mineEmit('playerProgress', " +
                 "\(jsonString(progressDict)));"
        Bridge.shared.webView?.evaluateJavaScript(js)
    }

    private func jsonString(_ d: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: d),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    // MARK: - 系统媒体控制

    var _npTick: Int?
    var _lrTickCount: Int?

    /// 读取文件真实音频格式并推给前端（编码/位深/采样率/声道/码率）
    private func emitRealFormat(path: String) {
        // 已经报错（格式不支持）时别再推 format，否则会把错误提示冲掉
        if playFailed { return }
        // ffmpeg 转出来的 FLAC：徽标要显示源文件真实格式（APE/WV/TTA…）
        if !ffSourcePath.isEmpty {
            return   // 由 emitFFmpegFormat 负责
        }
        // DSD 转 PCM 播放时，徽标要显示源 DSD 格式而不是临时 PCM
        if !dsdSourcePath.isEmpty, let info = dsdInfo {
            let payload: [String: Any] = [
                "codec": info.formatName,
                "sampleRate": info.sampleRate,
                "requestedRate": info.sampleRate,
                "bitDepth": 1,
                "channels": min(info.channels, 8),
                "dsd": true,
                "decodedRate": info.pcmRate,
            ]
            emit("format", payload)
            return
        }
        var payload: [String: Any] = [
            "codec": "unknown", "sampleRate": 44100, "requestedRate": 44100,
            "bitDepth": 16, "channels": 2,
            // AVPlayer 路径（在线流 / 独占引擎失败回退）不经过 CoreAudio 独占管线，
            // 物理上不可能 bit-perfect，如实标注，别让顶栏圆点撒谎。
            "bitPerfect": false,
            "reason": avPlayerReason(),
        ]
        // 快速路径：已知扩展名先给个兜底
        let ext = (path as NSString).pathExtension.lowercased()
        let extCodec: String? = ["flac": "FLAC", "m4a": "ALAC", "mp3": "MP3",
                                 "aac": "AAC", "wav": "PCM", "aiff": "PCM",
                                 "dsf": "DSD", "dff": "DSD"][ext]
        if let c = extCodec { payload["codec"] = c }
        // 精确读取（后台，避免阻塞播放）
        let p = path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let full = AudioMetaService.shared.metaFullBatch([p])
            var out = payload
            if let info = full[p] {
                if let c = info["codec"] as? String, !c.isEmpty {
                    out["codec"] = Self.friendlyCodec(c, fallbackExt: ext)
                }
                if let r = info["sampleRate"] as? Double, r > 0 {
                    out["sampleRate"] = r
                    out["requestedRate"] = r
                }
                if let b = info["bitDepth"] as? Int, b > 0 { out["bitDepth"] = b }
                if let ch = info["channels"] as? Int, ch > 0 { out["channels"] = ch }
                if let br = info["bitrate"] as? Double, br > 0 { out["bitrate"] = br }
            }
            DispatchQueue.main.async {
                // 后台读元数据期间可能已经判定格式不支持 → 不再推 format，避免冲掉错误提示
                if self.playFailed { return }
                var o2 = out
                let rate = (o2["requestedRate"] as? Double) ?? (o2["sampleRate"] as? Double) ?? 0
                o2["outFormat"] = "\(AudioEngine.khzText(rate))/\((o2["bitDepth"] as? Int) ?? 16)bit"
                o2["bitPerfect"] = false
                o2["reason"] = self.avPlayerReason()
                self.lastFormatPayload = o2
                self.emit("format", o2)
            }
        }
    }

    /// 采样率 → "44.1kHz" / "96kHz"
    static func khzText(_ rate: Double) -> String {
        guard rate > 0 else { return "—" }
        let k = rate / 1000
        if abs(k - k.rounded()) < 0.05 { return "\(Int(k.rounded()))kHz" }
        return String(format: "%.1fkHz", k)
    }

    /// AVFoundation 的 FourCC → 友好显示名
    private static func friendlyCodec(_ raw: String, fallbackExt: String) -> String {
        let c = raw.lowercased().trimmingCharacters(in: .whitespaces)
        switch c {
        case "alac": return "ALAC"
        case "flac", "flac": return "FLAC"
        case "mp3", ".mp3", "mp3 ": return "MP3"
        case "aac", "mp4a", "aac ": return "AAC"
        case "lpcm", "pcm": return "PCM"
        case "dsd", "dsf", "dff": return "DSD"
        case "opus": return "OPUS"
        case "vorbis", "ogg": return "VORBIS"
        default:
            // 兜底用扩展名推断
            let e = fallbackExt.lowercased()
            let m: [String: String] = ["flac": "FLAC", "m4a": "ALAC", "mp3": "MP3",
                                       "aac": "AAC", "wav": "PCM", "aiff": "PCM",
                                       "dsf": "DSD", "dff": "DSD"]
            return m[e] ?? raw.uppercased()
        }
    }

    #if os(iOS)
    /// iOS 音频会话：.playback 支持后台/锁屏播放，.mixWithOthers 不抢占其他 App 音频
    static let mixOthersKey = "v1.pref.mixothers"

    /// 设置里「后台播放」切换后重新应用音频会话
    func reapplyBackgroundMix() { configureAudioSession() }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        // iOS 规则：.mixWithOthers 的 App 不算「正在播放」→ 灵动岛/锁屏媒体卡片消失。
        // 为保证上岛，一律独占；旧版本存过 mixothers=true 的也清掉。
        if (UserDefaults.standard.object(forKey: Self.mixOthersKey) as? Bool) == true {
            UserDefaults.standard.set(false, forKey: Self.mixOthersKey)
        }
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            fputs("[AudioEngine] 音频会话配置失败: \(error.localizedDescription)\n", stderr)
        }
    }
    #endif

    /// 2026-11-12：不用的时候必须把音频会话交还系统，
    /// 否则别的播放器（Apple Music 等）会被我们压住没声音。
    func deactivateSession() {
        #if os(iOS)
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            fputs("[AUDIO] 已释放音频会话，别的 App 可以出声\n", stderr)
        } catch {
            fputs("[AUDIO] 释放会话失败: \(error.localizedDescription)\n", stderr)
        }
        #endif
    }

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            self?.player?.play()
            self?.isPlaying = true
            self?.updateNowPlaying()
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            self?.player?.pause()
            self?.isPlaying = false
            self?.updateNowPlaying()
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            if self.isPlaying { self.player?.pause(); self.isPlaying = false }
            else { self.player?.play(); self.isPlaying = true }
            self.updateNowPlaying()
            return .success
        }
        // ⚠️ 2026-10-23：切歌命令改为**转发事件给前端**执行（前端才有播放队列）
        c.nextTrackCommand.addTarget { [weak self] _ in
            self?.emit("native", ["action": "next"])
            return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            self?.emit("native", ["action": "prev"])
            return .success
        }
        // 跳转命令（控制中心拖进度条）
        c.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let e = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            self.player?.seek(to: CMTime(seconds: e.positionTime, preferredTimescale: 600))
            self.currentTime = e.positionTime
            self.updateNowPlaying()
            return .success
        }
    }

    /// 更新 macOS 控制中心 / 媒体键的「正在播放」信息
    ///
    /// ⚠️ 2026-10-23 修复「macOS 不把本 App 识别为播放器」：
    ///   · 必须设置 `MPNowPlayingInfoCenter.default().playbackState`（macOS 10.12.2+），
    ///     否则控制中心/媒体键不会把这个 App 当成「正在播放的媒体」。
    ///   · 元数据要完整：标题/艺人/专辑/封面/时长/进度。
    ///   · 每次播放/暂停/切歌/进度变化都要刷新。
    private func updateNowPlaying() {
        // 设置页关掉「正在播放」后就不再碰系统媒体中心（播放/AirPlay 不受影响）
        guard nowPlayingEnabled else { return }
        // ⚠️ 2026-11-11：在线播放时引擎拿不到文件标签，标题/歌手是网页推过来的，
        //    原来这里每次都新建空字典会把它们冲掉 → 锁屏卡片变空。
        //    现在在已有信息上合并，只在本地文件时覆盖元数据。
        var info: [String: Any] = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        let isRemote = currentPath.hasPrefix("http")
        if let p = player {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
            info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
            _ = p
        }
        // 元数据：从文件标签读（AudioMetaService 有缓存，很快）
        let path = currentPath
        if !path.isEmpty && !isRemote {
            let m = AudioMetaService.shared.meta(path: path)
            var title = (m["title"] as? String) ?? ""
            if title.isEmpty {
                title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            }
            if !title.isEmpty { info[MPMediaItemPropertyTitle] = title }
            if let v = m["artist"] as? String, !v.isEmpty { info[MPMediaItemPropertyArtist] = v }
            if let v = m["album"] as? String, !v.isEmpty { info[MPMediaItemPropertyAlbumTitle] = v }
            if let d = m["duration"] as? Double, d > 0 { info[MPMediaItemPropertyPlaybackDuration] = d }
            // 封面：data URI → NSImage(macOS) / UIImage(iOS) → MPMediaItemArtwork
            if let uri = m["cover"] as? String, uri.hasPrefix("data:image"),
               let comma = uri.firstIndex(of: ",") {
                let b64 = String(uri[uri.index(after: comma)...])
                #if os(macOS)
                if let data = Data(base64Encoded: b64), let img = NSImage(data: data) {
                    info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                }
                #else
                if let data = Data(base64Encoded: b64), let img = UIImage(data: data) {
                    info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                }
                #endif
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        // ⚠️ 关键：macOS 必须显式声明播放状态，控制中心才会显示本 App
        if #available(macOS 10.12.2, *) {
            MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        }
    }
}
