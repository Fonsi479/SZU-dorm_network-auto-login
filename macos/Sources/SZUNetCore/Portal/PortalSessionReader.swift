import Foundation

struct LoginVerificationResult: Equatable {
    var confirmed: Bool?
    var sessionState: String
    var accountMatch: String
}

final class PortalSessionReader {
    private let configuration: AppConfiguration
    private let transport: HTTPTransporting
    private let logger: AppLogger
    private let endpoints: PortalEndpoints

    init(configuration: AppConfiguration, transport: HTTPTransporting, logger: AppLogger) {
        self.configuration = configuration
        self.transport = transport
        self.logger = logger
        self.endpoints = PortalEndpoints(configuration: configuration)
    }

    func snapshot(username: String, sourceIP: String) async -> PortalSessionSnapshot {
        let page = await pageContext(sourceIP: sourceIP)
        let fact = await sessionFact(username: username, sourceIP: sourceIP)
        let runtime = await runtimeSettings(fact: fact, sourceIP: sourceIP)
        return PortalSessionSnapshot(fact: fact, runtime: runtime, page: page)
    }

    func verifyLogin(
        username: String,
        sourceIP: String,
        serviceUnavailable: Bool = false
    ) async -> Bool? {
        await verifyLoginResult(
            username: username,
            sourceIP: sourceIP,
            serviceUnavailable: serviceUnavailable
        ).confirmed
    }

    func verifyLoginResult(
        username: String,
        sourceIP: String,
        serviceUnavailable: Bool = false
    ) async -> LoginVerificationResult {
        let result = await verify(
            username: username,
            sourceIP: sourceIP,
            logout: false,
            serviceUnavailable: serviceUnavailable
        )
        return LoginVerificationResult(
            confirmed: result.step["confirmed"] as? Bool,
            sessionState: result.sessionState,
            accountMatch: result.accountMatch
        )
    }

    func verifyLogout(username: String, sourceIP: String) async -> PortalSessionState {
        let result = await verify(username: username, sourceIP: sourceIP, logout: true)
        return PortalSessionState(rawValue: result.step["state"] as? String ?? "") ?? .unknown
    }

    private func verify(
        username: String,
        sourceIP: String,
        logout: Bool,
        serviceUnavailable: Bool = false
    ) async -> (step: [String: Any], sessionState: String, accountMatch: String) {
        var observations: [String] = []
        var lastSessionState = "unknown"
        var lastAccountMatch = "unknown"
        while !Task.isCancelled {
            let step = DormRust.call("verify_step", [
                "observations": observations,
                "logout": logout,
                "service_unavailable": serviceUnavailable,
            ])
            guard let delay = step["delay_ms"] as? UInt64 else {
                return (step, lastSessionState, lastAccountMatch)
            }
            if delay > 0 {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch {
                    return ([:], lastSessionState, lastAccountMatch)
                }
            }
            let fact: PortalSessionFact
            if logout {
                let status = await fetchStatus(sourceIP: sourceIP)
                let start = DormRust.call("logout_status", [
                    "status": status,
                    "username": username,
                    "source_ip": sourceIP,
                    "prefix": configuration.auth.accountPrefix
                ])
                if let state = start["state"] as? String, !state.isEmpty {
                    observations.append(state)
                    lastSessionState = state
                    continue
                }
                fact = await sessionFact(username: username, sourceIP: sourceIP, status: status)
            } else {
                fact = await sessionFact(username: username, sourceIP: sourceIP)
                lastSessionState = fact.state.rawValue
                if fact.state == .online {
                    let result = DormRust.call("session_result", fact.arguments(
                        username: username,
                        sourceIP: sourceIP,
                        accountPrefix: configuration.auth.accountPrefix
                    ))
                    lastAccountMatch = switch result["account_match"] as? Bool {
                    case .some(true): "matches"
                    case .some(false): "differs"
                    case .none: "unknown"
                    }
                } else {
                    lastAccountMatch = "unknown"
                }
            }
            let matched = !logout && fact.matches(
                username: username, sourceIP: sourceIP, accountPrefix: configuration.auth.accountPrefix
            )
            observations.append(matched ? "matches" : fact.state.rawValue)
        }
        return ([:], lastSessionState, lastAccountMatch)
    }

    func sessionFact(username: String, sourceIP: String) async -> PortalSessionFact {
        let status = await fetchStatus(sourceIP: sourceIP)
        return await sessionFact(username: username, sourceIP: sourceIP, status: status)
    }

    private func sessionFact(
        username: String, sourceIP: String, status: [String: Any]
    ) async -> PortalSessionFact {
        var args: [String: Any] = [
            "status": status, "username": username, "source_ip": sourceIP,
            "prefix": configuration.auth.accountPrefix
        ]
        var query = DormRust.call("session_query", args)
        query["prefix"] = configuration.auth.accountPrefix
        if let url = endpoints.portalAPI("online_list"),
           let list = await fetchDictionary(url, query: ["callback": "dr9999"], sourceIP: sourceIP) {
            query["records"] = list["list"]
        }
        args["online_list"] = DormRust.call("online_list", query)
        return PortalSessionFact(wire: DormRust.call("session_fact", args))
    }

    private func pageContext(sourceIP: String) async -> PortalPageContext {
        guard let url = endpoints.pageURL else { return PortalPageContext() }
        let text = await fetchText(url, query: [:], sourceIP: sourceIP) ?? ""
        return PortalPageContext(
            url: url, text: text, declaredLogoutURL: PortalCodec.declaredLogoutURL(pageURL: url, pageText: text)
        )
    }

    private func fetchStatus(sourceIP: String) async -> [String: Any] {
        guard let url = endpoints.statusURL,
              let value = await fetchDictionary(url, query: ["callback": "dr1002"], sourceIP: sourceIP) else {
            return [:]
        }
        return DormRust.call("status", ["value": value])
    }

    private func runtimeSettings(fact: PortalSessionFact, sourceIP: String) async -> PortalRuntimeSettings {
        guard let url = endpoints.portalAPI("page/loadConfig"),
              let query = DormRust.call("runtime_request", [
                "vlan": fact.vlan, "ip": fact.ip.isEmpty ? sourceIP : fact.ip, "ac_ip": fact.acIP
              ]) as? [String: String], !query.isEmpty,
              let root = await fetchDictionary(url, query: query, sourceIP: sourceIP) else {
            return PortalRuntimeSettings()
        }
        let result = DormRust.call("runtime", ["value": root, "login_method": configuration.auth.loginMethod])
        return PortalRuntimeSettings(
            unbindMAC: result["unbind_mac"] as? Bool ?? false,
            registerMode: result["register_mode"] as? Int ?? 0,
            ispUnbindSuffix: result["isp_unbind_suffix"] as? Bool ?? false,
            acLogout: result["ac_logout"] as? Int ?? 0,
            checkOnlineMethod: result["check_online_method"] as? Int ?? 0,
            loginMethod: result["login_method"] as? Int ?? 1
        )
    }

    private func fetchDictionary(
        _ url: URL, query: [String: String], sourceIP: String
    ) async -> [String: Any]? {
        guard let text = await fetchText(url, query: query, sourceIP: sourceIP) else { return nil }
        return PortalCodec.parseJSONP(text) as? [String: Any]
    }

    private func fetchText(_ url: URL, query: [String: String], sourceIP: String) async -> String? {
        guard !sourceIP.isEmpty, !Task.isCancelled else { return nil }
        do {
            let response = try await transport.get(
                url, query: query, headers: endpoints.headers(),
                timeout: TimeInterval(configuration.auth.timeoutSeconds), sourceIP: sourceIP
            )
            guard (200..<300).contains(response.statusCode) else {
                logger.warning(
                    "门户会话数据读取非成功状态 endpoint=\(Self.safeEndpointName(url)) status_code=\(response.statusCode)"
                )
                return nil
            }
            return response.bodyText
        } catch {
            logger.info("门户会话数据读取失败 endpoint=\(url.path)")
            return nil
        }
    }

    private static func safeEndpointName(_ url: URL) -> String {
        switch url.path {
        case "/drcom/chkstatus": return "chkstatus"
        case "/eportal/portal/online_list": return "online_list"
        case "/eportal/portal/page/loadConfig": return "loadConfig"
        case "/a79.htm": return "a79"
        default:
            let last = url.lastPathComponent
            guard !last.isEmpty,
                  last.range(of: #"\A[A-Za-z0-9_.-]{1,32}\z"#, options: .regularExpression) != nil else {
                return "other"
            }
            return last
        }
    }
}
