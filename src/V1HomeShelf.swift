#if os(iOS)
// 安妮 V1 · 新版主页（陈列版，2026-12-04）
//
// 与旧版（V1HomeController）二选一，由 V1Layout.isV2 控制，默认新版；关掉即回退。
// 旧版代码一行没删，回退只是换个控制器。
//
// 陈列：Hero 1.56 → 为你推荐（露角轮播）→ 最近播放（2 列）→ 每日推荐（2 列）
//      → 艺人（圆卡横排）→ 最近添加（单列行）→ 推荐专辑（露角轮播）
// 数据全部复用旧版的取数口径：最近播放 / 库内收藏 / 口味艺人关键词 / 跨启动推荐缓存。

import UIKit

final class V1HomeShelfController: V1ShelfPageController {
    var onScroll: ((CGFloat) -> Void)?

    private var buildGen = 0
    private var recs: [[String: Any]] = []
    private let qobuzButton = V1GlassIconButton(symbol: "music.note.list")

    private var recent: [[String: Any]] { V1NowPlaying.shared.recentSongs }

    override func viewDidLoad() {
        super.viewDidLoad()
        bigTitle.text = "主页"
        headAccessory.addArrangedSubview(qobuzButton)
        qobuzButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            qobuzButton.widthAnchor.constraint(equalToConstant: 40),
            qobuzButton.heightAnchor.constraint(equalToConstant: 40),
        ])
        qobuzButton.addAction(UIAction { [weak self] _ in self?.openQobuz() }, for: .touchUpInside)
        scroll.delegate = self
        loadRecCache()
        rebuild()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if V1CustomBG.hasBackground { view.backgroundColor = .clear }
    }

    override func pullRefresh() {
        rebuild()
    }

    // MARK: 数据口径（与旧版一致）

    private func libraryTracks() -> [[String: Any]] { LibraryStore.shared.tracksSnapshot() }
    private func favoriteSet() -> Set<String> { Set(LibraryStore.shared.favorites()) }

    private func tasteArtists(limit: Int = 3) -> [String] {
        var w: [String: Int] = [:]
        for s in recent {
            let a = (s["artist"] as? String) ?? (s["singer"] as? String) ?? ""
            if !a.isEmpty { w[a] = (w[a] ?? 0) + 2 }
        }
        let fav = favoriteSet()
        for t in libraryTracks() where fav.contains((t["path"] as? String) ?? "") {
            let a = (t["artist"] as? String) ?? ""
            if !a.isEmpty { w[a] = (w[a] ?? 0) + 3 }
        }
        return w.sorted { $0.value > $1.value }.prefix(limit).map { $0.key }
    }

    private func dailyMix() -> [[String: Any]] {
        let tracks = libraryTracks()
        guard !tracks.isEmpty else { return [] }
        let fav = favoriteSet()
        let day = Calendar.current.ordinality(of: .day, in: .year, for: Date()) ?? 1
        var list = tracks.filter { fav.contains(($0["path"] as? String) ?? "") }
        let rest = tracks.filter { !fav.contains(($0["path"] as? String) ?? "") }
        var rotated = rest
        if !rest.isEmpty {
            let off = day % rest.count
            rotated = Array(rest[off...]) + Array(rest[..<off])
        }
        list.append(contentsOf: rotated)
        return Array(list.prefix(20))
    }

    private func recentlyAdded() -> [[String: Any]] {
        libraryTracks()
            .sorted { (($0["addedAt"] as? Int) ?? 0) > (($1["addedAt"] as? Int) ?? 0) }
            .prefix(8).map { $0 }
    }

    private func loadRecCache() {
        guard let d = UserDefaults.standard.data(forKey: "v1.home.recs"),
              let arr = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
        recs = arr
    }

    private func saveRecCache(_ songs: [[String: Any]]) {
        recs = songs
        if let d = try? JSONSerialization.data(withJSONObject: songs) {
            UserDefaults.standard.set(d, forKey: "v1.home.recs")
        }
    }

    // MARK: 组装

    private func rebuild() {
        buildGen += 1
        let gen = buildGen
        removeAllSections()

        let recentSongs = recent
        let daily = dailyMix()
        let added = recentlyAdded()
        let artists = tasteArtists(limit: 8)
        let pool = !recs.isEmpty ? recs : (daily.isEmpty ? recentSongs : daily)

        // ① Hero：优先推荐池里第一条，没有就用最近播放
        if let hero = pool.first {
            addFullBleed(height: (view.bounds.width == 0 ? UIScreen.main.bounds.width : view.bounds.width) / V1Shelf.heroRatio) { w in
                let v = V1ShelfHeroView(frame: CGRect(x: 0, y: 0, width: w, height: w / V1Shelf.heroRatio))
                v.set(V1ShelfItem.song(hero))
                v.addAction(UIAction { [weak self] _ in
                    self?.play(songs: pool, index: 0)
                }, for: .touchUpInside)
                return v
            }
        }

        // ② 为你推荐（露角轮播）
        if !pool.isEmpty {
            let cardW = (view.bounds.width == 0 ? 420 : view.bounds.width) * 0.62
            addSection(title: "为你推荐", subtitle: "根据你的口味从在线曲库挑的", onMore: nil) { _ in
                let car = V1ShelfCarouselView(cardWidth: cardW)
                car.set(pool.prefix(10).map(V1ShelfItem.song))
                car.onTap = { [weak self] i in
                    self?.play(songs: Array(pool.prefix(10)), index: i)
                }
                return (car, V1ShelfCarouselView.height(cardWidth: cardW, portrait: false))
            }
        }

        // ③ 最近播放（2 列）
        if !recentSongs.isEmpty {
            addSection(title: "最近播放", subtitle: "", showMore: true, onMore: { [weak self] in
                guard let self else { return }
                self.presentRightToLeft(V1RecentSongsController(songs: recentSongs.map(V1SongNorm.norm)))
            }) { innerW in
                let items = recentSongs.prefix(4).map(V1ShelfItem.song)
                let g = V1ShelfGridView(columns: 2)
                g.set(Array(items))
                g.onTap = { [weak self] i in
                    self?.play(songs: recentSongs, index: min(i, recentSongs.count - 1))
                }
                return (g, V1ShelfGridView.height(width: innerW, columns: 2, portrait: false, count: items.count))
            }
        }

        // ④ 每日推荐（2 列）
        if !daily.isEmpty {
            addSection(title: "每日推荐", subtitle: "按你的收藏和最近在听挑的") { innerW in
                let items = daily.prefix(6).map(V1ShelfItem.song)
                let g = V1ShelfGridView(columns: 2)
                g.set(Array(items))
                g.onTap = { [weak self] i in self?.play(songs: daily, index: i) }
                return (g, V1ShelfGridView.height(width: innerW, columns: 2, portrait: false, count: items.count))
            }
        }

        // ⑤ 艺人（圆卡横排）
        if !artists.isEmpty {
            addSection(title: "常听的艺人", subtitle: "", showMore: false) { _ in
                let row = V1ShelfCircleRow()
                row.set(artists.map { V1ShelfItem.artist($0) })
                row.onTap = { [weak self] i in
                    guard i < artists.count else { return }
                    self?.openArtist(name: artists[i])
                }
                return (row, V1ShelfCircleRow.height)
            }
        }

        // ⑥ 最近添加（单列行）
        if !added.isEmpty {
            addSection(title: "最近添加", subtitle: "", showMore: false) { innerW in
                let box = UIView()
                for (i, s) in added.enumerated() {
                    let row = V1ShelfRowCell(frame: CGRect(x: 0, y: CGFloat(i) * V1ShelfRowCell.height,
                                                           width: innerW, height: V1ShelfRowCell.height))
                    var it = V1ShelfItem.song(s)
                    it.mono = (s["album"] as? String) ?? ""
                    row.set(it)
                    row.showSeparator(i < added.count - 1)
                    row.tag = i
                    row.addAction(UIAction { [weak self] _ in
                        self?.play(songs: added, index: i)
                    }, for: .touchUpInside)
                    box.addSubview(row)
                }
                return (box, CGFloat(added.count) * V1ShelfRowCell.height)
            }
        }

        // ⑦ 推荐专辑（露角轮播，网络数据后到）
        let seed = tasteArtists(limit: 1).first ?? "流行"
        Task { @MainActor in
            let albums = await KugouService.shared.searchAlbums(keyword: seed, page: 1, limit: 10)
            guard !albums.isEmpty, self.buildGen == gen else { return }
            let cardW = (self.view.bounds.width == 0 ? 420 : self.view.bounds.width) * 0.62
            self.addSection(title: "推荐专辑", subtitle: "因为你在听 \(seed)") { _ in
                let car = V1ShelfCarouselView(cardWidth: cardW)
                car.set(albums.map(V1ShelfItem.album))
                car.onTap = { [weak self] i in
                    guard i < albums.count, let self else { return }
                    let a = albums[i]
                    self.presentRightToLeft(V1AlbumController(albumId: (a["id"] as? String) ?? "",
                                                              name: (a["name"] as? String) ?? "",
                                                              artist: (a["artist"] as? String) ?? ""))
                }
                return (car, V1ShelfCarouselView.height(cardWidth: cardW, portrait: false))
            }
            self.view.setNeedsLayout()
        }

        // ⑧ 在线推荐（后台刷新推荐池）
        if recs.isEmpty {
            onlineRecommendations { [weak self] songs in
                guard let self, !songs.isEmpty, self.buildGen == gen else { return }
                self.saveRecCache(songs)
                self.rebuild()
            }
        } else {
            scroll.refreshControl?.endRefreshing()
        }
        view.setNeedsLayout()
    }

    private func onlineRecommendations(completion: @escaping ([[String: Any]]) -> Void) {
        var seeds = tasteArtists(limit: 5)
        if seeds.isEmpty { seeds = ["华语流行", "经典老歌", "民谣"] }
        seeds = Array(seeds.shuffled().prefix(3))
        let recentTitles = Set(recent.compactMap {
            ((($0["title"] as? String) ?? ($0["name"] as? String)) ?? "").lowercased()
        })
        Task { @MainActor in
            var out: [[String: Any]] = []
            var seen = Set<String>()
            for a in seeds {
                let songs = await KugouService.shared.search(keyword: a, page: 1, limit: 12)
                for s in songs {
                    let t = ((s["title"] as? String) ?? (s["name"] as? String) ?? "")
                    let key = t.lowercased()
                    guard !t.isEmpty, !recentTitles.contains(key), !seen.contains(key) else { continue }
                    seen.insert(key)
                    out.append(s)
                }
            }
            completion(Array(out.prefix(10)))
        }
    }

    // MARK: 点击

    private func play(songs: [[String: Any]], index: Int) {
        guard !songs.isEmpty else { return }
        let i = max(0, min(songs.count - 1, index))
        let norm = songs.map(V1SongNorm.norm)
        V1PendingSong.shared.song = norm[i]
        V1PendingSong.shared.queue = norm
        V1Nav.rootTab(from: self)?.playPendingInBackground()
    }

    private func openArtist(name: String) {
        Task { @MainActor in
            let found = await KugouService.shared.searchArtists(keyword: name)
            let id = (found.first?["id"] as? String) ?? ""
            let vc = V1ArtistController(artistId: id, name: name)
            self.presentRightToLeft(vc)
        }
    }

    private func openQobuz() {
        let logged = (QobuzService.shared.status()["loggedIn"] as? Bool) ?? false
        let root = tabBarController as? V1RootController
        if logged {
            root?.rebuildTabsForQobuz()
            if #available(iOS 18.0, *), let idx = root?.tabs.firstIndex(where: { $0.identifier == "qobuz" }) {
                root?.selectedTab = root?.tabs[idx]
            }
            return
        }
        let login = V1QobuzLoginController()
        let nav = V1ThresholdNav(rootViewController: login)
        nav.setNavigationBarHidden(true, animated: false)
        nav.modalPresentationStyle = .pageSheet
        login.onLoggedIn = {
            NotificationCenter.default.post(name: .v1QobuzAuthChanged, object: nil)
            nav.dismiss(animated: true)
        }
        present(nav, animated: true)
    }
}

// MARK: - 下拉时把滚动量转给外层（迷你条收起逻辑）

extension V1HomeShelfController: UIScrollViewDelegate {
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        onScroll?(scrollView.contentOffset.y)
    }
}
#endif
