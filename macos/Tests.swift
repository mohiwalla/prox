import Foundation
import os

private final class Fixture: URLProtocol, @unchecked Sendable {
    static let loseResponse = OSAllocatedUnfairLock(initialState: false)
    static let reject = OSAllocatedUnfairLock(initialState: false)
    static let disabled = OSAllocatedUnfairLock(initialState: false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let body: String
        switch url.path {
        case "/dashboard/api/account/status":
            precondition(request.httpMethod == "POST")
            precondition(request.value(forHTTPHeaderField: "X-Dashboard-Request") == "1")
            struct Change: Decodable { let id: String; let disabled: Bool }
            let stream = request.httpBodyStream!
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 256)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                precondition(count >= 0)
                if count == 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            let change = try! JSONDecoder().decode(Change.self, from: data)
            precondition(change.id == "test")
            if Self.reject.withLock({ $0 }) {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            Self.disabled.withLock { $0 = change.disabled }
            if Self.loseResponse.withLock({ $0 }) {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            body = #"{"ok":true}"#
        case "/dashboard/api/snapshot":
            precondition(url.query == "hours=1")
            body = """
            {"accounts":[
              {"id":"second","provider":"claude","name":"second","email":"",
              "plan":"Test","disabled":false,"unavailable":false,"requires_sign_in":false,"windows":[]},
              {"id":"test","provider":"codex","name":"account","email":"",
              "plan":"Test","disabled":\(Self.disabled.withLock { $0 }),"unavailable":false,"requires_sign_in":false,
              "quota_at":1000,"windows":[
              {"period":18000,"label":"5-hour limit","remaining":82,"reset_at":1100},
              {"period":604800,"label":"Weekly limit","remaining":55},
              {"period":2592000,"label":"Monthly limit","remaining":40}]},
              {"id":"google","provider":"antigravity","name":"google","email":"",
              "plan":"Pro","disabled":false,"unavailable":false,"requires_sign_in":false,"windows":[
              {"period":18000,"group":"Gemini","label":"Gemini · 5-hour limit","remaining":70},
              {"period":604800,"label":"Gemini · Weekly limit","remaining":55},
              {"period":18000,"group":"Claude & GPT","label":"Claude & GPT · 5-hour limit","remaining":10},
              {"period":2592000,"group":"Claude & GPT","label":"Claude & GPT · Monthly limit","remaining":5}]},
              {"id":"first","provider":"claude","name":"first","email":"",
              "plan":"Test","disabled":false,"unavailable":false,"requires_sign_in":false,"windows":[]}]}
            """
        default: fatalError("Unexpected path")
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main
struct Tests {
    @MainActor static func main() async throws {
        for seconds in [1041, 17880, 264785] {
            let text = QuotaRow.resetText(Double(seconds))
            precondition(!text.isEmpty && text != "—" && !text.contains(","))
        }
        precondition(QuotaRow.resetText(-1) == QuotaRow.resetText(0))
        precondition(QuotaRow.resetText(21) != QuotaRow.resetText(20))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Fixture.self]
        let dashboard = Dashboard(base: URL(string: "https://example.invalid/dashboard")!,
                                  session: URLSession(configuration: config))
        let model = Accounts(dashboard)
        precondition(model.period == .week)
        model.refresh()
        while model.busy { await Task.yield() }
        let snapshot = model.snapshot!
        let account = snapshot.accounts[0]
        precondition(snapshot.periods == Period.allCases)
        precondition(snapshot.accounts.map(\.id) == ["test", "second", "first", "google"])
        let google = snapshot.accounts[3]
        precondition(google.visibleWindows.map(\.remaining) == [70, 55])
        precondition(google.visibleWindows.allSatisfy { $0.title.isEmpty })
        precondition(Snapshot(accounts: [google], error: nil).periods == [.five, .week])
        precondition(account.visibleWindows.count == 3)
        precondition(account.windows.compactMap(\.range) == Period.allCases)
        precondition(!account.stale(account.windows[0], now: 1050))
        precondition(account.stale(account.windows[0], now: 1101))
        precondition(account.stale(account.windows[1], now: 2000))
        precondition(Snapshot(accounts: [], error: nil).periods == [.five, .week])
        for enabled in [false, true] {
            model.refresh()
            model.setEnabled(enabled, id: account.id)
            precondition(model.snapshot!.accounts[0].disabled == !enabled)
            precondition(model.lastRead != nil)
            while model.busy { await Task.yield() }
            precondition(model.message == nil && model.snapshot!.accounts[0].disabled == !enabled)
        }
        model.setEnabled(false, id: account.id)
        model.setEnabled(true, id: account.id)
        while model.busy { await Task.yield() }
        precondition(!model.snapshot!.accounts[0].disabled && !Fixture.disabled.withLock { $0 })
        Fixture.reject.withLock { $0 = true }
        model.setEnabled(false, id: account.id)
        precondition(model.snapshot!.accounts[0].disabled)
        while model.busy { await Task.yield() }
        precondition(!model.snapshot!.accounts[0].disabled && model.message != nil)
        Fixture.reject.withLock { $0 = false }
        Fixture.loseResponse.withLock { $0 = true }
        model.setEnabled(false, id: account.id)
        while model.busy { await Task.yield() }
        precondition(model.snapshot!.accounts[0].disabled && model.message == nil)
        print("Quota periods, stale readings, overlapping refresh, switch reversal and rollback passed")
    }
}
