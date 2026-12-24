import Foundation

public struct CampusProviderProductStatus: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var accountLabel: String
    public var lifecycle: String
    public var errorCode: String?

    public init(enabled: Bool, accountLabel: String, lifecycle: String = "idle", errorCode: String? = nil) {
        self.enabled = enabled
        self.accountLabel = accountLabel
        self.lifecycle = lifecycle
        self.errorCode = errorCode
    }
}

public struct CampusProductSnapshot: Codable, Equatable, Sendable {
    public var generation: UInt64
    public var category: CampusNetworkCategory
    public var automaticEnabled: Bool
    public var dorm: CampusProviderProductStatus
    public var teaching: CampusProviderProductStatus
    /// Device occupancy reported by the selected provider.  These values are
    /// intentionally optional: a portal that does not return a trustworthy
    /// online list must remain unknown rather than being represented as zero.
    public var onlineDeviceCount: Int?
    public var onlineDeviceLimit: Int?
    public var lastErrorCode: String?

    public init(
        generation: UInt64,
        category: CampusNetworkCategory,
        automaticEnabled: Bool,
        dorm: CampusProviderProductStatus,
        teaching: CampusProviderProductStatus,
        onlineDeviceCount: Int? = nil,
        onlineDeviceLimit: Int? = nil,
        lastErrorCode: String? = nil
    ) {
        self.generation = generation
        self.category = category
        self.automaticEnabled = automaticEnabled
        self.dorm = dorm
        self.teaching = teaching
        self.onlineDeviceCount = onlineDeviceCount
        self.onlineDeviceLimit = onlineDeviceLimit
        self.lastErrorCode = lastErrorCode
    }
}

public actor CampusProductController {
    private let detector: CampusEnvironmentDetecting
    private let coordinator: CampusNetworkCoordinator
    private let settingsStore: CampusProviderSettingsStore
    private let pauseStore: PauseStore
    private let directEgressProbe: any CampusDirectEgressProbing
    private let automaticCredentialAuthorization: (@Sendable () async -> Bool)?
    private let legacyConfigurationUpdater: (@Sendable (AppConfiguration) -> Void)?
    private var configuration: CampusProductConfiguration
    private var generation: UInt64
    private var latestDetection: CampusDetection?
    private var latestStatus: CampusCoordinatorStatus?
    private var lastResult: ProviderAuthResult?
    private struct InFlightDetection {
        let id: UUID
        let generation: UInt64
        let configuration: CampusProductConfiguration
        let task: Task<CampusDetection, Never>
    }

    private var statusRefreshInProgress = false
    private var statusRefreshWaiters: [CheckedContinuation<Void, Never>] = []
    private var inFlightDetection: InFlightDetection?
    private var automaticRecoveryClaimed = false

    public init(
        detector: CampusEnvironmentDetecting,
        coordinator: CampusNetworkCoordinator,
        settingsStore: CampusProviderSettingsStore,
        pauseStore: PauseStore,
        configuration: CampusProductConfiguration,
        directEgressProbe: (any CampusDirectEgressProbing)? = nil,
        automaticCredentialAuthorization: (@Sendable () async -> Bool)? = nil,
        legacyConfigurationUpdater: (@Sendable (AppConfiguration) -> Void)? = nil,
        generation: UInt64 = 0
    ) {
        self.detector = detector
        self.coordinator = coordinator
        self.settingsStore = settingsStore
        self.pauseStore = pauseStore
        self.configuration = configuration
        self.directEgressProbe = directEgressProbe ?? UnavailableCampusDirectEgressProbe()
        self.automaticCredentialAuthorization = automaticCredentialAuthorization
        self.legacyConfigurationUpdater = legacyConfigurationUpdater
        self.generation = generation
    }

    public func currentSnapshot() -> CampusProductSnapshot {
        snapshot()
    }

    @discardableResult
    public func refresh() async -> CampusProductSnapshot {
        guard !statusRefreshInProgress, !automaticRecoveryClaimed else {
            return snapshot()
        }
        statusRefreshInProgress = true
        defer { finishStatusRefresh() }
        let currentGeneration = generation
        let currentConfiguration = configuration
        let detection = await detectEnvironment(
            generation: currentGeneration,
            configuration: currentConfiguration
        )
        guard detection.context.generation == generation,
              currentConfiguration == configuration else { return snapshot() }
        let refreshed = await coordinator.status(
            context: detection.context,
            usernames: [
                .dorm: configuration.accountLabel(for: .dorm),
                .teaching: configuration.accountLabel(for: .teaching),
            ]
        )
        guard detection.context.generation == generation,
              currentConfiguration == configuration else { return snapshot() }
        // A refresh that could not acquire the operation lock observed no new session.
        if let code = refreshed.errorCode, ["OPERATION_IN_PROGRESS", "OPERATION_CANCELLED"].contains(code),
           latestStatus != nil {
            return snapshot()
        }
        latestDetection = detection
        latestStatus = refreshed
        if refreshed.errorCode == nil {
            lastResult = nil
        }
        return snapshot()
    }

    public func login(
        requestedProvider: CampusProviderID? = nil,
        automatic: Bool = false
    ) async -> ProviderAuthResult {
        if let requestedProvider {
            guard configuration.settings(for: requestedProvider).enabled else {
                let result = ProviderAuthResult.blocked(requestedProvider, "PROVIDER_DISABLED")
                lastResult = result
                return result
            }
            guard !configuration.accountLabel(for: requestedProvider)
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let result = ProviderAuthResult.blocked(requestedProvider, "CFG_INVALID")
                lastResult = result
                return result
            }
        }
        if automatic, pauseStore.isPaused {
            return .blocked(.dorm, "PROVIDER_DISABLED")
        }
        let currentGeneration = generation
        let currentConfiguration = configuration
        let detection = await detectEnvironment(
            generation: currentGeneration,
            configuration: currentConfiguration
        )
        // A manual logout can pause recovery while network detection is suspended.
        if automatic, pauseStore.isPaused {
            return .blocked(.dorm, "PROVIDER_DISABLED")
        }
        guard detection.context.generation == generation,
              currentConfiguration == configuration else {
            return .blocked(requestedProvider ?? .dorm, "ENV_NETWORK_CHANGED")
        }
        latestDetection = detection
        guard detection.category == .dorm || detection.category == .teaching else {
            let code = detection.category == .ambiguous ? "ENV_AMBIGUOUS" : "ENV_NON_CAMPUS"
            let result = ProviderAuthResult.blocked(.dorm, code)
            lastResult = result
            return result
        }
        let providerID: CampusProviderID = detection.category == .dorm ? .dorm : .teaching
        if let requestedProvider, requestedProvider != providerID {
            let result = ProviderAuthResult.blocked(requestedProvider, "ENV_AMBIGUOUS")
            lastResult = result
            return result
        }
        let account = configuration.accountLabel(for: providerID)
        guard !account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let result = ProviderAuthResult.blocked(providerID, "CFG_INVALID")
            lastResult = result
            return result
        }
        let result = await coordinator.login(
            context: detection.context,
            username: account,
            requestedProvider: requestedProvider ?? providerID,
            automatic: automatic,
            credentialAuthorization: automatic ? automaticCredentialAuthorization : nil
        )
        record(result)
        return result
    }

    /// Performs one safe automatic recovery pass. A normal offline login is
    /// attempted first. Only an online/unknown Dorm result is followed by a
    /// source-bound external probe and the exact-online-record recovery gate.
    public func recoverAutomatically() async -> ProviderAuthResult {
        guard !automaticRecoveryClaimed else {
            return .blocked(.dorm, "OPERATION_IN_PROGRESS")
        }
        automaticRecoveryClaimed = true
        defer { automaticRecoveryClaimed = false }
        await waitForStatusRefreshToFinish()
        guard !Task.isCancelled else {
            return ProviderAuthResult(
                outcome: .cancelled,
                providerID: .dorm,
                errorCode: "OPERATION_CANCELLED"
            )
        }

        let initial = await login(requestedProvider: nil, automatic: true)
        guard let detection = latestDetection else { return initial }
        var evidence: [String: Any] = [
            "provider": detection.category.rawValue,
            "state": initial.sessionState.rawValue,
            "enabled": configuration.automaticEnabled && !pauseStore.isPaused,
            "initial_login": true,
        ]
        evidence["error_code"] = initial.errorCode
        do {
            let first = try CampusRust.call("coordinator.automatic_action", evidence)
            guard first["action"] as? String == "probe_egress" else { return initial }
            let egress = await directEgressProbe.check(context: detection.context)
            guard !Task.isCancelled, detection.context.generation == generation else {
                return .blocked(.dorm, "ENV_NETWORK_CHANGED")
            }
            evidence["egress"] = egress.available ? "available"
                : (egress.evidenceCode == "CAMPUS_EGRESS_UNAVAILABLE" ? "unavailable" : "unverified")
            evidence["enabled"] = configuration.automaticEnabled && !pauseStore.isPaused
            let next = try CampusRust.call("coordinator.automatic_action", evidence)
            guard next["action"] as? String == "recover" else { return initial }
        } catch {
            return .blocked(initial.providerID, "INTERNAL_ERROR")
        }

        let account = configuration.dorm.accountLabel
        let recovered = await coordinator.recoverStaleDormSession(
            context: detection.context,
            username: account,
            credentialAuthorization: automaticCredentialAuthorization
        )
        record(recovered)
        return recovered
    }

    private func detectEnvironment(
        generation expectedGeneration: UInt64,
        configuration expectedConfiguration: CampusProductConfiguration
    ) async -> CampusDetection {
        if let existing = inFlightDetection {
            if existing.generation == expectedGeneration,
               existing.configuration == expectedConfiguration {
                return await existing.task.value
            }
            existing.task.cancel()
            inFlightDetection = nil
        }
        let id = UUID()
        let detector = self.detector
        let task = Task {
            await detector.detect(
                generation: expectedGeneration,
                configuration: expectedConfiguration
            )
        }
        inFlightDetection = InFlightDetection(
            id: id,
            generation: expectedGeneration,
            configuration: expectedConfiguration,
            task: task
        )
        let detection = await task.value
        if inFlightDetection?.id == id {
            inFlightDetection = nil
        }
        return detection
    }

    private func waitForStatusRefreshToFinish() async {
        guard statusRefreshInProgress else { return }
        await withCheckedContinuation { continuation in
            statusRefreshWaiters.append(continuation)
        }
    }

    private func finishStatusRefresh() {
        statusRefreshInProgress = false
        let waiters = statusRefreshWaiters
        statusRefreshWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    /// Accept the legacy spelling while following the ordinary manual login path.
    public func forceLogin(
        requestedProvider: CampusProviderID? = nil
    ) async -> ProviderAuthResult {
        guard requestedProvider != .teaching else {
            return .blocked(.teaching, "AUTH_DEVICE_REPLACEMENT_UNSUPPORTED")
        }
        return await login(requestedProvider: .dorm)
    }

    public func logout(providerID: CampusProviderID) async -> ProviderAuthResult {
        if providerID == .teaching || coordinator.prefersThisMac() {
            do {
                try pauseStore.pause()
            } catch {
                let result = ProviderAuthResult.blocked(providerID, "INTERNAL_ERROR")
                lastResult = result
                return result
            }
        }
        let currentGeneration = generation
        let currentConfiguration = configuration
        let detection = await detectEnvironment(
            generation: currentGeneration,
            configuration: currentConfiguration
        )
        guard detection.context.generation == generation,
              currentConfiguration == configuration else {
            return .blocked(providerID, "ENV_NETWORK_CHANGED")
        }
        latestDetection = detection
        let account = configuration.accountLabel(for: providerID)
        let result = await coordinator.logout(
            context: detection.context,
            username: account,
            providerID: providerID
        )
        record(result)
        return result
    }

    public func networkChanged() async {
        generation &+= 1
        inFlightDetection?.task.cancel()
        inFlightDetection = nil
        latestDetection = nil
        latestStatus = nil
        lastResult = nil
        await coordinator.networkChanged(to: generation)
    }

    public func updateConfiguration(_ configuration: CampusProductConfiguration) async throws {
        try settingsStore.save(configuration)
        self.configuration = configuration
        await coordinator.updateSettings(configuration.coordinatorSettings)
        await coordinator.clearSafetyState()
        inFlightDetection?.task.cancel()
        inFlightDetection = nil
        latestDetection = nil
        latestStatus = nil
        lastResult = nil
    }

    public func updateLegacyConfiguration(_ legacy: AppConfiguration) {
        legacyConfigurationUpdater?(legacy)
        inFlightDetection?.task.cancel()
        inFlightDetection = nil
        latestDetection = nil
        latestStatus = nil
        lastResult = nil
    }

    public func clearSafetyState(for providerID: CampusProviderID? = nil) async {
        await coordinator.clearSafetyState(for: providerID)
        lastResult = nil
    }

    public func pause() throws {
        try pauseStore.pause()
    }

    public func resume() async throws {
        if !configuration.automaticEnabled {
            var updated = configuration
            updated.automaticEnabled = true
            try settingsStore.save(updated)
            configuration = updated
            await coordinator.updateSettings(updated.coordinatorSettings)
        }
        try pauseStore.resume()
    }

    private func snapshot() -> CampusProductSnapshot {
        let category = latestDetection?.category ?? .unknown
        let selectedProvider = latestStatus?.providerID
        let selectedLifecycle = latestStatus?.session?.state.rawValue ?? "idle"
        return CampusProductSnapshot(
            generation: generation,
            category: category,
            automaticEnabled: configuration.automaticEnabled && !pauseStore.isPaused,
            dorm: CampusProviderProductStatus(
                enabled: configuration.dorm.enabled,
                accountLabel: Self.maskedAccount(configuration.accountLabel(for: .dorm)),
                lifecycle: selectedProvider == .dorm ? selectedLifecycle : "idle",
                errorCode: selectedProvider == .dorm
                    ? latestStatus?.errorCode
                    : (lastResult?.providerID == .dorm ? lastResult?.errorCode : nil)
            ),
            teaching: CampusProviderProductStatus(
                enabled: configuration.teaching.enabled,
                accountLabel: Self.maskedAccount(configuration.accountLabel(for: .teaching)),
                lifecycle: selectedProvider == .teaching ? selectedLifecycle : "idle",
                errorCode: selectedProvider == .teaching
                    ? latestStatus?.errorCode
                    : (lastResult?.providerID == .teaching ? lastResult?.errorCode : nil)
            ),
            onlineDeviceCount: latestStatus?.session?.onlineDeviceCount,
            onlineDeviceLimit: latestStatus?.session?.onlineDeviceLimit,
            lastErrorCode: latestDetection?.errorCode
                ?? (latestStatus != nil ? latestStatus?.errorCode : lastResult?.errorCode)
        )
    }

    private func record(_ result: ProviderAuthResult) {
        lastResult = result
        guard result.sessionState != .unknown else { return }
        latestStatus = CampusCoordinatorStatus(
            providerID: result.providerID,
            session: ProviderSessionResult(
                state: result.sessionState,
                accountMatch: result.accountMatch,
                clientIP: result.clientIP,
                onlineDeviceCount: result.onlineDeviceCount,
                onlineDeviceLimit: result.onlineDeviceLimit,
                errorCode: result.errorCode,
                retryable: result.retryable
            ),
            errorCode: result.errorCode
        )
    }

    private static func maskedAccount(_ account: String) -> String {
        let trimmed = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let local = String(parts[0])
        let masked: String
        if local.count < 3 {
            masked = "****"
        } else {
            masked = "\(local.first!)***\(local.last!)"
        }
        return parts.count == 2 ? masked + "@" + String(parts[1]) : masked
    }
}

public enum CampusProductRuntime {
    public static func make(
        paths: AppPaths = .standard,
        credentialAccessMode: CampusCredentialAccessMode = .local,
        prefersThisMac: @escaping @Sendable () -> Bool = { true },
        automaticCredentialAuthorization: (@Sendable () async -> Bool)? = nil
    ) throws -> CampusProductController {
        let configurationStore = ConfigurationStore(paths: paths)
        let legacy = try configurationStore.load().configuration
        let logger = AppLogger(fileURL: paths.logFile)
        let settingsStore = CampusProviderSettingsStore(fileURL: paths.campusProviderConfigurationFile)
        let settings = try settingsStore.load(legacyConfiguration: legacy)
        let broker = CampusKeychainCredentialBroker(
            settingsStore: settingsStore,
            accessMode: credentialAccessMode
        )
        let legacyBox = LegacyConfigurationBox(legacy)
        let dorm = DormDrCOMProvider(
            client: DrCOMClient(configurationProvider: { legacyBox.current }, logger: logger)
        )
        let teaching = TeachingSRunProvider(transport: SRunHTTPTransport())
        let coordinator = CampusNetworkCoordinator(
            providers: [dorm, teaching],
            credentialBroker: broker,
            settings: settings.coordinatorSettings,
            prefersThisMac: prefersThisMac,
            authenticationLockURL: paths.authenticationLockFile
        )
        let detector = CampusEnvironmentDetector(
            legacyConfigurationProvider: { legacyBox.current },
            logger: logger
        )
        return CampusProductController(
            detector: detector,
            coordinator: coordinator,
            settingsStore: settingsStore,
            pauseStore: PauseStore(
                fileURL: paths.pauseFile,
                lockFileURL: paths.pauseLockFile,
                legacyFileURL: AppPaths.legacyPauseFile,
                migrationFileURL: paths.legacyPauseMigrationFile
            ),
            configuration: settings,
            directEgressProbe: CampusDirectEgressProbe(
                configurationProvider: { legacyBox.current },
                logger: logger
            ),
            automaticCredentialAuthorization: automaticCredentialAuthorization,
            legacyConfigurationUpdater: { legacyBox.update($0) }
        )
    }
}

private final class LegacyConfigurationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppConfiguration

    init(_ value: AppConfiguration) { self.value = value }

    var current: AppConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func update(_ newValue: AppConfiguration) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}
