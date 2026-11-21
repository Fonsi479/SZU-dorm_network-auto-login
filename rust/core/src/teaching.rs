use std::collections::{BTreeMap, BTreeSet};
use std::net::Ipv4Addr;
use std::sync::LazyLock;

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use encoding_rs::GB18030;
use regex::Regex;
use serde::Deserialize;
use serde_json::{json, Value};
use url::Url;

mod crypto;
mod flow;

const MAX_JSONP_BYTES: usize = 64 * 1_024;
const PORTAL_IDENTITY: &str = "ENV_PORTAL_IDENTITY_UNVERIFIED";
const SOURCE_ROUTE: &str = "ENV_SOURCE_ROUTE_UNVERIFIED";
const CONFIG_CONFLICT: &str = "SRUN_CONFIG_CONFLICT";
const MISSING_ACID: &str = "SRUN_CONFIG_MISSING_ACID";
const MISSING_IP: &str = "SRUN_CONFIG_MISSING_IP";
const MALFORMED: &str = "SRUN_JSONP_MALFORMED";

#[derive(Deserialize)]
struct DiscoveryInput<'a> {
    portal_url: &'a str,
    html: &'a str,
    source_ip: &'a str,
    allowed_hosts: Vec<&'a str>,
    #[serde(default)]
    portal_identity_verified: Option<bool>,
    #[serde(default)]
    source_route_bound: Option<bool>,
}

pub(crate) fn dispatch(op: &str, args: &Value) -> Result<Value, String> {
    match op {
        "discover" | "probe" => {
            let input = parse::<DiscoveryInput<'_>>(args)?;
            let portal = verify_portal(input.portal_url, &input.allowed_hosts)?;
            if op == "probe" {
                if input.portal_identity_verified != Some(true) {
                    return Err(PORTAL_IDENTITY.into());
                }
                if input.source_route_bound != Some(true) || ipv4(input.source_ip).is_none() {
                    return Err(SOURCE_ROUTE.into());
                }
            }
            discover(&portal, input.html, input.source_ip)
        }
        "decode_jsonp" => Ok(json!({
            "payload": parse_jsonp(&decode_body(args)?, text_arg(args, "callback")?)?
        })),
        "flow" => flow::run(parse(args)?),
        "derive" | "info_json" | "hmac_md5" | "sha1" | "xencode" | "custom_base64" => {
            crypto::dispatch(op, args)
        }
        _ => Err("INTERNAL_ERROR".into()),
    }
}

fn parse<'a, T: Deserialize<'a>>(args: &'a Value) -> Result<T, String> {
    T::deserialize(args).map_err(|_| "INTERNAL_ERROR".into())
}

fn text_arg<'a>(args: &'a Value, key: &str) -> Result<&'a str, String> {
    args.get(key)
        .and_then(Value::as_str)
        .ok_or_else(|| "INTERNAL_ERROR".into())
}

fn verify_portal(input: &str, allowed_hosts: &[&str]) -> Result<Url, String> {
    let portal = Url::parse(input).map_err(|_| PORTAL_IDENTITY)?;
    if portal.scheme() != "https"
        || portal.port_or_known_default() != Some(443)
        || !portal.username().is_empty()
        || portal.password().is_some()
        || !portal
            .host_str()
            .is_some_and(|host| allowed_hosts.contains(&host))
    {
        return Err(PORTAL_IDENTITY.into());
    }
    Ok(portal)
}

fn discover(portal: &Url, html: &str, source_ip: &str) -> Result<Value, String> {
    static PAGE_VALUES: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(
            r#"(?i)(?:^|[^\w])["']?(acid|ac_id|ip|client_ip|user_ip|wlanuserip)["']?\s*[:=]\s*["']?([0-9][0-9.a-z:_+%-]*)"#,
        )
        .expect("valid SRun configuration pattern")
    });

    let mut acids = BTreeSet::new();
    let mut ips = BTreeSet::new();
    let mut evidence = BTreeSet::new();
    let mut record = |key: &str, value: &str, source: &str| -> Result<(), String> {
        match key {
            "acid" | "ac_id" => {
                let value = value.trim();
                if !valid_acid(value) {
                    return Err(MISSING_ACID.into());
                }
                acids.insert(value.to_owned());
                evidence.insert(format!("{source}:acid"));
            }
            "ip" | "client_ip" | "user_ip" | "wlanuserip" => {
                ips.insert(ipv4(value).ok_or(MISSING_IP)?);
                evidence.insert(format!("{source}:ip"));
            }
            _ => {}
        }
        Ok(())
    };

    for (key, value) in portal.query_pairs() {
        record(&key.to_ascii_lowercase(), &value, "url")?;
    }
    for field in PAGE_VALUES.captures_iter(html) {
        record(&field[1].to_ascii_lowercase(), &field[2], "html")?;
    }
    if !source_ip.is_empty() {
        record("ip", source_ip, "route")?;
    }
    if acids.len() > 1 || ips.len() > 1 {
        return Err(CONFIG_CONFLICT.into());
    }
    let acid = acids.pop_first().ok_or(MISSING_ACID)?;
    let client_ip = ips.pop_first().ok_or(MISSING_IP)?;
    Ok(json!({
        "acid": acid,
        "client_ip": client_ip.to_string(),
        "portal_host": portal.host_str(),
        "evidence": evidence,
    }))
}

fn valid_acid(value: &str) -> bool {
    value.len() <= 8
        && value.bytes().all(|byte| byte.is_ascii_digit())
        && value.parse::<u32>().is_ok_and(|acid| acid > 0)
}

fn ipv4(value: &str) -> Option<Ipv4Addr> {
    value.trim().parse().ok()
}

fn decode_body(args: &Value) -> Result<Vec<u8>, String> {
    if args["body_oversized"].as_bool().unwrap_or(false) {
        return Err(MALFORMED.into());
    }
    decode_base64_body(text_arg(args, "body")?)
}

fn decode_base64_body(encoded: &str) -> Result<Vec<u8>, String> {
    if encoded.len() > MAX_JSONP_BYTES.div_ceil(3) * 4 {
        return Err(MALFORMED.into());
    }
    let body = STANDARD.decode(encoded).map_err(|_| MALFORMED)?;
    if body.len() > MAX_JSONP_BYTES {
        return Err(MALFORMED.into());
    }
    Ok(body)
}

fn parse_jsonp(body: &[u8], callback: &str) -> Result<BTreeMap<String, Value>, String> {
    if !valid_callback(callback) {
        return Err(MALFORMED.into());
    }
    let decoded;
    let body = match std::str::from_utf8(body) {
        Ok(body) => body,
        Err(_) => {
            decoded = GB18030
                .decode_without_bom_handling_and_without_replacement(body)
                .ok_or(MALFORMED)?;
            decoded.as_ref()
        }
    };
    let body = body
        .trim()
        .strip_prefix(callback)
        .and_then(|value| value.strip_prefix('('))
        .ok_or(MALFORMED)?;
    let body = body.trim_end();
    let body = body.strip_suffix(';').unwrap_or(body).trim_end();
    let payload = body.strip_suffix(')').ok_or(MALFORMED)?.trim();
    serde_json::from_str(payload).map_err(|_| MALFORMED.into())
}

fn valid_callback(callback: &str) -> bool {
    let mut bytes = callback.bytes();
    bytes.next().is_some_and(|first| {
        (first.is_ascii_alphabetic() || matches!(first, b'_' | b'$'))
            && bytes.all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'$'))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn jsonp_parser_accepts_inner_whitespace_and_rejects_trailing_script() {
        let input = b"cb( {\"error\":\"ok\"} ); ";
        assert_eq!(parse_jsonp(input, "cb").unwrap()["error"], "ok");
        assert!(parse_jsonp(b"cb({}); other({})", "cb").is_err());
        assert!(parse_jsonp(b"cb(null)", "cb").is_err());
        assert!(parse_jsonp(b"cb([])", "cb").is_err());
        assert!(parse_jsonp(b"cb({})", "c").is_err());
    }

    #[test]
    fn discovery_checks_bound_ipv4_and_verified_https_origin() {
        let allowed = ["net.szu.edu.cn"];
        let url = verify_portal("https://net.szu.edu.cn/?ac_id=5", &allowed).unwrap();
        assert_eq!(discover(&url, "", "198.51.100.27").unwrap()["acid"], "5");
        assert_eq!(
            discover(&url, "var CONFIG = {acid: '17'}", "198.51.100.27").unwrap_err(),
            CONFIG_CONFLICT
        );
        assert!(verify_portal("http://net.szu.edu.cn/", &allowed).is_err());
        assert!(verify_portal("https://net.szu.edu.cn:8443/", &allowed).is_err());
    }
}
