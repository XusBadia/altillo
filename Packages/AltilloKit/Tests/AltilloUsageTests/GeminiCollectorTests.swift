import AltilloCore
import Foundation
import Testing
@testable import AltilloUsage

enum AntigravityFixtures {
    static let usageJSON = """
    {
      "status": "SUCCESS",
      "command": {
        "name": "usage",
        "data": {
          "groups": [
            {
              "buckets": [
                {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1.0, "reset_time": "1970-01-01T00:00:00Z"},
                {"id": "3p-5h", "window": "5h", "remaining_fraction": 0.4, "reset_time": "2026-12-10T15:30:00Z"}
              ]
            },
            {
              "buckets": [
                {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75, "reset_time": "2026-12-10T16:00:00Z"},
                {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.9, "reset_time": "2026-12-17T07:00:00Z"},
                {"id": "gemini-argon-wtu-weekly", "window": "weekly", "remaining_fraction": 0.5, "reset_time": "2026-12-17T07:00:00Z"}
              ]
            }
          ]
        }
      }
    }
    """
}

struct FakeAntigravityReader: AntigravityUsageReading {
    var result: Result<Data, Error>
    func usage(profile: UUID) async throws -> Data { try result.get() }
}

struct AntigravityMapperTests {
    @Test func mapsAllFiveBucketsInCanonicalOrderAndDropsEpochReset() throws {
        let windows = try #require(AntigravityUsageMapper.map(Data(AntigravityFixtures.usageJSON.utf8)))
        #expect(windows.map(\.id) == ["session", "weekly", "argon-weekly", "other-session", "other-weekly"])
        #expect(windows.map(\.label) == ["Session", "Week", "Argon week", "Other 5h", "Other week"])
        #expect(windows.map { ($0.used * 100).rounded() } == [25, 10, 50, 60, 0])
        #expect(windows[0].resetsAt == iso("2026-12-10T16:00:00Z"))
        #expect(windows[4].resetsAt == nil) // 1970 epoch becomes nil
    }

    @Test func skipsDisabledAndUnknownBucketsAndRejectsInvalidData() throws {
        let partial = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
          {"id":"gemini-5h","window":"5h","remaining_fraction":0.25,"reset_time":"2026-12-10T16:00:00Z"},
          {"id":"gemini-weekly","window":"weekly","disabled":true,"remaining_fraction":0.9},
          {"id":"future-bucket","window":"5h","remaining_fraction":0.5}
        ]}]}}}
        """
        let windows = try #require(AntigravityUsageMapper.map(Data(partial.utf8)))
        #expect(windows.map(\.id) == ["session"])
        #expect(windows[0].used == 0.75)

        // Wrong window type or out-of-range fraction fails mapping.
        let wrongWindow = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","window":"weekly","remaining_fraction":0.5}]}]}}}"#
        #expect(AntigravityUsageMapper.map(Data(wrongWindow.utf8)) == nil)
        let badFraction = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":1.5}]}]}}}"#
        #expect(AntigravityUsageMapper.map(Data(badFraction.utf8)) == nil)
        #expect(AntigravityUsageMapper.map(Data(#"{"status":"ERROR"}"#.utf8)) == nil)
    }
}

struct AntigravityCLIValidationTests {
    @Test func checksMinimumVersion() {
        #expect(AntigravityCLI.isSupportedVersion("1.5.22\n"))
        #expect(AntigravityCLI.isSupportedVersion("1.6.0"))
        #expect(AntigravityCLI.isSupportedVersion("2.0.0"))
        #expect(!AntigravityCLI.isSupportedVersion("1.5.21"))
        #expect(!AntigravityCLI.isSupportedVersion("1.4.99"))
        #expect(!AntigravityCLI.isSupportedVersion("not-a-version"))
    }

    @Test func validatesOAuthURLAndExtractsEmail() throws {
        let valid = "Open this URL:\nhttps://accounts.google.com/o/oauth2/v2/auth?client_id=abc&redirect_uri=https://antigravity.google/oauth-callback\nEnter code:\n"
        let url = try #require(try AntigravityCLI.authorizationURL(in: Data(valid.utf8)))
        #expect(url.host == "accounts.google.com")

        let spoofed = "https://evil.example/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback\n"
        #expect(throws: AntigravityCLIError.invalidResponse) {
            _ = try AntigravityCLI.authorizationURL(in: Data(spoofed.utf8))
        }

        let loginOut = "Authentication complete.\nLogged in as dev@example.com.\n"
        #expect(AntigravityCLI.email(in: Data(loginOut.utf8)) == "dev@example.com")
    }

    @Test func checkHomeAllowsAgyLogSymlink() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "altillo-agy-test-\(UUID().uuidString)/Antigravity", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let cli = AntigravityCLI(root: root, executable: nil)
        let id = UUID()
        try cli.create(profile: id)
        let cliDir = cli.home(id).appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory)
        let logDir = cliDir.appending(path: "log", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appending(path: "cli-20261208_082717.log")
        try Data("ok".utf8).write(to: logFile)
        try FileManager.default.createSymbolicLink(
            atPath: cliDir.appending(path: "cli.log").path,
            withDestinationPath: "log/cli-20261208_082717.log"
        )
        try cli.checkHome(cli.home(id))

        // An unexpected symlink fails verification.
        try FileManager.default.createSymbolicLink(
            atPath: cli.home(id).appending(path: "escape").path,
            withDestinationPath: "/etc/passwd"
        )
        #expect(throws: AntigravityCLIError.signInExpired) {
            try cli.checkHome(cli.home(id))
        }
    }
}

struct GeminiCollectorTests {
    @Test func isManualOnlyAndReadsFromPrivateProfile() async {
        let id = UUID()
        let collector = GeminiCollector(
            reader: FakeAntigravityReader(result: .success(Data(AntigravityFixtures.usageJSON.utf8))),
            profileID: { id },
            availability: { true }
        )
        #expect(collector.refreshesManuallyOnly)
        #expect(collector.displayName == "Antigravity")
        #expect(await collector.isAvailable())
        let usage = await collector.fetch(previous: nil, now: referenceNow)
        #expect(usage.problem == nil)
        #expect(usage.windows.count == 5)
        #expect(usage.session?.used == 0.25)
    }

    @Test func mapsCLIErrorsToUsageProblems() async {
        let id = UUID()
        let missingCLI = GeminiCollector(
            reader: FakeAntigravityReader(result: .failure(AntigravityCLIError.notInstalled)),
            profileID: { id }, availability: { true }
        )
        let missing = await missingCLI.fetch(previous: nil, now: referenceNow)
        #expect(missing.problem == .unreachable("Install Antigravity CLI (agy) 1.5.22 or later"))

        let expiredCLI = GeminiCollector(
            reader: FakeAntigravityReader(result: .failure(AntigravityCLIError.signInExpired)),
            profileID: { id }, availability: { true }
        )
        let expired = await expiredCLI.fetch(previous: nil, now: referenceNow)
        #expect(expired.problem == .sessionExpired)

        let disconnected = GeminiCollector(
            reader: FakeAntigravityReader(result: .success(Data())),
            profileID: { nil }, availability: { false }
        )
        #expect(await disconnected.fetch(previous: nil, now: referenceNow).problem == .notSignedIn)
    }
}
