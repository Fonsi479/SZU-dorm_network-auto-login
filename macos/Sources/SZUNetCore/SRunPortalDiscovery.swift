import Foundation

public struct SRunPortalDiscoveryError: LocalizedError, Equatable {
    public let code: String
    public var errorDescription: String? { code }

    init(_ code: String) {
        self.code = code
    }
}

public struct SRunPortalConfiguration: Equatable, Sendable {
    public let portalURL: URL
    public let acid: String
    public let clientIP: String
    public let defaultDomainSuffix: String

    public init(
        portalURL: URL,
        acid: String,
        clientIP: String,
        defaultDomainSuffix: String = ""
    ) {
        self.portalURL = portalURL
        self.acid = acid
        self.clientIP = clientIP
        self.defaultDomainSuffix = defaultDomainSuffix
    }
}

public enum SRunPortalDiscovery {
    public static func discover(
        entryURL: URL,
        pageHTML: String,
        sourceIP: String,
        allowedHosts: Set<String> = ["net.szu.edu.cn"]
    ) throws -> SRunPortalConfiguration {
        let result: [String: Any]
        do {
            result = try CampusRust.call("teaching.discover", [
                "portal_url": entryURL.absoluteString,
                "html": pageHTML,
                "source_ip": sourceIP,
                "allowed_hosts": allowedHosts.sorted(),
            ])
        } catch let error as CampusRustError {
            throw SRunPortalDiscoveryError(error.code)
        }
        guard let acid = result["acid"] as? String,
              let clientIP = result["client_ip"] as? String else {
            throw SRunPortalDiscoveryError("INTERNAL_ERROR")
        }
        return SRunPortalConfiguration(
            portalURL: entryURL,
            acid: acid,
            clientIP: clientIP,
            defaultDomainSuffix: result["default_domain_suffix"] as? String ?? ""
        )
    }
}
