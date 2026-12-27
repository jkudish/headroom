import Darwin
import Foundation

// The same kernel lock protects login, renewal and removal, including another Headroom process.
final class ClaudeCredentialLease: Sendable {
    private let descriptor: Int32

    init(file: URL) throws {
        let fd = open(file.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MonitorError.invalidProfile }
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_uid == getuid(), attributes.st_nlink == 1 else {
            close(fd)
            throw MonitorError.invalidProfile
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw MonitorError.loginBusy
        }
        descriptor = fd
    }

    deinit { close(descriptor) }
}

struct ClaudeAuth: Sendable {
    static let helperLifetime: TimeInterval = 120
    // Claude Code 2.1.348 reports a refused refresh token only as an HTTP status in its error text.
    static let refusedToken = #"status code 40[01]\b"#
    let store: AccountStore
    let read: @Sendable (UUID) async throws -> Data
    let renew: @Sendable (UUID, [String: String]) async throws -> Void

    init(store: AccountStore) {
        self.store = store
        read = { id in
            if try store.hasDurableClaudeAccess(id) { return try await Self.brokeredRead(id, store: store) }
            return try store.credentialData(id)
        }
        renew = { id, environment in
            let paths = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/claude").path,
                         "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            guard let executable = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw MonitorError.helperMissing
            }
            // Deliberately detached: dismissing a view must not kill a rotating-token write.
            _ = try await Task.detached {
                try await ScopedCLI.run(executable: URL(fileURLWithPath: executable),
                    arguments: ["auth", "login", "--claudeai"], environment: environment,
                    directory: store.profile(id), timeout: Self.helperLifetime,
                    rejection: Self.refusedToken)
            }.value
        }
    }

    init(store: AccountStore, read: @escaping @Sendable (UUID) async throws -> Data,
         renew: @escaping @Sendable (UUID, [String: String]) async throws -> Void) {
        self.store = store
        self.read = read
        self.renew = renew
    }

    func credential(_ id: UUID, rejectedToken: String? = nil) async throws -> Credential {
        let lease = try store.claudeLease(id)
        defer { withExtendedLifetime(lease) {} }
        let data = try await read(id)
        let credential = try Credential.decode(data, allowExpired: true)
        let expiresSoon = credential.expiresAt.map { $0 / 1000 <= Date().timeIntervalSince1970 + 900 } ?? false
        let rejected = rejectedToken == credential.accessToken
        if !expiresSoon && !rejected { return try Credential.decode(data) }
        do { return try await renewed(id, data: data, credential: credential, rejected: rejected) }
        catch {
            // Renewal starts early, so a failed attempt can wait while the current token still works.
            if !rejected, let current = try? Credential.decode(data) { return current }
            throw error
        }
    }

    private func renewed(_ id: UUID, data: Data, credential: Credential, rejected: Bool) async throws -> Credential {
        struct Root: Decodable {
            struct OAuth: Decodable { let refreshToken: String? }
            let claudeAiOauth: OAuth
        }
        guard let refresh = try? JSONDecoder().decode(Root.self, from: data).claudeAiOauth.refreshToken,
              !refresh.isEmpty, let scopes = credential.scopes, !scopes.isEmpty else {
            if rejected { throw MonitorError.signInRequired }
            return try Credential.decode(data)
        }
        // Old accounts retain their direct Keychain path until explicit account-scoped consent.
        guard try store.hasDurableClaudeAccess(id) else { throw MonitorError.keychainUnavailable }
        // The lease ends with Headroom, but a helper can outlive it. A leftover marker means one may still be
        // saving a rotated token, so wait out its lifetime before sending the same refresh token again.
        let marker = store.profile(id).appendingPathComponent("renewal.json")
        if let attributes = try? FileManager.default.attributesOfItem(atPath: marker.path) {
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw MonitorError.invalidProfile }
            if let started = attributes[.modificationDate] as? Date, abs(started.timeIntervalSinceNow) < Self.helperLifetime {
                throw MonitorError.loginBusy
            }
        }
        var environment = try store.helperEnvironment(id)
        environment["CLAUDE_CODE_OAUTH_REFRESH_TOKEN"] = refresh
        environment["CLAUDE_CODE_OAUTH_SCOPES"] = scopes.joined(separator: " ")
        try Data("{}".utf8).write(to: marker, options: .atomic)
        defer { try? FileManager.default.removeItem(at: marker) }
        var failure = MonitorError.renewalUnconfirmed
        do { try await renew(id, environment) }
        catch MonitorError.helperMissing { throw MonitorError.helperMissing }
        catch MonitorError.signInRequired { failure = .signInRequired }
        // Retrying cannot cost the user more than giving up: if the token was spent, the provider rejects it
        // and they sign in, which is the only other way forward.
        catch { failure = .renewalFailed }
        // A failed or terminated helper may still have persisted a rotated credential.
        // If the read itself fails, the next check rereads the store before any exchange.
        guard let updatedData = try? await read(id) else { throw MonitorError.renewalFailed }
        guard let updated = try? Credential.decode(updatedData),
              let expiration = updated.expiresAt, expiration / 1000 > Date().timeIntervalSince1970 + 30,
              updated.accessToken != credential.accessToken else { throw failure }
        return updated
    }

    static func grantDurableAccess(_ id: UUID, store: AccountStore) async throws {
        let lease = try store.claudeLease(id)
        defer { withExtendedLifetime(lease) {} }
        _ = try Credential.decode(try await brokeredRead(id, store: store, timeout: 120), allowExpired: true)
        try store.enableDurableClaudeAccess(id)
    }

    private static func brokeredRead(_ id: UUID, store: AccountStore, timeout: TimeInterval = 5) async throws -> Data {
        // Never use an ambient service, unscoped login, shell, or user-supplied keychain name.
        let environment = try store.helperEnvironment(id)
        do {
            let data = try await ScopedCLI.run(executable: URL(fileURLWithPath: "/usr/bin/security"),
                arguments: ["find-generic-password", "-a", NSUserName(), "-s", store.keychainService(id), "-w"],
                environment: environment, directory: store.profile(id), timeout: timeout, notFoundStatus: 44)
            guard data.count <= 65_536, data.first == UInt8(ascii: "{") else { throw MonitorError.keychainUnavailable }
            return data
        } catch MonitorError.signInRequired { return try store.credentialFile(id) }
        catch { throw MonitorError.keychainUnavailable }
    }
}
