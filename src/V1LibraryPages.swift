#if os(iOS)
// 安妮 V1 · 资料库分项页（2026-12-20）
//
// 对齐 FrontAM 的 LibraryListPages / LibraryHomeView 分类页：
//   艺人：头像圆图 + 名字，可搜索、按 全部/喜爱/已下载 筛选
//   专辑：网格/列表两种显示，可搜索、按 艺人/名称/添加日期 排序，带播放全部/随机播放
//   歌曲：可搜索、按 添加日期/名称/艺人 排序（名称/艺人按字母分组）、可筛喜爱，带播放全部/随机播放
//   已下载：分类入口（播放列表/艺人/专辑/歌曲，都是只看已下载）+ 最近下载网格
// 点条目从来源视图走系统 zoom 展开；返回缩回去。

import UIKit

// MARK: - 数据

enum V1LibraryData {
    static func title(_ s: [String: Any]) -> String {
        (s["title"] as? String) ?? (s["name"] as? String) ?? ""
    }

    static func artist(_ s: [String: Any]) -> String {
        V1RecNorm.artist((s["artist"] as? String) ?? (s["singer"] as? String) ?? "")
    }

    static func album(_ s: [String: Any]) -> String {
        ((s["album"] as? String) ?? (s["albumName"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cover(_ s: [String: Any]) -> String {
        let c = (s["cover"] as? String) ?? (s["img"] as? String) ?? (s["pic"] as? String) ?? ""
        if !c.isEmpty { return c }
        if let p = s["coverPath"] as? String, !p.isEmpty { return p }
        if let aid = (s["albumId"] as? String) ?? (s["album_id"] as? String), !aid.isEmpty, aid != "0" {
            return "https://imge.kugou.com/stdmusic/240/\(aid).jpg"
        }
        return ""
    }

    static func addedAt(_ s: [String: Any]) -> Int {
        if let v = s["addedAt"] as? Int { return v }
        if let v = s["addedAt"] as? Double { return Int(v) }
        return 0
    }

    static func id(_ s: [String: Any]) -> String { Bridge.songIdentity(s) }

    static func isDownloaded(_ s: [String: Any]) -> Bool { LibraryStore.shared.isDownloadedSong(s) }

    static func favoriteIDs() -> Set<String> {
        Set(LibraryStore.shared.favoriteSongs().map { Bridge.songIdentity($0) }.filter { !$0.isEmpty })
    }

    static func allSongs() -> [[String: Any]] { LibraryStore.shared.librarySongs() }
}

struct V1LibraryArtistEntry {
    let name: String
    let songs: [[String: Any]]
    let cover: String
    let artistId: String
    let liked: Bool
    let downloaded: Bool
}

struct V1LibraryAlbumEntry {
    let title: String
    let artist: String
    let cover: String
    let songs: [[String: Any]]
    let addedAt: Int
    let downloaded: Bool
}

extension V1LibraryData {
    static func artistEntries(from songs: [[String: Any]], favoriteIDs: Set<String>) -> [V1LibraryArtistEntry] {
        var order: [String] = []
        var map: [String: [[String: Any]]] = [:]
        for s in songs {
            let name = artist(s)
            guard !name.isEmpty else { continue }
            if map[name] == nil { order.append(name) }
            map[name, default: []].append(s)
        }
        return order.compactMap { name in
            guard let list = map[name] else { return nil }
            let cover = list.compactMap { cover($0) }.first(where: { !$0.isEmpty }) ?? ""
            let artistId = list.compactMap { s -> String? in
                let v = (s["artistId"] as? String) ?? (s["singerId"] as? String) ?? ""
                return v.isEmpty || v == "0" ? nil : v
            }.first ?? ""
            let liked = list.contains { favoriteIDs.contains(id($0)) }
            let downloaded = list.contains { isDownloaded($0) }
            return V1LibraryArtistEntry(name: name, songs: list, cover: cover, artistId: artistId,
                                        liked: liked, downloaded: downloaded)
        }
    }

    static func albumEntries(from songs: [[String: Any]]) -> [V1LibraryAlbumEntry] {
        var order: [String] = []
        var map: [String: [[String: Any]]] = [:]
        var names: [String: String] = [:]
        var artists: [String: String] = [:]
        for s in songs {
            let album = album(s)
            guard !album.isEmpty else { continue }
            let nameOfArtist = artist(s)
            let key = album + "\u{1F}" + nameOfArtist
            if map[key] == nil {
                order.append(key)
                names[key] = album
                artists[key] = nameOfArtist
            }
            map[key, default: []].append(s)
        }
        return order.compactMap { key in
            guard let list = map[key] else { return nil }
            let cover = list.compactMap { cover($0) }.first(where: { !$0.isEmpty }) ?? ""
            let added = list.map { addedAt($0) }.max() ?? 0
            let downloaded = list.contains { isDownloaded($0) }
            return V1LibraryAlbumEntry(title: names[key] ?? "", artist: artists[key] ?? "",
                                       cover: cover, songs: list, addedAt: added, downloaded: downloaded)
        }
    }
}

// MARK: - 分组（FrontAM 的 TitleSection.group：转拉丁字母后取首字母，数字/中文归 #）

enum V1TitleSections {
    static func sortKey(_ title: String) -> String {
        if title.utf8.allSatisfy({ $0 < 0x80 }) { return title.lowercased() }
        return (title.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? title).lowercased()
    }

    static func group<T>(_ items: [T], title: (T) -> String) -> [(letter: String, items: [T])] {
        var keyed: [(key: String, item: T)] = []
        keyed.reserveCapacity(items.count)
        for item in items { keyed.append((sortKey(title(item)), item)) }
        keyed.sort { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        var order: [String] = []
        var buckets: [String: [T]] = [:]
        for entry in keyed {
            let letter: String
            if let first = entry.key.first, first.isASCII, first.isLetter {
                letter = String(first).uppercased()
            } else {
                letter = "#"
            }
            if buckets[letter] == nil { order.append(letter) }
            buckets[letter, default: []].append(entry.item)
        }
        order.sort { lhs, rhs in
            if lhs == "#" { return false }
            if rhs == "#" { return true }
            return lhs < rhs
        }
        return order.map { (letter: $0, items: buckets[$0] ?? []) }
    }
}

// MARK: - 播放

enum V1LibraryPlayback {
    static func play(_ songs: [[String: Any]], at index: Int, from host: UIViewController) {
        let queue = songs.map { V1SongNorm.norm($0) }
        guard queue.indices.contains(index) else { return }
        V1PendingSong.shared.song = queue[index]
        V1PendingSong.shared.queue = Array(queue[index...])
        V1Nav.rootTab(from: host)?.playPendingInBackground()
        V1RecStore.shared.record(.play, song: queue[index])
    }

    static func playAll(_ songs: [[String: Any]], from host: UIViewController) {
        guard !songs.isEmpty else { return }
        play(songs, at: 0, from: host)
    }

    static func shuffle(_ songs: [[String: Any]], from host: UIViewController) {
        var queue = songs.map { V1SongNorm.norm($0) }
        guard !queue.isEmpty else { return }
        queue.shuffle()
        V1PendingSong.shared.song = queue[0]
        V1PendingSong.shared.queue = queue
        V1Nav.rootTab(from: host)?.playPendingInBackground()
        V1RecStore.shared.record(.play, song: queue[0])
    }
}

// MARK: - 菜单

enum V1LibraryMenu {
    static func song(_ s: [String: Any], onChange: @escaping () -> Void) -> UIMenu {
        let sid = V1LibraryData.id(s)
        let liked = !sid.isEmpty && LibraryStore.shared.favoriteSongs().contains { Bridge.songIdentity($0) == sid }
        let favorite = UIAction(title: liked ? "从我喜欢移除" : "添加到我喜欢",
                                image: UIImage(systemName: liked ? "star.slash" : "star")) { _ in
            if liked { _ = LibraryStore.shared.removeSongFromFavorites(s) }
            else { _ = LibraryStore.shared.addSongsToFavorites([s]) }
            onChange()
        }
        let download = UIAction(title: "下载", image: UIImage(systemName: "arrow.down.circle")) { _ in
            _ = DownloadQueue.shared.add([["provider": s["provider"] ?? "kg",
                                           "quality": "320k", "song": s]])
        }
        let copy = UIAction(title: "复制名称", image: UIImage(systemName: "doc.on.doc")) { _ in
            let title = V1LibraryData.title(s), artist = V1LibraryData.artist(s)
            UIPasteboard.general.string = artist.isEmpty ? title : "\(title) - \(artist)"
        }
        return UIMenu(children: [copy, download, favorite])
    }
}

// MARK: - 共用界面

enum V1LibraryUI {
    static func titleLabel(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: 34, weight: .bold)
        l.textColor = .label
        return l
    }

    static func searchBar(_ placeholder: String) -> UISearchBar {
        let bar = UISearchBar()
        bar.searchBarStyle = .minimal
        bar.placeholder = placeholder
        bar.backgroundImage = UIImage()
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        if #available(iOS 13.0, *) {
            bar.searchTextField.backgroundColor = UIColor.secondarySystemFill
            bar.searchTextField.layer.cornerRadius = 10
            bar.searchTextField.clipsToBounds = true
        }
        return bar
    }

    static func playButtons(play: @escaping () -> Void, shuffle: @escaping () -> Void) -> UIView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 12
        row.alignment = .center
        let playBtn = UIButton(type: .system)
        var cfg = UIButton.Configuration.filled()
        cfg.baseBackgroundColor = .label
        cfg.baseForegroundColor = .systemBackground
        cfg.cornerStyle = .capsule
        cfg.image = UIImage(systemName: "play.fill",
                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        cfg.imagePadding = 6
        cfg.title = "播放"
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 24, bottom: 10, trailing: 24)
        playBtn.configuration = cfg
        playBtn.addAction(UIAction { _ in play() }, for: .touchUpInside)
        let shuffleBtn = UIButton(type: .system)
        var scfg = UIButton.Configuration.filled()
        scfg.baseBackgroundColor = .secondarySystemFill
        scfg.baseForegroundColor = .label
        scfg.cornerStyle = .capsule
        scfg.image = UIImage(systemName: "shuffle",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        scfg.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
        shuffleBtn.configuration = scfg
        shuffleBtn.addAction(UIAction { _ in shuffle() }, for: .touchUpInside)
        row.addArrangedSubview(playBtn)
        row.addArrangedSubview(shuffleBtn)
        row.addArrangedSubview(UIView())
        return row
    }

    /// 表头：大标题 + 搜索框 + 可选按钮行（宽度定死，高度按内容算）
    static func header(width: CGFloat, title: String, search: UISearchBar?, actions: UIView?) -> UIView {
        var views: [UIView] = [titleLabel(title)]
        if let search { views.append(search) }
        if let actions { views.append(actions) }
        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .vertical
        stack.spacing = 8
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 2, left: 20, bottom: 8, right: 20)
        stack.frame = CGRect(x: 0, y: 0, width: width, height: 200)
        stack.layoutIfNeeded()
        let size = stack.systemLayoutSizeFitting(CGSize(width: width, height: 0),
                                                 withHorizontalFittingPriority: .required,
                                                 verticalFittingPriority: .fittingSizeLevel)
        stack.frame = CGRect(x: 0, y: 0, width: width, height: size.height)
        return stack
    }

    static func chrome(_ vc: UIViewController, backAction: Selector) {
        let nav = vc.navigationController
        let ap = UINavigationBarAppearance()
        ap.configureWithTransparentBackground()
        ap.titleTextAttributes = [.foregroundColor: UIColor.label]
        nav?.navigationBar.standardAppearance = ap
        nav?.navigationBar.scrollEdgeAppearance = ap
        nav?.navigationBar.compactAppearance = ap
        nav?.navigationBar.tintColor = .label
        nav?.navigationBar.prefersLargeTitles = false
        vc.navigationItem.title = ""
        vc.navigationItem.hidesBackButton = true
        vc.navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "chevron.backward"),
            style: .plain, target: vc, action: backAction)
    }

    static func barButton(_ image: String) -> UIBarButtonItem {
        let item = UIBarButtonItem(image: UIImage(systemName: image), style: .plain, target: nil, action: nil)
        item.tintColor = .label
        return item
    }

    static func emptyLabel() -> UILabel {
        let l = UILabel()
        l.font = .systemFont(ofSize: 15)
        l.textColor = .secondaryLabel
        l.textAlignment = .center
        l.numberOfLines = 0
        l.isHidden = true
        return l
    }
}

/// 资料库分项页基类：统一外观、返回、导航栏
class V1LibraryBaseController: UIViewController {
    let pageTitle: String
    let downloadedOnly: Bool
    private let backAction: Selector = #selector(goBack)
    private let empty = V1LibraryUI.emptyLabel()

    init(title: String, downloadedOnly: Bool = false) {
        self.pageTitle = title
        self.downloadedOnly = downloadedOnly
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 返回这些页时把返回按钮带回来；不带动画，避免和 zoom 收起叠在一起出现栏位/内容漂移
        navigationController?.setNavigationBarHidden(false, animated: false)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = V1Theme.style
        view.backgroundColor = .systemBackground
        V1LibraryUI.chrome(self, backAction: backAction)
        view.addSubview(empty)
        empty.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            empty.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -40),
            empty.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
            empty.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
        ])
    }

    func setEmpty(_ text: String?) {
        empty.text = text
        empty.isHidden = text == nil
    }

    @objc func goBack() {
        if let nav = navigationController, nav.viewControllers.count > 1 {
            nav.popViewController(animated: true)
        } else {
            dismiss(animated: true)
        }
    }
}

// MARK: - 歌曲页

enum V1SongSort: String, CaseIterable {
    case added = "添加日期"
    case name = "名称"
    case artist = "艺人"
}

final class V1LibrarySongCell: UITableViewCell {
    let cover = UIImageView()
    private let placeholder = UIImageView()
    private let titleLabel = UILabel()
    private let artistLabel = UILabel()
    private let moreButton = UIButton(type: .system)
    private let dl = UIImageView()
    /// 多选态：左侧勾选圈
    private let pick = UIView()
    private let pickTick = UIImageView(image: UIImage(systemName: "checkmark"))
    private var picking = false
    private var downloadedForLayout = false

    func setPicking(_ on: Bool, picked: Bool) {
        picking = on
        pick.isHidden = !on
        pick.layer.cornerRadius = 11
        pick.layer.borderWidth = 1.2
        pick.layer.borderColor = UIColor.label.withAlphaComponent(0.35).cgColor
        pick.backgroundColor = picked ? .label : .clear
        pickTick.tintColor = .systemBackground
        pickTick.isHidden = !picked
        moreButton.isHidden = on
        setNeedsLayout()
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectionStyle = .default
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 5
        cover.layer.cornerCurve = .continuous
        contentView.addSubview(cover)
        placeholder.contentMode = .center
        placeholder.tintColor = .tertiaryLabel
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        contentView.addSubview(placeholder)
        titleLabel.font = .systemFont(ofSize: 17)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
        artistLabel.font = .systemFont(ofSize: 15)
        artistLabel.textColor = .secondaryLabel
        artistLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(artistLabel)
        moreButton.setImage(UIImage(systemName: "ellipsis",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)), for: .normal)
        moreButton.tintColor = .tertiaryLabel
        moreButton.showsMenuAsPrimaryAction = true
        contentView.addSubview(moreButton)
        dl.image = UIImage(systemName: "arrow.down.circle.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .regular))
        dl.tintColor = .tertiaryLabel
        contentView.addSubview(dl)
        pick.isHidden = true
        pick.layer.cornerRadius = 11
        pick.layer.borderWidth = 1.2
        pick.layer.borderColor = UIColor.label.withAlphaComponent(0.35).cgColor
        pickTick.tintColor = .secondarySystemBackground
        pickTick.frame = CGRect(x: 4, y: 4, width: 14, height: 14)
        pickTick.isHidden = true
        pick.addSubview(pickTick)
        contentView.addSubview(pick)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(song: [String: Any], menu: UIMenu) {
        titleLabel.text = V1LibraryData.title(song)
        artistLabel.text = V1LibraryData.artist(song)
        downloadedForLayout = V1LibraryData.isDownloaded(song)
        dl.isHidden = !downloadedForLayout || picking
        moreButton.menu = menu
        let pixels = Int(48 * UIScreen.main.scale)
        V1ArtworkBinder.bind(V1Artwork.resolve(V1LibraryData.cover(song), placeholder: .missing),
                             imageView: cover, placeholder: placeholder,
                             placeholderKind: .missing, pixels: pixels)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let shift: CGFloat = picking ? 34 : 0
        if picking {
            pick.frame = CGRect(x: 14, y: (bounds.height - 22) / 2, width: 22, height: 22)
        }
        cover.frame = CGRect(x: 20 + shift, y: 4, width: 48, height: 48)
        placeholder.frame = cover.frame
        let x: CGFloat = 80 + shift
        titleLabel.frame = CGRect(x: x, y: 9, width: bounds.width - x - 76, height: 20)
        artistLabel.frame = CGRect(x: x, y: 30, width: bounds.width - x - 76, height: 18)
        moreButton.frame = CGRect(x: bounds.width - 52, y: (bounds.height - 40) / 2, width: 40, height: 40)
        dl.frame = CGRect(x: bounds.width - 78, y: (bounds.height - 20) / 2, width: 20, height: 20)
        dl.isHidden = !downloadedForLayout || picking
    }
}

final class V1LibrarySongsController: V1LibraryBaseController, UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate, UIGestureRecognizerDelegate {
    private let table = UITableView(frame: .zero, style: .plain)
    private let searchBar = UISearchBar()
    private var sort: V1SongSort = .added
    private var favoritesOnly = false
    private var query = ""
    private var allSongs: [[String: Any]] = []
    private var favoriteIDs: Set<String> = []
    private var sections: [(letter: String, items: [[String: Any]])] = []
    private var flat: [[String: Any]] = []
    private var sortItem: UIBarButtonItem?
    private var filterItem: UIBarButtonItem?
    private var clearItem: UIBarButtonItem?
    private var headerWidth: CGFloat = 0
    // 多选（已下载歌曲页）
    private var selecting = false
    private var selectedKeys = Set<String>()

    init(downloadedOnly: Bool = false) {
        super.init(title: downloadedOnly ? "已下载歌曲" : "歌曲", downloadedOnly: downloadedOnly)
        if downloadedOnly { sort = .name }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        searchBar.delegate = self
        sortItem = V1LibraryUI.barButton("arrow.up.arrow.down")
        filterItem = V1LibraryUI.barButton("line.3.horizontal.decrease.circle")
        navigationItem.rightBarButtonItems = [filterItem, sortItem].compactMap { $0 }
        if downloadedOnly {
            let clearItem = V1LibraryUI.barButton("trash")
            clearItem.accessibilityLabel = "清空已下载歌曲"
            clearItem.target = self
            clearItem.action = #selector(enterSelecting)
            self.clearItem = clearItem
            navigationItem.rightBarButtonItems = [clearItem, filterItem, sortItem].compactMap { $0 }
            // 在左侧勾选圈空白处往下滑 → 进入多选
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSelectPan(_:)))
            pan.delegate = self
            pan.cancelsTouchesInView = false
            table.addGestureRecognizer(pan)
        }

        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = UIColor.label.withAlphaComponent(0.12)
        table.separatorInset = UIEdgeInsets(top: 0, left: 80, bottom: 0, right: 20)
        table.rowHeight = 56
        table.contentInset.bottom = 140
        table.keyboardDismissMode = .onDrag
        table.sectionIndexColor = .secondaryLabel
        table.sectionIndexBackgroundColor = .clear
        table.register(V1LibrarySongCell.self, forCellReuseIdentifier: "song")
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        allSongs = V1LibraryData.allSongs()
        reloadData()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        guard w > 1, abs(w - headerWidth) > 0.5 else { return }
        headerWidth = w
        rebuildHeader()
    }

    private func rebuildHeader() {
        let w = view.bounds.width
        guard w > 1 else { return }
        let search = V1LibraryUI.searchBar("搜索歌曲")
        search.delegate = self
        let actions: UIView
        if selecting {
            actions = selectActions()
        } else {
            actions = V1LibraryUI.playButtons(play: { [weak self] in
                guard let self else { return }
                V1LibraryPlayback.playAll(self.flat, from: self)
            }, shuffle: { [weak self] in
                guard let self else { return }
                V1LibraryPlayback.shuffle(self.flat, from: self)
            })
        }
        table.tableHeaderView = V1LibraryUI.header(width: w, title: pageTitle, search: search, actions: actions)
    }

    private func selectActions() -> UIView {
        let row = UIStackView()
        row.axis = .horizontal
        row.spacing = 12
        row.alignment = .center
        let all = UIButton(type: .system)
        var acfg = UIButton.Configuration.filled()
        acfg.baseBackgroundColor = .secondarySystemFill
        acfg.baseForegroundColor = .label
        acfg.cornerStyle = .capsule
        acfg.title = (selectedKeys.count == flat.count && !flat.isEmpty) ? "取消全选" : "全选"
        acfg.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20)
        all.configuration = acfg
        all.addAction(UIAction { [weak self] _ in self?.toggleSelectAll() }, for: .touchUpInside)
        let del = UIButton(type: .system)
        var dcfg = UIButton.Configuration.filled()
        dcfg.baseBackgroundColor = .systemRed
        dcfg.baseForegroundColor = .white
        dcfg.cornerStyle = .capsule
        dcfg.title = "删除已选（\(selectedKeys.count)）"
        dcfg.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        del.configuration = dcfg
        del.isEnabled = !selectedKeys.isEmpty
        del.addAction(UIAction { [weak self] _ in self?.confirmDeleteSelected() }, for: .touchUpInside)
        row.addArrangedSubview(all)
        row.addArrangedSubview(del)
        row.addArrangedSubview(UIView())
        return row
    }

    private func songKey(_ s: [String: Any]) -> String {
        if let p = s["path"] as? String, !p.isEmpty { return "p:" + p }
        let mk = LibraryStore.matchKey(s)
        if !mk.isEmpty { return "mk:" + mk }
        return "id:" + V1LibraryData.id(s)
    }

    private var visibleKeys: [String] { flat.map { songKey($0) } }

    @objc private func enterSelecting() {
        guard downloadedOnly, !selecting else { return }
        selecting = true
        selectedKeys.removeAll()
        let done = UIBarButtonItem(title: "完成", style: .plain, target: self, action: #selector(exitSelecting))
        navigationItem.rightBarButtonItems = [done]
        rebuildHeader()
        table.reloadData()
    }

    @objc private func exitSelecting() {
        selecting = false
        selectedKeys.removeAll()
        navigationItem.rightBarButtonItems = [clearItem, filterItem, sortItem].compactMap { $0 }
        rebuildHeader()
        table.reloadData()
    }

    private func toggleSelectAll() {
        let keys = visibleKeys
        if selectedKeys.count == keys.count && !keys.isEmpty {
            selectedKeys.removeAll()
        } else {
            selectedKeys = Set(keys)
        }
        rebuildHeader()
        table.reloadData()
    }

    private func confirmDeleteSelected() {
        let chosen = flat.filter { selectedKeys.contains(songKey($0)) }
        guard !chosen.isEmpty else { return }
        let a = UIAlertController(title: "删除已选的 \(chosen.count) 首歌曲？",
                                  message: "会删除这些歌曲的本地文件（含歌词/封面）和曲库记录，无法恢复。",
                                  preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in
            guard let self else { return }
            let n = LibraryStore.shared.removeDownloadedSongs(chosen)
            self.allSongs = V1LibraryData.allSongs()
            self.exitSelecting()
            V1Toast.show("已删除 \(n) 首已下载歌曲")
        })
        a.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(a, animated: true)
    }

    @objc private func handleSelectPan(_ g: UIPanGestureRecognizer) {
        guard downloadedOnly, !selecting else { return }
        switch g.state {
        case .changed:
            if panStartedAtLeft, g.translation(in: table).y > 18 {
                panStartedAtLeft = false
                enterSelecting()
            }
        default:
            panStartedAtLeft = false
        }
    }
    private var panStartedAtLeft = false

    /// 只有从最左侧「勾选圈」那一列（x < 48）起手、往下滑才进入多选；其余区域都是表格正常滚动。
    /// 同时允许和表格自己的滚动手势并行识别，否则在这个区域起手的滑动会把滚动卡死。
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard let pan = g as? UIPanGestureRecognizer, pan.delegate === self else { return true }
        guard downloadedOnly, !selecting else { return false }
        let loc = pan.location(in: table)
        let v = pan.velocity(in: table)
        let inLeftColumn = loc.x < 48
        panStartedAtLeft = inLeftColumn && v.y > 0 && abs(v.y) > abs(v.x)
        return panStartedAtLeft
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // 我们的「左侧下滑多选」跟表格滚动并行，不抢滚动
        if g.delegate === self || other.delegate === self { return true }
        return false
    }

    private func songFilter() -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func reloadData() {
        favoriteIDs = V1LibraryData.favoriteIDs()
        var list = allSongs
        if downloadedOnly { list = list.filter { V1LibraryData.isDownloaded($0) } }
        if favoritesOnly { list = list.filter { favoriteIDs.contains(V1LibraryData.id($0)) } }
        let q = songFilter()
        if !q.isEmpty {
            list = list.filter { s in
                V1LibraryData.title(s).localizedCaseInsensitiveContains(q)
                    || V1LibraryData.artist(s).localizedCaseInsensitiveContains(q)
                    || V1LibraryData.album(s).localizedCaseInsensitiveContains(q)
            }
        }
        switch sort {
        case .added:
            let ordered = list.enumerated().sorted { a, b in
                let ia = V1LibraryData.addedAt(a.element), ib = V1LibraryData.addedAt(b.element)
                return ia == ib ? a.offset < b.offset : ia > ib
            }.map { $0.element }
            sections = ordered.isEmpty ? [] : [(letter: "", items: ordered)]
        case .name:
            sections = V1TitleSections.group(list, title: { V1LibraryData.title($0) })
        case .artist:
            let ordered = list.sorted { a, b in
                let aa = V1LibraryData.artist(a), ab = V1LibraryData.artist(b)
                if aa != ab { return aa.localizedStandardCompare(ab) == .orderedAscending }
                return V1LibraryData.title(a).localizedStandardCompare(V1LibraryData.title(b)) == .orderedAscending
            }
            sections = V1TitleSections.group(ordered, title: { V1LibraryData.artist($0) })
        }
        flat = sections.flatMap { $0.items }
        table.reloadData()
        buildMenus()
        if flat.isEmpty {
            setEmpty(q.isEmpty ? "暂无歌曲" : "没有找到「\(q)」")
        } else {
            setEmpty(nil)
        }
    }

    private func buildMenus() {
        sortItem?.menu = UIMenu(children: V1SongSort.allCases.map { option in
            UIAction(title: option.rawValue, state: option == sort ? .on : .off) { [weak self] _ in
                self?.sort = option
                self?.reloadData()
            }
        })
        if downloadedOnly {
            filterItem?.menu = UIMenu(children: [
                UIAction(title: "已下载歌曲", state: .on) { _ in },
            ])
        } else {
            filterItem?.menu = UIMenu(children: [
                UIAction(title: "所有歌曲", state: favoritesOnly ? .off : .on) { [weak self] _ in
                    self?.favoritesOnly = false
                    self?.reloadData()
                },
                UIAction(title: "喜爱的歌曲", state: favoritesOnly ? .on : .off) { [weak self] _ in
                    self?.favoritesOnly = true
                    self?.reloadData()
                },
            ])
        }
        filterItem?.image = UIImage(systemName: favoritesOnly
                                    ? "line.3.horizontal.decrease.circle.fill"
                                    : "line.3.horizontal.decrease.circle")
        filterItem?.tintColor = favoritesOnly ? .systemBlue : .label
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        query = searchText
        reloadData()
    }
    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }

    func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].items.count }
    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        sections[section].letter.isEmpty ? nil : sections[section].letter
    }
    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        sections[section].letter.isEmpty ? 0 : 30
    }
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        let letter = sections[section].letter
        guard !letter.isEmpty else { return nil }
        let box = UIView()
        let l = UILabel()
        l.text = letter
        l.font = .systemFont(ofSize: 13, weight: .semibold)
        l.textColor = .secondaryLabel
        l.frame = CGRect(x: 20, y: 8, width: 40, height: 18)
        box.addSubview(l)
        return box
    }
    func sectionIndexTitles(for tableView: UITableView) -> [String]? {
        let letters = sections.map { $0.letter }.filter { !$0.isEmpty }
        return letters.isEmpty ? nil : letters
    }
    func tableView(_ tableView: UITableView, sectionForSectionIndexTitle title: String, at index: Int) -> Int {
        let letters = sections.map { $0.letter }
        return letters.firstIndex(of: title) ?? index
    }
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "song", for: indexPath) as! V1LibrarySongCell
        let song = sections[indexPath.section].items[indexPath.row]
        cell.configure(song: song, menu: V1LibraryMenu.song(song) { [weak self] in self?.reloadData() })
        cell.setPicking(selecting, picked: selectedKeys.contains(songKey(song)))
        return cell
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let song = sections[indexPath.section].items[indexPath.row]
        if selecting {
            let k = songKey(song)
            if selectedKeys.contains(k) { selectedKeys.remove(k) } else { selectedKeys.insert(k) }
            rebuildHeader()
            table.reloadData()
            return
        }
        var index = indexPath.row
        for s in 0..<indexPath.section { index += sections[s].items.count }
        V1LibraryPlayback.play(flat, at: index, from: self)
    }
}

// MARK: - 艺人页

enum V1ArtistFilter: String {
    case all = "所有艺人"
    case favorites = "喜爱的艺人"
    case downloaded = "已下载的艺人"
}

final class V1LibraryArtistCell: UITableViewCell {
    let avatar = UIImageView()
    private let placeholder = UIImageView()
    private let nameLabel = UILabel()
    private let star = UIImageView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        avatar.contentMode = .scaleAspectFill
        avatar.clipsToBounds = true
        avatar.layer.cornerRadius = 24
        avatar.layer.cornerCurve = .continuous
        contentView.addSubview(avatar)
        placeholder.contentMode = .center
        placeholder.tintColor = .tertiaryLabel
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)
        contentView.addSubview(placeholder)
        nameLabel.font = .systemFont(ofSize: 17)
        nameLabel.textColor = .label
        nameLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(nameLabel)
        star.image = UIImage(systemName: "star.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .medium))
        star.tintColor = .tertiaryLabel
        contentView.addSubview(star)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ entry: V1LibraryArtistEntry) {
        nameLabel.text = entry.name
        star.isHidden = !entry.liked
        let pixels = Int(48 * UIScreen.main.scale)
        V1ArtworkBinder.bind(V1Artwork.resolve(entry.cover, placeholder: .artist),
                             imageView: avatar, placeholder: placeholder,
                             placeholderKind: .artist, pixels: pixels)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        star.frame = CGRect(x: 4, y: (bounds.height - 16) / 2, width: 16, height: 16)
        avatar.frame = CGRect(x: 26, y: (bounds.height - 48) / 2, width: 48, height: 48)
        placeholder.frame = avatar.frame
        nameLabel.frame = CGRect(x: avatar.frame.maxX + 14, y: 0, width: bounds.width - avatar.frame.maxX - 34, height: bounds.height)
    }
}

final class V1LibraryArtistsController: V1LibraryBaseController, UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate {
    private let table = UITableView(frame: .zero, style: .plain)
    private let searchBar = UISearchBar()
    private var filter: V1ArtistFilter = .all
    private var query = ""
    private var allEntries: [V1LibraryArtistEntry] = []
    private var sections: [(letter: String, items: [V1LibraryArtistEntry])] = []
    private var flat: [V1LibraryArtistEntry] = []
    private var filterItem: UIBarButtonItem?
    private var headerWidth: CGFloat = 0

    init(downloadedOnly: Bool = false) {
        super.init(title: downloadedOnly ? "已下载艺人" : "艺人", downloadedOnly: downloadedOnly)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        searchBar.delegate = self
        filterItem = V1LibraryUI.barButton("line.3.horizontal.decrease.circle")
        if !downloadedOnly { navigationItem.rightBarButtonItems = [filterItem].compactMap { $0 } }
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = UIColor.label.withAlphaComponent(0.12)
        table.separatorInset = UIEdgeInsets(top: 0, left: 88, bottom: 0, right: 20)
        table.rowHeight = 64
        table.contentInset.bottom = 140
        table.keyboardDismissMode = .onDrag
        table.register(V1LibraryArtistCell.self, forCellReuseIdentifier: "artist")
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        allEntries = V1LibraryData.artistEntries(from: V1LibraryData.allSongs(),
                                                 favoriteIDs: V1LibraryData.favoriteIDs())
        reloadData()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        guard w > 1, abs(w - headerWidth) > 0.5 else { return }
        headerWidth = w
        let search = V1LibraryUI.searchBar("搜索艺人")
        search.delegate = self
        table.tableHeaderView = V1LibraryUI.header(width: w, title: pageTitle, search: search, actions: nil)
    }

    private func reloadData() {
        var list = allEntries
        if downloadedOnly {
            list = list.filter { $0.downloaded }
        } else {
            switch filter {
            case .all: break
            case .favorites: list = list.filter { $0.liked }
            case .downloaded: list = list.filter { $0.downloaded }
            }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(q) } }
        sections = V1TitleSections.group(list, title: { $0.name })
        flat = sections.flatMap { $0.items }
        table.reloadData()
        buildMenus()
        if flat.isEmpty {
            if !q.isEmpty { setEmpty("没有找到「\(q)」") }
            else if filter == .favorites { setEmpty("暂无喜爱的艺人") }
            else if filter == .downloaded || downloadedOnly { setEmpty("暂无已下载的艺人") }
            else { setEmpty("暂无艺人") }
        } else {
            setEmpty(nil)
        }
    }

    private func buildMenus() {
        guard !downloadedOnly else { return }
        let options: [(V1ArtistFilter, String)] = [
            (.all, "所有艺人"), (.favorites, "喜爱的艺人"), (.downloaded, "已下载的艺人"),
        ]
        filterItem?.menu = UIMenu(children: options.map { option, image in
            UIAction(title: option.rawValue, image: UIImage(systemName: image),
                     state: option == filter ? .on : .off) { [weak self] _ in
                self?.filter = option
                self?.reloadData()
            }
        })
        filterItem?.tintColor = filter == .all ? .label : .systemBlue
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        query = searchText
        reloadData()
    }
    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }

    func numberOfSections(in tableView: UITableView) -> Int { sections.count }
    func sectionIndexTitles(for tableView: UITableView) -> [String]? {
        let letters = sections.map { $0.letter }.filter { !$0.isEmpty }
        return letters.isEmpty ? nil : letters
    }
    func tableView(_ tableView: UITableView, sectionForSectionIndexTitle title: String, at index: Int) -> Int {
        let letters = sections.map { $0.letter }
        return letters.firstIndex(of: title) ?? index
    }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { sections[section].items.count }
    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let letter = sections[section].letter
        return letter.isEmpty ? nil : letter
    }
    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        sections[section].letter.isEmpty ? 0 : 30
    }
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "artist", for: indexPath) as! V1LibraryArtistCell
        cell.configure(sections[indexPath.section].items[indexPath.row])
        return cell
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let entry = sections[indexPath.section].items[indexPath.row]
        let cell = tableView.cellForRow(at: indexPath) as? V1LibraryArtistCell
        var item = ShelfItem()
        item.kind = .artist
        item.id = entry.artistId.isEmpty ? "lib:artist:\(entry.name)" : "lib:artist:\(entry.artistId)"
        item.title = entry.name
        item.subtitle = "\(entry.songs.count) 首"
        item.artwork = entry.cover
        let vc = V1PlaylistDetailController(item: item, tracks: entry.songs)
        if let avatar = cell?.avatar { vc.presetCover = avatar.image }
        // 列表行：普通切入（从右侧滑入），不做 zoom 展开
        navigationController?.pushViewController(vc, animated: true)
    }
}

// MARK: - 专辑页（网格 / 列表）

enum V1AlbumSort: String, CaseIterable {
    case artist = "艺人"
    case name = "名称"
    case added = "添加日期"
}

final class V1LibraryAlbumGridCell: UICollectionViewCell {
    let cover = UIImageView()
    private let placeholder = UIImageView()
    private let titleLabel = UILabel()
    private let artistLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 8
        cover.layer.cornerCurve = .continuous
        cover.backgroundColor = UIColor.secondarySystemFill
        contentView.addSubview(cover)
        placeholder.contentMode = .center
        placeholder.tintColor = .tertiaryLabel
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 32, weight: .regular)
        contentView.addSubview(placeholder)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
        artistLabel.font = .systemFont(ofSize: 13)
        artistLabel.textColor = .secondaryLabel
        artistLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(artistLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ album: V1LibraryAlbumEntry) {
        titleLabel.text = album.title
        artistLabel.text = album.artist
        titleLabel.isHidden = false
        artistLabel.isHidden = false
        let pixels = Int(max(bounds.width, 120) * UIScreen.main.scale)
        V1ArtworkBinder.bind(V1Artwork.resolve(album.cover, placeholder: .album),
                             imageView: cover, placeholder: placeholder,
                             placeholderKind: .album, pixels: pixels)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        cover.frame = CGRect(x: 0, y: 0, width: w, height: w)
        placeholder.frame = cover.frame
        titleLabel.frame = CGRect(x: 0, y: w + 6, width: w, height: 18)
        artistLabel.frame = CGRect(x: 0, y: w + 25, width: w, height: 17)
    }
}

final class V1LibraryAlbumListCell: UICollectionViewCell {
    let cover = UIImageView()
    private let placeholder = UIImageView()
    private let titleLabel = UILabel()
    private let artistLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        cover.contentMode = .scaleAspectFill
        cover.clipsToBounds = true
        cover.layer.cornerRadius = 5
        cover.layer.cornerCurve = .continuous
        cover.backgroundColor = UIColor.secondarySystemFill
        contentView.addSubview(cover)
        placeholder.contentMode = .center
        placeholder.tintColor = .tertiaryLabel
        placeholder.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        contentView.addSubview(placeholder)
        titleLabel.font = .systemFont(ofSize: 17)
        titleLabel.textColor = .label
        titleLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(titleLabel)
        artistLabel.font = .systemFont(ofSize: 14)
        artistLabel.textColor = .secondaryLabel
        artistLabel.lineBreakMode = .byTruncatingTail
        contentView.addSubview(artistLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ album: V1LibraryAlbumEntry) {
        titleLabel.text = album.title
        artistLabel.text = album.artist
        V1ArtworkBinder.bind(V1Artwork.resolve(album.cover, placeholder: .album),
                             imageView: cover, placeholder: placeholder,
                             placeholderKind: .album, pixels: Int(48 * UIScreen.main.scale))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        cover.frame = CGRect(x: 0, y: (bounds.height - 48) / 2, width: 48, height: 48)
        placeholder.frame = cover.frame
        titleLabel.frame = CGRect(x: 60, y: bounds.height / 2 - 20, width: bounds.width - 60, height: 20)
        artistLabel.frame = CGRect(x: 60, y: bounds.height / 2 + 1, width: bounds.width - 60, height: 18)
    }
}

final class V1LibraryAlbumsHeader: UICollectionReusableView {
    private let titleLabel = UILabel()
    private let searchBar = UISearchBar()
    private let playButton = UIButton(type: .system)
    private let shuffleButton = UIButton(type: .system)
    private var onQuery: ((String) -> Void)?
    private var width: CGFloat = 0

    static let height: CGFloat = 152

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.font = .systemFont(ofSize: 34, weight: .bold)
        titleLabel.textColor = .label
        addSubview(titleLabel)
        searchBar.searchBarStyle = .minimal
        searchBar.backgroundImage = UIImage()
        searchBar.autocapitalizationType = .none
        searchBar.autocorrectionType = .no
        if #available(iOS 13.0, *) {
            searchBar.searchTextField.backgroundColor = UIColor.secondarySystemFill
            searchBar.searchTextField.layer.cornerRadius = 10
            searchBar.searchTextField.clipsToBounds = true
        }
        searchBar.delegate = self
        addSubview(searchBar)
        var cfg = UIButton.Configuration.filled()
        cfg.baseBackgroundColor = .label
        cfg.baseForegroundColor = .systemBackground
        cfg.cornerStyle = .capsule
        cfg.image = UIImage(systemName: "play.fill",
                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        cfg.imagePadding = 6
        cfg.title = "播放"
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 24, bottom: 10, trailing: 24)
        playButton.configuration = cfg
        addSubview(playButton)
        var scfg = UIButton.Configuration.filled()
        scfg.baseBackgroundColor = .secondarySystemFill
        scfg.baseForegroundColor = .label
        scfg.cornerStyle = .capsule
        scfg.image = UIImage(systemName: "shuffle",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        scfg.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
        shuffleButton.configuration = scfg
        addSubview(shuffleButton)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, width: CGFloat, query: String,
                   onQuery: @escaping (String) -> Void,
                   onPlay: @escaping () -> Void, onShuffle: @escaping () -> Void) {
        self.width = width
        self.onQuery = onQuery
        titleLabel.text = title
        searchBar.text = query
        playButton.addAction(UIAction { _ in onPlay() }, for: .touchUpInside)
        shuffleButton.addAction(UIAction { _ in onShuffle() }, for: .touchUpInside)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard width > 1 else { return }
        titleLabel.frame = CGRect(x: 20, y: 2, width: width - 40, height: 41)
        searchBar.frame = CGRect(x: 8, y: 46, width: width - 16, height: 48)
        playButton.frame = CGRect(x: 20, y: 100, width: 104, height: 40)
        shuffleButton.frame = CGRect(x: 136, y: 100, width: 46, height: 40)
    }
}

extension V1LibraryAlbumsHeader: UISearchBarDelegate {
    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) { onQuery?(searchText) }
    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) { searchBar.resignFirstResponder() }
}

final class V1LibraryAlbumsController: V1LibraryBaseController, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    enum LayoutMode { case grid, list }
    private var layoutMode: LayoutMode = .grid
    private var sort: V1AlbumSort = .artist
    private var query = ""
    private var allAlbums: [V1LibraryAlbumEntry] = []
    private var shown: [V1LibraryAlbumEntry] = []
    private var headerWidth: CGFloat = 0
    private var layoutItem: UIBarButtonItem?
    private var sortItem: UIBarButtonItem?
    private var collectionView: UICollectionView!
    private var gridLayout: UICollectionViewFlowLayout!

    init(downloadedOnly: Bool = false) {
        super.init(title: downloadedOnly ? "已下载专辑" : "专辑", downloadedOnly: downloadedOnly)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        layoutItem = V1LibraryUI.barButton("square.grid.2x2")
        sortItem = V1LibraryUI.barButton("arrow.up.arrow.down")
        navigationItem.rightBarButtonItems = [layoutItem, sortItem].compactMap { $0 }
        let layout = UICollectionViewFlowLayout()
        gridLayout = layout
        collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .onDrag
        collectionView.contentInset.bottom = 140
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(V1LibraryAlbumGridCell.self, forCellWithReuseIdentifier: "grid")
        collectionView.register(V1LibraryAlbumListCell.self, forCellWithReuseIdentifier: "list")
        collectionView.register(V1LibraryAlbumsHeader.self,
                                forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
                                withReuseIdentifier: "header")
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        allAlbums = V1LibraryData.albumEntries(from: V1LibraryData.allSongs())
        if downloadedOnly { allAlbums = allAlbums.filter { $0.downloaded } }
        reloadData()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        guard w > 1, abs(w - headerWidth) > 0.5 else { return }
        headerWidth = w
        applyLayout()
        collectionView.reloadData()
    }

    private var didAutoOpenItem = false
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // 诊断探针：-v1-openlibitem 自动打开第一张专辑（来源 = 卡片封面），-v1-poplater 再自动返回
        guard !didAutoOpenItem, ProcessInfo.processInfo.arguments.contains("-v1-openlibitem"),
              let first = shown.first else { return }
        didAutoOpenItem = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            let ip = IndexPath(item: 0, section: 0)
            self.collectionView.layoutIfNeeded()
            self.openAlbum(first, indexPath: ip)
            if ProcessInfo.processInfo.arguments.contains("-v1-poplater") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) { [weak self] in
                    self?.navigationController?.popViewController(animated: true)
                }
            }
        }
    }

    private func applyLayout() {
        guard let layout = gridLayout, let cv = collectionView else { return }
        let w = cv.bounds.width > 1 ? cv.bounds.width : view.bounds.width
        switch layoutMode {
        case .grid:
            let item = floor((w - 40 - 12) / 2)
            layout.itemSize = CGSize(width: item, height: item + 48)
            layout.minimumInteritemSpacing = 12
            layout.minimumLineSpacing = 20
            layout.sectionInset = UIEdgeInsets(top: 8, left: 20, bottom: 20, right: 20)
        case .list:
            layout.itemSize = CGSize(width: w - 40, height: 64)
            layout.minimumInteritemSpacing = 0
            layout.minimumLineSpacing = 0
            layout.sectionInset = UIEdgeInsets(top: 4, left: 20, bottom: 20, right: 20)
        }
        layout.headerReferenceSize = w > 1 ? CGSize(width: w, height: V1LibraryAlbumsHeader.height) : .zero
    }

    private func reloadData() {
        var list = allAlbums
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            list = list.filter { $0.title.localizedCaseInsensitiveContains(q) || $0.artist.localizedCaseInsensitiveContains(q) }
        }
        switch sort {
        case .name:
            list.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .artist:
            list.sort { a, b in
                if a.artist != b.artist { return a.artist.localizedStandardCompare(b.artist) == .orderedAscending }
                return a.title.localizedStandardCompare(b.title) == .orderedAscending
            }
        case .added:
            list.sort { $0.addedAt > $1.addedAt }
        }
        shown = list
        collectionView.reloadData()
        buildMenus()
        if shown.isEmpty {
            setEmpty(q.isEmpty ? "暂无专辑" : "没有找到「\(q)」")
        } else {
            setEmpty(nil)
        }
    }

    private func buildMenus() {
        layoutItem?.menu = UIMenu(children: [
            UIAction(title: "网格", image: UIImage(systemName: "square.grid.2x2"),
                     state: layoutMode == .grid ? .on : .off) { [weak self] _ in
                self?.layoutMode = .grid
                self?.applyLayout()
                self?.collectionView.reloadData()
                self?.buildMenus()
            },
            UIAction(title: "列表", image: UIImage(systemName: "list.bullet"),
                     state: layoutMode == .list ? .on : .off) { [weak self] _ in
                self?.layoutMode = .list
                self?.applyLayout()
                self?.collectionView.reloadData()
                self?.buildMenus()
            },
        ])
        layoutItem?.image = UIImage(systemName: layoutMode == .grid ? "square.grid.2x2" : "list.bullet")
        sortItem?.menu = UIMenu(children: V1AlbumSort.allCases.map { option in
            UIAction(title: option.rawValue, state: option == sort ? .on : .off) { [weak self] _ in
                self?.sort = option
                self?.reloadData()
            }
        })
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { shown.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let album = shown[indexPath.row]
        if layoutMode == .grid {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "grid", for: indexPath) as! V1LibraryAlbumGridCell
            cell.configure(album)
            return cell
        }
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "list", for: indexPath) as! V1LibraryAlbumListCell
        cell.configure(album)
        return cell
    }

    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                        at indexPath: IndexPath) -> UICollectionReusableView {
        let header = collectionView.dequeueReusableSupplementaryView(
            ofKind: kind, withReuseIdentifier: "header", for: indexPath) as! V1LibraryAlbumsHeader
        header.configure(title: pageTitle, width: collectionView.bounds.width, query: query,
                         onQuery: { [weak self] text in
                             self?.query = text
                             self?.reloadData()
                         },
                         onPlay: { [weak self] in
                             guard let self else { return }
                             V1LibraryPlayback.playAll(self.shown.flatMap { $0.songs }, from: self)
                         },
                         onShuffle: { [weak self] in
                             guard let self else { return }
                             V1LibraryPlayback.shuffle(self.shown.flatMap { $0.songs }, from: self)
                         })
        return header
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)
        openAlbum(shown[indexPath.row], indexPath: indexPath)
    }

    private func openAlbum(_ album: V1LibraryAlbumEntry, indexPath: IndexPath) {
        var item = ShelfItem()
        item.kind = .album
        item.id = "lib:album:\(album.title)|\(album.artist)"
        item.title = album.title
        item.subtitle = album.artist
        item.artwork = album.cover
        let vc = V1PlaylistDetailController(item: item, tracks: album.songs)
        // 网格卡（封面展开）走 zoom；列表行是普通切入（滑入）
        if layoutMode == .grid {
            let ip = indexPath
            V1NativeZoom.attach(to: vc, source: { [weak self] in
                (self?.collectionView.cellForItem(at: ip) as? V1LibraryAlbumGridCell)?.cover
            })
        }
        navigationController?.pushViewController(vc, animated: true)
    }
}

// MARK: - 已下载页

final class V1LibraryDownloadsController: V1LibraryBaseController {
    private let table = UITableView(frame: .zero, style: .plain)
    private let categories: [(title: String, icon: String)] = [
        ("播放列表", "music.note.list"),
        ("艺人", "music.microphone"),
        ("专辑", "square.stack"),
        ("歌曲", "music.note"),
    ]
    private var recentAlbums: [V1LibraryAlbumEntry] = []
    private var headerWidth: CGFloat = 0

    init() { super.init(title: "已下载") }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        table.dataSource = self
        table.delegate = self
        table.backgroundColor = .clear
        table.separatorColor = UIColor.label.withAlphaComponent(0.12)
        table.separatorInset = UIEdgeInsets(top: 0, left: 60, bottom: 0, right: 20)
        table.contentInset.bottom = 140
        table.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(table)
        NSLayoutConstraint.activate([
            table.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            table.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            table.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        buildRecent()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let w = view.bounds.width
        guard w > 1, abs(w - headerWidth) > 0.5 else { return }
        headerWidth = w
        table.tableHeaderView = V1LibraryUI.header(width: w, title: "已下载", search: nil, actions: nil)
    }

    private func buildRecent() {
        let registry = LibraryStore.shared.downloadRegistry()
        let registryAlbumTitles = Set(registry.compactMap { d -> String? in
            guard (d["kind"] as? String) == "album" else { return nil }
            return (d["title"] as? String) ?? ""
        }.filter { !$0.isEmpty })
        var albums = V1LibraryData.albumEntries(from: V1LibraryData.allSongs())
            .filter { $0.downloaded || registryAlbumTitles.contains($0.title) }
        albums.sort { $0.addedAt > $1.addedAt }
        recentAlbums = Array(albums.prefix(6))
    }
}

extension V1LibraryDownloadsController: UITableViewDataSource, UITableViewDelegate {
    func numberOfSections(in tableView: UITableView) -> Int { recentAlbums.isEmpty ? 1 : 2 }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? categories.count : 1
    }
    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        indexPath.section == 0 ? 52 : 214
    }
    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 1 ? "最近下载" : nil
    }
    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        section == 1 ? 38 : 0
    }
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard section == 1 else { return nil }
        let l = UILabel()
        l.text = "最近下载"
        l.font = .systemFont(ofSize: 22, weight: .bold)
        l.textColor = .label
        l.frame = CGRect(x: 20, y: 6, width: 200, height: 28)
        let box = UIView()
        box.addSubview(l)
        return box
    }
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if indexPath.section == 1 {
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            cell.backgroundColor = .clear
            cell.contentView.subviews.forEach { $0.removeFromSuperview() }
            cell.contentView.addSubview(recentAlbumRow(width: tableView.bounds.width))
            return cell
        }
        let category = categories[indexPath.row]
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.backgroundColor = .clear
        cell.accessoryType = .disclosureIndicator
        let icon = UIImageView(image: UIImage(systemName: category.icon,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .regular)))
        icon.tintColor = .label
        icon.contentMode = .center
        icon.frame = CGRect(x: 16, y: 12, width: 28, height: 28)
        cell.contentView.addSubview(icon)
        let label = UILabel()
        label.text = category.title
        label.font = .systemFont(ofSize: 17)
        label.textColor = .label
        label.frame = CGRect(x: 60, y: 0, width: tableView.bounds.width - 100, height: 52)
        cell.contentView.addSubview(label)
        return cell
    }
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 0 else { return }
        let vc: UIViewController
        switch indexPath.row {
        case 0: vc = V1LibraryPlaylistsController(downloadOnly: true)
        case 1: vc = V1LibraryArtistsController(downloadedOnly: true)
        case 2: vc = V1LibraryAlbumsController(downloadedOnly: true)
        default: vc = V1LibrarySongsController(downloadedOnly: true)
        }
        // 分类行：普通切入
        V1NativeZoom.push(vc, on: navigationController, source: nil)
    }

    private func recentAlbumRow(width: CGFloat) -> UIView {
        let row = UIScrollView(frame: CGRect(x: 0, y: 0, width: width, height: 214))
        row.showsHorizontalScrollIndicator = false
        row.contentInset = UIEdgeInsets(top: 0, left: 20, bottom: 0, right: 20)
        var x: CGFloat = 0
        let side: CGFloat = 140
        for album in recentAlbums {
            let card = UIControl(frame: CGRect(x: x, y: 0, width: side, height: 202))
            let cover = UIImageView(frame: CGRect(x: 0, y: 0, width: side, height: side))
            cover.contentMode = .scaleAspectFill
            cover.clipsToBounds = true
            cover.layer.cornerRadius = 8
            cover.layer.cornerCurve = .continuous
            let ph = UIImageView()
            ph.contentMode = .center
            ph.tintColor = .tertiaryLabel
            ph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 30, weight: .regular)
            ph.frame = cover.bounds
            card.addSubview(cover)
            card.addSubview(ph)
            V1ArtworkBinder.bind(V1Artwork.resolve(album.cover, placeholder: .album),
                                 imageView: cover, placeholder: ph, placeholderKind: .album,
                                 pixels: Int(side * UIScreen.main.scale))
            let t = UILabel(frame: CGRect(x: 0, y: side + 6, width: side, height: 18))
            t.text = album.title
            t.font = .systemFont(ofSize: 13, weight: .medium)
            t.textColor = .label
            t.lineBreakMode = .byTruncatingTail
            let sub = UILabel(frame: CGRect(x: 0, y: side + 25, width: side, height: 17))
            sub.text = album.artist
            sub.font = .systemFont(ofSize: 12)
            sub.textColor = .secondaryLabel
            sub.lineBreakMode = .byTruncatingTail
            card.addSubview(t)
            card.addSubview(sub)
            card.addAction(UIAction { [weak self, weak cover] _ in
                guard let self else { return }
                var item = ShelfItem()
                item.kind = .album
                item.id = "lib:album:\(album.title)|\(album.artist)"
                item.title = album.title
                item.subtitle = album.artist
                item.artwork = album.cover
                let vc = V1PlaylistDetailController(item: item, tracks: album.songs)
                if let cover {
                    vc.presetCover = cover.image
                    V1NativeZoom.attach(to: vc, source: { [weak cover] in cover })
                }
                self.navigationController?.pushViewController(vc, animated: true)
            }, for: .touchUpInside)
            row.addSubview(card)
            x += side + 14
        }
        row.contentSize = CGSize(width: max(0, x - 14), height: 214)
        return row
    }
}

#endif
