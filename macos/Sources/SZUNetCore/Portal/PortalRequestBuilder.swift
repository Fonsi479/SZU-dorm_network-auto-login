import Foundation

enum PortalRequestBuilder {
    static func login(
        configuration: AppConfiguration,
        username: String,
        password: String,
        sourceIP: String,
        macAddress: String = "",
        nonce: String = ""
    ) -> [String: String] {
        DormRust.call("login_params", [
            "callback": configuration.auth.callback,
            "login_method": configuration.auth.loginMethod,
            "prefix": configuration.auth.accountPrefix,
            "username": username,
            "password": password,
            "source_ip": sourceIP,
            "mac": macAddress,
            "js_version": configuration.auth.logoutJSVersion,
            "v": nonce
        ]) as? [String: String] ?? [:]
    }

    static func errCode(
        configuration: AppConfiguration,
        sourceIP: String,
        macAddress: String = "",
        nonce: String = ""
    ) -> [String: String] {
        DormRust.call("err_code_params", [
            "callback": "dr1005",
            "ip": sourceIP,
            "mac": macAddress,
            "js_version": configuration.auth.logoutJSVersion,
            "v": nonce
        ]) as? [String: String] ?? [:]
    }

    static func unbind(
        configuration: AppConfiguration,
        account: String,
        fact: PortalSessionFact,
        jsVersion: String,
        stripISPSuffix: Bool,
        nonce: String = ""
    ) -> [String: String] {
        DormRust.call("unbind_params", [
            "callback": configuration.auth.callback,
            "account": account,
            "server_mac": fact.mac,
            "terminal": ["ip": fact.ip, "js_version": jsVersion],
            "strip_isp_suffix": stripISPSuffix,
            "uppercase_mac": true,
            "v": nonce,
            "lang": "zh"
        ]) as? [String: String] ?? [:]
    }

    static func portalLogout(
        configuration: AppConfiguration,
        terminal: PortalTerminalParameters,
        runtime: PortalRuntimeSettings? = nil,
        nonce: String = ""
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
            "uppercase_mac": true,
            "v": nonce,
            "lang": "zh"
        ]) as? [String: String] ?? [:]
    }
}
