import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let popover = NSPopover()
    private var keyMonitor: Any?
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
        popover.animates = false
        popover.contentSize = NSSize(width: 390, height: 580)
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: AccountsView(model: model) { [weak self] in
            guard let self else { return }
            popover.close()
            NSWorkspace.shared.open(model.dashboard.base.appending(path: "accounts"))
        })
        model.refresh()
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { self.model.refresh() }
            }
        }
    }

    func popoverDidShow(_ notification: Notification) {
        popover.contentViewController?.view.window?.makeKey()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53, self.popover.isShown else { return event }
            self.popover.close()
            return nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    @objc func toggle() {
        guard let button = item.button else { return }
        if popover.isShown {
            popover.close()
        } else {
            model.refresh()
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
