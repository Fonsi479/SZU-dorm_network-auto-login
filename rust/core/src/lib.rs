//! In-process protocol engine. Platform adapters own sockets, clocks and credentials.
mod cli;
mod config;
mod coordinator;
mod dorm;
mod environment;
mod redact;
mod scheduler;
mod teaching;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{panic, ptr, slice};
use zeroize::Zeroize;

const MAX_ENVELOPE_BYTES: usize = 8 * 1024 * 1024;

#[derive(Deserialize)]
struct Request {
    op: String,
    args: Value,
}

fn clear_strings(value: &mut Value) {
    match value {
        Value::String(text) => text.zeroize(),
        Value::Array(values) => values.iter_mut().for_each(clear_strings),
        Value::Object(fields) => fields.values_mut().for_each(clear_strings),
        _ => {}
    }
}

impl Drop for Request {
    fn drop(&mut self) {
        clear_strings(&mut self.args);
    }
}

#[derive(Serialize)]
#[serde(untagged)]
enum Reply<'a> {
    Success { ok: bool, value: &'a Value },
    Error { ok: bool, error: &'a str },
}

fn handle(bytes: &[u8]) -> Result<Value, String> {
    let request: Request = serde_json::from_slice(bytes).map_err(|_| "CORE_INVALID_REQUEST")?;
    let Request { op, args } = &request;
    if !args.is_object() {
        return Err("CORE_INVALID_REQUEST".into());
    }
    if op == "health" {
        return Ok(json!({"abiVersion": 1}));
    }
    let (module, operation) = op.split_once('.').ok_or("CORE_UNKNOWN_OPERATION")?;
    match module {
        "cli" => cli::dispatch(operation, args),
        "config" => config::dispatch(operation, args),
        "coordinator" => coordinator::dispatch(operation, args),
        "dorm" => dorm::dispatch(operation, args),
        "environment" => environment::dispatch(operation, args),
        "redact" => redact::dispatch(operation, args),
        "scheduler" => scheduler::dispatch(operation, args),
        "teaching" => teaching::dispatch(operation, args),
        _ => Err("CORE_UNKNOWN_OPERATION".into()),
    }
}

/// Execute one request. Never borrow host memory beyond this call.
///
/// # Safety
/// `output_len` must be writable. A non-null `input` must refer to
/// `input_len` readable bytes and must not alias `output_len`.
#[no_mangle]
pub unsafe extern "C" fn szu_core_call(
    input: *const u8,
    input_len: usize,
    output_len: *mut usize,
) -> *mut u8 {
    if output_len.is_null() {
        return ptr::null_mut();
    }
    unsafe { output_len.write(0) };
    let mut result = if input.is_null() || input_len > MAX_ENVELOPE_BYTES {
        Err("CORE_INVALID_REQUEST".into())
    } else {
        let bytes = unsafe { slice::from_raw_parts(input, input_len) };
        panic::catch_unwind(|| handle(bytes)).unwrap_or_else(|_| Err("CORE_INTERNAL".into()))
    };
    let envelope = match &result {
        Ok(value) => Reply::Success { ok: true, value },
        Err(error) => Reply::Error { ok: false, error },
    };
    let encoded = serde_json::to_vec(&envelope);
    if let Ok(value) = &mut result {
        clear_strings(value);
    }
    let Ok(bytes) = encoded else {
        return ptr::null_mut();
    };
    let output = bytes.into_boxed_slice();
    unsafe { output_len.write(output.len()) };
    Box::into_raw(output).cast::<u8>()
}

/// # Safety
/// Free only the unmodified pointer and length returned by `szu_core_call`,
/// at most once, after every reader has finished.
#[no_mangle]
pub unsafe extern "C" fn szu_core_free(output: *mut u8, output_len: usize) {
    if !output.is_null() {
        let mut bytes = unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(output, output_len)) };
        bytes.zeroize();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_envelope_and_buffer_ownership() {
        for (request, expected) in [
            (
                r#"{"op":"health","args":{}}"#,
                json!({"ok":true,"value":{"abiVersion":1}}),
            ),
            (
                r#"{"op":"health","args":null}"#,
                json!({"ok":false,"error":"CORE_INVALID_REQUEST"}),
            ),
            (
                "invalid",
                json!({"ok":false,"error":"CORE_INVALID_REQUEST"}),
            ),
        ] {
            let mut length = 0;
            let output = unsafe { szu_core_call(request.as_ptr(), request.len(), &mut length) };
            assert!(!output.is_null());
            let reply: Value =
                serde_json::from_slice(unsafe { slice::from_raw_parts(output, length) }).unwrap();
            unsafe { szu_core_free(output, length) };
            assert_eq!(reply, expected);
        }
    }
}
