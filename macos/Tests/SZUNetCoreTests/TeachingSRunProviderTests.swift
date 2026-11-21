import Foundation
import Testing
@testable import SZUNetCore

@Suite("Teaching SRun provider", .serialized)
struct TeachingSRunProviderTests {
    @Test("probe is offline-only and derives dynamic portal configuration")
    func verifiedProbeUsesNoTransport() async throws {
        let transport = QueueSRunTransport([])
        let provider = TeachingSRunProvider(transport: transport)
        let probe = await provider.probeEnvironment(try context())

        #expect(probe.isVerified)
        #expect(probe.acid == "5")
        #expect(await transport.requests().isEmpty)
    }

    @Test("login ACK requires matching online status confirmation")
    func loginRequiresPostAckConfirmation() async throws {
        let transport = QueueSRunTransport([
            try fixtureData("challenge_success.jsonp"),
            try fixtureData("login_success.jsonp"),
            try fixtureData("status_online.jsonp"),
        ])
        let callbacks = CallbackSequence(["_szu_cb_7f31", "_szu_cb_d911", "_szu_cb_9001"])
        let provider = TeachingSRunProvider(
            transport: transport,
            callbackFactory: { callbacks.next() },
            clockMilliseconds: { 1 }
        )
        let context = try context()
        let probe = await provider.probeEnvironment(context)
        let result = await provider.login(
            context,
            probe: probe,
            username: "student-REDACTED@hlw",
            credential: CredentialHandle("synthetic-only")
        )
        let requests = await transport.requests()

        #expect(result.outcome == .succeeded)
        #expect(requests.map(\.path) == [
            "/cgi-bin/get_challenge", "/cgi-bin/srun_portal", "/cgi-bin/rad_user_info",
        ])
        #expect(requests.allSatisfy { $0.sourceIP == "198.51.100.27" })
        #expect(requests[1].query["ac_id"] == "5")
        #expect(requests[1].query["enc_ver"] == "srun_bx1")
        #expect(requests[1].query["password"]?.hasPrefix("{MD5}") == true)
        #expect(requests[1].query["info"]?.hasPrefix("{SRBX1}") == true)
    }

    @Test("portal suffix is consistent across challenge, login checksum, and online confirmation")
    func loginUsesDiscoveredDomainSuffix() async throws {
        for account in ["student-REDACTED", "student-REDACTED@hlw"] {
            let transport = QueueSRunTransport([
                try fixtureData("challenge_success.jsonp"),
                try fixtureData("login_success.jsonp"),
                try fixtureData("status_online.jsonp"),
            ])
            let callbacks = CallbackSequence(["_szu_cb_7f31", "_szu_cb_d911", "_szu_cb_9001"])
            let provider = TeachingSRunProvider(
                transport: transport,
                callbackFactory: { callbacks.next() },
                clockMilliseconds: { 1 }
            )
            let context = try context(domainSelectHTML: """
                <select id="domain"><option value="@hlw">internet</option>
                <option value="@xyw">internal</option></select>
                """)
            let probe = await provider.probeEnvironment(context)
            let result = await provider.login(
                context,
                probe: probe,
                username: account,
                credential: CredentialHandle("synthetic-only")
            )
            let requests = await transport.requests()
            let expectedUsername = account.contains("@") ? account : account + "@hlw"
            let expectedFields = SRunCrypto.deriveLoginFields(
                username: expectedUsername,
                password: "synthetic-only",
                clientIP: probe.clientIP,
                acid: probe.acid,
                challenge: "0123456789abcdef0123456789abcdef"
            )

            #expect(result.outcome == .succeeded)
            #expect(result.accountMatch == .matches)
            #expect(requests[0].query["username"] == expectedUsername)
            #expect(requests[1].query["username"] == expectedUsername)
            #expect(requests[1].query["info"] == expectedFields.infoField)
            #expect(requests[1].query["chksum"] == expectedFields.checksum)
        }
    }

    @Test("standalone status compares against the portal-suffixed username")
    func statusUsesDiscoveredDomainSuffix() async throws {
        let transport = QueueSRunTransport([try fixtureData("status_online.jsonp")])
        let provider = TeachingSRunProvider(
            transport: transport,
            callbackFactory: { "_szu_cb_9001" }
        )
        let context = try context(domainSelectHTML: "<select name='domain'><option value='@hlw'>internet</option></select>")
        let probe = await provider.probeEnvironment(context)

        let status = await provider.sessionStatus(context, probe: probe, username: "student-REDACTED")

        #expect(status.state == .online)
        #expect(status.accountMatch == .matches)
        #expect(await transport.requests().first?.query["ip"] == probe.clientIP)
    }

    @Test("online status joins the portal's separate account and domain fields")
    func statusJoinsPortalAccountAndDomain() async throws {
        let body = Data(#"_szu_cb_9001({"error":"ok","user_name":"student-REDACTED","domain":"hlw","online_ip":"198.51.100.27"});"#.utf8)
        let provider = TeachingSRunProvider(
            transport: QueueSRunTransport([body]),
            callbackFactory: { "_szu_cb_9001" }
        )
        let context = try context(domainSelectHTML: "<select id='domain'><option value='@hlw'>internet</option></select>")
        let probe = await provider.probeEnvironment(context)

        let status = await provider.sessionStatus(context, probe: probe, username: "student-REDACTED")

        #expect(status.state == .online)
        #expect(status.accountMatch == .matches)
    }

    @Test("the portal's bare account without domain confirms only the queried local IP")
    func statusMatchesBareAccountAtLocalIP() async throws {
        for (onlineIP, expectedMatch) in [
            ("198.51.100.27", AccountMatch.matches),
            ("198.51.100.28", AccountMatch.differs),
        ] {
            let body = Data("_szu_cb_9001({\"error\":\"ok\",\"user_name\":\"student-REDACTED\",\"online_ip\":\"\(onlineIP)\"});".utf8)
            let provider = TeachingSRunProvider(
                transport: QueueSRunTransport([body]),
                callbackFactory: { "_szu_cb_9001" }
            )
            let context = try context(domainSelectHTML: "<select id='domain'><option value='@hlw'>internet</option></select>")
            let probe = await provider.probeEnvironment(context)

            let status = await provider.sessionStatus(context, probe: probe, username: "student-REDACTED")

            #expect(status.state == .online)
            #expect(status.accountMatch == expectedMatch)
        }
    }

    @Test("conflicting or malformed portal domains cannot confirm another account")
    func statusRejectsUnverifiedPortalAccount() async throws {
        for domain in ["xyw", "@hlw@other"] {
            let body = Data("_szu_cb_9001({\"error\":\"ok\",\"user_name\":\"student-REDACTED\",\"domain\":\"\(domain)\",\"online_ip\":\"198.51.100.27\"});".utf8)
            let provider = TeachingSRunProvider(
                transport: QueueSRunTransport([body]),
                callbackFactory: { "_szu_cb_9001" }
            )
            let context = try context(domainSelectHTML: "<select id='domain'><option value='@hlw'>internet</option></select>")
            let probe = await provider.probeEnvironment(context)

            let status = await provider.sessionStatus(context, probe: probe, username: "student-REDACTED")

            #expect(status.state == .online)
            #expect(status.accountMatch == .differs)
        }
    }

    @Test("already-online ACK queries status and does not repeat login")
    func alreadyOnlineIsConfirmed() async throws {
        let transport = QueueSRunTransport([
            try fixtureData("challenge_success.jsonp"),
            try fixtureData("already_online.jsonp"),
            try fixtureData("status_online.jsonp"),
        ])
        let callbacks = CallbackSequence(["_szu_cb_7f31", "_szu_cb_221a", "_szu_cb_9001"])
        let provider = TeachingSRunProvider(
            transport: transport,
            callbackFactory: { callbacks.next() }
        )
        let context = try context()
        let probe = await provider.probeEnvironment(context)
        let result = await provider.login(
            context,
            probe: probe,
            username: "student-REDACTED@hlw",
            credential: CredentialHandle("synthetic-only")
        )

        #expect(result.outcome == .unchanged)
        #expect(await transport.requests().filter { $0.path == "/cgi-bin/srun_portal" }.count == 1)
    }

    @Test("verified Teaching logout sends one request and requires confirmed offline status")
    func logoutRequiresConfirmedOfflineStatus() async throws {
        let transport = QueueSRunTransport([
            Data(#"_szu_cb_9001({"error":"ok","user_name":"student-REDACTED","online_ip":"198.51.100.27"});"#.utf8),
            Data(#"_szu_cb_logout({"res":"ok"});"#.utf8),
            try fixtureData("status_offline.jsonp"),
        ])
        let callbacks = CallbackSequence(["_szu_cb_9001", "_szu_cb_logout", "_szu_cb_9002"])
        let provider = TeachingSRunProvider(
            transport: transport,
            callbackFactory: { callbacks.next() }
        )
        let context = try context()
        let probe = await provider.probeEnvironment(context)

        let result = await provider.logout(context, probe: probe, username: "student-REDACTED@hlw")
        let requests = await transport.requests()

        #expect(result.outcome == .succeeded)
        #expect(result.sessionState == .offline)
        #expect(requests.map(\.path) == [
            "/cgi-bin/rad_user_info", "/cgi-bin/srun_portal", "/cgi-bin/rad_user_info",
        ])
        #expect(requests[1].query["action"] == "logout")
        #expect(requests[1].query["username"] == "student-REDACTED")
        #expect(requests[1].query["ip"] == probe.clientIP)
        #expect(requests[1].query["ac_id"] == probe.acid)
        #expect(requests.allSatisfy { $0.sourceIP == probe.sourceIP })
    }

    @Test("Teaching logout refuses a different online account before any logout request")
    func logoutRejectsDifferentAccount() async throws {
        let body = Data(#"_szu_cb_9001({"error":"ok","user_name":"other-account","domain":"hlw","online_ip":"198.51.100.27"});"#.utf8)
        let transport = QueueSRunTransport([body])
        let provider = TeachingSRunProvider(transport: transport, callbackFactory: { "_szu_cb_9001" })
        let context = try context()
        let probe = await provider.probeEnvironment(context)

        let result = await provider.logout(context, probe: probe, username: "student-REDACTED@hlw")

        #expect(result.outcome == .blocked)
        #expect(result.errorCode == "SESSION_ACCOUNT_UNVERIFIED")
        #expect(await transport.requests().map(\.path) == ["/cgi-bin/rad_user_info"])
    }

    @Test("Teaching logout never reports success while the portal still reports online")
    func logoutRejectsStillOnline() async throws {
        let transport = QueueSRunTransport([
            try fixtureData("status_online.jsonp"),
            Data(#"_szu_cb_logout({"res":"ok"});"#.utf8),
            try fixtureData("status_online.jsonp"),
        ])
        let callbacks = CallbackSequence(["_szu_cb_9001", "_szu_cb_logout", "_szu_cb_9001"])
        let provider = TeachingSRunProvider(transport: transport, callbackFactory: { callbacks.next() })
        let context = try context()
        let probe = await provider.probeEnvironment(context)

        let result = await provider.logout(context, probe: probe, username: "student-REDACTED@hlw")

        #expect(result.outcome == .failed)
        #expect(result.errorCode == "SESSION_ONLINE")
    }

    @Test("unknown Teaching status never sends a logout request")
    func unknownStatusNeverLogsOut() async throws {
        let transport = QueueSRunTransport([Data(#"_szu_cb_unknown({"error":"mystery"});"#.utf8)])
        let provider = TeachingSRunProvider(
            transport: transport,
            callbackFactory: { "_szu_cb_unknown" }
        )
        let context = try context()
        let probe = await provider.probeEnvironment(context)
        let logout = await provider.logout(context, probe: probe, username: "synthetic")

        #expect(logout.outcome == .blocked)
        #expect(logout.errorCode == "SESSION_UNKNOWN")
        #expect(await transport.requests().map(\.path) == ["/cgi-bin/rad_user_info"])
    }

    private func context(domainSelectHTML: String = "") throws -> CampusNetworkContext {
        CampusNetworkContext(
            generation: 0,
            portalURL: try #require(URL(string: "https://net.szu.edu.cn/srun_portal_pc")),
            portalHTML: try String(contentsOf: fixtureURL("portal_acid_5_sanitized.html"), encoding: .utf8)
                + domainSelectHTML,
            sourceInterface: "fixture0",
            sourceIP: "198.51.100.27",
            sourceRouteBound: true,
            teachingPortalIdentityVerified: true
        )
    }

    private func fixtureData(_ name: String) throws -> Data { try Data(contentsOf: fixtureURL(name)) }

    private func fixtureURL(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("protocol-spec/fixtures/\(name)")
    }
}

private struct SRunRecordedRequest: Equatable, Sendable {
    let path: String
    let query: [String: String]
    let sourceIP: String
}

private actor QueueSRunTransport: SRunTransporting {
    private var responses: [Data]
    private var recorded: [SRunRecordedRequest] = []

    init(_ responses: [Data]) {
        self.responses = responses
    }

    func get(
        path: String,
        query: [String: String],
        baseURL: URL,
        sourceIP: String,
        timeout: TimeInterval
    ) async throws -> SRunTransportResponse {
        recorded.append(SRunRecordedRequest(path: path, query: query, sourceIP: sourceIP))
        guard !responses.isEmpty else { throw SZUNetError.network("fixture_exhausted") }
        return SRunTransportResponse(
            statusCode: 200,
            body: responses.removeFirst(),
            finalURL: baseURL
        )
    }

    func requests() -> [SRunRecordedRequest] { recorded }
}

private final class CallbackSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String]

    init(_ values: [String]) { self.values = values }

    func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        return values.isEmpty ? "_szu_cb_exhausted" : values.removeFirst()
    }
}
