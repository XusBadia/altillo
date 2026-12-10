import AltilloCore
import Foundation

// Muse Code (Meta) usage from `POST https://api.meta.ai/muse-code/key`.
//
// Endpoint, minimal decoding (deliberately discarding the Model API key in the same response), idle-window
// carry-over and Meta device-code contract adapted from openusage (MIT),
// Sources/OpenUsage/Providers/Muse/{MuseUsageClient,MuseUsageMapper}.swift and
// Sources/OpenUsage/Services/DeviceProviderLogins.swift @487ab2dfb5 (v0.8.2-beta.4).
// See ThirdPartyNotices/README.md.

extension UsageProviderID {
    public static let muse = UsageProviderID(rawValue: "muse")
}

/// Reads Muse Code's 5-hour session and weekly quotas.
public struct MuseCollector: UsageCollector {
    public static let keyURL = URL(string: "https://api.meta.ai/muse-code/key")!
    public static let apiVersion = "1.0.0"

    public let providerID: UsageProviderID = .muse
    public let displayName = "Muse Code"
    public var setupHint: String {
        usesOwnAccount ? "Connect your Muse Code account in Altillo Settings"
                       : "Add a Muse Code token to ~/.config/muse/key.json"
    }

    public static func defaultKeySource(environment: [String: String] = ProcessInfo.processInfo.environment)
        -> LocalAPIKeySource {
        LocalAPIKeySource(files: [LocalAPIKeySource.configFile("muse", environment: environment)],
                          environmentNames: ["MUSE_TOKEN"], environment: environment)
    }

    private let tokenReader: @Sendable () async throws -> String?
    private let availability: @Sendable () async -> Bool
    private let transport: any HTTPTransport
    private let usesOwnAccount: Bool

    public init(keySource: LocalAPIKeySource = MuseCollector.defaultKeySource(),
                transport: any HTTPTransport = URLSessionTransport()) {
        self.tokenReader = { keySource.key() }
        self.availability = { keySource.key() != nil }
        self.transport = transport
        self.usesOwnAccount = false
    }

    /// Reads only Altillo's own Muse Code account (Meta device sign-in stored in Altillo's Keychain).
    public init(accountToken: @escaping @Sendable () async throws -> String?,
                availability: @escaping @Sendable () async -> Bool,
                transport: any HTTPTransport = URLSessionTransport()) {
        self.tokenReader = accountToken
        self.availability = availability
        self.transport = transport
        self.usesOwnAccount = true
    }

    public func isAvailable() async -> Bool { await availability() }

    public func fetch(previous: ProviderUsage?, now: Date) async -> ProviderUsage {
        if Group1Support.isBackingOff(previous, now: now) { return previous! }

        let token: String
        do {
            guard let resolved = try await tokenReader() else {
                return failure(.notSignedIn,
                               detail: usesOwnAccount ? "Connect your Muse Code account in Altillo Settings."
                                                      : "Muse Code isn't signed in on this Mac.",
                               previous: previous, plan: nil, now: now)
            }
            token = resolved
        } catch UsageAuthorizationError.sessionExpired {
            return failure(.sessionExpired, detail: "Reconnect your Muse Code account in Altillo Settings.",
                           previous: previous, plan: nil, now: now)
        } catch UsageAuthorizationError.accessDenied {
            return failure(.accessDenied, detail: "Altillo couldn't access its saved Muse Code account.",
                           previous: previous, plan: nil, now: now)
        } catch {
            return failure(.unreachable("Account authorization failed"), detail: nil, previous: previous, plan: nil,
                           now: now)
        }

        let request = Group1Support.request(
            Self.keyURL, method: "POST",
            headers: [
                "Authorization": "Bearer \(token)",
                "Accept": "application/json",
                "Content-Type": "application/json",
                "x-api-version": Self.apiVersion,
                "User-Agent": "Altillo",
            ],
            body: Data(#"{"onboard":false}"#.utf8)
        )

        switch await Group1Support.send(request, transport: transport, now: now) {
        case .ok(let data):
            switch MuseUsageMapper.map(data, previous: previous?.windows ?? [], now: now) {
            case .mapped(let mapped):
                return ProviderUsage(id: providerID, displayName: displayName, plan: mapped.plan,
                                     windows: mapped.windows, fetchedAt: now)
            case .notSubscribed:
                return failure(.notSignedIn, detail: "No Muse Code subscription on this account.",
                               previous: nil, plan: nil, now: now)
            case .unreadable:
                return failure(.unexpectedResponse("Muse Code response changed shape"), detail: nil,
                               previous: previous, plan: nil, now: now)
            }
        case .unauthorized:
            return failure(.sessionExpired,
                           detail: usesOwnAccount ? "Reconnect your Muse Code account in Altillo Settings."
                                                  : "Muse Code rejected the token. Sign in again.",
                           previous: previous, plan: nil, now: now)
        case .rateLimited(let until):
            return failure(.rateLimited(retryAfter: until), detail: nil, previous: previous, plan: nil, now: now)
        case .failed(let reason):
            return failure(.unreachable(reason), detail: nil, previous: previous, plan: nil, now: now)
        case .status(let code, _):
            return failure(.unreachable("HTTP \(code)"), detail: nil, previous: previous, plan: nil, now: now)
        }
    }

    private func failure(_ problem: UsageProblem, detail: String?, previous: ProviderUsage?, plan: String?,
                         now: Date) -> ProviderUsage {
        Group1Support.failure(problem, detail: detail, previous: previous, id: providerID, displayName: displayName,
                              plan: plan, now: now)
    }
}

/// Decodes only subscription status, plan, email and usage — never the Model API key returned in the same body.
public struct MuseAccountPayload: Decodable, Sendable, Equatable {
    public let isSubscribed: Bool
    public let plan: String?
    public let email: String?
    public let usage: Usage?

    public struct Usage: Decodable, Sendable, Equatable {
        public let window: Window?
        public let weekly: Window?
    }

    public struct Window: Decodable, Sendable, Equatable {
        public let usedPercent: Double
        public let resetsAt: Date?

        enum CodingKeys: String, CodingKey {
            case usedPercent = "used_percent"
            case resetsAt = "resets_at"
        }
    }

    enum CodingKeys: String, CodingKey {
        case isSubscribed = "is_subs_active"
        case plan = "subs_tier_name"
        case email = "user_email"
        case usage = "subs_usage"
    }

    public static func decode(_ data: Data) -> MuseAccountPayload? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try? decoder.decode(MuseAccountPayload.self, from: data)
    }
}

/// Pure mapping of Muse Code's response.
enum MuseUsageMapper {
    static let sessionDuration: TimeInterval = 5 * 3600
    static let weekDuration: TimeInterval = 7 * 86400

    struct Mapped: Equatable {
        var plan: String?
        var windows: [UsageWindow]
    }

    enum Result: Equatable {
        case mapped(Mapped)
        case notSubscribed
        case unreadable
    }

    /// Muse omits `subs_usage` before the first prompt and while the 5-hour window is idle (even when weekly has
    /// usage). Keep the last known window values in that case, resetting to 0 % once a kept reset has passed.
    static func map(_ data: Data, previous: [UsageWindow], now: Date) -> Result {
        guard let account = MuseAccountPayload.decode(data) else { return .unreadable }
        guard account.isSubscribed else { return .notSubscribed }

        let specs: [(id: String, kind: UsageWindow.Kind, label: String, raw: MuseAccountPayload.Window?,
                     duration: TimeInterval)] = [
            ("session", .session, "Session", account.usage?.window, sessionDuration),
            ("weekly", .weekly, "Week", account.usage?.weekly, weekDuration),
        ]
        let windows = specs.map { spec -> UsageWindow in
            if let raw = spec.raw {
                return UsageWindow(id: spec.id, kind: spec.kind, label: spec.label,
                                   used: Group1Support.fraction(percent: raw.usedPercent),
                                   resetsAt: raw.resetsAt, duration: spec.duration)
            }
            if account.usage == nil, let kept = previous.first(where: { $0.id == spec.id }) {
                if let resetsAt = kept.resetsAt, resetsAt <= now {
                    return UsageWindow(id: spec.id, kind: spec.kind, label: spec.label, used: 0, resetsAt: nil,
                                       duration: spec.duration)
                }
                return kept
            }
            return UsageWindow(id: spec.id, kind: spec.kind, label: spec.label, used: 0, resetsAt: nil,
                               duration: spec.duration)
        }
        let plan = account.plan?.trimmingCharacters(in: .whitespacesAndNewlines)
        return .mapped(Mapped(plan: plan?.isEmpty == true ? nil : plan, windows: windows))
    }
}
