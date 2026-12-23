import SwiftUI
import WidgetKit

/// Home-screen widget: one tap opens Coda and starts 聚合漫游
/// (cross-platform aggregate roaming). It deliberately needs no
/// App Group / shared data, so it keeps working when the app is
/// re-signed for sideloading, where group entitlements are often
/// stripped.
struct CodaWidgetEntry: TimelineEntry {
    let date: Date
}

struct CodaWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> CodaWidgetEntry {
        CodaWidgetEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (CodaWidgetEntry) -> Void) {
        completion(CodaWidgetEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CodaWidgetEntry>) -> Void) {
        // Static shortcut widget: nothing to refresh.
        completion(Timeline(entries: [CodaWidgetEntry(date: Date())], policy: .never))
    }
}

struct CodaWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.title3)
            case .accessoryRectangular:
                HStack(spacing: 6) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                    VStack(alignment: .leading, spacing: 1) {
                        Text("聚合漫游").font(.headline)
                        Text("点开就听").font(.caption2)
                    }
                }
            case .systemMedium:
                HStack(spacing: 14) {
                    iconBadge(size: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("聚合漫游")
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                        Text("各平台推荐混着播，点开就听")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "play.circle.fill")
                        .font(.title)
                        .foregroundStyle(.white)
                }
                .padding(16)
            default: // systemSmall
                VStack(alignment: .leading, spacing: 8) {
                    iconBadge(size: 40)
                    Spacer(minLength: 0)
                    Text("聚合漫游")
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text("点开就听")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .padding(14)
            }
        }
        .widgetURL(URL(string: "coda://aggregate-roaming"))
        .modifier(WidgetBackground())
    }

    private func iconBadge(size: CGFloat) -> some View {
        ZStack {
            Circle().fill(.white.opacity(0.22))
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: size * 0.42, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}

struct CodaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CodaRoamingWidget", provider: CodaWidgetProvider()) { _ in
            CodaWidgetView()
        }
        .configurationDisplayName("Coda 聚合漫游")
        .description("点一下打开 Coda 并开始聚合漫游，各平台推荐混着播。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

/// containerBackground is iOS 17+; the deployment target is 16.
private struct WidgetBackground: ViewModifier {
    private var gradient: LinearGradient {
        LinearGradient(
            colors: [Color(red: 0.85, green: 0.15, blue: 0.25),
                     Color(red: 0.45, green: 0.15, blue: 0.65)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(for: .widget) { gradient }
        } else {
            content.background(gradient)
        }
    }
}

@main
struct CodaWidgetBundle: WidgetBundle {
    var body: some Widget {
        CodaWidget()
    }
}
