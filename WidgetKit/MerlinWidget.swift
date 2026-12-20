import SwiftUI
import WidgetKit

// 靠齐1 桌面小组件（最小版）：只读主 App 经 App Group 同步的三键
// （HistoryStore.syncWidgetSummary 写入），扩展内不读历史文件/不联网。
// widget.continueProgress 为 0...1 分数；-1 表示主 App 无总时长、进度未知。
private enum WidgetShared {
    static let suiteName = "group.com.merlin.player"
    static let titleKey = "widget.continueTitle"
    static let progressKey = "widget.continueProgress"
    static let watchCountKey = "widget.watchCount"
}

struct MerlinWidgetEntry: TimelineEntry {
    let date: Date
    let title: String?
    let progress: Double
    let watchCount: Int

    static func current(date: Date = Date()) -> MerlinWidgetEntry {
        let defaults = UserDefaults(suiteName: WidgetShared.suiteName)
        let rawTitle = defaults?.string(forKey: WidgetShared.titleKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return MerlinWidgetEntry(
            date: date,
            title: (rawTitle?.isEmpty == false) ? rawTitle : nil,
            progress: defaults?.double(forKey: WidgetShared.progressKey) ?? -1,
            watchCount: max(0, defaults?.integer(forKey: WidgetShared.watchCountKey) ?? 0))
    }

    static let placeholder = MerlinWidgetEntry(
        date: Date(), title: "继续观看", progress: 0.4, watchCount: 0)
}

struct MerlinWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> MerlinWidgetEntry {
        .placeholder
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (MerlinWidgetEntry) -> Void) {
        completion(context.isPreview ? .placeholder : .current())
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<MerlinWidgetEntry>) -> Void) {
        let now = Date()
        // 主 App 写三键后会 reloadAllTimelines；此处每小时兜底刷新一次，
        // 防主 App 久未打开时小组件停在旧数据。
        let next = Calendar.current.date(byAdding: .hour, value: 1, to: now)
            ?? now.addingTimeInterval(3600)
        completion(Timeline(entries: [.current(date: now)], policy: .after(next)))
    }
}

struct MerlinWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: MerlinWidgetEntry

    var body: some View {
        VStack(alignment: .leading, spacing: family == .systemMedium ? 8 : 6) {
            Label("继续观看", systemImage: "play.circle.fill")
                .font(.caption.bold())
                .foregroundStyle(.secondary)
            if let title = entry.title {
                Text(title)
                    .font(family == .systemMedium ? .headline : .subheadline.bold())
                    .lineLimit(family == .systemMedium ? 2 : 3)
                if entry.progress >= 0 {
                    ProgressView(value: min(1, max(0, entry.progress)))
                    Text("已看 \(Int((min(1, max(0, entry.progress)) * 100).rounded()))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("暂无继续观看")
                    .font(.subheadline.bold())
                Text("打开 MerlinPlayer 开始观看")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Label("待看 \(entry.watchCount) 部", systemImage: "bookmark.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(.fill.tertiary, for: .widget)
    }
}

@main
struct MerlinWidget: Widget {
    let kind = "MerlinWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: MerlinWidgetProvider()) { entry in
            MerlinWidgetView(entry: entry)
        }
        .configurationDisplayName("继续观看")
        .description("显示最近观看进度与待看数量")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
