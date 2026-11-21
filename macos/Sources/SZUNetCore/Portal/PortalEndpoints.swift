import Foundation

struct PortalEndpoints {
    let configuration: AppConfiguration

    var loginURL: URL? { endpoint("login") }
    var errCodeURL: URL? { endpoint("err_code") }
    var pageURL: URL? { endpoint("page") }
    var statusURL: URL? { endpoint("status") }

    func portalAPI(_ endpoint: String) -> URL? {
        self.endpoint("api", kind: endpoint)
    }

    func drcom(_ endpoint: String) -> URL? {
        self.endpoint("drcom", kind: endpoint)
    }

    var unbindURL: URL? {
        endpoint("configured", kind: "mac/unbind", configured: configuration.auth.unbindURL)
    }

    var configuredOrPortalLogoutURL: URL? {
        endpoint("configured", kind: "logout", configured: configuration.auth.logoutURL)
    }

    func headers(refererURL: URL? = nil) -> [String: String] {
        let referer = endpoint("referer", configured: refererURL?.absoluteString ?? "")
        return ["User-Agent": NetworkProbe.userAgent, "Referer": referer?.absoluteString ?? "http://172.30.255.42/"]
    }

    private func endpoint(_ role: String, kind: String = "", configured: String = "") -> URL? {
        let result = DormRust.call("endpoint", [
            "role": role,
            "kind": kind,
            "configured_url": configured,
            "login_url": configuration.auth.loginURL,
            "page_url": configuration.auth.logoutPageURL,
            "page_without_login_port": true
        ])
        return (result["url"] as? String).flatMap(URL.init(string:))
    }
}
