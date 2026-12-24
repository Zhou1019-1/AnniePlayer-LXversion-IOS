// 安妮播放器 · 灵动岛 / 锁屏实时活动
//
// 复刻 Apple Music 的形态：
//   · 灵动岛紧凑态：左边唱片图标，右边播放/暂停；点整块回到 App
//   · 灵动岛展开态：封面 + 歌名 + 歌手 + 进度条 + 控制
//   · 锁屏：一条卡片，同样信息
//
// 说明：封面图目前用 App 内绘制的唱片图形（跨进程读真实封面需要 App Group，
//       免费开发者账号不支持 App Group，所以先不贴真封面）。
import WidgetKit
import SwiftUI
import ActivityKit

@main
struct AnnieWidgetBundle: WidgetBundle {
    var body: some Widget {
        AnnieLiveActivity()
    }
}

@available(iOS 16.2, *)
struct AnnieLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AnnieActivityAttributes.self) { context in
            // 锁屏 / 通知中心
            HStack(spacing: 12) {
                AnnieDisc()
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(context.state.artist).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                HStack(spacing: 16) {
                    Link(destination: URL(string: "annie://prev")!) {
                        Image(systemName: "backward.fill").font(.system(size: 16))
                    }
                    Link(destination: URL(string: "annie://toggle")!) {
                        Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 22))
                    }
                    Link(destination: URL(string: "annie://next")!) {
                        Image(systemName: "forward.fill").font(.system(size: 16))
                    }
                }
            }
            .padding(14)
            .activityBackgroundTint(Color.black.opacity(0.55))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    AnnieDisc().frame(width: 52, height: 52)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Text(context.state.artist).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 14) {
                        Link(destination: URL(string: "annie://prev")!) {
                            Image(systemName: "backward.fill").font(.system(size: 16))
                        }
                        Link(destination: URL(string: "annie://toggle")!) {
                            Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 20))
                        }
                        Link(destination: URL(string: "annie://next")!) {
                            Image(systemName: "forward.fill").font(.system(size: 16))
                        }
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ProgressView(value: context.state.duration > 0
                                 ? min(1, max(0, context.state.position / context.state.duration)) : 0)
                        .tint(.pink)
                        .padding(.top, 2)
                }
            } compactLeading: {
                AnnieDisc().frame(width: 22, height: 22)
            } compactTrailing: {
                Link(destination: URL(string: "annie://toggle")!) {
                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14))
                }
            } minimal: {
                Link(destination: URL(string: "annie://toggle")!) {
                    Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14))
                }
            }
            .keylineTint(.pink)
        }
    }
}

/// 唱片图形（没有真封面时的替代方案）
struct AnnieDisc: View {
    var body: some View {
        ZStack {
            Circle().fill(Color(white: 0.12))
            Circle().strokeBorder(Color(white: 0.22), lineWidth: 1).padding(3)
            Circle().fill(Color(white: 0.85)).frame(width: 12, height: 12)
            Circle().fill(Color(white: 0.12)).frame(width: 4, height: 4)
        }
    }
}
