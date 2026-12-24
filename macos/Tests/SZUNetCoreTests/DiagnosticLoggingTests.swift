import Foundation
import Testing
@testable import SZUNetCore

@Suite("Redacted diagnostic logging")
struct DiagnosticLoggingTests {
    @Test("Dr.COM login AUTH_NOT_CONFIRMED logs redacted verdict and verification fields")
    func drcomLoginUnconfirmedLogsSafeFieldsOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-drcom-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(fileURL: directory.appendingPathComponent("netlogin.log"))

        let password = "synthetic-login-secret"
        let username = "2026999001"
        let sourceIP = "172.24.59.154"
        let rawBody = "raw-portal-body-\(username)-\(password)-\(sourceIP)"
        let transport = LoggingStubTransport { url in
            switch url.path {
            case "/eportal/portal/login":
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"dr1003({"result":1,"msg":"\#(rawBody)"});"#.utf8),
                    finalURL: url
                )
            case "/drcom/chkstatus":
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"dr1002({"result":0,"uid":"","ss5":"\#(sourceIP)"});"#.utf8),
                    finalURL: url
                )
            case "/eportal/portal/online_list":
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"dr9999({"list":[]});"#.utf8),
                    finalURL: url
                )
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data(), finalURL: url)
            }
        }

        let client = DrCOMClient(
            configuration: .default,
            transport: transport,
            logger: logger
        )
        let result = await client.login(
            username: username,
            password: password,
            knownSourceIP: sourceIP
        )
        #expect(result.status == .unknown)
        #expect(result.reason == "login_not_confirmed")

        let output = logger.tail(maxLines: 50)
        #expect(output.contains("宿舍区 Dr.COM 登录 HTTP 状态码=200"))
        #expect(output.contains("http_status=200"))
        #expect(output.contains("accepted=true"))
        #expect(output.contains("already_online=false"))
        #expect(output.contains("err_code_checked=false"))
        #expect(output.contains("service_unavailable=false"))
        #expect(output.contains("confirmed=false"))
        #expect(output.contains("session_state=offline"))
        #expect(output.contains("account_match=unknown"))
        #expect(output.contains("reason=login_not_confirmed"))

        for forbidden in [password, username, sourceIP, rawBody] {
            #expect(!output.contains(forbidden))
        }
    }

    @Test("Dr.COM login ret_code=2 logs already_online=true and mismatched account_match without leaking account")
    func drcomLoginAlreadyOnlineAndAccountMismatch() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-drcom-ret2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(fileURL: directory.appendingPathComponent("netlogin.log"))

        let password = "synthetic-password-ret2"
        let username = "2026999002"
        let otherAccount = "2026888777"
        let sourceIP = "172.24.59.155"
        let transport = LoggingStubTransport { url in
            switch url.path {
            case "/eportal/portal/login":
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"dr1003({"result":0,"ret_code":2,"msg":"ip already online \#(otherAccount)"});"#.utf8),
                    finalURL: url
                )
            case "/drcom/chkstatus":
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"dr1002({"result":1,"uid":",1,\#(otherAccount)","ss5":"\#(sourceIP)"});"#.utf8),
                    finalURL: url
                )
            case "/eportal/portal/online_list":
                return HTTPResponse(
                    statusCode: 200,
                    headers: [:],
                    body: Data(#"dr9999({"list":[]});"#.utf8),
                    finalURL: url
                )
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data(), finalURL: url)
            }
        }

        let client = DrCOMClient(
            configuration: .default,
            transport: transport,
            logger: logger
        )
        let result = await client.login(
            username: username,
            password: password,
            knownSourceIP: sourceIP
        )
        #expect(result.status == .unknown)
        #expect(result.reason == "login_not_confirmed")

        let output = logger.tail(maxLines: 50)
        #expect(output.contains("accepted=true"))
        #expect(output.contains("already_online=true"))
        #expect(output.contains("confirmed=false"))
        #expect(output.contains("session_state=online"))
        #expect(output.contains("account_match=differs"))

        for forbidden in [password, username, otherAccount, sourceIP] {
            #expect(!output.contains(forbidden))
        }
    }

    @Test("CampusEnvironmentDetector logs redacted summary on ambiguous and deduplicates steady dorm polls")
    func environmentDetectorLogsAmbiguousAndSuppressesHealthyRepeats() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-env-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logURL = directory.appendingPathComponent("netlogin.log")
        let logger = AppLogger(fileURL: logURL)

        let ssid = "SZU_SECRET_SSID"
        let sourceIP = "172.24.59.156"
        let secretHTMLMarker = "secret-srun-html-marker"
        let probe = LoggingStubNetworkProbe(ssid: ssid, sourceIP: sourceIP)
        let routeResolver = LoggingStubRouteResolver(sourceIP: sourceIP)
        let teachingLoader = LoggingStubTeachingLoader(
            html: "<script>var CONFIG = {ac_id: '5', ip: '\(sourceIP)'}; // \(secretHTMLMarker)</script>"
        )

        let detector = CampusEnvironmentDetector(
            legacyConfiguration: .default,
            networkProbe: probe,
            routeResolver: routeResolver,
            teachingLoader: teachingLoader,
            logger: logger
        )
        var config = CampusProductConfiguration.default
        config.dorm.enabled = true
        config.teaching.enabled = true

        // Repeated identical healthy dorm polls emit only a single transition log line.
        for generation in UInt64(1)...UInt64(3) {
            let result = await detector.detect(generation: generation, configuration: config)
            #expect(result.category == .dorm)
        }
        let dormLines = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
        #expect(dormLines.count == 1)
        #expect(dormLines[0].contains("category=dorm"))
        #expect(dormLines[0].contains("dorm_verified=true"))
        #expect(dormLines[0].contains("teaching_enabled=true"))
        #expect(dormLines[0].contains("teaching_route_reachable=false"))
        #expect(dormLines[0].contains("teaching_verified=false"))

        // Teaching route becomes reachable and verified -> ambiguous logs immediately.
        routeResolver.reachable = true
        let ambiguous = await detector.detect(generation: 4, configuration: config)
        #expect(ambiguous.category == .ambiguous)
        #expect(ambiguous.errorCode == "ENV_AMBIGUOUS")

        let output = try String(contentsOf: logURL, encoding: .utf8)
        let allLines = output.split(separator: "\n", omittingEmptySubsequences: true)
        #expect(allLines.count == 2)
        #expect(allLines[1].contains("category=ambiguous"))
        #expect(allLines[1].contains("dorm_verified=true"))
        #expect(allLines[1].contains("teaching_enabled=true"))
        #expect(allLines[1].contains("teaching_route_reachable=true"))
        #expect(allLines[1].contains("teaching_verified=true"))
        #expect(allLines[1].contains("error_code=ENV_AMBIGUOUS"))

        for forbidden in [ssid, sourceIP, secretHTMLMarker, "net.szu.edu.cn"] {
            #expect(!output.contains(forbidden))
        }
    }

    @Test("PortalSessionReader logs redacted non-200 HTTP status without leaking body or IP")
    func portalSessionReaderLogsNon200StatusOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-session-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = AppLogger(fileURL: directory.appendingPathComponent("netlogin.log"))

        let sourceIP = "172.24.59.157"
        let leakedBody = "sensitive-error-body-user-2026999003-\(sourceIP)"
        let transport = LoggingStubTransport { url in
            switch url.path {
            case "/drcom/chkstatus":
                return HTTPResponse(
                    statusCode: 503,
                    headers: [:],
                    body: Data(leakedBody.utf8),
                    finalURL: url
                )
            case "/eportal/portal/online_list":
                return HTTPResponse(
                    statusCode: 404,
                    headers: [:],
                    body: Data(leakedBody.utf8),
                    finalURL: url
                )
            default:
                return HTTPResponse(statusCode: 500, headers: [:], body: Data(), finalURL: url)
            }
        }

        let reader = PortalSessionReader(
            configuration: .default,
            transport: transport,
            logger: logger
        )
        let fact = await reader.sessionFact(username: "2026999003", sourceIP: sourceIP)
        #expect(fact.state == .unknown)

        let output = logger.tail(maxLines: 20)
        #expect(output.contains("endpoint=chkstatus status_code=503"))
        #expect(output.contains("endpoint=online_list status_code=404"))
        for forbidden in [leakedBody, sourceIP, "2026999003", "callback=", "172.30.255.42"] {
            #expect(!output.contains(forbidden))
        }
    }
}

private final class LoggingStubTransport: HTTPTransporting {
    private let handler: (URL) -> HTTPResponse

    init(handler: @escaping (URL) -> HTTPResponse) {
        self.handler = handler
    }

    func get(
        _ url: URL,
        query: [String: String],
        headers: [String: String],
        timeout: TimeInterval,
        sourceIP: String?
    ) async throws -> HTTPResponse {
        handler(url)
    }
}

private final class LoggingStubNetworkProbe: NetworkProbing, @unchecked Sendable {
    let ssid: String
    let sourceIP: String

    init(ssid: String, sourceIP: String) {
        self.ssid = ssid
        self.sourceIP = sourceIP
    }

    func probeGateway(configuration: AppConfiguration) -> NetworkStatus {
        NetworkStatus(
            gatewayReachable: true,
            campusInternetOK: false,
            gatewayHost: "172.30.255.42",
            sourceIP: sourceIP,
            gatewayReason: "connected"
        )
    }

    func probeInternet(
        configuration: AppConfiguration,
        status: NetworkStatus
    ) async -> NetworkStatus { status }

    func classify(configuration: AppConfiguration, status: NetworkStatus) -> NetworkEnvironment {
        NetworkEnvironment(
            label: "宿舍网络",
            isDormNetwork: true,
            autoLoginAvailable: true,
            wifiSSID: ssid,
            sourceIP: sourceIP,
            reason: "gateway_reachable_and_source_ip_verified"
        )
    }
}

private final class LoggingStubRouteResolver: SourceRouteResolving, @unchecked Sendable {
    let sourceIP: String
    var reachable = false

    init(sourceIP: String) {
        self.sourceIP = sourceIP
    }

    func resolve(host: String, port: UInt16, timeout: TimeInterval) -> SourceRoute {
        reachable
            ? SourceRoute(reachable: true, sourceIP: sourceIP)
            : SourceRoute(reachable: false, reason: "timeout")
    }
}

private final class LoggingStubTeachingLoader: TeachingPortalEntryLoading, @unchecked Sendable {
    let html: String

    init(html: String) {
        self.html = html
    }

    func loadEntry(url: URL, sourceIP: String) async throws -> String { html }
}
