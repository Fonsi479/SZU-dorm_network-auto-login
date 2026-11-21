import Foundation

enum PortalTerminalBuilder {
    static func build(
        pageURL: String,
        pageText: String,
        onlineRecord: [String: Any],
        sourceIP: String,
        jsVersion: String
    ) -> PortalTerminalParameters {
        let result = DormRust.call("terminal", [
            "page_url": pageURL,
            "page_text": pageText,
            "online_record": onlineRecord,
            "source_ip": sourceIP,
            "js_version": jsVersion
        ])
        return PortalTerminalParameters(
            ip: result["ip"] as? String ?? "",
            mac: result["mac"] as? String ?? "",
            vlan: result["vlan"] as? String ?? "",
            wlanACIP: result["wlan_ac_ip"] as? String ?? "",
            wlanACName: result["wlan_ac_name"] as? String ?? "",
            jsVersion: result["js_version"] as? String ?? "",
            pageURL: result["page_url"] as? String ?? ""
        )
    }
}
