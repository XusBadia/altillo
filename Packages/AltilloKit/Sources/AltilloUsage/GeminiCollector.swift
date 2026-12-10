import AltilloCore
import Foundation

// Antigravity (Gemini + Argon + Other Claude/GPT pools) usage via the official `agy` CLI (`agy usage --json`) in
// Altillo's private per-account profile, refreshed manually only.
//
// Adapted from openusage (MIT), Sources/OpenUsage/Providers/Antigravity/AntigravityUsageMapper.swift
// @487ab2dfb5 (v0.8.2-beta.4, PRs #1767, #1778, #1787). Internal language-server scraping and Keychain token
// reading were removed in accordance with Google's Antigravity terms and polling guidance
// (google-antigravity/antigravity-cli#2053). See ThirdPartyNotices/README.md.

extension UsageProviderID {
    /// Kept as `"gemini"` for persistence compatibility with earlier Altillo versions.
    public static let gemini = UsageProviderID(rawValue: "gemini")
}

// MARK: - Collector

/// Reads Antigravity's quotas through the official `agy usage --json` command in a private Altillo profile.
/// Manual refresh only (`refreshesManuallyOnly == true`): never polled on the 5-minute background loop.
public struct GeminiCollector: UsageCollector {
    public let providerID: UsageProviderID = .gemini
    public let displayName = "Antigravity"
    public var setupHint: String { "Install Antigravity CLI (`agy` 1.5.22+) and connect in Altillo Settings" }
    public var refreshesManuallyOnly: Bool { true }

    private let reader: any AntigravityUsageReading
    private let profileID: @Sendable () async throws -> UUID?
    private let availability: @Sendable () async -> Bool

    public init(
        reader: any AntigravityUsageReading = AntigravityCLI(),
        profileID: @escaping @Sendable () async throws -> UUID? = { nil },
        availability: @escaping @Sendable () async -> Bool = { false }
    ) {
        self.reader = reader
        self.profileID = profileID
        self.availability = availability
    }

    public func isAvailable() async -> Bool { await availability() }

    public func fetch(previous: ProviderUsage?, now: Date) async -> ProviderUsage {
        if CollectorOutcome.isBackingOff(previous, now: now) { return previous! }

        let profile: UUID
        do {
            guard let resolved = try await profileID() else {
                return failure(.notSignedIn, detail: "Connect your Antigravity account in Altillo Settings.",
                               previous: previous, now: now)
            }
            profile = resolved
        } catch UsageAuthorizationError.sessionExpired {
            return failure(.sessionExpired, detail: "Reconnect your Antigravity account in Altillo Settings.",
                           previous: previous, now: now)
        } catch UsageAuthorizationError.accessDenied {
            return failure(.accessDenied, detail: "Altillo couldn't access its saved Antigravity account.",
                           previous: previous, now: now)
        } catch {
            return failure(.unreachable("Account authorization failed"), detail: nil, previous: previous, now: now)
        }

        do {
            let data = try await reader.usage(profile: profile)
            guard let windows = AntigravityUsageMapper.map(data) else {
                return failure(.unexpectedResponse("Antigravity CLI returned an unexpected response"), detail: nil,
                               previous: previous, now: now)
            }
            return ProviderUsage(id: providerID, displayName: displayName, plan: nil, windows: windows, fetchedAt: now)
        } catch AntigravityCLIError.notInstalled {
            return failure(.unreachable("Install Antigravity CLI (agy) 1.5.22 or later"),
                           detail: "Install Antigravity CLI (agy) 1.5.22 or later, then refresh.",
                           previous: previous, now: now)
        } catch AntigravityCLIError.signInExpired {
            return failure(.sessionExpired, detail: "Reconnect your Antigravity account in Altillo Settings.",
                           previous: previous, now: now)
        } catch AntigravityCLIError.timedOut {
            return failure(.unreachable("Antigravity CLI timed out"), detail: nil, previous: previous, now: now)
        } catch is CancellationError {
            return failure(.unreachable("Cancelled"), detail: nil, previous: previous, now: now)
        } catch AntigravityCLIError.failed(let message) {
            return failure(.unreachable(message), detail: nil, previous: previous, now: now)
        } catch {
            return failure(.unreachable("Antigravity CLI couldn't complete the request"), detail: nil,
                           previous: previous, now: now)
        }
    }

    private func failure(_ problem: UsageProblem, detail: String?, previous: ProviderUsage?, now: Date)
        -> ProviderUsage {
        CollectorOutcome.failure(problem, detail: detail, id: providerID, displayName: displayName,
                                 previous: previous, plan: nil, now: now)
    }
}

// MARK: - Mapping

/// Pure mapping of `agy usage --json`.
enum AntigravityUsageMapper {
    static let sessionDuration: TimeInterval = 5 * 3600
    static let weekDuration: TimeInterval = 7 * 86400

    struct BucketSpec {
        let bucketID: String
        let windowRaw: String
        let id: String
        let kind: UsageWindow.Kind
        let label: String
        let duration: TimeInterval
    }

    static let specs: [BucketSpec] = [
        BucketSpec(bucketID: "gemini-5h", windowRaw: "5h", id: "session", kind: .session, label: "Session",
                   duration: sessionDuration),
        BucketSpec(bucketID: "gemini-weekly", windowRaw: "weekly", id: "weekly", kind: .weekly, label: "Week",
                   duration: weekDuration),
        BucketSpec(bucketID: "gemini-argon-wtu-weekly", windowRaw: "weekly", id: "argon-weekly", kind: .modelWeekly,
                   label: "Argon week", duration: weekDuration),
        BucketSpec(bucketID: "3p-5h", windowRaw: "5h", id: "other-session", kind: .other, label: "Other 5h",
                   duration: sessionDuration),
        BucketSpec(bucketID: "3p-weekly", windowRaw: "weekly", id: "other-weekly", kind: .modelWeekly,
                   label: "Other week", duration: weekDuration),
    ]

    /// Decodes `{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[...]}]}}}`.
    static func map(_ data: Data) -> [UsageWindow]? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(Response.self, from: data),
              response.status == "SUCCESS", response.command.name == "usage" else {
            return nil
        }

        var mapped: [String: UsageWindow] = [:]
        var seenCount = 0
        for bucket in response.command.data.groups.flatMap(\.buckets) {
            guard let spec = specs.first(where: { $0.bucketID == bucket.id }),
                  bucket.disabled != true else {
                continue
            }
            guard let remaining = bucket.remainingFraction, remaining.isFinite, (0...1).contains(remaining),
                  bucket.window == spec.windowRaw else {
                return nil
            }
            let resetDate: Date?
            if let rawReset = bucket.resetTime {
                guard let parsed = parseResetDate(rawReset) else { return nil }
                resetDate = parsed.date
            } else {
                resetDate = nil
            }
            guard mapped[spec.id] == nil else { return nil } // duplicate bucket
            mapped[spec.id] = UsageWindow(
                id: spec.id, kind: spec.kind, label: spec.label,
                used: 1 - min(max(remaining, 0), 1),
                resetsAt: resetDate, duration: spec.duration
            )
            seenCount += 1
        }
        let ordered = specs.compactMap { mapped[$0.id] }
        guard !ordered.isEmpty, ordered.count == seenCount else { return nil }
        return ordered
    }

    private struct ParsedReset { let date: Date? }

    /// Strict ISO-8601 date validation; `agy` reports the Unix epoch (`1970-01-01T00:00:00Z`) for unused windows.
    private static func parseResetDate(_ text: String) -> ParsedReset? {
        guard let date = UsageParsing.isoDate(text) else { return nil }
        return ParsedReset(date: date.timeIntervalSince1970 > 0 ? date : nil)
    }

    private struct Response: Decodable {
        let status: String
        let command: Command

        struct Command: Decodable {
            let name: String
            let data: Usage
        }

        struct Usage: Decodable { let groups: [Group] }
        struct Group: Decodable { let buckets: [Bucket] }

        struct Bucket: Decodable {
            let id: String
            let disabled: Bool?
            let window: String?
            let remainingFraction: Double?
            let resetTime: String?
        }
    }
}
