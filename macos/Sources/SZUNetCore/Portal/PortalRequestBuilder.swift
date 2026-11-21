import Foundation

enum PortalRequestBuilder {
    static func login(
        configuration: AppConfiguration,
        username: String,
        password: String,
        sourceIP: String,
        macAddress: String = ""
    ) -> [String: String] {
        DormRust.call("login_params", [
            "callback": configuration.auth.callback,
            "login_method": configuration.auth.loginMethod,
            "prefix": configuration.auth.accountPrefix,
            "username": username,
            "password": password,
            "source_ip": sourceIP,
            "mac": macAddress
        ]) as? [String: String] ?? [:]
    }

    static func unbind(
        configuration: AppConfiguration,
        account: String,
        fact: PortalSessionFact,
        jsVersion: String,
        stripISPSuffix: Bool
    ) -> [String: String] {
        DormRust.call("unbind_params", [
            "callback": configuration.auth.callback,
            "account": account,
            "server_mac": fact.mac,
            "terminal": ["ip": fact.ip, "js_version": jsVersion],
            "strip_isp_suffix": stripISPSuffix,
            "uppercase_mac": true
        ]) as? [String: String] ?? [:]
    }

    static func portalLogout(
        configuration: AppConfiguration,
        terminal: PortalTerminalParameters,
        runtime: PortalRuntimeSettings? = nil
    ) -> [String: String] {
        DormRust.call("logout_params", [
            "callback": configuration.auth.logoutCallback,
            "login_method": runtime.map { String($0.loginMethod) } ?? configuration.auth.loginMethod,
            "ac_logout": runtime.map { String($0.acLogout) } ?? "0",
            "register_mode": runtime.map { String($0.registerMode) } ?? "1",
            "terminal": [
                "ip": terminal.ip,
                "mac": terminal.mac,
                "vlan": terminal.vlan,
                "wlan_ac_ip": terminal.wlanACIP,
                "wlan_ac_name": terminal.wlanACName,
                "js_version": terminal.jsVersion
            ],
            "uppercase_mac": true
        ]) as? [String: String] ?? [:]
    }
}
