import Foundation

struct AntigravityClient: Sendable {
    let store: AccountStore
    var usage: (@Sendable (UUID) async throws -> Data)? = nil

    func fetch(_ id: UUID) async throws -> UsageSnapshot {
        let lease = try store.claudeLease(id)
        defer { withExtendedLifetime(lease) {} }
        let home = AntigravityAuth.home(id, store: store)
        _ = try AntigravityAuth.identity(AntigravityAuth.tokenData(home))
        let data: Data
        if let usage { data = try await usage(id) }
        else {
            let executable = try AntigravityAuth.executable()
            try await AntigravityAuth.checkVersion(executable, home: home)
            data = try await ScopedCLI.run(executable: executable, arguments: AntigravityAuth.usageArguments,
                                           environment: AntigravityAuth.environment(home), directory: home, timeout: 45)
        }
        return try Self.snapshot(data, identity: AntigravityAuth.identity(AntigravityAuth.tokenData(home)))
    }

    static func snapshot(_ data: Data, identity: AccountIdentity?, now: Date = Date()) throws -> UsageSnapshot {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["status"] as? String == "SUCCESS",
              let command = root["command"] as? [String: Any], command["name"] as? String == "usage",
              let groups = (command["data"] as? [String: Any])?["groups"] as? [[String: Any]],
              groups.count <= 20 else { throw MonitorError.invalidResponse }
        var metrics: [UsageMetric] = []
        for group in groups {
            guard let name = text(group["name"]), let buckets = group["buckets"] as? [[String: Any]], buckets.count <= 20 else { continue }
            // Keep each group together and put its session meter before its weekly meter.
            for bucket in buckets.filter({ $0["window"] as? String == "5h" }) + buckets.filter({ $0["window"] as? String == "weekly" }) {
                let window: String
                switch bucket["window"] as? String {
                case "5h": window = "5-hour"
                case "weekly": window = "Weekly"
                default: continue
                }
                let fraction = (bucket["remaining_fraction"] as? NSNumber).flatMap { number -> Double? in
                    guard CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite,
                          (0...1).contains(number.doubleValue) else { return nil }
                    return number.doubleValue
                }
                let reset = (bucket["reset_time"] as? String).flatMap(parseDate)
                metrics.append(.init(title: "\(name) · \(window)", kind: .quota, value: fraction.map { $0 * 100 },
                                     resetsAt: reset.flatMap { $0 > now ? $0 : nil }))
            }
        }
        guard !metrics.isEmpty else { throw MonitorError.invalidResponse }
        return UsageSnapshot(identity: identity, metrics: metrics, fetchedAt: now)
    }

    private static func text(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text.count <= 64 else { return nil }
        return text
    }

    private static func parseDate(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}

enum AntigravityAuth {
    static let usageArguments = ["usage", "--json"]
    static let loginArguments = ["acp", "--login"]
    static let callback = "https://antigravity.google/oauth-callback"
    private static let upgrade = MonitorError.unsupported("Install Antigravity CLI 1.5.27 or later to connect this account.")

    static func executable() throws -> URL {
        let paths = ["/opt/homebrew/bin/agy", "/usr/local/bin/agy",
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path]
        guard let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw upgrade
        }
        return URL(fileURLWithPath: path)
    }

    static func home(_ id: UUID, store: AccountStore) -> URL {
        store.profile(id).deletingLastPathComponent().appendingPathComponent("home")
    }

    static func environment(_ home: URL) -> [String: String] {
        // SSH requests the manual OAuth prompt; it does not isolate the macOS Keychain.
        return ["HOME": home.path, "SSH_TTY": "headroom", "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "true",
                "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                "AGY_CLI_DISABLE_AUTO_UPDATE": "true", "BROWSER": "/usr/bin/false", "TERM": "dumb", "NO_COLOR": "1"]
    }

    static func checkVersion(_ executable: URL, home: URL) async throws {
        let data = try await ScopedCLI.run(executable: executable, arguments: ["--version"],
                                           environment: environment(home), directory: home, timeout: 5)
        let parts = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        // This is the first version we checked for both CLI commands and explicit file storage.
        guard parts.count == 3, parts[0] == "1", let minor = Int(parts[1]), let patch = Int(parts[2]),
              patch >= 0, minor > 5 || (minor == 5 && patch >= 27) else { throw upgrade }
    }

    static func finishLogin(_ staging: URL, id: UUID, store: AccountStore) throws {
        guard let identity = try identity(tokenData(staging)) else { throw MonitorError.invalidResponse }
        let accounts = try store.load()
        guard let index = accounts.firstIndex(where: { $0.id == id && $0.provider == .antigravity }) else {
            throw MonitorError.invalidProfile
        }
        if let previous = accounts[index].identity, !previous.matches(identity) { throw MonitorError.identityChanged }
        guard !accounts.contains(where: { $0.id != id && $0.provider == .antigravity && $0.identity?.matches(identity) == true }) else {
            throw MonitorError.duplicateAccount
        }
        // Bind before promoting credentials. An interruption between writes leaves the account
        // bound to the correct subject even if it still needs to reconnect.
        var bound = accounts
        bound[index].identity = identity
        try store.save(bound)
        guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, home(id, store: store).path, UInt32(RENAME_SWAP)) == 0 else {
            try store.save(accounts)
            throw MonitorError.invalidProfile
        }
    }

    static func tokenData(_ home: URL) throws -> Data {
        var fd = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? MonitorError.signInRequired : .invalidProfile }
        defer { close(fd) }
        for component in [".gemini", "antigravity-cli"] {
            let next = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw errno == ENOENT ? MonitorError.signInRequired : .invalidProfile }
            close(fd)
            fd = next
        }
        let file = openat(fd, "jetski-standalone-oauth-token", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw errno == ENOENT ? MonitorError.signInRequired : .invalidProfile }
        defer { close(file) }
        var attributes = stat()
        guard fstat(file, &attributes) == 0, attributes.st_uid == geteuid(), attributes.st_mode & 0o022 == 0,
              attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size <= 1_048_576 else { throw MonitorError.invalidProfile }
        do { return try FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: 1_048_577) ?? Data() }
        catch { throw MonitorError.invalidProfile }
    }

    // Reads only identity claims. The token itself stays with agy, which owns refresh.
    static func identity(_ data: Data) throws -> AccountIdentity? {
        guard let file = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = file["token"] as? [String: Any],
              let access = token["access_token"] as? String, !access.isEmpty,
              (token["refresh_token"] as? String)?.isEmpty == false else { throw MonitorError.signInRequired }
        guard let idToken = file["id_token"] as? String, !idToken.isEmpty else { return nil }
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw MonitorError.invalidResponse }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let decoded = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any],
              let subject = claims["sub"] as? String, !subject.isEmpty, subject.count <= 256 else { throw MonitorError.invalidResponse }
        return AccountIdentity(accountID: subject, organizationID: "", email: claims["email"] as? String ?? "")
    }
}
