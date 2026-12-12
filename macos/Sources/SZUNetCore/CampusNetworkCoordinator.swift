import Foundation

public struct CampusCoordinatorSettings: Equatable, Sendable {
    public var dormEnabled: Bool
    public var teachingEnabled: Bool
    public var automaticEnabled: Bool

    public init(
        dormEnabled: Bool = true,
        teachingEnabled: Bool = false,
        automaticEnabled: Bool = true
    ) {
        self.dormEnabled = dormEnabled
        self.teachingEnabled = teachingEnabled
        self.automaticEnabled = automaticEnabled
    }

    func isEnabled(_ providerID: CampusProviderID) -> Bool {
        providerID == .dorm ? dormEnabled : teachingEnabled
    }
}

public enum CampusCoordinatorState: Equatable, Sendable {
    case idle
    case probing(UInt64)
    case ambiguous
    case nonCampus
    case checkingSession(CampusProviderID)
    case online(CampusProviderID)
    case offline(CampusProviderID)
    case authorizingCredentialUse(CampusProviderID)
    case loggingIn(CampusProviderID)
    case backingOff(CampusProviderID, Date)
    case cancelled
    case fatal(CampusProviderID, String)
}

public struct CampusCoordinatorStatus: Equatable, Sendable {
    public var providerID: CampusProviderID?
    public var session: ProviderSessionResult?
    public var errorCode: String?

    public init(
        providerID: CampusProviderID? = nil,
        session: ProviderSessionResult? = nil,
        errorCode: String? = nil
    ) {
        self.providerID = providerID
        self.session = session
        self.errorCode = errorCode
    }
}

public actor CampusNetworkCoordinator {
    public private(set) var state: CampusCoordinatorState = .idle
    public private(set) var generation: UInt64
    public private(set) var settings: CampusCoordinatorSettings

    private enum Operation: String {
        case login, force, recover, logout, status
    }

    private let providers: [any NetworkAuthProvider]
    private let credentialBroker: any CampusCredentialBroker
    private let clock: @Sendable () -> Date
    private let jitterFraction: @Sendable () -> Double
    nonisolated let prefersThisMac: @Sendable () -> Bool
    private let operationLock: AuthenticationOperationLock
    private let operationWaitTimeout: Duration
    private var activeTask: Task<ProviderAuthResult, Never>?
    private var activeStatusTask: Task<CampusCoordinatorStatus, Never>?
    private var operationBusy = false
    private var operationQueue: [UUID] = []
    private var machine: [String: Any]?

    public init(
        providers: [any NetworkAuthProvider],
        credentialBroker: any CampusCredentialBroker,
        generation: UInt64 = 0,
        settings: CampusCoordinatorSettings = .init(),
        clock: @escaping @Sendable () -> Date = { Date() },
        jitterFraction: @escaping @Sendable () -> Double = { 0 },
        prefersThisMac: @escaping @Sendable () -> Bool = { false },
        authenticationLockURL: URL = AppPaths.standard.authenticationLockFile,
        operationWaitTimeout: Duration = CampusNetworkCoordinator.defaultOperationWaitTimeout
    ) {
        self.providers = providers
        self.credentialBroker = credentialBroker
        self.generation = generation
        self.settings = settings
        self.clock = clock
        self.jitterFraction = jitterFraction
        self.prefersThisMac = prefersThisMac
        operationLock = AuthenticationOperationLock(url: authenticationLockURL)
        self.operationWaitTimeout = operationWaitTimeout
    }

    public static let defaultOperationWaitTimeout = Duration.seconds(25)

    private var statusWaitTimeout: Duration { min(operationWaitTimeout, .seconds(5)) }

    private static let operationPollInterval = Duration.milliseconds(40)

    /// Serialize callers in arrival order and hold the cross-process lease for
    /// the duration of the operation. A zero timeout permits one immediate try.
    private func acquireOperationSlot(
        timeout: Duration,
        expectedGeneration: UInt64? = nil
    ) async throws -> AuthenticationOperationLease? {
        let ticket = UUID()
        operationQueue.append(ticket)
        defer { operationQueue.removeAll { $0 == ticket } }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        repeat {
            guard !Task.isCancelled else { return nil }
            if let expectedGeneration, generation != expectedGeneration {
                return nil
            }
            if !operationBusy, operationQueue.first == ticket,
               let lease = try operationLock.tryAcquire() {
                operationBusy = true
                return lease
            }
            let now = clock.now
            guard now < deadline else { return nil }
            do {
                try await clock.sleep(until: min(deadline, now.advanced(by: Self.operationPollInterval)))
            } catch is CancellationError {
                return nil
            }
        } while clock.now < deadline
        return nil
    }

    private func releaseOperationSlot(_ lease: AuthenticationOperationLease) {
        lease.release()
        operationBusy = false
    }

    public func updateSettings(_ settings: CampusCoordinatorSettings) {
        self.settings = settings
    }

    public func clearSafetyState(for providerID: CampusProviderID? = nil) {
        var fields: [String: Any] = [:]
        if let providerID {
            fields["provider"] = providerID.rawValue
        }
        _ = try? send("clear_safety_state", fields)
    }

    public func networkChanged(to newGeneration: UInt64) async {
        guard newGeneration != generation else { return }
        let oldGeneration = generation
        activeTask?.cancel()
        activeStatusTask?.cancel()
        do {
            _ = try send("network_changed", ["generation": newGeneration])
        } catch {
            // The old machine remains intact. Its generation gate prevents
            // authentication until the bridge successfully synchronizes again.
            state = .cancelled
        }
        generation = newGeneration
        for provider in providers {
            await provider.cancelPendingOperations(generation: oldGeneration)
        }
    }

    public func login(
        context: CampusNetworkContext,
        username: String,
        requestedProvider: CampusProviderID? = nil,
        automatic: Bool = false,
        credentialAuthorization: (@Sendable () async -> Bool)? = nil
    ) async -> ProviderAuthResult {
        await execute(
            .login, context: context, username: username, requested: requestedProvider,
            automatic: automatic, credentialAuthorization: credentialAuthorization
        )
    }

    /// The caller invokes recovery after a source-bound direct egress failure.
    public func recoverStaleDormSession(
        context: CampusNetworkContext,
        username: String,
        credentialAuthorization: (@Sendable () async -> Bool)? = nil
    ) async -> ProviderAuthResult {
        await execute(
            .recover, context: context, username: username, requested: .dorm,
            automatic: true, credentialAuthorization: credentialAuthorization
        )
    }

    /// The caller invokes replacement after the user explicitly confirms it.
    public func forceLogin(
        context: CampusNetworkContext,
        username: String,
        requestedProvider: CampusProviderID? = nil
    ) async -> ProviderAuthResult {
        await execute(.force, context: context, username: username, requested: requestedProvider)
    }

    public func logout(
        context: CampusNetworkContext,
        username: String,
        providerID: CampusProviderID
    ) async -> ProviderAuthResult {
        await execute(.logout, context: context, username: username, requested: providerID)
    }

    private func execute(
        _ operation: Operation,
        context: CampusNetworkContext,
        username: String,
        requested: CampusProviderID?,
        automatic: Bool = false,
        credentialAuthorization: (@Sendable () async -> Bool)? = nil
    ) async -> ProviderAuthResult {
        let fallback = requested ?? .dorm
        do {
            let preliminary = try transition(
                "preflight", operation, context, requested: requested, automatic: automatic
            )
            if preliminary["action"] as? String == "blocked" {
                return blocked(preliminary, fallback: fallback)
            }
        } catch {
            return .blocked(fallback, Self.errorCode(error))
        }

        let lease: AuthenticationOperationLease
        do {
            guard let acquired = try await acquireOperationSlot(
                timeout: operationWaitTimeout,
                expectedGeneration: context.generation
            ) else {
                let code = context.generation != generation ? "ENV_NETWORK_CHANGED" : "OPERATION_IN_PROGRESS"
                return .blocked(fallback, code)
            }
            lease = acquired
        } catch {
            return .blocked(fallback, Self.errorCode(error))
        }
        defer { releaseOperationSlot(lease) }
        let task = Task {
            await perform(
                operation, context: context, username: username, requested: requested,
                automatic: automatic, credentialAuthorization: credentialAuthorization
            )
        }
        activeTask = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        activeTask = nil
        do {
            let completion = try send("complete", [
                "generation": context.generation, "provider": result.providerID.rawValue,
                "cancelled": Task.isCancelled, "outcome": result.outcome.rawValue,
                "operation": operation.rawValue,
                "error_code": result.errorCode as Any? ?? NSNull(), "retryable": result.retryable,
                "session": [
                    "state": result.sessionState.rawValue,
                    "session_matches": result.accountMatch == .matches
                        && context.sourceRouteBound && !context.sourceIP.isEmpty
                        && result.clientIP == context.sourceIP,
                ] as [String: Any],
                "now": clock().timeIntervalSince1970,
                "jitter": result.retryable ? jitterFraction() : 0,
            ])
            if completion["action"] as? String == "blocked" {
                return ProviderAuthResult(
                    outcome: .cancelled, providerID: result.providerID,
                    errorCode: completion["error_code"] as? String ?? "INTERNAL_ERROR"
                )
            }
            return result
        } catch {
            return .blocked(result.providerID, Self.errorCode(error))
        }
    }

    public func status(
        context: CampusNetworkContext,
        usernames: [CampusProviderID: String]
    ) async -> CampusCoordinatorStatus {
        do {
            let valid = try validate(context)
            if let errorCode = valid["error_code"] as? String {
                return CampusCoordinatorStatus(errorCode: errorCode)
            }
        } catch {
            return CampusCoordinatorStatus(errorCode: Self.errorCode(error))
        }
        let lease: AuthenticationOperationLease
        do {
            guard let acquired = try await acquireOperationSlot(
                timeout: statusWaitTimeout,
                expectedGeneration: context.generation
            ) else {
                let code = context.generation != generation ? "ENV_NETWORK_CHANGED" : "OPERATION_IN_PROGRESS"
                return CampusCoordinatorStatus(errorCode: code)
            }
            lease = acquired
        } catch {
            return CampusCoordinatorStatus(errorCode: Self.errorCode(error))
        }
        defer { releaseOperationSlot(lease) }
        let task = Task {
            do {
                let (decision, probes) = try await select(.status, context: context)
                if let errorCode = decision["error_code"] as? String {
                    return CampusCoordinatorStatus(errorCode: errorCode)
                }
                guard let id = Self.providerID(decision),
                      let provider = provider(id), let probe = probes[id] else {
                    return CampusCoordinatorStatus(errorCode: "INTERNAL_ERROR")
                }
                let session = await provider.sessionStatus(
                    context, probe: probe, username: usernames[id] ?? ""
                )
                let result = try transition("session", .status, context, fields: [
                    "provider": id.rawValue, "session": Self.sessionFacts(session),
                ])
                if let errorCode = result["error_code"] as? String {
                    return CampusCoordinatorStatus(providerID: id, errorCode: errorCode)
                }
                return CampusCoordinatorStatus(providerID: id, session: session, errorCode: session.errorCode)
            } catch {
                return CampusCoordinatorStatus(errorCode: Self.errorCode(error))
            }
        }
        activeStatusTask = task
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        activeStatusTask = nil
        return result
    }

    private func perform(
        _ operation: Operation,
        context: CampusNetworkContext,
        username: String,
        requested: CampusProviderID?,
        automatic: Bool,
        credentialAuthorization: (@Sendable () async -> Bool)?
    ) async -> ProviderAuthResult {
        let fallback = requested ?? .dorm
        do {
            let (decision, probes) = try await select(
                operation, context: context, requested: requested, automatic: automatic
            )
            if decision["action"] as? String == "blocked" {
                return blocked(decision, fallback: fallback)
            }
            guard let id = Self.providerID(decision),
                  let provider = provider(id), let probe = probes[id] else {
                return .blocked(fallback, "INTERNAL_ERROR")
            }
            if decision["action"] as? String == "logout" {
                let result = await provider.logout(context, probe: probe, username: username)
                return result.providerID == id ? result : .blocked(id, "INTERNAL_ERROR")
            }
            let session = await provider.sessionStatus(context, probe: probe, username: username)
            let gate = try transition(
                "session", operation, context, requested: requested, automatic: automatic,
                fields: [
                    "provider": id.rawValue,
                    "session": Self.sessionFacts(session),
                    "prefer_this_mac": id == .dorm && automatic && operation == .login && prefersThisMac(),
                    "now": clock().timeIntervalSince1970,
                ]
            )
            switch gate["action"] as? String {
            case "unchanged":
                return ProviderAuthResult(
                    outcome: .unchanged, providerID: id, sessionState: session.state,
                    accountMatch: session.accountMatch, clientIP: session.clientIP,
                    onlineDeviceCount: session.onlineDeviceCount, onlineDeviceLimit: session.onlineDeviceLimit,
                    errorCode: gate["error_code"] as? String
                )
            case "credential":
                return try await loginProvider(
                    operation, context: context, provider: provider, probe: probe, username: username,
                    requested: requested, automatic: automatic, credentialAuthorization: credentialAuthorization
                )
            case "blocked":
                return .blocked(id, gate["error_code"] as? String ?? "INTERNAL_ERROR", session: session)
            default:
                return .blocked(id, "INTERNAL_ERROR")
            }
        } catch {
            return .blocked(fallback, Self.errorCode(error))
        }
    }

    private func loginProvider(
        _ operation: Operation,
        context: CampusNetworkContext,
        provider: any NetworkAuthProvider,
        probe: ProviderProbe,
        username: String,
        requested: CampusProviderID?,
        automatic: Bool,
        credentialAuthorization: (@Sendable () async -> Bool)?
    ) async throws -> ProviderAuthResult {
        let id = provider.providerID
        if let credentialAuthorization, !(await credentialAuthorization()) {
            return .blocked(id, "AUTOMATION_OWNER_CONFLICT")
        }
        let gate = try transition(
            "credential", operation, context, requested: requested, automatic: automatic,
            fields: [
                "provider": id.rawValue,
                "now": clock().timeIntervalSince1970,
            ]
        )
        guard gate["action"] as? String == "login" else {
            return blocked(gate, fallback: id)
        }
        let credential: CredentialHandle
        do {
            guard let opened = try await credentialBroker.openCredential(for: id, username: username) else {
                return .blocked(id, "CRED_MISSING")
            }
            credential = opened
        } catch {
            return .blocked(id, "CRED_STORE_FAILURE")
        }
        let valid = try validate(context, provider: id)
        if valid["action"] as? String != "ready" {
            return blocked(valid, fallback: id)
        }
        let result = await provider.login(context, probe: probe, username: username, credential: credential)
        return result.providerID == id ? result : .blocked(id, "INTERNAL_ERROR")
    }

    private func select(
        _ operation: Operation,
        context: CampusNetworkContext,
        requested: CampusProviderID? = nil,
        automatic: Bool = false
    ) async throws -> ([String: Any], [CampusProviderID: ProviderProbe]) {
        let prepared = try transition("prepare", operation, context, requested: requested, automatic: automatic)
        guard prepared["action"] as? String == "probe" else {
            return (prepared, [:])
        }
        guard let ids = prepared["providers"] as? [String] else {
            throw CampusRustError(code: "CORE_INVALID_RESPONSE")
        }
        var probes: [CampusProviderID: ProviderProbe] = [:]
        var facts: [[String: Any]] = []
        for value in ids {
            guard let id = CampusProviderID(rawValue: value), let provider = provider(id),
                  probes[id] == nil else {
                throw CampusRustError(code: "INTERNAL_ERROR")
            }
            let valid = try validate(context, provider: id)
            if valid["action"] as? String != "ready" {
                return (valid, [:])
            }
            let probe = await provider.probeEnvironment(context)
            guard probe.providerID == id else {
                throw CampusRustError(code: "INTERNAL_ERROR")
            }
            probes[id] = probe
            facts.append(Self.probeFacts(probe))
        }
        let decision = try transition(
            "select", operation, context, requested: requested, automatic: automatic, fields: [
                "probes": facts, "now": clock().timeIntervalSince1970,
            ]
        )
        return (decision, probes)
    }

    private func provider(_ id: CampusProviderID) -> (any NetworkAuthProvider)? {
        providers.first { $0.providerID == id }
    }

    private func validate(
        _ context: CampusNetworkContext,
        provider: CampusProviderID? = nil
    ) throws -> [String: Any] {
        try send("validate", [
            "generation": context.generation, "cancelled": Task.isCancelled,
            "provider": provider?.rawValue as Any? ?? NSNull(),
        ])
    }

    private func transition(
        _ step: String,
        _ operation: Operation,
        _ context: CampusNetworkContext,
        requested: CampusProviderID? = nil,
        automatic: Bool = false,
        fields: [String: Any] = [:]
    ) throws -> [String: Any] {
        var args = fields
        args["generation"] = context.generation
        args["operation"] = operation.rawValue
        args["requested"] = requested?.rawValue
        args["automatic"] = automatic
        args["automatic_enabled"] = settings.automaticEnabled
        args["cancelled"] = Task.isCancelled
        args["providers"] = providers.map { provider -> [String: Any] in
            let id = provider.providerID
            let verified = id == .dorm ? context.dormPortalIdentityVerified : context.teachingPortalIdentityVerified
            return ["id": id.rawValue, "enabled": settings.isEnabled(id), "environment_verified": verified]
        }
        return try send(step, args)
    }

    private func send(_ step: String, _ args: [String: Any]) throws -> [String: Any] {
        if machine == nil {
            machine = try CampusRust.call("coordinator.new", ["generation": generation])["machine"] as? [String: Any]
        }
        guard var current = machine else { throw CampusRustError(code: "CORE_INVALID_RESPONSE") }
        if step != "network_changed", (current["generation"] as? NSNumber)?.uint64Value != generation {
            let response = try CampusRust.call("coordinator.network_changed", [
                "machine": current, "generation": generation,
            ])
            guard let updated = response["machine"] as? [String: Any] else {
                throw CampusRustError(code: "CORE_INVALID_RESPONSE")
            }
            current = updated
        }
        var input = args
        input["machine"] = current
        let response = try CampusRust.call("coordinator.\(step)", input)
        guard let updated = response["machine"] as? [String: Any],
              let snapshot = updated["state"] as? [String: Any],
              let decision = response["decision"] as? [String: Any] else {
            throw CampusRustError(code: "CORE_INVALID_RESPONSE")
        }
        state = try Self.decodeState(snapshot, generation: generation)
        machine = updated
        return decision
    }

    private static func decodeState(
        _ snapshot: [String: Any],
        generation: UInt64
    ) throws -> CampusCoordinatorState {
        switch snapshot["kind"] as? String {
        case "idle", "logging_out": return .idle
        case "probing": return .probing(generation)
        case "ambiguous": return .ambiguous
        case "non_campus": return .nonCampus
        case "cancelled": return .cancelled
        default: break
        }
        guard let provider = providerID(snapshot) else {
            throw CampusRustError(code: "CORE_INVALID_RESPONSE")
        }
        switch snapshot["kind"] as? String {
        case "checking_session": return .checkingSession(provider)
        case "online": return .online(provider)
        case "offline": return .offline(provider)
        case "authorizing_credential_use": return .authorizingCredentialUse(provider)
        case "logging_in": return .loggingIn(provider)
        case "backing_off":
            if let until = snapshot["until"] as? Double {
                return .backingOff(provider, Date(timeIntervalSince1970: until))
            }
        case "fatal":
            if let code = snapshot["code"] as? String { return .fatal(provider, code) }
        default: break
        }
        throw CampusRustError(code: "CORE_INVALID_RESPONSE")
    }

    private static func probeFacts(_ probe: ProviderProbe) -> [String: Any] {
        [
            "id": probe.providerID.rawValue, "support": probe.support.rawValue,
            "confidence": probe.confidence.rawValue, "source_verified": !probe.sourceIP.isEmpty,
            "error_code": probe.errorCode as Any? ?? NSNull(),
        ]
    }

    private static func sessionFacts(_ session: ProviderSessionResult) -> [String: Any] {
        let match: Bool? = switch session.accountMatch {
        case .matches: true
        case .differs: false
        case .unknown: nil
        }
        return [
            "state": session.state.rawValue, "account_match": match as Any? ?? NSNull(),
            "account_conflict": session.accountMatch == .differs,
            "exact_online_record_present": session.exactOnlineRecordPresent as Any? ?? NSNull(),
            "online_device_count": session.onlineDeviceCount.flatMap { $0 >= 0 ? $0 : nil } as Any? ?? NSNull(),
            "online_device_limit": session.onlineDeviceLimit.flatMap { $0 > 0 ? $0 : nil } as Any? ?? NSNull(),
            "error_code": session.errorCode as Any? ?? NSNull(),
        ]
    }

    private static func providerID(_ args: [String: Any]) -> CampusProviderID? {
        (args["provider"] as? String).flatMap(CampusProviderID.init(rawValue:))
    }

    private static func errorCode(_ error: Error) -> String {
        if error is CancellationError { return "OPERATION_CANCELLED" }
        return (error as? CampusRustError)?.code ?? "INTERNAL_ERROR"
    }

    private func blocked(_ decision: [String: Any], fallback: CampusProviderID) -> ProviderAuthResult {
        .blocked(Self.providerID(decision) ?? fallback, decision["error_code"] as? String ?? "INTERNAL_ERROR")
    }
}
