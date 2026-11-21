import Foundation

public actor DormDrCOMProvider: NetworkAuthProvider {
    public let providerID = CampusProviderID.dorm
    private let client: DrCOMServicing

    public init(client: DrCOMServicing) {
        self.client = client
    }

    public func probeEnvironment(_ context: CampusNetworkContext) async -> ProviderProbe {
        let probe = DormRust.call("probe", [
            "identity_verified": context.dormPortalIdentityVerified,
            "route_bound": context.sourceRouteBound,
            "source_ip": context.sourceIP
        ])
        let reason = probe["error_code"] as? String ?? "INTERNAL_ERROR"
        guard reason.isEmpty else {
            return ProviderProbe(providerID: providerID, support: .unsupported, errorCode: reason)
        }
        return ProviderProbe(
            providerID: providerID,
            support: .supported,
            confidence: .verified,
            portalIdentity: "dorm-drcom",
            sourceInterface: context.sourceInterface,
            sourceIP: context.sourceIP,
            clientIP: context.sourceIP,
            evidence: ["portal_identity_verified", "source_route_bound"]
        )
    }

    public func sessionStatus(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderSessionResult {
        guard probe.isVerified else {
            return ProviderSessionResult(state: .blocked, errorCode: "ENV_SOURCE_ROUTE_UNVERIFIED")
        }
        var result = await client.sessionStatus(username: username, sourceIP: probe.sourceIP)
        if result.clientIP.isEmpty { result.clientIP = probe.sourceIP }
        return result
    }

    public func login(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String,
        credential: CredentialHandle
    ) async -> ProviderAuthResult {
        guard !Task.isCancelled else {
            return ProviderAuthResult(outcome: .cancelled, providerID: providerID, errorCode: "OPERATION_CANCELLED")
        }
        let result = await client.login(
            username: username,
            password: credential.value,
            knownSourceIP: probe.sourceIP
        )
        guard !Task.isCancelled else {
            return ProviderAuthResult(outcome: .cancelled, providerID: providerID, errorCode: "OPERATION_CANCELLED")
        }
        var args: [String: Any] = ["status": result.status.rawValue, "reason": result.reason]
        var decision = DormRust.call("provider_result", args)
        if decision["verify"] as? Bool == true {
            let session = await client.sessionStatus(username: username, sourceIP: probe.sourceIP)
            guard !Task.isCancelled else {
                return ProviderAuthResult(outcome: .cancelled, providerID: providerID, errorCode: "OPERATION_CANCELLED")
            }
            var confirmation: [String: Any] = [
                "state": session.state.rawValue,
                "session_matches": session.state == .online && session.accountMatch == .matches
            ]
            if session.accountMatch != .unknown {
                confirmation["account_match"] = session.accountMatch == .matches
            }
            confirmation["online_device_count"] = session.onlineDeviceCount
            confirmation["online_device_limit"] = session.onlineDeviceLimit
            args["confirmation"] = confirmation
            decision = DormRust.call("provider_result", args)
        }
        return authResult(decision, sourceIP: probe.sourceIP)
    }

    public func logout(
        _ context: CampusNetworkContext,
        probe: ProviderProbe,
        username: String
    ) async -> ProviderAuthResult {
        let result = await client.logout(username: username, knownSourceIP: probe.sourceIP)
        let decision = DormRust.call("provider_result", [
            "status": result.status.rawValue, "reason": result.reason, "logout": true
        ])
        return authResult(decision, sourceIP: probe.sourceIP)
    }

    public func cancelPendingOperations(generation: UInt64) async {}

    private func authResult(_ decision: [String: Any], sourceIP: String) -> ProviderAuthResult {
        let code = decision["error_code"] as? String ?? "INTERNAL_ERROR"
        let match: AccountMatch
        if let accountMatch = decision["account_match"] as? Bool {
            match = accountMatch ? .matches : .differs
        } else {
            match = .unknown
        }
        return ProviderAuthResult(
            outcome: ProviderAuthOutcome(rawValue: decision["outcome"] as? String ?? "") ?? .failed,
            providerID: providerID,
            sessionState: ProviderSessionState(rawValue: decision["session_state"] as? String ?? "") ?? .unknown,
            accountMatch: match,
            clientIP: sourceIP,
            onlineDeviceCount: decision["online_device_count"] as? Int,
            onlineDeviceLimit: decision["online_device_limit"] as? Int,
            errorCode: code.isEmpty ? nil : code,
            retryable: decision["retryable"] as? Bool ?? false
        )
    }
}

enum DormDrCOMErrorCode {
    static func login(_ reason: String) -> String {
        let decision = DormRust.call("provider_result", [
            "status": "failed",
            "reason": reason,
            "logout": false,
        ])
        return decision["error_code"] as? String ?? "INTERNAL_ERROR"
    }

    static func logout(_ reason: String) -> String {
        let decision = DormRust.call("provider_result", [
            "status": "failed",
            "reason": reason,
            "logout": true,
        ])
        return decision["error_code"] as? String ?? "INTERNAL_ERROR"
    }
}
