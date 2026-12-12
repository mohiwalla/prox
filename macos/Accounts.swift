import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum Period: String, CaseIterable {
    case five = "5h", week = "Weekly", month = "Monthly"
}

struct Limit: Decodable {
    let label: String
    let group: String?
    let remaining: Double
    let resetAt: Double?
    let period: Double?

    var range: Period? {
        switch period {
        case 18000: return .five
        case 604800: return .week
        case let seconds? where (28 * 86400 ... 31 * 86400).contains(seconds): return .month
        default: return label.localizedCaseInsensitiveContains("monthly") ? .month : nil
        }
    }

    var title: String {
        label.components(separatedBy: " · ").filter {
            !["5-hour limit", "Weekly limit", "Weekly", "Monthly limit", "Monthly", "Gemini"].contains($0)
        }.joined(separator: " · ")
    }
}

struct Account: Decodable, Identifiable {
    let id, provider, email, name, plan: String
    var disabled: Bool
    let requiresSignIn, unavailable: Bool
    let windows: [Limit]
    let quotaAt: Double?
    let quotaError: String?
    let cooldownUntil: Double?

    var visibleWindows: [Limit] {
        guard provider == "antigravity" else { return windows }
        return windows.filter { ($0.group ?? $0.label).localizedCaseInsensitiveContains("Gemini") }
    }

    var identity: String { email.isEmpty ? name : email }
    var status: String? {
        if disabled { return "Paused" }
        if requiresSignIn { return "Sign in required" }
        if (cooldownUntil ?? 0) > Date.now.timeIntervalSince1970 { return "Cooling down" }
        return unavailable ? "Unavailable" : nil
    }

    func stale(_ limit: Limit, now: Double = Date.now.timeIntervalSince1970) -> Bool {
        guard let quotaAt, quotaError?.isEmpty != false, now - quotaAt <= 900 else { return true }
        guard let reset = limit.resetAt else { return false }
        return reset <= now && quotaAt < reset
    }
}

struct Snapshot: Decodable {
    let accounts: [Account]
    let error: String?

    var orderedAccounts: [Account] {
        let priority = ["codex": 0, "claude": 1, "antigravity": 2]
        return accounts.sorted {
            priority[$0.provider, default: 3] < priority[$1.provider, default: 3]
        }
    }

    var periods: [Period] {
        accounts.contains { $0.visibleWindows.contains { $0.range == .month } }
            ? Period.allCases : [.five, .week]
    }
}

struct Dashboard {
    let base: URL
    var session: URLSession = .shared

    func snapshot() async throws -> Snapshot {
        let url = base.appending(path: "api/snapshot").appending(queryItems: [.init(name: "hours", value: "1")])
        let data = try await send(URLRequest(url: url))
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Snapshot.self, from: data)
    }

    func setEnabled(_ enabled: Bool, id: String) async throws {
        struct Change: Encodable {
            let id: String
            let disabled: Bool
        }
        var request = URLRequest(url: base.appending(path: "api/account/status"))
        request.httpMethod = "POST"
        request.setValue("1", forHTTPHeaderField: "X-Dashboard-Request")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Change(id: id, disabled: !enabled))
        _ = try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return data
    }
}
