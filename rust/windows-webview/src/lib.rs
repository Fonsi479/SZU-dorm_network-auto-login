//! In-process window and JSON message bridge for the bundled Windows UI.
#![cfg(windows)]

mod document;
mod instance;
mod tray;
mod window;

use std::collections::VecDeque;
use std::ffi::{c_char, CStr};
use std::path::Path;
use std::sync::Mutex;
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_APP, WM_CLOSE};
use zeroize::Zeroizing;

type Callback = extern "C" fn(*const c_char);
type Message = Zeroizing<Vec<u16>>;

const MAX_HTML: usize = 2 * 1024 * 1024;
const MAX_MESSAGE: usize = 128 * 1024;
const MAX_PENDING: usize = 32;
const WM_BRIDGE_RESPONSE: u32 = WM_APP + 1;
const WM_REVEAL: u32 = WM_APP + 2;
const WM_TRAY: u32 = WM_APP + 3;
const INVALID_INPUT: i32 = 1;
const ALREADY_RUNNING: i32 = 2;
const WINDOW_ERROR: i32 = 3;
const RUNTIME_MISSING: i32 = 4;
const SETUP_ERROR: i32 = 5;
const STARTUP_TIMEOUT: i32 = 6;
const RENDERER_ERROR: i32 = 7;
const DISPATCH_ERROR: i32 = 8;
const SHOWN_EXISTING: i32 = 9;

struct Bridge {
    // Only the owning thread operates the window. Other threads can enqueue
    // data and signal this handle through PostMessageW.
    hwnd: Option<isize>,
    closing: bool,
    queue: VecDeque<Message>,
}

static ACTIVE: Mutex<Option<Bridge>> = Mutex::new(None);

struct ActiveRun;

impl ActiveRun {
    fn claim() -> Option<Self> {
        let mut state = ACTIVE.lock().ok()?;
        if state.is_some() {
            return None;
        }
        *state = Some(Bridge {
            hwnd: None,
            closing: false,
            queue: VecDeque::new(),
        });
        Some(Self)
    }
}

impl Drop for ActiveRun {
    fn drop(&mut self) {
        if let Ok(mut state) = ACTIVE.lock() {
            *state = None;
        }
    }
}

fn attach_window(hwnd: HWND) -> bool {
    if let Ok(mut state) = ACTIVE.lock() {
        if let Some(bridge) = state.as_mut().filter(|b| !b.closing) {
            bridge.hwnd = Some(hwnd.0 as isize);
            return true;
        }
    }
    false
}

fn mark_closing() {
    if let Ok(mut state) = ACTIVE.lock() {
        if let Some(bridge) = state.as_mut() {
            bridge.closing = true;
            bridge.hwnd = None;
            bridge.queue.clear();
        }
    }
}

fn is_closing() -> bool {
    ACTIVE
        .lock()
        .map_or(true, |state| state.as_ref().is_none_or(|b| b.closing))
}

fn drain_messages() -> VecDeque<Message> {
    ACTIVE
        .lock()
        .ok()
        .and_then(|mut state| state.as_mut().map(|b| std::mem::take(&mut b.queue)))
        .unwrap_or_default()
}

fn post(hwnd: isize, message: u32) -> bool {
    unsafe { PostMessageW(Some(HWND(hwnd as *mut _)), message, WPARAM(0), LPARAM(0)) }.is_ok()
}

unsafe fn text<'a>(ptr: *const c_char, max: usize) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    let bytes = unsafe { CStr::from_ptr(ptr) }.to_bytes();
    if bytes.is_empty() || bytes.len() > max {
        return None;
    }
    str::from_utf8(bytes).ok()
}

/// # Safety
/// The text arguments must be readable NUL-terminated UTF-8 strings and stay
/// alive for this call. The callback must be callable through the C ABI until
/// this call returns. Its argument is borrowed only until the callback returns.
///
/// A non-zero `resident` keeps the process in the notification area when the user
/// closes the window, and allows one such client per session.
#[no_mangle]
pub unsafe extern "C" fn szu_ui_run(
    html_utf8: *const c_char,
    profile_dir_utf8: *const c_char,
    callback: Option<Callback>,
    resident: i32,
) -> i32 {
    let (Some(html), Some(profile), Some(callback)) = (
        unsafe { text(html_utf8, MAX_HTML) },
        unsafe { text(profile_dir_utf8, 32767) },
        callback,
    ) else {
        return INVALID_INPUT;
    };
    if !Path::new(profile).is_absolute() {
        return INVALID_INPUT;
    }
    let Some(_run) = ActiveRun::claim() else {
        return ALREADY_RUNNING;
    };
    window::run(html.as_bytes(), profile, callback, resident != 0)
}

/// # Safety
/// `json_utf8` must point to a readable NUL-terminated UTF-8 string for this call.
#[no_mangle]
pub unsafe extern "C" fn szu_ui_post(json_utf8: *const c_char) -> i32 {
    let Some(json) = (unsafe { text(json_utf8, MAX_MESSAGE) }) else {
        return INVALID_INPUT;
    };
    let Ok(mut state) = ACTIVE.lock() else {
        return DISPATCH_ERROR;
    };
    let Some(bridge) = state.as_mut().filter(|b| !b.closing) else {
        return DISPATCH_ERROR;
    };
    let Some(hwnd) = bridge.hwnd else {
        return DISPATCH_ERROR;
    };
    if bridge.queue.len() >= MAX_PENDING {
        return DISPATCH_ERROR;
    }
    let needs_signal = bridge.queue.is_empty();
    bridge
        .queue
        .push_back(Zeroizing::new(json.encode_utf16().chain([0]).collect()));
    if needs_signal && !post(hwnd, WM_BRIDGE_RESPONSE) {
        bridge.queue.pop_back();
        return DISPATCH_ERROR;
    }
    0
}

#[no_mangle]
pub extern "C" fn szu_ui_close() {
    if let Ok(mut state) = ACTIVE.lock() {
        if let Some(bridge) = state.as_mut() {
            bridge.closing = true;
            bridge.queue.clear();
            if let Some(hwnd) = bridge.hwnd.take() {
                let _ = post(hwnd, WM_CLOSE);
            }
        }
    }
}
