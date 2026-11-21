import Foundation

public struct SRunTransportResponse: Sendable {
    public let statusCode: Int
    public let body: Data
    public let finalURL: URL

    public init(statusCode: Int, body: Data, finalURL: URL) {
        self.statusCode = statusCode
        self.body = body
        self.finalURL = finalURL
    }
}

public protocol SRunTransporting: Sendable {
    func get(
        path: String,
        query: [String: String],
        baseURL: URL,
        sourceIP: String,
        timeout: TimeInterval
    ) async throws -> SRunTransportResponse
}

public final class SRunHTTPTransport: SRunTransporting, @unchecked Sendable {
    private let transport: HTTPTransporting

    public init(transport: HTTPTransporting = URLSessionHTTPTransport()) {
        self.transport = transport
    }

    public func get(
        path: String,
        query: [String: String],
        baseURL: URL,
        sourceIP: String,
        timeout: TimeInterval
    ) async throws -> SRunTransportResponse {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw SZUNetError.network("ENV_PORTAL_IDENTITY_UNVERIFIED")
        }
        components.path = path
        components.query = nil
        guard let url = components.url else { throw SZUNetError.network("ENV_PORTAL_IDENTITY_UNVERIFIED") }
        let response = try await transport.get(
            url,
            query: query,
            headers: ["Accept": "application/javascript, application/json"],
            timeout: timeout,
            sourceIP: sourceIP
        )
        guard response.finalURL.host?.lowercased() == baseURL.host?.lowercased() else {
            throw SZUNetError.network("NET_PROXY_INTERCEPTED")
        }
        return SRunTransportResponse(
            statusCode: response.statusCode,
            body: response.body,
            finalURL: response.finalURL
        )
    }
}

public actor TeachingSRunProvider: NetworkAuthProvider {
    public let providerID = CampusProviderID.teaching
    private let transport: SRunTransporting
    private let callbackFactory: @Sendable () -> String
    private let clockMilliseconds: @Sendable () -> UInt64
    private let allowedHosts: Set<String>

    public init(
        transport: SRunTransporting,
        allowedHosts: Set<String> = ["net.szu.edu.cn"],
        callbackFactory: @escaping @Sendable () -> String = {
            "_szu_cb_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        },
        clockMilliseconds: @escaping @Sendable () -> UInt64 = {
            UInt64(Date().timeIntervalSince1970 * 1_000)
        }
    ) {
        self.transport = transport
        self.allowedHosts = allowedHosts
        self.callbackFactory = callbackFactory
        self.clockMilliseconds = clockMilliseconds
    }

    public func probeEnvironment(_ context: CampusNetworkContext) async -> ProviderProbe {
        do {
            let configuration = try CampusRust.call("teaching.probe", [
                "portal_url": context.portalURL?.absoluteString ?? "",
                "html": context.portalHTML,
                "source_ip": context.sourceIP,
                "allowed_hosts": allowedHosts.sorted(),
                "portal_identity_verified": context.teachingPortalIdentityVerified,
                "source_route_bound": context.sourceRouteBound,
            ])
            guard let host = configuration["portal_host"] as? String,
                  let clientIP = configuration["client_ip"] as? String,
                  let acid = configuration["acid"] as? String else {
                throw SZUNetError.portal("INTERNAL_ERROR")
            }
            return ProviderProbe(
                providerID: providerID,
                support: .supported,
                confidence: .verified,
                portalIdentity: host,
                sourceInterface: context.sourceInterface,
                sourceIP: context.sourceIP,
                clientIP: clientIP,
                acid: acid,
                portalURL: context.portalURL,
                evidence: ["portal_identity_verified", "source_route_bound", "dynamic_acid"]
            )
        } catch {
            let code = coreErrorCode(error)
            return ProviderProbe(
                providerID: providerID,
                support: code == "SRUN_CONFIG_CONFLICT" ? .ambiguous : .unsupported,
                errorCode: code
            )
        }
    }

    public func sessionStatus(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderSessionResult {
        do {
            let result = try await run(action: "status", context: context, probe: probe, username: username)
            guard let state = (result["state"] as? String).flatMap(ProviderSessionState.init(rawValue:)) else {
                throw SZUNetError.portal("INTERNAL_ERROR")
            }
            return ProviderSessionResult(
                state: state,
                accountMatch: accountMatch(result),
                clientIP: result["client_ip"] as? String ?? "",
                product: result["product"] as? String ?? "",
                serverCode: result["server_code"] as? String ?? "",
                errorCode: result["error_code"] as? String,
                retryable: result["retryable"] as? Bool ?? false
            )
        } catch {
            return ProviderSessionResult(state: .unknown, errorCode: coreErrorCode(error))
        }
    }

    public func login(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String,
        credential: CredentialHandle
    ) async -> ProviderAuthResult {
        await authenticate(action: "login", context: context, probe: probe, username: username, credential: credential)
    }

    public func logout(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderAuthResult {
        await authenticate(action: "logout", context: context, probe: probe, username: username)
    }

    public func cancelPendingOperations(generation: UInt64) async {}

    private func authenticate(
        action: String,
        context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String,
        credential: CredentialHandle? = nil
    ) async -> ProviderAuthResult {
        do {
            let result = try await run(
                action: action,
                context: context,
                probe: probe,
                username: username,
                credential: credential
            )
            guard let outcome = (result["outcome"] as? String).flatMap(ProviderAuthOutcome.init(rawValue:)),
                  let state = (result["state"] as? String).flatMap(ProviderSessionState.init(rawValue:)) else {
                throw SZUNetError.portal("INTERNAL_ERROR")
            }
            return ProviderAuthResult(
                outcome: outcome,
                providerID: providerID,
                sessionState: state,
                accountMatch: accountMatch(result),
                clientIP: result["client_ip"] as? String ?? "",
                acid: result["acid"] as? String ?? "",
                errorCode: result["error_code"] as? String,
                serverCode: result["server_code"] as? String ?? "",
                retryable: result["retryable"] as? Bool ?? false
            )
        } catch {
            return ProviderAuthResult(outcome: .failed, providerID: providerID, errorCode: coreErrorCode(error))
        }
    }

    private func run(
        action: String,
        context networkContext: CampusNetworkContext,
        probe: ProviderProbe,
        username: String,
        credential: CredentialHandle? = nil
    ) async throws -> [String: Any] {
        var defaultDomainSuffix = ""
        if let portalURL = probe.portalURL, !networkContext.portalHTML.isEmpty {
            let discovered = try SRunPortalDiscovery.discover(
                entryURL: portalURL,
                pageHTML: networkContext.portalHTML,
                sourceIP: probe.sourceIP,
                allowedHosts: allowedHosts
            )
            defaultDomainSuffix = discovered.defaultDomainSuffix
        }
        let context: [String: Any] = [
            "action": action,
            "portal_url": probe.portalURL?.absoluteString ?? "",
            "allowed_hosts": allowedHosts.sorted(),
            "verified": probe.isVerified,
            "source_ip": probe.sourceIP,
            "client_ip": probe.clientIP,
            "acid": probe.acid,
            "username": username,
            "default_domain_suffix": defaultDomainSuffix,
        ]
        var input: [String: Any] = ["step": ["phase": "start"]]
        while true {
            input["cancelled"] = Task.isCancelled
            let result = try CampusRust.call("teaching.flow", context.merging(input) { _, value in value })
            if result["command"] as? String == "finish" {
                return result
            }
            guard let step = result["step"] as? [String: Any] else {
                throw SZUNetError.portal("INTERNAL_ERROR")
            }
            input = ["step": step]
            switch result["command"] as? String {
            case "prepare":
                input["callback"] = callbackFactory()
                input["now"] = String(clockMilliseconds())
                if result["credential_required"] as? Bool == true, !Task.isCancelled {
                    input["credential"] = credential?.value
                }
            case "request":
                guard let path = result["path"] as? String,
                      let query = result["query"] as? [String: String],
                      let baseURL = probe.portalURL else {
                    throw SZUNetError.portal("INTERNAL_ERROR")
                }
                do {
                    try Task.checkCancellation()
                    let response = try await transport.get(
                        path: path,
                        query: query,
                        baseURL: baseURL,
                        sourceIP: probe.sourceIP,
                        timeout: 8
                    )
                    guard response.finalURL.scheme?.lowercased() == "https",
                          response.finalURL.host?.lowercased() == baseURL.host?.lowercased(),
                          (response.finalURL.port ?? 443) == (baseURL.port ?? 443) else {
                        throw SZUNetError.network("NET_PROXY_INTERCEPTED")
                    }
                    let oversized = response.body.count > SRunJSONP.maximumBytes
                    input["status_code"] = response.statusCode
                    input["body_oversized"] = oversized
                    if !oversized { input["body"] = response.body.base64EncodedString() }
                } catch {
                    input["transport_error"] = transportErrorCode(error)
                }
            default:
                throw SZUNetError.portal("INTERNAL_ERROR")
            }
        }
    }

    private func accountMatch(_ result: [String: Any]) -> AccountMatch {
        guard let matched = result["account_match"] as? Bool else { return .unknown }
        return matched ? .matches : .differs
    }

    private func coreErrorCode(_ error: Error) -> String {
        (error as? CampusRustError)?.code ?? "INTERNAL_ERROR"
    }

    private func transportErrorCode(_ error: Error) -> String {
        if error is CancellationError { return "OPERATION_CANCELLED" }
        let detail = error.localizedDescription.lowercased()
        if detail == "net_proxy_intercepted" { return "NET_PROXY_INTERCEPTED" }
        if detail.contains("tls") { return "NET_TLS_FAILED" }
        if detail.contains("timeout") || detail.contains("超时") { return "NET_TIMEOUT" }
        return "NET_DNS_FAILED"
    }
}
