import SwiftUI

@MainActor
final class Accounts: ObservableObject {
    let dashboard: Dashboard
    @Published var snapshot: Snapshot?
    @Published var period: Period = .five
    @Published var busy = false
    @Published var message: String?
    @Published var lastRead: Date?

    init(_ dashboard: Dashboard) { self.dashboard = dashboard }

    func refresh(change: (id: String, enabled: Bool)? = nil) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            var failed = false
            if let change {
                do { try await dashboard.setEnabled(change.enabled, id: change.id) }
                catch { failed = true }
            }
            do {
                let result = try await dashboard.snapshot()
                snapshot = result
                lastRead = .now
                if !result.periods.contains(period) { period = .five }
                if result.error?.isEmpty == false {
                    message = "Proxy unavailable. Showing last known usage."
                } else if let change, failed || result.accounts.first(where: { $0.id == change.id })?.disabled != !change.enabled {
                    message = "Couldn’t confirm the change. Check the switch and retry."
                } else {
                    message = nil
                }
            } catch {
                lastRead = nil
                message = change == nil ? "Can’t update accounts. Check Tailscale and retry." :
                    "Change unconfirmed. Refresh to check account status."
            }
        }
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

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Accounts").font(.headline)
                if let accounts = model.snapshot?.accounts {
                    Text("\(accounts.filter { !$0.disabled }.count) of \(accounts.count) on")
                        .foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                Button { model.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }.disabled(model.busy).help("Reload accounts")
                Menu {
                    Link("Open Accounts", destination: model.dashboard.base.appending(path: "accounts"))
                    Divider()
                    Button("Quit Prox") { NSApp.terminate(nil) }.keyboardShortcut("q")
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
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
                    set: { model.refresh(change: (account.id, $0)) }
                )).labelsHidden().toggleStyle(.switch).controlSize(.small)
                    .disabled(model.busy || model.lastRead == nil || model.snapshot?.error?.isEmpty == false)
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
