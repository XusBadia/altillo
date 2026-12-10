import AltilloCore
import Foundation
import Testing
@testable import AltilloUsage

struct CodexMapperTests {
    @Test func mapsTheLiveAppServerShape() throws {
        let mapped = try #require(CodexUsageMapper.mapAppServer(Data(Fixtures.codexAppServerWeeklyOnly.utf8)))
        #expect(mapped.plan == "Pro 100")
        #expect(mapped.windows == [UsageWindow(id: "weekly", kind: .weekly, label: "Week", used: 1,
                                               resetsAt: Date(timeIntervalSince1970: 1_790_414_188),
                                               duration: 10080 * 60)])
    }

    @Test func mapsSessionWeekAndModels() throws {
        let mapped = try #require(CodexUsageMapper.mapAppServer(Data(Fixtures.codexAppServerFull.utf8)))
        #expect(mapped.plan == "Pro 200")
        #expect(mapped.windows.map(\.id) == ["session", "weekly", "weekly-codex-spark", "session-codex-spark"])
        #expect(mapped.windows[0].used == 0.125) // fractional percent survives (Double, not Int)
        #expect(mapped.windows[0].duration == TimeInterval(300 * 60))
        #expect(mapped.windows[2].label == "GPT-5.3-Codex-Spark week")
        #expect(mapped.windows[2].kind == .modelWeekly)
    }

    @Test func mapsWham() throws {
        let mapped = try #require(CodexUsageMapper.mapWham(Data(Fixtures.codexWham.utf8), now: referenceNow))
        #expect(mapped.plan == "Plus")
        #expect(mapped.windows.map(\.id) == ["session", "weekly", "session-codex-spark"])
        #expect(mapped.windows[0].used == 0.33)
        #expect(mapped.windows[0].duration == 18000)
        #expect(mapped.windows[1].resetsAt == Date(timeIntervalSince1970: 1_790_600_000))
    }

    @Test func rejectsBalancesWithoutQuotas() {
        for payload in [
            #"{"rateLimits":{"limitId":"codex","credits":{"hasCredits":true,"balance":"42"}}}"#,
            #"{"rateLimitResetCredits":{"availableCount":2}}"#,
        ] {
            #expect(CodexUsageMapper.mapAppServer(Data(payload.utf8)) == nil)
        }
        for payload in [
            #"{"credits":{"has_credits":true,"balance":"42"}}"#,
            #"{"rate_limit_reset_credits":{"available_count":2}}"#,
        ] {
            #expect(CodexUsageMapper.mapWham(Data(payload.utf8), now: referenceNow) == nil)
        }
    }

    @Test(arguments: [
        (300.0, CodexUsageMapper.Slot.primary, UsageWindow.Kind.session),
        (360, .secondary, .session),
        (10080, .primary, .weekly),
        (8640, .secondary, .weekly),
        (43200, .primary, .monthly),
        (1440, .primary, .other),
    ])
    func classifiesWindowsByDuration(minutes: Double, slot: CodexUsageMapper.Slot, kind: UsageWindow.Kind) {
        #expect(CodexUsageMapper.classify(minutes: minutes, slot: slot) == kind)
    }

    @Test func unknownDurationFallsBackToSlot() {
        #expect(CodexUsageMapper.classify(minutes: nil, slot: .primary) == .session)
        #expect(CodexUsageMapper.classify(minutes: nil, slot: .secondary) == .weekly)
    }

    @Test func planNames() {
        #expect(CodexUsageMapper.planName("prolite") == "Pro 100")
        #expect(CodexUsageMapper.planName("pro") == "Pro 200")
        #expect(CodexUsageMapper.planName("promax") == "Pro 500")
        #expect(CodexUsageMapper.planName("self_serve_business_prolite") == "Business Premium")
        #expect(CodexUsageMapper.planName("plus") == "Plus")
        #expect(CodexUsageMapper.planName("") == nil)
    }

    @Test func headerPercentFallbackWorksWhenBodyOmitsPercent() throws {
        let payload = #"{"plan_type":"pro","rate_limit":{"primary_window":{"limit_window_seconds":18000}}}"#
        let mapped = try #require(CodexUsageMapper.mapWham(Data(payload.utf8), now: referenceNow,
                                                           headerPrimaryPercent: 42, headerSecondaryPercent: 18))
        #expect(mapped.plan == "Pro 200")
        #expect(mapped.windows.map(\.id) == ["session", "weekly"])
        #expect(mapped.windows.map(\.used) == [0.42, 0.18])
    }
}

struct CodexCollectorTests {
    let auth = CodexAuth(accessToken: "codex-token", accountID: "acct-1")

    @Test func appOwnedAccountReadsDirectlyWithoutAnyCLIAndUsesSelectedAccountHeader() async throws {
        let transport = FakeTransport([.response(status: 200, body: Fixtures.codexWham)])
        let own = CodexCollector(accountAuth: { now in
            #expect(now == referenceNow)
            return CodexAuth(accessToken: "altillo-codex-token", accountID: "altillo-account")
        }, availability: { true }, transport: transport)
        #expect(await own.isAvailable())
        #expect(own.setupHint == "Connect your Codex account in Altillo Settings")
        #expect(await own.fetch(previous: nil, now: referenceNow).problem == nil)
        let request = try #require(transport.requests.first)
        #expect(request.url == CodexCollector.whamURL)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer altillo-codex-token")
        #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "altillo-account")
        let disconnected = CodexCollector(accountAuth: { _ in nil }, availability: { false })
        #expect(await !disconnected.isAvailable())
    }

    @Test func appOwnedRefreshFailuresAreTypedAndDoNotLeakCredentials() async {
        let transport = FakeTransport()
        for (error, expected) in [(UsageAuthorizationError.sessionExpired, UsageProblem.sessionExpired),
                                  (.accessDenied, .accessDenied)] {
            let own = CodexCollector(accountAuth: { _ in throw error }, availability: { true }, transport: transport)
            let usage = await own.fetch(previous: nil, now: referenceNow)
            #expect(usage.problem == expected)
            #expect(usage.problemDetail?.contains("Altillo") == true)
        }
        struct SecretBearingError: Error { let token = "do-not-expose-this-token" }
        let failed = CodexCollector(accountAuth: { _ in throw SecretBearingError() }, availability: { true },
                                    transport: transport)
        let usage = await failed.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == .unreachable("Account authorization failed"))
        #expect(usage.problemDetail == nil)
        #expect(transport.requests.isEmpty)
    }

    @Test func disconnectedOwnAccountDoesNotFallBackToTheCLI() async {
        let transport = FakeTransport()
        let own = CodexCollector(accountAuth: { _ in nil }, availability: { false }, transport: transport)
        let usage = await own.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == .notSignedIn)
        #expect(usage.problemDetail == "Connect your Codex account in Altillo Settings.")
        #expect(transport.requests.isEmpty)
    }

    @Test func appOwnedHTTPRejectionPointsToAltilloReconnect() async {
        let own = CodexCollector(accountAuth: { _ in auth }, availability: { true },
                                 transport: FakeTransport([.response(status: 401, body: "")]))
        let usage = await own.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == .sessionExpired)
        #expect(usage.problemDetail == "Reconnect your Codex account in Altillo Settings.")
    }

    @Test func ownAccount401RefreshesAndUsesRotatedTokenOnlyOnce() async {
        let token = Locked(auth)
        let refreshes = Locked(0)
        let transport = FakeTransport([.response(status: 401, body: ""),
                                       .response(status: 200, body: Fixtures.codexWham)])
        let own = CodexCollector(accountAuth: { _ in token.withLock { $0 } }, availability: { true },
                                 transport: transport, refreshAfterUnauthorized: {
            refreshes.withLock { $0 += 1 }
            token.withLock { $0.accessToken = "rotated-codex-token" }
        })
        #expect(await own.fetch(previous: nil, now: referenceNow).problem == nil)
        #expect(refreshes.withLock { $0 } == 1)
        #expect(transport.requests.map { $0.value(forHTTPHeaderField: "Authorization") }
                == ["Bearer codex-token", "Bearer rotated-codex-token"])
    }

    @Test func ownAccountRejectionDoesNotRefreshForeverOrRefreshOn403() async {
        for status in [401, 403] {
            let refreshes = Locked(0)
            let transport = FakeTransport([.response(status: status, body: ""),
                                           .response(status: 401, body: "")])
            let own = CodexCollector(accountAuth: { _ in auth }, availability: { true }, transport: transport,
                                     refreshAfterUnauthorized: { refreshes.withLock { $0 += 1 } })
            #expect(await own.fetch(previous: nil, now: referenceNow).problem == .sessionExpired)
            #expect(refreshes.withLock { $0 } == (status == 401 ? 1 : 0))
            #expect(transport.requests.count == (status == 401 ? 2 : 1))
        }
    }

    @Test func ownAccountFailed401RefreshSeparatesExpiredAndOffline() async {
        for (error, expected) in [(UsageAuthorizationError.sessionExpired, UsageProblem.sessionExpired),
                                  (.accessDenied, .accessDenied)] {
            let transport = FakeTransport([.response(status: 401, body: "")])
            let own = CodexCollector(accountAuth: { _ in auth }, availability: { true }, transport: transport,
                                     refreshAfterUnauthorized: { throw error })
            #expect(await own.fetch(previous: nil, now: referenceNow).problem == expected)
            #expect(transport.requests.count == 1)
        }
        let transport = FakeTransport([.response(status: 401, body: "")])
        let own = CodexCollector(accountAuth: { _ in auth }, availability: { true }, transport: transport,
                                 refreshAfterUnauthorized: { throw URLError(.notConnectedToInternet) })
        let usage = await own.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == .unreachable("Account authorization temporarily unavailable"))
        #expect(usage.problemDetail == nil)
        #expect(transport.requests.count == 1)
    }

    @Test func appServerWinsAndSkipsHTTP() async {
        let transport = FakeTransport()
        let collector = CodexCollector(appServer: FakeCodexReader(result: .success(Fixtures.codexAppServerFull)),
                                       transport: transport, readAuth: { auth }, authFileExists: { true })
        let usage = await collector.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == nil)
        #expect(usage.session?.used == 0.125)
        #expect(transport.requests.isEmpty)
    }

    @Test func fallsBackToWhamWhenAppServerFails() async throws {
        let transport = FakeTransport([.response(status: 200, body: Fixtures.codexWham)])
        let collector = CodexCollector(appServer: FakeCodexReader(result: .failure(.timedOut)),
                                       transport: transport, readAuth: { auth }, authFileExists: { true })
        let usage = await collector.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == nil)
        #expect(usage.plan == "Plus")
        let request = try #require(transport.requests.first)
        #expect(request.url == CodexCollector.whamURL)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer codex-token")
        #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "acct-1")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "Altillo")
    }

    @Test func balancesOnlyAppServerFallsBackToRealQuotas() async {
        let payload = #"{"rateLimits":{"limitId":"codex","credits":{"hasCredits":true,"balance":42}}}"#
        let transport = FakeTransport([.response(status: 200, body: Fixtures.codexWham)])
        let collector = CodexCollector(appServer: FakeCodexReader(result: .success(payload)),
                                       transport: transport, readAuth: { auth }, authFileExists: { true })
        let usage = await collector.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == nil)
        #expect(!usage.windows.isEmpty)
        #expect(transport.requests.count == 1)
    }

    @Test func balancesOnlyWhamIsAnError() async {
        let payload = #"{"credits":{"has_credits":true,"balance":42}}"#
        let collector = CodexCollector(appServer: nil,
                                       transport: FakeTransport([.response(status: 200, body: payload)]),
                                       readAuth: { auth }, authFileExists: { true })
        let usage = await collector.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == .unexpectedResponse("Codex usage response changed shape"))
        #expect(usage.windows.isEmpty)
    }

    @Test func notInstalledNorSignedIn() async {
        let collector = CodexCollector(appServer: nil, transport: FakeTransport(), readAuth: { nil },
                                       authFileExists: { false })
        #expect(await !collector.isAvailable())
        let usage = await collector.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == .notSignedIn)
    }

    @Test func missingBinaryWithoutAuthIsNotSignedIn() async {
        let collector = CodexCollector(appServer: FakeCodexReader(result: .failure(.notInstalled)),
                                       transport: FakeTransport(), readAuth: { nil }, authFileExists: { false },
                                       binaryExists: { false })
        #expect(await !collector.isAvailable())
        #expect(await collector.fetch(previous: nil, now: referenceNow).problem == .notSignedIn)
    }

    @Test func appServerErrorWithoutAuthIsUnreachable() async {
        let collector = CodexCollector(appServer: FakeCodexReader(result: .failure(.rpcError("boom"))),
                                       transport: FakeTransport(), readAuth: { nil }, authFileExists: { false })
        let usage = await collector.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == .unreachable("codex app-server: boom"))
    }

    @Test func whamUnauthorizedIsExpiredAndKeepsNumbers() async {
        let previous = ProviderUsage(id: .codex, displayName: "Codex", plan: "Plus",
                                     windows: [UsageWindow(id: "weekly", kind: .weekly, label: "Week", used: 0.4,
                                                           resetsAt: nil, duration: nil)],
                                     fetchedAt: referenceNow)
        let collector = CodexCollector(appServer: nil, transport: FakeTransport([.response(status: 401, body: "")]),
                                       readAuth: { auth }, authFileExists: { true })
        let usage = await collector.fetch(previous: previous, now: referenceNow.addingTimeInterval(300))
        #expect(usage.problem == .sessionExpired)
        #expect(usage.windows == previous.windows)
    }

    @Test func whamRateLimited() async {
        let collector = CodexCollector(appServer: nil,
                                       transport: FakeTransport([.response(status: 429, body: "",
                                                                           headers: ["retry-after": "30"])]),
                                       readAuth: { auth }, authFileExists: { true })
        let usage = await collector.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == .rateLimited(retryAfter: referenceNow.addingTimeInterval(30)))
    }

    @Test func parsesAuthFile() {
        let data = Data(#"{"auth_mode":"chatgpt","OPENAI_API_KEY":null,"tokens":{"id_token":"i","access_token":"a","refresh_token":"r","account_id":"acct"},"last_refresh":"2026-09-20T00:00:00Z"}"#.utf8)
        #expect(CodexAuth.parse(data) == CodexAuth(accessToken: "a", accountID: "acct"))
        #expect(CodexAuth.parse(Data(#"{"OPENAI_API_KEY":"sk-x"}"#.utf8)) == nil)
        #expect(CodexAuth.defaultFile(environment: ["CODEX_HOME": "/tmp/cx"]).path == "/tmp/cx/auth.json")
    }
}

/// Drives the real `Process` plumbing with a scripted stand-in for `codex app-server`.
@Suite(.serialized)
struct CodexAppServerProcessTests {
    private func script(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-codex-\(UUID().uuidString).sh")
        try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func isAlive(_ pidFile: URL) -> Bool {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return kill(pid, 0) == 0
    }

    @Test func speaksJSONRPCAndStopsTheServer() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("fake-codex-\(UUID()).pid")
        let fake = try script("""
        echo $$ > '\(pidFile.path)'
        read init
        echo '{"method":"remoteControl/status/changed","params":{}}'
        echo '{"id":1,"result":{"userAgent":"fake"}}'
        read initialized
        read request
        case "$request" in *account/rateLimits/read*) ;; *) exit 3 ;; esac
        echo '{"id":2,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":42.5,"windowDurationMins":300,"resetsAt":1790170000},"planType":"plus"}}}'
        sleep 30
        """)
        defer { try? FileManager.default.removeItem(at: fake); try? FileManager.default.removeItem(at: pidFile) }
        let data = try await CodexAppServerClient(executable: fake, timeout: 5).readRateLimits()
        let mapped = try #require(CodexUsageMapper.mapAppServer(data))
        #expect(mapped.session?.used == 0.425)
        try await Task.sleep(for: .milliseconds(1500))
        #expect(!isAlive(pidFile))
    }

    @Test func timesOutAndKillsAStubbornServer() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("fake-codex-\(UUID()).pid")
        let fake = try script("""
        trap '' TERM
        echo $$ > '\(pidFile.path)'
        while true; do sleep 1; done
        """)
        defer { try? FileManager.default.removeItem(at: fake); try? FileManager.default.removeItem(at: pidFile) }
        let started = Date()
        await #expect(throws: CodexAppServerError.timedOut) {
            try await CodexAppServerClient(executable: fake, timeout: 0.5).readRateLimits()
        }
        #expect(Date().timeIntervalSince(started) < 3)
        try await Task.sleep(for: .milliseconds(2000))
        #expect(!isAlive(pidFile))
    }

    @Test func reportsAnEarlyExit() async throws {
        let fake = try script("echo 'not logged in' >&2\nexit 2\n")
        defer { try? FileManager.default.removeItem(at: fake) }
        do {
            _ = try await CodexAppServerClient(executable: fake, timeout: 5).readRateLimits()
            Issue.record("expected failure")
        } catch let error as CodexAppServerError {
            if case .exited(let status, _) = error { #expect(status == 2) } else {
                // The write to a closed stdin can win the race; either way it fails fast.
                #expect(error == .launchFailed("stdin closed"))
            }
        }
    }
}

private extension CodexUsageMapper.Mapped {
    var session: UsageWindow? { windows.first { $0.kind == .session } }
}
