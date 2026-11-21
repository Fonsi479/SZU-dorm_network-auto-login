//! Shared portal endpoint validation rules for Dorm Dr.COM configuration.
use serde_json::{json, Value};
use url::Url;

const BUILTIN_GATEWAY_HOSTS: &[&str] = &["172.30.255.42"];
const PORTAL_API_PORT: u16 = 801;

pub(crate) fn dispatch(op: &str, args: &Value) -> Result<Value, String> {
    if op != "validate_portal_endpoint" {
        return Err("CORE_UNKNOWN_OPERATION".into());
    }
    let raw_url = args["url"].as_str().unwrap_or("").trim();
    let field_name = args["field_name"].as_str().unwrap_or("");
    let login_url = args["login_url"].as_str().unwrap_or("").trim();
    let allowed_hosts: Vec<String> = args["allowed_hosts"]
        .as_array()
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .map(|host| host.trim().to_ascii_lowercase())
                .filter(|host| !host.is_empty())
                .collect()
        })
        .unwrap_or_else(|| {
            BUILTIN_GATEWAY_HOSTS
                .iter()
                .map(|host| (*host).to_owned())
                .collect()
        });

    match validate(raw_url, field_name, login_url, &allowed_hosts) {
        Ok(normalized) => Ok(json!({"valid": true, "url": normalized})),
        Err(reason) => Ok(json!({"valid": false, "reason": reason})),
    }
}

fn validate(
    raw_url: &str,
    field_name: &str,
    login_url: &str,
    allowed_hosts: &[String],
) -> Result<String, String> {
    let parsed = Url::parse(raw_url).map_err(|_| format!("{field_name} 不是合法 URL"))?;
    if parsed.scheme() != "http" {
        return Err(format!("{field_name} 只允许 http 协议"));
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(format!("{field_name} 不允许包含内嵌凭据"));
    }
    let Some(host) = parsed.host_str().map(str::to_ascii_lowercase) else {
        return Err(format!("{field_name} 缺少主机地址"));
    };
    if !allowed_hosts.iter().any(|allowed| allowed == &host) {
        return Err(format!("{field_name} 必须指向内建宿舍网关"));
    }
    let port = parsed.port_or_known_default().unwrap_or(80);
    let path = parsed.path();
    let (valid_path, allowed_ports): (bool, &[u16]) = match field_name {
        "login_url" => (path == "/eportal/portal/login", &[PORTAL_API_PORT]),
        "logout_url" => (path == "/eportal/portal/logout", &[PORTAL_API_PORT]),
        "unbind_url" => (path == "/eportal/portal/mac/unbind", &[PORTAL_API_PORT]),
        "err_code_url" => (path == "/eportal/portal/err_code", &[PORTAL_API_PORT]),
        "portal_api_url" => (
            path == "/eportal/portal/online_list"
                || path == "/eportal/portal/page/loadConfig"
                || path == "/eportal/portal/err_code"
                || path == "/eportal/portal/mac/find",
            &[PORTAL_API_PORT],
        ),
        "logout_page_url" => (path == "/a79.htm", &[80, PORTAL_API_PORT]),
        "status_url" => (path == "/drcom/chkstatus", &[80, PORTAL_API_PORT]),
        _ => return Err(format!("不支持的门户字段：{field_name}")),
    };
    if !valid_path {
        return Err(format!("{field_name} 路径不受允许：{path}"));
    }
    if !allowed_ports.contains(&port) {
        return Err(format!("{field_name} 端口不受允许：{port}"));
    }
    if field_name != "login_url" && !login_url.is_empty() {
        if let Ok(login) = Url::parse(login_url) {
            if login.host_str().map(str::to_ascii_lowercase).as_deref() != Some(host.as_str()) {
                return Err(format!("{field_name} 必须与 login_url 同源主机"));
            }
        }
    }
    Ok(parsed.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_port_80_and_801_for_status_and_page_and_enforces_801_for_api() {
        for (field, url, expected) in [
            ("logout_page_url", "http://172.30.255.42/a79.htm", true),
            ("logout_page_url", "http://172.30.255.42:801/a79.htm", true),
            ("status_url", "http://172.30.255.42/drcom/chkstatus", true),
            ("err_code_url", "http://172.30.255.42:801/eportal/portal/err_code", true),
            ("login_url", "http://172.30.255.42/eportal/portal/login", false),
            ("login_url", "http://192.0.2.1:801/eportal/portal/login", false),
        ] {
            let res = dispatch(
                "validate_portal_endpoint",
                &json!({
                    "url": url,
                    "field_name": field,
                    "login_url": "http://172.30.255.42:801/eportal/portal/login",
                }),
            )
            .unwrap();
            assert_eq!(res["valid"], expected, "{field} -> {url}");
        }
    }
}
