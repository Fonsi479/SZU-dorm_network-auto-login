import Foundation

public enum CampusNetworkCategory: String, Codable, Equatable, Sendable {
    case dorm
    case teaching
    case ambiguous
    case nonCampus
    case unknown
}

public struct CampusDetection: Equatable, Sendable {
    public var category: CampusNetworkCategory
    public var context: CampusNetworkContext
    public var errorCode: String?

    public init(category: CampusNetworkCategory, context: CampusNetworkContext, errorCode: String? = nil) {
        self.category = category
        self.context = context
        self.errorCode = errorCode
    }
}

public protocol CampusEnvironmentDetecting: Sendable {
    func detect(
        generation: UInt64,
        configuration: CampusProductConfiguration
    ) async -> CampusDetection
}

public struct TeachingPortalEntryResult: Equatable, Sendable {
    public var html: String
    public var finalURL: URL

    public init(html: String, finalURL: URL) {
        self.html = html
        self.finalURL = finalURL
    }
}

public protocol TeachingPortalEntryLoading: Sendable {
    func loadEntry(url: URL, sourceIP: String) async throws -> String
    func loadEntryResult(url: URL, sourceIP: String) async throws -> TeachingPortalEntryResult
}

public extension TeachingPortalEntryLoading {
    func loadEntryResult(url: URL, sourceIP: String) async throws -> TeachingPortalEntryResult {
        let html = try await loadEntry(url: url, sourceIP: sourceIP)
        return TeachingPortalEntryResult(html: html, finalURL: url)
    }
}

public final class SourceBoundTeachingPortalLoader: TeachingPortalEntryLoading, @unchecked Sendable {
    private let transport: HTTPTransporting

    public init(transport: HTTPTransporting = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func loadEntry(url: URL, sourceIP: String) async throws -> String {
        try await loadEntryResult(url: url, sourceIP: sourceIP).html
    }

    public func loadEntryResult(url: URL, sourceIP: String) async throws -> TeachingPortalEntryResult {
        guard let expectedHost = url.host?.lowercased(), url.scheme?.lowercased() == "https" else {
            throw SZUNetError.network("ENV_PORTAL_IDENTITY_UNVERIFIED")
        }
        var currentURL = url
        for _ in 0 ... 3 {
            let response = try await transport.get(
                currentURL,
                query: [:],
                headers: ["Accept": "text/html"],
                timeout: 8,
                sourceIP: sourceIP
            )
            if (300..<400).contains(response.statusCode),
               let location = response.headers.first(where: { $0.key.lowercased() == "location" })?.value,
               let redirected = URL(string: location, relativeTo: currentURL)?.absoluteURL,
               redirected.scheme?.lowercased() == "https",
               redirected.host?.lowercased() == expectedHost {
                currentURL = redirected
                continue
            }
            guard response.statusCode == 200,
                  response.finalURL.scheme?.lowercased() == "https",
                  response.finalURL.host?.lowercased() == expectedHost else {
                throw SZUNetError.network("ENV_PORTAL_IDENTITY_UNVERIFIED")
            }
            return TeachingPortalEntryResult(html: response.bodyText, finalURL: response.finalURL)
        }
        throw SZUNetError.network("ENV_PORTAL_IDENTITY_UNVERIFIED")
    }
}

public final class CampusEnvironmentDetector: CampusEnvironmentDetecting, @unchecked Sendable {
    private struct DetectionLogSignature: Equatable {
        let category: CampusNetworkCategory
        let dormVerified: Bool
        let teachingEnabled: Bool
        let teachingRouteReachable: Bool
        let teachingVerified: Bool
        let errorCode: String
    }

    private let legacyConfigurationProvider: @Sendable () -> AppConfiguration
    private let networkProbe: NetworkProbing
    private let routeResolver: SourceRouteResolving
    private let teachingLoader: TeachingPortalEntryLoading
    private let logger: AppLogger
    private let logLock = NSLock()
    private var lastLoggedSignature: DetectionLogSignature?

    public init(
        legacyConfiguration: AppConfiguration,
        networkProbe: NetworkProbing = NetworkProbe(),
        routeResolver: SourceRouteResolving = SourceRouteResolver(),
        teachingLoader: TeachingPortalEntryLoading = SourceBoundTeachingPortalLoader(),
        logger: AppLogger = AppLogger()
    ) {
        self.legacyConfigurationProvider = { legacyConfiguration }
        self.networkProbe = networkProbe
        self.routeResolver = routeResolver
        self.teachingLoader = teachingLoader
        self.logger = logger
    }

    public init(
        legacyConfigurationProvider: @escaping @Sendable () -> AppConfiguration,
        networkProbe: NetworkProbing = NetworkProbe(),
        routeResolver: SourceRouteResolving = SourceRouteResolver(),
        teachingLoader: TeachingPortalEntryLoading = SourceBoundTeachingPortalLoader(),
        logger: AppLogger = AppLogger()
    ) {
        self.legacyConfigurationProvider = legacyConfigurationProvider
        self.networkProbe = networkProbe
        self.routeResolver = routeResolver
        self.teachingLoader = teachingLoader
        self.logger = logger
    }

    public func detect(
        generation: UInt64,
        configuration: CampusProductConfiguration
    ) async -> CampusDetection {
        let legacyConfiguration = legacyConfigurationProvider()
        let dormStatus: NetworkStatus
        let dormVerified: Bool
        if configuration.dorm.enabled {
            let probe = networkProbe
            let (status, environment) = await Self.runBlocking {
                let status = probe.probeGateway(configuration: legacyConfiguration)
                let environment = probe.classify(
                    configuration: legacyConfiguration,
                    status: status
                )
                return (status, environment)
            }
            dormStatus = status
            dormVerified = status.gatewayReachable
                && environment.autoLoginAvailable
                && !status.sourceIP.isEmpty
        } else {
            dormStatus = NetworkStatus(gatewayReachable: false, campusInternetOK: false)
            dormVerified = false
        }
        guard configuration.teaching.enabled else {
            return detection(
                generation: generation,
                sourceIP: dormStatus.sourceIP,
                dorm: dormVerified,
                teaching: false,
                teachingEnabled: false,
                teachingRouteReachable: false,
                probesOffCampus: configuration.dorm.enabled && !dormStatus.gatewayReachable,
                errorCode: configuration.dorm.enabled ? nil : "PROVIDER_DISABLED"
            )
        }
        guard let teachingURL = URL(string: configuration.teachingPortalURL),
              teachingURL.scheme == "https", let teachingHost = teachingURL.host else {
            return detection(
                generation: generation,
                sourceIP: dormStatus.sourceIP,
                dorm: dormVerified,
                teaching: false,
                teachingEnabled: true,
                teachingRouteReachable: false,
                errorCode: "ENV_PORTAL_IDENTITY_UNVERIFIED"
            )
        }
        let resolver = routeResolver
        let teachingRoute = await Self.runBlocking {
            resolver.resolve(host: teachingHost, port: 443, timeout: 3)
        }
        var teachingVerified = false
        var teachingHTML = ""
        var resolvedTeachingURL = teachingURL
        if teachingRoute.reachable, !teachingRoute.sourceIP.isEmpty {
            if let loaded = try? await teachingLoader.loadEntryResult(url: teachingURL, sourceIP: teachingRoute.sourceIP),
               (try? SRunPortalDiscovery.discover(
                    entryURL: loaded.finalURL,
                    pageHTML: loaded.html,
                    sourceIP: teachingRoute.sourceIP
               )) != nil {
                teachingVerified = true
                teachingHTML = loaded.html
                resolvedTeachingURL = loaded.finalURL
            }
        }
        let sourceIP = teachingVerified ? teachingRoute.sourceIP : dormStatus.sourceIP
        return detection(
            generation: generation,
            sourceIP: sourceIP,
            dorm: dormVerified,
            teaching: teachingVerified,
            teachingEnabled: true,
            teachingRouteReachable: teachingRoute.reachable,
            probesOffCampus: configuration.dorm.enabled && !dormStatus.gatewayReachable && !teachingRoute.reachable,
            portalURL: teachingVerified ? resolvedTeachingURL : nil,
            portalHTML: teachingHTML,
            errorCode: nil
        )
    }

    private static func runBlocking<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: work())
            }
        }
    }

    private func detection(
        generation: UInt64,
        sourceIP: String,
        dorm: Bool,
        teaching: Bool,
        teachingEnabled: Bool,
        teachingRouteReachable: Bool,
        probesOffCampus: Bool = false,
        portalURL: URL? = nil,
        portalHTML: String = "",
        errorCode: String?
    ) -> CampusDetection {
        let context = CampusNetworkContext(
            generation: generation, portalURL: portalURL, portalHTML: portalHTML,
            sourceIP: sourceIP, sourceRouteBound: !sourceIP.isEmpty,
            dormPortalIdentityVerified: dorm, teachingPortalIdentityVerified: teaching
        )
        do {
            let decision = try CampusRust.call("environment.classify", [
                "dorm_verified": dorm, "teaching_verified": teaching, "probes_off_campus": probesOffCampus,
            ])
            guard let raw = decision["category"] as? String, let category = CampusNetworkCategory(rawValue: raw)
            else { throw CampusRustError(code: "CORE_INVALID_RESPONSE") }
            let resolvedErrorCode = category == .ambiguous ? "ENV_AMBIGUOUS" : errorCode
            logDetectionIfNeeded(
                category: category,
                dormVerified: dorm,
                teachingEnabled: teachingEnabled,
                teachingRouteReachable: teachingRouteReachable,
                teachingVerified: teaching,
                errorCode: resolvedErrorCode
            )
            return CampusDetection(category: category, context: context, errorCode: resolvedErrorCode)
        } catch {
            logDetectionIfNeeded(
                category: .unknown,
                dormVerified: dorm,
                teachingEnabled: teachingEnabled,
                teachingRouteReachable: teachingRouteReachable,
                teachingVerified: teaching,
                errorCode: "INTERNAL_ERROR"
            )
            return CampusDetection(category: .unknown, context: CampusNetworkContext(generation: generation),
                                   errorCode: "INTERNAL_ERROR")
        }
    }

    private func logDetectionIfNeeded(
        category: CampusNetworkCategory,
        dormVerified: Bool,
        teachingEnabled: Bool,
        teachingRouteReachable: Bool,
        teachingVerified: Bool,
        errorCode: String?
    ) {
        let safeErrorCode = Self.safeErrorCode(errorCode)
        let signature = DetectionLogSignature(
            category: category,
            dormVerified: dormVerified,
            teachingEnabled: teachingEnabled,
            teachingRouteReachable: teachingRouteReachable,
            teachingVerified: teachingVerified,
            errorCode: safeErrorCode
        )
        let shouldLog: Bool = logLock.withLock {
            if lastLoggedSignature == signature { return false }
            lastLoggedSignature = signature
            return true
        }
        guard shouldLog else { return }
        logger.info(
            "环境检测：category=\(category.rawValue) dorm_verified=\(dormVerified) "
                + "teaching_enabled=\(teachingEnabled) "
                + "teaching_route_reachable=\(teachingRouteReachable) "
                + "teaching_verified=\(teachingVerified) error_code=\(safeErrorCode)"
        )
    }

    private static func safeErrorCode(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "none" }
        guard value.range(of: #"\A[A-Za-z0-9_.-]{1,64}\z"#, options: .regularExpression) != nil else {
            return "other"
        }
        return value
    }
}
