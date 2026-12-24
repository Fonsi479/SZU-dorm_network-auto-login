import Foundation
import Testing
@testable import SZUNetCore

@Suite("Campus product configuration and CLI", .serialized)
struct CampusProductTests {
    @Test("Dorm transport reasons are converted to the public stable-code contract")
    func dormReasonsUseStableCodes() {
        #expect(DormDrCOMErrorCode.login("password_error") == "AUTH_BAD_PASSWORD")
        #expect(DormDrCOMErrorCode.login("portal_interface_changed") == "ENV_PORTAL_IDENTITY_UNVERIFIED")
        #expect(DormDrCOMErrorCode.login("login_not_confirmed") == "AUTH_NOT_CONFIRMED")
        #expect(DormDrCOMErrorCode.login("request_exception") == "NET_TIMEOUT")
        #expect(DormDrCOMErrorCode.logout("logout_not_confirmed") == "SESSION_ONLINE")
        #expect(DormDrCOMErrorCode.logout("session_state_unknown") == "SESSION_UNKNOWN")
        #expect(DormDrCOMErrorCode.logout("terminal_ip_not_found") == "ENV_SOURCE_ROUTE_UNVERIFIED")
        #expect(DormDrCOMErrorCode.logout("untrusted-server-detail") == "INTERNAL_ERROR")
    }

    @Test("a Core-verified Dorm login refreshes device occupancy once")
    func verifiedDormLoginIsNotRechecked() async {
        let service = VerifiedDormService()
        let provider = DormDrCOMProvider(client: service)
        let context = CampusNetworkContext(
            generation: 0,
            sourceIP: "198.51.100.27",
            sourceRouteBound: true,
            dormPortalIdentityVerified: true
        )
        let probe = ProviderProbe(
            providerID: .dorm,
            support: .supported,
            confidence: .verified,
            sourceIP: context.sourceIP
        )

        let result = await provider.login(
            context,
            probe: probe,
            username: "fixture-account",
            credential: CredentialHandle("fixture-password")
        )

        #expect(result.outcome == .succeeded)
        #expect(result.sessionState == .online)
        #expect(await service.sessionChecks == 1)
    }

    @Test("unconfirmed Dorm acknowledgements enter backoff instead of retrying on every trigger")
    func unconfirmedDormLoginIsRetryable() async {
        for result in [
            LoginResult(status: .unknown, reason: "login_not_confirmed"),
            LoginResult(status: .failed, reason: "server_failed"),
        ] {
            let service = VerifiedDormService(loginResult: result)
            let provider = DormDrCOMProvider(client: service)
            let context = CampusNetworkContext(generation: 0, sourceIP: "198.51.100.27")
            let probe = ProviderProbe(
                providerID: .dorm, support: .supported, confidence: .verified,
                sourceIP: context.sourceIP
            )
            let auth = await provider.login(
                context, probe: probe, username: "synthetic-only",
                credential: CredentialHandle("synthetic-only")
            )
            #expect(auth.errorCode == "AUTH_NOT_CONFIRMED")
            #expect(auth.retryable)
            #expect(await service.sessionChecks == 0)
        }
    }

    @Test("schema v2 defaults keep Dorm on, Teaching off, and contain no secret fields")
    func defaultsAndSafeEncoding() throws {
        let configuration = CampusProductConfiguration.default
        let data = try JSONEncoder().encode(configuration)
        let text = String(decoding: data, as: UTF8.self).lowercased()

        #expect(configuration.schemaVersion == 2)
        #expect(configuration.dorm.enabled)
        #expect(!configuration.teaching.enabled)
        #expect(!configuration.teachingUsesDormCredentials)
        #expect(!text.contains("password"))
        #expect(!text.contains("secret"))
        #expect(!text.contains("token"))
        #expect(!text.contains("cookie"))
    }

    @Test("schema v2 JSON without the reuse key remains compatible and defaults to independent credentials")
    func oldSchemaV2DefaultsToIndependentCredentials() throws {
        let data = Data(#"{"schemaVersion":2,"automaticEnabled":true,"dorm":{"enabled":true,"accountLabel":"dorm-label","credentialReference":"dorm-ref"},"teaching":{"enabled":false,"accountLabel":"","credentialReference":"teaching-ref"},"teachingPortalURL":"https://net.szu.edu.cn/srun_portal_pc"}"#.utf8)

        let decoded = try JSONDecoder().decode(CampusProductConfiguration.self, from: data)

        #expect(decoded.schemaVersion == 2)
        #expect(!decoded.teaching.enabled)
        #expect(!decoded.teachingUsesDormCredentials)
        #expect(decoded.accountLabel(for: .teaching).isEmpty)
        #expect(decoded.credentialProvider(for: .teaching) == .teaching)
    }

    @Test("Teaching credential reuse selects Dorm values without changing raw Teaching settings")
    func teachingCredentialSourceIsExplicitAndIndependentByDefault() {
        var configuration = CampusProductConfiguration(
            dorm: .init(enabled: false, accountLabel: "dorm-user", credentialReference: "dorm-ref"),
            teaching: .init(enabled: true, accountLabel: "teaching-user", credentialReference: "teaching-ref")
        )

        #expect(configuration.accountLabel(for: .teaching) == "teaching-user")
        #expect(configuration.credentialProvider(for: .teaching) == .teaching)

        configuration.teachingUsesDormCredentials = true

        #expect(configuration.accountLabel(for: .teaching) == "dorm-user")
        #expect(configuration.credentialProvider(for: .teaching) == .dorm)
        #expect(configuration.settings(for: .teaching).enabled)
        #expect(configuration.settings(for: .teaching).accountLabel == "teaching-user")
        #expect(configuration.settings(for: .teaching).credentialReference == "teaching-ref")
        #expect(!configuration.settings(for: .dorm).enabled)
    }

    @Test("schema v1 migration preserves Dorm account reference and never enables Teaching")
    func schemaV1Migration() {
        var legacy = AppConfiguration.default
        legacy.user.username = "student-label"
        legacy.security.keychainAccount = "legacy-reference"
        let migrated = CampusProductConfiguration.migrating(legacy)

        #expect(migrated.dorm.enabled)
        #expect(migrated.dorm.accountLabel == "student-label")
        #expect(migrated.dorm.credentialReference == "legacy-reference")
        #expect(!migrated.teaching.enabled)
    }

    @Test("provider settings reject unsafe credential references and portal hosts")
    func providerSettingsValidation() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        var configuration = CampusProductConfiguration.default
        configuration.teaching.credentialReference = "bad reference with spaces"
        #expect(throws: SZUNetError.self) { try store.save(configuration) }

        configuration.teaching.credentialReference = "teaching-default"
        configuration.teachingPortalURL = "https://example.invalid/srun_portal_pc"
        #expect(throws: SZUNetError.self) { try store.save(configuration) }
    }

    @Test("credential broker opens only an enabled selected provider reference")
    func brokerProviderBoundary() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsStore = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        var settings = CampusProductConfiguration.default
        settings.dorm.accountLabel = "label"
        settings.dorm.credentialReference = "dorm-ref"
        settings.teaching.credentialReference = "teaching-ref"
        settings.teachingUsesDormCredentials = true
        try settingsStore.save(settings)
        let store = CampusCredentialStoreSpy(values: ["dorm-ref": "synthetic-value", "teaching-ref": "unused"])
        let broker = CampusKeychainCredentialBroker(settingsStore: settingsStore, credentialStore: store)

        #expect(try await broker.openCredential(for: .dorm, username: "label") != nil)
        #expect(try await broker.openCredential(for: .teaching, username: "label") == nil)
        #expect(store.readAccounts == ["dorm-ref"])
    }

    @Test("enabled Teaching can explicitly reuse Dorm reference and Keychain service when Dorm is off")
    func brokerTeachingReusesDormCredentialWithoutChangingTeachingSettings() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsStore = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        var settings = CampusProductConfiguration.default
        settings.dorm.enabled = false
        settings.dorm.accountLabel = "dorm-label"
        settings.dorm.credentialReference = "dorm-ref"
        settings.teaching.enabled = true
        settings.teaching.credentialReference = "teaching-ref"
        settings.teachingUsesDormCredentials = true
        try settingsStore.save(settings)
        let store = CampusCredentialStoreSpy(values: ["dorm-ref": "synthetic-dorm-value", "teaching-ref": "unused"])
        let broker = CampusKeychainCredentialBroker(settingsStore: settingsStore, credentialStore: store)

        let credential = try await broker.openCredential(for: .teaching, username: "dorm-label")

        #expect(credential != nil)
        #expect(store.readAccounts == ["dorm-ref"])
        #expect(store.readServices == [CampusKeychainCredentialBroker.serviceName(for: .dorm)])
        #expect(try settingsStore.load().teaching.credentialReference == "teaching-ref")
        #expect(store.writeCount == 0)
        store.readAccounts.removeAll()
        settings.teachingUsesDormCredentials = false
        settings.teaching.accountLabel = "independent-label"
        try settingsStore.save(settings)
        #expect(try await broker.openCredential(for: .teaching, username: "dorm-label") == nil)
        #expect(store.readAccounts.isEmpty)
        #expect(try await broker.openCredential(for: .teaching, username: "independent-label") != nil)
        #expect(store.readAccounts == ["teaching-ref"])
        #expect(store.readServices.last == CampusKeychainCredentialBroker.serviceName(for: .teaching))
    }

    @Test("explicit disabled or unconfigured Teaching returns its setup error before probing")
    func teachingSetupPrecedesEnvironmentProbe() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let detector = TeachingDetectorStub()
        let broker = CountingCredentialBroker()
        let settings = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        var configuration = CampusProductConfiguration.default
        let coordinator = CampusNetworkCoordinator(
            providers: [], credentialBroker: broker,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: detector, coordinator: coordinator, settingsStore: settings,
            pauseStore: makePauseStore(root), configuration: configuration
        )
        let disabled = await controller.login(requestedProvider: .teaching)
        #expect(disabled.providerID == .teaching)
        #expect(disabled.errorCode == "PROVIDER_DISABLED")
        configuration.teaching.enabled = true
        configuration.teachingUsesDormCredentials = true
        try await controller.updateConfiguration(configuration)
        let missingAccount = await controller.login(requestedProvider: .teaching)
        #expect(missingAccount.errorCode == "CFG_INVALID")
        #expect(await detector.calls == 0)
        #expect(await broker.readCount == 0)
    }

    @Test("automatic Teaching recovery uses the reused account for status and authentication")
    func automaticTeachingRecoveryUsesDormAccount() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(enabled: false, accountLabel: "fixture-dorm", credentialReference: "dorm-ref"),
            teaching: .init(enabled: true, accountLabel: "old-independent", credentialReference: "teaching-ref"),
            teachingUsesDormCredentials: true
        )
        let settings = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try settings.save(configuration)
        let credentials = CampusCredentialStoreSpy(values: ["dorm-ref": "synthetic-only"])
        let broker = CampusKeychainCredentialBroker(settingsStore: settings, credentialStore: credentials)
        let provider = ProductProviderStub(providerID: .teaching)
        let coordinator = CampusNetworkCoordinator(
            providers: [provider], credentialBroker: broker, settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: TeachingDetectorStub(), coordinator: coordinator, settingsStore: settings,
            pauseStore: makePauseStore(root), configuration: configuration
        )
        let status = await controller.refresh()
        #expect(status.teaching.accountLabel == "f***m")
        let result = await controller.recoverAutomatically()
        #expect(result.outcome == .succeeded)
        #expect(result.providerID == .teaching)
        #expect(await provider.sessionUsernames == ["fixture-dorm", "fixture-dorm"])
        #expect(await provider.loginUsernames == ["fixture-dorm"])
        #expect(credentials.readAccounts == ["dorm-ref"])
        #expect(credentials.readServices == [CampusKeychainCredentialBroker.serviceName(for: .dorm)])
        #expect(credentials.writeCount == 0)
    }

    @Test("detector uses injected evidence and fails closed on ambiguity")
    func detectorCategories() async throws {
        let portal = try #require(URL(string: "https://net.szu.edu.cn/srun_portal_pc"))
        let html = "<script>var CONFIG={acid:'17',ip:'203.0.113.41'};</script>"
        let settings = CampusProductConfiguration(teachingPortalURL: portal.absoluteString)
        let dormProbe = ProductNetworkProbe(dormVerified: true)
        let detector = CampusEnvironmentDetector(
            legacyConfiguration: .default,
            networkProbe: dormProbe,
            routeResolver: ProductRouteResolver(route: SourceRoute(reachable: true, sourceIP: "203.0.113.41")),
            teachingLoader: ProductTeachingLoader(html: html)
        )

        var enabledSettings = settings
        enabledSettings.teaching.enabled = true
        let result = await detector.detect(generation: 7, configuration: enabledSettings)
        #expect(result.category == .ambiguous)
        #expect(result.errorCode == "ENV_AMBIGUOUS")
        #expect(result.context.generation == 7)
    }

    @Test("disabled Providers perform zero environment probes")
    func disabledProvidersDoNotProbe() async {
        let network = ProductNetworkProbe(dormVerified: true)
        let route = ProductRouteResolver(
            route: SourceRoute(reachable: true, sourceIP: "203.0.113.41")
        )
        let detector = CampusEnvironmentDetector(
            legacyConfiguration: .default,
            networkProbe: network,
            routeResolver: route,
            teachingLoader: ProductTeachingLoader(
                html: "<script>var CONFIG={acid:'17',ip:'203.0.113.41'};</script>"
            )
        )
        var settings = CampusProductConfiguration.default
        settings.dorm.enabled = false
        settings.teaching.enabled = false

        let result = await detector.detect(generation: 0, configuration: settings)

        #expect(result.category == .unknown)
        #expect(network.probeCalls == 0)
        #expect(route.resolveCalls == 0)
    }

    @Test("each enabled Provider probes only its own environment")
    func providerSpecificDetection() async {
        let network = ProductNetworkProbe(dormVerified: true)
        let route = ProductRouteResolver(
            route: SourceRoute(reachable: true, sourceIP: "203.0.113.41")
        )
        let detector = CampusEnvironmentDetector(
            legacyConfiguration: .default,
            networkProbe: network,
            routeResolver: route,
            teachingLoader: ProductTeachingLoader(
                html: "<script>var CONFIG={acid:'17',ip:'203.0.113.41'};</script>"
            )
        )
        var dormOnly = CampusProductConfiguration.default
        _ = await detector.detect(generation: 0, configuration: dormOnly)
        #expect(network.probeCalls == 1)
        #expect(route.resolveCalls == 0)

        dormOnly.dorm.enabled = false
        dormOnly.teaching.enabled = true
        _ = await detector.detect(generation: 1, configuration: dormOnly)
        #expect(network.probeCalls == 1)
        #expect(route.resolveCalls == 1)
    }

    @Test("JSON CLI rejects secret fields and emits one response object")
    func cliSecretRejectionAndSingleObject() async throws {
        let handler = CampusCLIHandlerSpy()
        let forbidden = Data(#"{"schemaVersion":1,"requestId":"r1","command":"status","password":"no"}"#.utf8)
        let rejected = await CampusCLIProcessor.process(forbidden, handler: handler)
        #expect(rejected.errorCode == "CFG_INVALID")
        #expect(await handler.calls == 0)

        let request = try JSONEncoder().encode(CampusCLIRequest(requestId: "r2", command: .status))
        let accepted = await CampusCLIProcessor.process(request, handler: handler)
        let encoded = CampusCLIProcessor.encode(accepted)
        let object = try #require(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        let required = Set([
            "schemaVersion", "requestId", "outcome", "provider", "networkContext",
            "sessionState", "errorCode", "retryable", "message", "timestamp",
        ])
        #expect(required.isSubset(of: Set(object.keys)))
        #expect(object["errorCode"] is NSNull)
        #expect(object["automaticEnabled"] as? Bool == true)
        #expect(object["ownerAppRunning"] as? Bool == true)
        #expect(object["networkProbeEnabled"] as? Bool == true)
        #expect(object["probeIntervalSeconds"] as? Int == 120)
        #expect(await handler.calls == 1)
        #expect(String(decoding: encoded, as: UTF8.self).split(separator: "\n").count == 1)
    }

    @Test("automation preferences expose only bounded probe controls")
    func automationPreferencesAreBounded() throws {
        let suiteName = "SZUNetCoreTests.AutomationPreferences.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(CampusAutomationPreferences.networkProbeEnabled(in: defaults))
        #expect(
            CampusAutomationPreferences.probeIntervalSeconds(in: defaults)
                == CampusAutomationPreferences.defaultProbeIntervalSeconds
        )

        CampusAutomationPreferences.setNetworkProbeEnabled(false, in: defaults)
        #expect(!CampusAutomationPreferences.networkProbeEnabled(in: defaults))
        #expect(CampusAutomationPreferences.setProbeIntervalSeconds(120, in: defaults) == 120)
        #expect(CampusAutomationPreferences.probeIntervalSeconds(in: defaults) == 120)
        #expect(
            CampusAutomationPreferences.setProbeIntervalSeconds(7, in: defaults)
                == CampusAutomationPreferences.defaultProbeIntervalSeconds
        )
    }

    @Test("product snapshots mask full account labels before CLI or Feature export")
    func productSnapshotMasksAccounts() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(
                enabled: true,
                accountLabel: "synthetic-user@hlw",
                credentialReference: "dorm-ref"
            ),
            teaching: .init(enabled: true, accountLabel: "teaching-user", credentialReference: "teaching-ref"),
            teachingUsesDormCredentials: true
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let coordinator = CampusNetworkCoordinator(
            providers: [],
            credentialBroker: CampusCredentialBrokerStub(),
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: CampusDetectorStub(),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: PauseStore(
                fileURL: root.appendingPathComponent("pause.json"),
                lockFileURL: root.appendingPathComponent("pause.lock"),
                legacyFileURL: root.appendingPathComponent("legacy-pause"),
                migrationFileURL: root.appendingPathComponent("pause-migrated")
            ),
            configuration: configuration
        )

        let snapshot = await controller.currentSnapshot()
        let encoded = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(snapshot.dorm.accountLabel == "s***r@hlw")
        #expect(snapshot.teaching.accountLabel == "s***r@hlw")
        #expect(!encoded.contains("synthetic-user"))
    }

    @Test("resume restores both the persisted automatic switch and pause gate")
    func resumeRestoresAutomaticLoginState() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var configuration = CampusProductConfiguration.default
        configuration.automaticEnabled = false
        let store = CampusProviderSettingsStore(
            fileURL: root.appendingPathComponent("providers.json")
        )
        try store.save(configuration)
        let pauseStore = PauseStore(
            fileURL: root.appendingPathComponent("pause.json"),
            lockFileURL: root.appendingPathComponent("pause.lock"),
            legacyFileURL: root.appendingPathComponent("legacy-pause"),
            migrationFileURL: root.appendingPathComponent("pause-migrated")
        )
        try pauseStore.pause()
        let coordinator = CampusNetworkCoordinator(
            providers: [],
            credentialBroker: CampusCredentialBrokerStub(),
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: CampusDetectorStub(),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: pauseStore,
            configuration: configuration
        )

        #expect(!(await controller.currentSnapshot()).automaticEnabled)
        try await controller.resume()

        #expect((await controller.currentSnapshot()).automaticEnabled)
        #expect(!pauseStore.isPaused)
        #expect(try store.load().automaticEnabled)
    }

    @Test("product refresh reports the selected Provider session without reading credentials")
    func productRefreshIsCredentialFree() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(
                enabled: true,
                accountLabel: "synthetic-user",
                credentialReference: "dorm-ref"
            )
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let broker = CountingCredentialBroker()
        let coordinator = CampusNetworkCoordinator(
            providers: [ProductProviderStub()],
            credentialBroker: broker,
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: DormDetectorStub(),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: PauseStore(
                fileURL: root.appendingPathComponent("pause.json"),
                lockFileURL: root.appendingPathComponent("pause.lock"),
                legacyFileURL: root.appendingPathComponent("legacy-pause"),
                migrationFileURL: root.appendingPathComponent("pause-migrated")
            ),
            configuration: configuration
        )

        let snapshot = await controller.refresh()

        #expect(snapshot.category == .dorm)
        #expect(snapshot.dorm.lifecycle == "offline")
        #expect(await broker.readCount == 0)
    }

    @Test("automatic recovery handles false-online Dorm evidence exactly once")
    func automaticRecoveryHandlesFalseOnlineEvidence() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(
                enabled: true,
                accountLabel: "synthetic-user",
                credentialReference: "dorm-ref"
            )
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let provider = ProductRecoveryProvider(sessions: [
            ProviderSessionResult(
                state: .online,
                accountMatch: .matches,
                exactOnlineRecordPresent: false,
                onlineDeviceCount: 2,
                onlineDeviceLimit: 3
            ),
            ProviderSessionResult(
                state: .unknown,
                accountMatch: .matches,
                exactOnlineRecordPresent: false,
                onlineDeviceCount: 2,
                onlineDeviceLimit: 3,
                errorCode: "SESSION_UNKNOWN"
            ),
        ])
        let broker = CountingCredentialBroker()
        let direct = ProductDirectEgressProbe(available: false)
        let coordinator = CampusNetworkCoordinator(
            providers: [provider],
            credentialBroker: broker,
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: DormDetectorStub(),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: makePauseStore(root),
            configuration: configuration,
            directEgressProbe: direct,
            automaticCredentialAuthorization: { true }
        )

        let result = await controller.recoverAutomatically()

        #expect(result.outcome == .succeeded)
        #expect(await direct.checkCount == 1)
        #expect(await provider.sessionCount == 2)
        #expect(await provider.loginCount == 1)
        #expect(await broker.readCount == 1)
    }

    @Test("automatic recovery restores a definitively offline Dorm session without a device list",
          arguments: [true, false])
    func automaticRecoveryRestoresOfflineDormWithoutDeviceList(initiallyOnline: Bool) async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(
                enabled: true,
                accountLabel: "synthetic-user",
                credentialReference: "dorm-ref"
            )
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let onlineSession = ProviderSessionResult(state: .online, accountMatch: .matches)
        let provider = ProductRecoveryProvider(sessions: (initiallyOnline ? [onlineSession] : []) + [
            ProviderSessionResult(
                state: .offline,
                accountMatch: .unknown,
                exactOnlineRecordPresent: nil,
                onlineDeviceCount: nil,
                onlineDeviceLimit: 3
            ),
            onlineSession,
        ])
        let broker = CountingCredentialBroker()
        let direct = ProductDirectEgressProbe(available: false)
        let controller = CampusProductController(
            detector: DormDetectorStub(),
            coordinator: CampusNetworkCoordinator(
                providers: [provider],
                credentialBroker: broker,
                settings: configuration.coordinatorSettings,
                authenticationLockURL: root.appendingPathComponent("auth.lock")
            ),
            settingsStore: store,
            pauseStore: makePauseStore(root),
            configuration: configuration,
            directEgressProbe: direct,
            automaticCredentialAuthorization: { true }
        )

        let result = await controller.recoverAutomatically()

        #expect(result.outcome == .succeeded)
        #expect(result.sessionState == .online)
        #expect(await provider.sessionCount == (initiallyOnline ? 2 : 1))
        #expect(await provider.loginCount == 1)
        #expect(await broker.readCount == 1)
        #expect(await direct.checkCount == (initiallyOnline ? 1 : 0))
        let refreshed = await controller.refresh()
        #expect(refreshed.dorm.lifecycle == "online")
        #expect(refreshed.onlineDeviceCount == nil)
        #expect(await provider.loginCount == 1)
    }

    @Test("direct egress success or an existing exact record never logs in")
    func automaticRecoveryAvoidsRedundantLogin() async throws {
        for (directAvailable, directEvidence, exactPresent, expectedCode) in [
            (true, "CAMPUS_EGRESS_AVAILABLE", false, "SESSION_ONLINE"),
            (false, "CAMPUS_EGRESS_UNAVAILABLE", true, "NET_CAMPUS_EGRESS_UNAVAILABLE"),
            (false, "ENV_SOURCE_ROUTE_UNVERIFIED", false, "SESSION_ONLINE"),
            (false, "CAMPUS_EGRESS_PARTIAL", false, "SESSION_ONLINE"),
        ] {
            let root = temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let configuration = CampusProductConfiguration(
                dorm: .init(
                    enabled: true,
                    accountLabel: "synthetic-user",
                    credentialReference: "dorm-ref"
                )
            )
            let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
            try store.save(configuration)
            let session = ProviderSessionResult(
                state: .online,
                accountMatch: .matches,
                exactOnlineRecordPresent: exactPresent,
                onlineDeviceCount: 2,
                onlineDeviceLimit: 3
            )
            let provider = ProductRecoveryProvider(sessions: [session, session])
            let broker = CountingCredentialBroker()
            let direct = ProductDirectEgressProbe(
                available: directAvailable,
                evidenceCode: directEvidence
            )
            let coordinator = CampusNetworkCoordinator(
                providers: [provider],
                credentialBroker: broker,
                settings: configuration.coordinatorSettings,
                authenticationLockURL: root.appendingPathComponent("auth.lock")
            )
            let controller = CampusProductController(
                detector: DormDetectorStub(),
                coordinator: coordinator,
                settingsStore: store,
                pauseStore: makePauseStore(root),
                configuration: configuration,
                directEgressProbe: direct,
                automaticCredentialAuthorization: { true }
            )

            let result = await controller.recoverAutomatically()

            #expect(result.errorCode == expectedCode)
            #expect(await provider.loginCount == 0)
            #expect(await broker.readCount == 0)
        }
    }

    @Test("automatic recovery waits for an in-flight status refresh")
    func automaticRecoveryWaitsForStatusRefresh() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(
                enabled: true,
                accountLabel: "synthetic-user",
                credentialReference: "dorm-ref"
            )
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let provider = BlockingProductProvider()
        let broker = CountingCredentialBroker()
        let coordinator = CampusNetworkCoordinator(
            providers: [provider],
            credentialBroker: broker,
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: DormDetectorStub(),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: makePauseStore(root),
            configuration: configuration,
            automaticCredentialAuthorization: { true }
        )

        let refresh = Task { await controller.refresh() }
        await provider.waitUntilFirstSessionStarted()
        let recovery = Task { await controller.recoverAutomatically() }
        await Task.yield()
        #expect(await broker.readCount == 0)

        await provider.releaseFirstSession()
        _ = await refresh.value
        let result = await recovery.value

        #expect(result.outcome == .succeeded)
        #expect(result.errorCode != "OPERATION_IN_PROGRESS")
        #expect(await provider.sessionCount == 2)
        #expect(await provider.loginCount == 1)
        #expect(await broker.readCount == 1)
    }

    @Test("status refresh coalesces while stale-session recovery is active")
    func statusRefreshDoesNotInterruptStaleRecovery() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(
                enabled: true,
                accountLabel: "synthetic-user",
                credentialReference: "dorm-ref"
            )
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let provider = ProductRecoveryProvider(sessions: [
            ProviderSessionResult(
                state: .online,
                accountMatch: .matches,
                exactOnlineRecordPresent: false,
                onlineDeviceCount: 2,
                onlineDeviceLimit: 3
            ),
            ProviderSessionResult(
                state: .unknown,
                accountMatch: .matches,
                exactOnlineRecordPresent: false,
                onlineDeviceCount: 2,
                onlineDeviceLimit: 3,
                errorCode: "SESSION_UNKNOWN"
            ),
        ])
        let broker = CountingCredentialBroker()
        let direct = BlockingProductDirectEgressProbe()
        let coordinator = CampusNetworkCoordinator(
            providers: [provider],
            credentialBroker: broker,
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: DormDetectorStub(),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: makePauseStore(root),
            configuration: configuration,
            directEgressProbe: direct,
            automaticCredentialAuthorization: { true }
        )

        let recovery = Task { await controller.recoverAutomatically() }
        await direct.waitUntilCheckStarted()
        let snapshot = await controller.refresh()

        #expect(snapshot.lastErrorCode != "OPERATION_IN_PROGRESS")
        #expect(await provider.sessionCount == 1)

        await direct.releaseCheck()
        let result = await recovery.value
        #expect(result.outcome == .succeeded)
        #expect(result.errorCode != "OPERATION_IN_PROGRESS")
        #expect(await provider.sessionCount == 2)
        #expect(await provider.loginCount == 1)
        #expect(await broker.readCount == 1)
    }

    @Test("a blocked refresh keeps the last verified session instead of erasing it")
    func blockedRefreshKeepsLastVerifiedSession() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(
                enabled: true,
                accountLabel: "synthetic-user",
                credentialReference: "dorm-ref"
            )
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let provider = SecondSessionBlockingProvider()
        let broker = CountingCredentialBroker()
        let coordinator = CampusNetworkCoordinator(
            providers: [provider],
            credentialBroker: broker,
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock"),
            operationWaitTimeout: .zero
        )
        let controller = CampusProductController(
            detector: DormDetectorStub(),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: makePauseStore(root),
            configuration: configuration
        )

        let verified = await controller.refresh()
        #expect(verified.lastErrorCode == nil)
        #expect(verified.dorm.lifecycle == "offline")

        // A manual login owns the operation slot while the presentation lane
        // refreshes behind it.
        let login = Task { await controller.login() }
        await provider.waitUntilBlocked()
        let blocked = await controller.refresh()

        #expect(blocked.lastErrorCode != "OPERATION_IN_PROGRESS")
        #expect(blocked.dorm.lifecycle == "offline")
        #expect(blocked.onlineDeviceCount == 2)
        #expect(blocked.onlineDeviceLimit == 3)

        await provider.releaseBlockedSession()
        let result = await login.value
        #expect(result.outcome == .succeeded)
        #expect(await broker.readCount == 1)
    }

    @Test("a fresh online reading clears the outage after a confirmed Dorm logout", arguments: [true, false])
    func dormLoginAfterLogout(automatic: Bool) async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = CampusProductConfiguration(dorm: .init(enabled: true, accountLabel: "student", credentialReference: "fixture"))
        let provider = ProductProviderStub()
        let broker = CountingCredentialBroker()
        let controller = CampusProductController(
            detector: DormDetectorStub(),
            coordinator: CampusNetworkCoordinator(
                providers: [provider], credentialBroker: broker, settings: settings.coordinatorSettings,
                authenticationLockURL: root.appendingPathComponent("auth.lock")
            ),
            settingsStore: CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json")),
            pauseStore: makePauseStore(root), configuration: settings
        )

        await provider.setSession(.online)
        #expect(await controller.refresh().dorm.lifecycle == "online")
        #expect(await controller.logout(providerID: .dorm).outcome == .succeeded)
        let loggedOut = await controller.currentSnapshot()
        #expect(loggedOut.dorm.lifecycle == "offline")
        #expect(loggedOut.automaticEnabled)
        await provider.setServiceUnavailable()
        let attempt = automatic ? await controller.recoverAutomatically() : await controller.login(requestedProvider: .dorm)
        #expect(attempt.errorCode == "NET_SERVICE_UNAVAILABLE")
        await provider.setSession(.online)
        let refreshed = await controller.refresh()
        #expect(refreshed.dorm.lifecycle == "online")
        #expect(refreshed.lastErrorCode == nil)
        #expect(await broker.readCount == 1)
    }

    @Test("concurrent refresh and login coalesce onto one in-flight detection")
    func concurrentDetectionCoalescesSameGeneration() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(enabled: true, accountLabel: "synthetic-user", credentialReference: "dorm-ref")
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let detector = BlockingCountingDetector()
        let provider = ProductProviderStub()
        let coordinator = CampusNetworkCoordinator(
            providers: [provider],
            credentialBroker: CountingCredentialBroker(),
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: detector,
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: makePauseStore(root),
            configuration: configuration
        )

        let refresh = Task { await controller.refresh() }
        await detector.waitUntilStarted(generation: 0)
        let login = Task { await controller.login(requestedProvider: .dorm) }
        for _ in 0..<10 { await Task.yield() }
        #expect(await detector.startedGenerations == [0])

        await detector.release(generation: 0, category: .dorm)
        let snapshot = await refresh.value
        let result = await login.value

        #expect(snapshot.category == .dorm)
        #expect(result.outcome == .succeeded)
        #expect(await detector.startedGenerations == [0])
    }

    @Test("networkChanged cancels stale in-flight detection and rejects stale login writes")
    func staleDetectionCannotOverwriteAfterNetworkChange() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(enabled: true, accountLabel: "synthetic-user", credentialReference: "dorm-ref")
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let detector = BlockingCountingDetector()
        let broker = CountingCredentialBroker()
        let coordinator = CampusNetworkCoordinator(
            providers: [ProductProviderStub()],
            credentialBroker: broker,
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: detector,
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: makePauseStore(root),
            configuration: configuration
        )

        let staleLogin = Task { await controller.login(requestedProvider: .dorm) }
        await detector.waitUntilStarted(generation: 0)
        await controller.networkChanged()
        await detector.waitUntilCancelled(generation: 0)
        #expect(await detector.cancelledGenerations.contains(0))

        // New generation can start detection immediately without waiting for stale gen 0.
        let freshRefresh = Task { await controller.refresh() }
        await detector.waitUntilStarted(generation: 1)
        await detector.release(generation: 1, category: .dorm)
        let refreshed = await freshRefresh.value
        #expect(refreshed.generation == 1)
        #expect(refreshed.category == .dorm)

        // Release stale gen 0 with .nonCampus — it must not clobber gen 1 snapshot or read creds.
        await detector.release(generation: 0, category: .nonCampus)
        let staleResult = await staleLogin.value
        #expect(staleResult.outcome == .blocked)
        #expect(staleResult.errorCode == "ENV_NETWORK_CHANGED")
        #expect(await controller.currentSnapshot().generation == 1)
        #expect(await controller.currentSnapshot().category == .dorm)
        #expect(await broker.readCount == 0)
    }

    @Test("manual Teaching logout pauses automatic recovery before dispatch")
    func teachingLogoutPausesAutomation() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = CampusProductConfiguration(
            dorm: .init(enabled: false, accountLabel: "synthetic-user", credentialReference: "dorm-ref"),
            teaching: .init(enabled: true, accountLabel: "synthetic-user", credentialReference: "teaching-ref")
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(configuration)
        let pause = makePauseStore(root)
        let provider = ProductProviderStub(providerID: .teaching)
        let coordinator = CampusNetworkCoordinator(
            providers: [provider],
            credentialBroker: CountingCredentialBroker(),
            settings: configuration.coordinatorSettings,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        let controller = CampusProductController(
            detector: TeachingDetectorStub(),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: pause,
            configuration: configuration
        )

        let result = await controller.logout(providerID: .teaching)

        #expect(result.outcome == .succeeded)
        #expect(pause.isPaused)
        #expect(await controller.currentSnapshot().automaticEnabled == false)
        let automatic = await controller.login(automatic: true)
        #expect(automatic.outcome == .blocked)
        #expect(automatic.errorCode == "PROVIDER_DISABLED")
        try await controller.resume()
        #expect(await controller.currentSnapshot().automaticEnabled)
    }

    private func makePauseStore(_ root: URL) -> PauseStore {
        PauseStore(
            fileURL: root.appendingPathComponent("pause.json"),
            lockFileURL: root.appendingPathComponent("pause.lock"),
            legacyFileURL: root.appendingPathComponent("legacy-pause"),
            migrationFileURL: root.appendingPathComponent("pause-migrated")
        )
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("campus-product-tests-\(UUID().uuidString)", isDirectory: true)
    }
}

private final class CampusCredentialStoreSpy: CredentialStoring {
    let values: [String: String]
    var readAccounts: [String] = []
    private(set) var readServices: [String] = []
    private(set) var writeCount = 0
    init(values: [String: String]) { self.values = values }
    func password(service: String, account: String) throws -> String? {
        readAccounts.append(account)
        readServices.append(service)
        return values[account]
    }
    func setPassword(_ password: String, service: String, account: String) throws { writeCount += 1 }
    func deletePassword(service: String, account: String) throws {}
}

private final class ProductNetworkProbe: NetworkProbing {
    let dormVerified: Bool
    private(set) var probeCalls = 0
    init(dormVerified: Bool) { self.dormVerified = dormVerified }
    func probeGateway(configuration: AppConfiguration) -> NetworkStatus {
        probeCalls += 1
        return NetworkStatus(
            gatewayReachable: dormVerified,
            campusInternetOK: false,
            gatewayHost: dormVerified ? "172.30.255.42" : "",
            sourceIP: dormVerified ? "203.0.113.41" : "",
            gatewayReason: dormVerified ? "connected" : "unreachable"
        )
    }
    func probeInternet(configuration: AppConfiguration, status: NetworkStatus) async -> NetworkStatus { status }
    func classify(configuration: AppConfiguration, status: NetworkStatus) -> NetworkEnvironment {
        NetworkEnvironment(
            label: dormVerified ? "Dorm" : "Unknown",
            isDormNetwork: dormVerified,
            autoLoginAvailable: dormVerified,
            sourceIP: status.sourceIP
        )
    }
}

private final class ProductRouteResolver: SourceRouteResolving {
    let route: SourceRoute
    private(set) var resolveCalls = 0
    init(route: SourceRoute) { self.route = route }
    func resolve(host: String, port: UInt16, timeout: TimeInterval) -> SourceRoute {
        resolveCalls += 1
        return route
    }
}

private struct ProductTeachingLoader: TeachingPortalEntryLoading {
    let html: String
    func loadEntry(url: URL, sourceIP: String) async throws -> String { html }
}

private actor CampusCLIHandlerSpy: CampusCLIHandling {
    private(set) var calls = 0
    func handle(_ request: CampusCLIRequest) async -> CampusCLIResponse {
        calls += 1
        return CampusCLIResponse(
            requestId: request.requestId,
            outcome: .unchanged,
            provider: request.provider.rawValue,
            automaticEnabled: true,
            ownerAppRunning: true,
            networkProbeEnabled: true,
            probeIntervalSeconds: 120,
            message: "unchanged"
        )
    }
}

private actor CampusCredentialBrokerStub: CampusCredentialBroker {
    func openCredential(for providerID: CampusProviderID, username: String) async throws -> CredentialHandle? {
        nil
    }
}

private actor VerifiedDormService: DrCOMServicing {
    private(set) var sessionChecks = 0
    private let loginResult: LoginResult?

    init(loginResult: LoginResult? = nil) { self.loginResult = loginResult }

    func login(username: String, password: String, knownSourceIP: String) async -> LoginResult {
        loginResult ?? LoginResult(status: .success, reason: "session_verified", sourceIP: knownSourceIP)
    }

    func logout(username: String, knownSourceIP: String) async -> LogoutResult {
        LogoutResult(status: .success, reason: "portal_logout_verified")
    }

    func isSessionOnline(username: String, sourceIP: String) async -> Bool? {
        sessionChecks += 1
        return true
    }
}

private struct CampusDetectorStub: CampusEnvironmentDetecting {
    func detect(
        generation: UInt64,
        configuration: CampusProductConfiguration
    ) async -> CampusDetection {
        CampusDetection(category: .unknown, context: CampusNetworkContext(generation: generation))
    }
}

private struct DormDetectorStub: CampusEnvironmentDetecting {
    func detect(
        generation: UInt64,
        configuration: CampusProductConfiguration
    ) async -> CampusDetection {
        CampusDetection(
            category: .dorm,
            context: CampusNetworkContext(
                generation: generation,
                sourceIP: "198.51.100.27",
                sourceRouteBound: true,
                dormPortalIdentityVerified: true
            )
        )
    }
}

private actor CountingCredentialBroker: CampusCredentialBroker {
    private(set) var readCount = 0
    func openCredential(for providerID: CampusProviderID, username: String) async throws -> CredentialHandle? {
        readCount += 1
        return CredentialHandle("synthetic-only")
    }
}

private actor BlockingCountingDetector: CampusEnvironmentDetecting {
    private(set) var startedGenerations: [UInt64] = []
    private(set) var cancelledGenerations: Set<UInt64> = []
    private var startWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
    private var cancelWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
    private var releaseWaiters: [UInt64: CheckedContinuation<CampusNetworkCategory, Never>] = [:]
    private var pendingReleases: [UInt64: CampusNetworkCategory] = [:]

    func detect(
        generation: UInt64,
        configuration: CampusProductConfiguration
    ) async -> CampusDetection {
        startedGenerations.append(generation)
        if let waiters = startWaiters.removeValue(forKey: generation) {
            for waiter in waiters { waiter.resume() }
        }
        let category = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let preReleased = pendingReleases.removeValue(forKey: generation) {
                    continuation.resume(returning: preReleased)
                } else {
                    releaseWaiters[generation] = continuation
                }
            }
        } onCancel: {
            Task { await self.markCancelled(generation: generation) }
        }
        return CampusDetection(
            category: category,
            context: CampusNetworkContext(
                generation: generation,
                sourceIP: category == .dorm ? "198.51.100.27" : "",
                sourceRouteBound: category == .dorm,
                dormPortalIdentityVerified: category == .dorm
            ),
            errorCode: category == .nonCampus ? "ENV_NON_CAMPUS" : nil
        )
    }

    func waitUntilStarted(generation: UInt64) async {
        guard !startedGenerations.contains(generation) else { return }
        await withCheckedContinuation { startWaiters[generation, default: []].append($0) }
    }

    func release(generation: UInt64, category: CampusNetworkCategory) {
        if let waiter = releaseWaiters.removeValue(forKey: generation) {
            waiter.resume(returning: category)
        } else {
            pendingReleases[generation] = category
        }
    }

    func waitUntilCancelled(generation: UInt64) async {
        guard !cancelledGenerations.contains(generation) else { return }
        await withCheckedContinuation { cancelWaiters[generation, default: []].append($0) }
    }

    private func markCancelled(generation: UInt64) {
        cancelledGenerations.insert(generation)
        if let waiters = cancelWaiters.removeValue(forKey: generation) {
            for waiter in waiters { waiter.resume() }
        }
    }
}

private actor TeachingDetectorStub: CampusEnvironmentDetecting {
    var calls = 0
    func detect(generation: UInt64, configuration: CampusProductConfiguration) -> CampusDetection {
        calls += 1
        return CampusDetection(category: .teaching, context: CampusNetworkContext(
            generation: generation, sourceIP: "203.0.113.41",
            sourceRouteBound: true, teachingPortalIdentityVerified: true
        ))
    }
}

private actor ProductProviderStub: NetworkAuthProvider {
    nonisolated let providerID: CampusProviderID
    var sessionUsernames: [String] = []
    var loginUsernames: [String] = []
    private var session: ProviderSessionState = .offline
    private var serviceUnavailable = false

    func setSession(_ state: ProviderSessionState) { session = state }
    func setServiceUnavailable() { serviceUnavailable = true }

    init(providerID: CampusProviderID = .dorm) { self.providerID = providerID }

    func probeEnvironment(_ context: CampusNetworkContext) async -> ProviderProbe {
        let verified = providerID == .dorm
            ? context.dormPortalIdentityVerified : context.teachingPortalIdentityVerified
        return ProviderProbe(
            providerID: providerID,
            support: verified ? .supported : .unsupported,
            confidence: verified ? .verified : .unknown,
            sourceIP: context.sourceIP,
            clientIP: context.sourceIP
        )
    }

    func sessionStatus(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderSessionResult {
        sessionUsernames.append(username)
        return ProviderSessionResult(state: session, accountMatch: session == .online ? .matches : .unknown, clientIP: probe.clientIP)
    }

    func login(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String,
        credential: CredentialHandle
    ) async -> ProviderAuthResult {
        loginUsernames.append(username)
        if serviceUnavailable {
            return ProviderAuthResult(outcome: .blocked, providerID: providerID, errorCode: "NET_SERVICE_UNAVAILABLE", retryable: true)
        }
        return ProviderAuthResult(outcome: .succeeded, providerID: providerID, sessionState: .online)
    }

    func logout(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderAuthResult {
        session = .offline
        return ProviderAuthResult(outcome: .succeeded, providerID: providerID, sessionState: .offline)
    }

    func cancelPendingOperations(generation: UInt64) async {}
}

private actor ProductDirectEgressProbe: CampusDirectEgressProbing {
    private let available: Bool
    private let evidenceCode: String
    private(set) var checkCount = 0

    init(
        available: Bool,
        evidenceCode: String? = nil
    ) {
        self.available = available
        self.evidenceCode = evidenceCode
            ?? (available ? "CAMPUS_EGRESS_AVAILABLE" : "CAMPUS_EGRESS_UNAVAILABLE")
    }

    func check(context: CampusNetworkContext) async -> CampusDirectEgressResult {
        checkCount += 1
        return CampusDirectEgressResult(
            available: available,
            evidenceCode: evidenceCode
        )
    }
}

private actor BlockingProductDirectEgressProbe: CampusDirectEgressProbing {
    private var checkStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func check(context: CampusNetworkContext) async -> CampusDirectEgressResult {
        checkStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        await withCheckedContinuation { releaseWaiter = $0 }
        return CampusDirectEgressResult(
            available: false,
            evidenceCode: "CAMPUS_EGRESS_UNAVAILABLE"
        )
    }

    func waitUntilCheckStarted() async {
        guard !checkStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseCheck() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor BlockingProductProvider: NetworkAuthProvider {
    nonisolated let providerID = CampusProviderID.dorm
    private var firstSessionStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private(set) var sessionCount = 0
    private(set) var loginCount = 0

    func probeEnvironment(_ context: CampusNetworkContext) async -> ProviderProbe {
        ProviderProbe(
            providerID: .dorm,
            support: context.dormPortalIdentityVerified ? .supported : .unsupported,
            confidence: context.dormPortalIdentityVerified ? .verified : .unknown,
            sourceIP: context.sourceIP,
            clientIP: context.sourceIP
        )
    }

    func sessionStatus(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderSessionResult {
        sessionCount += 1
        if sessionCount == 1 {
            firstSessionStarted = true
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { releaseWaiter = $0 }
        }
        return ProviderSessionResult(
            state: .offline,
            accountMatch: .matches,
            exactOnlineRecordPresent: false,
            clientIP: probe.clientIP,
            onlineDeviceCount: 2,
            onlineDeviceLimit: 3
        )
    }

    func login(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String,
        credential: CredentialHandle
    ) async -> ProviderAuthResult {
        loginCount += 1
        return ProviderAuthResult(
            outcome: .succeeded,
            providerID: .dorm,
            sessionState: .online,
            accountMatch: .matches,
            onlineDeviceCount: 2,
            onlineDeviceLimit: 3
        )
    }

    func logout(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderAuthResult {
        .blocked(.dorm, "INTERNAL_ERROR")
    }

    func cancelPendingOperations(generation: UInt64) async {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    func waitUntilFirstSessionStarted() async {
        guard !firstSessionStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseFirstSession() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private actor ProductRecoveryProvider: NetworkAuthProvider {
    nonisolated let providerID = CampusProviderID.dorm
    private var sessions: [ProviderSessionResult]
    private(set) var sessionCount = 0
    private(set) var loginCount = 0

    init(sessions: [ProviderSessionResult]) {
        self.sessions = sessions
    }

    func probeEnvironment(_ context: CampusNetworkContext) async -> ProviderProbe {
        ProviderProbe(
            providerID: .dorm,
            support: context.dormPortalIdentityVerified ? .supported : .unsupported,
            confidence: context.dormPortalIdentityVerified ? .verified : .unknown,
            sourceIP: context.sourceIP,
            clientIP: context.sourceIP
        )
    }

    func sessionStatus(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderSessionResult {
        sessionCount += 1
        guard !sessions.isEmpty else {
            return ProviderSessionResult(state: .unknown, errorCode: "SESSION_UNKNOWN")
        }
        return sessions.removeFirst()
    }

    func login(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String,
        credential: CredentialHandle
    ) async -> ProviderAuthResult {
        loginCount += 1
        return ProviderAuthResult(
            outcome: .succeeded,
            providerID: .dorm,
            sessionState: .online,
            accountMatch: .matches,
            onlineDeviceCount: 2,
            onlineDeviceLimit: 3
        )
    }

    func logout(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderAuthResult {
        .blocked(.dorm, "INTERNAL_ERROR")
    }

    func cancelPendingOperations(generation: UInt64) async {}
}

/// Answers the first session check immediately so a verified status can be
/// established, then holds the second one to keep the operation slot busy.
private actor SecondSessionBlockingProvider: NetworkAuthProvider {
    nonisolated let providerID = CampusProviderID.dorm
    private var sessionCount = 0
    private var blocked = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private(set) var loginCount = 0

    func probeEnvironment(_ context: CampusNetworkContext) async -> ProviderProbe {
        ProviderProbe(
            providerID: .dorm,
            support: context.dormPortalIdentityVerified ? .supported : .unsupported,
            confidence: context.dormPortalIdentityVerified ? .verified : .unknown,
            sourceIP: context.sourceIP,
            clientIP: context.sourceIP
        )
    }

    func sessionStatus(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderSessionResult {
        sessionCount += 1
        if sessionCount == 2 {
            blocked = true
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { releaseWaiter = $0 }
        }
        return ProviderSessionResult(
            state: .offline,
            accountMatch: .matches,
            exactOnlineRecordPresent: false,
            clientIP: probe.clientIP,
            onlineDeviceCount: 2,
            onlineDeviceLimit: 3
        )
    }

    func login(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String,
        credential: CredentialHandle
    ) async -> ProviderAuthResult {
        loginCount += 1
        return ProviderAuthResult(
            outcome: .succeeded,
            providerID: .dorm,
            sessionState: .online,
            accountMatch: .matches,
            onlineDeviceCount: 2,
            onlineDeviceLimit: 3
        )
    }

    func logout(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderAuthResult {
        .blocked(.dorm, "INTERNAL_ERROR")
    }

    func cancelPendingOperations(generation: UInt64) async {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }

    func waitUntilBlocked() async {
        guard !blocked else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseBlockedSession() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
