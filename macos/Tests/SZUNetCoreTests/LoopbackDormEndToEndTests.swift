import Darwin
import Foundation
import Testing
@testable import SZUNetCore

@Suite("Dorm loopback end-to-end HTTP lifecycle", .serialized)
struct LoopbackDormEndToEndTests {
    @Test("online -> logout -> offline -> automatic recovery -> online over real loopback HTTP")
    func fullLifecycleLogoutAndAutomaticRecovery() async throws {
        let server = try LoopbackDormPortalServer(
            expectedUsername: "synthetic-student",
            expectedPassword: "synthetic-password",
            clientIP: "127.0.0.1",
            initiallyOnline: true
        )
        defer { server.stop() }

        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let broker = MutableCredentialBroker(password: "synthetic-password")
        let controller = try makeController(root: root, port: server.port, broker: broker)

        // 1. Online read-only refresh
        let initial = await controller.refresh()
        #expect(initial.category == .dorm)
        #expect(initial.dorm.lifecycle == "online")
        #expect(initial.onlineDeviceCount == 1)
        #expect(initial.onlineDeviceLimit == 3)
        #expect(initial.lastErrorCode == nil)
        #expect(await broker.readCount == 0)

        // 2. Automatic recovery while online is a no-op with zero credential reads
        let alreadyOnline = await controller.recoverAutomatically()
        #expect(alreadyOnline.outcome == .unchanged)
        #expect(alreadyOnline.errorCode == "SESSION_ONLINE")
        #expect(await broker.readCount == 0)
        #expect(server.loginRequests == 0)

        // 3. Explicit logout transitions both server and snapshot to offline
        let logout = await controller.logout(providerID: .dorm)
        #expect(logout.outcome == .succeeded)
        #expect(logout.sessionState == .offline)
        #expect(!server.isOnline)
        let afterLogout = await controller.currentSnapshot()
        #expect(afterLogout.dorm.lifecycle == "offline")
        #expect(afterLogout.lastErrorCode == nil)

        // 4. Automatic recovery from offline reads credential once and logs in over HTTP
        let recovered = await controller.recoverAutomatically()
        #expect(recovered.outcome == .succeeded)
        #expect(recovered.sessionState == .online)
        #expect(server.isOnline)
        #expect(server.loginRequests == 1)
        #expect(await broker.readCount == 1)
        let afterLogin = await controller.currentSnapshot()
        #expect(afterLogin.dorm.lifecycle == "online")
        #expect(afterLogin.onlineDeviceCount == 1)
        #expect(afterLogin.lastErrorCode == nil)
    }

    @Test("a second portal eviction can recover on the next probe, but repeated evictions stay paced")
    func repeatedEvictionRecovery() async throws {
        let server = try LoopbackDormPortalServer(
            expectedUsername: "synthetic-student", expectedPassword: "synthetic-password",
            clientIP: "127.0.0.1", initiallyOnline: true
        )
        defer { server.stop() }
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let broker = MutableCredentialBroker(password: "synthetic-password")
        let clock = PacingClock()
        let controller = try makeController(
            root: root, port: server.port, broker: broker, clock: { clock.now }
        )
        #expect(await controller.recoverAutomatically().errorCode == "SESSION_ONLINE")
        server.evictClient()
        #expect(await controller.recoverAutomatically().outcome == .succeeded)
        #expect(server.loginRequests == 1)

        // chkstatus reports offline while the device list is unavailable.
        server.evictClient()
        clock.set(29)
        let early = await controller.recoverAutomatically()
        #expect(early.sessionState == .offline)
        #expect(early.onlineDeviceCount == nil)
        #expect(early.errorCode == "PROVIDER_BACKING_OFF")
        #expect(await broker.readCount == 1)
        clock.set(31)
        let second = await controller.recoverAutomatically()
        #expect(second.outcome == .succeeded)
        #expect(second.sessionState == .online)
        #expect(second.accountMatch == .matches)
        #expect(server.isOnline)
        #expect(server.loginRequests == 2)
        #expect(await broker.readCount == 2)
        #expect(await controller.recoverAutomatically().errorCode == "SESSION_ONLINE")

        server.evictClient()
        for seconds in [61.0, 120, 150] {
            clock.set(seconds)
            #expect(await controller.recoverAutomatically().errorCode == "PROVIDER_BACKING_OFF")
        }
        #expect(server.loginRequests == 2)
        #expect(await broker.readCount == 2)
        clock.set(151)
        #expect(await controller.recoverAutomatically().outcome == .succeeded)
        #expect(server.loginRequests == 3)
        #expect(await broker.readCount == 3)
    }

    @Test("priority Mac recovers from six evictions, respects the interval, and stays offline after logout")
    func priorityDormRecovery() async throws {
        let server = try LoopbackDormPortalServer(
            expectedUsername: "synthetic-student", expectedPassword: "synthetic-password",
            clientIP: "127.0.0.1", initiallyOnline: true
        )
        defer { server.stop() }
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let broker = MutableCredentialBroker(password: "synthetic-password")
        let clock = PacingClock()
        let controller = try makeController(
            root: root, port: server.port, broker: broker, clock: { clock.now }, prefersThisMac: { true }
        )
        for index in 0..<6 {
            #expect(await controller.recoverAutomatically().errorCode == "SESSION_ONLINE")
            server.evictClient()
            let next = Double(index * 30)
            if index > 0 {
                clock.set(next - 1)
                #expect(await controller.recoverAutomatically().errorCode == "PROVIDER_BACKING_OFF")
                #expect(await broker.readCount == index)
                #expect(server.loginRequests == index)
            }
            clock.set(next)
            let result = await controller.recoverAutomatically()
            #expect(result.outcome == .succeeded)
            #expect(result.accountMatch == .matches)
            #expect(result.clientIP == "127.0.0.1")
            #expect(server.isOnline)
            #expect(server.loginRequests == index + 1)
        }
        #expect(await controller.logout(providerID: .dorm).outcome == .succeeded)
        clock.set(350)
        #expect(await controller.recoverAutomatically().errorCode == "PROVIDER_DISABLED")
        #expect(!server.isOnline)
        #expect(server.loginRequests == 6)
        #expect(await broker.readCount == 6)
        try await controller.resume()
        #expect(await controller.recoverAutomatically().outcome == .succeeded)
        #expect(server.loginRequests == 7)
    }

    @Test("pausing priority recovery during detection prevents the pending login")
    func pauseDuringDetection() async throws {
        let server = try LoopbackDormPortalServer(
            expectedUsername: "synthetic-student", expectedPassword: "synthetic-password",
            clientIP: "127.0.0.1", initiallyOnline: false
        )
        defer { server.stop() }
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let broker = MutableCredentialBroker(password: "synthetic-password")
        let controller = try makeController(
            root: root, port: server.port, broker: broker, prefersThisMac: { true },
            onDetect: {
                do {
                    try PauseStore(fileURL: root.appendingPathComponent("pause.json"),
                                   lockFileURL: root.appendingPathComponent("pause.lock")).pause()
                } catch {
                    Issue.record(error)
                }
            }
        )
        #expect(await controller.recoverAutomatically().errorCode == "PROVIDER_DISABLED")
        #expect(await broker.readCount == 0)
        #expect(server.loginRequests == 0)
    }

    @Test("stale online session with unavailable direct egress recovers over real loopback HTTP")
    func staleOnlineSessionRecoversAutomatically() async throws {
        let server = try LoopbackDormPortalServer(
            expectedUsername: "synthetic-student",
            expectedPassword: "synthetic-password",
            clientIP: "127.0.0.1",
            initiallyOnline: true,
            omitExactOnlineRecord: true
        )
        defer { server.stop() }

        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let broker = MutableCredentialBroker(password: "synthetic-password")
        let controller = try makeController(
            root: root,
            port: server.port,
            broker: broker,
            directEgressAvailable: false
        )

        let recovered = await controller.recoverAutomatically()
        #expect(recovered.outcome == .succeeded)
        #expect(recovered.sessionState == .online)
        #expect(server.loginRequests == 1)
        #expect(await broker.readCount == 1)
    }

    @Test("bad password trips fatal fuse and clearing safety state allows recovery over HTTP")
    func badPasswordFatalFuseAndRecoveryAfterPasswordChange() async throws {
        let server = try LoopbackDormPortalServer(
            expectedUsername: "synthetic-student",
            expectedPassword: "correct-password",
            clientIP: "127.0.0.1",
            initiallyOnline: false
        )
        defer { server.stop() }

        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let broker = MutableCredentialBroker(password: "wrong-password")
        let controller = try makeController(root: root, port: server.port, broker: broker)

        let first = await controller.recoverAutomatically()
        #expect(first.outcome == .failed)
        #expect(first.errorCode == "AUTH_BAD_PASSWORD")
        #expect(server.loginRequests == 1)
        #expect(await broker.readCount == 1)

        // Second automatic attempt must be blocked by fatal fuse with zero HTTP requests
        let fused = await controller.recoverAutomatically()
        #expect(fused.outcome == .blocked)
        #expect(fused.errorCode == "AUTH_BAD_PASSWORD")
        #expect(server.loginRequests == 1)
        #expect(await broker.readCount == 1)

        // Updating password & clearing safety state unlocks recovery
        await broker.setPassword("correct-password")
        await controller.clearSafetyState(for: .dorm)

        let recovered = await controller.recoverAutomatically()
        #expect(recovered.outcome == .succeeded)
        #expect(recovered.sessionState == .online)
        #expect(server.loginRequests == 2)
        #expect(await broker.readCount == 2)
    }

    @Test("3/3 device occupancy stays informational and offline login proceeds over HTTP")
    func fullDeviceBudgetStaysInformationalOverHTTP() async throws {
        let server = try LoopbackDormPortalServer(
            expectedUsername: "synthetic-student",
            expectedPassword: "synthetic-password",
            clientIP: "127.0.0.1",
            initiallyOnline: false,
            otherDeviceCount: 3
        )
        defer { server.stop() }

        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let broker = MutableCredentialBroker(password: "synthetic-password")
        let controller = try makeController(root: root, port: server.port, broker: broker)

        let recovered = await controller.recoverAutomatically()
        #expect(recovered.outcome == .succeeded)
        #expect(recovered.sessionState == .online)
        #expect(recovered.onlineDeviceCount == 3)
        #expect(recovered.onlineDeviceLimit == 3)
        #expect(server.loginRequests == 1)
        #expect(await broker.readCount == 1)
    }

    @Test("empty ret_code=1 login failure queries /eportal/portal/err_code over real loopback HTTP")
    func emptyLoginErrorQueriesErrCodeEndpoint() async throws {
        let server = try LoopbackDormPortalServer(
            expectedUsername: "synthetic-student",
            expectedPassword: "synthetic-password",
            clientIP: "127.0.0.1",
            initiallyOnline: false,
            emptyRetCodeFailurePrompt: "登录超过人数限制"
        )
        defer { server.stop() }

        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let broker = MutableCredentialBroker(password: "synthetic-password")
        let controller = try makeController(root: root, port: server.port, broker: broker)

        let result = await controller.recoverAutomatically()
        #expect(result.outcome == .failed)
        #expect(result.errorCode == "AUTH_DEVICE_LIMIT")
        #expect(server.loginRequests == 1)
        #expect(server.errCodeRequests == 1)
    }

    private func makeController(
        root: URL,
        port: UInt16,
        broker: MutableCredentialBroker,
        directEgressAvailable: Bool = true,
        clock: @escaping @Sendable () -> Date = { Date() },
        prefersThisMac: @escaping @Sendable () -> Bool = { false },
        onDetect: @escaping @Sendable () -> Void = {}
    ) throws -> CampusProductController {
        var legacy = AppConfiguration.default
        legacy.user.username = "synthetic-student"
        legacy.auth.loginURL = "http://127.0.0.1:\(port)/eportal/portal/login"
        legacy.auth.logoutPageURL = "http://127.0.0.1:\(port)/a79.htm"
        legacy.auth.logoutURL = "http://127.0.0.1:\(port)/eportal/portal/logout"
        legacy.auth.unbindURL = "http://127.0.0.1:\(port)/eportal/portal/mac/unbind"
        legacy.auth.timeoutSeconds = 4
        legacy.network.campusSourceNetworks = ["127.0.0.0/8"]

        let productConfig = CampusProductConfiguration(
            dorm: .init(
                enabled: true,
                accountLabel: "synthetic-student",
                credentialReference: "dorm-ref"
            ),
            teaching: .init(
                enabled: false,
                accountLabel: "",
                credentialReference: "teaching-ref"
            )
        )
        let store = CampusProviderSettingsStore(fileURL: root.appendingPathComponent("providers.json"))
        try store.save(productConfig)
        let pauseStore = PauseStore(
            fileURL: root.appendingPathComponent("pause.json"),
            lockFileURL: root.appendingPathComponent("pause.lock"),
            legacyFileURL: root.appendingPathComponent("legacy-pause"),
            migrationFileURL: root.appendingPathComponent("pause-migrated")
        )
        let logger = AppLogger(fileURL: root.appendingPathComponent("loopback.log"))
        let transport = URLSessionHTTPTransport()
        let client = DrCOMClient(configuration: legacy, transport: transport, logger: logger)
        let provider = DormDrCOMProvider(client: client)
        let coordinator = CampusNetworkCoordinator(
            providers: [provider],
            credentialBroker: broker,
            settings: productConfig.coordinatorSettings,
            clock: clock,
            prefersThisMac: prefersThisMac,
            authenticationLockURL: root.appendingPathComponent("auth.lock")
        )
        return CampusProductController(
            detector: LoopbackDormDetector(onDetect: onDetect),
            coordinator: coordinator,
            settingsStore: store,
            pauseStore: pauseStore,
            configuration: productConfig,
            directEgressProbe: LoopbackDirectEgressProbe(available: directEgressAvailable),
            automaticCredentialAuthorization: { true }
        )
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("szunet-loopback-e2e-\(UUID().uuidString)", isDirectory: true)
    }
}

private struct LoopbackDormDetector: CampusEnvironmentDetecting {
    let onDetect: @Sendable () -> Void

    func detect(
        generation: UInt64,
        configuration: CampusProductConfiguration
    ) async -> CampusDetection {
        onDetect()
        return CampusDetection(
            category: .dorm,
            context: CampusNetworkContext(
                generation: generation,
                sourceInterface: "lo0",
                sourceIP: "127.0.0.1",
                sourceRouteBound: true,
                dormPortalIdentityVerified: true
            )
        )
    }
}

private struct LoopbackDirectEgressProbe: CampusDirectEgressProbing {
    let available: Bool

    func check(context: CampusNetworkContext) async -> CampusDirectEgressResult {
        CampusDirectEgressResult(
            available: available,
            evidenceCode: available ? "CAMPUS_EGRESS_AVAILABLE" : "CAMPUS_EGRESS_UNAVAILABLE"
        )
    }
}

private actor MutableCredentialBroker: CampusCredentialBroker {
    private var password: String
    private(set) var readCount = 0

    init(password: String) {
        self.password = password
    }

    func setPassword(_ newValue: String) {
        password = newValue
    }

    func openCredential(for providerID: CampusProviderID, username: String) async throws -> CredentialHandle? {
        readCount += 1
        return CredentialHandle(password)
    }
}

/// Multi-request POSIX loopback HTTP/1.1 server speaking the Dorm Dr.COM
/// JSONP contract on 127.0.0.1 so real SourceBoundHTTPTransport sockets run
/// end-to-end without touching the real campus gateway.
private final class LoopbackDormPortalServer: @unchecked Sendable {
    private let listenFD: Int32
    private let lock = NSLock()
    private let expectedUsername: String
    private let expectedPassword: String
    private let clientIP: String
    private var online: Bool
    private var listUnavailableWhileOffline = false
    private var omitExactRecord: Bool
    private var otherDevices: Int
    private let emptyRetCodeFailurePrompt: String?
    private var stopped = false
    private var loginCount = 0
    private var errCodeCount = 0
    private var thread: Thread?

    let port: UInt16

    var isOnline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return online
    }

    func evictClient() {
        lock.lock()
        defer { lock.unlock() }
        online = false
        listUnavailableWhileOffline = true
    }

    var loginRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return loginCount
    }

    var errCodeRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return errCodeCount
    }

    init(
        expectedUsername: String,
        expectedPassword: String,
        clientIP: String,
        initiallyOnline: Bool,
        omitExactOnlineRecord: Bool = false,
        otherDeviceCount: Int = 0,
        emptyRetCodeFailurePrompt: String? = nil
    ) throws {
        self.expectedUsername = expectedUsername
        self.expectedPassword = expectedPassword
        self.clientIP = clientIP
        self.online = initiallyOnline
        self.omitExactRecord = omitExactOnlineRecord
        self.otherDevices = otherDeviceCount
        self.emptyRetCodeFailurePrompt = emptyRetCodeFailurePrompt

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        guard inet_pton(AF_INET, "127.0.0.1", &address.sin_addr) == 1 else {
            Darwin.close(fd)
            throw POSIXError(.EINVAL)
        }
        let bindRC = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &bound, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        let worker = Thread { [weak self] in
            self?.acceptLoop()
        }
        self.thread = worker
        worker.start()
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func acceptLoop() {
        while !isStopped() {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 100)
            if ready <= 0 { continue }
            var peer = sockaddr_in()
            var peerLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &peerLength)
                }
            }
            guard clientFD >= 0 else { continue }
            handleClient(clientFD)
            Darwin.close(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.recv(fd, &buffer, buffer.count, 0)
        guard count > 0 else { return }
        let raw = String(decoding: buffer[0..<count], as: UTF8.self)
        guard let firstLine = raw.split(separator: "\r\n", maxSplits: 1).first else { return }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let target = String(parts[1])
        let components = URLComponents(string: "http://127.0.0.1\(target)")
        let path = components?.path ?? "/"
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        let body = route(path: path, query: query)
        let response =
            "HTTP/1.1 200 OK\r\n"
            + "Content-Type: text/plain; charset=utf-8\r\n"
            + "Content-Length: \(body.utf8.count)\r\n"
            + "Connection: close\r\n\r\n"
            + body
        response.withCString { pointer in
            var sent = 0
            let total = response.utf8.count
            while sent < total {
                let n = Darwin.send(fd, pointer.advanced(by: sent), total - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func route(path: String, query: [String: String]) -> String {
        lock.lock()
        defer { lock.unlock() }

        let cb = query["callback"] ?? "dr1003"
        if path.hasSuffix("/a79.htm") {
            return #"v46ip="\#(clientIP)";vlanid="0";ss4="000000000000";"#
        }
        if path.hasSuffix("/drcom/chkstatus") {
            let result = online ? 1 : 0
            let uid = online ? expectedUsername : ""
            return #"\#(cb)({"result":\#(result),"uid":"\#(uid)","v46ip":"\#(clientIP)","ss4":"000000000000"});"#
        }
        if path.hasSuffix("/eportal/portal/online_list") {
            if !online && listUnavailableWhileOffline {
                return #"\#(cb)({"result":0});"#
            }
            var rows: [String] = []
            if online && !omitExactRecord {
                rows.append(
                    #"{"user_account":"\#(expectedUsername)","online_ip":"\#(clientIP)","online_mac":"aabbccddeeff"}"#
                )
            }
            for idx in 0..<otherDevices {
                rows.append(
                    #"{"user_account":"\#(expectedUsername)","online_ip":"198.51.100.\#(10 + idx)","online_mac":"11223344550\#(idx)"}"#
                )
            }
            return #"\#(cb)({"result":1,"list":[\#(rows.joined(separator: ","))]});"#
        }
        if path.hasSuffix("/eportal/portal/login") {
            loginCount += 1
            if emptyRetCodeFailurePrompt != nil {
                return #"\#(cb)({"result":0,"ret_code":1,"msg":""});"#
            }
            let password = query["user_password"] ?? ""
            if password != expectedPassword {
                return #"\#(cb)({"result":0,"ret_code":1,"msg":"userid error2"});"#
            }
            online = true
            omitExactRecord = false
            if otherDevices >= 3 { otherDevices = 2 }
            return #"\#(cb)({"result":1,"msg":"认证成功"});"#
        }
        if path.hasSuffix("/eportal/portal/err_code") {
            errCodeCount += 1
            let prompt = emptyRetCodeFailurePrompt ?? "AC认证失败"
            return #"\#(cb)({"result":1,"error_prompt_zh":"\#(prompt)"});"#
        }
        if path.hasSuffix("/eportal/portal/mac/unbind") {
            return #"\#(cb)({"result":1,"msg":"unbind ok"});"#
        }
        if path.hasSuffix("/eportal/portal/logout") {
            online = false
            omitExactRecord = false
            return #"\#(cb)({"result":1,"msg":"注销成功"});"#
        }
        return #"\#(cb)({"result":0,"msg":"unknown"});"#
    }
}
