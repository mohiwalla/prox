# prox for macOS

The menu bar gauge shows remaining quota on hover. Click it to choose a period,
see reset times, or pause and resume an account for everyone using the proxy.
Monthly appears when the dashboard reports a monthly limit. Stale readings are
marked, including readings from before a reset.

On macOS 14 or later with Swift 6 command line tools, run from this directory:

```sh
./install.sh https://your-host.example/dashboard
```

Use the dashboard root without `/accounts`. The Mac must already have access to
the dashboard API through an authorized Tailscale connection. Browser cookies
are separate. The app stores only the dashboard URL in preferences. Rerun the
installer without an argument to keep that URL. By default it signs locally
and opens `~/Applications/prox.app`. Use the arrow to open Accounts in your browser.
Escape dismisses the popover. Press ⌘Q while it is open or click the power
button to quit prox.

prox starts on Weekly and registers to open at login on first launch. You can
change this under System Settings → General → Login Items & Extensions.

The app reads the existing dashboard snapshot every 30 seconds and on open.
Reloading reads cached quotas without triggering new provider requests.

Run the offline checks from this directory:

```sh
swiftc -swift-version 6 Accounts.swift Brand.swift Popover.swift Tests.swift -o /tmp/prox-tests
/tmp/prox-tests
```

To check the native interactions in a signed-in Mac desktop session, run:

```sh
swiftc -swift-version 6 -D POPOVER_TEST Accounts.swift Brand.swift Popover.swift main.swift PopoverTests.swift -o /tmp/prox-popover-test
/tmp/prox-popover-test
```

This opens a separate test popover, checks focus and dismissal, and sends
⌘Q to the test app. It does not change live routing.
