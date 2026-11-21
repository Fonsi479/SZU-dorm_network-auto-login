use super::{field, first, ip, mac, non_sentinel_mac, scalar, string};
use base64::{engine::general_purpose::STANDARD, Engine};
use regex::Regex;
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::net::Ipv4Addr;
use std::sync::LazyLock;
use url::Url;

static JSONP: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?s)^[\w.$]+\((.*)\)\s*;?$").unwrap());
static PAGE_VARS: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r#"\b(v46ip|ss5|v4ip|ss3|ss4|olmac|vlanid|authlogoutpath|authlogoutport|authlogoutIP|authlogoutparam)\s*=\s*('[^']*'|"[^"]*"|[^;,\s]+)"#,
    ).unwrap()
});

pub(super) fn parse(text: &str) -> Value {
    let text = text.trim();
    let payload = JSONP
        .captures(text)
        .and_then(|matched| matched.get(1))
        .map_or(text, |value| value.as_str().trim());
    serde_json::from_str(payload).unwrap_or_else(|_| Value::String(text.to_owned()))
}

pub(super) fn boolean(value: &Value) -> Option<bool> {
    match scalar(value).to_lowercase().as_str() {
        "1" | "true" | "ok" | "success" | "online" => Some(true),
        "0" | "false" | "fail" | "failed" | "error" | "-1" | "offline" | "inactive"
        | "not_online" | "not online" | "not_logged_in" | "not logged in"
        | "already_logged_out" | "already logged out" => Some(false),
        _ => None,
    }
}

fn contains(text: &str, phrases: &[&str]) -> bool {
    phrases.iter().any(|phrase| text.contains(phrase))
}

fn message(value: &Value) -> String {
    match value.as_object() {
        Some(fields) => fields.values().map(scalar).collect::<Vec<_>>().join(" "),
        None => scalar(value),
    }
}

pub(super) fn classify(value: &Value) -> Value {
    let fields = value.as_object().map(|object| {
        object
            .iter()
            .map(|(key, field)| (key.to_lowercase(), field))
            .collect::<HashMap<_, _>>()
    });
    let text = message(value).to_lowercase();
    let password_error = contains(&text, &["password", "passwd", "密码", "口令"])
        && contains(
            &text,
            &[
                "wrong",
                "incorrect",
                "invalid",
                "error",
                "错误",
                "不正确",
                "不匹配",
                "失败",
            ],
        );
    let existing = contains(
        &text,
        &["已经在线", "已在线", "already online", "already logged in"],
    );
    let failure = contains(
        &text,
        &[
            "fail",
            "error",
            "认证失败",
            "登录失败",
            "登陆失败",
            "注销失败",
            "下线失败",
            "不在线",
            "not online",
            "not logged in",
            "页面已过期",
            "欠费",
            "不存在",
            "错误",
        ],
    );
    let success = contains(
        &text,
        &[
            "success",
            "login_ok",
            "logout_ok",
            "认证成功",
            "登录成功",
            "登陆成功",
            "注销成功",
            "下线成功",
            "退出成功",
            "已经在线",
            "已在线",
            "已登录",
            "已登陆",
            "logged in",
            "online",
        ],
    );
    let inactive_message = contains(
        &text,
        &[
            "不在线",
            "未在线",
            "未登录",
            "未登陆",
            "没有登录",
            "没有登陆",
            "no active",
            "no session",
            "not online",
            "not logged in",
            "already logged out",
        ],
    );
    let field = |names: &[&str]| {
        fields.as_ref().and_then(|fields| {
            names
                .iter()
                .filter_map(|name| fields.get(*name))
                .find_map(|value| boolean(value))
        })
    };
    let structural = field(&["success", "result", "ret_code", "code"]);
    let accepted = if password_error {
        Some(false)
    } else if fields.is_some() && existing {
        Some(true)
    } else {
        structural.or(if failure {
            Some(false)
        } else if success {
            Some(true)
        } else {
            None
        })
    };
    json!({
        "accepted": accepted,
        "inactive": inactive_message && field(&["result", "ret_code", "code"]) != Some(true),
        "password_error": password_error,
        "no_web_mode": text.contains("no webmode"),
    })
}

pub(super) fn login_params(args: &Value) -> Value {
    let raw = |key: &str| args[key].as_str().unwrap_or("").to_owned();
    let mut fields = json!({
        "callback": raw("callback"),
        "login_method": raw("login_method"),
        "user_account": raw("prefix") + &raw("username"),
        "user_password": raw("password"),
    });
    let source_ip = string(args, "source_ip");
    if !source_ip.is_empty() {
        fields["wlan_user_ip"] = json!(source_ip);
    }
    let explicit_mac = string(args, "mac");
    if !explicit_mac.is_empty() {
        fields["wlan_user_mac"] = json!(explicit_mac.to_uppercase());
    }
    fields
}

pub(super) fn portal_integer(value: &str) -> String {
    value
        .trim()
        .parse::<Ipv4Addr>()
        .map(u32::from)
        .unwrap_or_default()
        .to_string()
}

pub(super) fn unbind_params(args: &Value) -> Value {
    let mut account = string(args, "account");
    if args["strip_isp_suffix"] == true {
        if let Some((name, _)) = account.rsplit_once('@') {
            account = name.to_owned();
        }
    }
    let terminal = &args["terminal"];
    let mac = first([
        mac(&string(args, "server_mac")),
        mac(&string(terminal, "mac")),
    ]);
    json!({
        "callback": first([string(args, "callback"), "dr1003".into()]),
        "user_account": account,
        "wlan_user_mac": if args["uppercase_mac"] == true { mac.to_uppercase() } else { mac },
        "wlan_user_ip": portal_integer(&string(terminal, "ip")),
        "jsVersion": first([string(terminal, "js_version"), "4.1.3".into()]),
    })
}

pub(super) fn logout_params(args: &Value) -> Value {
    let terminal = &args["terminal"];
    let mac = string(terminal, "mac");
    json!({
        "callback": first([string(args, "callback"), "dr1004".into()]),
        "login_method": string(args, "login_method"),
        "user_account": first([string(args, "wire_account"), "drcom".into()]),
        "user_password": first([string(args, "wire_password"), "123".into()]),
        "ac_logout": first([string(args, "ac_logout"), "0".into()]),
        "register_mode": first([string(args, "register_mode"), "1".into()]),
        "wlan_user_ip": string(terminal, "ip"),
        "wlan_user_ipv6": "",
        "wlan_vlan_id": string(terminal, "vlan"),
        "wlan_user_mac": if args["uppercase_mac"] == true { mac.to_uppercase() } else { mac },
        "wlan_ac_ip": string(terminal, "wlan_ac_ip"),
        "wlan_ac_name": string(terminal, "wlan_ac_name"),
        "jsVersion": string(terminal, "js_version"),
    })
}

fn page_variables(text: &str) -> Map<String, Value> {
    PAGE_VARS
        .captures_iter(text)
        .map(|matched| {
            let candidate = matched[2].trim();
            let value = if candidate.starts_with('\'') && candidate.ends_with('\'')
                || candidate.starts_with('"') && candidate.ends_with('"')
            {
                &candidate[1..candidate.len() - 1]
            } else {
                candidate
            };
            (matched[1].to_owned(), json!(value.trim()))
        })
        .collect()
}

pub(super) fn hex_ip(value: &str) -> String {
    let hex: String = value.chars().filter(char::is_ascii_hexdigit).collect();
    if hex.len() != 8 {
        return String::new();
    }
    u32::from_str_radix(&hex, 16)
        .map(|number| Ipv4Addr::from(number).to_string())
        .unwrap_or_default()
}

pub(super) fn page(args: &Value) -> Value {
    let variables = Value::Object(page_variables(&string(args, "text")));
    let url = parse_url(&string(args, "url")).and_then(|mut base| {
        let path = string(&variables, "authlogoutpath");
        if path.is_empty() {
            return None;
        }
        if let Ok(port) = string(&variables, "authlogoutport").parse() {
            base.set_port(Some(port)).ok()?;
        }
        let host = string(&variables, "authlogoutIP");
        if !host.is_empty() && Some(host.as_str()) != base.host_str() {
            return None;
        }
        let mut endpoint = base.join(&path).ok()?;
        if endpoint.host_str() != base.host_str()
            || endpoint.scheme() != base.scheme()
            || !endpoint.username().is_empty()
            || endpoint.password().is_some()
        {
            return None;
        }
        let extra = string(&variables, "authlogoutparam");
        if !extra.is_empty() {
            endpoint
                .query_pairs_mut()
                .extend_pairs(url::form_urlencoded::parse(extra.as_bytes()));
        }
        Some(endpoint)
    });
    json!({"variables": variables, "logout_url": url.as_ref().map(Url::as_str)})
}

pub(super) fn terminal(args: &Value) -> Value {
    let page_url = string(args, "page_url");
    let mut parameters = Map::new();
    if let Some(url) = parse_url(&page_url) {
        for (key, value) in url.query_pairs() {
            parameters.entry(key.into_owned()).or_insert(json!(value));
        }
    }
    let parameters = Value::Object(parameters);
    let vars = Value::Object(page_variables(&string(args, "page_text")));
    let record = &args["online_record"];
    let page_ip = first([
        ip(&field(
            &parameters,
            &[
                "ip",
                "wlanuserip",
                "userip",
                "user-ip",
                "client_ip",
                "UserIP",
                "uip",
                "station_ip",
            ],
        )),
        ip(&string(&vars, "v46ip")),
        ip(&string(&vars, "ss5")),
        ip(&string(&vars, "v4ip")),
        hex_ip(&string(&vars, "ss3")),
    ]);
    let online_mac = mac(&string(record, "online_mac"));
    let terminal_mac = first([
        mac(&field(
            &parameters,
            &[
                "mac",
                "usermac",
                "wlanusermac",
                "umac",
                "client_mac",
                "station_mac",
            ],
        )),
        mac(&field(&vars, &["ss4", "olmac"])),
        non_sentinel_mac(&online_mac),
        online_mac,
        "000000000000".into(),
    ]);
    json!({
        "ip": first([page_ip, ip(&string(record, "online_ip")), ip(&string(args, "source_ip"))]),
        "mac": terminal_mac,
        "vlan": first([field(&parameters, &["vlan", "vlanid"]), string(&vars, "vlanid"), "0".into()]),
        "wlan_ac_ip": field(&parameters, &["wlanacip", "acip", "switchip", "nasip", "nas-ip"]),
        "wlan_ac_name": field(&parameters, &["wlanacname", "sysname", "nasname", "nas-name"]),
        "js_version": first([string(args, "js_version"), "4.1.3".into()]),
        "page_url": page_url,
    })
}

fn parse_url(value: &str) -> Option<Url> {
    let url = Url::parse(value).ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    Some(url)
}

fn with_path(mut url: Url, path: &str) -> Url {
    url.set_path(path);
    url.set_query(None);
    url.set_fragment(None);
    url
}

pub(super) fn endpoint(args: &Value) -> Value {
    let role = string(args, "role");
    let kind = string(args, "kind");
    let login = parse_url(&string(args, "login_url"));
    let mut page = parse_url(&string(args, "page_url"));
    if page.is_none() && string(args, "page_url").is_empty() {
        page = login.clone().map(|mut login| {
            if args["page_without_login_port"] == true {
                let _ = login.set_port(None);
            }
            with_path(login, "/a79.htm")
        });
    }
    let api = login.clone().and_then(|url| {
        let path = url.path().trim_end_matches('/');
        let api_path = if let Some(prefix) = path.strip_suffix("/login") {
            format!("{prefix}/")
        } else if url.path().ends_with('/') {
            url.path().to_owned()
        } else {
            return None;
        };
        Some(with_path(url, &api_path))
    });
    let configured = string(args, "configured_url");
    let url = match role.as_str() {
        "login" => login,
        "page" => page,
        "api" => api.and_then(|base| base.join(&kind).ok()),
        "status" => page.map(|page| with_path(page, "/drcom/chkstatus")),
        "drcom" => page.map(|page| with_path(page, &format!("/drcom/{kind}"))),
        "configured" if !configured.is_empty() => parse_url(&configured),
        "configured" => api.and_then(|base| base.join(&kind).ok()),
        "unbind" if !configured.is_empty() => parse_url(&configured),
        "unbind" => parse_url(&string(args, "wire_logout_url")).and_then(|url| {
            let path = url
                .path()
                .trim_end_matches('/')
                .strip_suffix("/logout")?
                .to_owned();
            Some(with_path(url, &format!("{path}/mac/unbind")))
        }),
        "referer" => parse_url(&configured)
            .or(page)
            .or(login)
            .map(|url| with_path(url, "/")),
        _ => None,
    };
    json!({"url": url.as_ref().map(Url::as_str)})
}

pub(super) fn runtime(args: &Value) -> Value {
    let data = &args["value"]["data"];
    let num = |key: &str| string(data, key).parse::<i64>().ok();
    let unbind_mac = num("un_bind_mac").unwrap_or(0) != 0;
    let mode = num("register_mode").unwrap_or(0);
    let login_method = num("login_method")
        .or_else(|| string(args, "login_method").parse().ok())
        .unwrap_or(1);
    let ac_logout = num("ac_logout").unwrap_or(0);
    json!({
        "unbind_mac": unbind_mac,
        "register_mode": mode,
        "isp_unbind_suffix": num("isp_unbind_suffix").unwrap_or(0) != 0,
        "ac_logout": ac_logout,
        "check_online_method": num("check_online_method").unwrap_or(0),
        "login_method": login_method,
        "should_unbind_mac": unbind_mac && matches!(mode, 1 | 4),
        "uses_portal_logout": ac_logout > 0 && login_method != 14 || matches!(login_method, 1 | 9),
    })
}

pub(super) fn runtime_request(args: &Value) -> Value {
    json!({
        "callback": "dr1003",
        "program_index": "",
        "wlan_vlan_id": string(args, "vlan"),
        "wlan_user_ip": STANDARD.encode(string(args, "ip")),
        "wlan_user_ipv6": "",
        "wlan_user_ssid": "",
        "wlan_user_areaid": "",
        "wlan_ac_ip": STANDARD.encode(string(args, "ac_ip")),
        "wlan_ap_mac": "",
        "gw_id": "",
    })
}

pub(super) fn logout_plan(args: &Value) -> Value {
    let runtime = runtime(args);
    let mut steps = Vec::new();
    let portal = string(args, "portal_url");
    let local = string(args, "local_url");
    let declared = string(args, "declared_url");
    let unbind = string(args, "unbind_url");
    if !unbind.is_empty()
        && !non_sentinel_mac(&string(args, "session_mac")).is_empty()
        && (runtime["should_unbind_mac"] == true || args["legacy_unbind"] == true)
    {
        steps.push(json!({"type": "unbind", "url": unbind}));
    }
    let mut seen = HashSet::new();
    if (runtime["uses_portal_logout"] == true || args["legacy_unbind"] == true)
        && !portal.is_empty()
    {
        seen.insert(portal.clone());
        steps.push(json!({"type": "portal", "body": true, "url": portal}));
    } else if !local.is_empty() {
        seen.insert(local.clone());
        steps.push(json!({"type": "local", "body": false, "url": local}));
    }
    for route in [portal, declared] {
        if !route.is_empty() && seen.insert(route.clone()) {
            let body = parse_url(&route).is_some_and(|url| url.path().ends_with("/portal/logout"));
            steps.push(json!({"type": "portal", "body": body, "url": route}));
        }
    }
    json!({"steps": steps})
}
