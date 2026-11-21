use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use super::{
    crypto, decode_base64_body, ipv4, parse_jsonp, valid_acid, valid_callback, verify_portal,
    CONFIG_CONFLICT, MALFORMED, PORTAL_IDENTITY, SOURCE_ROUTE,
};

const CHALLENGE_FAILED: &str = "SRUN_CHALLENGE_FAILED";
const NOT_CONFIRMED: &str = "AUTH_NOT_CONFIRMED";
const TIMEOUT: &str = "NET_TIMEOUT";
const TLS_FAILED: &str = "NET_TLS_FAILED";
const PROXY_INTERCEPTED: &str = "NET_PROXY_INTERCEPTED";
const CANCELLED: &str = "OPERATION_CANCELLED";
const UNKNOWN: &str = "SESSION_UNKNOWN";
const INTERNAL: &str = "INTERNAL_ERROR";
const ALREADY_ONLINE: &str = "ip_already_online_error";
const STATUS_PATH: &str = "/cgi-bin/rad_user_info";
const CHALLENGE_PATH: &str = "/cgi-bin/get_challenge";
const LOGIN_PATH: &str = "/cgi-bin/srun_portal";

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum Action {
    Status,
    Login,
    Logout,
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "phase", rename_all = "snake_case")]
enum Step {
    Start,
    Prepare { request: Preparation },
    Receive { request: Response, callback: String },
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Preparation {
    Status,
    Challenge,
    Login { challenge: String },
    Confirmation { server_code: String },
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum Response {
    Status,
    Challenge,
    Login,
    Confirmation { server_code: String },
}

#[derive(Deserialize)]
pub(super) struct Input<'a> {
    action: Action,
    step: Step,
    portal_url: &'a str,
    allowed_hosts: Vec<&'a str>,
    verified: bool,
    source_ip: &'a str,
    client_ip: &'a str,
    acid: &'a str,
    username: &'a str,
    cancelled: bool,
    callback: Option<&'a str>,
    now: Option<&'a str>,
    credential: Option<&'a str>,
    status_code: Option<u16>,
    body: Option<&'a str>,
    #[serde(default)]
    body_oversized: bool,
    transport_error: Option<&'a str>,
}

pub(super) fn run(mut input: Input<'_>) -> Result<Value, String> {
    if matches!(input.action, Action::Logout) {
        return Ok(input.auth_failure("blocked", "SRUN_LOGOUT_DISABLED", "", false));
    }
    if input.cancelled {
        return Ok(input.failure("cancelled", CANCELLED, "", false));
    }
    match std::mem::replace(&mut input.step, Step::Start) {
        Step::Start => input.start(),
        Step::Prepare { request } => input.prepare_request(request),
        Step::Receive { request, callback } => input.receive(request, &callback),
    }
}

impl Input<'_> {
    fn start(&self) -> Result<Value, String> {
        if !self.verified || verify_portal(self.portal_url, &self.allowed_hosts).is_err() {
            return Ok(self.failure("blocked", PORTAL_IDENTITY, "", false));
        }
        match (ipv4(self.source_ip), ipv4(self.client_ip)) {
            (Some(source), Some(client)) if source == client && valid_acid(self.acid) => {}
            _ => return Ok(self.failure("blocked", SOURCE_ROUTE, "", false)),
        }
        let preparation = match self.action {
            Action::Status => Preparation::Status,
            Action::Login => Preparation::Challenge,
            Action::Logout => return Err(INTERNAL.into()),
        };
        Ok(prepare(preparation))
    }

    fn prepare_request(&self, preparation: Preparation) -> Result<Value, String> {
        let callback = self.callback.ok_or(INTERNAL)?;
        let now = self
            .now
            .filter(|now| now.parse::<u64>().is_ok())
            .ok_or(INTERNAL)?;
        if !valid_callback(callback) {
            return Ok(self.failure("failed", MALFORMED, "", false));
        }
        let (path, mut query, response) = match preparation {
            Preparation::Status => (STATUS_PATH, BTreeMap::new(), Response::Status),
            Preparation::Challenge => (
                CHALLENGE_PATH,
                BTreeMap::from([
                    ("username", self.username.to_owned()),
                    ("ip", self.client_ip.to_owned()),
                ]),
                Response::Challenge,
            ),
            Preparation::Login { challenge } => {
                let Some(credential) = self.credential.filter(|value| !value.is_empty()) else {
                    return Ok(self.failure("blocked", "CRED_MISSING", "", false));
                };
                let n = "200";
                let kind = "1";
                let fields = crypto::derive(
                    self.username,
                    credential,
                    self.client_ip,
                    self.acid,
                    &challenge,
                    n,
                    kind,
                );
                (
                    LOGIN_PATH,
                    BTreeMap::from([
                        ("action", "login".to_owned()),
                        ("username", self.username.to_owned()),
                        ("password", fields.password),
                        ("info", fields.info),
                        ("chksum", fields.checksum),
                        ("ac_id", self.acid.to_owned()),
                        ("ip", self.client_ip.to_owned()),
                        ("n", n.to_owned()),
                        ("type", kind.to_owned()),
                        ("enc_ver", "srun_bx1".to_owned()),
                        ("double_stack", "0".to_owned()),
                    ]),
                    Response::Login,
                )
            }
            Preparation::Confirmation { server_code } => (
                STATUS_PATH,
                BTreeMap::new(),
                Response::Confirmation { server_code },
            ),
        };
        query.insert("callback", callback.to_owned());
        query.insert("_", now.to_owned());
        Ok(json!({
            "command": "request",
            "step": Step::Receive {
                request: response,
                callback: callback.to_owned(),
            },
            "path": path,
            "query": query,
        }))
    }

    fn receive(&self, request: Response, callback: &str) -> Result<Value, String> {
        if let Some(code) = self.transport_error {
            let (outcome, code, retryable) = match code {
                CANCELLED => ("cancelled", CANCELLED, false),
                TLS_FAILED => ("blocked", TLS_FAILED, false),
                PROXY_INTERCEPTED => ("blocked", PROXY_INTERCEPTED, false),
                TIMEOUT => ("failed", TIMEOUT, true),
                "NET_DNS_FAILED" => ("failed", "NET_DNS_FAILED", true),
                _ => ("failed", INTERNAL, false),
            };
            return Ok(self.failure(outcome, code, "", retryable));
        }

        match self.status_code.ok_or(INTERNAL)? {
            200..=299 => {}
            300..=399 => return Ok(self.failure("blocked", PROXY_INTERCEPTED, "", false)),
            500..=599 => return Ok(self.failure("failed", TIMEOUT, "", true)),
            _ => {
                let code = match request {
                    Response::Status => UNKNOWN,
                    Response::Challenge => CHALLENGE_FAILED,
                    _ => NOT_CONFIRMED,
                };
                return Ok(self.failure("failed", code, "", false));
            }
        }

        if self.body_oversized {
            return Ok(self.failure("failed", MALFORMED, "", true));
        }
        let payload = match decode_base64_body(self.body.ok_or(INTERNAL)?)
            .and_then(|body| parse_jsonp(&body, callback))
        {
            Ok(payload) => payload,
            Err(_) => return Ok(self.failure("failed", MALFORMED, "", true)),
        };
        let server_code = response_code(&payload);

        match request {
            Response::Status => Ok(self.status(&payload, server_code)),
            Response::Challenge => {
                let challenge = field(&payload, "challenge");
                if server_code != "ok" || challenge.is_empty() {
                    return Ok(self.failure("failed", CHALLENGE_FAILED, server_code, false));
                }
                if ipv4(field(&payload, "client_ip")) != ipv4(self.client_ip) {
                    return Ok(self.failure("blocked", CONFIG_CONFLICT, "", false));
                }
                Ok(prepare(Preparation::Login {
                    challenge: challenge.to_owned(),
                }))
            }
            Response::Login => {
                if matches!(server_code, "ok" | ALREADY_ONLINE) {
                    return Ok(prepare(Preparation::Confirmation {
                        server_code: server_code.to_owned(),
                    }));
                }
                Ok(self.failure("failed", login_error(server_code), server_code, false))
            }
            Response::Confirmation { server_code: ack } => {
                let status = self.status(&payload, server_code);
                if status["state"] != "online" || status["account_match"] != true {
                    return Ok(self.failure("failed", NOT_CONFIRMED, &ack, true));
                }
                Ok(json!({
                    "command": "finish",
                    "outcome": if ack == ALREADY_ONLINE { "unchanged" } else { "succeeded" },
                    "state": "online",
                    "account_match": true,
                    "client_ip": status["client_ip"],
                    "acid": self.acid,
                    "server_code": ack,
                }))
            }
        }
    }

    fn status(&self, payload: &BTreeMap<String, Value>, server_code: &str) -> Value {
        let online_ip = field(payload, "online_ip");
        let account = first_value(payload, &["user_name", "username"]);
        if server_code == "ok" && ipv4(online_ip).is_some() {
            let account_match = if account.is_empty() || self.username.is_empty() {
                None
            } else {
                Some(account == self.username && ipv4(online_ip) == ipv4(self.client_ip))
            };
            return json!({
                "command": "finish",
                "state": "online",
                "account_match": account_match,
                "client_ip": online_ip,
                "product": field(payload, "products_name"),
                "server_code": server_code,
            });
        }
        if matches!(server_code, "not_online_error" | "not_online" | "offline")
            && online_ip.is_empty()
        {
            return json!({
                "command": "finish",
                "state": "offline",
                "server_code": server_code,
            });
        }
        self.failure("failed", UNKNOWN, server_code, false)
    }

    fn failure(&self, outcome: &str, code: &str, server_code: &str, retryable: bool) -> Value {
        if matches!(self.action, Action::Status) {
            return json!({
                "command": "finish",
                "state": if matches!(outcome, "blocked" | "cancelled") { "blocked" } else { "unknown" },
                "error_code": code,
                "server_code": server_code,
                "retryable": retryable,
            });
        }
        self.auth_failure(outcome, code, server_code, retryable)
    }

    fn auth_failure(&self, outcome: &str, code: &str, server_code: &str, retryable: bool) -> Value {
        json!({
            "command": "finish",
            "outcome": outcome,
            "state": "unknown",
            "error_code": code,
            "server_code": server_code,
            "retryable": retryable,
            "client_ip": self.client_ip,
            "acid": self.acid,
        })
    }
}

fn prepare(request: Preparation) -> Value {
    let credential_required = matches!(&request, Preparation::Login { .. });
    json!({
        "command": "prepare",
        "step": Step::Prepare { request },
        "credential_required": credential_required,
    })
}

fn field<'a>(payload: &'a BTreeMap<String, Value>, name: &str) -> &'a str {
    payload.get(name).and_then(Value::as_str).unwrap_or("")
}

fn first_value<'a>(payload: &'a BTreeMap<String, Value>, names: &[&str]) -> &'a str {
    names
        .iter()
        .map(|name| field(payload, name))
        .find(|value| !value.is_empty())
        .unwrap_or("")
}

fn response_code(payload: &BTreeMap<String, Value>) -> &str {
    let code = first_value(payload, &["error", "res"]);
    if code.len() <= 64
        && code
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
    {
        code
    } else {
        ""
    }
}

fn login_error(server_code: &str) -> &str {
    match server_code {
        "E2531" | "password_error" => "AUTH_BAD_PASSWORD",
        "user_not_exists" => "AUTH_ACCOUNT_NOT_FOUND",
        "auth_error" => "AUTH_ACCOUNT_BLOCKED",
        "product_error" => "AUTH_PRODUCT_SUFFIX_INVALID",
        "users_limit" => "AUTH_DEVICE_LIMIT",
        _ => NOT_CONFIRMED,
    }
}

#[cfg(test)]
mod tests {
    use base64::engine::general_purpose::STANDARD;
    use base64::Engine;

    use super::*;
    use crate::teaching::dispatch;

    fn next(step: Option<&Value>, args: Value) -> Value {
        let mut input = json!({
            "action": "login",
            "step": step.map_or_else(|| json!({"phase": "start"}), |value| value["step"].clone()),
            "portal_url": "https://net.szu.edu.cn/srun_portal_pc",
            "allowed_hosts": ["net.szu.edu.cn"],
            "verified": true,
            "source_ip": "198.51.100.27",
            "client_ip": "198.51.100.27",
            "acid": "5",
            "username": "student-REDACTED@hlw",
            "cancelled": false,
        });
        input
            .as_object_mut()
            .unwrap()
            .extend(args.as_object().unwrap().clone());
        dispatch("flow", &input).unwrap()
    }

    fn offline_response(body: &[u8]) -> Value {
        json!({ "status_code": 200, "body": STANDARD.encode(body) })
    }

    #[test]
    fn teaching_flow_checks_every_phase_and_never_reauthenticates_on_already_online() {
        let start = next(None, json!({}));
        assert_eq!(start["credential_required"], false);
        let challenge = next(
            Some(&start),
            json!({"callback": "_szu_cb_7f31", "now": "1"}),
        );
        assert_eq!(challenge["path"], CHALLENGE_PATH);
        assert!(challenge["query"]["password"].is_null());
        let redirect = next(Some(&challenge), json!({"status_code": 302}));
        assert_eq!(redirect["outcome"], "blocked");
        assert_eq!(redirect["error_code"], PROXY_INTERCEPTED);
        let tls_failure = next(Some(&challenge), json!({ "transport_error": TLS_FAILED }));
        assert_eq!(tls_failure["error_code"], TLS_FAILED);
        assert_eq!(tls_failure["retryable"], false);
        let conflicting = next(
            Some(&challenge),
            offline_response(br#"_szu_cb_7f31({"res":"ok","challenge":"synthetic","client_ip":"198.51.100.55"})"#),
        );
        assert_eq!(conflicting["error_code"], CONFIG_CONFLICT);
        assert!(conflicting["credential_required"].is_null());
        let prepare_login = next(
            Some(&challenge),
            offline_response(include_bytes!(
                "../../../../protocol-spec/fixtures/challenge_success.jsonp"
            )),
        );
        assert_eq!(prepare_login["credential_required"], true);
        let cancelled = next(Some(&prepare_login), json!({"cancelled": true}));
        assert_eq!(cancelled["outcome"], "cancelled");
        let login = next(
            Some(&prepare_login),
            json!({
                "callback": "_szu_cb_221a",
                "now": "2",
                "credential": "synthetic-only",
            }),
        );
        assert_eq!(login["path"], LOGIN_PATH);
        assert!(login["query"]["password"]
            .as_str()
            .unwrap()
            .starts_with("{MD5}"));
        let prepare_status = next(
            Some(&login),
            offline_response(include_bytes!(
                "../../../../protocol-spec/fixtures/already_online.jsonp"
            )),
        );
        let status = next(
            Some(&prepare_status),
            json!({"callback": "_szu_cb_9001", "now": "3"}),
        );
        assert_eq!(status["path"], STATUS_PATH);
        let mismatched = next(Some(&status), offline_response(
            br#"_szu_cb_9001({"error":"ok","user_name":"student-REDACTED@hlw","online_ip":"198.51.100.55"})"#,
        ));
        assert_eq!(mismatched["error_code"], NOT_CONFIRMED);
        let no_online_ip = next(
            Some(&status),
            offline_response(br#"_szu_cb_9001({"error":"ok","user_name":"student-REDACTED@hlw","client_ip":"198.51.100.27"})"#),
        );
        assert_eq!(no_online_ip["error_code"], NOT_CONFIRMED);
        let confirmed = next(
            Some(&status),
            offline_response(include_bytes!(
                "../../../../protocol-spec/fixtures/status_online.jsonp"
            )),
        );
        assert_eq!(confirmed["outcome"], "unchanged");
    }
}
