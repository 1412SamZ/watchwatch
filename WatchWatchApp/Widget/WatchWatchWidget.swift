import SwiftUI
import WidgetKit
#if canImport(WatchWatchCore)
import WatchWatchCore
#endif

struct WatchWatchTimelineEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct WatchWatchTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchWatchTimelineEntry {
        WatchWatchTimelineEntry(date: Date(), snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchWatchTimelineEntry) -> Void) {
        let snap = context.isPreview ? previewSnapshot : WidgetSnapshotStore.load()
        completion(WatchWatchTimelineEntry(date: Date(), snapshot: snap))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchWatchTimelineEntry>) -> Void) {
        let snap = WidgetSnapshotStore.load()
        let entry = WatchWatchTimelineEntry(date: Date(), snapshot: snap)
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }

    private var previewSnapshot: WidgetSnapshot {
        WidgetSnapshot(
            updatedMs: Int64(Date().timeIntervalSince1970 * 1000),
            runningCount: 2,
            requiresActionCount: 1,
            idleCount: 1,
            primaryTitle: "WatchWatch",
            primaryState: .requiresAction,
            machineName: "Mac",
            isPlaceholder: false
        )
    }
}

struct WatchWatchComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: WatchWatchTimelineEntry

    private var snap: WidgetSnapshot { entry.snapshot }
    private var isAlert: Bool { snap.requiresActionCount > 0 }
    private var accentColor: Color {
        if isAlert { return Color(red: 1.0, green: 0.84, blue: 0.27) }
        if snap.runningCount > 0 { return Color(red: 0.34, green: 0.93, blue: 0.46) }
        return Color(red: 0.65, green: 0.68, blue: 0.82)
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            circularView
        case .accessoryCorner:
            cornerView
        case .accessoryInline:
            inlineView
        default:
            rectangularView
        }
    }

    private var circularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: isAlert ? "exclamationmark.triangle.fill" : (snap.runningCount > 0 ? "laptopcomputer" : "moon.zzz.fill"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(accentColor)
                Text(snap.isPlaceholder ? "—" : "\(snap.totalActiveCount)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .widgetAccentable()
            }
        }
        .containerBackground(.black, for: .widget)
    }

    private var cornerView: some View {
        Text(snap.isPlaceholder ? "WW" : (isAlert ? "!\(snap.requiresActionCount)" : "\(snap.runningCount)"))
            .font(.system(size: 16, weight: .bold, design: .monospaced))
            .widgetAccentable()
            .widgetLabel {
                Text(snap.isPlaceholder ? "办公室" : (isAlert ? "待确认" : "干活中"))
            }
            .containerBackground(.black, for: .widget)
    }

    private var inlineView: some View {
        if snap.isPlaceholder {
            Label("办公室就绪", systemImage: "laptopcomputer")
        } else if isAlert {
            Label("待确认 \(snap.requiresActionCount) · 干活 \(snap.runningCount)", systemImage: "exclamationmark.triangle.fill")
        } else {
            Label("干活 \(snap.runningCount) · 打盹 \(snap.idleCount)", systemImage: "circle.fill")
        }
    }

    private var rectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle()
                    .fill(accentColor)
                    .frame(width: 6, height: 6)
                Text(snap.isPlaceholder ? "WatchWatch 办公室" : snap.primaryTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            if snap.isPlaceholder {
                Text("点开查看像素小人状态")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                HStack(spacing: 8) {
                    Text("!\(snap.requiresActionCount)")
                        .foregroundStyle(isAlert ? Color(red: 1.0, green: 0.84, blue: 0.27) : .secondary)
                    Text("●\(snap.runningCount)")
                        .foregroundStyle(snap.runningCount > 0 ? Color(red: 0.34, green: 0.93, blue: 0.46) : .secondary)
                    Text("z\(snap.idleCount)")
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
            }
            Text(snap.isPlaceholder ? "等待实时快照共享" : (snap.isStale() ? "缓存 · \(snap.machineName)" : snap.machineName))
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .containerBackground(.black, for: .widget)
    }
}

struct WatchWatchComplication: Widget {
    let kind: String = "WatchWatchComplication"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: WatchWatchTimelineProvider()) { entry in
            WatchWatchComplicationView(entry: entry)
        }
        .configurationDisplayName("WatchWatch 办公室")
        .description("一眼查看正在干活与等待确认的 Agent。")
        .supportedFamilies([
            .accessoryCircular,
            .accessoryCorner,
            .accessoryRectangular,
            .accessoryInline,
        ])
    }
}

@main
struct WatchWatchWidgetBundle: WidgetBundle {
    var body: some Widget {
        WatchWatchComplication()
    }
}
