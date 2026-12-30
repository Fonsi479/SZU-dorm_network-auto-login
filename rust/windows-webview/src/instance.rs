//! One resident desktop client per user session.

use std::time::Duration;
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{
    CloseHandle, GetLastError, ERROR_ALREADY_EXISTS, HANDLE, LPARAM, WPARAM,
};
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::WindowsAndMessaging::{
    AllowSetForegroundWindow, FindWindowW, GetWindowThreadProcessId, PostMessageW,
};

use crate::{ALREADY_RUNNING, SHOWN_EXISTING, WM_REVEAL};

const NAME: PCWSTR = w!("Local\\SZUNET-Desktop");
const ATTEMPTS: u32 = 30;
const RETRY: Duration = Duration::from_millis(100);

pub(crate) struct Instance(HANDLE);

impl Instance {
    /// Become the resident client, or show the one that already runs. The
    /// retries cover a client that is still starting or is just closing.
    pub(crate) fn claim(class: PCWSTR) -> Result<Self, i32> {
        for _ in 0..ATTEMPTS {
            if let Some(instance) = Self::acquire() {
                return Ok(instance);
            }
            if reveal_existing(class) {
                return Err(SHOWN_EXISTING);
            }
            std::thread::sleep(RETRY);
        }
        Err(ALREADY_RUNNING)
    }

    fn acquire() -> Option<Self> {
        unsafe {
            // Existence is the lock. Dropping a losing handle at once keeps this
            // process from holding the name while it waits.
            let instance = Self(CreateMutexW(None, false, NAME).ok()?);
            (GetLastError() != ERROR_ALREADY_EXISTS).then_some(instance)
        }
    }
}

impl Drop for Instance {
    fn drop(&mut self) {
        let _ = unsafe { CloseHandle(self.0) };
    }
}

fn reveal_existing(class: PCWSTR) -> bool {
    unsafe {
        let Ok(hwnd) = FindWindowW(class, PCWSTR::null()) else {
            return false;
        };
        let mut process = 0;
        GetWindowThreadProcessId(hwnd, Some(&mut process));
        // The user just started this process, so it may pass on the foreground.
        let _ = AllowSetForegroundWindow(process);
        PostMessageW(Some(hwnd), WM_REVEAL, WPARAM(0), LPARAM(0)).is_ok()
    }
}
