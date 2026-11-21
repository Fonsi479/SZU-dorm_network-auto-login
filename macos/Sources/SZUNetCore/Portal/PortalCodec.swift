import Foundation

enum DormRust {
    static func call(_ operation: String, _ args: [String: Any]) -> [String: Any] {
        do {
            return try CampusRust.call("dorm." + operation, args)
        } catch {
            // Bridge errors can originate in credential-bearing operations.
            // Log the fixed operation name only and let the adapter fail closed.
            AppLogger().error("宿舍区核心不可用 operation=\(operation)")
            return [:]
        }
    }
}

enum PortalCodec {
    static func parseJSONP(_ text: String) -> Any {
        DormRust.call("parse", ["text": text])["value"] ?? NSNull()
    }

    static func declaredLogoutURL(pageURL: URL?, pageText: String) -> URL? {
        let result = DormRust.call("page", ["url": pageURL?.absoluteString ?? "", "text": pageText])
        return (result["logout_url"] as? String).flatMap(URL.init(string:))
    }
}
