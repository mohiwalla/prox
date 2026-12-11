import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let popover = NSPopover()
    private var observation: AnyCancellable?
    let model = Accounts(Dashboard(base: UserDefaults.standard.string(forKey: "DashboardURL")
        .flatMap { URL(string: $0) } ?? URL(string: "http://127.0.0.1:8318/dashboard")!))

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = item.button else { return }
        button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "Prox accounts")
        button.toolTip = "Prox · Account usage"
        observation = model.$snapshot.combineLatest(model.$period, model.$message)
            .sink { [weak button] snapshot, period, message in
                guard let snapshot else {
                    button?.toolTip = message ?? "Prox · Loading accounts…"
                    return
                }
                let rows = snapshot.accounts.map { account in
                    let values = account.windows.filter { $0.range == period }.map { limit in
                        let title = limit.title.isEmpty ? "" : limit.title + " "
                        return title + (limit.remaining / 100).formatted(.percent) + (account.stale(limit) ? " (stale)" : "")
                    }
                    return account.identity + (account.disabled ? " (paused)" : "") + "  " +
                        (values.isEmpty ? "—" : values.joined(separator: ", "))
                }
                button?.toolTip = ([message ?? "Prox · \(period.rawValue) remaining"] + rows).joined(separator: "\n")
            }
        button.target = self
        button.action = #selector(toggle)
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 390, height: 580)
        popover.contentViewController = NSHostingController(rootView: AccountsView(model: model))
        model.refresh()
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { self.model.refresh() }
            }
        }
    }

    @objc func toggle() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            model.refresh()
            popover.contentSize = NSSize(width: 390, height: 580)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
