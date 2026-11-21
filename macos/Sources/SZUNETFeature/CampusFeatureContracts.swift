import Foundation

public enum SZUNETCommand: String, Codable, CaseIterable, Hashable, Sendable {
    case status
    case check
    case login
    /// Legacy interactive Dorm login command.
    case forceLogin = "force-login"
    case logout
    case pause
    case resume
    case enableProbe = "enable-probe"
    case disableProbe = "disable-probe"
    case probeEvery30Seconds = "probe-every-30-seconds"
    case probeEvery60Seconds = "probe-every-60-seconds"
    case probeEvery120Seconds = "probe-every-120-seconds"
    case probeEvery300Seconds = "probe-every-300-seconds"
    case openSettings = "open-settings"
    case diagnostics

    public func timeoutForUserAction(provider: SZUNETCommandProvider) -> Int {
        switch self {
        case .status: 10
        // A manual Dorm login may queue behind an automatic attempt, then
        // need its own read-only confirmation window after a 503.
        case .login, .forceLogin: provider == .teaching ? 30 : 60
        default: 30
        }
    }
}

public enum SZUNETProbeInterval: Int, CaseIterable, Hashable, Identifiable, Sendable {
    case thirtySeconds = 30
    case oneMinute = 60
    case twoMinutes = 120
    case fiveMinutes = 300

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .thirtySeconds: "30 秒"
        case .oneMinute: "1 分钟"
        case .twoMinutes: "2 分钟"
        case .fiveMinutes: "5 分钟"
        }
    }

    var command: SZUNETCommand {
        switch self {
        case .thirtySeconds: .probeEvery30Seconds
        case .oneMinute: .probeEvery60Seconds
        case .twoMinutes: .probeEvery120Seconds
        case .fiveMinutes: .probeEvery300Seconds
        }
    }
}

public enum SZUNETCommandProvider: String, Codable, CaseIterable, Hashable, Sendable {
    case auto
    case dorm
    case teaching
}

public enum SZUNETResultProvider: String, Codable, CaseIterable, Sendable {
    case none
    case auto
    case dorm
    case teaching
}

public enum SZUNETOutcome: String, Codable, CaseIterable, Sendable {
    case succeeded
    case unchanged
    case failed
    case cancelled
    case blocked
}

public enum SZUNETNetworkContext: String, Codable, CaseIterable, Sendable {
    case dorm
    case teaching
    case otherCampus
    case nonCampus
    case ambiguous
    case unknown
}

public enum SZUNETSessionState: String, Codable, CaseIterable, Sendable {
    case online
    case offline
    case unknown
    case blocked
}

public struct SZUNETCommandRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let requestId: String
    public let command: SZUNETCommand
    public let provider: SZUNETCommandProvider
    public let interactive: Bool
    public let timeoutSeconds: Int

    public init(
        schemaVersion: Int = 1,
        requestId: String,
        command: SZUNETCommand,
        provider: SZUNETCommandProvider = .auto,
        interactive: Bool = false,
        timeoutSeconds: Int = 15
    ) {
        self.schemaVersion = schemaVersion
        self.requestId = requestId
        self.command = command
        self.provider = provider
        self.interactive = interactive
        self.timeoutSeconds = min(max(timeoutSeconds, 1), 120)
    }
}

public struct SZUNETCommandResult: Equatable, Sendable {
    public let schemaVersion: Int
    public let requestId: String
    public let outcome: SZUNETOutcome
    public let provider: SZUNETResultProvider
    public let networkContext: SZUNETNetworkContext
    public let sessionState: SZUNETSessionState
    public let errorCode: String?
    public let retryable: Bool
    public let automaticEnabled: Bool?
    public let ownerAppRunning: Bool?
    public let networkProbeEnabled: Bool?
    public let probeIntervalSeconds: Int?
    /// Number of distinct Dorm sessions reported by the portal.  This is
    /// optional for compatibility with older CLI/Runtime responses.
    public let onlineDeviceCount: Int?
    /// Maximum number of concurrent Dorm sessions.  Optional so old schema-v1
    /// responses continue to decode; current clients use 3 when present.
    public let onlineDeviceLimit: Int?
    public let observedAt: Date?

    public init(
        schemaVersion: Int = 1,
        requestId: String,
        outcome: SZUNETOutcome,
        provider: SZUNETResultProvider = .none,
        networkContext: SZUNETNetworkContext = .unknown,
        sessionState: SZUNETSessionState = .unknown,
        errorCode: String? = nil,
        retryable: Bool = false,
        automaticEnabled: Bool? = nil,
        ownerAppRunning: Bool? = nil,
        networkProbeEnabled: Bool? = nil,
        probeIntervalSeconds: Int? = nil,
        onlineDeviceCount: Int? = nil,
        onlineDeviceLimit: Int? = nil,
        observedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.requestId = requestId
        self.outcome = outcome
        self.provider = provider
        self.networkContext = networkContext
        self.sessionState = sessionState
        self.errorCode = SZUNETStableCode.sanitize(errorCode)
        self.retryable = retryable
        self.automaticEnabled = automaticEnabled
        self.ownerAppRunning = ownerAppRunning
        self.networkProbeEnabled = networkProbeEnabled
        self.probeIntervalSeconds = probeIntervalSeconds
        self.onlineDeviceCount = onlineDeviceCount
        self.onlineDeviceLimit = onlineDeviceLimit
        self.observedAt = observedAt
    }

    public var isSuccess: Bool {
        outcome == .succeeded || outcome == .unchanged
    }

    public static func blocked(
        requestId: String,
        code: String
    ) -> SZUNETCommandResult {
        SZUNETCommandResult(
            requestId: requestId,
            outcome: .blocked,
            sessionState: .blocked,
            errorCode: code
        )
    }
}

enum SZUNETStableCode {
    private static let allowed: Set<String> = [
        "ADAPTER_CLI_LAUNCH_FAILED",
        "ADAPTER_CLI_UNAVAILABLE",
        "ADAPTER_INTERNAL",
        "ADAPTER_INVALID_RESPONSE",
        "ADAPTER_OUTPUT_TOO_LARGE",
        "ADAPTER_REQUEST_MISMATCH",
        "ADAPTER_SCHEMA_MISMATCH",
        "ADAPTER_TIMEOUT",
        "ADAPTER_UNRECOGNIZED_CODE",
        "AUTH_ACCOUNT_BLOCKED",
        "AUTH_ACCOUNT_NOT_FOUND",
        "AUTH_BAD_PASSWORD",
        "AUTH_DEVICE_COUNT_UNKNOWN",
        "AUTH_DEVICE_LIMIT",
        "AUTH_DEVICE_REPLACEMENT_UNSUPPORTED",
        "AUTH_IP_ALREADY_ONLINE",
        "AUTH_NOT_CONFIRMED",
        "AUTH_PRODUCT_SUFFIX_INVALID",
        "AUTH_SERVER_RATE_LIMIT",
        "AUTOMATION_OWNER_CONFLICT",
        "CFG_INVALID",
        "CRED_MIGRATION_REQUIRED",
        "CRED_MISSING",
        "CRED_STORE_FAILURE",
        "ENV_AMBIGUOUS",
        "ENV_NETWORK_CHANGED",
        "ENV_NON_CAMPUS",
        "ENV_PORTAL_IDENTITY_UNVERIFIED",
        "ENV_SOURCE_ROUTE_UNVERIFIED",
        "INTERNAL_ERROR",
        "NET_DNS_FAILED",
        "NET_CAMPUS_EGRESS_UNAVAILABLE",
        "NET_PROXY_INTERCEPTED",
        "NET_SERVICE_UNAVAILABLE",
        "NET_TIMEOUT",
        "NET_TLS_FAILED",
        "OPERATION_CANCELLED",
        "OPERATION_IN_PROGRESS",
        "PROVIDER_BACKING_OFF",
        "PROVIDER_DISABLED",
        "SESSION_OFFLINE",
        "SESSION_ONLINE",
        "SESSION_UNKNOWN",
        "SRUN_CHALLENGE_EXPIRED",
        "SRUN_CHALLENGE_FAILED",
        "SRUN_CONFIG_CONFLICT",
        "SRUN_CONFIG_MISSING_ACID",
        "SRUN_CONFIG_MISSING_IP",
        "SRUN_CRYPTO_VECTOR_MISMATCH",
        "SRUN_JSONP_MALFORMED",
        "SRUN_LOGOUT_DISABLED",
    ]

    static func sanitize(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return allowed.contains(value) ? value : "ADAPTER_UNRECOGNIZED_CODE"
    }
}

public struct SZUNETSnapshot: Equatable, Sendable {
    public var adapterEnabled: Bool
    public var status: SZUNETCommandResult?
    public var lastAction: SZUNETCommandResult?
    public var detail: String

    public init(
        adapterEnabled: Bool = false,
        status: SZUNETCommandResult? = nil,
        lastAction: SZUNETCommandResult? = nil,
        detail: String = "校园网功能已关闭；不会读取状态或发送认证请求。"
    ) {
        self.adapterEnabled = adapterEnabled
        self.status = status
        self.lastAction = lastAction
        self.detail = detail
    }
}

public enum SZUNETAdapterError: Error, Equatable, Sendable {
    case executableUnavailable
    case launchFailed
    case outputTooLarge
    case timedOut
    case cancelled
    case invalidResponse
    case unsupportedSchema
    case requestMismatch
}

public enum SZUNETPresentationActivity: Int, Codable, CaseIterable, Comparable, Sendable {
    case inactive = 0
    case summaryVisible = 1
    case detailVisible = 2

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum SZUNETRefreshReason: String, Codable, CaseIterable, Hashable, Sendable {
    case launch
    case user
    case becameVisible
    case networkChanged
    case wake
    case dependencyChanged
    case lowPowerChanged
    case timerFallback
}

public struct SZUNETModuleDiagnostics: Equatable, Sendable {
    public var commandExecutions: [SZUNETCommand: Int]
    public var cancelledExecutions: Int

    public init(
        commandExecutions: [SZUNETCommand: Int] = [:],
        cancelledExecutions: Int = 0
    ) {
        self.commandExecutions = commandExecutions
        self.cancelledExecutions = cancelledExecutions
    }
}

public struct SZUNETRefreshDiagnostics: Equatable, Sendable {
    public var requested: Int
    public var coalesced: Int
    public var executed: Int
    public var presentationActivity: SZUNETPresentationActivity
    public var requestsByReason: [SZUNETRefreshReason: Int]
    public var module: SZUNETModuleDiagnostics

    public init(
        requested: Int = 0,
        coalesced: Int = 0,
        executed: Int = 0,
        presentationActivity: SZUNETPresentationActivity = .inactive,
        requestsByReason: [SZUNETRefreshReason: Int] = [:],
        module: SZUNETModuleDiagnostics = SZUNETModuleDiagnostics()
    ) {
        self.requested = requested
        self.coalesced = coalesced
        self.executed = executed
        self.presentationActivity = presentationActivity
        self.requestsByReason = requestsByReason
        self.module = module
    }
}

public struct SZUNETRefreshPolicy: Equatable, Sendable {
    public var detailFallback: Duration
    public var summaryFallback: Duration
    public var inactiveFallback: Duration
    public var constrainedFallback: Duration
    public var tolerance: Duration

    public init(
        detailFallback: Duration = .seconds(30),
        summaryFallback: Duration = .seconds(300),
        inactiveFallback: Duration = .seconds(600),
        constrainedFallback: Duration = .seconds(900),
        tolerance: Duration = .seconds(15)
    ) {
        self.detailFallback = detailFallback
        self.summaryFallback = summaryFallback
        self.inactiveFallback = inactiveFallback
        self.constrainedFallback = constrainedFallback
        self.tolerance = tolerance
    }
}

public typealias SZUNETRefreshSleeper = @Sendable (Duration, Duration) async throws -> Void

extension SZUNETAdapterError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .executableUnavailable: "未找到独立 SZUNET CLI。"
        case .launchFailed: "独立 SZUNET CLI 启动失败。"
        case .outputTooLarge: "独立 SZUNET CLI 输出超过限制。"
        case .timedOut: "独立 SZUNET CLI 操作超时。"
        case .cancelled: "独立 SZUNET CLI 操作已取消。"
        case .invalidResponse: "独立 SZUNET CLI 返回无效结果。"
        case .unsupportedSchema: "独立 SZUNET CLI 契约版本不兼容。"
        case .requestMismatch: "独立 SZUNET CLI 请求标识不匹配。"
        }
    }
}
