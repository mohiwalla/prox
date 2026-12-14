import SwiftUI
import WidgetKit

extension WidgetData: TimelineEntry {}

struct QuotaProvider: TimelineProvider {
    func placeholder(in context: Context) -> WidgetData { .sample }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (WidgetData) -> Void) {
        if context.isPreview { completion(.sample) }
        else { Task { completion(await load()) } }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<WidgetData>) -> Void) {
        Task {
            let entry = await load()
            let interval: TimeInterval = entry.message == nil ? 900 : 300
            completion(Timeline(entries: entry.timeline, policy: .after(entry.date.addingTimeInterval(interval))))
        }
    }

    private func load() async -> WidgetData {
        let value = Bundle.main.object(forInfoDictionaryKey: "DashboardURL") as? String
        guard let base = WidgetData.dashboardURL(value) else { return WidgetData(snapshot: nil) }
        let snapshot = try? await Dashboard(base: base).snapshot()
        return WidgetData(snapshot: snapshot)
    }
}

struct QuotaWidgetView: View {
    let entry: WidgetData
    let compact: Bool

    static func contentInsets(compact: Bool, system: EdgeInsets) -> EdgeInsets {
        guard compact else { return system }
        // The last row already has space below its centered text.
        return EdgeInsets(top: 12, leading: system.leading, bottom: 8, trailing: system.trailing)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 5) {
                if let mark = Brand.marks["prox"] {
                    Image(nsImage: mark).resizable().frame(width: 18, height: 18)
                }
                Text("prox").font(.system(size: 15, weight: .semibold))
                Spacer()
                if entry.overflow > 0 { Text("+\(entry.overflow) more") }
                Text(entry.checkedAt, style: .time).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            if entry.accounts.isEmpty {
                Spacer()
                Text(entry.message ?? "No accounts").font(.callout)
                Text("Open prox").foregroundStyle(.secondary)
                Spacer()
            } else if compact {
                HStack(spacing: 10) {
                    column(entry.accounts.prefix(5))
                    if entry.accounts.count > 5 {
                        Divider()
                        column(entry.accounts.dropFirst(5))
                    }
                }
            } else {
                Grid(horizontalSpacing: entry.periods.count == 3 ? 12 : 16, verticalSpacing: 0) {
                    GridRow {
                        Color.clear.frame(height: 1).gridCellUnsizedAxes(.horizontal)
                        ForEach(entry.periods, id: \.self) { period in
                            Text(period.rawValue).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(entry.accounts) { account in
                        GridRow {
                            identity(account)
                            ForEach(entry.periods, id: \.self) { period in
                                balance(account, period)
                            }
                        }
                        .frame(maxHeight: .infinity)
                    }
                }
            }
            if !entry.accounts.isEmpty, let message = entry.message {
                Text(message).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .font(.body)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(URL(string: "prox-accounts://show"))
    }

    private func column(_ accounts: ArraySlice<Account>) -> some View {
        VStack(spacing: 0) {
            ForEach(accounts) { account in
                HStack(spacing: 8) {
                    identity(account)
                    balance(account, .week)
                }
                .frame(maxHeight: .infinity)
            }
            if accounts.count < 5 { Spacer(minLength: 0) }
        }
        .frame(maxWidth: .infinity)
    }

    private func identity(_ account: Account) -> some View {
        HStack(spacing: 5) {
            if let mark = Brand.marks[account.provider] {
                Image(nsImage: mark).renderingMode(account.disabled || mark.isTemplate ? .template : .original)
                    .resizable().scaledToFit().frame(width: 15, height: 15)
                    .accessibilityLabel(account.provider)
            }
            Text(account.identity.components(separatedBy: "@")[0])
                .lineLimit(1).minimumScaleFactor(0.92).truncationMode(.tail).privacySensitive()
                .accessibilityValue(account.disabled ? "Paused" : "")
        }
        .foregroundStyle(account.disabled ? Color.secondary : .primary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func balance(_ account: Account, _ period: Period) -> some View {
        let remaining = entry.remaining(account, period)
        return HStack(spacing: 4) {
            if !compact {
                GeometryReader { geometry in
                    Capsule().fill(.secondary.opacity(0.2))
                        .overlay(alignment: .leading) {
                            Capsule().fill(account.disabled ? Color.secondary : account.providerColor)
                                .frame(width: geometry.size.width * min(100, max(0, remaining ?? 0)) / 100)
                        }
                }
                .frame(height: 4)
            }
            Text(remaining.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) } ?? "—")
                .font(.body.monospacedDigit().weight(.medium))
                .foregroundStyle(account.disabled ? Color.secondary : compact ? account.providerColor : .primary)
                .fixedSize()
                .frame(minWidth: compact ? nil : 38, alignment: .trailing)
        }
        .frame(width: compact ? nil : entry.periods.count == 3 ? 56 : 74)
    }
}

#if !WIDGET_PREVIEW
@main
struct ProxWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "prox.quotas", provider: QuotaProvider()) { entry in
            WidgetContent(entry: entry)
        }
        .configurationDisplayName("prox")
        .description("See remaining quota for your accounts.")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

private struct WidgetContent: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetContentMargins) private var margins
    let entry: WidgetData

    var body: some View {
        let compact = family == .systemMedium
        QuotaWidgetView(entry: entry, compact: compact)
            .padding(QuotaWidgetView.contentInsets(compact: compact, system: margins))
            .containerBackground(.background, for: .widget)
    }
}
#endif
