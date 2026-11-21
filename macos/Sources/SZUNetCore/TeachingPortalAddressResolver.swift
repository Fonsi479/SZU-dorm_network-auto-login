import CoreWLAN
import Darwin
import Foundation

struct TeachingPortalEndpoint: Equatable {
    let ipv4Address: String
    let wifiSourceIPv4: String
}

/// Resolves only the SZU teaching portal through the active Wi-Fi interface's
/// DHCP DNS configuration. Other hostnames stay on their existing system path.
struct TeachingPortalAddressResolver {
    typealias CommandRunner = (_ executable: URL, _ arguments: [String], _ timeout: TimeInterval) throws -> String

    static let portalHost = "net.szu.edu.cn"
    static let ipconfigURL = URL(fileURLWithPath: "/usr/sbin/ipconfig")
    static let digURL = URL(fileURLWithPath: "/usr/bin/dig")
    static let maximumResolutionDuration: TimeInterval = 4

    private let interfaceNameProvider: () -> String?
    private let commandRunner: CommandRunner

    init(
        interfaceNameProvider: @escaping () -> String? = TeachingPortalAddressResolver.currentWiFiInterfaceName,
        commandRunner: @escaping CommandRunner = TeachingPortalAddressResolver.runProcess
    ) {
        self.interfaceNameProvider = interfaceNameProvider
        self.commandRunner = commandRunner
    }

    func resolveIfApplicable(host: String, timeout: TimeInterval) throws -> TeachingPortalEndpoint? {
        guard Self.isTeachingPortalHost(host) else { return nil }

        let duration = min(max(timeout, 0.1), Self.maximumResolutionDuration)
        let deadline = ProcessInfo.processInfo.systemUptime + duration
        guard let interfaceName = interfaceNameProvider()?.trimmingCharacters(in: .whitespacesAndNewlines),
              Self.isSafeInterfaceName(interfaceName) else {
            throw TeachingPortalAddressResolutionError.wifiInterfaceUnavailable
        }

        let sourceOutput = try run(
            Self.ipconfigURL,
            ["getifaddr", interfaceName],
            before: deadline
        )
        guard let sourceAddress = Self.firstUsableIPv4(in: sourceOutput) else {
            throw TeachingPortalAddressResolutionError.wifiAddressUnavailable
        }

        let dnsOutput = try run(
            Self.ipconfigURL,
            ["getoption", interfaceName, "domain_name_server"],
            before: deadline
        )
        let nameServers = Self.usableIPv4Addresses(in: dnsOutput)
        guard !nameServers.isEmpty else {
            throw TeachingPortalAddressResolutionError.dhcpDNSUnavailable
        }

        for nameServer in nameServers {
            do {
                let output = try run(
                    Self.digURL,
                    [
                        "-b", sourceAddress,
                        "@\(nameServer)",
                        Self.portalHost,
                        "A",
                        "+time=1",
                        "+tries=1",
                        "+short",
                    ],
                    before: deadline
                )
                if let address = Self.firstUsableIPv4(in: output) {
                    return TeachingPortalEndpoint(
                        ipv4Address: address,
                        wifiSourceIPv4: sourceAddress
                    )
                }
            } catch {
                continue
            }
        }

        throw TeachingPortalAddressResolutionError.portalAddressUnavailable
    }

    static func isTeachingPortalHost(_ host: String) -> Bool {
        host.caseInsensitiveCompare(portalHost) == .orderedSame
    }

    static func isUsableIPv4(_ value: String) -> Bool {
        var address = in_addr()
        guard value.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return false }
        let numericAddress = UInt32(bigEndian: address.s_addr)
        let firstOctet = UInt8((numericAddress >> 24) & 0xff)
        let secondOctet = UInt8((numericAddress >> 16) & 0xff)

        guard firstOctet != 0,
              firstOctet != 127,
              firstOctet < 224,
              !(firstOctet == 169 && secondOctet == 254),
              !(firstOctet == 198 && (18...19).contains(secondOctet)),
              numericAddress != UInt32.max else {
            return false
        }
        return true
    }

    static func usableIPv4Addresses(in output: String) -> [String] {
        var seen = Set<String>()
        return output
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { isUsableIPv4($0) && seen.insert($0).inserted }
    }

    private static func firstUsableIPv4(in output: String) -> String? {
        usableIPv4Addresses(in: output).first
    }

    private static func isSafeInterfaceName(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
                .contains($0)
        }
    }

    private func run(_ executable: URL, _ arguments: [String], before deadline: TimeInterval) throws -> String {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw TeachingPortalAddressResolutionError.timedOut }
        do {
            return try commandRunner(executable, arguments, remaining)
        } catch let error as TeachingPortalAddressResolutionError {
            throw error
        } catch {
            throw TeachingPortalAddressResolutionError.commandFailed
        }
    }

    private static func currentWiFiInterfaceName() -> String? {
        CWWiFiClient.shared().interface()?.interfaceName
    }

    /// Runs a fixed executable without a shell, discards stderr, caps output,
    /// and returns by deadline without waiting for a child after termination.
    static func runProcess(executable: URL, arguments: [String], timeout: TimeInterval) throws -> String {
        guard timeout > 0 else { throw TeachingPortalAddressResolutionError.timedOut }

        let process = Process()
        let outputPipe = Pipe()
        let outputHandle = outputPipe.fileHandleForReading
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice

        let termination = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in termination.signal() }
        do {
            try process.run()
        } catch {
            outputHandle.closeFile()
            outputPipe.fileHandleForWriting.closeFile()
            throw TeachingPortalAddressResolutionError.commandFailed
        }
        outputPipe.fileHandleForWriting.closeFile()

        var childExited = false
        var outputHandleClosed = false
        defer {
            if !childExited, process.isRunning { process.terminate() }
            if !outputHandleClosed { outputHandle.closeFile() }
        }

        let descriptor = outputHandle.fileDescriptor
        let oldFlags = fcntl(descriptor, F_GETFL, 0)
        guard oldFlags >= 0, fcntl(descriptor, F_SETFL, oldFlags | O_NONBLOCK) == 0 else {
            throw TeachingPortalAddressResolutionError.commandFailed
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var output = Data()
        let maximumOutputBytes = 4_096

        while !childExited {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                throw TeachingPortalAddressResolutionError.timedOut
            }

            var readiness = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let waitMilliseconds = Int32(min(25, max(1, remaining * 1_000)))
            let pollResult = Darwin.poll(&readiness, 1, waitMilliseconds)
            if pollResult < 0, errno != EINTR {
                throw TeachingPortalAddressResolutionError.commandFailed
            }

            try Self.drainAvailableOutput(
                descriptor: descriptor,
                into: &output,
                maximumBytes: maximumOutputBytes
            )
            if output.count > maximumOutputBytes {
                throw TeachingPortalAddressResolutionError.outputTooLarge
            }

            childExited = termination.wait(timeout: .now()) == .success
        }

        try Self.drainAvailableOutput(
            descriptor: descriptor,
            into: &output,
            maximumBytes: maximumOutputBytes
        )
        outputHandle.closeFile()
        outputHandleClosed = true

        guard process.terminationStatus == 0 else {
            throw TeachingPortalAddressResolutionError.commandFailed
        }
        guard output.count <= maximumOutputBytes else {
            throw TeachingPortalAddressResolutionError.outputTooLarge
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func drainAvailableOutput(
        descriptor: Int32,
        into output: inout Data,
        maximumBytes: Int
    ) throws {
        var buffer = [UInt8](repeating: 0, count: 512)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { bufferPointer in
                Darwin.read(descriptor, bufferPointer.baseAddress, bufferPointer.count)
            }
            if bytesRead > 0 {
                output.append(contentsOf: buffer.prefix(bytesRead))
                guard output.count <= maximumBytes else {
                    throw TeachingPortalAddressResolutionError.outputTooLarge
                }
            } else if bytesRead == 0 {
                return
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                return
            } else {
                throw TeachingPortalAddressResolutionError.commandFailed
            }
        }
    }
}

enum TeachingPortalAddressResolutionError: Error, LocalizedError, Equatable {
    case wifiInterfaceUnavailable
    case wifiAddressUnavailable
    case dhcpDNSUnavailable
    case portalAddressUnavailable
    case timedOut
    case commandFailed
    case outputTooLarge

    var errorDescription: String? {
        switch self {
        case .wifiInterfaceUnavailable: "当前 Wi-Fi 接口不可用。"
        case .wifiAddressUnavailable: "当前 Wi-Fi 地址不可用。"
        case .dhcpDNSUnavailable: "当前 Wi-Fi 的 DHCP DNS 不可用。"
        case .portalAddressUnavailable: "教学区门户的 DHCP DNS 解析失败。"
        case .timedOut: "教学区门户地址解析超时。"
        case .commandFailed: "教学区门户地址解析失败。"
        case .outputTooLarge: "教学区门户地址解析输出无效。"
        }
    }
}
