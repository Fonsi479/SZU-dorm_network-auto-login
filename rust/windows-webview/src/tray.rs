//! Notification-area icon that keeps the app reachable while its window is hidden.

use std::cell::Cell;
use windows::core::{w, PCWSTR};
use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
use windows::Win32::UI::Shell::*;
use windows::Win32::UI::WindowsAndMessaging::*;

use crate::WM_TRAY;

const ICON_ID: u32 = 1;
const OPEN_ITEM: usize = 1;
const QUIT_ITEM: usize = 2;
const TIP: &str = "SZU 校园网";
const HINT_TITLE: &str = "校园网仍在后台运行";
const HINT: &str = "关闭窗口后仍会自动检查网络。要停止，请右键点击托盘图标，选择“退出程序”。";

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Command {
    Open,
    Quit,
}

pub(crate) struct Tray {
    hwnd: HWND,
    icon: HICON,
    /// Explorer broadcasts this after it restarts and has lost every icon.
    pub(crate) taskbar_created: u32,
    visible: Cell<bool>,
    hinted: Cell<bool>,
}

impl Tray {
    pub(crate) fn new(hwnd: HWND, icon: HICON) -> Self {
        Self {
            hwnd,
            icon,
            taskbar_created: unsafe { RegisterWindowMessageW(w!("TaskbarCreated")) },
            visible: Cell::new(false),
            hinted: Cell::new(false),
        }
    }

    fn data(&self, flags: NOTIFY_ICON_DATA_FLAGS) -> NOTIFYICONDATAW {
        NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.hwnd,
            uID: ICON_ID,
            // Version 4 hides the standard tooltip unless every call asks for it.
            uFlags: flags | NIF_SHOWTIP,
            ..Default::default()
        }
    }

    /// Add the icon if needed. Returns false when there is no usable taskbar.
    pub(crate) fn show(&self) -> bool {
        if self.visible.get() {
            return true;
        }
        let mut data = self.data(NIF_MESSAGE | NIF_ICON | NIF_TIP);
        data.uCallbackMessage = WM_TRAY;
        data.hIcon = self.icon;
        copy_text(&mut data.szTip, TIP);
        data.Anonymous.uVersion = NOTIFYICON_VERSION_4;
        let added = unsafe {
            Shell_NotifyIconW(NIM_ADD, &data).as_bool()
                && Shell_NotifyIconW(NIM_SETVERSION, &data).as_bool()
        };
        if !added {
            self.remove();
        }
        self.visible.set(added);
        added
    }

    pub(crate) fn remove(&self) {
        self.visible.set(false);
        let _ = unsafe { Shell_NotifyIconW(NIM_DELETE, &self.data(NOTIFY_ICON_DATA_FLAGS(0))) };
    }

    /// Explain once per run why closing the window did not end the program.
    pub(crate) fn hint_once(&self) {
        if self.hinted.replace(true) {
            return;
        }
        let mut data = self.data(NIF_INFO);
        data.dwInfoFlags = NIIF_INFO | NIIF_RESPECT_QUIET_TIME;
        copy_text(&mut data.szInfoTitle, HINT_TITLE);
        copy_text(&mut data.szInfo, HINT);
        let _ = unsafe { Shell_NotifyIconW(NIM_MODIFY, &data) };
    }

    /// Translate a `WM_TRAY` message into the command the user chose, if any.
    pub(crate) fn command(&self, wparam: WPARAM, lparam: LPARAM) -> Option<Command> {
        match lparam.0 as u32 & 0xffff {
            NIN_SELECT | NIN_KEYSELECT | NIN_BALLOONUSERCLICK => Some(Command::Open),
            WM_CONTEXTMENU => {
                // Signed 16-bit halves: a monitor can be left of or above the primary.
                let x = i32::from(wparam.0 as u16 as i16);
                let y = i32::from((wparam.0 >> 16) as u16 as i16);
                self.menu(x, y)
            }
            _ => None,
        }
    }

    fn menu(&self, x: i32, y: i32) -> Option<Command> {
        unsafe {
            let menu = CreatePopupMenu().ok()?;
            let built = AppendMenuW(menu, MF_STRING, OPEN_ITEM, w!("打开主窗口"))
                .and_then(|()| AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null()))
                .and_then(|()| AppendMenuW(menu, MF_STRING, QUIT_ITEM, w!("退出程序")));
            let mut choice = 0;
            if built.is_ok() {
                // Without a foreground owner the menu ignores outside clicks.
                let _ = SetForegroundWindow(self.hwnd);
                let flags = (TPM_RETURNCMD | TPM_RIGHTBUTTON).0;
                choice = TrackPopupMenuEx(menu, flags, x, y, self.hwnd, None).0 as usize;
            }
            // Documented follow-up so the next click opens the menu normally.
            let _ = PostMessageW(Some(self.hwnd), WM_NULL, WPARAM(0), LPARAM(0));
            let _ = DestroyMenu(menu);
            match choice {
                OPEN_ITEM => Some(Command::Open),
                QUIT_ITEM => Some(Command::Quit),
                _ => None,
            }
        }
    }
}

const NIN_KEYSELECT: u32 = NIN_SELECT | NINF_KEY;

/// Copy as much text as fits and keep the trailing NUL.
fn copy_text(target: &mut [u16], text: &str) {
    let room = target.len() - 1;
    for (slot, unit) in target[..room].iter_mut().zip(text.encode_utf16()) {
        *slot = unit;
    }
}
