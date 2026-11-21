//! Shared JSON CLI request validation and secret-field rejection.
use serde_json::{json, Value};

const ALLOWED_KEYS: &[&str] = &[
    "schemaVersion",
    "requestId",
    "command",
    "provider",
    "interactive",
    "timeoutSeconds",
];

const FORBIDDEN_KEYS: &[&str] = &[
    "password",
    "passwd",
    "pass",
    "secret",
    "token",
    "cookie",
    "authorization",
    "credential",
    "credentialvalue",
    "keychain",
    "user_password",
];

const COMMANDS: &[&str] = &[
    "status",
    "check",
    "login",
    "force-login",
    "force-login-now",
    "logout",
    "pause",
    "resume",
    "enable-probe",
    "disable-probe",
    "probe-every-30-seconds",
    "probe-every-60-seconds",
    "probe-every-120-seconds",
    "probe-every-300-seconds",
    "open-settings",
    "diagnostics",
];

const PROVIDERS: &[&str] = &["auto", "dorm", "teaching"];

pub(crate) fn dispatch(op: &str, args: &Value) -> Result<Value, String> {
    if op != "validate_request" {
        return Err("CORE_UNKNOWN_OPERATION".into());
    }
    let request = &args["request"];
    let Some(object) = request.as_object() else {
        return Ok(invalid("request must be one JSON object"));
    };
    if contains_forbidden_key(request) {
        return Ok(invalid("secret-bearing fields are forbidden"));
    }
    if object.keys().any(|key| !ALLOWED_KEYS.contains(&key.as_str())) {
        return Ok(invalid("request contains unsupported fields"));
    }
    if object.get("schemaVersion").and_then(Value::as_i64) != Some(1) {
        return Ok(invalid("unsupported schema version"));
    }
    let request_id = object
        .get("requestId")
        .and_then(Value::as_str)
        .unwrap_or("");
    if request_id.is_empty() || request_id.len() > 128 {
        return Ok(invalid("requestId is required"));
    }
    let command = object.get("command").and_then(Value::as_str).unwrap_or("");
    if !COMMANDS.contains(&command) {
        return Ok(invalid("unsupported command"));
    }
    let provider = object
        .get("provider")
        .map(|value| value.as_str().unwrap_or(""))
        .unwrap_or("auto");
    if !PROVIDERS.contains(&provider) {
        return Ok(invalid("unsupported provider"));
    }
    if let Some(interactive) = object.get("interactive") {
        if !interactive.is_boolean() {
            return Ok(invalid("interactive must be a boolean"));
        }
    }
    let timeout = match object.get("timeoutSeconds") {
        None => 15.0,
        Some(value) if value.is_boolean() => return Ok(invalid("timeoutSeconds is invalid")),
        Some(value) => match value.as_f64() {
            Some(seconds) if seconds.is_finite() && (1.0..=120.0).contains(&seconds) => seconds,
            _ => return Ok(invalid("timeoutSeconds is invalid")),
        },
    };
    Ok(json!({
        "valid": true,
        "requestId": request_id,
        "command": command,
        "provider": provider,
        "interactive": object.get("interactive").and_then(Value::as_bool).unwrap_or(false),
        "timeoutSeconds": timeout,
    }))
}

fn contains_forbidden_key(value: &Value) -> bool {
    match value {
        Value::Object(map) => map.iter().any(|(key, item)| {
            let lowered = key.to_ascii_lowercase();
            FORBIDDEN_KEYS.contains(&lowered.as_str())
                || lowered.contains("password")
                || lowered.contains("secret")
                || lowered.contains("token")
                || contains_forbidden_key(item)
        }),
        Value::Array(items) => items.iter().any(contains_forbidden_key),
        _ => false,
    }
}

fn invalid(reason: &str) -> Value {
    json!({
        "valid": false,
        "error_code": "CFG_INVALID",
        "reason": reason,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_secret_fields_and_accepts_valid_requests() {
        let rejected = dispatch(
            "validate_request",
            &json!({"request": {"schemaVersion": 1, "requestId": "r1", "command": "status", "password": "no"}}),
        )
        .unwrap();
        assert_eq!(rejected["valid"], false);
        assert_eq!(rejected["error_code"], "CFG_INVALID");

        let valid = dispatch(
            "validate_request",
            &json!({"request": {"schemaVersion": 1, "requestId": "r2", "command": "status"}}),
        )
        .unwrap();
        assert_eq!(valid["valid"], true);
        assert_eq!(valid["provider"], "auto");
        assert_eq!(valid["timeoutSeconds"], 15.0);
    }
}
