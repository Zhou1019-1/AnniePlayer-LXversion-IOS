// 灵动岛 / 锁屏实时活动（Live Activity）的共享数据结构
//
// 2026-11-11：用户要求「把 AM 的灵动岛抄过来」——锁屏和灵动岛显示
// 歌名 / 歌手 / 播放状态，点一下回到 App 播放页。
//
// 这里只放数据结构（App 与 Widget 扩展都要编译这份），不含 UI。
#if os(iOS)
import Foundation
import ActivityKit

@available(iOS 16.2, *)
struct AnnieActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var title: String
        var artist: String
        var isPlaying: Bool
        var position: Double
        var duration: Double
    }
    var songKey: String       // 用来判断是不是同一首
}
#endif
