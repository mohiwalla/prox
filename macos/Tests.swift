import Foundation
import os

private final class Fixture: URLProtocol, @unchecked Sendable {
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
            Self.disabled.withLock { $0 = change.disabled }
            body = #"{"ok":true}"#
        case "/dashboard/api/snapshot":
            precondition(url.query == "hours=1")
            body = """
            {"accounts":[{"id":"test","provider":"codex","name":"account","email":"",
              "plan":"Test","disabled":\(Self.disabled.withLock { $0 }),"unavailable":false,"requires_sign_in":false,
              "quota_at":1000,"windows":[
              {"period":18000,"label":"5-hour limit","remaining":82,"reset_at":1100},
              {"period":604800,"label":"Weekly limit","remaining":55},
              {"period":2592000,"label":"Monthly limit","remaining":40}]}]}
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
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Fixture.self]
        let dashboard = Dashboard(base: URL(string: "https://example.invalid/dashboard")!,
                                  session: URLSession(configuration: config))
        let model = Accounts(dashboard)
        model.refresh()
        while model.busy { await Task.yield() }
        let snapshot = model.snapshot!
        let account = snapshot.accounts[0]
        precondition(snapshot.periods == Period.allCases)
        precondition(account.windows.compactMap(\.range) == Period.allCases)
        precondition(!account.stale(account.windows[0], now: 1050))
        precondition(account.stale(account.windows[0], now: 1101))
        precondition(account.stale(account.windows[1], now: 2000))
        precondition(Snapshot(accounts: [], error: nil).periods == [.five, .week])
        for enabled in [false, true] {
            model.refresh(change: (account.id, enabled))
            while model.busy { await Task.yield() }
            precondition(model.message == nil && model.snapshot!.accounts[0].disabled == !enabled)
        }
        print("Quota periods, stale readings, pause and resume passed")
    }
}
