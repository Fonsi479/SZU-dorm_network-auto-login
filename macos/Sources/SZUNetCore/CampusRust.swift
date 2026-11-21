import CoreFoundation
import CSZUCore
import Foundation

public struct CampusRustError: LocalizedError, Equatable, Sendable {
    public let code: String

    public var errorDescription: String? { code }
}

public enum CampusRust {
    private static let maxEnvelopeBytes = 8 * 1_024 * 1_024
    private static let supportsABI = hasCurrentABI()

    public static func checkABI() throws {
        guard supportsABI else { throw CampusRustError(code: "CORE_ABI_MISMATCH") }
    }

    static func call(_ operation: String, _ args: [String: Any]) throws -> [String: Any] {
        try checkABI()
        return try invoke(operation, args)
    }

    private static func hasCurrentABI() -> Bool {
        guard let value = try? invoke("health", [:]),
              let version = value["abiVersion"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID() else { return false }
        return version == NSNumber(value: 1)
    }

    private static func invoke(_ operation: String, _ args: [String: Any]) throws -> [String: Any] {
        let request: [String: Any] = ["op": operation, "args": args]
        guard JSONSerialization.isValidJSONObject(request),
              var input = try? JSONSerialization.data(withJSONObject: request) else {
            throw CampusRustError(code: "CORE_INVALID_REQUEST")
        }
        defer { input.resetBytes(in: 0 ..< input.count) }
        guard input.count <= maxEnvelopeBytes else {
            throw CampusRustError(code: "CORE_INVALID_REQUEST")
        }

        var outputLength = 0
        let output = input.withUnsafeBytes { inputBytes in
            szu_core_call(inputBytes.bindMemory(to: UInt8.self).baseAddress, inputBytes.count, &outputLength)
        }
        guard let output else { throw CampusRustError(code: "CORE_INTERNAL") }
        defer { szu_core_free(output, outputLength) }

        // The ABI reserves a larger response budget for encoded protocol fields.
        guard outputLength > 0, outputLength <= 2 * maxEnvelopeBytes else {
            throw CampusRustError(code: "CORE_INVALID_RESPONSE")
        }
        let bytes = Data(bytesNoCopy: output, count: outputLength, deallocator: .none)
        guard let envelope = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any],
              let ok = envelope["ok"] as? NSNumber,
              CFGetTypeID(ok) == CFBooleanGetTypeID() else {
            throw CampusRustError(code: "CORE_INVALID_RESPONSE")
        }
        guard ok.boolValue else {
            let code = envelope["error"] as? String ?? ""
            guard code.range(of: #"\A[A-Za-z0-9_.-]{1,96}\z"#, options: .regularExpression) != nil else {
                throw CampusRustError(code: "CORE_INTERNAL")
            }
            throw CampusRustError(code: code)
        }
        guard let value = envelope["value"] as? [String: Any] else {
            throw CampusRustError(code: "CORE_INVALID_RESPONSE")
        }
        return value
    }
}
