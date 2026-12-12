import Foundation
import os
import Testing
@testable import SZUNetCore

@Suite("Automatic Dorm authentication pacing", .serialized)
struct AutomaticAuthenticationPacingTests {
    @Test("first offline recovery is immediate, but successful flapping cannot authenticate every tick")
    func successfulFlappingIsPaced() async throws {
        let fixture = PacingFixture()
        defer { fixture.cleanup() }
        #expect(await fixture.login().outcome == .succeeded)
        for second in [30.0, 60, 90, 119] {
            fixture.clock.set(second)
            #expect(await fixture.login().errorCode == "PROVIDER_BACKING_OFF")
        }
        #expect(await fixture.provider.loginCount == 1)
        #expect(await fixture.broker.readCount == 1)
        fixture.clock.set(120)
        #expect(await fixture.login().outcome == .succeeded)
        #expect(await fixture.provider.loginCount == 2)
    }

    @Test("online checks and path notifications cannot clear the automatic authentication budget")
    func onlineAndPathChurnPreserveBudget() async {
        let fixture = PacingFixture()
        defer { fixture.cleanup() }
        #expect(await fixture.login().outcome == .succeeded)
        fixture.clock.set(10)
        await fixture.provider.setSession(.online)
        #expect(await fixture.login().errorCode == "SESSION_ONLINE")
        await fixture.provider.setSession(.offline)
        await fixture.coordinator.networkChanged(to: 1)
        #expect(await fixture.login(generation: 1).errorCode == "PROVIDER_BACKING_OFF")
        #expect(await fixture.broker.readCount == 1)
        fixture.clock.set(120)
        #expect(await fixture.login(generation: 1).outcome == .succeeded)
    }

    @Test("retryable failure backoff survives path changes and still escalates")
    func failureBackoffSurvivesPathChurn() async {
        let fixture = PacingFixture(result: .init(
            outcome: .failed, providerID: .dorm, errorCode: "NET_TIMEOUT", retryable: true
        ))
        defer { fixture.cleanup() }
        #expect(await fixture.login().errorCode == "NET_TIMEOUT")
        fixture.clock.set(10)
        await fixture.coordinator.networkChanged(to: 1)
        #expect(await fixture.login(generation: 1).errorCode == "PROVIDER_BACKING_OFF")
        fixture.clock.set(120)
        #expect(await fixture.login(generation: 1).errorCode == "NET_TIMEOUT")
        fixture.clock.set(240)
        await fixture.coordinator.networkChanged(to: 2)
        #expect(await fixture.login(generation: 2).errorCode == "PROVIDER_BACKING_OFF")
        fixture.clock.set(420)
        #expect(await fixture.login(generation: 2).errorCode == "NET_TIMEOUT")
        #expect(await fixture.provider.loginCount == 3)
    }

    @Test("a verified login allows one offline retry, never an online or unknown-session login")
    func verifiedDisconnectRetry() async {
        let fixture = PacingFixture(result: .init(
            outcome: .succeeded, providerID: .dorm, sessionState: .online,
            accountMatch: .matches, clientIP: "198.51.100.27"
        ))
        defer { fixture.cleanup() }
        #expect(await fixture.login().outcome == .succeeded)
        fixture.clock.set(29)
        #expect(await fixture.login().errorCode == "PROVIDER_BACKING_OFF")
        #expect(await fixture.coordinator.state == .backingOff(.dorm, Date(timeIntervalSince1970: 30)))
        fixture.clock.set(30)
        await fixture.provider.setSession(.online)
        #expect(await fixture.login().errorCode == "SESSION_ONLINE")
        await fixture.provider.setSession(.unknown)
        #expect(await fixture.login().errorCode == "SESSION_UNKNOWN")
        #expect(await fixture.broker.readCount == 1)
        await fixture.provider.setSession(.offline)
        #expect(await fixture.login().outcome == .succeeded)
        fixture.clock.set(60)
        #expect(await fixture.login().errorCode == "PROVIDER_BACKING_OFF")
        #expect(await fixture.coordinator.state == .backingOff(.dorm, Date(timeIntervalSince1970: 150)))
        #expect(await fixture.provider.loginCount == 2)
        #expect(await fixture.broker.readCount == 2)
    }

    @Test("priority is checked before each extra attempt and a rejection restores normal pacing")
    func priorityIsLocalAndRevocable() async {
        for code in ["AUTH_DEVICE_LIMIT", "NET_TIMEOUT", "AUTH_BAD_PASSWORD"] {
            let priority = OSAllocatedUnfairLock(initialState: true)
            let fixture = PacingFixture(result: .init(
                outcome: .succeeded, providerID: .dorm, sessionState: .online,
                accountMatch: .matches, clientIP: "198.51.100.27"
            ), prefersThisMac: { priority.withLock { $0 } })
            defer { fixture.cleanup() }
            #expect(await fixture.login().outcome == .succeeded)
            fixture.clock.set(30)
            #expect(await fixture.login().outcome == .succeeded)
            fixture.clock.set(60)
            priority.withLock { $0 = false }
            #expect(await fixture.login().errorCode == "PROVIDER_BACKING_OFF")
            priority.withLock { $0 = true }
            await fixture.provider.setSession(.unknown)
            #expect(await fixture.login().errorCode == "SESSION_UNKNOWN")
            #expect(await fixture.broker.readCount == 2)
            await fixture.provider.setSession(.offline)
            await fixture.provider.setLoginResult(.init(
                outcome: .failed, providerID: .dorm, errorCode: code, retryable: code == "NET_TIMEOUT"
            ))
            #expect(await fixture.login().errorCode == code)
            for second in [90.0, 120, 179] {
                fixture.clock.set(second)
                let expected = code == "AUTH_BAD_PASSWORD" ? code : "PROVIDER_BACKING_OFF"
                #expect(await fixture.login().errorCode == expected)
            }
            #expect(await fixture.provider.loginCount == 3)
            #expect(await fixture.broker.readCount == 3)
        }
    }

    @Test("manual logins, network changes and mismatched confirmations keep the full interval", arguments: [false, true])
    func disconnectRetryRequiresTheSameVerifiedNetwork(priority: Bool) async {
        for scenario in ["manual", "path-change", "address-mismatch", "account-mismatch"] {
            let fixture = PacingFixture(result: .init(
                outcome: .succeeded, providerID: .dorm, sessionState: .online,
                accountMatch: scenario == "account-mismatch" ? .differs : .matches,
                clientIP: scenario == "address-mismatch" ? "198.51.100.28" : "198.51.100.27"
            ), prefersThisMac: { priority })
            defer { fixture.cleanup() }
            #expect(await fixture.login(automatic: scenario != "manual").outcome == .succeeded)
            let generation: UInt64 = scenario == "path-change" ? 1 : 0
            if generation != 0 { await fixture.coordinator.networkChanged(to: generation) }
            fixture.clock.set(31)
            #expect(await fixture.login(generation: generation).errorCode == "PROVIDER_BACKING_OFF")
            #expect(await fixture.broker.readCount == 1)
            #expect(await fixture.provider.loginCount == 1)
        }
    }

    @Test("a sent request remains paced when a path change cancels its result")
    func cancelledResponseStillConsumesBudget() async {
        let fixture = PacingFixture(holdLogin: true)
        defer { fixture.cleanup() }
        let login = Task { await fixture.login() }
        await fixture.provider.waitForLogin()
        await fixture.coordinator.networkChanged(to: 1)
        #expect(await login.value.outcome == .cancelled)
        fixture.clock.set(10)
        #expect(await fixture.login(generation: 1).errorCode == "PROVIDER_BACKING_OFF")
        #expect(await fixture.provider.loginCount == 1)
        #expect(await fixture.broker.readCount == 1)
    }

    @Test("manual recovery remains available while automatic authentication is cooling down")
    func manualRecoveryRemainsAvailable() async {
        let fixture = PacingFixture(count: 1)
        defer { fixture.cleanup() }
        #expect(await fixture.login().outcome == .succeeded)
        fixture.clock.set(30)
        #expect(await fixture.login(automatic: false).outcome == .succeeded)
        fixture.clock.set(120)
        #expect(await fixture.login().errorCode == "PROVIDER_BACKING_OFF")
        fixture.clock.set(150)
        #expect(await fixture.login().outcome == .succeeded)
        #expect(await fixture.provider.loginCount == 3)
    }

    @Test("ordinary login at capacity respects the automatic retry budget")
    func manualLoginAtCapacityConsumesBudget() async {
        let fixture = PacingFixture(count: 3)
        defer { fixture.cleanup() }
        #expect(await fixture.login(automatic: false).outcome == .succeeded)
        #expect(await fixture.login().errorCode == "PROVIDER_BACKING_OFF")
        #expect(await fixture.broker.readCount == 1)
        #expect(await fixture.provider.loginCount == 1)
    }

    @Test("after a portal outage the user can retry, while background requests stay paced")
    func retryAfterPortalOutage() async {
        let fixture = PacingFixture(result: .init(
            outcome: .blocked, providerID: .dorm, errorCode: "NET_SERVICE_UNAVAILABLE", retryable: true
        ))
        defer { fixture.cleanup() }
        #expect(await fixture.login().errorCode == "NET_SERVICE_UNAVAILABLE")
        fixture.clock.set(30)
        #expect(await fixture.login().errorCode == "PROVIDER_BACKING_OFF")
        #expect(await fixture.login(automatic: false).errorCode == "NET_SERVICE_UNAVAILABLE")
        fixture.clock.set(150)
        #expect(await fixture.login().errorCode == "PROVIDER_BACKING_OFF")
        fixture.clock.set(330)
        #expect(await fixture.login().errorCode == "NET_SERVICE_UNAVAILABLE")
        #expect(await fixture.broker.readCount == 3)
    }
}

final class PacingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: TimeInterval = 0
    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return Date(timeIntervalSince1970: seconds)
    }
    func set(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        self.seconds = seconds
    }
}

private struct PacingFixture: Sendable {
    let clock = PacingClock()
    let broker = PacingBroker()
    let provider: PacingProvider
    let coordinator: CampusNetworkCoordinator
    let directory: URL

    init(
        result: ProviderAuthResult? = nil, count: Int? = nil, holdLogin: Bool = false,
        prefersThisMac: @escaping @Sendable () -> Bool = { false }
    ) {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        provider = PacingProvider(result: result, count: count, holdLogin: holdLogin)
        let clock = self.clock
        coordinator = CampusNetworkCoordinator(
            providers: [provider], credentialBroker: broker, clock: { clock.now },
            prefersThisMac: prefersThisMac,
            authenticationLockURL: directory.appendingPathComponent("authentication.lock")
        )
    }

    func login(generation: UInt64 = 0, automatic: Bool = true) async -> ProviderAuthResult {
        await coordinator.login(
            context: CampusNetworkContext(
                generation: generation, sourceInterface: "fixture0", sourceIP: "198.51.100.27",
                sourceRouteBound: true, dormPortalIdentityVerified: true
            ),
            username: "synthetic-only", automatic: automatic
        )
    }
    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

private actor PacingBroker: CampusCredentialBroker {
    private(set) var readCount = 0
    func openCredential(for providerID: CampusProviderID, username: String) async throws -> CredentialHandle? {
        readCount += 1
        return CredentialHandle("synthetic-only")
    }
}

private actor PacingProvider: NetworkAuthProvider {
    nonisolated let providerID = CampusProviderID.dorm
    private(set) var loginCount = 0
    private var session: ProviderSessionState = .offline
    private let count: Int?
    private var result: ProviderAuthResult
    private let holdLogin: Bool
    private var loginWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseLogin: CheckedContinuation<Void, Never>?

    init(result: ProviderAuthResult?, count: Int?, holdLogin: Bool) {
        self.count = count
        self.holdLogin = holdLogin
        self.result = result ?? .init(
            outcome: .succeeded, providerID: .dorm, sessionState: .online, accountMatch: .matches,
            onlineDeviceCount: 1, onlineDeviceLimit: 3
        )
    }
    func setSession(_ state: ProviderSessionState) { session = state }
    func setLoginResult(_ result: ProviderAuthResult) { self.result = result }
    func probeEnvironment(_ context: CampusNetworkContext) async -> ProviderProbe {
        ProviderProbe(providerID: .dorm, support: .supported, confidence: .verified, sourceIP: context.sourceIP)
    }
    func sessionStatus(_ context: CampusNetworkContext, probe: ProviderProbe, username: String) async -> ProviderSessionResult {
        ProviderSessionResult(
            state: session, accountMatch: .matches, clientIP: context.sourceIP,
            onlineDeviceCount: count, onlineDeviceLimit: 3
        )
    }
    func login(_ context: CampusNetworkContext, probe: ProviderProbe, username: String, credential: CredentialHandle) async -> ProviderAuthResult {
        loginCount += 1
        let waiters = loginWaiters
        loginWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if holdLogin { await withCheckedContinuation { releaseLogin = $0 } }
        return result
    }
    func waitForLogin() async {
        if loginCount == 0 { await withCheckedContinuation { loginWaiters.append($0) } }
    }
    func logout(_ context: CampusNetworkContext, probe: ProviderProbe, username: String) async -> ProviderAuthResult {
        Issue.record("Pacing tests must never log out")
        return .blocked(.dorm, "INTERNAL_ERROR")
    }
    func cancelPendingOperations(generation: UInt64) async {
        releaseLogin?.resume()
        releaseLogin = nil
    }
}
