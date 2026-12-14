import Foundation

struct WidgetData {
    private(set) var date: Date
    let checkedAt: Date
    let accounts: [Account]
    let periods: [Period]
    let overflow: Int
    let message: String?

    init(snapshot: Snapshot?, date: Date = .now) {
        self.date = date
        checkedAt = date
        let rows = snapshot?.orderedAccounts ?? []
        accounts = Array(rows.prefix(10))
        overflow = rows.count - accounts.count
        periods = snapshot?.periods ?? [.five, .week]
        if snapshot == nil || snapshot?.error?.isEmpty == false {
            message = "Dashboard unavailable"
        } else if rows.isEmpty {
            message = "No accounts"
        } else {
            message = nil
        }
    }

    // Expire readings even when WidgetKit defers the next network request.
    var timeline: [WidgetData] {
        var deadlines = Set<Date>()
        for account in accounts {
            guard let measured = account.quotaAt else { continue }
            for period in periods {
                guard let limit = account.visibleWindows.first(where: { $0.range == period }),
                      !account.stale(limit, now: date.timeIntervalSince1970) else { continue }
                let expiry = measured + 901
                let reset = limit.resetAt.flatMap { $0 > measured ? $0 : nil }
                deadlines.insert(Date(timeIntervalSince1970: min(expiry, reset ?? expiry)))
            }
        }
        return [self] + deadlines.sorted().map { deadline in
            var entry = self
            entry.date = deadline
            return entry
        }
    }

    func remaining(_ account: Account, _ period: Period) -> Double? {
        guard let limit = account.visibleWindows.first(where: { $0.range == period }),
              !account.stale(limit, now: date.timeIntervalSince1970) else { return nil }
        return limit.remaining
    }

    static func dashboardURL(_ value: String?) -> URL? {
        guard let value, let url = URL(string: value), let host = url.host,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1"].contains(host))
        else { return nil }
        return url
    }

    static var sample: WidgetData {
        let date = Date.now
        let accounts = ["Alex", "Sam", "Jamie", "Jordan", "Robin", "Casey", "Riley", "Taylor", "Avery", "Morgan"]
            .enumerated().map { index, name in
                let provider = index < 3 ? "codex" : index < 6 ? "claude" : "antigravity"
                let group = provider == "antigravity" ? "Gemini" : nil
                let limits = [
                    Limit(label: "5-hour limit", group: group, remaining: Double(96 - index * 6), resetAt: nil, period: 18000),
                    Limit(label: "Weekly limit", group: group, remaining: Double(81 - index * 7), resetAt: nil, period: 604800)
                ]
                return Account(id: name, provider: provider, email: name.lowercased() + "@example.com",
                               name: name, plan: "", disabled: index == 1, requiresSignIn: false,
                               unavailable: false, windows: limits, quotaAt: date.timeIntervalSince1970,
                               quotaError: nil, cooldownUntil: nil)
            }
        return WidgetData(snapshot: Snapshot(accounts: accounts, error: nil), date: date)
    }
}
