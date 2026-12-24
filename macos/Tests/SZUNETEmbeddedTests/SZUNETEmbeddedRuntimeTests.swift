import Foundation
import Testing
@testable import SZUNETEmbedded
import SZUNETFeature
import SZUNetCore

@Suite("SZUNET embedded runtime")
struct SZUNETEmbeddedRuntimeTests {
    @Test("Dorm priority defaults on and honors an existing local opt-out")
    func dormPriorityDefault() throws {
        let suite = "SZUNET.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(SZUNETEmbeddedConfiguration.prefersThisMac(in: defaults))
        defaults.set(false, forKey: SZUNETEmbeddedConfiguration.dormPriorityKey)
        #expect(!SZUNETEmbeddedConfiguration.prefersThisMac(in: defaults))
        defaults.set(true, forKey: SZUNETEmbeddedConfiguration.dormPriorityKey)
        #expect(SZUNETEmbeddedConfiguration.prefersThisMac(in: defaults))
    }

    @Test("automatic authentication power policy allows AC and awake battery, suppresses asleep battery")
    func automaticAuthenticationPowerPolicy() {
        #expect(SZUNETAutomaticAuthenticationGate.isEligible(
            powerSource: .external,
            displaysAsleep: true
        ))
        #expect(SZUNETAutomaticAuthenticationGate.isEligible(
            powerSource: .battery,
            displaysAsleep: false
        ))
        #expect(!SZUNETAutomaticAuthenticationGate.isEligible(
            powerSource: .battery,
            displaysAsleep: true
        ))
        #expect(SZUNETAutomaticAuthenticationGate.isEligible(
            powerSource: .unknown,
            displaysAsleep: true
        ))
        #expect(SZUNETAutomaticAuthenticationGate.isEligible(
            powerSource: .battery,
            displaysAsleep: nil
        ))
    }

    @Test("battery asleep automatic recovery is suppressed")
    func batteryAsleepSuppressesAutomaticRecovery() async throws {
        let controller = FakeController()
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            automaticAuthenticationEligibility: {
                SZUNETAutomaticAuthenticationGate.isEligible(
                    powerSource: .battery,
                    displaysAsleep: true
                )
            }
        )
        try await runtime.start(enabled: true)
        await runtime.networkDidChange()
        #expect(await controller.automaticRecoveryCount == 0)
        try await runtime.shutdown()
    }

    @Test("battery awake automatic recovery remains available")
    func batteryAwakeAllowsAutomaticRecovery() async throws {
        let controller = FakeController()
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            automaticAuthenticationEligibility: {
                SZUNETAutomaticAuthenticationGate.isEligible(
                    powerSource: .battery,
                    displaysAsleep: false
                )
            }
        )
        try await runtime.start(enabled: true)
        await runtime.networkDidChange()
        #expect(await controller.automaticRecoveryCount == 1)
        try await runtime.shutdown()
    }

    @Test("AC automatic recovery remains available with displays asleep")
    func acAllowsAutomaticRecoveryWithDisplayAsleep() async throws {
        let controller = FakeController()
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            automaticAuthenticationEligibility: {
                SZUNETAutomaticAuthenticationGate.isEligible(
                    powerSource: .external,
                    displaysAsleep: true
                )
            }
        )
        try await runtime.start(enabled: true)
        await runtime.networkDidChange()
        #expect(await controller.automaticRecoveryCount == 1)
        try await runtime.shutdown()
    }

    @Test("an already-online login result is shown as connected instead of an error")
    @MainActor
    func alreadyOnlineIsPositivePresentation() {
        let model = SZUNETManagementModel(
            runtime: makeRuntime(controller: FakeController(), store: FakeStateStore())
        )
        model.result = SZUNETCommandResult(
            requestId: "already-online",
            outcome: .unchanged,
            provider: .dorm,
            networkContext: .dorm,
            sessionState: .online,
            errorCode: "SESSION_ONLINE",
            automaticEnabled: true,
            observedAt: Date()
        )

        #expect(model.currentStatusTitle == "校园网已连接")
        #expect(model.currentStatusDetail == "已验证当前登录状态，可以正常使用。")
        #expect(model.technicalCode == nil)
        #expect(model.statusTone == .positive)
    }

    @Test("embedded commands honor their public timeout")
    func embeddedCommandTimeoutIsBounded() async throws {
        let runtime = makeRuntime(controller: SlowLogoutController(), store: FakeStateStore())
        try await runtime.start(enabled: true)

        let result = try await runtime.execute(
            .logout,
            provider: .dorm,
            interactive: true,
            timeoutSeconds: 1
        )

        #expect(result.errorCode == "ADAPTER_TIMEOUT")
        #expect(result.outcome == .blocked)
        try await runtime.shutdown()
    }

    @Test("existing standalone configuration becomes legacy owner before Core can create files")
    func existingConfigurationPreservesStandaloneOwner() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-embedded-legacy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = AppPaths(applicationSupportDirectory: root, logDirectory: root.appendingPathComponent("logs"))
        try Data("{}".utf8).write(to: paths.campusProviderConfigurationFile)

        let owner = SZUNETEmbeddedRuntime.legacyOwnerIfNeeded(paths: paths)

        #expect(owner?.hostID == "com.szu-netlogin.dorm-login")
        #expect(owner?.supportsOwnershipProtocol == false)
        #expect(!FileManager.default.fileExists(atPath: paths.automationFile.path))
    }

    @Test("disabled runtime performs no Core or shared-store work")
    func disabledHasNoSideEffects() async throws {
        let controller = FakeController()
        let store = FakeStateStore()
        let runtime = makeRuntime(controller: controller, store: store)

        let result = try await runtime.execute(.status, provider: .auto, interactive: false, timeoutSeconds: 10)

        #expect(result.errorCode == "PROVIDER_DISABLED")
        #expect(await controller.operationCount == 0)
        #expect(await store.operationCount == 0)
    }

    @Test("network event automatically logs in only after current ownership is reverified")
    func automaticLoginOwnerGate() async throws {
        let controller = FakeController()
        let store = FakeStateStore()
        let runtime = makeRuntime(controller: controller, store: store)

        try await runtime.start(enabled: true)
        await runtime.networkDidChange()

        #expect(await controller.networkChangeCount == 1)
        #expect(await controller.automaticLoginCount == 1)
        #expect(await controller.automaticRecoveryCount == 1)
        #expect(await store.verifyCount == 1)
        #expect(try await runtime.ownershipSnapshot().isCurrentHostOwner)
        try await runtime.shutdown()
    }

    @Test("periodic fallback recovers without a network-path event")
    func periodicFallbackRecoversWithoutNetworkChange() async throws {
        let controller = FakeController()
        let store = FakeStateStore()
        let sleeper = ControlledEmbeddedSleeper()
        let runtime = makeRuntime(
            controller: controller,
            store: store,
            sleep: { duration in try await sleeper.sleep(duration) }
        )

        try await runtime.start(enabled: true)
        await sleeper.waitUntilFirstSleepStarted()
        await sleeper.releaseFirstSleep()
        await controller.waitUntilAutomaticRecovery()

        #expect(await sleeper.firstDuration == .seconds(60))
        #expect(await controller.networkChangeCount == 0)
        #expect(await controller.automaticRecoveryCount == 1)
        #expect(await store.verifyCount == 1)
        try await runtime.shutdown()
    }

    @Test("a failed start remains retryable instead of wedging the runtime enabled")
    func failedStartCanRetry() async throws {
        let controller = FakeController()
        let store = FakeStateStore(ownershipFailuresRemaining: 1)
        let runtime = makeRuntime(controller: controller, store: store)

        await #expect(throws: FakeStateStoreError.ownershipUnavailable) {
            try await runtime.start(enabled: true)
        }
        await runtime.networkDidChange()
        #expect(await controller.networkChangeCount == 0)
        #expect(await controller.automaticRecoveryCount == 0)

        try await runtime.start(enabled: true)
        await runtime.networkDidChange()
        #expect(await controller.networkChangeCount == 1)
        #expect(await controller.automaticRecoveryCount == 1)
        try await runtime.shutdown()
    }

    @Test("an overlapping wake is coalesced into one recovery retry")
    func overlappingWakeRetriesRecovery() async throws {
        let controller = FakeController(blockFirstAutomaticRecovery: true)
        let runtime = makeRuntime(controller: controller, store: FakeStateStore())
        try await runtime.start(enabled: true)

        let first = Task { await runtime.networkDidChange() }
        await controller.waitUntilAutomaticRecovery()
        let overlap = Task { await runtime.wake() }
        _ = await overlap.value
        await controller.releaseBlockedAutomaticRecovery()
        await first.value

        #expect(await controller.automaticRecoveryCount == 2)
        try await runtime.shutdown()
    }

    @Test("a burst of path changes uses the first wake deadline and the latest network")
    func networkAndWakeEventsCoalesceDuringStabilization() async throws {
        let (changes, signal) = AsyncStream<Void>.makeStream()
        let controller = FakeController(onNetworkChange: { signal.yield(()) })
        let sleeper = BlockingStabilizationSleeper()
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            sleep: { duration in try await sleeper.sleep(duration) },
            automaticRecoveryStabilizationDelay: .seconds(10)
        )
        try await runtime.start(enabled: true)

        let wake = Task { _ = await runtime.wake() }
        await sleeper.waitUntilStabilizationWaiters(1)
        var notifications = changes.makeAsyncIterator()
        var changesInFlight: [Task<Void, Never>] = []
        for _ in 0..<4 {
            changesInFlight.append(Task { await runtime.networkDidChange() })
            _ = await notifications.next()
        }
        #expect(await controller.automaticRecoveryCount == 0)
        await sleeper.releaseAll()
        await wake.value
        for change in changesInFlight { await change.value }

        #expect(await sleeper.stabilizationWaiterCount == 1)
        #expect(await controller.networkChangeCount == 4)
        #expect(await controller.automaticRecoveryCount == 1)
        try await runtime.shutdown()
    }

    @Test("off-campus stabilization allows exactly one fresh window on follow-up network change")
    func offCampusStabilizationResetsAtMostOnce() async throws {
        let (changes, signal) = AsyncStream<Void>.makeStream()
        let controller = FakeController(onNetworkChange: { signal.yield(()) })
        await controller.setSnapshot(
            CampusProductSnapshot(
                generation: 0,
                category: .nonCampus,
                automaticEnabled: true,
                dorm: .init(enabled: true, accountLabel: "u***r", lifecycle: "idle"),
                teaching: .init(enabled: false, accountLabel: "", lifecycle: "idle"),
                lastErrorCode: "ENV_NON_CAMPUS"
            )
        )
        let sleeper = CancellableStabilizationSleeper()
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            sleep: { duration in try await sleeper.sleep(duration) },
            automaticRecoveryStabilizationDelay: .seconds(10)
        )
        try await runtime.start(enabled: true)
        var notifications = changes.makeAsyncIterator()

        let first = Task { await runtime.networkDidChange() }
        _ = await notifications.next()
        await sleeper.waitUntilWaiters(1)

        // Follow-up network change after disconnect (e.g. DHCP lease acquired) resets once.
        let second = Task { await runtime.networkDidChange() }
        _ = await notifications.next()
        await sleeper.waitUntilWaiters(2)
        await sleeper.waitUntilCancelled(1)
        await first.value
        #expect(await controller.automaticRecoveryCount == 0)

        // Additional bursts keep the reset deadline so recovery cannot be starved.
        var extra: [Task<Void, Never>] = []
        for _ in 0..<2 {
            extra.append(Task { await runtime.networkDidChange() })
            _ = await notifications.next()
        }
        #expect(await sleeper.waiterCount == 2)
        #expect(await controller.automaticRecoveryCount == 0)

        await sleeper.releaseAll()
        await second.value
        for task in extra { await task.value }

        #expect(await sleeper.waiterCount == 2)
        #expect(await sleeper.cancelledCount == 1)
        #expect(await controller.networkChangeCount == 4)
        #expect(await controller.automaticRecoveryCount == 1)

        // Once the cycle completes, a new campus-state burst keeps a single deadline again.
        await controller.setSnapshot(
            CampusProductSnapshot(
                generation: 4,
                category: .dorm,
                automaticEnabled: true,
                dorm: .init(enabled: true, accountLabel: "u***r", lifecycle: "offline"),
                teaching: .init(enabled: false, accountLabel: "", lifecycle: "idle")
            )
        )
        let campusSleeper = CancellableStabilizationSleeper()
        let campusRuntime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            sleep: { duration in try await campusSleeper.sleep(duration) },
            automaticRecoveryStabilizationDelay: .seconds(10)
        )
        try await campusRuntime.start(enabled: true)
        let campusFirst = Task { await campusRuntime.networkDidChange() }
        _ = await notifications.next()
        await campusSleeper.waitUntilWaiters(1)
        let campusSecond = Task { await campusRuntime.networkDidChange() }
        _ = await notifications.next()
        #expect(await campusSleeper.waiterCount == 1)
        #expect(await campusSleeper.cancelledCount == 0)
        await campusSleeper.releaseAll()
        await campusFirst.value
        await campusSecond.value
        try await campusRuntime.shutdown()
        try await runtime.shutdown()
    }

    @Test("host automatic recovery waits for a pending network stabilization")
    func hostRecoveryCannotBypassStabilization() async throws {
        let controller = FakeController()
        let sleeper = BlockingStabilizationSleeper()
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            sleep: { duration in try await sleeper.sleep(duration) },
            automaticRecoveryStabilizationDelay: .seconds(10)
        )
        try await runtime.start(enabled: true)

        let network = Task { await runtime.networkDidChange() }
        await sleeper.waitUntilStabilizationWaiters(1)
        let host = Task { await runtime.recoverAutomatically() }
        for _ in 0 ..< 10 { await Task.yield() }
        #expect(await controller.automaticRecoveryCount == 0)

        await sleeper.releaseAll()
        await network.value
        _ = await host.value
        #expect(await controller.automaticRecoveryCount >= 1)
        try await runtime.shutdown()
    }

    @Test("disabling during stabilization prevents a later automatic login")
    func disablingDuringStabilizationCancelsRecovery() async throws {
        let controller = FakeController()
        let sleeper = BlockingStabilizationSleeper()
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            sleep: { duration in try await sleeper.sleep(duration) },
            automaticRecoveryStabilizationDelay: .seconds(10)
        )
        try await runtime.start(enabled: true)

        let network = Task { await runtime.networkDidChange() }
        await sleeper.waitUntilStabilizationWaiters(1)
        try await runtime.start(enabled: false)
        await sleeper.releaseAll()
        await network.value

        #expect(await controller.automaticRecoveryCount == 0)
    }

    @Test("shutdown during stabilization prevents a later automatic login")
    func shutdownDuringStabilizationCancelsRecovery() async throws {
        let controller = FakeController()
        let sleeper = BlockingStabilizationSleeper()
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            sleep: { duration in try await sleeper.sleep(duration) },
            automaticRecoveryStabilizationDelay: .seconds(10)
        )
        try await runtime.start(enabled: true)

        let network = Task { await runtime.networkDidChange() }
        await sleeper.waitUntilStabilizationWaiters(1)
        try await runtime.shutdown()
        await sleeper.releaseAll()
        await network.value

        #expect(await controller.automaticRecoveryCount == 0)
    }

    @Test("automatic recovery writes only redacted trigger and aggregate evidence")
    func automaticRecoveryLoggingIsSanitized() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-recovery-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("recovery.log")
        let controller = FakeController()
        await controller.setAutomaticRecoveryResult(
            ProviderAuthResult(
                outcome: .blocked,
                providerID: .dorm,
                sessionState: .online,
                accountMatch: .matches,
                clientIP: "198.51.100.27",
                onlineDeviceCount: 2,
                onlineDeviceLimit: 3,
                errorCode: "NET_CAMPUS_EGRESS_UNAVAILABLE"
            )
        )
        let runtime = makeRuntime(
            controller: controller,
            store: FakeStateStore(),
            logger: AppLogger(fileURL: logURL)
        )

        try await runtime.start(enabled: true)
        await runtime.networkDidChange()
        let text = try String(contentsOf: logURL, encoding: .utf8)

        #expect(text.contains("trigger=network-change"))
        #expect(text.contains("session=online"))
        #expect(text.contains("devices=2/3"))
        #expect(text.contains("result=NET_CAMPUS_EGRESS_UNAVAILABLE"))
        #expect(!text.contains("198.51.100.27"))
        #expect(!text.lowercased().contains("url="))
        #expect(!text.lowercased().contains("response"))
        #expect(!text.lowercased().contains("password"))
        try await runtime.shutdown()
    }

    @Test("host-managed scheduling leaves fallback automation to the shell")
    func hostManagedSchedulingDoesNotAutoLogin() async throws {
        let controller = FakeController()
        let store = FakeStateStore()
        let runtime = makeRuntime(
            controller: controller,
            store: store,
            managesFallbackScheduling: false
        )

        try await runtime.start(enabled: true)
        await runtime.networkDidChange()

        #expect(await controller.networkChangeCount == 1)
        #expect(await controller.automaticLoginCount == 0)
        #expect(await store.verifyCount == 0)
        try await runtime.shutdown()
    }

    @Test("force-login routes only explicit interactive Dorm commands")
    func forceLoginCommandRouting() async throws {
        let controller = FakeController()
        let store = FakeStateStore()
        let runtime = makeRuntime(controller: controller, store: store)
        try await runtime.start(enabled: true)

        let result = try await runtime.execute(
            .forceLogin,
            provider: .dorm,
            interactive: true,
            timeoutSeconds: 5
        )
        #expect(result.outcome == .succeeded)
        #expect(await controller.events.contains("forceLogin:dorm"))

        let before = await controller.forceLoginCount
        let nonInteractive = try await runtime.execute(
            .forceLogin,
            provider: .dorm,
            interactive: false,
            timeoutSeconds: 5
        )
        #expect(nonInteractive.errorCode == "AUTH_NOT_CONFIRMED")
        #expect(await controller.forceLoginCount == before)

        let teaching = try await runtime.execute(
            .forceLogin,
            provider: .teaching,
            interactive: true,
            timeoutSeconds: 5
        )
        #expect(teaching.errorCode == "AUTH_DEVICE_REPLACEMENT_UNSUPPORTED")
        #expect(await controller.forceLoginCount == before)
        try await runtime.shutdown()
    }

    @Test("shutdown retains owner while explicit disable releases it")
    func lifecycleOwnershipSemantics() async throws {
        let controller = FakeController()
        let store = FakeStateStore()
        let runtime = makeRuntime(controller: controller, store: store)

        try await runtime.start(enabled: true)
        try await runtime.shutdown()
        #expect(await store.owner?.host.hostID == "mac-manager")
        #expect(await store.owner?.running == false)

        try await runtime.start(enabled: true)
        try await runtime.disableAndReleaseOwnership()
        #expect(await store.owner == nil)
    }

    @Test("legacy owner capability is refreshed before ownership transfer")
    func legacyCapabilityRefresh() async throws {
        let legacy = CampusAutomationHost(
            hostID: "standalone",
            displayName: "SZU Dorm Login",
            bundleID: "com.szu-netlogin.dorm-login",
            supportsOwnershipProtocol: false
        )
        let store = FakeStateStore(owner: CampusAutomationOwner(host: legacy, running: true))
        let runtime = makeRuntime(
            controller: FakeController(),
            store: store,
            checker: FakeCapabilityChecker(supported: true)
        )
        try await runtime.start(enabled: true)

        let snapshot = try await runtime.takeAutomationOwnership()

        #expect(snapshot.isCurrentHostOwner)
        #expect(await store.capabilityRefreshCount == 1)
        #expect(await store.owner?.host.hostID == "mac-manager")
        try await runtime.disableAndReleaseOwnership()
    }

    @Test("unknown legacy capability refuses ownership transfer")
    func legacyCapabilityRefusal() async throws {
        let legacy = CampusAutomationHost(
            hostID: "standalone",
            displayName: "旧版 SZU Dorm Login",
            bundleID: "com.szu-netlogin.dorm-login",
            supportsOwnershipProtocol: false
        )
        let store = FakeStateStore(owner: CampusAutomationOwner(host: legacy, running: true))
        let runtime = makeRuntime(
            controller: FakeController(),
            store: store,
            checker: FakeCapabilityChecker(supported: false)
        )
        try await runtime.start(enabled: true)

        await #expect(throws: CampusAutomationOwnershipError.legacyOwnerRequiresUpgrade(
            legacy.displayName
        )) {
            try await runtime.takeAutomationOwnership()
        }
        #expect(await store.owner?.host.hostID == legacy.hostID)
        #expect(await store.capabilityRefreshCount == 1)
        try await runtime.shutdown()
    }

    @Test("management model routes every visible control through the in-process runtime")
    @MainActor
    func managementControlsUseRuntime() async throws {
        let controller = FakeController()
        let store = FakeStateStore()
        let runtime = makeRuntime(controller: controller, store: store)
        try await runtime.start(enabled: true)
        let model = SZUNETManagementModel(runtime: runtime)

        await model.load()
        model.run(.login, provider: .teaching)
        await waitUntilIdle(model)
        model.run(.logout, provider: .dorm)
        await waitUntilIdle(model)
        model.run(.check)
        await waitUntilIdle(model)
        model.run(.pause)
        await waitUntilIdle(model)
        model.run(.resume)
        await waitUntilIdle(model)
        model.run(.disableProbe)
        await waitUntilIdle(model)
        model.run(.enableProbe)
        await waitUntilIdle(model)
        model.setProbeInterval(.twoMinutes)
        await waitUntilIdle(model)
        model.run(.diagnostics)
        await waitUntilIdle(model)

        model.dormAccount = "fixture-account"
        model.dormPassword = "fixture-password"
        await model.saveProviders()
        await model.releaseOwnership()

        let events = await controller.events
        #expect(events.contains("login:teaching:manual"))
        #expect(events.contains("logout:dorm"))
        #expect(events.contains("pause"))
        #expect(events.contains("resume"))
        #expect(events.filter { $0 == "refresh" }.count >= 3)
        #expect(await store.automation.networkProbeEnabled)
        #expect(await store.automation.probeIntervalSeconds == 120)
        #expect(await store.savedPasswordProviders == [.dorm])
        #expect(await store.owner == nil)
    }

    @Test("Teaching reuse saves only a reference choice and preserves independent settings")
    @MainActor
    func teachingReuseDoesNotCopyPassword() async throws {
        var configuration = CampusProductConfiguration.default
        configuration.dorm.accountLabel = "fixture-dorm"
        configuration.teaching.accountLabel = "fixture-independent"
        let store = FakeStateStore(providers: configuration)
        let controller = FakeController()
        let runtime = makeRuntime(controller: controller, store: store)
        try await runtime.start(enabled: true)
        let model = SZUNETManagementModel(runtime: runtime)
        await model.load()
        model.selectedProvider = .teaching
        #expect(model.teachingSetupRequired)
        #expect(model.technicalCode == "PROVIDER_DISABLED")

        model.teachingEnabled = true
        model.teachingUsesDormCredentials = true
        model.teachingPassword = "unused-field-before-toggle"
        #expect(model.teachingSetupRequired) // Unsaved edits are not active.
        await model.saveProviders()
        let saved = try #require(await controller.lastConfiguration)
        #expect(saved.teaching.enabled)
        #expect(saved.teachingUsesDormCredentials)
        #expect(saved.accountLabel(for: .teaching) == "fixture-dorm")
        #expect(saved.teaching.accountLabel == "fixture-independent")
        #expect(saved.teaching.credentialReference == configuration.teaching.credentialReference)
        #expect(await store.savedPasswordProviders.isEmpty)
        #expect(model.teachingPassword.isEmpty)
        #expect(!model.teachingSetupRequired)
        #expect(!(await controller.events).contains { $0.hasPrefix("login:") })

        model.teachingUsesDormCredentials = false
        model.teachingPassword = "fixture-independent-password"
        await model.saveProviders()
        let independent = try #require(await controller.lastConfiguration)
        #expect(independent.accountLabel(for: .teaching) == "fixture-independent")
        #expect(await store.savedPasswordProviders == [.teaching])
        try await runtime.shutdown()
    }

    @Test("Teaching reuse with an empty Dorm account is not saved")
    @MainActor
    func teachingReuseNeedsDormAccount() async throws {
        let controller = FakeController()
        let store = FakeStateStore()
        let runtime = makeRuntime(controller: controller, store: store)
        let model = SZUNETManagementModel(runtime: runtime)
        model.teachingEnabled = true
        model.teachingUsesDormCredentials = true
        model.dormAccount = "  "
        await model.saveProviders()
        #expect(await controller.lastConfiguration == nil)
        #expect(await store.savedPasswordProviders.isEmpty)
        #expect(model.message == "请先填写宿舍区账号。")
    }

    @Test("Teaching password writes are rejected while credentials are reused")
    func reusedTeachingPasswordCannotOverwriteDorm() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-reused-credential-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(applicationSupportDirectory: root, logDirectory: root.appendingPathComponent("logs"))
        let settings = CampusProviderSettingsStore(fileURL: paths.campusProviderConfigurationFile)
        var configuration = CampusProductConfiguration.default
        configuration.teachingUsesDormCredentials = true
        try settings.save(configuration)
        let credentials = EmbeddedCredentialWriteSpy()
        let store = SZUNETCoreStateStore(paths: paths, credentialStore: credentials)

        await #expect(throws: SZUNETEmbeddedError.invalidProviderConfiguration) {
            try await store.savePassword("synthetic-only", provider: .teaching)
        }
        #expect(credentials.writtenServices.isEmpty)
        try await store.savePassword("synthetic-only", provider: .dorm)
        #expect(credentials.writtenServices == [CampusKeychainCredentialBroker.serviceName(for: .dorm)])
    }

    @Test("a full portal report is displayed without dispatching a replacement command")
    @MainActor
    func managementShowsDeviceCountOnly() async throws {
        let controller = FakeController()
        await controller.setManualLoginResult(
            ProviderAuthResult(
                outcome: .succeeded,
                providerID: .dorm,
                sessionState: .online,
                onlineDeviceCount: 3,
                onlineDeviceLimit: 3
            )
        )
        let store = FakeStateStore()
        let runtime = makeRuntime(controller: controller, store: store)
        try await runtime.start(enabled: true)
        let model = SZUNETManagementModel(runtime: runtime)

        model.run(.login, provider: .dorm)
        await waitUntilIdle(model)
        #expect(model.onlineDeviceText == "3/3")
        #expect(model.result?.sessionState == .online)
        #expect(await controller.events.filter { $0 == "login:dorm:manual" }.count == 1)
        #expect(await controller.forceLoginCount == 0)
        try await runtime.shutdown()
    }

    @Test("offline visual fixture shows 3/3 as a status reading")
    @MainActor
    func visualReferenceShowsPortalOccupancy() {
        let model = SZUNETManagementModel.visualReference()
        #expect(model.result?.sessionState == .offline)
        #expect(model.result?.onlineDeviceCount == 3)
        #expect(model.result?.onlineDeviceLimit == 3)
        #expect(model.onlineDeviceText == "3/3")
    }
}

@MainActor
private func waitUntilIdle(_ model: SZUNETManagementModel) async {
    for _ in 0 ..< 100 {
        if !model.isWorking { return }
        await Task.yield()
    }
    Issue.record("management model did not become idle")
}

private func makeRuntime(
    controller: any SZUNETEmbeddedControlling,
    store: FakeStateStore,
    checker: any SZUNETHostCapabilityChecking = FakeCapabilityChecker(supported: false),
    managesFallbackScheduling: Bool = true,
    logger: AppLogger = AppLogger(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-embedded-test-\(UUID().uuidString).log")
    ),
    sleep: @escaping @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    },
    automaticAuthenticationEligibility: @escaping @Sendable () -> Bool = { true },
    automaticRecoveryStabilizationDelay: Duration = .zero
) -> SZUNETEmbeddedRuntime {
    SZUNETEmbeddedRuntime(
        configuration: SZUNETEmbeddedConfiguration(
            hostID: "mac-manager",
            displayName: "我的 Mac 管家",
            bundleIdentifier: "com.example.mac-manager",
            sharedDirectory: URL(fileURLWithPath: "/tmp/szunet-embedded-tests"),
            managesFallbackScheduling: managesFallbackScheduling
        ),
        controller: controller,
        stateStore: store,
        capabilityChecker: checker,
        logger: logger,
        sleep: sleep,
        automaticAuthenticationEligibility: automaticAuthenticationEligibility,
        automaticRecoveryStabilizationDelay: automaticRecoveryStabilizationDelay,
        requestID: { "request-id" }
    )
}

private actor SlowLogoutController: SZUNETEmbeddedControlling {
    func currentSnapshot() -> CampusProductSnapshot { Self.snapshot }
    func refresh() -> CampusProductSnapshot { Self.snapshot }
    func login(requestedProvider: CampusProviderID?, automatic: Bool) -> ProviderAuthResult {
        .blocked(requestedProvider ?? .dorm, "INTERNAL_ERROR")
    }
    func forceLogin(requestedProvider: CampusProviderID?) -> ProviderAuthResult {
        .blocked(requestedProvider ?? .dorm, "INTERNAL_ERROR")
    }
    func logout(providerID: CampusProviderID) async -> ProviderAuthResult {
        do {
            try await Task.sleep(for: .seconds(10))
            return ProviderAuthResult(
                outcome: .succeeded,
                providerID: providerID,
                sessionState: .offline
            )
        } catch {
            return ProviderAuthResult(
                outcome: .cancelled,
                providerID: providerID,
                errorCode: "OPERATION_CANCELLED"
            )
        }
    }
    func pause() {}
    func resume() {}
    func networkChanged() {}
    func updateConfiguration(_ configuration: CampusProductConfiguration) {}

    private static let snapshot = CampusProductSnapshot(
        generation: 0,
        category: .dorm,
        automaticEnabled: true,
        dorm: .init(enabled: true, accountLabel: "u***r", lifecycle: "online"),
        teaching: .init(enabled: false, accountLabel: "", lifecycle: "idle")
    )
}

private actor FakeController: SZUNETEmbeddedControlling {
    var operationCount = 0
    var networkChangeCount = 0
    var automaticLoginCount = 0
    var automaticRecoveryCount = 0
    var forceLoginCount = 0
    var events: [String] = []
    var lastConfiguration: CampusProductConfiguration?
    var manualLoginResult: ProviderAuthResult?
    var automaticRecoveryResult: ProviderAuthResult?
    var automaticRecoveryWaiters: [CheckedContinuation<Void, Never>] = []
    var blocksFirstAutomaticRecovery: Bool
    var blockedAutomaticRecoveryContinuation: CheckedContinuation<Void, Never>?
    var snapshot = CampusProductSnapshot(
        generation: 0,
        category: .dorm,
        automaticEnabled: true,
        dorm: .init(enabled: true, accountLabel: "u***r", lifecycle: "offline"),
        teaching: .init(enabled: false, accountLabel: "", lifecycle: "idle")
    )

    private let onNetworkChange: @Sendable () -> Void

    init(blockFirstAutomaticRecovery: Bool = false, onNetworkChange: @escaping @Sendable () -> Void = {}) {
        self.onNetworkChange = onNetworkChange
        blocksFirstAutomaticRecovery = blockFirstAutomaticRecovery
    }

    func currentSnapshot() -> CampusProductSnapshot { snapshot }
    func setSnapshot(_ newValue: CampusProductSnapshot) { snapshot = newValue }
    func setManualLoginResult(_ result: ProviderAuthResult?) { manualLoginResult = result }
    func setAutomaticRecoveryResult(_ result: ProviderAuthResult?) { automaticRecoveryResult = result }
    func refresh() -> CampusProductSnapshot {
        operationCount += 1
        events.append("refresh")
        return snapshot
    }
    func login(requestedProvider: CampusProviderID?, automatic: Bool) -> ProviderAuthResult {
        operationCount += 1
        if automatic { automaticLoginCount += 1 }
        events.append("login:\((requestedProvider ?? .dorm).rawValue):\(automatic ? "automatic" : "manual")")
        if !automatic, let manualLoginResult {
            self.manualLoginResult = nil
            return manualLoginResult
        }
        return ProviderAuthResult(outcome: .succeeded, providerID: requestedProvider ?? .dorm, sessionState: .online)
    }
    func recoverAutomatically() async -> ProviderAuthResult {
        automaticRecoveryCount += 1
        let waiters = automaticRecoveryWaiters
        automaticRecoveryWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
        if blocksFirstAutomaticRecovery, automaticRecoveryCount == 1 {
            await withCheckedContinuation { blockedAutomaticRecoveryContinuation = $0 }
        }
        if let automaticRecoveryResult { return automaticRecoveryResult }
        return login(requestedProvider: nil, automatic: true)
    }
    func waitUntilAutomaticRecovery() async {
        guard automaticRecoveryCount == 0 else { return }
        await withCheckedContinuation { automaticRecoveryWaiters.append($0) }
    }
    func releaseBlockedAutomaticRecovery() {
        blockedAutomaticRecoveryContinuation?.resume()
        blockedAutomaticRecoveryContinuation = nil
    }
    func forceLogin(requestedProvider: CampusProviderID?) -> ProviderAuthResult {
        operationCount += 1
        forceLoginCount += 1
        events.append("forceLogin:\((requestedProvider ?? .dorm).rawValue)")
        return ProviderAuthResult(outcome: .succeeded, providerID: requestedProvider ?? .dorm, sessionState: .online)
    }
    func logout(providerID: CampusProviderID) -> ProviderAuthResult {
        operationCount += 1
        events.append("logout:\(providerID.rawValue)")
        return ProviderAuthResult(outcome: .succeeded, providerID: providerID, sessionState: .offline)
    }
    func pause() { operationCount += 1; events.append("pause") }
    func resume() { operationCount += 1; events.append("resume") }
    func networkChanged() {
        networkChangeCount += 1
        onNetworkChange()
    }
    func updateConfiguration(_ configuration: CampusProductConfiguration) {
        operationCount += 1
        lastConfiguration = configuration
    }
}

private final class EmbeddedCredentialWriteSpy: CredentialStoring {
    var writtenServices: [String] = []
    func password(service: String, account: String) -> String? { nil }
    func setPassword(_ password: String, service: String, account: String) {
        writtenServices.append(service)
    }
    func deletePassword(service: String, account: String) {
        Issue.record("credential reuse must not delete existing credentials")
    }
}

private actor FakeStateStore: SZUNETEmbeddedStateStoring {
    var operationCount = 0
    var verifyCount = 0
    var capabilityRefreshCount = 0
    var owner: CampusAutomationOwner?
    var automation = CampusAutomationConfiguration()
    var providers = CampusProductConfiguration.default
    var savedPasswordProviders: [CampusProviderID] = []
    var ownershipFailuresRemaining: Int

    init(
        owner: CampusAutomationOwner? = nil,
        ownershipFailuresRemaining: Int = 0,
        providers: CampusProductConfiguration = .default
    ) {
        self.owner = owner
        self.ownershipFailuresRemaining = ownershipFailuresRemaining
        self.providers = providers
    }

    func loadProviderConfiguration() -> CampusProductConfiguration { operationCount += 1; return providers }
    func savePassword(_ password: String, provider: CampusProviderID) {
        operationCount += 1
        savedPasswordProviders.append(provider)
    }
    func automationConfiguration() -> CampusAutomationConfiguration {
        operationCount += 1; automation.owner = owner; return automation
    }
    func ownership(for hostID: String) throws -> CampusAutomationOwnershipSnapshot {
        operationCount += 1
        if ownershipFailuresRemaining > 0 {
            ownershipFailuresRemaining -= 1
            throw FakeStateStoreError.ownershipUnavailable
        }
        return snapshot(hostID)
    }
    func claimOwnership(for host: CampusAutomationHost) -> CampusAutomationOwnershipSnapshot {
        operationCount += 1
        if owner == nil { owner = CampusAutomationOwner(host: host, running: true) }
        return snapshot(host.hostID)
    }
    func transferOwnership(to host: CampusAutomationHost) throws -> CampusAutomationOwnershipSnapshot {
        operationCount += 1
        if let owner, !owner.host.supportsOwnershipProtocol {
            throw CampusAutomationOwnershipError.legacyOwnerRequiresUpgrade(owner.host.displayName)
        }
        owner = CampusAutomationOwner(host: host, running: true)
        return snapshot(host.hostID)
    }
    func releaseOwnership(from hostID: String) throws -> CampusAutomationOwnershipSnapshot {
        operationCount += 1
        guard owner?.host.hostID == hostID else { throw CampusAutomationOwnershipError.callerIsNotOwner }
        owner = nil
        return snapshot(hostID)
    }
    func setOwnerRunning(_ running: Bool, hostID: String) throws -> CampusAutomationOwnershipSnapshot {
        operationCount += 1
        guard owner?.host.hostID == hostID else { throw CampusAutomationOwnershipError.callerIsNotOwner }
        owner?.running = running
        return snapshot(hostID)
    }
    func refreshOwnerCapability(
        hostID: String,
        supportsOwnershipProtocol: Bool
    ) throws -> CampusAutomationOwnershipSnapshot {
        operationCount += 1; capabilityRefreshCount += 1
        guard owner?.host.hostID == hostID else { throw CampusAutomationOwnershipError.callerIsNotOwner }
        owner?.host.supportsOwnershipProtocol = supportsOwnershipProtocol
        return snapshot(hostID)
    }
    func verifyOwnership(hostID: String) -> Bool {
        operationCount += 1; verifyCount += 1; return owner?.host.hostID == hostID
    }
    func setProbeEnabled(_ enabled: Bool) { operationCount += 1; automation.networkProbeEnabled = enabled }
    func setProbeInterval(_ seconds: Int) { operationCount += 1; automation.probeIntervalSeconds = seconds }

    private func snapshot(_ hostID: String) -> CampusAutomationOwnershipSnapshot {
        CampusAutomationOwnershipSnapshot(
            currentOwner: owner?.host,
            ownerRunning: owner?.running ?? false,
            canTransfer: owner == nil || owner?.host.hostID == hostID || owner?.host.supportsOwnershipProtocol == true,
            isCurrentHostOwner: owner?.host.hostID == hostID
        )
    }
}

private enum FakeStateStoreError: Error {
    case ownershipUnavailable
}

private actor BlockingStabilizationSleeper {
    private(set) var stabilizationWaiterCount = 0
    private var released = false
    private var stabilizationWaiters: [CheckedContinuation<Void, Never>] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func sleep(_ duration: Duration) async throws {
        guard duration == .seconds(10) else {
            throw SleepError.stopFallback
        }
        stabilizationWaiterCount += 1
        let waiters = countWaiters.filter { $0.0 <= stabilizationWaiterCount }
        countWaiters.removeAll { $0.0 <= stabilizationWaiterCount }
        for (_, waiter) in waiters {
            waiter.resume()
        }
        if !released { await withCheckedContinuation { stabilizationWaiters.append($0) } }
        try Task.checkCancellation()
    }

    func waitUntilStabilizationWaiters(_ count: Int) async {
        guard stabilizationWaiterCount < count else { return }
        await withCheckedContinuation { continuation in
            countWaiters.append((count, continuation))
        }
    }

    func releaseAll() {
        released = true
        let waiters = stabilizationWaiters
        stabilizationWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private enum SleepError: Error {
        case stopFallback
    }
}

private actor CancellableStabilizationSleeper {
    private(set) var waiterCount = 0
    private(set) var cancelledCount = 0
    private var released = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var waiterThresholdWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var cancelledThresholdWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func sleep(_ duration: Duration) async throws {
        guard duration == .seconds(10) else {
            throw SleepError.stopFallback
        }
        waiterCount += 1
        resumeSatisfied(&waiterThresholdWaiters, current: waiterCount)
        let id = UUID()
        if !released {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if released || Task.isCancelled {
                        continuation.resume()
                    } else {
                        waiters[id] = continuation
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: id) }
            }
        }
        if Task.isCancelled {
            cancelledCount += 1
            resumeSatisfied(&cancelledThresholdWaiters, current: cancelledCount)
            throw CancellationError()
        }
    }

    func waitUntilWaiters(_ count: Int) async {
        guard waiterCount < count else { return }
        await withCheckedContinuation { waiterThresholdWaiters.append((count, $0)) }
    }

    func waitUntilCancelled(_ count: Int) async {
        guard cancelledCount < count else { return }
        await withCheckedContinuation { cancelledThresholdWaiters.append((count, $0)) }
    }

    func releaseAll() {
        released = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        if let waiter = waiters.removeValue(forKey: id) {
            waiter.resume()
        }
    }

    private func resumeSatisfied(
        _ pending: inout [(Int, CheckedContinuation<Void, Never>)],
        current: Int
    ) {
        let ready = pending.filter { $0.0 <= current }
        pending.removeAll { $0.0 <= current }
        for (_, waiter) in ready {
            waiter.resume()
        }
    }

    private enum SleepError: Error {
        case stopFallback
    }
}

private actor ControlledEmbeddedSleeper {
    private var firstSleepStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstSleepContinuation: CheckedContinuation<Void, Never>?
    private(set) var firstDuration: Duration?

    func sleep(_ duration: Duration) async throws {
        if !firstSleepStarted {
            firstSleepStarted = true
            firstDuration = duration
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
            await withCheckedContinuation { firstSleepContinuation = $0 }
            try Task.checkCancellation()
            return
        }
        try await Task.sleep(for: .seconds(60))
    }

    func waitUntilFirstSleepStarted() async {
        guard !firstSleepStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseFirstSleep() {
        firstSleepContinuation?.resume()
        firstSleepContinuation = nil
    }
}

private struct FakeCapabilityChecker: SZUNETHostCapabilityChecking {
    var supported: Bool
    func supportsOwnershipProtocol(bundleIdentifier: String) async -> Bool { supported }
}
