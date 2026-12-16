import Foundation
import Observation

@MainActor @Observable
final class LoginController {
    private(set) var accountID: UUID?
    private(set) var authorizationURL: URL?
    private(set) var deviceCode: String?
    private(set) var provider: Provider = .claude
    private(set) var error: String?
    private(set) var submitted = false
    private var process: Process?
    private var input: Pipe?
    private var output: Pipe?
    private var buffer = ""
    private var attempt: UUID?
    private var preparation: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var stagedLogins: Set<UUID> = []
    private var onCleanup: (() -> Void)?

    func afterAntigravityCleanup(_ completion: @escaping () -> Void) -> Bool {
        guard !stagedLogins.isEmpty else { return false }
        onCleanup = completion
        return true
    }

    private func cleanStaging(_ staging: URL, attempt: UUID) {
        try? FileManager.default.removeItem(at: staging)
        stagedLogins.remove(attempt)
        if stagedLogins.isEmpty {
            let completion = onCleanup
            onCleanup = nil
            completion?()
        }
    }

    func start(_ id: UUID, provider: Provider = .claude, store: AccountStore,
               antigravityExecutable: URL? = nil,
               completion: @escaping @MainActor (UUID) -> Void) throws {
        guard process == nil else { throw MonitorError.loginBusy }
        guard provider.usesHelper || provider == .grok else { throw MonitorError.invalidProfile }
        let helper = provider == .grok ? "grok" : provider == .codex ? "codex" : "claude"
        let paths = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(helper)").path,
                     "/opt/homebrew/bin/\(helper)", "/usr/local/bin/\(helper)"]
        let executable = provider == .grok ? try GrokAuth.executable().path : provider == .antigravity ? try (antigravityExecutable ?? AntigravityAuth.executable()).path : paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        guard let executable else {
            throw MonitorError.unsupported("Install \(provider.title)'s official CLI at ~/.local/bin/\(helper) or with Homebrew.")
        }
        let lease = [.claude, .antigravity].contains(provider) ? try store.claudeLease(id) : nil
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let attempt = UUID()
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw MonitorError.helperFailed }
        let staging: URL? = if provider == .antigravity {
            store.profile(id).deletingLastPathComponent().appendingPathComponent("login-\(attempt.uuidString)")
        } else { nil }
        if let staging {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            stagedLogins.insert(attempt)
        }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = provider == .grok ? ["login", "--oauth"] : provider == .antigravity ? AntigravityAuth.loginArguments : provider == .codex ? CodexAuth.loginArguments : ["auth", "login", "--claudeai"]
        process.environment = try staging.map(AntigravityAuth.environment) ?? (provider == .grok ? GrokAuth.environment(id, store: store) : provider == .codex ? CodexAuth.environment(id, store: store) : store.helperEnvironment(id))
        process.currentDirectoryURL = staging ?? store.profile(id)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            Task { @MainActor in self?.receive(data, attempt: attempt) }
        }
        process.terminationHandler = { [weak self] process in
            let succeeded = process.terminationStatus == 0
            Task { @MainActor [weak self] in
                defer {
                    if let staging { self?.cleanStaging(staging, attempt: attempt) }
                    withExtendedLifetime(lease) {}
                }
                guard let self, self.attempt == attempt else { return }
                let submitted = self.submitted
                self.finish()
                if succeeded {
                    do {
                        if provider == .claude { try store.enableDurableClaudeAccess(id) }
                        if let staging {
                            guard submitted else { throw MonitorError.helperFailed }
                            try AntigravityAuth.finishLogin(staging, id: id, store: store)
                        }
                        completion(id)
                    } catch { self.error = (error as? MonitorError ?? .invalidProfile).localizedDescription }
                } else { self.error = MonitorError.helperFailed.localizedDescription }
            }
        }
        self.process = process
        self.input = input
        self.output = output
        self.attempt = attempt
        self.provider = provider
        accountID = id
        authorizationURL = nil
        deviceCode = nil
        error = nil
        submitted = false
        if let staging {
            let binary = URL(fileURLWithPath: executable)
            preparation = Task { [weak self] in
                do {
                    try await AntigravityAuth.checkVersion(binary, home: staging)
                    try Task.checkCancellation()
                    try process.run()
                    self?.preparation = nil
                    self?.deadline = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(180)) } catch { return }
                        guard let self, self.attempt == attempt else { return }
                        self.cancel()
                        self.error = MonitorError.helperFailed.localizedDescription
                    }
                } catch {
                    self?.cleanStaging(staging, attempt: attempt)
                    if let self, self.attempt == attempt {
                        self.finish()
                        self.error = (error as? MonitorError ?? .helperFailed).localizedDescription
                    }
                }
                withExtendedLifetime(lease) {}
            }
            return
        }
        do { try process.run() }
        catch { finish(); throw MonitorError.helperFailed }
    }

    func submit(_ code: String) throws {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        // Google authorization codes contain slashes; Claude codes contain #.
        let pattern = provider == .antigravity ? #"^[A-Za-z0-9_.\-/]+$"# : #"^[A-Za-z0-9_.\-#]+$"#
        guard [.claude, .antigravity].contains(provider), !submitted, process?.isRunning == true, let input,
              !code.isEmpty, code.utf8.count <= 4096,
              code.range(of: pattern, options: .regularExpression) != nil else {
            throw MonitorError.invalidCode
        }
        do { try input.fileHandleForWriting.write(contentsOf: Data((code + "\n").utf8)) }
        catch { throw MonitorError.helperFailed }
        submitted = true
        authorizationURL = nil
        buffer = ""
    }

    func cancel() {
        let running = process
        let antigravity = provider == .antigravity
        finish()
        if let running, running.isRunning {
            if antigravity {
                // agy runs directly, so cancellation cannot leave a PTY child writing staging.
                Darwin.kill(running.processIdentifier, SIGKILL)
            } else { running.terminate() }
        }
    }

    private func finish() {
        attempt = nil
        preparation?.cancel()
        preparation = nil
        deadline?.cancel()
        deadline = nil
        output?.fileHandleForReading.readabilityHandler = nil
        // A cancelled helper keeps the credential lease until its process really exits.
        if provider != .antigravity && process?.isRunning != true { process?.terminationHandler = nil }
        try? input?.fileHandleForWriting.close()
        try? output?.fileHandleForReading.close()
        process = nil
        input = nil
        output = nil
        accountID = nil
        authorizationURL = nil
        deviceCode = nil
        submitted = false
        buffer = ""
    }

    private func receive(_ data: Data, attempt: UUID) {
        guard self.attempt == attempt, !submitted else { return }
        buffer += String(decoding: data, as: UTF8.self)
        buffer = String(buffer.suffix(32768))
        guard let prompt = LoginPrompt.parse(buffer, provider: provider) else { return }
        authorizationURL = prompt.url
        deviceCode = prompt.deviceCode
    }
}

struct LoginPrompt {
    let url: URL
    let deviceCode: String?

    static func parse(_ output: String, provider: Provider) -> Self? {
        let buffer = output.replacingOccurrences(of: #"\x{1B}\[[0-9;]*[A-Za-z]"#, with: "", options: .regularExpression)
        if provider == .codex {
            guard buffer.range(of: #"(?m)^\s*https://auth\.openai\.com/codex/device\s*$"#, options: .regularExpression) != nil,
                  let marker = buffer.range(of: "Enter this one-time code"),
                  let code = buffer[marker.upperBound...].range(of: #"\b[A-Z0-9]{4}-[A-Z0-9]{5}\b"#, options: .regularExpression) else { return nil }
            return Self(url: URL(string: "https://auth.openai.com/codex/device")!, deviceCode: String(buffer[code]))
        }
        if provider == .grok {
            guard let range = buffer.range(of: #"https://auth\.x\.ai/oauth2/authorize\?[^\s\x{1B}]+(?=\r?\n)"#, options: .regularExpression),
                  let url = URL(string: String(buffer[range])),
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == "auth.x.ai", parts.user == nil, parts.password == nil, parts.port == nil,
                  let items = parts.queryItems, Set(items.map(\.name)).count == items.count,
                  items.first(where: { $0.name == "response_type" })?.value == "code",
                  items.first(where: { $0.name == "code_challenge_method" })?.value == "S256",
                  ["state", "nonce", "code_challenge", "client_id"].allSatisfy({ name in items.contains(where: { $0.name == name && $0.value?.isEmpty == false }) }),
                  let callback = items.first(where: { $0.name == "redirect_uri" })?.value.flatMap(URLComponents.init(string:)),
                  callback.scheme == "http", callback.host == "127.0.0.1", callback.port != nil,
                  callback.path == "/callback", callback.user == nil, callback.password == nil else { return nil }
            return Self(url: url, deviceCode: nil)
        }
        if provider == .antigravity {
            let buffer = buffer.replacingOccurrences(of: "\r\n", with: "\n")
            guard let range = buffer.range(of: #"https://accounts\.google\.com/o/oauth2/auth\?[^\s\x{1B}]+(?=\r?\n)"#, options: .regularExpression),
                  let url = URL(string: String(buffer[range])),
                  let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.host == "accounts.google.com", parts.user == nil, parts.password == nil, parts.port == nil,
                  let items = parts.queryItems, Set(items.map(\.name)).count == items.count,
                  items.first(where: { $0.name == "response_type" })?.value == "code",
                  items.first(where: { $0.name == "code_challenge_method" })?.value == "S256",
                  items.first(where: { $0.name == "redirect_uri" })?.value == AntigravityAuth.callback,
                  ["state", "code_challenge", "client_id"].allSatisfy({ name in items.contains(where: { $0.name == name && $0.value?.isEmpty == false }) })
            else { return nil }
            return Self(url: url, deviceCode: nil)
        }
        guard provider == .claude else { return nil }
        // Keep the helper's full PKCE URL. Never log or persist output or codes.
        let pattern = #"https://(?:claude\.com/cai|claude\.ai)/oauth/authorize\?[^\s\x{1B}]+(?=\r?\n)"#
        guard let range = buffer.range(of: pattern, options: .regularExpression),
              let url = URL(string: String(buffer[range])),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.queryItems?.first(where: { $0.name == "client_id" })?.value == "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
              parts.queryItems?.contains(where: { $0.name == "state" && $0.value?.isEmpty == false }) == true else { return nil }
        return Self(url: url, deviceCode: nil)
    }
}
