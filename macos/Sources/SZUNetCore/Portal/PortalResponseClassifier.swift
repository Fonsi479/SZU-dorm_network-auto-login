import Foundation

enum PortalResponseClassifier {
    static func success(_ parsedOrText: Any) -> Bool? {
        DormRust.call("classify", ["value": parsedOrText])["accepted"] as? Bool
    }
}
