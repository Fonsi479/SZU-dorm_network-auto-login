use serde_json::{json, Value};
use std::net::Ipv4Addr;

mod portal;
mod session;

pub(crate) fn dispatch(op: &str, args: &Value) -> Result<Value, String> {
    let result = match op {
        "probe" => probe(args),
        "parse" => json!({"value": portal::parse(&string(args, "text"))}),
        "classify" => portal::classify(&args["value"]),
        "boolean" => json!({"value": portal::boolean(&args["value"])}),
        "login_params" => portal::login_params(args),
        "err_code_params" => portal::err_code_params(args),
        "unbind_params" => portal::unbind_params(args),
        "logout_params" => portal::logout_params(args),
        "terminal" => portal::terminal(args),
        "page" => portal::page(args),
        "endpoint" => portal::endpoint(args),
        "runtime" => portal::runtime(args),
        "runtime_request" => portal::runtime_request(args),
        "status" => session::status(&args["value"]),
        "online_list" => session::online_list(args),
        "session_query" => session::query(args),
        "session_fact" => session::fact(args),
        "session_result" => session::result(args),
        "verify_step" => session::verify_step(args),
        "matches" => json!({"value": session::matches(args)}),
        "account" => {
            json!({"value": session::account(&string(args, "value"), &string(args, "prefix"))})
        }
        "mac" => json!({"value": mac(&string(args, "value"))}),
        "non_sentinel_mac" => json!({"value": non_sentinel_mac(&string(args, "value"))}),
        "hex_ip" => json!({"value": portal::hex_ip(&string(args, "value"))}),
        "portal_integer" => json!({"value": portal::portal_integer(&string(args, "value"))}),
        "login_step" => login_step(args),
        "logout_start" => logout_start(args),
        "logout_status" => session::logout_status(args),
        "logout_result" => logout_result(args),
        "logout_plan" => portal::logout_plan(args),
        "provider_result" => provider_result(args),
        _ => return Err("unknown_dorm_operation".into()),
    };
    Ok(result)
}

fn string(value: &Value, key: &str) -> String {
    scalar(&value[key])
}

fn scalar(value: &Value) -> String {
    match value {
        Value::String(text) => text.trim().to_owned(),
        Value::Bool(_) | Value::Number(_) => value.to_string(),
        _ => String::new(),
    }
}

fn first(values: impl IntoIterator<Item = String>) -> String {
    values
        .into_iter()
        .find(|value| !value.is_empty())
        .unwrap_or_default()
}

fn field(value: &Value, names: &[&str]) -> String {
    first(names.iter().map(|name| string(value, name)))
}

fn ip(value: &str) -> String {
    value
        .trim()
        .parse::<Ipv4Addr>()
        .map(|ip| ip.to_string())
        .unwrap_or_default()
}

fn mac(value: &str) -> String {
    let candidate: String = value.chars().filter(char::is_ascii_hexdigit).collect();
    if candidate.len() == 12 {
        candidate.to_ascii_lowercase()
    } else {
        String::new()
    }
}

fn non_sentinel_mac(value: &str) -> String {
    let value = mac(value);
    match value.as_str() {
        "000000000000" | "111111111111" => String::new(),
        _ => value,
    }
}

fn probe(args: &Value) -> Value {
    let reason = if args["identity_verified"] != true {
        "ENV_PORTAL_IDENTITY_UNVERIFIED"
    } else if args["route_bound"] != true || ip(&string(args, "source_ip")).is_empty() {
        "ENV_SOURCE_ROUTE_UNVERIFIED"
    } else {
        ""
    };
    json!({"error_code": reason})
}

fn login_step(args: &Value) -> Value {
    let status = args["http_status"].as_i64().unwrap_or_default();
    let failure = string(args, "transport_error");
    let mut reason = "portal_interface_changed".to_owned();
    let mut outcome = "failed";
    let mut verify = false;
    let mut fetch_err_code = false;
    if !failure.is_empty() {
        reason = failure.clone();
        verify = failure != "request_cancelled" && args["recover_ambiguous"] == true;
    } else if status == 503 {
        reason = "service_unavailable".to_owned();
        outcome = "unknown";
        verify = args["recover_ambiguous"] == true;
    } else if status >= 500 {
        reason = "server_response_uncertain".to_owned();
        outcome = "unknown";
        verify = args["recover_ambiguous"] == true;
    } else if (200..300).contains(&status) {
        let mut verdict = portal::classify(&portal::parse(&string(args, "text")));
        if let Some(err_code_text) = args.get("err_code_text").and_then(Value::as_str) {
            if !err_code_text.trim().is_empty() {
                let parsed_err = portal::parse(err_code_text);
                let prompt = first([
                    string(&parsed_err, "error_prompt_zh"),
                    string(&parsed_err, "error_prompt_en"),
                    string(&parsed_err, "msg"),
                ]);
                if !prompt.is_empty() {
                    let enriched = portal::classify(&json!({ "result": 0, "msg": prompt }));
                    let enriched_reason = string(&enriched, "error_reason");
                    if !enriched_reason.is_empty() && enriched_reason != "server_failed" {
                        verdict = enriched;
                    }
                }
            }
        }
        match verdict["accepted"].as_bool() {
            Some(false) => {
                fetch_err_code = verdict["needs_err_code"] == true
                    && args.get("err_code_text").is_none();
                let mapped = string(&verdict, "error_reason");
                reason = if !mapped.is_empty() {
                    mapped
                } else if verdict["password_error"] == true {
                    "password_error".to_owned()
                } else {
                    "server_failed".to_owned()
                };
            }
            Some(true) => {
                outcome = "unknown";
                reason = "session_verification_unavailable".to_owned();
                verify = true;
            }
            None => {
                outcome = "unknown";
                verify = args["recover_ambiguous"] == true;
            }
        }
        if verdict["accepted"] == true && args["verification"] == false {
            reason = "login_not_confirmed".to_owned();
        }
    }
    if verify && args["verification"] == true {
        outcome = "success";
        reason = "session_verified".to_owned();
    }
    json!({
        "status": outcome,
        "reason": reason,
        "verify": verify && args.get("verification").is_none(),
        "fetch_err_code": fetch_err_code,
        "service_unavailable": status == 503,
    })
}

fn logout_start(args: &Value) -> Value {
    match args["state"].as_str() {
        Some("offline") => json!({"status": "success", "reason": "already_logged_out"}),
        Some("online") if args["session_matches"] == true => json!({"status": "continue"}),
        Some("online") => json!({"status": "unknown", "reason": "session_state_unknown"}),
        _ => json!({"status": "unknown", "reason": "session_state_unknown"}),
    }
}

fn logout_result(args: &Value) -> Value {
    let step = string(args, "step");
    let state = string(args, "state");
    let unavailable = "session_verification_unavailable";
    let (status, reason) = match (step.as_str(), state.as_str()) {
        ("unbind", "offline") => ("success", "unbind_verified"),
        ("local", "offline") => ("success", "drcom_logout_verified"),
        (_, "offline") if args["inactive"] == true => ("success", "already_logged_out"),
        (_, "offline") => ("success", "portal_logout_verified"),
        (_, _) if args["transport_error"] == true => ("failed", "request_exception"),
        (_, "online") if args["accepted"] == false => ("failed", "server_failed"),
        (_, "online") => ("failed", "logout_not_confirmed"),
        (_, _) if args["accepted"].is_boolean() => ("failed", "server_failed"),
        _ => ("unknown", unavailable),
    };
    json!({"status": status, "reason": reason})
}

fn provider_result(args: &Value) -> Value {
    let status = string(args, "status");
    let reason = string(args, "reason");
    let confirmed = &args["confirmation"];
    let logout = args["logout"] == true;
    let verify = !logout && status == "success" && args.get("confirmation").is_none();
    let success = status == "success" && (logout || confirmed["session_matches"] == true);
    let (outcome, code) = if success {
        ("succeeded", "")
    } else if status == "success" {
        ("failed", "AUTH_NOT_CONFIRMED")
    } else {
        let code = match reason.as_str() {
            "password_error" => "AUTH_BAD_PASSWORD",
            "account_not_found" => "AUTH_ACCOUNT_NOT_FOUND",
            "account_blocked" => "AUTH_ACCOUNT_BLOCKED",
            "device_limit" => "AUTH_DEVICE_LIMIT",
            "service_unavailable" => "NET_SERVICE_UNAVAILABLE",
            "logout_url_not_configured" | "logout_url_invalid" => "CFG_INVALID",
            "gateway_unreachable" | "request_exception" | "server_response_uncertain"
            | "server_busy" => "NET_TIMEOUT",
            "portal_url_invalid" | "portal_interface_changed" => "ENV_PORTAL_IDENTITY_UNVERIFIED",
            "source_ip_unverified" | "terminal_ip_not_found" => "ENV_SOURCE_ROUTE_UNVERIFIED",
            "logout_not_confirmed" => "SESSION_ONLINE",
            "login_not_confirmed" | "server_failed" => "AUTH_NOT_CONFIRMED",
            "session_state_unknown" | "session_verification_unavailable" => "SESSION_UNKNOWN",
            "request_cancelled" => "OPERATION_CANCELLED",
            _ => "INTERNAL_ERROR",
        };
        let outcome = if code == "OPERATION_CANCELLED" {
            "cancelled"
        } else if !logout && status == "unknown" {
            "blocked"
        } else {
            "failed"
        };
        (outcome, code)
    };
    let session_state = if success && logout {
        "offline".into()
    } else if success {
        "online".into()
    } else {
        first([string(confirmed, "state"), "unknown".into()])
    };
    let retryable = code == "NET_TIMEOUT"
        || code == "NET_SERVICE_UNAVAILABLE"
        || (!logout && code == "AUTH_NOT_CONFIRMED" && status != "success")
        || status == "success"
            && !success
            && (confirmed["state"] == "offline" || confirmed["state"] == "unknown");
    json!({
        "verify": verify,
        "outcome": outcome,
        "session_state": session_state,
        "account_match": confirmed["account_match"],
        "online_device_count": confirmed["online_device_count"],
        "online_device_limit": confirmed["online_device_limit"],
        "error_code": code,
        "retryable": retryable,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dorm_list_distinguishes_empty_and_unreliable() {
        let mut args = json!({
            "username": "student",
            "source_ip": "192.0.2.20",
            "prefix": ",1,",
            "records": [
                {"user_account": ",1,student", "online_mac": "AA-BB-CC-DD-EE-FF", "online_ip": "192.0.2.10"},
                {"user_account": "student", "online_mac": "000000000000", "online_ip": "192.0.2.10"},
                {"user_account": "other", "online_ip": "192.0.2.20"}
            ]
        });
        let complete = dispatch("online_list", &args).unwrap();
        assert_eq!(complete["device_count"], 1);
        assert!(complete["exact_record"].is_null());
        let fact_args = |online: Value| {
            json!({
                "status": {}, "online_list": online, "username": "student", "source_ip": "192.0.2.20",
            })
        };
        let fact = dispatch("session_fact", &fact_args(complete)).unwrap();
        assert_eq!(fact["state"], "offline");
        assert_eq!(fact["exact_online_record_present"], false);

        args["records"]
            .as_array_mut()
            .unwrap()
            .push(json!({"online_ip": "192.0.2.11"}));
        let incomplete = dispatch("online_list", &args).unwrap();
        let fact = dispatch("session_fact", &fact_args(incomplete)).unwrap();
        assert_eq!(fact["state"], "unknown");
        assert!(fact["online_device_count"].is_null());
        assert!(fact["exact_online_record_present"].is_null());
    }

    #[test]
    fn dorm_login_ack_requires_matching_session() {
        let mut args = json!({ "http_status": 200, "text": "cb({\"result\":1});" });
        let acknowledged = dispatch("login_step", &args).unwrap();
        assert_eq!(acknowledged["verify"], true);
        assert_eq!(acknowledged["status"], "unknown");
        args["verification"] = json!(false);
        let mismatch = dispatch("login_step", &args).unwrap();
        assert_eq!(mismatch["reason"], "login_not_confirmed");
        assert_eq!(mismatch["verify"], false);
        args["verification"] = json!(true);
        assert_eq!(dispatch("login_step", &args).unwrap()["status"], "success");
    }

    #[test]
    fn dorm_logout_distinguishes_wire_terminal_and_device_identity() {
        let terminal = dispatch(
            "terminal",
            &json!({
                "page_url": "http://192.0.2.1/a79.htm?ip=192.0.2.20",
                "page_text": "var ss4 = '000000000000';",
                "online_record": {"online_ip": "192.0.2.21", "online_mac": "AABBCCDDEEFF"},
            }),
        )
        .unwrap();
        let logout = dispatch("logout_params", &json!({"terminal": terminal})).unwrap();
        let unbind = dispatch(
            "unbind_params",
            &json!({"terminal": terminal, "server_mac": "AABBCCDDEEFF"}),
        )
        .unwrap();
        assert_eq!(logout["wlan_user_mac"], "000000000000");
        assert_eq!(unbind["wlan_user_mac"], "aabbccddeeff");
        assert_eq!(logout["wlan_user_ip"], "192.0.2.20");
    }

    #[test]
    fn official_szu_ret_code_and_a78_radius_errors_classify_accurately() {
        // ret_code=2 means terminal IP already online -> accepted=true + verify=true
        let already = dispatch(
            "login_step",
            &json!({"http_status": 200, "text": r#"dr1003({"result":0,"ret_code":2,"msg":""});"#}),
        )
        .unwrap();
        assert_eq!(already["verify"], true);

        // ret_code=1 with empty msg requests err_code secondary lookup
        let empty_pw = dispatch(
            "login_step",
            &json!({"http_status": 200, "text": r#"dr1003({"result":0,"ret_code":1,"msg":""});"#}),
        )
        .unwrap();
        assert_eq!(empty_pw["fetch_err_code"], true);
        assert_eq!(empty_pw["reason"], "password_error");

        // Enriched via /eportal/portal/err_code -> maps device limit accurately
        let enriched = dispatch(
            "login_step",
            &json!({
                "http_status": 200,
                "text": r#"dr1003({"result":0,"ret_code":1,"msg":""});"#,
                "err_code_text": r#"dr1005({"result":1,"error_prompt_zh":"登录超过人数限制"});"#,
            }),
        )
        .unwrap();
        assert_eq!(enriched["fetch_err_code"], false);
        assert_eq!(enriched["reason"], "device_limit");

        // Official a78.js Radius error strings
        for (msg, expected_reason, expected_code, retryable) in [
            ("userid error2", "password_error", "AUTH_BAD_PASSWORD", false),
            ("auth error99", "password_error", "AUTH_BAD_PASSWORD", false),
            ("userid error1", "account_not_found", "AUTH_ACCOUNT_NOT_FOUND", false),
            ("set_onlinet error", "device_limit", "AUTH_DEVICE_LIMIT", false),
            ("Authentication Fail ErrCode=05", "account_blocked", "AUTH_ACCOUNT_BLOCKED", false),
            ("Oppp error: User dial-in so soon", "server_busy", "NET_TIMEOUT", true),
        ] {
            let step = dispatch(
                "login_step",
                &json!({"http_status": 200, "text": format!(r#"dr1003({{"result":0,"ret_code":1,"msg":"{msg}"}});"#)}),
            )
            .unwrap();
            assert_eq!(step["reason"], expected_reason, "msg={msg}");
            let prov = dispatch(
                "provider_result",
                &json!({"status": step["status"], "reason": step["reason"], "logout": false}),
            )
            .unwrap();
            assert_eq!(prov["error_code"], expected_code, "msg={msg}");
            assert_eq!(prov["retryable"], retryable, "msg={msg}");
        }

        // ret_code=3 -> system busy -> retryable NET_TIMEOUT
        let busy = dispatch(
            "login_step",
            &json!({"http_status": 200, "text": r#"dr1003({"result":0,"ret_code":3,"msg":""});"#}),
        )
        .unwrap();
        assert_eq!(busy["reason"], "server_busy");

        // Logout verification schedule spans ~4.5s (5 attempts)
        let fourth = dispatch(
            "verify_step",
            &json!({"logout": true, "observations": ["online", "online", "online"]}),
        )
        .unwrap();
        assert_eq!(fourth["delay_ms"], 1500);
        let fifth = dispatch(
            "verify_step",
            &json!({"logout": true, "observations": ["online", "online", "online", "online"]}),
        )
        .unwrap();
        assert_eq!(fifth["delay_ms"], 1600);

        // Endpoint defaults /a79.htm and /drcom/chkstatus to port 80 and resolves /err_code on 801
        let status_url = dispatch(
            "endpoint",
            &json!({"role": "status", "login_url": "http://172.30.255.42:801/eportal/portal/login"}),
        )
        .unwrap();
        assert_eq!(status_url["url"], "http://172.30.255.42/drcom/chkstatus");
        let err_url = dispatch(
            "endpoint",
            &json!({"role": "err_code", "login_url": "http://172.30.255.42:801/eportal/portal/login"}),
        )
        .unwrap();
        assert_eq!(err_url["url"], "http://172.30.255.42:801/eportal/portal/err_code");
    }
}
