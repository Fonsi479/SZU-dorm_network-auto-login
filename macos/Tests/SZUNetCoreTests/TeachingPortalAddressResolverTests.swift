import Foundation
import Testing
@testable import SZUNetCore

@Suite("Teaching portal address resolution")
struct TeachingPortalAddressResolverTests {
    @Test("only the exact portal hostname consults current Wi-Fi DHCP DNS")
    func exactHostAndNoWorkForOtherHosts() throws {
        var interfaceLookups = 0
        var commandCalls = 0
        let resolver = TeachingPortalAddressResolver(
            interfaceNameProvider: {
                interfaceLookups += 1
                return "en0"
            },
            commandRunner: { _, _, _ in
                commandCalls += 1
                return ""
            }
        )

        #expect(try resolver.resolveIfApplicable(host: "api.net.szu.edu.cn", timeout: 1) == nil)
        #expect(try resolver.resolveIfApplicable(host: "net.szu.edu.cn.example", timeout: 1) == nil)
        #expect(try resolver.resolveIfApplicable(host: "example.edu.cn", timeout: 1) == nil)
        #expect(interfaceLookups == 0)
        #expect(commandCalls == 0)
    }

    @Test("uses each DHCP DNS bound to the current Wi-Fi address until one returns a valid answer")
    func resolvesThroughDHCPDNSAndKeepsTLSHost() throws {
        let recorder = ResolverCommandRecorder { executable, arguments in
            switch (executable.lastPathComponent, arguments.first) {
            case ("ipconfig", "getifaddr"):
                return "192.0.2.44\n"
            case ("ipconfig", "getoption"):
                return "192.0.2.1 192.0.2.2\n"
            case ("dig", "-b"):
                if arguments.contains("@192.0.2.1") {
                    throw TeachingPortalAddressResolutionError.commandFailed
                }
                return "198.18.0.54\n172.31.63.36\n"
            default:
                throw TeachingPortalAddressResolutionError.commandFailed
            }
        }
        let resolver = TeachingPortalAddressResolver(
            interfaceNameProvider: { "en0" },
            commandRunner: recorder.run
        )

        let endpoint = try #require(
            try resolver.resolveIfApplicable(host: "net.szu.edu.cn", timeout: 2)
        )
        #expect(endpoint.ipv4Address == "172.31.63.36")
        #expect(endpoint.wifiSourceIPv4 == "192.0.2.44")

        let digCalls = recorder.calls.filter { $0.executable.lastPathComponent == "dig" }
        #expect(digCalls.count == 2)
        #expect(digCalls[0].arguments.starts(with: ["-b", "192.0.2.44", "@192.0.2.1", "net.szu.edu.cn", "A"]))
        #expect(digCalls[1].arguments.starts(with: ["-b", "192.0.2.44", "@192.0.2.2", "net.szu.edu.cn", "A"]))
        #expect(digCalls.allSatisfy { $0.timeout > 0 })
    }

    @Test("rejects fake, invalid, special, and non-IPv4 answers")
    func rejectsUnusableAddresses() {
        for address in [
            "198.18.0.54",
            "198.19.255.1",
            "2001:db8::1",
            "0.0.0.0",
            "127.0.0.1",
            "169.254.1.2",
            "224.0.0.1",
            "255.255.255.255",
            "not-an-address",
        ] {
            #expect(!TeachingPortalAddressResolver.isUsableIPv4(address))
        }
        #expect(TeachingPortalAddressResolver.isUsableIPv4("172.31.63.36"))
    }

    @Test("fails closed when DHCP DNS returns no usable portal IPv4")
    func invalidDNSAnswerFailsClosed() throws {
        let resolver = TeachingPortalAddressResolver(
            interfaceNameProvider: { "en0" },
            commandRunner: { executable, arguments, _ in
                switch (executable.lastPathComponent, arguments.first) {
                case ("ipconfig", "getifaddr"): "192.0.2.44"
                case ("ipconfig", "getoption"): "192.0.2.1"
                case ("dig", "-b"): "198.18.0.54\n2001:db8::1\n"
                default: throw TeachingPortalAddressResolutionError.commandFailed
                }
            }
        )

        #expect(throws: TeachingPortalAddressResolutionError.portalAddressUnavailable) {
            try resolver.resolveIfApplicable(host: "net.szu.edu.cn", timeout: 2)
        }
    }

    @Test("command failure and timeout remain bounded")
    func processFailureAndTimeoutAreBounded() throws {
        #expect(throws: TeachingPortalAddressResolutionError.commandFailed) {
            try TeachingPortalAddressResolver.runProcess(
                executable: URL(fileURLWithPath: "/usr/bin/false"),
                arguments: [],
                timeout: 1
            )
        }

        let start = ProcessInfo.processInfo.systemUptime
        #expect(throws: TeachingPortalAddressResolutionError.timedOut) {
            try TeachingPortalAddressResolver.runProcess(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeout: 0.05
            )
        }
        #expect(ProcessInfo.processInfo.systemUptime - start < 1)

        let noisyStart = ProcessInfo.processInfo.systemUptime
        #expect(throws: TeachingPortalAddressResolutionError.outputTooLarge) {
            try TeachingPortalAddressResolver.runProcess(
                executable: URL(fileURLWithPath: "/usr/bin/yes"),
                arguments: [],
                timeout: 1
            )
        }
        #expect(ProcessInfo.processInfo.systemUptime - noisyStart < 1)
    }

    @Test("portal TLS identity and HTTP Host retain the original URL hostname")
    func portalRequestPreservesOriginalHostname() throws {
        let host = "net.szu.edu.cn"
        let request = URLRequest(url: try #require(URL(string: "https://\(host)/srun_portal_pc")))
        let data = try SourceBoundHTTPTransport.makeWireRequest(
            request,
            host: host,
            port: 443,
            scheme: "https"
        )

        #expect(String(decoding: data, as: UTF8.self).contains("Host: \(host)\r\n"))
        #expect(SourceBoundHTTPTransport.tlsIdentityHost(
            originalHost: host,
            teachingPortalResolved: true
        ) == host)
        #expect(SourceBoundHTTPTransport.tlsIdentityHost(
            originalHost: host,
            teachingPortalResolved: false
        ) == nil)
    }

    @Test("source-bound portal request fails before connecting when its source is not current Wi-Fi")
    func mismatchedSourceFailsBeforeConnection() async throws {
        let resolver = TeachingPortalAddressResolver(
            interfaceNameProvider: { "en0" },
            commandRunner: { executable, arguments, _ in
                switch (executable.lastPathComponent, arguments.first) {
                case ("ipconfig", "getifaddr"): "192.0.2.44"
                case ("ipconfig", "getoption"): "192.0.2.1"
                case ("dig", "-b"): "172.31.63.36"
                default: throw TeachingPortalAddressResolutionError.commandFailed
                }
            }
        )
        let transport = SourceBoundHTTPTransport(teachingPortalAddressResolver: resolver)
        let request = URLRequest(url: try #require(URL(string: "https://net.szu.edu.cn/srun_portal_pc")))

        do {
            _ = try await transport.execute(request, sourceIP: "192.0.2.99", timeout: 1)
            Issue.record("transport accepted a source address outside the current Wi-Fi interface")
        } catch {
            #expect(error.localizedDescription.contains("当前 Wi-Fi 地址"))
        }
    }
}

private final class ResolverCommandRecorder {
    struct Call {
        var executable: URL
        var arguments: [String]
        var timeout: TimeInterval
    }

    typealias Handler = (_ executable: URL, _ arguments: [String]) throws -> String
    private let handler: Handler
    private(set) var calls: [Call] = []

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> String {
        calls.append(Call(executable: executable, arguments: arguments, timeout: timeout))
        return try handler(executable, arguments)
    }
}
