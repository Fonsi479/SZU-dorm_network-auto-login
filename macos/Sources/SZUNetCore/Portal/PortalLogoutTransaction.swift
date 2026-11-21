import Foundation

final class PortalLogoutTransaction {
    private let configuration: AppConfiguration
    private let transport: HTTPTransporting
    private let logger: AppLogger
    private let endpoints: PortalEndpoints
    private let reader: PortalSessionReader

    init(configuration: AppConfiguration, transport: HTTPTransporting, logger: AppLogger) {
        self.configuration = configuration
        self.transport = transport
        self.logger = logger
        self.endpoints = PortalEndpoints(configuration: configuration)
        self.reader = PortalSessionReader(
            configuration: configuration,
            transport: transport,
            logger: logger
        )
    }

    func execute(username: String, sourceIP: String) async -> LogoutResult {
        guard !Task.isCancelled else { return cancelled() }
        let before = await reader.snapshot(username: username, sourceIP: sourceIP)
        guard !Task.isCancelled else { return cancelled() }
        let start = DormRust.call("logout_start", [
            "state": before.fact.state.rawValue,
            "session_matches": before.fact.matches(
                username: username, sourceIP: sourceIP, accountPrefix: configuration.auth.accountPrefix
            )
        ])
        guard start["status"] as? String == "continue" else { return result(start) }
        guard !before.fact.account.isEmpty, !before.fact.ip.isEmpty else {
            return LogoutResult(status: .failed, reason: "terminal_ip_not_found")
        }

        let version = configuration.auth.logoutJSVersion
        let terminal = before.terminal(jsVersion: version)
        guard !terminal.ip.isEmpty else { return LogoutResult(status: .failed, reason: "terminal_ip_not_found") }
        let plan = DormRust.call("logout_plan", [
            "value": before.runtime.wire,
            "session_mac": before.fact.mac,
            "unbind_url": endpoints.unbindURL?.absoluteString ?? "",
            "portal_url": endpoints.configuredOrPortalLogoutURL?.absoluteString ?? "",
            "local_url": endpoints.drcom("logout")?.absoluteString ?? "",
            "declared_url": before.page.declaredLogoutURL?.absoluteString ?? ""
        ])
        guard let steps = plan["steps"] as? [[String: Any]] else {
            return LogoutResult(status: .unknown, reason: "internal_error")
        }
        var last = [String: Any]()
        for step in steps {
            guard !Task.isCancelled else { return cancelled() }
            guard let type = step["type"] as? String,
                  let target = (step["url"] as? String).flatMap(URL.init(string:)) else {
                return LogoutResult(status: .unknown, reason: "internal_error")
            }
            let query: [String: String]
            let nonce = String(Int.random(in: 500 ... 10_499))
            if type == "unbind" {
                query = PortalRequestBuilder.unbind(
                    configuration: configuration, account: before.fact.account,
                    fact: before.fact, jsVersion: version, stripISPSuffix: before.runtime.ispUnbindSuffix,
                    nonce: nonce
                )
            } else if type == "local" {
                query = [
                    "callback": configuration.auth.logoutCallback.isEmpty ? "dr1004" : configuration.auth.logoutCallback,
                    "v": nonce,
                    "lang": "zh",
                ]
            } else if step["body"] as? Bool == true {
                query = PortalRequestBuilder.portalLogout(
                    configuration: configuration, terminal: terminal, runtime: before.runtime,
                    nonce: nonce
                )
            } else {
                query = [:]
            }
            guard !query.isEmpty || type == "portal" && step["body"] as? Bool != true else {
                return LogoutResult(status: .unknown, reason: "internal_error")
            }
            let acknowledgement = await call(target, query: query, sourceIP: before.fact.ip)
            guard !Task.isCancelled else { return cancelled() }
            if type == "unbind" { continue }
            let state = await reader.verifyLogout(username: before.fact.account, sourceIP: before.fact.ip)
            guard !Task.isCancelled else { return cancelled() }
            var observation = acknowledgement
            observation["step"] = type
            observation["state"] = state.rawValue
            last = DormRust.call("logout_result", observation)
            if last["status"] as? String == "success" { return result(last) }
        }
        return result(last.isEmpty ? DormRust.call("logout_result", [:]) : last)
    }

    private func result(_ values: [String: Any]) -> LogoutResult {
        LogoutResult(
            status: PortalResultStatus(rawValue: values["status"] as? String ?? "") ?? .unknown,
            reason: values["reason"] as? String ?? "internal_error"
        )
    }

    private func cancelled() -> LogoutResult {
        LogoutResult(status: .unknown, reason: "request_cancelled")
    }

    private func call(_ url: URL, query: [String: String], sourceIP: String) async -> [String: Any] {
        do {
            let response = try await transport.get(
                url, query: query, headers: endpoints.headers(),
                timeout: TimeInterval(configuration.auth.timeoutSeconds), sourceIP: sourceIP
            )
            guard (200..<300).contains(response.statusCode) else { return [:] }
            return DormRust.call("classify", ["value": PortalCodec.parseJSONP(response.bodyText)])
        } catch {
            logger.warning("门户注销请求失败 endpoint=\(url.path)")
            return ["transport_error": true]
        }
    }
}
