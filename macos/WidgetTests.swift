import Foundation

@main
struct WidgetTests {
    static func main() throws {
        let data = WidgetData.sample
        precondition(data.accounts.count == 10 && data.overflow == 0)
        precondition(data.accounts[1].disabled && data.remaining(data.accounts[1], .week) == 74)
        precondition(data.remaining(data.accounts[6], .five) == 60)
        precondition(data.remaining(data.accounts[6], .month) == nil)
        precondition(WidgetData(snapshot: nil).message != nil)
        precondition(WidgetData(snapshot: Snapshot(accounts: [], error: nil)).message == "No accounts")
        let fixture = """
        {"accounts":[{"id":"ag","email":"ag","name":"","provider":"antigravity","plan":"",
        "disabled":false,"requires_sign_in":false,"unavailable":false,"quota_at":1000,"windows":[
        {"label":"Claude & GPT · Weekly limit","period":604800,"remaining":70},
        {"label":"Gemini · Weekly limit","period":604800,"remaining":0,"reset_at":1100}]},
        {"id":"cx","email":"cx","name":"","provider":"codex","plan":"",
        "disabled":false,"requires_sign_in":false,"unavailable":false,"quota_at":1000,
        "windows":[{"label":"Monthly limit","period":2592000,"remaining":43}]}]}
        """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snapshot = try decoder.decode(Snapshot.self, from: Data(fixture.utf8))
        let fresh = WidgetData(snapshot: snapshot, date: Date(timeIntervalSince1970: 1050))
        precondition(fresh.periods == Period.allCases)
        precondition(fresh.remaining(fresh.accounts[0], .month) == 43)
        precondition(fresh.remaining(fresh.accounts[1], .week) == 0)
        let entries = fresh.timeline
        precondition(entries.map { $0.date.timeIntervalSince1970 } == [1050, 1100, 1901])
        precondition(entries.allSatisfy { $0.checkedAt == fresh.date })
        precondition(entries[1].remaining(fresh.accounts[1], .week) == nil)
        precondition(entries[1].remaining(fresh.accounts[0], .month) == 43)
        precondition(entries[2].remaining(fresh.accounts[0], .month) == nil)
        let stale = WidgetData(snapshot: snapshot, date: Date(timeIntervalSince1970: 1101))
        precondition(stale.remaining(stale.accounts[1], .week) == nil)
        let extra = WidgetData(snapshot: Snapshot(accounts: snapshot.accounts + data.accounts, error: nil))
        precondition(extra.overflow == 2 && extra.accounts.count == 10)
        precondition(WidgetData.dashboardURL("https://example.com/dashboard") != nil)
        precondition(WidgetData.dashboardURL("http://example.com/dashboard") == nil)
        precondition(WidgetData.dashboardURL("https://user@example.com/dashboard") == nil)
        print("Widget ordering, periods, paused accounts, freshness and overflow passed")
    }
}
