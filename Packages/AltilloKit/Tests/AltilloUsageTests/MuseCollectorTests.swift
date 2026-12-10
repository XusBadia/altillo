import AltilloCore
import Foundation
import Testing
@testable import AltilloUsage

enum MuseFixtures {
    static let active = """
    {"is_subs_active":true,"subs_tier_name":"Pro","user_email":"dev@example.com",
     "api_key":"never-stored-or-exposed",
     "subs_usage":{
       "window":{"used_percent":35,"resets_at":1790175600},
       "weekly":{"used_percent":62,"resets_at":1790762400}}}
    """
    static let idleNoUsage = #"{"is_subs_active":true,"subs_tier_name":"Pro","user_email":"dev@example.com"}"#
    static let unsubscribed = #"{"is_subs_active":false,"user_email":"dev@example.com"}"#
}

struct MuseCollectorTests {
    @Test func mapsSessionAndWeeklyQuotas() async throws {
        let transport = FakeTransport([.response(status: 200, body: MuseFixtures.active)])
        let muse = MuseCollector(accountToken: { "dca:test-token" }, availability: { true }, transport: transport)
        let usage = await muse.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == nil)
        #expect(usage.id == .muse)
        #expect(usage.plan == "Pro")
        #expect(usage.windows.map(\.id) == ["session", "weekly"])
        #expect(usage.windows[0].used == 0.35)
        #expect(usage.windows[1].used == 0.62)
        let request = try #require(transport.requests.first)
        #expect(request.url == MuseCollector.keyURL)
        #expect(request.value(forHTTPHeaderField: "x-api-version") == "1.0.0")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer dca:test-token")
    }

    @Test func idleWindowKeepsPreviousUntilResetPasses() async {
        let sessionReset = referenceNow.addingTimeInterval(3600)
        let weekReset = referenceNow.addingTimeInterval(3 * 86400)
        let previous = ProviderUsage(id: .muse, displayName: "Muse Code", plan: "Pro", windows: [
            UsageWindow(id: "session", kind: .session, label: "Session", used: 0.4, resetsAt: sessionReset, duration: 5 * 3600),
            UsageWindow(id: "weekly", kind: .weekly, label: "Week", used: 0.55, resetsAt: weekReset, duration: 7 * 86400),
        ], fetchedAt: referenceNow)

        // While both resets are in the future, omitted subs_usage preserves them.
        let kept = await MuseCollector(accountToken: { "t" }, availability: { true },
                                       transport: FakeTransport([.response(status: 200, body: MuseFixtures.idleNoUsage)]))
            .fetch(previous: previous, now: referenceNow.addingTimeInterval(600))
        #expect(kept.windows.map(\.used) == [0.4, 0.55])

        // Once session reset passes, session zeroes while weekly stays kept.
        let aged = await MuseCollector(accountToken: { "t" }, availability: { true },
                                       transport: FakeTransport([.response(status: 200, body: MuseFixtures.idleNoUsage)]))
            .fetch(previous: previous, now: sessionReset.addingTimeInterval(60))
        #expect(aged.windows.map(\.used) == [0, 0.55])
        #expect(aged.windows[0].resetsAt == nil)
        #expect(aged.windows[1].resetsAt == weekReset)
    }

    @Test func unsubscribedAndUnauthorized() async {
        let noSub = await MuseCollector(accountToken: { "t" }, availability: { true },
                                        transport: FakeTransport([.response(status: 200, body: MuseFixtures.unsubscribed)]))
            .fetch(previous: nil, now: referenceNow)
        #expect(noSub.problem == .notSignedIn)

        let expired = await MuseCollector(accountToken: { "t" }, availability: { true },
                                          transport: FakeTransport([.response(status: 401, body: "")]))
            .fetch(previous: nil, now: referenceNow)
        #expect(expired.problem == .sessionExpired)
    }
}
