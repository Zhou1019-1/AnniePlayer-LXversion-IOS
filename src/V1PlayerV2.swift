import UIKit
import MediaPlayer
import Combine

/// AM-DOWN-91D 临时诊断：把迷你条按钮的调用链同时写到控制台和 Documents/barlog.txt
func barLog(_ m: String) {
    NSLog("[BAR] " + m)
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let url = dir.appendingPathComponent("barlog.txt")
    let line = m + "\n"
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// 播放页（新实现）：V1PlayerPage 负责布局，这里只负责播放逻辑与数据。
final class V1PlayerController: UIViewController, UIGestureRecognizerDelegate {

    let page = V1PlayerPage()
    var onPlaybackChanged: (() -> Void)?
    /// 切歌背景跟随：新封面到手时把图交出去，由容器同步写背景。
    ///   （此前背景只在打开播放页那一刻写一次，切歌后一直停在上一首 ⇒ SEARCH-04 切歌背景不更新）
    var onArtworkChanged: ((UIImage?) -> Void)?

    private var songs: [[String: Any]] = []
    private var index = 0
    /// 进队列时的原始顺序（关随机时按它还原）
    private var baseSongs: [[String: Any]] = []
    /// 0 列表循环 / 1 单曲循环 / 2 单次列表
    private var repeatMode = 0
    private var shuffleOn = false
    private var autoplayOn = false
    private var crossfadeOn = false
    /// 一首歌的「播完」只处理一次（引擎回调 + 定时器兜底可能各来一次）
    private var endHandled = false
    // MARK: 交叉淡入（AM 传统 crossfade）
    /// 交叉淡入时长（秒）。AM 设置里是 1–12，默认 6（XF_SEC 只给调试用）
    private var crossfadeSeconds: Double {
        Double(ProcessInfo.processInfo.environment["XF_SEC"] ?? "") ?? 6
    }
    /// 预取的下一首（index / 直链 / 取到的时刻）
    private var xfNext: (index: Int, url: String, at: CFTimeInterval)?
    private var xfPrefetch: Task<Void, Never>?
    private var crossfading = false
    // MARK: 喜好推荐（∞）
    private var recAppending = false
    private var recLastAppendAt: CFTimeInterval = 0
    private var recBatchId = ""
    /// 当前这首是不是推荐塞进来的（用来记跳过/播放）
    private var currentIsRecommend = false
    private var currentSong: [String: Any] = [:]
    private var didStart = false
    /// AM-DOWN-83：页面上已经有一首「上次的歌」，但引擎还没真正装载它。
    ///   用于「重启 App 后打开播放页 = 只恢复展示，不自动播放」；用户按播放键时才 load + play。
    private var needsLoad = false
    private var cancellables = Set<AnyCancellable>()
    private var quality = "320k"
    private var lastPlayingState: Bool?
    private var lyricLines: [V1LyricLine] = []
    private var currentLyricIndex = -1
    /// 转场期间锁竖屏
    var lockOrientation = false

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        lockOrientation ? .portrait : .all
    }
    override var shouldAutorotate: Bool { !lockOrientation }

    // MARK: - 生命周期
    override func viewDidLoad() {
        super.viewDidLoad()
        // R1：右滑收起播放页（播放页没有「返回」，收起就是返回）
        V1Nav.installEdgeBack(on: self) { [weak self] in
            guard let self else { return }
            V1Nav.rootTab(from: self)?.closePlayer()
        }
        view.backgroundColor = .clear    // 形变时这层若是不透明白底/黑底，就会把玻璃挡成一块板子
        page.frame = view.bounds
        page.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(page)
        wirePage()
        bindEngine()
        // 下拉收起（跟手拖拽，过 80% 松手才退出）
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)
        Task { await start() }
        debugOpenPagesIfNeeded()
    }

    /// 调试：-v1-openalbumdemo / -v1-openartistdemo 直接走「前往专辑 / 前往艺人」同一条路径
    private func debugOpenPagesIfNeeded() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-v1-openalbumdemo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    let rows = await KugouService.shared.searchAlbums(keyword: "叶惠美", page: 1, limit: 3)
                    if let id = rows.first?["id"] as? String, !id.isEmpty {
                        self.openAlbumPage(id: id, name: "叶惠美", artist: "周杰伦")
                    } else {
                        V1Toast.show("演示：没搜到专辑")
                    }
                }
            }
        }
        if args.contains("-v1-openartistdemo") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    let rows = await KugouService.shared.searchArtists(keyword: "周杰伦")
                    if let a = rows.first, let id = a["id"] as? String, !id.isEmpty {
                        self.openArtistPage(id: id, name: (a["name"] as? String) ?? "周杰伦",
                                            pic: (a["pic"] as? String) ?? "")
                    } else {
                        V1Toast.show("演示：没搜到歌手")
                    }
                }
            }
        }
    }

    // MARK: - 回调接线
    private func wirePage() {
        page.onPrev = { [weak self] in self?.goPrev() }
        page.onNext = { [weak self] in self?.goNext() }
        page.onPlayPause = { [weak self] in self?.togglePlayback() }
        page.onStar = { [weak self] in self?.toggleStar() }
        page.onMore = { [weak self] anchor in self?.showMoreMenu(anchor) }
        page.onLyricsTap = { [weak self] in self?.cycleLyricsPane() }
        page.onQueue = { [weak self] in self?.toggleListPane() }
        page.onPickQueueIndex = { [weak self] i in self?.playQueueIndex(i) }
        page.onReorderQueue = { [weak self] from, to in self?.moveQueueSong(from: from, to: to) }
        page.onArtistTap = { [weak self] in self?.showArtistTapMenu() }
        page.onArtistMenu = { [weak self] in self?.buildArtistMenu() }
        page.refreshArtistMenu()
        page.onCoverTap = { [weak self] in
            guard let self else { return }
            if self.page.pane == .cover { self.page.pane = .lyrics } else { self.page.pane = .cover }
            self.view.setNeedsLayout()
        }
        page.onSeek = { [weak self] ratio in self?.seek(ratio) }
        // 音量条：此前页面里只有一根「画出来的」条，没有任何手势，也没有出口 —— 这是它点不动的根因
        page.onVolume = { gain in
            Task { _ = await AudioEngine.shared.handle(args: ["volume.set", ["gain": gain]]) }
        }
        page.onAirPlay = { }
        page.onShuffleTap = { [weak self] in self?.toggleShuffle() }
        page.onRepeatTap = { [weak self] in self?.cycleRepeat() }
        page.onAutoplayTap = { [weak self] in self?.toggleAutoplay() }
        page.onCrossfadeTap = { [weak self] in self?.toggleCrossfade() }
        loadPillState()
        syncPills()
    }

    // MARK: - 四个模式按钮
    private func loadPillState() {
        let d = UserDefaults.standard
        shuffleOn = d.bool(forKey: "v1.pill.shuffle")
        repeatMode = d.integer(forKey: "v1.pill.repeat")
        autoplayOn = d.bool(forKey: "v1.pill.autoplay")
        crossfadeOn = d.bool(forKey: "v1.pill.crossfade")
        if !(0...2).contains(repeatMode) { repeatMode = 0 }
    }

    private func syncPills() {
        page.isShuffleOn = shuffleOn
        page.repeatMode = repeatMode
        page.isAutoplayOn = autoplayOn
        page.isCrossfadeOn = crossfadeOn
    }

    private func toggleShuffle() {
        shuffleOn.toggle()
        UserDefaults.standard.set(shuffleOn, forKey: "v1.pill.shuffle")
        guard !songs.isEmpty else { syncPills(); return }
        let cur = (index >= 0 && index < songs.count) ? songs[index] : nil
        if shuffleOn {
            baseSongs = songs
            var rest = songs
            if let cur, let at = rest.firstIndex(where: { Bridge.songIdentity($0) == Bridge.songIdentity(cur) }) {
                rest.remove(at: at)
            }
            songs = (cur.map { [$0] } ?? []) + rest.shuffled()
            index = 0
        } else if !baseSongs.isEmpty {
            songs = baseSongs
            if let cur, let at = songs.firstIndex(where: { Bridge.songIdentity($0) == Bridge.songIdentity(cur) }) {
                index = at
            } else {
                index = min(index, max(0, songs.count - 1))
            }
        }
        page.queue = songs
        page.currentQueueIndex = index
        syncPills()
        V1Toast.show(shuffleOn ? "随机播放：开" : "随机播放：关")
    }

    private func cycleRepeat() {
        repeatMode = (repeatMode + 1) % 3
        UserDefaults.standard.set(repeatMode, forKey: "v1.pill.repeat")
        syncPills()
        V1Toast.show(["列表循环", "单曲循环", "单次列表"][repeatMode])
    }


    private func bindEngine() {
        let engine = AudioEngine.shared
        engine.$isPlaying.receive(on: RunLoop.main).sink { [weak self] playing in
            guard let self else { return }
            self.page.isPlaying = playing
            if self.lastPlayingState != playing {
                self.lastPlayingState = playing
                self.publish()
                // AM-DOWN-83：暂停/播放状态变化时把进度落盘，重启才能接着上次的位置。
                //   只在引擎确实装载过内容时写，否则启动瞬间的空状态会把进度清成 0。
                if AudioEngine.shared.duration > 0 {
                    self.publishProgress()
                    V1NowPlaying.shared.persistState()
                }
            }
        }.store(in: &cancellables)
        engine.$currentTime.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.paintProgress()
        }.store(in: &cancellables)
        engine.$duration.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.paintProgress()
        }.store(in: &cancellables)
        // 一首自然播完：按循环档决定重播 / 下一首 / 停
        engine.onTrackEnded = { [weak self] in self?.handleTrackEnded() }
    }

    /// 播完（不是用户按暂停）
    private func handleTrackEnded() {
        guard !endHandled, didStart, !songs.isEmpty else { return }
        endHandled = true
        barLog("track ended: index=\(index)/\(songs.count) repeat=\(repeatMode)")
        if repeatMode == 1 {
            // 单曲循环：原地从头再来，不重新取流
            Task {
                _ = await AudioEngine.shared.handle(args: ["seek", ["seconds": 0.0]])
                _ = await AudioEngine.shared.handle(args: ["resume", [String: Any]()])
                await MainActor.run { self.endHandled = false }
            }
            return
        }
        let last = (index >= songs.count - 1)
        if last && repeatMode == 2 {
            // 单次列表：到底就停
            V1Toast.show("队列播放结束")
            endHandled = false
            return
        }
        Task { await load(index: last ? 0 : index + 1) }
    }

    // MARK: - 数据 → 页面
    /// 上一次采样到的播放位置（用于算增量，逐帧累计歌单听歌时长）
    private var lastSampledTime: Double = 0

    private func paintProgress() {
        if needsLoad { return }   // AM-DOWN-83：恢复展示阶段，引擎还没装载，别用空值覆盖已恢复的进度
        let engine = AudioEngine.shared
        // 歌单听歌时长：只有「正在播」且位置是正常前进时才累计（seek/跳曲的跳变会被 tick 过滤掉）
        if engine.isPlaying {
            let delta = engine.currentTime - lastSampledTime
            if delta > 0, delta < 5 { LibraryStore.shared.tickPlaylistListening(delta) }
        }
        lastSampledTime = engine.currentTime
        page.position = engine.currentTime
        page.duration = engine.duration
        updateLyricHighlight(time: engine.currentTime)
        publishProgress()
        maybeStartCrossfade()
        maybeAppendRecommendations()
    }

    private func updateLyricHighlight(time: Double) {
        // 换句滚动/KTV/模糊都在 V1LyricsView 内部做，这里只把时间喂进去
        page.updateLyrics(time: time)
    }

    private func publish() {
        let np = V1NowPlaying.shared
        np.title = page.songTitle
        np.artist = page.songArtist
        np.cover = page.artwork
        np.isPlaying = AudioEngine.shared.isPlaying
        updateNowPlayingInfo()
        np.notePlayed(song: currentSong, title: np.title, artist: np.artist)
        np.song = currentSong
        np.queue = songs
        np.queueIndex = index
        np.primeCover()          // 切歌即备缩略图：播放页封面从第一帧就该在
        // AM-DOWN-83：引擎里没装载任何东西时（刚启动 / 恢复展示态），不要用 0 覆盖已保存的进度
        if AudioEngine.shared.duration > 0 {
            np.position = AudioEngine.shared.currentTime
            np.duration = AudioEngine.shared.duration
        }
        np.persistState()
        onPlaybackChanged?()
    }

    private func publishProgress() {
        let np = V1NowPlaying.shared
        np.position = AudioEngine.shared.currentTime
        np.duration = AudioEngine.shared.duration
    }

    // MARK: - 打开播放页时接管
    func prepareForOpen() {
        // 每次打开都从封面态开始：否则上次停在歌词/列表，再次展开就会出现
        // 「页面按紧凑顶栏排、飞行封面却按大封面落」的错位（表现为一个巨大封面 + 小封面并存）
        if page.pane != .cover { page.pane = .cover }

        if let pending = V1PendingSong.shared.song {
            V1PendingSong.shared.song = nil
            let queued = V1PendingSong.shared.queue ?? []
            V1PendingSong.shared.queue = nil
            var d = pending
            if d["provider"] == nil { d["provider"] = "kg" }
            if queued.count > 1 {
                // 2026-12-01：Qobuz 专辑/歌单连播 —— 队列由来源页给，定位到点的那首
                songs = queued
                baseSongs = queued
                let idx = queued.firstIndex { x in
                    let a = (x["trackId"] as? String) ?? ""
                    let b = (d["trackId"] as? String) ?? ""
                    if !a.isEmpty && a == b { return true }
                    return (x["title"] as? String) == (d["title"] as? String)
                } ?? 0
                didStart = true
                Task { await load(index: idx) }
            } else {
                songs = [d]
                baseSongs = [d]
                didStart = true
                Task { await load(index: 0) }
            }
            return
        }
        if didStart { capturePlaybackState(); return }
        let np = V1NowPlaying.shared
        let saved = np.song
        guard !saved.isEmpty else { barLog("prepareForOpen: saved empty -> abort"); return }
        barLog("prepareForOpen: restore display title=\(saved["title"] as? String ?? "-") pos=\(np.position)")
        // AM-DOWN-83：重启后第一次打开播放页，只恢复「播放态」的**显示**（歌名/歌手/封面/进度），
        //   不自动播放、不去取播放地址。用户按播放键时才真正 load + play。
        //   （旧行为：这里直接 load → AudioEngine.play，等于一打开就从头放歌，且丢掉上次进度。）
        if np.queue.count > 1, np.queueIndex >= 0, np.queueIndex < np.queue.count {
            songs = np.queue
            baseSongs = np.queue
            index = np.queueIndex
        } else {
            songs = [saved]
            baseSongs = [saved]
            index = 0
        }
        currentSong = saved
        page.songTitle = (saved["title"] as? String) ?? (saved["name"] as? String) ?? "未知曲目"
        page.songArtist = (saved["artist"] as? String) ?? (saved["singer"] as? String) ?? "未知歌手"
        page.queue = songs
        page.artwork = np.cover
        page.lyricLines = []
        currentLyricIndex = -1
        page.isPlaying = false
        page.duration = np.duration
        page.position = min(max(0, np.position), max(0, np.duration))
        didStart = true          // 防止 start() 再用占位文案覆盖
        needsLoad = true         // 引擎还没装载：进度/歌词先不要被引擎的空值覆盖
    }

    /// 电台后台扩广：把更多歌追加进当前播放队列（去重）
    func appendQueueSongs(_ more: [[String: Any]]) {
        guard !more.isEmpty else { return }
        var seen = Set(songs.map { V1RecNorm.key($0) })
        for s in more {
            let k = V1RecNorm.key(s)
            if seen.contains(k) { continue }
            seen.insert(k)
            songs.append(s)
        }
        page.queue = songs
    }

    func capturePlaybackState() {
        guard isViewLoaded else { return }
        let engine = AudioEngine.shared
        lastPlayingState = engine.isPlaying
        page.isPlaying = engine.isPlaying
        paintProgress()
        publish()
    }

    // MARK: - 下拉收起（跟手）
    private var pullDriver: V1ZoomTransition? { transitioningDelegate as? V1ZoomTransition }
    private var pullThreshold: CGFloat { max(1, view.bounds.height) }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer else { return true }
        let v = pan.velocity(in: view)
        guard v.y > 0, abs(v.y) > abs(v.x) else { return false }
        if page.isPaneScrollable { return false }  // 歌词/列表态不抢滚动（歌词里下拉=退出沉浸，不是收起播放页）
        return true
    }

    @objc private func handleDismissPan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            lockOrientation = true
            pullDriver?.isInteractive = true
            dismiss(animated: true)
        case .changed:
            let ty = max(0, g.translation(in: view).y)
            pullDriver?.updateInteractiveTransition(min(1, ty / pullThreshold))
        case .ended, .cancelled:
            let ty = max(0, g.translation(in: view).y)
            let vy = g.velocity(in: view).y
            if min(1, ty / pullThreshold) > 0.8 || vy > 1200 {
                pullDriver?.finishInteractiveTransition()
            } else {
                pullDriver?.cancelInteractiveTransition()
            }
            lockOrientation = false
        default:
            break
        }
    }

    // MARK: - 迷你条 / 胶囊上的按钮（AM-DOWN-91）
    /// 条上的播放键：先确保有内容可放（首次会走「恢复展示 + needsLoad」），再真正播放/暂停。
    func toggleFromBar() {
        barLog("toggleFromBar didStart=\(didStart) songs=\(songs.count) saved=\(V1NowPlaying.shared.song.isEmpty ? 0 : 1)")
        prepareForOpen()          // 幂等：已 started 时只同步一次播放态
        barLog("after prepareForOpen didStart=\(didStart) needsLoad=\(needsLoad) songs=\(songs.count) engineDur=\(AudioEngine.shared.duration)")
        togglePlayback()          // needsLoad 时会 load 并从上次进度开始播
    }
    /// 条上的下一首：队列只有一首时用「最近播放」兜底，保证按钮有反应。
    func nextFromBar() {
        barLog("nextFromBar songs=\(songs.count) recent=\(V1NowPlaying.shared.recentSongs.count)")
        prepareForOpen()
        let recent = V1NowPlaying.shared.recentSongs
        if songs.count <= 1, recent.count > 1 {
            songs = Array(recent.prefix(20))
            index = 0
        }
        goNext()
    }

    // MARK: - 播放控制
    func togglePlayback() {
        // AM-DOWN-83：恢复展示态下按播放 = 先装载再播（从上次进度接着放）
        if needsLoad {
            needsLoad = false
            let resumeAt = max(0, V1NowPlaying.shared.position)
            Task { await load(index: index, startAt: resumeAt) }
            return
        }
        let engine = AudioEngine.shared
        let cmd = engine.isPlaying ? "pause" : "resume"
        Task {
            _ = await engine.handle(args: [cmd, [String: Any]()])
            try? await Task.sleep(nanoseconds: 80_000_000)
            await MainActor.run {
                // 2026-12-01：暂停/继续后必须 publish 一次 —— 否则迷你条的图标不会从 ▶ 变 ❚❚
                self.page.isPlaying = AudioEngine.shared.isPlaying
                self.publish()
            }
        }
    }

    func playNextTrack() { goNext() }

    /// 2026-12-01：插播 —— 插到当前播放的下一首
    func insertNextSong(_ song: [String: Any]) {
        guard !songs.isEmpty else {
            songs = [song]
            index = 0
            didStart = true
            Task { await load(index: 0) }
            return
        }
        let at = min(songs.count, max(0, index + 1))
        songs.insert(song, at: at)
        let baseAt = min(baseSongs.count, max(0, at))
        baseSongs.insert(song, at: baseAt)
        if didStart { page.queue = songs }
    }
    private func goPrev() { Task { await load(index: index - 1) } }
    private func goNext() { Task { await load(index: index + 1) } }
    func remotePrevTrack() { goPrev() }

    private func seek(_ ratio: Double) {
        let engine = AudioEngine.shared
        guard engine.duration > 0 else { return }
        let t = max(0, min(1, ratio)) * engine.duration
        // 参数名必须是 seconds：引擎读的是 seconds/position/pos，
        //   传 "time" 会全部取到 nil → seek 到 0 → 表现为「拖进度条从头开始播」。
        Task { _ = await engine.handle(args: ["seek", ["seconds": t]]) }
    }

    func setPane(_ pane: V1PlayerPage.Pane) {
        page.pane = pane
        view.setNeedsLayout()
    }

    /// 歌词：封面 ↔ 歌词 两态来回（不再循环到第三个「纯歌词」态 —— 那个态会把所有按钮藏起来，进得去出不来）
    private func cycleLyricsPane() {
        page.pane = (page.pane == .lyrics) ? .cover : .lyrics
        view.setNeedsLayout()
    }

    private func toggleListPane() {
        page.pane = (page.pane == .list) ? .cover : .list
        view.setNeedsLayout()
    }

    /// 长按拖拽排序：把 songs[from] 挪到 songs[to]
    private func moveQueueSong(from: Int, to: Int) {
        guard from != to, songs.indices.contains(from), songs.indices.contains(to) else { return }
        let moved = songs.remove(at: from)
        songs.insert(moved, at: to)
        // 原始顺序那份同步（关随机时才会用到；找不到就按位置插）
        if let bi = baseSongs.firstIndex(where: { Bridge.songIdentity($0) == Bridge.songIdentity(moved) }) {
            baseSongs.remove(at: bi)
            baseSongs.insert(moved, at: min(to, baseSongs.count))
        }
        // 当前播放下标跟着走
        if from == index { index = to }
        else if from < index && to >= index { index -= 1 }
        else if from > index && to <= index { index += 1 }
        page.queue = songs
        page.currentQueueIndex = index
        xfNext = nil
        prefetchNextForCrossfade()
        barLog("reorder \(from) -> \(to) index=\(index)")
    }

    /// 点队列某一行：直接播那一首（索引 = rebuildList 里的顺序 = songs 顺序）
    private func playQueueIndex(_ i: Int) {
        guard i >= 0, i < songs.count else { return }
        Task { await load(index: i) }
    }

    /// 切歌后按资料库状态刷新星标（否则星标会停在上首歌）
    private func syncStarWithLibrary() {
        guard !currentSong.isEmpty else { return }
        let sid = Bridge.songIdentity(V1SongNorm.norm(currentSong))
        page.isStarred = LibraryStore.shared.favoriteSongs().contains { Bridge.songIdentity($0) == sid }
    }

    private func toggleStar() {
        guard !currentSong.isEmpty else { return }
        _ = LibraryStore.shared.toggleFavorite(["song": currentSong])
        page.isStarred.toggle()
    }

    var titleForDebug: String { page.songTitle }
    func demoToggleShuffleForTest() { toggleShuffle() }
    /// 调试：强制随机开关的初始值（不打乱队列），便于测往返
    func demoResetShuffleForTest(_ on: Bool) {
        shuffleOn = on
        UserDefaults.standard.set(on, forKey: "v1.pill.shuffle")
        if !on { songs = baseSongs.isEmpty ? songs : baseSongs }
        syncPills()
    }
    var shuffleFlagForDebug: Bool { shuffleOn }
    var queueTitlesForDebug: [String] {
        songs.map { ($0["title"] as? String) ?? ($0["name"] as? String) ?? "?" }
    }

    // MARK: - 调试：列表模式截图核对（-v1-demolist）
    /// 不联网、不播歌，只把一份假队列塞进列表态，用来量 AM 那套尺寸/间距。
    func demoSeedList() {
        let rows: [(String, String)] = [
            ("Sacred Play Secret Place", "matryoshka"),
            ("Mr. Curiosity", "Jason Mraz"),
            ("Every Moment Of My Life", "Sarah Connor"),
            ("Home Is In Your Eyes", "Greyson Chance"),
            ("Long Distance (\"无期\" English Version)", "AGA"),
            ("Falling (feat. Alex G)", "Fiamma"),
            ("Hate Me Less", "Donato"),
            ("Ordinary", "Alex Warren"),
            ("Die With A Smile", "Lady Gaga & Bruno Mars"),
            ("Golden Hour", "JVKE"),
            ("Pink Skies", "Zach Bryan"),
            ("Vampire", "Olivia Rodrigo"),
            ("Espresso", "Sabrina Carpenter"),
        ]
        var arr: [[String: Any]] = []
        for (t, a) in rows { arr.append(["title": t, "artist": a]) }
        songs = arr
        baseSongs = arr
        currentSong = arr[0]
        didStart = true
        needsLoad = false
        index = 0
        // 造一份画像：把前几首当成刚听过（真机上由播放历史自然累积）
        for s in arr.prefix(4) {
            V1NowPlaying.shared.notePlayed(song: s,
                                           title: (s["title"] as? String) ?? "",
                                           artist: (s["artist"] as? String) ?? "")
        }
        page.queue = arr
        page.currentQueueIndex = 0
        page.songTitle = rows[0].0
        page.songArtist = rows[0].1
        page.artwork = V1LabController.makeArt()
        page.isPlaying = true
        page.duration = 340
        page.position = 0
        page.repeatMode = 0
        page.isShuffleOn = true
        page.isAutoplayOn = true
        page.isCrossfadeOn = true
        page.pane = .list
        page.setNeedsLayout()
        view.setNeedsLayout()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.page.layoutIfNeeded()
            self?.page.demoDumpFrames()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            self?.page.layoutIfNeeded()
            self?.page.demoDumpFrames()
        }
        // 调试：转横屏（验证横屏队列布局）
        if #available(iOS 16.0, *), ProcessInfo.processInfo.arguments.contains("-v1-demoland"),
           let scene = view.window?.windowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { err in
                barLog("demoland geometry error: \(err)")
            }
        }
        // 调试：模拟点三个按钮，验证回调 → 控制器状态的整条链
        if ProcessInfo.processInfo.arguments.contains("-v1-demotaps") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                self.page.onRepeatTap?()
                self.page.onRepeatTap?()
                self.page.onShuffleTap?()
                barLog("demotaps repeat=\(self.repeatMode) shuffle=\(self.shuffleOn) rows=\(self.songs.count) first=\(self.songs.first?["title"] as? String ?? "-")")
                NSLog("[LM] demotaps repeat=\(self.repeatMode) shuffle=\(self.shuffleOn) pageRepeat=\(self.page.repeatMode) pageShuffle=\(self.page.isShuffleOn) rows=\(self.songs.count)")
            }
        }
    }

    /// 调试：把列表面板滚到指定偏移（验证折叠 / 吸顶两段式）
    func demoScrollList(to y: CGFloat) {
        guard let sv = page.listScrollForDemo else { return }
        sv.setContentOffset(CGPoint(x: 0, y: y), animated: false)
    }

    // MARK: - 加载
    private func start() async {
        guard !didStart else { return }
        didStart = true
        page.pane = .cover
        page.songTitle = "还没有播放内容"
        page.songArtist = "从搜索或「最近播放」里选一首"
    }

    private static func qualityChain(_ q: String) -> [String] {
        switch q {
        case "hires": return ["hires", "flac", "320k", "128k"]
        case "flac": return ["flac", "320k", "128k"]
        case "320k": return ["320k", "128k"]
        default: return ["128k"]
        }
    }

    private func load(index i: Int, startAt: Double = 0) async {
        guard !songs.isEmpty else { return }
        let n = ((i % songs.count) + songs.count) % songs.count
        barLog("load(index=\(i)) -> \(n)/\(songs.count) startAt=\(startAt)")
        settleCurrentRecommend()
        index = n
        endHandled = false
        // 切歌：先暂停当前歌、进度归零、迷你条切到暂停态，再加载新歌
        _ = await AudioEngine.shared.handle(args: ["pause", [String: Any]()])
        page.isPlaying = false
        V1NowPlaying.shared.isPlaying = false
        V1NowPlaying.shared.position = 0
        publish()
        let song = songs[n]
        currentSong = song
        syncStarWithLibrary()
        currentIsRecommend = (song["fromRecommend"] as? Bool) ?? false
        let t = (song["title"] as? String) ?? (song["name"] as? String) ?? "未知曲目"
        // 酷狗来源的字段是 singer/albumName：不回退就会显示「未知歌手 / 未知专辑」
        let a = (song["artist"] as? String) ?? (song["singer"] as? String) ?? "未知歌手"
        page.songTitle = t
        page.songArtist = a

        // 2026-12-01：切歌立刻同步迷你条（不等取流/播放完成，否则新歌名要过一会儿才出现）
        let npNow = V1NowPlaying.shared
        npNow.title = t
        npNow.artist = a
        npNow.song = song
        npNow.isPlaying = true
        npNow.primeCover()
        onPlaybackChanged?()
        page.queue = songs
        page.currentQueueIndex = n        // 列表面板高亮当前这首歌
        page.applyCustomBackdropIfNeeded()
        page.lyricLines = []
        currentLyricIndex = -1
        page.setMoreMenu(buildMoreMenu())

        if let lp = LibraryStore.shared.downloadedCoverPath(for: song), let img = UIImage(contentsOfFile: lp) {
            page.artwork = img
            onArtworkChanged?(img)
        } else if let coverString = (song["cover"] as? String) ?? (song["img"] as? String),
           let url = URL(string: coverString) {
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                guard let data, let image = UIImage(data: data) else { return }
                DispatchQueue.main.async {
                    self?.page.artwork = image
                    self?.onArtworkChanged?(image)      // 背景与封面同一帧切换
                }
            }.resume()
        }

        var info = song
        info["source"] = song["provider"] ?? "kg"
        info["quality"] = quality
        let urlString = await resolveURL(song: song)
        guard !urlString.isEmpty else {
            barLog("load: urlString EMPTY -> bail")
            let tt = (song["title"] as? String) ?? (song["name"] as? String) ?? "这首歌"
            let pp = (song["provider"] as? String) ?? "kg"
            page.songArtist = "取不到播放地址（\(pp)）"
            V1Toast.show("取不到播放地址：\(tt)（原源和换源都没返回直链）")
            return
        }
        barLog("load resolved url ok, calling play startAt=\(startAt)")
        crossfading = false
        xfNext = nil
        AudioEngine.shared.play(path: urlString, startAt: max(0, startAt))
        needsLoad = false
        if currentIsRecommend {
            V1RecStore.shared.record(.play, song: song,
                                     strategy: (song["recStrategy"] as? String) ?? "", batch: recBatchId)
        }
        publish()
        await fetchLyrics(info: info)
        prefetchNextForCrossfade()
    }

    /// 取某一首的播放直链（load 与「交叉淡入预取」共用同一套回退链）
    private func resolveURL(song: [String: Any]) async -> String {
        var info = song
        info["source"] = song["provider"] ?? "kg"
        info["quality"] = quality
        var urlString = ""
        let provider = (song["provider"] as? String) ?? "kg"
        // 本地文件条目（调试/压测用，也让「队列里混本地文件」这条路成立）
        if provider == "file", let p = song["path"] as? String, !p.isEmpty {
            return p
        }
        // 已下载的歌曲：任何列表（歌单/搜索/资料库）点播放都优先用本地文件（离线可播，不重新取流）
        if let localPath = song["path"] as? String, !localPath.isEmpty,
           FileManager.default.fileExists(atPath: localPath) {
            return localPath
        }
        if let localPath = LibraryStore.shared.downloadedPath(for: song), !localPath.isEmpty {
            return localPath
        }

        // 2026-12-01：Qobuz 条目 —— 现签直链（format 24/192 默认取 4 档，失败时播放页会提示）
        if provider == "qobuz" {
            let tid = (song["trackId"] as? String) ?? (song["id"] as? String) ?? ""
            if !tid.isEmpty,
               let r = await QobuzService.shared.fileUrl(["trackId": tid, "quality": 4]) as? [String: Any],
               let u = r["url"] as? String, !u.isEmpty {
                urlString = u
            }
        }
        // 网易云条目：直接问网易云要直链（无需 lx 源）
        if urlString.isEmpty, provider == "wy" {
            let sid = (song["songmid"] as? String) ?? (song["hash"] as? String) ?? (song["id"] as? String) ?? ""
            if !sid.isEmpty {
                let br = (quality.contains("flac") || quality.contains("无损")) ? 999000 : 320000
                let u = await V1NetEaseService.shared.songURL(id: sid, br: br)
                if !u.isEmpty { urlString = u; barLog("neURL \(sid) hit") }
            }
        }
        if urlString.isEmpty {
            for q in Self.qualityChain(quality) {
                info["quality"] = q
                let songmid = (song["songmid"] as? String) ?? (song["rid"] as? String) ?? (song["hash"] as? String) ?? ""
                let albumId = (song["albumId"] as? String) ?? (song["album_id"] as? String) ?? ""
                if !songmid.isEmpty,
                   let r = await SourceBackend.shared.songURL(provider: provider, quality: q, songmid: songmid,
                                                              hash: (song["hash"] as? String) ?? "",
                                                              albumId: albumId, typesHash: ""),
                   let u = r["url"] as? String, !u.isEmpty { urlString = u; break }
                if provider == "kw", let rid = (song["rid"] as? String) ?? (song["songmid"] as? String), !rid.isEmpty {
                    let r = await KuwoService.shared.songURL(rid: rid, quality: q)
                    if let u = r["url"] as? String, !u.isEmpty { urlString = u; break }
                }
                if provider == "kg", let hash = song["hash"] as? String, !hash.isEmpty {
                    let r = await KugouService.shared.songURL(hash: hash, quality: q)
                    if let u = r["url"] as? String, !u.isEmpty { urlString = u; break }
                }
                /* 2026-12-04：洛雪音源脚本放最后兜底。
                 *   原生 SDK 快且已验收；网页音源（内置星海 + 用户在设置里导入的脚本）
                 *   作为「原生拿不到就直接没歌」的补充。之前在循环最前面，会把每次解析
                 *   都拖进 WKWebView 往返，且要等页面就绪。 */
                if let result = await SourceAPI.shared.songURL(args: [info]) as? [String: Any],
                   let u = result["url"] as? String, !u.isEmpty { urlString = u; break }
            }
        }
        // 兜底换源：当前源拿不到直链时，按「歌名+歌手」到其它平台搜同名同艺人再取链
        if urlString.isEmpty {
            let t = (song["title"] as? String) ?? (song["name"] as? String) ?? ""
            let a = (song["artist"] as? String) ?? (song["singer"] as? String) ?? ""
            let kw = (t + " " + a).trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, !kw.isEmpty {
                func normTitle(_ x: String) -> String {
                    var y = x.lowercased()
                    y = y.replacingOccurrences(of: #"\([^)]*\)|（[^）]*）|\[[^\]]*\]"#, with: "", options: .regularExpression)
                    y = y.replacingOccurrences(of: #"[^\p{L}\p{N}]"#, with: "", options: .regularExpression)
                    return y.trimmingCharacters(in: .whitespaces)
                }
                func tryResolve(_ p: String, _ s0: [String: Any]) async -> String {
                    var info2 = V1SongNorm.norm(s0)
                    info2["provider"] = p
                    info2["source"] = p
                    let cand = info2
                    for q in Self.qualityChain(quality) {
                        info2["quality"] = q
                        let lxRes = await SourceAPI.shared.songURL(args: [info2]) as? [String: Any]
                        if let u = lxRes?["url"] as? String, !u.isEmpty { return u }
                        if let lxRes, q == Self.qualityChain(quality).first {
                            barLog("fallback \(p) q=\(q) result=\(lxRes["error"] ?? lxRes["message"] ?? "-")")
                        }
                        if p == "kg", let h = cand["hash"] as? String, !h.isEmpty {
                            let r = await KugouService.shared.songURL(hash: h, quality: q)
                            if let u = r["url"] as? String, !u.isEmpty { return u }
                        }
                    }
                    return ""
                }
                // 优先不走会员的非酷狗源（酷我/网易云/QQ/咪咕），酷狗放最后
                let providers = ["kw", "wy", "tx", "mg", "kg"].filter { $0 != provider }
                let target = normTitle(t)
                outer: for p in providers {
                    let raw = await SourceAPI.shared.search(args: [["provider": p, "keywords": kw, "page": 1, "limit": 10]])
                    guard let dict = raw as? [String: Any],
                          let rows = dict["songs"] as? [[String: Any]],
                          !rows.isEmpty else {
                        barLog("fallback search \(p) empty for \(kw)")
                        continue
                    }
                    barLog("fallback search \(p) got \(rows.count) for \(kw)")
                    // 排序：标题归一后相等 → 相等/包含 → 其余 → 第一条兜底（让能放的第一时间能放）
                    var exacts: [[String: Any]] = []
                    var loose: [[String: Any]] = []
                    for s1 in rows {
                        let tt = normTitle((s1["title"] as? String) ?? (s1["name"] as? String) ?? "")
                        if tt.isEmpty { continue }
                        if tt == target { exacts.append(s1) }
                        else if tt.contains(target) || target.contains(tt) { loose.append(s1) }
                    }
                    if let first = rows.first { loose.append(first) }
                    for s1 in exacts + loose {
                        let u = await tryResolve(p, s1)
                        if !u.isEmpty {
                            urlString = u
                            barLog("fallback source \(p) hit: \((s1["title"] as? String) ?? (s1["name"] as? String) ?? "")")
                            break outer
                        }
                    }
                    barLog("fallback source \(p) no url")
                }
            }
        }
        return urlString
    }

    /// 调试：用两个本地文件跑整条「队列 + 交叉淡入」链路（-v1-demoxfadequeue）
    func demoCrossfadeQueue(_ a: String, _ b: String) {
        let arr: [[String: Any]] = [
            ["provider": "file", "path": a, "title": "XF 第一首", "artist": "测试"],
            ["provider": "file", "path": b, "title": "XF 第二首", "artist": "测试"],
        ]
        songs = arr
        baseSongs = arr
        didStart = true
        crossfadeOn = true
        page.isCrossfadeOn = true
        page.queue = arr
        page.currentQueueIndex = 0
        page.pane = .list
        Task { await load(index: 0) }
        NSLog("[LM] xfadequeue start")
    }

    // MARK: - 喜好推荐（∞）
    private func toggleAutoplay() {
        autoplayOn.toggle()
        UserDefaults.standard.set(autoplayOn, forKey: "v1.pill.autoplay")
        syncPills()
        V1Toast.show(autoplayOn ? "喜好推荐：开（播完自动续 10 首）" : "喜好推荐：关")
        if autoplayOn {
            recLastAppendAt = 0
            maybeAppendRecommendations()
        }
    }

    /// 切歌前结算：推荐来的歌，播不到 20 秒算跳过
    private func settleCurrentRecommend() {
        guard currentIsRecommend, !currentSong.isEmpty else { return }
        let played = AudioEngine.shared.currentTime
        if played > 0.3 && played < 20 {
            V1RecStore.shared.record(.skip, song: currentSong,
                                     strategy: (currentSong["recStrategy"] as? String) ?? "",
                                     batch: recBatchId)
            barLog("rec skip \(V1RecNorm.title(of: currentSong)) played=\(String(format: "%.1f", played))")
        }
    }

    /// 队列剩 ≤2 首时续推一批；凑不够 3 首就不推（宁可没有，不要错）
    private func maybeAppendRecommendations() {
        guard autoplayOn, !needsLoad, !recAppending, songs.count > 0 else { return }
        let remaining = songs.count - index - 1
        guard remaining <= 2 else { return }
        if repeatMode == 1 { return }                       // 单曲循环不换歌，不推
        if repeatMode == 2 && remaining <= 0 { return }     // 单次列表到底就停
        let now = CACurrentMediaTime()
        guard now - recLastAppendAt > 20 else { return }    // 冷却
        recAppending = true
        recLastAppendAt = now
        let exclude = Set(songs.map { V1RecNorm.key($0) })
        let seed = currentSong
        let batchId = String(Int(Date().timeIntervalSince1970))
        recBatchId = batchId
        Task { [weak self] in
            var batch = await V1RecommendService.shared.makeBatch(seedSong: seed,
                                                                  excludeKeys: exclude,
                                                                  limit: 10, relaxed: true)
            if batch.count < 3 {
                // ∞ 电台兜底：makeBatch 推不出来时，按当前歌手/歌名搜一批补上
                let artist = V1RecNorm.artist(of: seed)
                let kw = artist.isEmpty ? V1RecNorm.title(of: seed) : artist
                if !kw.isEmpty {
                    let rows = await KugouService.shared.search(keyword: kw, page: 1, limit: 30)
                    let want = V1RecNorm.text(artist)
                    for row in rows {
                        var s = V1SongNorm.norm(row)
                        let k = V1RecNorm.key(s)
                        if exclude.contains(k) { continue }
                        if batch.contains(where: { V1RecNorm.key($0.song) == k }) { continue }
                        if !want.isEmpty {
                            let a = V1RecNorm.text(V1RecNorm.artist(V1RecNorm.artist(of: s)))
                            if !a.contains(want) { continue }
                        }
                        s["fromRecommend"] = true
                        s["recStrategy"] = "radio"
                        s["recReason"] = "电台 · 相似"
                        batch.append(V1RecItem(song: s, reason: "电台 · 相似", strategy: "radio", score: 0.1))
                        if batch.count >= 10 { break }
                    }
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.recAppending = false
                guard self.autoplayOn else { return }
                if batch.count >= 3 {
                    for it in batch {
                        V1RecStore.shared.record(.exposure, song: it.song,
                                                 strategy: it.strategy, batch: batchId)
                        self.songs.append(it.song)
                    }
                    self.page.queue = self.songs
                    self.prefetchNextForCrossfade()
                    barLog("rec appended \(batch.count) strategies=\(batch.map { $0.strategy }.joined(separator: ","))")
                } else {
                    self.recLastAppendAt = CACurrentMediaTime() - 10   // 失败别立刻重试
                    V1Toast.show("没找到相近的歌（\(batch.count) 首）")
                    barLog("rec empty \(batch.count)")
                }
            }
        }
    }

    /// 调试：把队列缩到 2 首，直接走「续推」链路（-v1-demorecappend）
    func demoAppendTest() {
        guard songs.count > 2 else { NSLog("[REC] append test: queue too short \(songs.count)"); return }
        songs = Array(songs.prefix(2))
        baseSongs = Array(baseSongs.prefix(2))
        index = 0
        autoplayOn = true
        page.isAutoplayOn = true
        page.queue = songs
        page.currentQueueIndex = 0
        recLastAppendAt = 0
        NSLog("[REC] append test start songs=\(songs.count)")
        maybeAppendRecommendations()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self else { return }
            NSLog("[REC] append test done songs=\(self.songs.count) last3=\(self.songs.suffix(3).map { (($0["title"] as? String) ?? "?") }.joined(separator: " | "))")
        }
    }

    /// 调试：直接跑一批推荐并把结果打出来（-v1-demorec）
    func demoRecommendations() {
        NSLog("[REC] demo start songs=\(songs.count) seed=\(V1RecNorm.title(of: currentSong))")
        let exclude = Set(songs.map { V1RecNorm.key($0) })
        Task { [weak self] in
            let t0 = CACurrentMediaTime()
            NSLog("[REC] makeBatch begin")
            let batch = await V1RecommendService.shared.makeBatch(seedSong: self?.currentSong,
                                                                  excludeKeys: exclude, limit: 10)
            let cost = CACurrentMediaTime() - t0
            NSLog("[REC] batch=\(batch.count) cost=\(String(format: "%.1f", cost))s")
            for (i, it) in batch.enumerated() {
                NSLog("[REC] \(i) \(V1RecNorm.title(of: it.song)) - \(V1RecNorm.artist(of: it.song)) | \(it.strategy) | \(String(format: "%.3f", it.score))")
            }
        }
    }

    // MARK: - 交叉淡入
    private func toggleCrossfade() {
        crossfadeOn.toggle()
        UserDefaults.standard.set(crossfadeOn, forKey: "v1.pill.crossfade")
        syncPills()
        V1Toast.show(crossfadeOn ? "交叉淡入：开（\(Int(crossfadeSeconds)) 秒）" : "交叉淡入：关")
        if crossfadeOn { prefetchNextForCrossfade() } else { xfNext = nil; xfPrefetch?.cancel() }
    }

    /// 预取下一首直链：交叉淡入要在当前这首还没放完时就开始播下一首
    private func prefetchNextForCrossfade() {
        guard crossfadeOn, songs.count > 1, !needsLoad else { xfNext = nil; return }
        let cur = index
        let next = (cur + 1) % songs.count
        guard next != cur else { return }
        let song = songs[next]
        xfPrefetch?.cancel()
        xfPrefetch = Task { [weak self] in
            guard let self else { return }
            let u = await self.resolveURL(song: song)
            guard !Task.isCancelled, !u.isEmpty else { return }
            guard self.index == cur else { return }     // 期间切歌了，这份预取作废
            self.xfNext = (next, u, CACurrentMediaTime())
            barLog("xfade prefetch ok next=\(next)")
        }
    }

    /// 有本地 BPM 特征就按 8 拍算淡入时长（3–12 秒），没有就用默认 6 秒
    private func autoMixFadeSeconds(for nextSong: [String: Any]) -> Double {
        var bpm = V1AudioFeatureStore.shared.feature(for: nextSong)?.bpm ?? 0
        if bpm <= 0 { bpm = V1AudioFeatureStore.shared.feature(for: currentSong)?.bpm ?? 0 }
        guard bpm > 0 else { return crossfadeSeconds }
        return min(12, max(3, 8 * 60.0 / bpm))
    }

    /// 快到结尾时把下一首淡进来
    private func maybeStartCrossfade() {
        guard crossfadeOn, !crossfading, !needsLoad, songs.count > 1 else { return }
        let e = AudioEngine.shared
        guard e.isPlaying else { return }
        if repeatMode == 1 { return }                               // 单曲循环不换歌
        let cur = index
        let next = (cur + 1) % songs.count
        if next == 0 && repeatMode == 2 { return }                  // 单次列表放完就停
        let fadeSec = autoMixFadeSeconds(for: songs[next])
        guard e.duration > fadeSec + 1 else { return }
        guard e.currentTime >= e.duration - fadeSec, e.currentTime < e.duration - 0.15 else { return }
        guard let xf = xfNext, xf.index == next else { return }
        // 现签直链会过期：超过 4 分钟就别用，退回普通切歌
        guard CACurrentMediaTime() - xf.at < 240 else { xfNext = nil; return }
        crossfading = true
        let ok = AudioEngine.shared.playCrossfade(path: xf.url, startAt: 0, seconds: fadeSec)
        xfNext = nil
        barLog("xfade start next=\(next) ok=\(ok)")
        if ok { adoptCrossfadedTrack(next) }
        crossfading = false
    }

    /// 交叉淡入开始后，把 UI/队列状态推进到下一首（不再走 load，避免把旧曲停掉）
    private func adoptCrossfadedTrack(_ n: Int) {
        index = n
        endHandled = false
        let song = songs[n]
        currentSong = song
        currentIsRecommend = (song["fromRecommend"] as? Bool) ?? false
        let t = (song["title"] as? String) ?? (song["name"] as? String) ?? "未知曲目"
        let a = (song["artist"] as? String) ?? (song["singer"] as? String) ?? "未知歌手"
        page.songTitle = t
        page.songArtist = a
        let npNow = V1NowPlaying.shared
        npNow.title = t
        npNow.artist = a
        npNow.song = song
        npNow.isPlaying = true
        npNow.position = 0
        npNow.primeCover()
        page.queue = songs
        page.currentQueueIndex = n
        page.lyricLines = []
        currentLyricIndex = -1
        page.setMoreMenu(buildMoreMenu())
        if let s = (song["cover"] as? String) ?? (song["img"] as? String), let u = URL(string: s) {
            URLSession.shared.dataTask(with: u) { [weak self] d, _, _ in
                guard let d, let img = UIImage(data: d) else { return }
                DispatchQueue.main.async {
                    self?.page.artwork = img
                    self?.onArtworkChanged?(img)
                }
            }.resume()
        }
        publish()
        var info = song
        info["source"] = song["provider"] ?? "kg"
        info["quality"] = quality
        Task { await fetchLyrics(info: info) }
        prefetchNextForCrossfade()
    }

    private func fetchLyrics(info: [String: Any]) async {
        var lrc = ""
        // 已下载歌曲：优先用同目录旁挂的 .lrc（离线/不再请求歌词接口）
        if let localLrc = LibraryStore.shared.downloadedLyrics(for: info), !localLrc.isEmpty {
            lrc = localLrc
        }
        if lrc.isEmpty, let r = await SourceAPI.shared.lyric(args: [info]) as? [String: Any],
           let s = r["lrc"] as? String, !s.isEmpty { lrc = s }
        if lrc.isEmpty {
            // 兜底：洛雪音源脚本歌词（tx/wy/mg 等原生 lyricDispatch 不支持的走这里）
            let p = (info["provider"] as? String) ?? (info["source"] as? String) ?? ""
            if !p.isEmpty, JSONSerialization.isValidJSONObject(info),
               let d = try? JSONSerialization.data(withJSONObject: info),
               let js = String(data: d, encoding: .utf8) {
                func lit(_ s: String) -> String {
                    if let dd = try? JSONSerialization.data(withJSONObject: [s]),
                       let t = String(data: dd, encoding: .utf8) { return String(t.dropFirst().dropLast()) }
                    return "\"\""
                }
                let expr = "window.__lxLyric(\(lit(p)), JSON.parse(\(lit(js))))"
                if let raw = try? await Bridge.shared.callJS(expr) {
                    if let ss = raw as? String { lrc = ss }
                    else if let dd = raw as? [String: Any] {
                        lrc = (dd["lyric"] as? String) ?? (dd["lrc"] as? String) ?? ""
                    }
                    barLog("lxLyric \(p) got=\(lrc.count)")
                }
            }
        }
        if lrc.isEmpty {
            let songDur = (currentSong["duration"] as? Double) ?? 0
            let engineDur = AudioEngine.shared.duration
            let dur = songDur > 1 ? songDur : (engineDur > 1 ? engineDur : 0)
            // 时长校验：lrclib 会返回 duration，差太多说明是别的版本（Live/Remix/翻唱），宁可不给
            let r1 = await Self.fetchLrcLib(title: page.songTitle, artist: page.songArtist, duration: dur)
            if !r1.lrc.isEmpty, dur <= 0 || r1.dur <= 0 || abs(r1.dur - dur) <= 4 {
                lrc = r1.lrc
            } else if r1.lrc.isEmpty {
                let r2 = await Self.fetchLrcLib(title: page.songTitle, artist: page.songArtist, duration: 0)
                if !r2.lrc.isEmpty, dur <= 0 || r2.dur <= 0 || abs(r2.dur - dur) <= 4 {
                    lrc = r2.lrc
                }
            }
        }
        let lines = V1Lyric.parse(lrc)
        barLog("fetchLyrics \(page.songTitle) lrc=\(lrc.count) lines=\(lines.count)")
        lyricLines = lines
        page.lyricLines = lines.map { ($0.time, $0.text) }
        currentLyricIndex = -1
    }

    private static func fetchLrcLib(title: String, artist: String, duration: Double) async -> (lrc: String, dur: Double) {
        guard !title.isEmpty else { return ("", 0) }
        var comp = URLComponents(string: "https://lrclib.net/api/get")
        var items = [URLQueryItem(name: "track_name", value: title),
                     URLQueryItem(name: "artist_name", value: artist)]
        if duration > 1 { items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
        comp?.queryItems = items
        guard let url = comp?.url else { return ("", 0) }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("AnniePlayerV1/1.0", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ("", 0) }
        let d = (obj["duration"] as? Double) ?? 0
        if let synced = obj["syncedLyrics"] as? String, !synced.isEmpty { return (synced, d) }
        return ("", 0)
    }

    // MARK: - 系统媒体卡片
    private var remoteReady = false

    func updateNowPlayingInfo() {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = page.songTitle
        info[MPMediaItemPropertyArtist] = page.songArtist
        let album = (currentSong["album"] as? String) ?? ""
        if !album.isEmpty { info[MPMediaItemPropertyAlbumTitle] = album }
        let dur = AudioEngine.shared.duration
        if dur > 0 { info[MPMediaItemPropertyPlaybackDuration] = dur }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = AudioEngine.shared.currentTime
        info[MPNowPlayingInfoPropertyPlaybackRate] = AudioEngine.shared.isPlaying ? 1.0 : 0.0
        if let art = page.artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: art.size) { _ in art }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        setupRemoteCommands()
    }

    private func setupRemoteCommands() {
        guard !remoteReady else { return }
        remoteReady = true
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            if !AudioEngine.shared.isPlaying { self.togglePlayback() }
            return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            if AudioEngine.shared.isPlaying { self.togglePlayback() }
            return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayback(); return .success
        }
        c.nextTrackCommand.addTarget { [weak self] _ in
            self?.playNextTrack(); return .success
        }
        c.previousTrackCommand.addTarget { [weak self] _ in
            self?.goPrevRemote(); return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let self, let ev = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { _ = await AudioEngine.shared.handle(args: ["seek", ["seconds": ev.positionTime]]) }
            return .success
        }
    }

    private func goPrevRemote() { goPrev() }

    // MARK: - 菜单
    private func showMoreMenu(_ anchor: UIView) {
        page.setMoreMenu(buildMoreMenu())
    }

    private var moreMenuBuilding = false


    // MARK: - 从播放页打开专辑 / 歌手（不依赖 tab 的导航栈）

    private func openAlbumPage(id: String, name: String, artist: String) {
        // 走新版专辑详情页（和发现/分类/搜索里的专辑同一套 V1PlaylistDetailController）
        var aid = id
        let provider = (currentSong["provider"] as? String) ?? ""
        if provider == "wy", !aid.hasPrefix("wy:") { aid = "wy:" + aid }   // 网易云歌曲里的 albumId 是纯数字
        let cover = (currentSong["cover"] as? String) ?? (currentSong["img"] as? String) ?? ""
        var it = ShelfItem(kind: .album, id: aid, title: name, subtitle: artist, artwork: cover)
        it.raw = currentSong
        let vc = V1PlaylistDetailController(item: it)
        presentPage(vc)
    }

    private func openArtistPage(id: String, name: String, pic: String) {
        let vc = V1ArtistController(artistId: id, name: name, pic: pic)
        presentPage(vc)
    }

    private func presentPage(_ vc: UIViewController) {
        // 硬规则：打开任何页面前先收起播放页；玻璃压在最上层。
        // 有导航栈就 push（歌手页/专辑页才能在底栏和迷你条下面，返回键也是系统那套，
        // 不会盖住底栏/迷你条，也不会自绘返回键错位）。
        (tabBarController as? V1RootController)?.ensurePlayerCollapsedForNavigation()
        // 播放页是 root 的子控制器，自己 navigationController == nil —— 必须用 root 当前 tab 的导航栈 push
        // （不然会掉进全屏 modal 分支：老样式的歌手页/专辑页，盖住底栏和迷你条）
        if let root = tabBarController as? V1RootController,
           let nav = root.selectedViewController as? UINavigationController {
            nav.pushViewController(vc, animated: true)
            nav.setNavigationBarHidden(false, animated: false)
            root.bringGlassChromeToFront()
            return
        }
        if let nav = navigationController {
            nav.pushViewController(vc, animated: true)
            nav.setNavigationBarHidden(false, animated: false)
            (tabBarController as? V1RootController)?.bringGlassChromeToFront()
            return
        }
        let nav = V1ThresholdNav(rootViewController: vc)
        nav.setNavigationBarHidden(true, animated: false)
        nav.modalPresentationStyle = .fullScreen
        present(nav, animated: true) { [weak self] in
            (self?.tabBarController as? V1RootController)?.bringGlassChromeToFront()
        }
    }

    /// 原生上下文菜单样式：图标 + 标题 + 副标题
    private func buildArtistMenu() -> UIMenu {
        let song = V1SongNorm.norm(currentSong)
        let album = (song["album"] as? String) ?? ""
        var artist = (song["artist"] as? String) ?? ""
        if artist.isEmpty { artist = page.songArtist }
        var acts: [UIAction] = []
        if !album.isEmpty {
            acts.append(UIAction(title: "前往专辑", subtitle: album,
                                 image: UIImage(systemName: "square.stack")) { [weak self] _ in
                self?.openAlbumFromCurrentSong(album: album, artist: artist)
            })
        }
        if !artist.isEmpty {
            acts.append(UIAction(title: "前往艺人", subtitle: artist,
                                 image: UIImage(systemName: "music.mic")) { [weak self] _ in
                self?.openArtistFromCurrentSong(artist: artist)
            })
        }
        return UIMenu(children: acts)
    }

    /// 点播放页的歌手名 → 小列表：前往专辑 / 前往艺人（旧 actionSheet 版，保留作 fallback）
    private func showArtistTapMenu() {
        let song = V1SongNorm.norm(currentSong)
        let album = (song["album"] as? String) ?? ""
        var artist = (song["artist"] as? String) ?? ""
        if artist.isEmpty { artist = page.songArtist }
        let a = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        if !album.isEmpty {
            a.addAction(UIAlertAction(title: "前往专辑 · \(album)", style: .default) { [weak self] _ in
                self?.openAlbumFromCurrentSong(album: album, artist: artist)
            })
        }
        if !artist.isEmpty {
            a.addAction(UIAlertAction(title: "前往艺人 · \(artist)", style: .default) { [weak self] _ in
                self?.openArtistFromCurrentSong(artist: artist)
            })
        }
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        if let pop = a.popoverPresentationController {
            pop.sourceView = page.transitionArtistLabel
            pop.sourceRect = page.transitionArtistLabel.bounds
        }
        present(a, animated: true)
    }

    private func openAlbumFromCurrentSong(album: String, artist: String) {
        guard !album.isEmpty else { V1Toast.show("没有专辑信息"); return }
        let keys = ["albumId", "album_id", "albumid", "AlbumID", "albumID"]
        var aid = ""
        for k in keys {
            if let v = currentSong[k] as? String, !v.isEmpty, v != "0" { aid = v; break }
            if let v = currentSong[k] as? Int, v > 0 { aid = String(v); break }
            if let v = currentSong[k] as? NSNumber, v.intValue > 0 { aid = v.stringValue; break }
        }
        if !aid.isEmpty { openAlbumPage(id: aid, name: album, artist: artist); return }
        Task { @MainActor in
            let rows = await KugouService.shared.searchAlbums(keyword: album, page: 1, limit: 5)
            let hit = rows.first { (($0["name"] as? String) ?? "") == album } ?? rows.first
            guard let id = (hit?["id"] as? String), !id.isEmpty else { V1Toast.show("找不到这张专辑"); return }
            openAlbumPage(id: id, name: album, artist: artist)
        }
    }

    private func openArtistFromCurrentSong(artist: String) {
        guard !artist.isEmpty else { V1Toast.show("没有歌手信息"); return }
        Task { @MainActor in
            var rows = await KugouService.shared.searchArtists(keyword: artist)
            if rows.isEmpty {
                let first = artist.components(separatedBy: CharacterSet(charactersIn: "、,&/ ")).first { !$0.isEmpty } ?? artist
                rows = await KugouService.shared.searchArtists(keyword: first)
            }
            guard let a = rows.first(where: { (($0["name"] as? String) ?? "") == artist }) ?? rows.first,
                  let id = a["id"] as? String, !id.isEmpty else { V1Toast.show("找不到这位歌手"); return }
            let name = (a["name"] as? String) ?? artist
            openArtistPage(id: id, name: name, pic: (a["pic"] as? String) ?? "")
        }
    }

    func buildMoreMenu() -> UIMenu {
        let song = V1SongNorm.norm(currentSong)
        let title = page.songTitle
        let artist = page.songArtist
        let album = (song["album"] as? String) ?? ""
        let sid = Bridge.songIdentity(song)
        let fav = LibraryStore.shared.favoriteSongs().contains { Bridge.songIdentity($0) == sid }
        // 打开菜单时顺手把页面星标对齐（菜单说「取消喜爱」，星标就必须是实心）
        page.isStarred = fav

        func act(_ t: String, _ i: String, _ sub: String = "", _ d: Bool = false,
                 _ h: @escaping () -> Void) -> UIAction {
            let a = UIAction(title: t, image: UIImage(systemName: i),
                             attributes: d ? .destructive : []) { _ in h() }
            if #available(iOS 16.0, *) { a.subtitle = sub }
            return a
        }

        let quick = UIMenu(title: "", options: .displayInline, children: [
            act("下载", "arrow.down.circle") { [weak self] in
                guard let self, !song.isEmpty else { return }
                let r = DownloadQueue.shared.add([["provider": song["provider"] ?? "kg",
                                                   "quality": v1QualityPref(), "song": song]])
                V1Toast.show(((r["added"] as? Int) ?? 0) > 0 ? "已加入下载队列" : "已在下载队列里")
            },
            act(fav ? "取消喜爱" : "喜爱", fav ? "heart.slash" : "heart") { [weak self] in
                guard let self else { return }
                _ = LibraryStore.shared.toggleFavorite(["song": song])
                // 菜单里的喜爱和播放页的星标共用同一份资料库状态
                self.page.isStarred = !fav
                self.page.setMoreMenu(self.buildMoreMenu())
            },
        ])

        let main = UIMenu(title: "", options: .displayInline, children: [
            act("置顶歌曲", "pin") { [weak self] in
                guard let self else { return }
                if let i = self.songs.firstIndex(where: { Bridge.songIdentity($0) == sid }) {
                    let s = self.songs.remove(at: i)
                    self.songs.insert(s, at: 0)
                    self.index = 0
                    self.page.queue = self.songs
                }
                V1Toast.show("已置顶")
            },
            act("添加到播放列表", "text.badge.plus") { [weak self] in
                guard let self else { return }
                self.present(V1PlaylistPickerController(song: song), animated: true)
            },
            act("前往专辑", "square.stack", album) { [weak self] in
                guard let self else { return }
                // 专辑 id 各源字段名不同，逐个试；没有 id 就用专辑名搜一次
                let keys = ["albumId", "album_id", "albumid", "AlbumID", "albumID"]
                var aid = ""
                for k in keys {
                    if let v = song[k] as? String, !v.isEmpty, v != "0" { aid = v; break }
                    if let v = song[k] as? Int, v > 0 { aid = String(v); break }
                    if let v = song[k] as? NSNumber, v.intValue > 0 { aid = v.stringValue; break }
                }
                if !aid.isEmpty {
                    self.openAlbumPage(id: aid, name: album, artist: artist)
                    return
                }
                guard !album.isEmpty else { V1Toast.show("没有专辑信息"); return }
                Task { @MainActor in
                    let rows = await KugouService.shared.searchAlbums(keyword: album, page: 1, limit: 5)
                    let hit = rows.first { (($0["name"] as? String) ?? "") == album } ?? rows.first
                    guard let id = (hit?["id"] as? String), !id.isEmpty else {
                        V1Toast.show("找不到这张专辑")
                        return
                    }
                    self.openAlbumPage(id: id, name: album, artist: artist)
                }
            },
            act("前往艺人", "music.mic", artist) { [weak self] in
                guard let self, !artist.isEmpty else { V1Toast.show("没有歌手信息"); return }
                Task { @MainActor in
                    var rows = await KugouService.shared.searchArtists(keyword: artist)
                    if rows.isEmpty {
                        // 组合艺人（A、B & C）取第一个再搜一次
                        let first = artist.components(separatedBy: CharacterSet(charactersIn: "、,&/ "))
                            .first { !$0.isEmpty } ?? artist
                        rows = await KugouService.shared.searchArtists(keyword: first)
                    }
                    guard let a = rows.first(where: { (($0["name"] as? String) ?? "") == artist }) ?? rows.first,
                          let id = a["id"] as? String, !id.isEmpty else {
                        V1Toast.show("找不到这位歌手")
                        return
                    }
                    let name = (a["name"] as? String) ?? artist
                    self.openArtistPage(id: id, name: name, pic: (a["pic"] as? String) ?? "")
                }
            },
            act("查看制作人员", "info.circle") { [weak self] in
                guard let self else { return }
                let a = UIAlertController(title: "制作人员",
                                          message: "歌曲：\(title)\n歌手：\(artist)\n专辑：\(album)",
                                          preferredStyle: .alert)
                a.addAction(UIAlertAction(title: "好", style: .default))
                self.present(a, animated: true)
            },
            act("减少推荐", "hand.thumbsdown") { [weak self] in
                guard let self else { return }
                var arr = UserDefaults.standard.stringArray(forKey: "v1.rec.blockedArtists") ?? []
                let a = (song["artist"] as? String) ?? artist
                if !a.isEmpty, !arr.contains(a) { arr.append(a) }
                UserDefaults.standard.set(arr, forKey: "v1.rec.blockedArtists")
                V1Toast.show("已减少推荐「\(a)」")
            },
            act("导入歌词…", "doc.text") { [weak self] in
                self?.importLyricsFromFile()
            },
            act("分享歌词", "quote.bubble") { [weak self] in
                guard let self else { return }
                let text = self.page.lyricLines.map { $0.1 }.joined(separator: "\n")
                let vc = UIActivityViewController(activityItems: [text.isEmpty ? title : text], applicationActivities: nil)
                vc.popoverPresentationController?.sourceView = self.view
                self.present(vc, animated: true)
            },
        ])

        let sleepCur = V1SleepTimer.shared.selectedMinutes
        let sleepMenu = UIMenu(title: "睡眠定时", image: UIImage(systemName: "moon.zzz"), children: [0, 15, 30, 60, 90].map { m in
            UIAction(title: m == 0 ? "关闭" : "\(m) 分钟", state: m == sleepCur ? .on : .off) { [weak self] _ in
                V1SleepTimer.shared.start(minutes: m)
                V1Toast.show(m == 0 ? "已关闭睡眠定时" : "\(m) 分钟后暂停播放")
                if let self { self.page.setMoreMenu(self.buildMoreMenu()) }
            }
        })
        func currentLyricOff() -> Double {
            (UserDefaults.standard.object(forKey: "v1.pref.lyricOffset") as? Double) ?? 0.0
        }
        func setLyricOff(_ delta: Double, absolute: Bool = false) {
            let cur = currentLyricOff()
            let raw = absolute ? delta : cur + delta
            let clamped = max(-20, min(20, (raw * 2).rounded() / 2))
            UserDefaults.standard.set(clamped, forKey: "v1.pref.lyricOffset")
            V1Toast.show(String(format: "歌词延迟 %+.1f 秒", clamped))
            page.applyLyricOffset()
            page.setMoreMenu(buildMoreMenu())   // 菜单标题跟着刷新，别再显示旧值
        }
        let lyricMenu = UIMenu(title: String(format: "歌词延迟（%+.1f 秒）", currentLyricOff()),
                               image: UIImage(systemName: "clock.arrow.circlepath"),
                               children: [
            UIAction(title: "提前 2 秒", image: UIImage(systemName: "minus.circle")) { _ in setLyricOff(-2) },
            UIAction(title: "提前 1 秒", image: UIImage(systemName: "minus.circle")) { _ in setLyricOff(-1) },
            UIAction(title: "提前 0.5 秒", image: UIImage(systemName: "minus.circle")) { _ in setLyricOff(-0.5) },
            UIAction(title: "延后 0.5 秒", image: UIImage(systemName: "plus.circle")) { _ in setLyricOff(0.5) },
            UIAction(title: "延后 1 秒", image: UIImage(systemName: "plus.circle")) { _ in setLyricOff(1) },
            UIAction(title: "延后 2 秒", image: UIImage(systemName: "plus.circle")) { _ in setLyricOff(2) },
            UIAction(title: "重置为 0 秒（默认）", image: UIImage(systemName: "arrow.counterclockwise")) { _ in setLyricOff(0, absolute: true) },
        ])
        let menu = UIMenu(children: [quick, main, lyricMenu, UIMenu(title: "", options: .displayInline, children: [sleepMenu])])
        if #available(iOS 16.0, *) { menu.preferredElementSize = .medium }
        return menu
    }

    /// 从文件（.lrc / .txt）导入歌词到已下载歌曲旁（同名 .lrc），并立即重新加载歌词
    func importLyricsFromFile() {
        Task { @MainActor in
            let picked = await Platform.pickFiles(prompt: "选择歌词文件（.lrc / .txt）",
                                                  allowAny: false, multiple: false,
                                                  allowedExtensions: ["lrc", "txt"])
            guard let p = picked.first, !p.isEmpty else { return }
            let text = (try? String(contentsOfFile: p, encoding: .utf8)) ?? ""
            guard !text.isEmpty else { V1Toast.show("读取歌词失败"); return }
            var audio = LibraryStore.shared.downloadedPath(for: currentSong)
            if audio == nil, let p0 = currentSong["path"] as? String, !p0.isEmpty,
               FileManager.default.fileExists(atPath: p0) { audio = p0 }
            guard let audioPath = audio else {
                V1Toast.show("这首歌还没下载，先下载再导入歌词")
                return
            }
            let lrcURL = URL(fileURLWithPath: audioPath).deletingPathExtension().appendingPathExtension("lrc")
            do { try text.write(to: lrcURL, atomically: true, encoding: .utf8) } catch {
                V1Toast.show("保存歌词失败")
                return
            }
            await fetchLyrics(info: currentSong)
            V1Toast.show("歌词已导入")
        }
    }

    // MARK: - 转场接口（给 V1ZoomTransition 用）
    var backdropImage: UIImage? { page.backdrop?.v1PageBlurred(radius: 40) }
    var coverImageForMorph: UIImage? { page.artwork }
    var currentTitleTextForMorph: String { page.songTitle }

    func coverRect(in container: UIView) -> CGRect {
        guard page.bounds.width > 1 else { return .zero }
        return page.convert(page.coverFrame, to: container)
    }

    func setContentEntrance(_ visible: CGFloat, offsetY: CGFloat) {
        page.riseOffset = offsetY
        page.alpha = visible
        page.setNeedsLayout()
    }

    func setChromeAlpha(_ a: CGFloat) { page.alpha = a }
    func restoreChromeAlpha() { page.alpha = 1 }
    func setBackdropHidden(_ hidden: Bool) { /* 新页面背景由转场控制，页面自身没有背景层 */ }
    func setCoverMorph(pageRect: CGRect?, cornerRadius: CGFloat) { }
    func resetCoverMorph() { }
    func detachCoverForCollapse(in container: UIView) -> (UIImage?, CGRect) { (page.artwork, coverRect(in: container)) }
    func endCollapse() { page.riseOffset = 0; page.alpha = 1 }
    func beginPresenting() { }
    func finishPresenting() { page.riseOffset = 0; page.alpha = 1 }
}

extension UIImage {
    /// 简易高斯模糊（给转场背景用）
    func v1_blurred(radius: CGFloat) -> UIImage? {
        guard let cg = cgImage else { return nil }
        let ci = CIImage(cgImage: cg).clampedToExtent()
        guard let f = CIFilter(name: "CIGaussianBlur") else { return nil }
        f.setValue(ci, forKey: kCIInputImageKey)
        f.setValue(radius, forKey: kCIInputRadiusKey)
        guard let out = f.outputImage, let ctx = Optional(CIContext()),
              let result = ctx.createCGImage(out, from: CIImage(cgImage: cg).extent) else { return nil }
        return UIImage(cgImage: result)
    }
}


/// 睡眠定时：N 分钟后暂停播放（播放页「…」菜单里选择）
final class V1SleepTimer {
    static let shared = V1SleepTimer()
    private var timer: Timer?
    private(set) var deadline: Date?

    var selectedMinutes: Int {
        if let d = deadline { return max(1, Int(round(d.timeIntervalSinceNow / 60))) }
        return 0
    }

    func start(minutes m: Int) {
        cancel()
        guard m > 0 else { return }
        deadline = Date().addingTimeInterval(TimeInterval(m * 60))
        let t = Timer(timeInterval: TimeInterval(m * 60), repeats: false) { [weak self] _ in
            self?.fire()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        deadline = nil
    }

    private func fire() {
        timer = nil
        deadline = nil
        Task { @MainActor in
            _ = await AudioEngine.shared.handle(args: ["pause", [String: Any]()])
            V1Toast.show("睡眠定时到了，已暂停播放")
        }
    }
}
