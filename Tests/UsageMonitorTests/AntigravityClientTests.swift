import Foundation
import Testing
@testable import UsageMonitor

private let antigravityReport = """
{"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": [
  {"name": "Gemini Models", "buckets": [
    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.86, "reset_time": "2099-09-17T18:40:27Z"},
    {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.95, "reset_time": "2099-09-13T03:48:04.5Z"}]},
  {"name": "Claude and GPT models", "buckets": [
    {"id": "3p-5h", "window": "5h", "remaining_fraction": 1.4},
    {"id": "3p-daily", "window": "daily", "remaining_fraction": 0.5}]}]}}}
"""

@Test func antigravityParsesGroupedRemainingQuotasAndKeepsInvalidValuesUnavailable() throws {
    let snapshot = try AntigravityClient.snapshot(Data(antigravityReport.utf8), identity: nil)
    #expect(snapshot.metrics.map(\.title) == ["Gemini Models · 5-hour", "Gemini Models · Weekly", "Claude and GPT models · 5-hour"])
    #expect(abs((snapshot.metrics[1].value ?? 0) - 86) < 0.0001 && snapshot.metrics[1].kind == .quota)
    #expect(snapshot.metrics[0].resetsAt != nil)
    #expect(snapshot.metrics[2].value == nil && snapshot.metrics[2].resetsAt == nil)
}

@Test func antigravityRejectsFailedOrUnrecognizedReports() {
    for body in [#"{"status": "ERROR", "command": {"name": "usage", "data": {"groups": []}}}"#,
                 #"{"status": "SUCCESS", "command": {"name": "help", "data": {}}}"#,
                 #"{"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": []}}}"#, "not json"] {
        #expect(throws: MonitorError.invalidResponse) { try AntigravityClient.snapshot(Data(body.utf8), identity: nil) }
    }
}

@Test func antigravityIdentityUsesIDTokenClaimsWithoutExposingTokens() throws {
    let claims = try JSONSerialization.data(withJSONObject: ["sub": "fixture-subject", "email": "person@example.com"])
        .base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let file = #"{"token": {"access_token": "a", "refresh_token": "r", "token_type": "Bearer", "expiry": "2099-01-01T00:00:00Z"}, "auth_method": "consumer", "id_token": "eyJhbGciOiJub25lIn0.\#(claims).sig"}"#
    let identity = try #require(try AntigravityAuth.identity(Data(file.utf8)))
    #expect(identity.accountID == "fixture-subject" && identity.email == "person@example.com")
    #expect(try AntigravityAuth.identity(Data(#"{"token": {"access_token": "a", "refresh_token": "r"}}"#.utf8)) == nil)
    #expect(throws: MonitorError.signInRequired) { try AntigravityAuth.identity(Data(#"{"token": {"access_token": ""}}"#.utf8)) }
}

@Test func antigravityFetchRequiresSignedInPrivateHomeAndUsesInjectedReport() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try AccountStore(root: root)
    let id = UUID()
    try store.prepare(id)
    let client = AntigravityClient(store: store, usage: { _ in Data(antigravityReport.utf8) })
    await #expect(throws: MonitorError.signInRequired) { try await client.fetch(id) }
    let directory = AntigravityAuth.home(id, store: store).appendingPathComponent(".gemini/antigravity-cli")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let token = directory.appendingPathComponent("jetski-standalone-oauth-token")
    try Data(#"{"token": {"access_token": "a", "refresh_token": "r"}}"#.utf8).write(to: token)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: token.path)
    #expect(try await client.fetch(id).metrics.count == 3)
    try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: token.path)
    await #expect(throws: MonitorError.invalidProfile) { try await client.fetch(id) }
    let environment = AntigravityAuth.environment(AntigravityAuth.home(id, store: store))
    #expect(environment["HOME"] == AntigravityAuth.home(id, store: store).path && environment["SSH_TTY"] != nil)
    #expect(environment["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true")
    #expect(environment["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] == "true")
    #expect(AntigravityAuth.usageArguments == ["usage", "--json"])
}

@Test func antigravityLoginPromptAcceptsOnlyAgyGoogleOAuthLinks() {
    let link = "https://accounts.google.com/o/oauth2/auth?access_type=offline&client_id=fixture.apps.googleusercontent.com&code_challenge=abc&code_challenge_method=S256&redirect_uri=https%3A%2F%2Fantigravity.google%2Foauth-callback&response_type=code&state=xyz"
    let output = "Authentication required. Please visit the URL to log in:\n  \(link)\n\nWaiting for authentication (timeout 60s)...\n"
    #expect(LoginPrompt.parse(output, provider: .antigravity)?.url.absoluteString == link)
    let terminal = output.replacingOccurrences(of: "\n", with: "\r\n")
    #expect(LoginPrompt.parse(terminal, provider: .antigravity)?.url.absoluteString == link)
    let redirected = link.replacingOccurrences(of: "antigravity.google", with: "evil.example")
    #expect(LoginPrompt.parse("\(redirected)\n", provider: .antigravity) == nil)
    #expect(LoginPrompt.parse(output, provider: .claude) == nil)
}

@Test @MainActor func antigravityReconnectStagesCredentialsAndRemovalWaitsForExit() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try AccountStore(root: root)
    let account = Account(label: "", provider: .antigravity)
    try store.prepare(account.id)
    try store.save([account])
    let home = AntigravityAuth.home(account.id, store: store)
    let existing = home.appendingPathComponent("old-session")
    try Data().write(to: existing)
    let binary = root.appendingPathComponent("fake-agy")
    let script = #"""
        #!/bin/sh
        if [ "$*" = --version ]; then echo 1.5.27; exit; fi
        [ "$*" = 'acp --login' ] && [ . -ef "$HOME" ] && [ "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = true ] || exit 1
        [ ! -e "$HOME/old-session" ] || exit 1
        printf '%s\n' 'https://accounts.google.com/o/oauth2/auth?client_id=fake&code_challenge=abc&code_challenge_method=S256&redirect_uri=https%3A%2F%2Fantigravity.google%2Foauth-callback&response_type=code&state=xyz'
        IFS= read -r code || exit 1
        case "$code" in
          owner) claims=eyJzdWIiOiJvd25lciJ9 ;;
          other) claims=eyJzdWIiOiJvdGhlciJ9 ;;
          *) exit 1 ;;
        esac
        umask 077
        mkdir -p "$HOME/.gemini/antigravity-cli"
        printf '{"token":{"access_token":"fixture","refresh_token":"fixture"},"id_token":"a.%s.b"}\n' "$claims" > "$HOME/.gemini/antigravity-cli/jetski-standalone-oauth-token"
        """# + "\n"
    try Data(script.utf8).write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let login = LoginController()
    var completions = 0
    var cleaned = false
    func waitFor(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }
    for (code, expectedCompletions) in [(nil as String?, 0), ("owner", 1), ("other", 1), ("owner", 2)] {
        try login.start(account.id, provider: .antigravity, store: store, antigravityExecutable: binary) { _ in completions += 1 }
        try await waitFor { login.authorizationURL != nil || login.error != nil }
        try #require(login.authorizationURL != nil, "\(login.error ?? "No sign-in link")")
        #expect(throws: MonitorError.loginBusy) { try store.deleteProfile(account.id) }
        if let code { try login.submit(code) }
        else {
            login.cancel()
            #expect(login.afterAntigravityCleanup { cleaned = true })
        }
        try await waitFor {
            guard login.accountID == nil else { return false }
            return (try? store.claudeLease(account.id)) != nil
        }
        #expect(completions == expectedCompletions)
        #expect(cleaned)
        #expect(FileManager.default.fileExists(atPath: existing.path) == (expectedCompletions == 0))
        // No usage refresh has run. The identity must already survive a restart.
        #expect(try store.load().first?.identity?.accountID == (expectedCompletions == 0 ? nil : "owner"))
        if code == "other" { #expect(login.error == MonitorError.identityChanged.localizedDescription) }
    }
    #expect(try AntigravityAuth.identity(AntigravityAuth.tokenData(home))?.accountID == "owner")
}
