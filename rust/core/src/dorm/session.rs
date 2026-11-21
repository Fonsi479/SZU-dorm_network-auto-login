use super::portal::boolean;
use super::{field, first, ip, mac, non_sentinel_mac, scalar, string};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::net::Ipv4Addr;

const DEVICE_LIMIT: usize = 3;
const VERIFY_DELAYS_MS: [u64; 3] = [0, 350, 900];

pub(super) fn account(value: &str, prefix: &str) -> String {
    let normalize = |text: &str| {
        text.chars()
            .filter(|ch| !ch.is_whitespace())
            .collect::<String>()
    };
    let value = normalize(value);
    let prefix = normalize(prefix);
    value.strip_prefix(&prefix).unwrap_or(&value).to_owned()
}

pub(super) fn matches(args: &Value) -> bool {
    let fact = &args["fact"];
    let prefix = string(args, "prefix");
    let expected_account = account(&string(args, "username"), &prefix);
    let expected_ip = ip(&string(args, "source_ip"));
    fact["state"] == "online"
        && (expected_account.is_empty()
            || account(&string(fact, "account"), &prefix) == expected_account)
        && (expected_ip.is_empty() || ip(&string(fact, "ip")) == expected_ip)
}

pub(super) fn status(value: &Value) -> Value {
    json!({
        "readable": value.is_object(),
        "declared_online": boolean(&value["result"]),
        "account": field(value, &["uid", "user_account", "account"]),
        "ip": ip(&field(value, &["v46ip", "ss5", "v4ip", "olip"])),
        "mac": mac(&field(value, &["ss4", "olmac"])),
        "vlan": first([field(value, &["vlanid", "cvid", "pvid"]), "0".into()]),
        "wlan_ac_ip": ip(&field(value, &["wlanacip", "AC", "opip"])),
        "wlan_ac_name": string(value, "wlanacname"),
    })
}

pub(super) fn online_list(args: &Value) -> Value {
    let rows = args["records"].as_array();
    let prefix = string(args, "prefix");
    let expected_account = account(&string(args, "username"), &prefix);
    let expected_ip = ip(&string(args, "source_ip"));
    let mut count_reliable = rows.is_some() && !expected_account.is_empty();
    let mut exact = None;
    let mut matching_rows = Vec::new();
    let mut server_macs = HashSet::new();
    let mut mac_backed_ips = HashSet::new();
    let mut fallback_ips = HashSet::new();
    if let Some(rows) = rows {
        for row in rows {
            let observed_account = account(&field(row, &["user_account", "username"]), &prefix);
            if observed_account.is_empty() {
                count_reliable = false;
                continue;
            }
            if expected_account.is_empty() || observed_account != expected_account {
                continue;
            }
            if exact.is_none()
                && !expected_ip.is_empty()
                && ip(&string(row, "online_ip")) == expected_ip
            {
                exact = Some(row);
            }
            let mac = first(
                ["online_mac", "wlan_user_mac", "mac", "user_mac", "olmac"]
                    .iter()
                    .map(|key| non_sentinel_mac(&string(row, key))),
            );
            let ip = first(
                ["online_ip", "wlan_user_ip", "ip", "v46ip", "client_ip"]
                    .iter()
                    .map(|key| ip(&string(row, key))),
            );
            matching_rows.push(row);
            if !mac.is_empty() {
                server_macs.insert(mac);
                if !ip.is_empty() {
                    mac_backed_ips.insert(ip);
                }
            } else if !ip.is_empty() {
                fallback_ips.insert(ip);
            } else {
                count_reliable = false;
            }
        }
    }
    let count = count_reliable.then(|| {
        (server_macs.len() + fallback_ips.difference(&mac_backed_ips).count()).min(DEVICE_LIMIT)
    });
    json!({
        "readable": rows.is_some(),
        "exact_record": exact,
        "account_records": if count_reliable { matching_rows } else { Vec::new() },
        "device_count": count,
        "count_reliable": count_reliable,
    })
}

pub(super) fn query(args: &Value) -> Value {
    let prefix = string(args, "prefix");
    let configured = account(&string(args, "username"), &prefix);
    let status = &args["status"];
    json!({
        "username": first([configured, account(&string(status, "account"), &prefix)]),
        "source_ip": first([ip(&string(status, "ip")), ip(&string(args, "source_ip"))]),
    })
}

pub(super) fn fact(args: &Value) -> Value {
    let status = &args["status"];
    let online = &args["online_list"];
    let record = &online["exact_record"];
    let prefix = string(args, "prefix");
    let query = query(args);
    let expected_account = string(&query, "username");
    let expected_ip = string(&query, "source_ip");
    let account = first([
        account(&field(record, &["user_account", "username"]), &prefix),
        account(&string(status, "account"), &prefix),
        expected_account.clone(),
    ]);
    let status_mac = mac(&string(status, "mac"));
    let record_mac = mac(&string(record, "online_mac"));
    let readable = online["readable"] == true;
    let exact = record.is_object();
    let state = match status["declared_online"].as_bool() {
        Some(false) => "offline",
        Some(true) => "online",
        None if exact => "online",
        None if readable
            && online["count_reliable"] == true
            && !expected_account.is_empty()
            && !expected_ip.is_empty() =>
        {
            "offline"
        }
        _ => "unknown",
    };
    let nas_ip = scalar(&record["nas_ip"])
        .parse::<u32>()
        .ok()
        .map(|number| Ipv4Addr::from(number.to_le_bytes()).to_string())
        .unwrap_or_default();
    json!({
        "state": state,
        "account": account,
        "ip": first([ip(&string(record, "online_ip")), expected_ip]),
        "mac": first([non_sentinel_mac(&record_mac), non_sentinel_mac(&status_mac), status_mac, record_mac]),
        "vlan": first([string(status, "vlan"), "0".into()]),
        "wlan_ac_ip": first([ip(&string(status, "wlan_ac_ip")), nas_ip]),
        "wlan_ac_name": string(status, "wlan_ac_name"),
        "status_was_readable": status["readable"] == true,
        "online_list_was_readable": readable,
        "exact_online_record_present": if exact { Some(true) } else if readable && online["count_reliable"] == true { Some(false) } else { None },
        "online_device_count": online["device_count"],
        "online_device_limit": DEVICE_LIMIT,
        "account_prefix": prefix,
    })
}

pub(super) fn result(args: &Value) -> Value {
    let fact = &args["fact"];
    let state = string(fact, "state");
    let count = fact["online_device_count"].as_u64();
    let matches = matches(args);
    let prefix = string(args, "prefix");
    let expected = account(&string(args, "username"), &prefix);
    let actual = account(&string(fact, "account"), &prefix);
    let account_match = if expected.is_empty() || actual.is_empty() {
        None
    } else {
        Some(expected == actual)
    };
    let (state, code) = match state.as_str() {
        "online" if matches => ("online", ""),
        "offline" if count.is_some_and(|count| count >= DEVICE_LIMIT as u64) => {
            ("offline", "AUTH_DEVICE_LIMIT")
        }
        "offline" if count.is_some() => ("offline", ""),
        _ => ("unknown", "SESSION_UNKNOWN"),
    };
    json!({
        "state": state,
        "account_match": account_match,
        "session_matches": matches,
        "client_ip": first([string(fact, "ip"), ip(&string(args, "source_ip"))]),
        "product": actual,
        "error_code": code,
        "exact_online_record_present": fact["exact_online_record_present"],
        "online_device_count": count,
        "online_device_limit": DEVICE_LIMIT,
    })
}

pub(super) fn verify_step(args: &Value) -> Value {
    let observations = args["observations"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    let logout = args["logout"] == true;
    let confirmed = observations.iter().any(|value| {
        if logout {
            value == "offline"
        } else {
            value == "matches"
        }
    });
    let next = if confirmed {
        None
    } else {
        VERIFY_DELAYS_MS.get(observations.len())
    };
    let login_confirmed = if confirmed {
        Some(true)
    } else if observations
        .iter()
        .any(|value| value == "offline" || value == "online")
    {
        Some(false)
    } else {
        None
    };
    let last_state = observations
        .last()
        .and_then(Value::as_str)
        .unwrap_or("unknown");
    json!({
        "delay_ms": next,
        "confirmed": login_confirmed,
        "state": if logout && confirmed { "offline" } else { last_state },
    })
}

pub(super) fn logout_status(args: &Value) -> Value {
    let status = &args["status"];
    if status["readable"] == true && status["declared_online"] == false {
        return json!({"state": "offline"});
    }
    if status["readable"] == true && status["declared_online"] == true {
        let mut observation = args.clone();
        observation["fact"] = json!({
            "state": "online",
            "account": status["account"],
            "ip": status["ip"],
        });
        if matches(&observation) {
            return json!({"state": "online"});
        }
    }
    json!({"state": ""})
}
