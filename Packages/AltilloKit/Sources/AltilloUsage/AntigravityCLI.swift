import Darwin
import Foundation
import Synchronization

// Official Antigravity CLI (`agy` >= 1.5.22) runner and isolated per-account profile store.
//
// Adapted from openusage (MIT), Sources/OpenUsage/Providers/Antigravity/{AntigravityCLI,AntigravityLogin,
// AntigravityProfiles}.swift @487ab2dfb5 (v0.8.2-beta.4, PRs #1767, #1778, #1787).
// Third-party apps must not read Antigravity's internal language server or OAuth tokens directly, and must only
// invoke `agy usage --json` on manual refresh (see google-antigravity/antigravity-cli#2053).
// See ThirdPartyNotices/README.md.

public enum AntigravityCLIError: Error, Sendable, Equatable {
    /// `agy` is missing or older than 1.5.22.
    case notInstalled
    /// Profile missing, tampered, or `agy` reported the sign-in is no longer valid.
    case signInExpired
    case cancelled
    case invalidCode
    case invalidResponse
    case timedOut
    case failed(String)
}

public protocol AntigravityUsageReading: Sendable {
    func usage(profile: UUID) async throws -> Data
}

/// Manages private `agy` CLI profiles under `~/Library/Application Support/Altillo/Antigravity/` and invokes
/// `agy acp --login --disable-telemetry` / `agy usage --json` without touching the user's shared Keychain or `~/.gemini`.
public struct AntigravityCLI: AntigravityUsageReading, Sendable {
    public static let minimumVersion = (1, 5, 22)
    public static let installURL = URL(string: "https://antigravity.google/docs/cli/getting-started")!

    public var root: URL
    public var executable: URL?
    public var loginTimeout: Duration

    private static let running = Mutex<[URL: [Process]]>([:])

    public init(
        root: URL = URL.applicationSupportDirectory.appending(path: "Altillo/Antigravity", directoryHint: .isDirectory),
        executable: URL? = AntigravityCLI.locateExecutable(),
        loginTimeout: Duration = .seconds(600)
    ) {
        self.root = root
        self.executable = executable
        self.loginTimeout = loginTimeout
    }

    public static func locateExecutable(
        fileManager: FileManager = .default,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL? {
        [
            home.appending(path: ".local/bin/agy"),
            URL(filePath: "/opt/homebrew/bin/agy"),
            URL(filePath: "/usr/local/bin/agy"),
        ].first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    public func home(_ profile: UUID) -> URL {
        root.appending(path: profile.uuidString, directoryHint: .isDirectory)
    }

    public func create(profile: UUID) throws {
        do {
            try checkRoot(create: true)
            try FileManager.default.createDirectory(
                at: home(profile), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw AntigravityCLIError.failed("Altillo couldn't create a private Antigravity sign-in folder.")
        }
    }

    public func remove(profile: UUID) throws {
        try Self.running.withLock { running in
            let directory = home(profile)
            for process in running.removeValue(forKey: directory) ?? [] { Self.stop(process) }
            do {
                try checkRoot()
                try FileManager.default.removeItem(at: directory)
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                return
            } catch {
                throw AntigravityCLIError.failed("Altillo couldn't remove the private Antigravity sign-in folder.")
            }
        }
    }

    public func usage(profile: UUID) async throws -> Data {
        try await run(["usage", "--json"], profile: profile, timeout: .seconds(30))
    }

    /// Verifies `agy >= 1.5.22`, launches `agy acp --login --disable-telemetry` in the isolated profile, yields
    /// the validated Google OAuth URL, writes the pasted authorization code, and returns the signed-in email if reported.
    public func signIn(
        profile: UUID,
        onAuthorizationURL: @Sendable (URL) async -> Void,
        pastedCode: AsyncStream<String>
    ) async throws -> String? {
        let versionData = try await run(["--version"], profile: profile, timeout: .seconds(5))
        guard Self.isSupportedVersion(String(decoding: versionData, as: UTF8.self)) else {
            throw AntigravityCLIError.notInstalled
        }
        let output = try await run(
            ["acp", "--login", "--disable-telemetry"], profile: profile, timeout: loginTimeout,
            pastedCode: pastedCode, onAuthorizationURL: onAuthorizationURL
        )
        return Self.email(in: output)
    }

    // MARK: - Validation helpers

    public static func isSupportedVersion(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]) else {
            return false
        }
        return (major, minor, patch) >= minimumVersion
    }

    public static func authorizationURL(in output: Data) throws -> URL? {
        for line in String(decoding: output, as: UTF8.self).components(separatedBy: "\n").dropLast() {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains("/o/oauth2/") else { continue }
            guard let url = URL(string: text, encodingInvalidCharacters: false),
                  url.scheme == "https", url.host == "accounts.google.com", url.port == nil,
                  url.user == nil, url.password == nil, url.fragment == nil,
                  ["/o/oauth2/auth", "/o/oauth2/v2/auth"].contains(url.path),
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.filter({ $0.name == "redirect_uri" }).map(\.value) == ["https://antigravity.google/oauth-callback"]
            else {
                throw AntigravityCLIError.invalidResponse
            }
            return url
        }
        return nil
    }

    public static func email(in output: Data) -> String? {
        for line in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("Logged in as "), line.hasSuffix(".") else { continue }
            let address = line.dropFirst("Logged in as ".count).dropLast()
            guard address.count <= 254, !address.contains(where: \.isWhitespace),
                  address.split(separator: "@", omittingEmptySubsequences: false).count == 2,
                  !address.hasPrefix("@"), !address.hasSuffix("@") else { return nil }
            return String(address)
        }
        return nil
    }

    // MARK: - Profile safety & recovery

    public func checkRoot(create: Bool = false) throws {
        let fm = FileManager.default
        for directory in [root.deletingLastPathComponent(), root] {
            if create {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            }
            let attributes = try fm.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  attributes[.ownerAccountID] as? UInt32 == getuid(),
                  let mode = attributes[.posixPermissions] as? Int, mode & 0o022 == 0 else {
                throw AntigravityCLIError.signInExpired
            }
        }
    }

    public func checkHome(_ directory: URL) throws {
        try checkRoot()
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.posixPermissions] as? Int == 0o700,
              attributes[.ownerAccountID] as? UInt32 == getuid() else {
            throw AntigravityCLIError.signInExpired
        }
        var pendingLog: String?
        var directories = [(directory, "")]
        while let (parent, prefix) = directories.popLast() {
            for entry in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
                let path = prefix + entry.lastPathComponent
                let info = try fm.attributesOfItem(atPath: entry.path)
                switch info[.type] as? FileAttributeType {
                case .typeDirectory:
                    directories.append((entry, path + "/"))
                case .typeRegular where info[.referenceCount] as? Int == 1:
                    if path == pendingLog { pendingLog = nil }
                case .typeSymbolicLink where path == ".gemini/antigravity-cli/cli.log":
                    // agy links cli.log to its current log. Verify the target file on descent without following the link.
                    let target = try fm.destinationOfSymbolicLink(atPath: entry.path)
                    guard target.wholeMatch(of: #/log/cli-[0-9]{8}_[0-9]{6}\.log/#) != nil else {
                        throw AntigravityCLIError.signInExpired
                    }
                    pendingLog = prefix + target
                default:
                    throw AntigravityCLIError.signInExpired
                }
            }
        }
        guard pendingLog == nil else { throw AntigravityCLIError.signInExpired }
    }

    private func pending(_ id: UUID) -> URL {
        home(id).appending(path: ".altillo-pending")
    }

    public func markPending(_ id: UUID) throws {
        try checkHome(home(id))
        try Data().write(to: pending(id), options: .withoutOverwriting)
    }

    public func accept(_ id: UUID) throws {
        try checkHome(home(id))
        try? FileManager.default.removeItem(at: pending(id))
    }

    /// Cleans up leftover pending profiles from interrupted sign-ins that were never committed to Keychain.
    public func recoverInterruptedSignIns(activeProfileIDs: Set<UUID>) {
        let fm = FileManager.default
        guard (try? checkRoot()) != nil,
              let names = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        for name in names {
            guard let id = UUID(uuidString: name), name == id.uuidString,
                  (try? fm.attributesOfItem(atPath: home(id).path)[.type] as? FileAttributeType) == .typeDirectory,
                  (try? fm.attributesOfItem(atPath: pending(id).path)[.type] as? FileAttributeType) == .typeRegular
            else { continue }
            if activeProfileIDs.contains(id) {
                try? accept(id)
            } else {
                try? remove(profile: id)
            }
        }
    }

    // MARK: - Process execution

    private func run(
        _ arguments: [String], profile: UUID, timeout: Duration,
        pastedCode: AsyncStream<String>? = nil,
        onAuthorizationURL: @Sendable (URL) async -> Void = { _ in }
    ) async throws -> Data {
        try Task.checkCancellation()
        guard let executable else { throw AntigravityCLIError.notInstalled }
        let directory = home(profile)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        // File storage keeps Altillo's private agy sign-in out of the shared Keychain and ~/.gemini.
        process.environment = [
            "HOME": directory.path,
            "PATH": "/usr/bin:/bin",
            "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1",
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true",
        ]
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = pastedCode == nil ? FileHandle.nullDevice : input
        process.standardOutput = output
        process.standardError = errors
        for handle in [output.fileHandleForReading, errors.fileHandleForReading, input.fileHandleForWriting] {
            guard fcntl(handle.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else {
                throw AntigravityCLIError.failed("Antigravity CLI couldn't start.")
            }
        }
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw AntigravityCLIError.failed("Antigravity CLI couldn't start.")
        }

        try Self.running.withLock { running in
            do { try checkHome(directory) } catch { throw AntigravityCLIError.signInExpired }
            do { try process.run() } catch { throw AntigravityCLIError.notInstalled }
            running[directory, default: []].append(process)
        }
        defer {
            Self.running.withLock { running in
                Self.stop(process)
                running[directory]?.removeAll { $0 === process }
                if running[directory]?.isEmpty == true { running[directory] = nil }
            }
        }

        let deadline = ContinuousClock.now + timeout
        var stdout = Data(), stderr = Data()
        var sentCode = false
        while true {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw AntigravityCLIError.timedOut }
            let exited = !process.isRunning
            try Self.drain(output.fileHandleForReading, into: &stdout)
            try Self.drain(errors.fileHandleForReading, into: &stderr)
            if exited { break }
            if let pastedCode, !sentCode, let url = try Self.authorizationURL(in: stdout) {
                await onAuthorizationURL(url)
                let code = try await Self.waitForCode(pastedCode, process: process, deadline: deadline)
                do {
                    try input.fileHandleForWriting.write(contentsOf: Data((code + "\n").utf8))
                    try input.fileHandleForWriting.close()
                } catch {
                    throw AntigravityCLIError.failed("Antigravity CLI couldn't complete sign-in.")
                }
                sentCode = true
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderr, as: UTF8.self)
            if message.contains(#"unexpected argument "usage""#) { throw AntigravityCLIError.notInstalled }
            if message.contains("Please sign in to view account usage") { throw AntigravityCLIError.signInExpired }
            if pastedCode != nil {
                throw AntigravityCLIError.failed("Antigravity couldn't sign you in. Try signing in again.")
            }
            throw AntigravityCLIError.failed("Antigravity CLI couldn't complete the request. Try again.")
        }
        guard pastedCode == nil || sentCode else { throw AntigravityCLIError.invalidResponse }
        return stdout
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard kill(pid, SIGKILL) == 0 else { return }
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
    }

    private static func drain(_ handle: FileHandle, into data: inout Data) throws {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(handle.fileDescriptor, &bytes, bytes.count)
            if count == 0 || (count < 0 && errno == EAGAIN) { return }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, data.count + count <= 4_194_304 else {
                throw AntigravityCLIError.failed("Antigravity CLI output exceeded limit.")
            }
            data.append(contentsOf: bytes.prefix(count))
        }
    }

    private static func waitForCode(
        _ input: AsyncStream<String>, process: Process, deadline: ContinuousClock.Instant
    ) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { tasks in
            defer { tasks.cancelAll() }
            tasks.addTask {
                var iterator = input.makeAsyncIterator()
                guard let value = await iterator.next() else {
                    try Task.checkCancellation()
                    throw AntigravityCLIError.cancelled
                }
                let code = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !code.isEmpty, code.utf8.count <= 8192, !code.contains(where: \.isNewline) else {
                    throw AntigravityCLIError.invalidCode
                }
                return code
            }
            tasks.addTask {
                while process.isRunning {
                    guard ContinuousClock.now < deadline else { throw AntigravityCLIError.timedOut }
                    try await Task.sleep(for: .milliseconds(200))
                }
                throw AntigravityCLIError.failed("Antigravity CLI exited before sign-in finished.")
            }
            guard let code = try await tasks.next() else { throw AntigravityCLIError.cancelled }
            return code
        }
    }
}
