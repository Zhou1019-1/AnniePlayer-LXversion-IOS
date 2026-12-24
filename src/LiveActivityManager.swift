// 实时活动（灵动岛 / 锁屏）驱动
//
// 2026-11-11：把播放状态推给 Widget 扩展。
//   · 开始播放时启动 Activity，切歌/暂停/进度变化时更新，停止时结束
//   · 进度每 2 秒更新一次（太频繁会耗电，系统也有频率限制）
#if os(iOS)
import Foundation
import ActivityKit

@available(iOS 16.2, *)
@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()
    private init() {}

    private var activity: Activity<AnnieActivityAttributes>?
    private var lastPush = Date.distantPast
    private var lastKey = ""

    var supported: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func update(title: String, artist: String, isPlaying: Bool,
                position: Double, duration: Double, key: String, force: Bool = false) {
        let now = Date()
        // 进度节流：同一首歌每 2 秒最多推一次；状态/歌曲变化立即推
        if !force && key == lastKey && now.timeIntervalSince(lastPush) < 2 { return }
        lastPush = now
        lastKey = key

        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let state = AnnieActivityAttributes.ContentState(
            title: title, artist: artist, isPlaying: isPlaying,
            position: position, duration: duration)

        if let activity {
            Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
        } else {
            do {
                let attrs = AnnieActivityAttributes(songKey: key)
                activity = try Activity.request(
                    attributes: attrs,
                    content: ActivityContent(state: state, staleDate: nil),
                    pushType: nil)
                fputs("[LIVE] 灵动岛已启动：\(title)\n", stderr)
            } catch {
                fputs("[LIVE] 启动失败: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        lastKey = ""
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
        fputs("[LIVE] 灵动岛已结束\n", stderr)
    }
}
#endif
