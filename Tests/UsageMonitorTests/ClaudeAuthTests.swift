import Foundation
import Testing
@testable import UsageMonitor

private func oauth(_ access: String, refresh: String = "fixture-refresh", expiry: Double = 1) -> Data {
    Data("""
    {"claudeAiOauth":{"accessToken":"\(access)","refreshToken":"\(refresh)","expiresAt":\(expiry),"scopes":["user:profile","user:inference"]}}
    """.utf8)
}

private actor AuthFixture {
    var data: [UUID: Data]
    var renewals = 0
    var persist = true
    var failAfterSave = false
    var failReadAfterRenewal = false
    init(_ data: [UUID: Data], persist: Bool = true, failAfterSave: Bool = false, failReadAfterRenewal: Bool = false) {
        self.failReadAfterRenewal = failReadAfterRenewal
        self.data = data; self.persist = persist; self.failAfterSave = failAfterSave
    }
    func recover() { persist = true; failAfterSave = false }
    func read(_ id: UUID) throws -> Data {
        if failReadAfterRenewal, renewals > 0 {
            failReadAfterRenewal = false
            throw MonitorError.keychainUnavailable
        }
        return try #require(data[id])
    }
    func renew(_ id: UUID, _ environment: [String: String]) throws {
        #expect(environment["CLAUDE_CODE_OAUTH_REFRESH_TOKEN"] == "fixture-refresh")
        #expect(environment["CLAUDE_CODE_OAUTH_SCOPES"] == "user:profile user:inference")
        renewals += 1
        if persist { data[id] = oauth("renewed", refresh: "rotated", expiry: 4_000_000_000_000) }
        if failAfterSave { throw MonitorError.helperFailed }
    }
}

@Test func expiredClaudeCredentialRenewsOnlyItsSelectedProfile() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let a = UUID(), b = UUID()
    try store.prepare(a); try store.prepare(b)
    try store.enableDurableClaudeAccess(a)
    let fixture = AuthFixture([a: oauth("expired-a"), b: oauth("valid-b", expiry: 4_000_000_000_000)])
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { try await fixture.renew($0, $1) })
    #expect(try await auth.credential(a).accessToken == "renewed")
    #expect(try await auth.credential(b).accessToken == "valid-b")
    #expect(await fixture.renewals == 1)
    #expect(!FileManager.default.fileExists(atPath: store.profile(a).appendingPathComponent("renewal.json").path))
}

@Test(arguments: [14.0, 16.0])
func claudeCredentialRenewsWithinFifteenMinutesButNotEarlier(minutesLeft: Double) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try store.prepare(id)
    try store.enableDurableClaudeAccess(id)
    let expiry = Date().addingTimeInterval(minutesLeft * 60).timeIntervalSince1970 * 1000
    let fixture = AuthFixture([id: oauth("still-valid", expiry: expiry)])
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { try await fixture.renew($0, $1) })
    #expect(try await auth.credential(id).accessToken == (minutesLeft == 14 ? "renewed" : "still-valid"))
    #expect(try await auth.credential(id).accessToken == (minutesLeft == 14 ? "renewed" : "still-valid"))
    #expect(await fixture.renewals == (minutesLeft == 14 ? 1 : 0))
}

@Test @MainActor func failedClaudeRenewalRetriesAutomaticallyWithoutSigningInAgain() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let account = Account(label: "Claude")
    try store.prepare(account.id)
    try store.save([account])
    try store.enableDurableClaudeAccess(account.id)
    let fixture = AuthFixture([account.id: oauth("expired")], persist: false, failAfterSave: true)
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { try await fixture.renew($0, $1) })
    var clock = Date()
    let monitor = try Monitor(store: store, fetch: { id in
        _ = try await auth.credential(id)
        return UsageSnapshot(identity: AccountIdentity(accountID: "a", organizationID: "o", email: "a@example.test"), usage: try JSONDecoder().decode(ClaudeUsage.self, from: Data("{}".utf8)), fetchedAt: Date())
    }, now: { clock })
    await monitor.refresh(account.id)
    #expect(monitor.entries[0].error == MonitorError.renewalFailed.localizedDescription)
    await fixture.recover()
    clock += 121
    await monitor.refreshDue()
    #expect(monitor.entries[0].error == nil)
    #expect(monitor.entries[0].snapshot != nil)
    #expect(await fixture.renewals == 2)
}

@Test func earlyClaudeRenewalFailureKeepsUsingTheCurrentTokenUnlessItWasRejected() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try store.prepare(id)
    try store.enableDurableClaudeAccess(id)
    let expiry = Date().addingTimeInterval(600).timeIntervalSince1970 * 1000
    let fixture = AuthFixture([id: oauth("still-valid", expiry: expiry)])
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { _, _ in throw MonitorError.signInRequired })
    #expect(try await auth.credential(id).accessToken == "still-valid")
    await #expect(throws: MonitorError.signInRequired) { try await auth.credential(id, rejectedToken: "still-valid") }
}

@Test func savedClaudeRenewalIsUsedAfterOneFailedRead() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try store.prepare(id)
    try store.enableDurableClaudeAccess(id)
    let fixture = AuthFixture([id: oauth("expired")], failReadAfterRenewal: true)
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { try await fixture.renew($0, $1) })
    await #expect(throws: MonitorError.renewalFailed) { try await auth.credential(id) }
    #expect(try await auth.credential(id).accessToken == "renewed")
    #expect(await fixture.renewals == 1)
}

@Test(arguments: [60.0, 180.0])
func claudeRenewalWaitsForAHelperLeftByAnotherLaunch(markerAge: Double) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try store.prepare(id)
    try store.enableDurableClaudeAccess(id)
    // Releases through 0.1.2 left this file behind after any failed renewal and never tried again.
    let marker = store.profile(id).appendingPathComponent("renewal.json")
    try Data("receipt".utf8).write(to: marker)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-markerAge)], ofItemAtPath: marker.path)
    let fixture = AuthFixture([id: oauth("expired")])
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { try await fixture.renew($0, $1) })
    if markerAge < 120 {
        await #expect(throws: MonitorError.loginBusy) { try await auth.credential(id) }
    } else {
        #expect(try await auth.credential(id).accessToken == "renewed")
    }
    #expect(await fixture.renewals == (markerAge < 120 ? 0 : 1))
}

@Test(arguments: [(400, MonitorError.signInRequired), (401, .signInRequired), (429, .helperFailed), (500, .helperFailed)])
func onlyARefusedRefreshTokenRequiresSignIn(status: Int, expected: MonitorError) async throws {
    await #expect(throws: expected) {
        try await ScopedCLI.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo \"Couldn't log in: Request failed with status code \(status)\" >&2; exit 1"],
            environment: [:], directory: FileManager.default.temporaryDirectory, rejection: ClaudeAuth.refusedToken)
    }
}

@Test func claudeRenewalUsesPersistedCredentialsEvenIfHelperReportsFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try store.prepare(id)
    try store.enableDurableClaudeAccess(id)
    let fixture = AuthFixture([id: oauth("expired")], failAfterSave: true)
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { try await fixture.renew($0, $1) })
    #expect(try await auth.credential(id).accessToken == "renewed")
    #expect(await fixture.renewals == 1)
}

@Test func missingClaudeHelperDoesNotSpendOrQuarantineTheRefreshToken() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try store.prepare(id)
    try store.enableDurableClaudeAccess(id)
    let fixture = AuthFixture([id: oauth("expired")])
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { _, _ in throw MonitorError.helperMissing })
    await #expect(throws: MonitorError.helperMissing) { try await auth.credential(id) }
    #expect(!FileManager.default.fileExists(atPath: store.profile(id).appendingPathComponent("renewal.json").path))
}

@Test func legacyClaudeAccessDoesNotStartReplacementLoginWithoutDurableConsent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try store.prepare(id)
    let fixture = AuthFixture([id: oauth("expired")])
    let auth = ClaudeAuth(store: store, read: { try await fixture.read($0) }, renew: { try await fixture.renew($0, $1) })
    await #expect(throws: MonitorError.keychainUnavailable) { try await auth.credential(id) }
    #expect(await fixture.renewals == 0)
    #expect(!FileManager.default.fileExists(atPath: store.profile(id).appendingPathComponent("renewal.json").path))
}

@Test func claudeHelperAsksForTheFullSignInLink() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = UUID()
    try store.prepare(id)
    #expect(try store.helperEnvironment(id)["CLAUDE_CODE_FULL_SIGN_IN_LINK"] == "1")
}

@Test func claudeLoginPromptAcceptsTheFullLinkAndRejectsOtherClientsOrMissingState() throws {
    let link = "https://claude.com/cai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=user%3Aprofile+user%3Ainference&code_challenge=fixture-challenge-fixture-challenge-fixture&code_challenge_method=S256&state=fixture-state"
    let prompt = "Opening browser to sign in…\nIf the browser didn't open, visit:\n\(link)\nPaste code here if prompted > \n"
    #expect(LoginPrompt.parse(prompt, provider: .claude)?.url.absoluteString == link)
    #expect(LoginPrompt.parse(prompt.replacingOccurrences(of: "claude.com/cai", with: "claude.com.evil.test/cai"), provider: .claude) == nil)
    #expect(LoginPrompt.parse(prompt.replacingOccurrences(of: "9d1c250a-e61b-44d9-88ed-5944d1962f5e", with: "00000000-0000-0000-0000-000000000000"), provider: .claude) == nil)
    #expect(LoginPrompt.parse(prompt.replacingOccurrences(of: "&state=fixture-state", with: ""), provider: .claude) == nil)
    // Claude Code 2.1.330+ prints this short link unless CLAUDE_CODE_FULL_SIGN_IN_LINK is set.
    let short = "Opening browser to sign in…\nIf the browser didn't open, visit:\nhttps://claude.ai/oauth/authorize?z-59xKW5mgJGZ81Kpvi7V0XceDb6J-Xe5zpdC4E-LgmbM\nPaste code here if prompted > \n"
    #expect(LoginPrompt.parse(short, provider: .claude) == nil)
}

@Test func claudeCredentialLeaseExcludesLoginRemovalAndOtherProcessesForOnlyOneAccount() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = try AccountStore(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let a = UUID(), b = UUID()
    try store.prepare(a); try store.prepare(b)
    let lease = try store.claudeLease(a)
    withExtendedLifetime(lease) {
        #expect(throws: MonitorError.loginBusy) { try store.claudeLease(a) }
        #expect(throws: MonitorError.loginBusy) { try store.deleteProfile(a) }
        #expect(throws: Never.self) { _ = try store.claudeLease(b) }
    }
}

@Test func rejectedClaudeBearerRenewsOnceButRateLimitsNeverRenew() async throws {
    let id = UUID()
    let fixture = HTTPAuthFixture()
    let client = ClaudeClient(credentials: { _ in try Credential.decode(oauth("old", expiry: 4_000_000_000_000)) },
        renew: { account, rejected in
            #expect(account == id); #expect(rejected == "old")
            await fixture.renew()
            return try Credential.decode(oauth("new", expiry: 4_000_000_000_000))
        }, send: { await fixture.send($0) })
    await #expect(throws: MonitorError.http(401)) { try await client.fetch(id) }
    #expect(await fixture.renewals == 1)
    #expect(await fixture.tokens == ["Bearer old", "Bearer new"])
    await fixture.rateLimit()
    await #expect(throws: MonitorError.http(429)) { try await client.fetch(id) }
    #expect(await fixture.renewals == 1)
}

private actor HTTPAuthFixture {
    var renewals = 0
    var tokens: [String] = []
    var status = 401
    func renew() { renewals += 1 }
    func rateLimit() { status = 429 }
    func send(_ request: URLRequest) -> (Data, HTTPURLResponse) {
        tokens.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
