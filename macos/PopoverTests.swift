import AppKit

// Exercise the same status item and event dispatch as the installed app.
@MainActor
func checkPopover(_ delegate: AppDelegate) async {
    let popover = delegate.popover
    func waitFor(_ name: String, _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for \(name)")
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func send(_ key: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: NSApp.keyWindow!.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
        NSApp.sendEvent(event)
    }

    await waitFor("launch") { delegate.item.button?.target === delegate }
    precondition(delegate.item.behavior.contains(.removalAllowed))
    delegate.item.isVisible = false
    var opened: [URL] = []
    delegate.openPage = { opened.append($0) }
    delegate.application(NSApp, open: [URL(string: "prox-accounts://other")!])
    precondition(opened.isEmpty)
    delegate.application(NSApp, open: [URL(string: "prox-accounts://show")!])
    precondition(opened == [delegate.model.dashboard.base.appending(path: "accounts")])
    precondition(!popover.isShown && !delegate.item.isVisible)
    _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
    await waitFor("restore") { delegate.item.isVisible && delegate.item.button?.window?.isVisible == true }
    if CommandLine.arguments.contains("--check-widget") {
        print("Widget opened Accounts without a popover and reopening restored the menu bar item")
        exit(0)
    }
    try? await Task.sleep(for: .milliseconds(500))
    for action in ["Escape", "deactivation", "status item", "quit"] {
        precondition(popover.animates)
        delegate.item.button!.performClick(nil)
        await waitFor("focus") {
            popover.isShown && NSApp.isActive && popover.contentViewController?.view.window?.isKeyWindow == true
        }
        try? await Task.sleep(for: .milliseconds(400))
        NSLog("Testing \(action)")
        switch action {
        case "Escape": send("\u{1b}", code: 53)
        case "deactivation": NSApp.deactivate()
        case "status item": delegate.item.button!.performClick(nil)
        default:
            send("q", code: 12, modifiers: [.command])
            try? await Task.sleep(for: .seconds(1))
            fatalError("Command-Q did not terminate the app")
        }
        await waitFor("dismissal") { !popover.isShown }
    }
}
