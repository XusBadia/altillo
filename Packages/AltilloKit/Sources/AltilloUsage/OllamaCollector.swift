import AltilloCore
import Foundation

// Ollama Cloud usage from ollama.com, with the API key the user keeps for Ollama (read-only).
//
// Endpoints and balance/plan mapping adapted from openusage (MIT),
// Sources/OpenUsage/Providers/Ollama/{OllamaUsageClient,OllamaUsageMapper}.swift
// @487ab2dfb5 (v0.8.2-beta.4). Purchased credit balances and token/dollar history are excluded per
// Altillo's quota-only scope. See ThirdPartyNotices/README.md.

extension UsageProviderID {
    public static let ollama = UsageProviderID(rawValue: "ollama")
}

/// Reads Ollama Cloud's included session, weekly and monthly plan quotas.
public struct OllamaCollector: UsageCollector {
    public static let balanceURL = URL(string: "https://ollama.com/api/balance")!
    public static let accountURL = URL(string: "https://ollama.com/api/me")!

    public let providerID: UsageProviderID = .ollama
    public let displayName = "Ollama"
    public var setupHint: String { "Add an Ollama API key to ~/.config/ollama/key.json" }

    /// `~/.config/ollama/key.json`, then `OLLAMA_API_KEY`.
    public static func defaultKeySource(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> LocalAPIKeySource {
        LocalAPIKeySource(files: [LocalAPIKeySource.configFile("ollama", environment: environment)],
                          environmentNames: ["OLLAMA_API_KEY"], environment: environment)
    }

    private let keySource: LocalAPIKeySource
    private let transport: any HTTPTransport

    public init(keySource: LocalAPIKeySource = OllamaCollector.defaultKeySource(),
                transport: any HTTPTransport = URLSessionTransport()) {
        self.keySource = keySource
        self.transport = transport
    }

    public func isAvailable() async -> Bool { keySource.key() != nil }

    public func fetch(previous: ProviderUsage?, now: Date) async -> ProviderUsage {
        if Group1Support.isBackingOff(previous, now: now) { return previous! }
        guard let key = keySource.key() else {
            return failure(.notSignedIn,
                           detail: "Add an Ollama API key to ~/.config/ollama/key.json, or set OLLAMA_API_KEY.",
                           previous: previous, plan: nil, now: now)
        }

        let headers = ["Authorization": "Bearer \(key)", "Accept": "application/json", "User-Agent": "Altillo"]
        async let balanceCall = Group1Support.send(Group1Support.request(Self.balanceURL, headers: headers),
                                                   transport: transport, now: now)
        async let accountCall = Group1Support.send(Group1Support.request(Self.accountURL, method: "POST",
                                                                         headers: headers),
                                                   transport: transport, now: now)
        let (balance, account) = await (balanceCall, accountCall)
        let plan = account.data.flatMap(OllamaUsageMapper.plan) ?? previous?.plan

        switch balance {
        case .ok(let data):
            switch OllamaUsageMapper.map(data) {
            case .mapped(let windows):
                return ProviderUsage(id: providerID, displayName: displayName, plan: plan, windows: windows,
                                     fetchedAt: now)
            case .noQuota:
                // Valid free-plan account with no included allowance windows.
                return ProviderUsage(id: providerID, displayName: displayName, plan: plan, windows: [],
                                     fetchedAt: now)
            case .unreadable:
                return failure(.unexpectedResponse("Ollama balance response changed shape"), detail: nil,
                               previous: previous, plan: plan, now: now)
            }
        case .unauthorized:
            return failure(.sessionExpired, detail: "Ollama rejected the API key. Check it at ollama.com/settings/keys.",
                           previous: previous, plan: plan, now: now)
        case .rateLimited(let until):
            return failure(.rateLimited(retryAfter: until), detail: nil, previous: previous, plan: plan, now: now)
        case .failed(let reason):
            return failure(.unreachable(reason), detail: nil, previous: previous, plan: plan, now: now)
        case .status(let code, _):
            return failure(.unreachable("HTTP \(code)"), detail: nil, previous: previous, plan: plan, now: now)
        }
    }

    private func failure(_ problem: UsageProblem, detail: String?, previous: ProviderUsage?, plan: String?,
                         now: Date) -> ProviderUsage {
        Group1Support.failure(problem, detail: detail, previous: previous, id: providerID, displayName: displayName,
                              plan: plan, now: now)
    }
}

/// Pure mapping of Ollama's `/api/balance` and `/api/me` responses.
enum OllamaUsageMapper {
    static let sessionDuration: TimeInterval = 5 * 3600
    static let weekDuration: TimeInterval = 7 * 86400
    static let defaultMonthDuration: TimeInterval = 30 * 86400

    enum Result: Equatable {
        case mapped([UsageWindow])
        /// Valid response for an account with no included quota windows (e.g. Free plan).
        case noQuota
        case unreadable
    }

    static func map(_ data: Data) -> Result {
        guard let root = UsageParsing.object(data), let included = root["included"] as? [String: Any] else {
            return .unreadable
        }
        var windows: [UsageWindow] = []
        if let session = window(included["session"], id: "session", kind: .session, label: "Session",
                                duration: sessionDuration) {
            windows.append(session)
        }
        if let weekly = window(included["weekly"], id: "weekly", kind: .weekly, label: "Week",
                               duration: weekDuration) {
            windows.append(weekly)
        }
        if let monthly = monthlyWindow(included) {
            windows.append(monthly)
        }
        if windows.isEmpty {
            return .noQuota
        }
        return .mapped(windows.sortedForDisplay())
    }

    private static func window(_ raw: Any?, id: String, kind: UsageWindow.Kind, label: String,
                               duration: TimeInterval) -> UsageWindow? {
        guard let entry = raw as? [String: Any],
              let remaining = UsageParsing.number(entry["remaining_percent"]) else { return nil }
        let resetsAt = UsageParsing.date(entry["resets_at"])
        let used = max(0, 100 - remaining) / 100
        return UsageWindow(id: id, kind: kind, label: label, used: used, resetsAt: resetsAt,
                           duration: resetsAt == nil ? nil : duration)
    }

    /// Included monthly allowance expressed as a percentage used (0…1). Raw purchased credits are excluded.
    private static func monthlyWindow(_ included: [String: Any]) -> UsageWindow? {
        guard let allowance = UsageParsing.number(included["allowance_usd"]), allowance > 0,
              let balance = UsageParsing.number(included["balance_usd"]) else { return nil }
        let period = included["period"] as? [String: Any]
        let from = UsageParsing.date(period?["from"])
        let until = UsageParsing.date(period?["until"])
        let duration: TimeInterval
        if let from, let until, until > from {
            duration = until.timeIntervalSince(from)
        } else {
            duration = defaultMonthDuration
        }
        let usedFraction = min(1, max(0, (allowance - balance) / allowance))
        return UsageWindow(id: "monthly", kind: .monthly, label: "Month", used: usedFraction, resetsAt: until,
                           duration: duration)
    }

    /// `Plan` (ollama.com) or `plan` (proxied): "pro" → "Pro".
    static func plan(_ data: Data) -> String? {
        guard let root = UsageParsing.object(data) else { return nil }
        return UsageParsing.string(root["Plan"] ?? root["plan"]).map(UsageParsing.titleCased)
    }
}
