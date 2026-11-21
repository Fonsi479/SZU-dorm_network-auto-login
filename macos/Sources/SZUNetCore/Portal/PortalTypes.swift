import Foundation

enum PortalSessionState: String {
    case online
    case offline
    case unknown
}

struct PortalRuntimeSettings {
    var unbindMAC = false
    var registerMode = 0
    var ispUnbindSuffix = false
    var acLogout = 0
    var checkOnlineMethod = 0
    var loginMethod = 1

    var usesPortalLogout: Bool {
        DormRust.call("runtime", ["value": wire])["uses_portal_logout"] as? Bool == true
    }

    var wire: [String: Any] {
        ["data": [
            "un_bind_mac": unbindMAC ? 1 : 0,
            "register_mode": registerMode,
            "isp_unbind_suffix": ispUnbindSuffix ? 1 : 0,
            "ac_logout": acLogout,
            "check_online_method": checkOnlineMethod,
            "login_method": loginMethod
        ]]
    }
}

struct PortalPageContext {
    var url: URL?
    var text = ""
    var declaredLogoutURL: URL?
}

struct PortalSessionFact {
    let wire: [String: Any]

    var state: PortalSessionState { PortalSessionState(rawValue: wire["state"] as? String ?? "") ?? .unknown }
    var account: String { wire["account"] as? String ?? "" }
    var ip: String { wire["ip"] as? String ?? "" }
    var mac: String { wire["mac"] as? String ?? "" }
    var vlan: String { wire["vlan"] as? String ?? "0" }
    var acIP: String { wire["wlan_ac_ip"] as? String ?? "" }

    var exactOnlineRecordPresent: Bool? { wire["exact_online_record_present"] as? Bool }
    var onlineDeviceCount: Int? { wire["online_device_count"] as? Int }
    var onlineDeviceLimit: Int? { wire["online_device_limit"] as? Int }

    func arguments(username: String, sourceIP: String, accountPrefix: String) -> [String: Any] {
        ["fact": wire, "username": username, "source_ip": sourceIP, "prefix": accountPrefix]
    }

    func matches(username: String, sourceIP: String, accountPrefix: String) -> Bool {
        DormRust.call("matches", arguments(
            username: username, sourceIP: sourceIP, accountPrefix: accountPrefix
        ))["value"] as? Bool == true
    }
}

struct PortalSessionSnapshot {
    var fact: PortalSessionFact
    var runtime: PortalRuntimeSettings
    var page: PortalPageContext

    func terminal(jsVersion: String) -> PortalTerminalParameters {
        PortalTerminalBuilder.build(
            pageURL: page.url?.absoluteString ?? "",
            pageText: page.text,
            onlineRecord: ["online_ip": fact.ip, "online_mac": fact.mac],
            sourceIP: fact.ip,
            jsVersion: jsVersion
        )
    }
}
