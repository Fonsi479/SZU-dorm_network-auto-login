import Foundation

public struct SRunDerivedFields: Equatable, Sendable {
    public let infoJSON: String
    public let hmacMD5Hex: String
    public let passwordField: String
    public let infoField: String
    public let checksum: String
}

public enum SRunCrypto {
    public static let base64Alphabet = "LVoJPiCN2R8G90yg+hmFHuacZ1OWMnrsSTXkYpUq/3dlbfKwv6xztjI7DeBE45QA"

    public static func deriveLoginFields(
        username: String,
        password: String,
        clientIP: String,
        acid: String,
        challenge: String,
        n: String = "200",
        type: String = "1"
    ) -> SRunDerivedFields {
        let result = call("derive", [
            "username": username,
            "password": password,
            "ip": clientIP,
            "acid": acid,
            "challenge": challenge,
            "n": n,
            "type": type,
        ])
        return SRunDerivedFields(
            infoJSON: value("info_json", in: result),
            hmacMD5Hex: value("hmac_md5", in: result),
            passwordField: value("password", in: result),
            infoField: value("info", in: result),
            checksum: value("checksum", in: result)
        )
    }

    public static func stableInfoJSON(
        username: String,
        password: String,
        clientIP: String,
        acid: String
    ) -> String {
        value("value", in: call("info_json", [
            "username": username, "password": password, "ip": clientIP, "acid": acid,
        ]))
    }

    public static func hmacMD5Hex(password: String, challenge: String) -> String {
        value("value", in: call("hmac_md5", ["password": password, "challenge": challenge]))
    }

    public static func sha1Hex(_ value: String) -> String {
        Self.value("value", in: call("sha1", ["value": value]))
    }

    public static func xencode(message: String, key: String) -> Data {
        let encoded = value("value", in: call("xencode", ["message": message, "key": key]))
        guard let bytes = Data(base64Encoded: encoded) else {
            preconditionFailure("Rust SRun core returned invalid bytes")
        }
        return bytes
    }

    public static func customBase64(_ data: Data, alphabet: String = base64Alphabet) -> String {
        precondition(alphabet.count == 64)
        return value("value", in: call("custom_base64", [
            "bytes": data.base64EncodedString(),
            "alphabet": alphabet.map(String.init),
        ]))
    }

    private static func call(_ operation: String, _ input: [String: Any]) -> [String: Any] {
        do {
            return try CampusRust.call("teaching.\(operation)", input)
        } catch {
            // Only the public compatibility helpers are non-throwing. The provider
            // uses the fallible flow interface and always returns a domain error.
            preconditionFailure("Rust SRun core failed in \(operation)")
        }
    }

    private static func value(_ key: String, in result: [String: Any]) -> String {
        guard let value = result[key] as? String else {
            preconditionFailure("Rust SRun core returned an invalid result")
        }
        return value
    }
}
