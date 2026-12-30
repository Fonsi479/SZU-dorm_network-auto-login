import AppKit
import SwiftUI
import SZUNetCore
import Testing
@testable import SZUDormLoginApp

@Suite("First launch", .serialized)
struct AppFirstLaunchTests {
    @MainActor
    private func model() throws -> (AppModel, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("szu-first-launch-\(UUID().uuidString)", isDirectory: true)
        let paths = AppPaths(applicationSupportDirectory: root, logDirectory: root)
        let logger = AppLogger(fileURL: paths.logFile)
        let coordinator = LoginCoordinator(
            configurationStore: ConfigurationStore(paths: paths, legacyCandidates: []),
            pauseStore: PauseStore(fileURL: paths.pauseFile),
            logger: logger
        )
        return (AppModel(coordinator: coordinator, logger: logger), root)
    }

    @Test("setup is offered only until some campus account exists")
    @MainActor
    func setupIsOfferedOnce() throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(model.configuration.user.username == UserConfiguration.placeholder)
        #expect(model.needsAccountSetup)

        model.campusProviderConfiguration.teaching.accountLabel = "synthetic"
        #expect(!model.needsAccountSetup)
        model.campusProviderConfiguration.teaching.accountLabel = ""
        model.campusProviderConfiguration.dorm.accountLabel = "synthetic"
        #expect(!model.needsAccountSetup)
        model.campusProviderConfiguration.dorm.accountLabel = ""
        model.configuration.user.username = "synthetic"
        #expect(!model.needsAccountSetup)
    }

    @Test("launch reports loaded providers once, before any network check")
    @MainActor
    func launchReportsLoadedProviders() async throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        model.networkProbeEnabled = false
        var setupNeeded: [Bool] = []
        model.onProvidersLoaded = { [weak model] in
            setupNeeded.append(model?.needsAccountSetup ?? false)
        }
        model.start()
        for _ in 0 ..< 100 where setupNeeded.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(setupNeeded == [true])
        #expect(!model.automation.isProbing)
        model.stop()
    }

    /// Set `SZUNET_SETTINGS_SNAPSHOT` to a file path to inspect the form.
    @Test("the first-launch form starts empty")
    @MainActor
    func settingsFormRenders() throws {
        let (model, root) = try model()
        defer { try? FileManager.default.removeItem(at: root) }
        let view = NSHostingView(rootView: SettingsView(
            configuration: model.configuration,
            providerConfiguration: model.campusProviderConfiguration,
            passwordSaved: false,
            configurationPath: "config.json",
            onSave: { _, _, _, _ in },
            onCancel: {}
        ))
        view.frame = NSRect(x: 0, y: 0, width: 660, height: 720)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let fields = Self.textFields(in: view)
        #expect(!fields.isEmpty)
        #expect(!fields.contains { $0.stringValue == UserConfiguration.placeholder })

        guard let path = ProcessInfo.processInfo.environment["SZUNET_SETTINGS_SNAPSHOT"] else { return }
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    @MainActor
    private static func textFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(textFields)
    }
}
