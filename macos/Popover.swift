import SwiftUI

@MainActor
final class Accounts: ObservableObject {
    let dashboard: Dashboard
    @Published var snapshot: Snapshot?
    @Published var period: Period = .week
    @Published private(set) var busy = false
    @Published var message: String?
    @Published var lastRead: Date?
    @Published var reloads = 0
    private var pending: [String: Bool] = [:]
    private var confirmed: Snapshot?

    init(_ dashboard: Dashboard) { self.dashboard = dashboard }

    // Keep the latest intent visible while older writes and reads finish.
    private func display() {
        guard let confirmed else { return }
        let priority = ["codex": 0, "claude": 1, "antigravity": 2]
        var rows = confirmed.accounts.sorted {
            priority[$0.provider, default: 3] < priority[$1.provider, default: 3]
        }
        for index in rows.indices {
            if let enabled = pending[rows[index].id] {
                rows[index].disabled = !enabled
            }
        }
        snapshot = Snapshot(accounts: rows, error: confirmed.error)
    }

    func setEnabled(_ enabled: Bool, id: String) {
        pending[id] = enabled
        display()
        refresh()
    }

    func refresh() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            repeat {
                let changes = pending
                // A lost POST response can still mean success. Verify against the next snapshot.
                for (id, enabled) in changes {
                    try? await dashboard.setEnabled(enabled, id: id)
                }
                do {
                    let result = try await dashboard.snapshot()
                    confirmed = result
                    lastRead = .now
                    if !result.periods.contains(period) { period = .week }
                    if result.error?.isEmpty == false {
                        message = "Proxy unavailable. Showing last known usage."
                    } else if changes.contains(where: { id, enabled in
                        result.accounts.first { $0.id == id }?.disabled != !enabled
                    }) {
                        message = "Couldn’t confirm the change. Check the switch and retry."
                    } else {
                        message = nil
                    }
                } catch {
                    lastRead = nil
                    message = changes.isEmpty ? "Can’t update accounts. Check Tailscale and retry." :
                        "Change unconfirmed. Refresh to check account status."
                }
                for (id, enabled) in changes where pending[id] == enabled {
                    pending.removeValue(forKey: id)
                }
                display()
            } while !pending.isEmpty
        }
    }
}

struct QuotaRow: View {
    let account: Account
    let limit: Limit

    private var providerColor: Color {
        switch account.provider {
        case "codex": .primary
        case "claude": Color(red: 217/255, green: 119/255, blue: 87/255)
        case "antigravity": Color(red: 49/255, green: 134/255, blue: 1)
        default: .secondary
        }
    }

    var body: some View {
        let stale = account.stale(limit)
        HStack(spacing: 8) {
            if !limit.title.isEmpty {
                Text(limit.title).lineLimit(1).help(limit.label)
            }
            GeometryReader { geometry in
                Capsule().fill(.secondary.opacity(0.22))
                    .overlay(alignment: .leading) {
                        Capsule().fill(providerColor)
                            .frame(width: geometry.size.width * min(100, max(0, limit.remaining)) / 100)
                    }
            }
            .frame(minWidth: 40, maxWidth: .infinity, minHeight: 4, maxHeight: 4)
            .accessibilityElement()
            .accessibilityLabel("Remaining")
            .accessibilityValue((limit.remaining / 100).formatted(.percent))
            Text(limit.remaining / 100, format: .percent.precision(.fractionLength(0...1)))
                .fontWeight(.semibold).fixedSize()
            if stale {
                Text("Stale").foregroundStyle(.secondary)
            } else if let reset = limit.resetAt {
                let date = Date(timeIntervalSince1970: reset)
                Text(date, style: .relative)
                    .foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    .help("Resets \(date.formatted())")
                    .accessibilityLabel("Resets \(date.formatted())")
            }
        }
        .font(.caption).monospacedDigit()
    }
}

struct AccountsView: View {
    // CoreSVG misrenders the Codex cutouts and Antigravity mask. Use raster exports for those marks.
    private static let marks = Dictionary(uniqueKeysWithValues:
        ["prox", "codex", "claude", "antigravity"].compactMap { name -> (String, NSImage)? in
            guard let url = Bundle.main.url(forResource: name, withExtension: ["antigravity", "codex"].contains(name) ? "png" : "svg"),
                  let image = NSImage(contentsOf: url) else { return nil }
            image.isTemplate = name == "codex"
            return (name, image)
        })

    private let inset: CGFloat = 16
    @ObservedObject var model: Accounts
    let openAccounts: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                if let mark = Self.marks["prox"] {
                    Image(nsImage: mark).resizable().frame(width: 26, height: 26).accessibilityHidden(true)
                }
                Text("prox").font(.system(size: 16, weight: .semibold))
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.4)) { model.reloads += 1 }
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13))
                        // Center the circular stroke, excluding the arrowhead above it.
                        .offset(y: -1.5)
                        .frame(width: 24, height: 24)
                        .rotationEffect(.degrees(Double(model.reloads) * 360))
                        .contentShape(Rectangle())
                }.help("Reload accounts").keyboardShortcut("r")
                Button(action: openAccounts) {
                    Image(systemName: "arrow.up.right.square")
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.accessibilityLabel("Open Accounts").help("Open Accounts in browser")
                Button { NSApp.terminate(nil) } label: {
                    Image(systemName: "power")
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.accessibilityLabel("Quit prox").help("Quit prox (⌘Q)")
            }.buttonStyle(.plain)
            Picker("Quota period", selection: $model.period) {
                ForEach(model.snapshot?.periods ?? [.five, .week], id: \.self) {
                    Text($0.rawValue).tag($0)
                }
            }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: .infinity)
            if let message = model.message {
                Text(message).font(.callout).foregroundStyle(.orange)
            }
            if let snapshot = model.snapshot, !snapshot.accounts.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(snapshot.accounts) { account in
                            accountRow(account)
                            if account.id != snapshot.accounts.last?.id { Divider() }
                        }
                    }
                }
                .contentMargins(.horizontal, inset, for: .scrollContent)
                .padding(.horizontal, -inset)
            } else if model.busy {
                ProgressView().controlSize(.small)
            } else if model.message == nil {
                Text("No accounts").foregroundStyle(.secondary)
            }
        }
        .padding(inset).frame(width: 390)
        .frame(height: 580, alignment: .top)
    }

    func accountRow(_ account: Account) -> some View {
        let limits = account.visibleWindows.filter { $0.range == model.period }
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                if let mark = Self.marks[account.provider] {
                    Image(nsImage: mark).resizable().scaledToFit()
                        .frame(width: 19, height: 19).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.identity).fontWeight(.medium).lineLimit(1)
                        .truncationMode(.middle).help(account.identity)
                    Text([account.provider.capitalized, account.plan, account.status]
                        .compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary).font(.caption)
                }
                Spacer()
                Toggle("Use \(account.identity) for requests", isOn: Binding(
                    get: { !account.disabled },
                    set: { model.setEnabled($0, id: account.id) }
                )).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(model.lastRead == nil || model.snapshot?.error?.isEmpty == false)
                    .help(account.disabled ? "Resume routing" : "Pause routing")
            }
            if limits.isEmpty {
                Text(account.visibleWindows.isEmpty ? "Quota unavailable" : "No \(model.period.rawValue.lowercased()) limit reported")
                    .foregroundStyle(.secondary).font(.caption)
            }
            ForEach(limits.indices, id: \.self) { index in
                QuotaRow(account: account, limit: limits[index])
            }
        }.padding(.vertical, 10)
    }
}
