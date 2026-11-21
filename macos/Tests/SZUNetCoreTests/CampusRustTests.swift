import Foundation
import Testing
@testable import SZUNetCore

@Suite("In-process Rust ABI")
struct CampusRustTests {
    @Test func linkedABI() throws {
        try CampusRust.checkABI()
        let response = try CampusRust.call("health", [:])
        #expect(response["abiVersion"] as? Int == 1)
    }

    @Test func envelopeErrors() {
        #expect(throws: CampusRustError(code: "CORE_INVALID_REQUEST")) {
            try CampusRust.call("health", ["unsupported": Date()])
        }
        #expect(throws: CampusRustError(code: "CORE_UNKNOWN_OPERATION")) {
            try CampusRust.call("missing.module", [:])
        }
    }

    @Test func freshConfigurationCanStartTheProduct() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CampusProviderSettingsStore(fileURL: directory.appendingPathComponent("campus-providers.json"))
        let settings = try store.load(legacyConfiguration: .default)
        #expect(settings.dorm.accountLabel.isEmpty)
        #expect(settings.dorm.credentialReference == CampusProductConfiguration.default.dorm.credentialReference)
    }
}
