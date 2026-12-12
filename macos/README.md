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

The menu bar app reads the dashboard snapshot every 30 seconds and on open.
Reloading reads cached quotas without triggering new provider requests.

## Desktop and Notification Center

After installation, right-click the desktop and choose **Edit Widgets**, or
open Notification Center and click **Edit Widgets**. Search for **prox** and
drag a widget to either location. Click it to open the accounts popover.

The medium size shows weekly balances. The large size adds the five-hour
column and a monthly column when applicable. Both show up to ten accounts,
including paused ones. A dash means the limit is unavailable or out of date.
The gallery uses sample accounts. The installed widget shows the part of
each email before the @ sign, so consider who can see your desktop.

The widget reads the same dashboard independently. The installer copies
the dashboard root URL into the signed extension. Use HTTPS or a loopback
address without credentials or query parameters. Reinstall to change it.
WidgetKit schedules updates. The widget requests a refresh after 15 minutes
and displays the last check time. macOS can defer the refresh.

## Verification

Run the offline checks from this directory:

```sh
swiftc -swift-version 6 Accounts.swift Brand.swift Popover.swift Tests.swift -o /tmp/prox-tests
/tmp/prox-tests
swiftc -swift-version 6 Accounts.swift WidgetData.swift WidgetTests.swift -o /tmp/prox-widget-tests
/tmp/prox-widget-tests
```

To check the native interactions in a signed-in Mac desktop session, run:

```sh
swiftc -swift-version 6 -D POPOVER_TEST Accounts.swift Brand.swift Popover.swift main.swift PopoverTests.swift -o /tmp/prox-popover-test
/tmp/prox-popover-test
```

This opens a separate test popover, checks focus and dismissal, and sends
⌘Q to the test app. It does not change live routing.
