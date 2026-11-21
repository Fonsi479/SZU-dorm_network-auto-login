import Foundation

public struct SRunJSONPError: LocalizedError, Equatable {
    public let errorDescription: String?

    init(_ detail: String) {
        errorDescription = detail
    }
}

public enum SRunJSONP {
    public static let maximumBytes = 64 * 1_024

    public static func decode(_ data: Data, expectedCallback: String) throws -> [String: Any] {
        guard data.count <= maximumBytes else { throw SRunJSONPError("SRUN_JSONP_MALFORMED") }
        do {
            let result = try CampusRust.call("teaching.decode_jsonp", [
                "body": data.base64EncodedString(),
                "callback": expectedCallback,
            ])
            guard let payload = result["payload"] as? [String: Any] else {
                throw SRunJSONPError("INTERNAL_ERROR")
            }
            return payload
        } catch let error as CampusRustError {
            throw SRunJSONPError(error.code)
        }
    }
}
