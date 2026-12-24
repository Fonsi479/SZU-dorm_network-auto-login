import Foundation

public final class DrCOMClient {
    public static let userAgent = NetworkProbe.userAgent

    private let configurationProvider: () -> AppConfiguration
    private let transport: HTTPTransporting
    private let logger: AppLogger

    private var configuration: AppConfiguration {
        configurationProvider()
    }

    public init(
        configuration: AppConfiguration,
        transport: HTTPTransporting = PortalHTTPTransport(),
        logger: AppLogger = AppLogger()
    ) {
        self.configurationProvider = { configuration }
        self.transport = transport
        self.logger = logger
    }

    public init(
        configurationProvider: @escaping @Sendable () -> AppConfiguration,
        transport: HTTPTransporting = PortalHTTPTransport(),
        logger: AppLogger = AppLogger()
    ) {
        self.configurationProvider = configurationProvider
        self.transport = transport
        self.logger = logger
    }

    public func buildLoginParameters(
        username: String,
        password: String,
        sourceIP: String = "",
        macAddress: String = ""
    ) -> [String: String] {
        PortalRequestBuilder.login(
            configuration: configuration,
            username: username,
            password: password,
            sourceIP: sourceIP,
            macAddress: macAddress
        )
    }

    public func login(
        username: String,
        password: String,
        knownSourceIP: String = ""
    ) async -> LoginResult {
        let endpoints = PortalEndpoints(configuration: configuration)
        guard let loginURL = endpoints.loginURL else {
            return LoginResult(status: .failed, reason: "portal_interface_changed")
        }
        let timeout = TimeInterval(configuration.auth.timeoutSeconds)
        let sourceIP = knownSourceIP.isEmpty
            ? resolveSourceIP(for: loginURL, timeout: timeout)
            : knownSourceIP
        guard !sourceIP.isEmpty else {
            return LoginResult(status: .failed, reason: "source_ip_unverified")
        }
        let nonce = String(Int.random(in: 500 ... 10_499))
        let query = PortalRequestBuilder.login(
            configuration: configuration,
            username: username,
            password: password,
            sourceIP: sourceIP,
            nonce: nonce
        )
        guard !query.isEmpty else { return LoginResult(status: .failed, reason: "internal_error") }
        var arguments: [String: Any] = ["recover_ambiguous": true]
        var httpStatus = 0
        var acceptedLabel = "unknown"
        var alreadyOnline = false
        var errCodeChecked = false
        do {
            let response = try await transport.get(
                loginURL, query: query, headers: endpoints.headers(),
                timeout: timeout, sourceIP: sourceIP
            )
            httpStatus = response.statusCode
            logger.info("宿舍区 Dr.COM 登录 HTTP 状态码=\(response.statusCode)")
            arguments["http_status"] = response.statusCode
            arguments["text"] = response.bodyText
            if (200..<300).contains(response.statusCode) {
                let parsed = DormRust.call("parse", ["text": response.bodyText])["value"] ?? NSNull()
                let verdict = DormRust.call("classify", ["value": parsed])
                if let accepted = verdict["accepted"] as? Bool {
                    acceptedLabel = accepted ? "true" : "false"
                }
                alreadyOnline = verdict["already_online"] as? Bool == true
            }
        } catch is CancellationError {
            arguments["transport_error"] = "request_cancelled"
        } catch {
            let detail = error.localizedDescription.lowercased()
            let transportError = detail.contains("timeout") || detail.contains("connect")
                ? "gateway_unreachable" : "request_exception"
            logger.error("宿舍区 Dr.COM 登录请求失败 reason=\(transportError)")
            arguments["transport_error"] = transportError
        }

        var step = DormRust.call("login_step", arguments)
        if step["fetch_err_code"] as? Bool == true, let errCodeURL = endpoints.errCodeURL {
            errCodeChecked = true
            let errQuery = PortalRequestBuilder.errCode(
                configuration: configuration,
                sourceIP: sourceIP,
                nonce: String(Int.random(in: 500 ... 10_499))
            )
            if let errResponse = try? await transport.get(
                errCodeURL, query: errQuery, headers: endpoints.headers(refererURL: loginURL),
                timeout: min(timeout, 4), sourceIP: sourceIP
            ), (200..<300).contains(errResponse.statusCode) {
                arguments["err_code_text"] = errResponse.bodyText
            } else {
                arguments["err_code_text"] = ""
            }
            step = DormRust.call("login_step", arguments)
        }
        if httpStatus > 0 {
            let preVerifyStatus = Self.safeToken(step["status"])
            let preVerifyReason = Self.safeToken(step["reason"])
            let serviceUnavailable = step["service_unavailable"] as? Bool == true
            logger.info(
                "宿舍区 Dr.COM 登录判定 http_status=\(httpStatus) status=\(preVerifyStatus) "
                    + "accepted=\(acceptedLabel) already_online=\(alreadyOnline) "
                    + "err_code_checked=\(errCodeChecked) service_unavailable=\(serviceUnavailable) "
                    + "reason=\(preVerifyReason)"
            )
        }
        if step["verify"] as? Bool == true {
            let verification = await PortalSessionReader(
                configuration: configuration, transport: transport, logger: logger
            ).verifyLoginResult(
                username: username,
                sourceIP: sourceIP,
                serviceUnavailable: step["service_unavailable"] as? Bool == true
            )
            if let confirmed = verification.confirmed {
                arguments["verification"] = confirmed
            } else {
                arguments["verification"] = NSNull()
            }
            step = DormRust.call("login_step", arguments)
            let confirmedLabel = verification.confirmed.map { $0 ? "true" : "false" } ?? "unknown"
            logger.info(
                "宿舍区 Dr.COM 登录核验 confirmed=\(confirmedLabel) "
                    + "session_state=\(Self.safeToken(verification.sessionState)) "
                    + "account_match=\(Self.safeToken(verification.accountMatch)) "
                    + "reason=\(Self.safeToken(step["reason"]))"
            )
        }
        return LoginResult(
            status: PortalResultStatus(rawValue: step["status"] as? String ?? "") ?? .failed,
            reason: step["reason"] as? String ?? "internal_error",
            httpStatus: arguments["http_status"] as? Int ?? 0,
            sourceIP: sourceIP
        )
    }

    public func logout(
        username: String,
        knownSourceIP: String = ""
    ) async -> LogoutResult {
        let endpoints = PortalEndpoints(configuration: configuration)
        guard let target = endpoints.loginURL ?? endpoints.pageURL else {
            return LogoutResult(status: .failed, reason: "logout_url_not_configured")
        }
        let timeout = TimeInterval(configuration.auth.timeoutSeconds)
        let sourceIP = knownSourceIP.isEmpty
            ? resolveSourceIP(for: target, timeout: timeout)
            : knownSourceIP
        return await PortalLogoutTransaction(
            configuration: configuration,
            transport: transport,
            logger: logger
        ).execute(username: username, sourceIP: sourceIP)
    }

    public func isSessionOnline(username: String, sourceIP: String) async -> Bool? {
        let status = await sessionStatus(username: username, sourceIP: sourceIP)
        switch status.state {
        case .online: return status.accountMatch == .matches
        case .offline: return false
        case .unknown, .blocked: return nil
        }
    }

    /// Reads the Dorm portal's current terminal identity and account-wide
    /// online list in one Core result.  The physical/private local MAC is never
    /// consulted; device counts come solely from server-reported MAC/IP values.
    public func sessionStatus(
        username: String,
        sourceIP: String
    ) async -> ProviderSessionResult {
        let fact = await PortalSessionReader(
            configuration: configuration,
            transport: transport,
            logger: logger
        ).sessionFact(username: username, sourceIP: sourceIP)

        let result = DormRust.call("session_result", fact.arguments(
            username: username, sourceIP: sourceIP, accountPrefix: configuration.auth.accountPrefix
        ))
        let accountMatch: AccountMatch = switch result["account_match"] as? Bool {
        case .some(true): .matches
        case .some(false): .differs
        case .none: .unknown
        }
        let code = result["error_code"] as? String ?? "INTERNAL_ERROR"
        return ProviderSessionResult(
            state: ProviderSessionState(rawValue: result["state"] as? String ?? "") ?? .unknown,
            accountMatch: accountMatch,
            exactOnlineRecordPresent: result["exact_online_record_present"] as? Bool,
            clientIP: result["client_ip"] as? String ?? "",
            product: result["product"] as? String ?? "",
            onlineDeviceCount: result["online_device_count"] as? Int,
            onlineDeviceLimit: result["online_device_limit"] as? Int,
            errorCode: code.isEmpty ? nil : code
        )
    }

    private func resolveSourceIP(for url: URL, timeout: TimeInterval) -> String {
        guard let host = url.host else { return "" }
        let port = UInt16(url.port ?? (url.scheme == "https" ? 443 : 80))
        return (try? SocketHTTPClient.sourceAddress(host: host, port: port, timeout: timeout)) ?? ""
    }

    private static func safeToken(_ value: Any?, fallback: String = "unknown") -> String {
        guard let raw = value as? String, !raw.isEmpty else { return fallback }
        guard raw.range(of: #"\A[A-Za-z0-9_.-]{1,48}\z"#, options: .regularExpression) != nil else {
            return "other"
        }
        return raw
    }

}
