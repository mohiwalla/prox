import SwiftUI

@MainActor
final class Accounts: ObservableObject {
    let dashboard: Dashboard
    @Published var snapshot: Snapshot?
    @Published var period: Period = .five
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
        var rows = confirmed.accounts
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
                var failed = false
                for (id, enabled) in changes {
                    do { try await dashboard.setEnabled(enabled, id: id) }
                    catch { failed = true }
                }
                do {
                    let result = try await dashboard.snapshot()
                    confirmed = result
                    lastRead = .now
                    if !result.periods.contains(period) { period = .five }
                    if result.error?.isEmpty == false {
                        message = "Proxy unavailable. Showing last known usage."
                    } else if failed || changes.contains(where: { id, enabled in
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

private final class OptionsButton: NSButton {
    var openAccounts: (() -> Void)?

    @objc func showOptions() {
        let menu = NSMenu()
        let open = menu.addItem(withTitle: "Open Accounts", action: #selector(openPage), keyEquivalent: "")
        open.target = self
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Quit Prox", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        let anchor = NSPoint(x: bounds.maxX - menu.size.width, y: isFlipped ? bounds.maxY + 3 : -3)
        menu.popUp(positioning: nil, at: anchor, in: self)
    }

    @objc private func openPage() { openAccounts?() }
}

private struct Options: NSViewRepresentable {
    let openAccounts: () -> Void

    func makeNSView(context: Context) -> OptionsButton {
        let button = OptionsButton()
        button.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "Options")
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.target = button
        button.action = #selector(OptionsButton.showOptions)
        button.toolTip = "Options"
        return button
    }

    func updateNSView(_ button: OptionsButton, context: Context) {
        button.openAccounts = openAccounts
    }
}

struct QuotaRow: View {
    let account: Account
    let limit: Limit

    var body: some View {
        let stale = account.stale(limit)
        HStack(spacing: 8) {
            if !limit.title.isEmpty {
                Text(limit.title).lineLimit(1).help(limit.label)
            }
            ProgressView(value: limit.remaining, total: 100)
                .tint(stale ? Color.secondary : limit.remaining <= 10 ? .orange : .accentColor)
                .frame(minWidth: 40)
                .accessibilityLabel("Remaining")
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
    @ObservedObject var model: Accounts
    let openAccounts: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Accounts").font(.headline)
                if let accounts = model.snapshot?.accounts {
                    Text("\(accounts.filter { !$0.disabled }.count) of \(accounts.count) on")
                        .foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.4)) { model.reloads += 1 }
                    model.refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .rotationEffect(.degrees(Double(model.reloads) * 360))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.help("Reload accounts").keyboardShortcut("r")
                Options(openAccounts: openAccounts).frame(width: 24, height: 24)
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
                            Divider()
                        }
                    }.padding(.trailing, 8)
                }
                HStack {
                    Text("Remaining · Time to reset")
                    Spacer()
                    if let last = model.lastRead {
                        Text("Read \(last.formatted(date: .omitted, time: .shortened))")
                    }
                }.font(.caption).foregroundStyle(.secondary)
            } else if model.busy {
                ProgressView().controlSize(.small)
            } else if model.message == nil {
                Text("No accounts").foregroundStyle(.secondary)
            }
        }
        .padding(16).frame(width: 390)
        .frame(height: 580, alignment: .top)
    }

    func accountRow(_ account: Account) -> some View {
        let limits = account.windows.filter { $0.range == model.period }
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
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
                Text(account.windows.isEmpty ? "Quota unavailable" : "No \(model.period.rawValue.lowercased()) limit reported")
                    .foregroundStyle(.secondary).font(.caption)
            }
            ForEach(limits.indices, id: \.self) { index in
                QuotaRow(account: account, limit: limits[index])
            }
        }.padding(.vertical, 10)
    }
}
