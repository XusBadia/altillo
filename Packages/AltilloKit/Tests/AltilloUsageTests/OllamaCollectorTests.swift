import AltilloCore
import Foundation
import Testing
@testable import AltilloUsage

enum OllamaFixtures {
    static let proBalance = """
    {"included":{
      "session":{"remaining_percent":72,"resets_at":"2026-12-10T18:00:00Z"},
      "weekly":{"remaining_percent":85,"resets_at":"2026-12-17T00:00:00Z"},
      "allowance_usd":20,"balance_usd":15,
      "period":{"from":"2026-12-01T00:00:00Z","until":"2027-01-01T00:00:00Z"}},
     "purchased":{"balance_usd":12.5}}
    """
    static let freeBalance = #"{"included":{},"purchased":{"balance_usd":0}}"#
    static let account = #"{"Plan":"pro","Email":"dev@example.com"}"#
}

struct OllamaCollectorTests {
    func collector(_ routes: [(String, FakeTransport.Reply)], environment: [String: String] = ["OLLAMA_API_KEY": "ok"])
        -> (OllamaCollector, RoutedTransport) {
        let transport = RoutedTransport(routes)
        let source = LocalAPIKeySource(files: [URL(fileURLWithPath: "/cfg/ollama/key.json")],
                                       environmentNames: ["OLLAMA_API_KEY"], environment: environment,
                                       readFile: { _ in nil })
        return (OllamaCollector(keySource: source, transport: transport), transport)
    }

    @Test func mapsIncludedWindowsAndIgnoresPurchasedCredits() async {
        let (ollama, transport) = collector([
            ("api/balance", .response(status: 200, body: OllamaFixtures.proBalance)),
            ("api/me", .response(status: 200, body: OllamaFixtures.account)),
        ])
        let usage = await ollama.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == nil)
        #expect(usage.id == .ollama)
        #expect(usage.plan == "Pro")
        #expect(usage.windows.map(\.id) == ["session", "weekly", "monthly"])
        #expect(abs(usage.windows[0].used - 0.28) < 1e-9)
        #expect(abs(usage.windows[1].used - 0.15) < 1e-9)
        #expect(abs(usage.windows[2].used - 0.25) < 1e-9)
        #expect(transport.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer ok" })
    }

    @Test func freePlanWithNoIncludedAllowanceSucceedsWithNoWindows() async {
        let (ollama, _) = collector([
            ("api/balance", .response(status: 200, body: OllamaFixtures.freeBalance)),
            ("api/me", .response(status: 200, body: #"{"plan":"free"}"#)),
        ])
        let usage = await ollama.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == nil)
        #expect(usage.plan == "Free")
        #expect(usage.windows.isEmpty)
    }

    @Test func unauthorizedAndMissingKey() async {
        let rejected = await collector([("api/balance", .response(status: 401, body: ""))]).0
            .fetch(previous: nil, now: referenceNow)
        #expect(rejected.problem == .sessionExpired)

        let missing = await collector([], environment: [:]).0.fetch(previous: nil, now: referenceNow)
        #expect(missing.problem == .notSignedIn)
    }
}
