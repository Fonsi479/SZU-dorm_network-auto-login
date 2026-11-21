//! Unified log and diagnostic redaction shared by macOS and Windows.
use regex::Regex;
use serde_json::{json, Value};
use std::sync::LazyLock;

static FIELD_PATTERNS: LazyLock<Vec<(Regex, &'static str)>> = LazyLock::new(|| {
    vec![
        (
            Regex::new(r"(?i)\{(?:MD5|SRBX1)\}[^\s,;}&]+").unwrap(),
            "{MASK}",
        ),
        (
            Regex::new(
                r#"(?i)(["']?(?:challenge|info|chksum|checksum|ssid)["']?\s*[:=：]\s*["']?)[^"'\s,;}&)]+"#,
            )
            .unwrap(),
            "$1{MASK}",
        ),
        (
            Regex::new(r"(?i)\b(https?://[^\s?)]+)\?[^\s)]+").unwrap(),
            "$1?{MASK}",
        ),
        (
            Regex::new(r"(?i)/(?:eportal/portal/login|cgi-bin/(?:get_challenge|srun_portal|rad_user_info))\?[^\s)]+")
                .unwrap(),
            "[login_url_redacted]",
        ),
        (
            Regex::new(r"(?i)((?:proxy-)?authorization\s*[:=]\s*)(?:bearer\s+)?[^\r\n]+").unwrap(),
            "$1{MASK}",
        ),
        (
            Regex::new(r"(?i)((?:set-)?cookie\s*[:=]\s*)[^\r\n]+").unwrap(),
            "$1{MASK}",
        ),
        (
            Regex::new(
                r#"(?i)(["']?(?:token|api[-_]?key|client[-_]?secret|user[-_]?password|password|user[-_]?account|username|user_name)["']?\s*[:=]\s*["']?)[^"'\s,;}&)]+"#,
            )
            .unwrap(),
            "$1{MASK}",
        ),
        (
            Regex::new(r"(?i)([?&](?:token|user_password|password|user_account)=)[^&#\s]+").unwrap(),
            "$1{MASK}",
        ),
        (
            Regex::new(r"(?i)((?:request[-_]?body|response[-_]?body|portal[-_]?response)\s*[:=]\s*)[^\r\n]+")
                .unwrap(),
            "$1{MASK}",
        ),
        (
            Regex::new(r"(?i)(bearer\s+)[A-Za-z0-9._~+/=-]{8,}").unwrap(),
            "$1{MASK}",
        ),
        (
            Regex::new(
                r#"(?i)(["']?(?:online_ip|v46ip|ss5|v4ip|olip|source[_-]?ip|online_mac|ss4|olmac|nas_ip|wlan_user_ip|wlan_user_mac|wlanacip|wlan_ac_ip|ac_ip|nasname|wlan_ac_name)["']?\s*[:=：]\s*["']?)[^,;\s"'\]}]+"#,
            )
            .unwrap(),
            "$1[device_id_redacted]",
        ),
        (
            Regex::new(r"\b(?:\d{1,3}\.){3}\d{1,3}\b").unwrap(),
            "[IP REDACTED]",
        ),
    ]
});

pub(crate) fn dispatch(op: &str, args: &Value) -> Result<Value, String> {
    if op != "text" {
        return Err("CORE_UNKNOWN_OPERATION".into());
    }
    let input = args["text"].as_str().unwrap_or("");
    let password = args["password"].as_str();
    let home = args["home_dir"].as_str();
    let max_length = args["max_length"].as_u64().map(|value| value as usize);
    let mask = args["mask"].as_str().filter(|value| !value.is_empty()).unwrap_or("[REDACTED]");
    let output = redact_text(input, password, home, max_length, mask);
    Ok(json!({ "text": output }))
}

pub(crate) fn redact_text(
    input: &str,
    password: Option<&str>,
    home_dir: Option<&str>,
    max_length: Option<usize>,
    mask: &str,
) -> String {
    let mut output = input.to_owned();
    if let Some(secret) = password.filter(|secret| !secret.is_empty()) {
        output = output.replace(secret, mask);
    }
    for (pattern, replacement) in FIELD_PATTERNS.iter() {
        let target = if replacement.contains("{MASK}") {
            replacement.replace("{MASK}", mask)
        } else {
            (*replacement).to_owned()
        };
        output = pattern.replace_all(&output, target.as_str()).into_owned();
    }
    if let Some(home) = home_dir.filter(|home| !home.is_empty() && *home != "/") {
        output = output.replace(home, "~");
    }
    if let Some(limit) = max_length {
        if output.chars().count() > limit {
            output = output.chars().take(limit).collect();
        }
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_secrets_srun_fields_urls_and_ips_without_truncating_diagnostics() {
        let long = format!(
            "challenge=abc123 info={{SRBX1}}xyz password={{MD5}}deadbeef \
             url=http://172.30.255.42:801/eportal/portal/login?user_account=481505&user_password=my-secret-pw \
             ssid=SZU_PRIVATE source_ip=172.24.59.154 online_mac=aabbccddeeff {}",
            "x".repeat(2500)
        );
        let full = redact_text(&long, Some("my-secret-pw"), Some("/Users/test"), None, "[REDACTED]");
        assert!(full.len() > 2000);
        for forbidden in [
            "abc123",
            "xyz",
            "deadbeef",
            "481505",
            "my-secret-pw",
            "SZU_PRIVATE",
            "172.24.59.154",
            "aabbccddeeff",
        ] {
            assert!(!full.contains(forbidden), "leaked {forbidden}");
        }
        let capped = redact_text(&long, Some("my-secret-pw"), None, Some(2000), "[REDACTED]");
        assert_eq!(capped.chars().count(), 2000);
    }
}
