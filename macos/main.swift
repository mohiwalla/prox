import SwiftUI
import Combine
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let popover = NSPopover()
    var openPage: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private var observation: AnyCancellable?
    let model = Accounts(Dashboard(base: UserDefaults.standard.string(forKey: "DashboardURL")
        .flatMap { URL(string: $0) } ?? URL(string: "http://127.0.0.1:8318/dashboard")!))

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleIdentifier == "com.mohiwalla.prox.accounts",
           SMAppService.mainApp.status != .enabled, SMAppService.mainApp.status != .requiresApproval {
            do {
                try SMAppService.mainApp.register()
            } catch {
                NSLog("Could not enable launch at login: %@", error.localizedDescription)
            }
        }
        item.behavior = [.removalAllowed]
        guard let button = item.button else { return }
        button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.67percent", accessibilityDescription: "prox accounts")
        button.toolTip = "prox · Account usage"
        observation = model.$snapshot.combineLatest(model.$period, model.$message)
            .sink { [weak button] snapshot, period, message in
                guard let snapshot else {
                    button?.toolTip = message ?? "prox · Loading accounts…"
                    return
                }
                let rows = snapshot.accounts.map { account in
                    let values = account.visibleWindows.filter { $0.range == period }.map { limit in
                        let title = limit.title.isEmpty ? "" : limit.title + " "
                        return title + (limit.remaining / 100).formatted(.percent) + (account.stale(limit) ? " (stale)" : "")
                    }
                    return account.identity + (account.disabled ? " (paused)" : "") + "  " +
                        (values.isEmpty ? "—" : values.joined(separator: ", "))
                }
                button?.toolTip = ([message ?? "prox · \(period.rawValue) remaining"] + rows).joined(separator: "\n")
            }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting([.capsLock, .numericPad, .function])
            if event.keyCode == 53, modifiers.isEmpty {
                self.popover.close()
            } else if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "q" {
                NSApp.terminate(nil)
            } else {
                return event
            }
            return nil
        }
        button.target = self
        button.action = #selector(toggle)
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 390, height: 580)
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: AccountsView(model: model) { [weak self] in
            self?.openAccounts()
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
    }

    func applicationDidResignActive(_ notification: Notification) {
        if popover.isShown { popover.close() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(where: { $0.scheme == "prox-accounts" && $0.host == "show" }) else { return }
        openAccounts()
    }

    private func openAccounts() {
        if popover.isShown { popover.close() }
        openPage(model.dashboard.base.appending(path: "accounts"))
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        item.isVisible = true
        return false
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

if CommandLine.arguments.contains("--login-item-status") {
    print(SMAppService.mainApp.status == .enabled ? "enabled" : "not enabled")
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
#if POPOVER_TEST
Task { @MainActor in await checkPopover(delegate) }
#endif
app.run()
