use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use hmac::{Hmac, Mac};
use md5::Md5;
use serde_json::{json, Value};
use sha1::{Digest, Sha1};
use zeroize::Zeroizing;

use super::text_arg;

const STANDARD_ALPHABET: &str = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
pub(super) const SRUN_ALPHABET: &str =
    "LVoJPiCN2R8G90yg+hmFHuacZ1OWMnrsSTXkYpUq/3dlbfKwv6xztjI7DeBE45QA";

pub(super) struct Fields {
    pub info_json: Zeroizing<String>,
    pub hmac_md5: String,
    pub password: String,
    pub info: String,
    pub checksum: String,
}

pub(super) fn derive(
    username: &str,
    password: &str,
    ip: &str,
    acid: &str,
    challenge: &str,
    n: &str,
    kind: &str,
) -> Fields {
    let hmac_md5 = hmac_md5(password, challenge);
    let info_json = Zeroizing::new(info_json(username, password, ip, acid));
    let info = format!(
        "{{SRBX1}}{}",
        srun_base64(&xencode(&info_json, challenge), SRUN_ALPHABET.chars())
    );
    let mut checksum_input = Zeroizing::new(String::new());
    for field in [username, &hmac_md5, acid, ip, n, kind, &info] {
        checksum_input.push_str(challenge);
        checksum_input.push_str(field);
    }
    Fields {
        info_json,
        password: format!("{{MD5}}{hmac_md5}"),
        checksum: sha1(&checksum_input),
        hmac_md5,
        info,
    }
}

fn info_json(username: &str, password: &str, ip: &str, acid: &str) -> String {
    // Field order is required by BX1.
    format!(
        r#"{{"username":{},"password":{},"ip":{},"acid":{},"enc_ver":"srun_bx1"}}"#,
        json!(username),
        json!(password),
        json!(ip),
        json!(acid),
    )
}

fn hmac_md5(password: &str, challenge: &str) -> String {
    let mut mac =
        Hmac::<Md5>::new_from_slice(challenge.as_bytes()).expect("HMAC accepts every key size");
    mac.update(password.as_bytes());
    format!("{:x}", mac.finalize().into_bytes())
}

fn sha1(value: &str) -> String {
    format!("{:x}", Sha1::digest(value.as_bytes()))
}

fn words(value: &[u8]) -> impl Iterator<Item = u32> + '_ {
    value.chunks(4).map(|chunk| {
        let mut bytes = [0_u8; 4];
        bytes[..chunk.len()].copy_from_slice(chunk);
        u32::from_le_bytes(bytes)
    })
}

fn xencode(message: &str, key: &str) -> Vec<u8> {
    if message.is_empty() {
        return Vec::new();
    }
    let mut values = Zeroizing::new(words(message.as_bytes()).collect::<Vec<_>>());
    values.push(message.len() as u32);
    let mut key_words = Zeroizing::new([0_u32; 4]);
    for (slot, word) in key_words.iter_mut().zip(words(key.as_bytes())) {
        *slot = word;
    }
    let last = values.len() - 1;
    let mut z = values[last];
    let mut sum = 0_u32;
    for _ in 0..(6 + 52 / values.len()) {
        sum = sum.wrapping_add(0x9e37_79b9);
        let e = ((sum >> 2) & 3) as usize;
        for index in 0..values.len() {
            let y = values[(index + 1) % values.len()];
            let first = (z >> 5) ^ (y << 2);
            let second = ((y >> 3) ^ (z << 4)) ^ (sum ^ y);
            let mixed = first
                .wrapping_add(second)
                .wrapping_add(key_words[(index & 3) ^ e] ^ z);
            values[index] = values[index].wrapping_add(mixed);
            z = values[index];
        }
    }
    // The appended plaintext length word also becomes ciphertext.
    values.iter().copied().flat_map(u32::to_le_bytes).collect()
}

fn srun_base64<T: std::fmt::Display>(
    bytes: &[u8],
    alphabet: impl IntoIterator<Item = T>,
) -> String {
    use std::fmt::Write as _;

    let substitutions = alphabet.into_iter().collect::<Vec<_>>();
    let mut result = String::new();
    for character in STANDARD.encode(bytes).chars() {
        if let Some(index) = STANDARD_ALPHABET.find(character) {
            write!(&mut result, "{}", substitutions[index]).expect("writing to String");
        } else {
            result.push(character);
        }
    }
    result
}

pub(super) fn dispatch(op: &str, args: &Value) -> Result<Value, String> {
    let text = |name| text_arg(args, name);
    match op {
        "derive" => {
            let fields = derive(
                text("username")?,
                text("password")?,
                text("ip")?,
                text("acid")?,
                text("challenge")?,
                text("n")?,
                text("type")?,
            );
            Ok(json!({
                "info_json": fields.info_json.as_str(),
                "hmac_md5": fields.hmac_md5,
                "password": fields.password,
                "info": fields.info,
                "checksum": fields.checksum,
            }))
        }
        "info_json" => Ok(json!({
            "value": info_json(text("username")?, text("password")?, text("ip")?, text("acid")?)
        })),
        "hmac_md5" => Ok(json!({ "value": hmac_md5(text("password")?, text("challenge")?) })),
        "sha1" => Ok(json!({ "value": sha1(text("value")?) })),
        "xencode" => Ok(json!({
            "value": STANDARD.encode(xencode(text("message")?, text("key")?))
        })),
        "custom_base64" => {
            let bytes = STANDARD
                .decode(text("bytes")?)
                .map_err(|_| "INTERNAL_ERROR")?;
            let value = if let Some(alphabet) = args.get("alphabet") {
                let alphabet = super::parse::<Vec<&str>>(alphabet)?;
                if alphabet.len() != 64 {
                    return Err("INTERNAL_ERROR".into());
                }
                srun_base64(&bytes, alphabet)
            } else {
                srun_base64(&bytes, SRUN_ALPHABET.chars())
            };
            Ok(json!({ "value": value }))
        }
        _ => Err("INTERNAL_ERROR".into()),
    }
}
