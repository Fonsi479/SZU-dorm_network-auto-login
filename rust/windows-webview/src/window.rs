use std::cell::{Cell, RefCell};
use std::rc::Rc;
use webview2_com::Microsoft::Web::WebView2::Win32::*;
use webview2_com::{
    CoreWebView2EnvironmentOptions, CreateCoreWebView2ControllerCompletedHandler,
    CreateCoreWebView2EnvironmentCompletedHandler,
};
use windows::core::{w, Error, Interface, Result, HRESULT, PCWSTR};
use windows::Win32::Foundation::{
    ERROR_FILE_NOT_FOUND, ERROR_PRODUCT_UNINSTALLED, HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM,
};
use windows::Win32::Graphics::Dwm::{DwmSetWindowAttribute, DWMWA_USE_IMMERSIVE_DARK_MODE};
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::{
    AdjustWindowRectExForDpi, GetDpiForSystem, GetDpiForWindow, SetThreadDpiAwarenessContext,
    DPI_AWARENESS_CONTEXT, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows::Win32::UI::WindowsAndMessaging::*;

use crate::instance::Instance;
use crate::tray::{Command, Tray};
use crate::{
    attach_window, drain_messages, is_closing, mark_closing, post, Callback, DISPATCH_ERROR,
    RENDERER_ERROR, RUNTIME_MISSING, SETUP_ERROR, STARTUP_TIMEOUT, WINDOW_ERROR,
    WM_BRIDGE_RESPONSE, WM_REVEAL, WM_TRAY,
};

const CLASS: PCWSTR = w!("SZUNET-WebView2");
// A separate name keeps a second launch from finding a review or self-test window.
const RESIDENT_CLASS: PCWSTR = w!("SZUNET-Desktop");
const HIDDEN_EVENT: PCWSTR = w!(r#"{"event":"hidden"}"#);
const TITLE: PCWSTR = w!("SZU 校园网");
const FRAME_STYLE: WINDOW_STYLE = WINDOW_STYLE(WS_OVERLAPPEDWINDOW.0 | WS_CLIPCHILDREN.0);
const STARTUP_TIMER: usize = 1;
const STARTUP_MILLISECONDS: u32 = 20_000;
const WEBVIEW_OVERRIDES: &[&str] = &[
    "WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS",
    "WEBVIEW2_BROWSER_EXECUTABLE_FOLDER",
    "WEBVIEW2_USER_DATA_FOLDER",
    "WEBVIEW2_CHANNEL_SEARCH_KIND",
    "WEBVIEW2_RELEASE_CHANNELS",
    "WEBVIEW2_PIPE_FOR_SCRIPT_DEBUGGER",
    "WEBVIEW2_WAIT_FOR_SCRIPT_DEBUGGER",
];

thread_local! {
    static CURRENT: RefCell<Option<Rc<Window>>> = const { RefCell::new(None) };
}

pub(crate) struct Window {
    hwnd: HWND,
    controller: RefCell<Option<ICoreWebView2Controller>>,
    navigation: Cell<Option<u64>>,
    ready: Cell<bool>,
    destroyed: Cell<bool>,
    result: Cell<i32>,
    /// Present only for the resident client.
    tray: Option<Tray>,
    renderer_lost: Cell<bool>,
}

impl Window {
    pub(crate) fn accepts_messages(&self) -> bool {
        self.navigation.get().is_some() && !self.destroyed.get() && self.result.get() == 0
    }

    pub(crate) fn claim_navigation(&self, id: u64) -> bool {
        if self.navigation.get().is_some() || self.destroyed.get() || self.result.get() != 0 {
            return false;
        }
        self.navigation.set(Some(id));
        true
    }

    pub(crate) fn is_initial_navigation(&self, id: u64) -> bool {
        self.navigation.get() == Some(id)
    }

    pub(crate) fn document_loaded(&self) {
        if self.destroyed.get() || self.result.get() != 0 {
            return;
        }
        if self.sync_viewport().is_err() {
            self.fail(WINDOW_ERROR);
            return;
        }
        self.ready.set(true);
        let _ = unsafe { KillTimer(Some(self.hwnd), STARTUP_TIMER) };
        self.focus_view();
        if let Some(tray) = &self.tray {
            tray.show();
        }
    }

    fn focus_view(&self) {
        let controller = self.controller.borrow().clone();
        if let Some(controller) = controller.filter(|_| self.is_shown()) {
            let _ = unsafe { controller.MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC) };
        }
    }

    fn is_shown(&self) -> bool {
        unsafe { IsWindowVisible(self.hwnd).as_bool() && !IsIconic(self.hwnd).as_bool() }
    }

    /// Hide the window but keep the process and its automatic recovery running.
    /// Returns false when the window must really close.
    fn hide_to_tray(&self) -> bool {
        if !self.ready.get() || self.result.get() != 0 || is_closing() {
            return false;
        }
        // Without an icon the user could not find or stop a hidden program.
        let Some(tray) = self.tray.as_ref().filter(|tray| tray.show()) else {
            return false;
        };
        let controller = self.controller.borrow().clone();
        if let Some(controller) = controller {
            // Closing the window used to discard a half-typed password. Keep that.
            let _ = unsafe {
                controller
                    .CoreWebView2()
                    .and_then(|view| view.PostWebMessageAsJson(HIDDEN_EVENT))
            };
        }
        let _ = unsafe { ShowWindow(self.hwnd, SW_HIDE) };
        let _ = self.sync_viewport();
        tray.hint_once();
        true
    }

    fn reveal(&self) {
        if self.destroyed.get() || self.result.get() != 0 {
            return;
        }
        if self.renderer_lost.get() {
            // The host opens a fresh window for this result.
            self.fail(RENDERER_ERROR);
            return;
        }
        unsafe {
            let command = if IsIconic(self.hwnd).as_bool() {
                SW_RESTORE
            } else {
                SW_SHOW
            };
            let _ = ShowWindow(self.hwnd, command);
            let _ = SetForegroundWindow(self.hwnd);
        }
        if self.sync_viewport().is_err() {
            self.fail(RENDERER_ERROR);
            return;
        }
        self.focus_view();
    }

    /// A hidden window does not need its renderer, so recovery keeps running and
    /// the failure waits until the user opens the window again.
    pub(crate) fn renderer_failed(&self) {
        let hidden = !unsafe { IsWindowVisible(self.hwnd) }.as_bool();
        if hidden && self.tray.is_some() && self.ready.get() {
            self.renderer_lost.set(true);
        } else {
            self.fail(RENDERER_ERROR);
        }
    }

    /// Put the icon back after Explorer restarts.
    fn restore_tray(&self, event: u32) {
        let Some(tray) = &self.tray else { return };
        if event != tray.taskbar_created || event == 0 || !self.ready.get() {
            return;
        }
        // Explorer also sends this on a display change, with the icon still there.
        tray.remove();
        if !tray.show() && !unsafe { IsWindowVisible(self.hwnd) }.as_bool() {
            self.reveal();
        }
    }

    pub(crate) fn fail(&self, code: i32) {
        if self.result.get() == 0 {
            self.result.set(code);
            let _ = post(self.hwnd.0 as isize, WM_CLOSE);
        }
    }

    fn sync_viewport(&self) -> Result<()> {
        if self.renderer_lost.get() {
            return Ok(());
        }
        let controller = self.controller.borrow().clone();
        if let Some(controller) = controller {
            let mut bounds = RECT::default();
            unsafe {
                GetClientRect(self.hwnd, &mut bounds)?;
                if !self.is_shown() || bounds.right <= bounds.left || bounds.bottom <= bounds.top {
                    return controller.SetIsVisible(false);
                }
                controller.SetBounds(bounds)?;
                controller.SetIsVisible(true)?;
            }
        }
        Ok(())
    }

    fn notify_moved(&self) {
        let controller = self.controller.borrow().clone();
        if let Some(controller) = controller {
            let _ = unsafe { controller.NotifyParentWindowPositionChanged() };
        }
    }

    fn flush_responses(&self) -> Result<()> {
        let pending = drain_messages();
        if self.renderer_lost.get() {
            return Ok(());
        }
        let controller = self.controller.borrow().clone();
        if let Some(controller) = controller {
            unsafe {
                let view = controller.CoreWebView2()?;
                for message in pending {
                    view.PostWebMessageAsJson(PCWSTR(message.as_ptr()))?;
                }
            }
        }
        Ok(())
    }

    fn close_controller(&self) {
        let controller = self.controller.borrow_mut().take();
        if let Some(controller) = controller {
            let _ = unsafe { controller.Close() };
        }
    }
}

struct Sta(DPI_AWARENESS_CONTEXT);

impl Sta {
    fn init() -> Result<Self> {
        unsafe {
            CoInitializeEx(None, COINIT_APARTMENTTHREADED).ok()?;
            Ok(Self(SetThreadDpiAwarenessContext(
                DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
            )))
        }
    }
}

impl Drop for Sta {
    fn drop(&mut self) {
        unsafe {
            if self.0 != DPI_AWARENESS_CONTEXT::default() {
                SetThreadDpiAwarenessContext(self.0);
            }
            CoUninitialize();
        }
    }
}

struct WindowClass {
    instance: HINSTANCE,
    name: PCWSTR,
    icon: HICON,
}

impl WindowClass {
    fn register(name: PCWSTR) -> Result<Self> {
        unsafe {
            let module = GetModuleHandleW(None)?;
            let instance = HINSTANCE(module.0);
            // MAKEINTRESOURCEW: LoadIconW interprets 1 as a resource ID.
            let icon = LoadIconW(Some(instance), PCWSTR(std::ptr::with_exposed_provenance(1)))
                .or_else(|_| LoadIconW(None, IDI_APPLICATION))?;
            let class = WNDCLASSW {
                lpfnWndProc: Some(window_proc),
                hInstance: instance,
                hCursor: LoadCursorW(None, IDC_ARROW)?,
                hIcon: icon,
                lpszClassName: name,
                ..Default::default()
            };
            if RegisterClassW(&class) == 0 {
                return Err(Error::from_thread());
            }
            Ok(Self {
                instance,
                name,
                icon,
            })
        }
    }
}

impl Drop for WindowClass {
    fn drop(&mut self) {
        let _ = unsafe { UnregisterClassW(self.name, Some(self.instance)) };
    }
}

pub(crate) fn run(html: &[u8], profile: &str, callback: Callback, resident: bool) -> i32 {
    // WebView2 gives environment overrides precedence over the arguments set
    // by the application, including options that start remote debugging.
    if WEBVIEW_OVERRIDES
        .iter()
        .any(|name| std::env::var_os(name).is_some())
    {
        return SETUP_ERROR;
    }
    let class_name = if resident { RESIDENT_CLASS } else { CLASS };
    let _instance = match resident.then(|| Instance::claim(class_name)).transpose() {
        Ok(instance) => instance,
        Err(code) => return code,
    };
    let Ok(_sta) = Sta::init() else {
        return WINDOW_ERROR;
    };
    let Ok(class) = WindowClass::register(class_name) else {
        return WINDOW_ERROR;
    };
    let initial_bounds = window_bounds(900, 660, unsafe { GetDpiForSystem() });
    let Ok(hwnd) = (unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE::default(),
            class.name,
            TITLE,
            FRAME_STYLE,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            initial_bounds.right - initial_bounds.left,
            initial_bounds.bottom - initial_bounds.top,
            None,
            None,
            Some(class.instance),
            None,
        )
    }) else {
        return WINDOW_ERROR;
    };
    if !attach_window(hwnd) {
        let _ = unsafe { DestroyWindow(hwnd) };
        return 0;
    }
    let immersive_dark_mode = windows::core::BOOL(1);
    let _ = unsafe {
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_USE_IMMERSIVE_DARK_MODE,
            std::ptr::from_ref(&immersive_dark_mode).cast(),
            std::mem::size_of_val(&immersive_dark_mode) as u32,
        )
    };
    let state = Rc::new(Window {
        hwnd,
        controller: RefCell::new(None),
        navigation: Cell::new(None),
        ready: Cell::new(false),
        destroyed: Cell::new(false),
        result: Cell::new(0),
        tray: resident.then(|| Tray::new(hwnd, class.icon)),
        renderer_lost: Cell::new(false),
    });
    CURRENT.with(|current| *current.borrow_mut() = Some(Rc::clone(&state)));
    if unsafe { SetTimer(Some(hwnd), STARTUP_TIMER, STARTUP_MILLISECONDS, None) } == 0 {
        state.result.set(WINDOW_ERROR);
    } else {
        // Give WebView2 an already-visible parent with a real client rect.
        // The hosted child becomes visible after its controller is sized.
        let _ = unsafe { ShowWindow(hwnd, SW_SHOW) };
        match initialize_view(&state, html.to_vec(), profile, callback) {
            Ok(()) => dispatch_loop(&state),
            Err(error) => state.result.set(environment_error(&error)),
        }
    }

    mark_closing();
    let _ = unsafe { KillTimer(Some(hwnd), STARTUP_TIMER) };
    state.close_controller();
    if !state.destroyed.get() {
        let _ = unsafe { DestroyWindow(hwnd) };
    }
    CURRENT.with(|current| current.borrow_mut().take());
    state.result.get()
}

fn initialize_view(
    state: &Rc<Window>,
    html: Vec<u8>,
    profile: &str,
    callback: Callback,
) -> Result<()> {
    let weak = Rc::downgrade(state);
    let options = CoreWebView2EnvironmentOptions::default();
    let options_provider: ICoreWebView2EnvironmentOptions = unsafe {
        options.set_release_channels(COREWEBVIEW2_RELEASE_CHANNELS_STABLE);
        options.into()
    };
    let profile: Vec<u16> = profile.encode_utf16().chain([0]).collect();
    unsafe {
        CreateCoreWebView2EnvironmentWithOptions(
            PCWSTR::null(),
            PCWSTR(profile.as_ptr()),
            &options_provider,
            &CreateCoreWebView2EnvironmentCompletedHandler::create(Box::new(
                move |result, environment| {
                    let Some(state) = weak.upgrade().filter(|window| !window.destroyed.get())
                    else {
                        return Ok(());
                    };
                    if let Err(error) = result {
                        state.fail(environment_error(&error));
                    } else if let Some(environment) = environment {
                        if let Err(error) =
                            initialize_controller(&state, environment, html, callback)
                        {
                            state.fail(environment_error(&error));
                        }
                    } else {
                        state.fail(SETUP_ERROR);
                    }
                    Ok(())
                },
            )),
        )
    }
}

fn initialize_controller(
    state: &Rc<Window>,
    environment: ICoreWebView2Environment,
    html: Vec<u8>,
    callback: Callback,
) -> Result<()> {
    let weak = Rc::downgrade(state);
    let retained_environment = environment.clone();
    unsafe {
        environment.CreateCoreWebView2Controller(
            state.hwnd,
            &CreateCoreWebView2ControllerCompletedHandler::create(Box::new(
                move |result, controller| {
                    let Some(state) = weak.upgrade().filter(|window| !window.destroyed.get())
                    else {
                        if let Some(controller) = controller {
                            let _ = controller.Close();
                        }
                        return Ok(());
                    };
                    if result.is_err() {
                        state.fail(SETUP_ERROR);
                    } else if let Some(controller) = controller {
                        let view = controller
                            .cast::<ICoreWebView2Controller4>()
                            .and_then(|settings| settings.SetAllowExternalDrop(false))
                            .and_then(|()| controller.CoreWebView2());
                        *state.controller.borrow_mut() = Some(controller);
                        let setup = state.sync_viewport().and(view).and_then(|view| {
                            crate::document::configure(
                                &state,
                                &view,
                                &retained_environment,
                                html,
                                callback,
                            )
                        });
                        if setup.is_err() {
                            state.fail(SETUP_ERROR);
                        }
                    } else {
                        state.fail(SETUP_ERROR);
                    }
                    Ok(())
                },
            )),
        )
    }
}

fn environment_error(error: &Error) -> i32 {
    let code = error.code();
    if code == HRESULT::from_win32(ERROR_FILE_NOT_FOUND.0)
        || code == HRESULT::from_win32(ERROR_PRODUCT_UNINSTALLED.0)
    {
        RUNTIME_MISSING
    } else {
        SETUP_ERROR
    }
}

fn dispatch_loop(state: &Window) {
    let mut message = MSG::default();
    while !state.destroyed.get() && state.result.get() == 0 {
        unsafe {
            match GetMessageW(&mut message, None, 0, 0).0 {
                -1 => state.result.set(WINDOW_ERROR),
                0 => break,
                _ => {
                    let _ = TranslateMessage(&message);
                    DispatchMessageW(&message);
                }
            }
        }
    }
}

fn window_bounds(client_width: i32, client_height: i32, dpi: u32) -> RECT {
    let scale = |value| (value * (dpi.max(96) as i32) + 48) / 96;
    let mut bounds = RECT {
        right: scale(client_width),
        bottom: scale(client_height),
        ..RECT::default()
    };
    let _ = unsafe {
        AdjustWindowRectExForDpi(
            &mut bounds,
            FRAME_STYLE,
            false,
            WINDOW_EX_STYLE::default(),
            dpi.max(96),
        )
    };
    bounds
}

unsafe extern "system" fn window_proc(
    hwnd: HWND,
    event: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let state = CURRENT
        .with(|current| current.borrow().clone())
        .filter(|window| window.hwnd == hwnd);
    match event {
        WM_GETMINMAXINFO if lparam.0 != 0 => {
            let limits = unsafe { &mut *(lparam.0 as *mut MINMAXINFO) };
            let bounds = window_bounds(560, 450, unsafe { GetDpiForWindow(hwnd) });
            limits.ptMinTrackSize.x = bounds.right - bounds.left;
            limits.ptMinTrackSize.y = bounds.bottom - bounds.top;
        }
        WM_DPICHANGED if lparam.0 != 0 => {
            let suggested = unsafe { &*(lparam.0 as *const RECT) };
            let _ = unsafe {
                SetWindowPos(
                    hwnd,
                    None,
                    suggested.left,
                    suggested.top,
                    suggested.right - suggested.left,
                    suggested.bottom - suggested.top,
                    SWP_NOZORDER | SWP_NOACTIVATE,
                )
            };
        }
        WM_SIZE => {
            if let Some(state) = state {
                if state.sync_viewport().is_err() {
                    state.fail(WINDOW_ERROR);
                }
            }
        }
        WM_MOVE => {
            if let Some(state) = state {
                state.notify_moved();
            }
        }
        WM_BRIDGE_RESPONSE => {
            if let Some(state) = state {
                if state.flush_responses().is_err() {
                    state.fail(DISPATCH_ERROR);
                }
            }
        }
        WM_TIMER if wparam.0 == STARTUP_TIMER => {
            if let Some(state) = state {
                if !state.ready.get() {
                    state.fail(STARTUP_TIMEOUT);
                }
            }
        }
        WM_REVEAL => {
            if let Some(state) = state {
                state.reveal();
            }
        }
        WM_TRAY => {
            if let Some(state) = state {
                let command = state.tray.as_ref().and_then(|t| t.command(wparam, lparam));
                // The menu pumps messages, so the window may be gone by now.
                match command.filter(|_| !state.destroyed.get()) {
                    Some(Command::Open) => state.reveal(),
                    Some(Command::Quit) => close_window(hwnd, Some(&state)),
                    None => {}
                }
            }
        }
        WM_CLOSE => {
            if !state.as_ref().is_some_and(|state| state.hide_to_tray()) {
                close_window(hwnd, state.as_deref());
            }
        }
        // Sign-out and shutdown end the program instead of hiding it.
        WM_ENDSESSION if wparam.0 != 0 => close_window(hwnd, state.as_deref()),
        WM_DESTROY => {
            if let Some(state) = state {
                mark_closing();
                state.destroyed.set(true);
                if let Some(tray) = &state.tray {
                    tray.remove();
                }
            }
        }
        _ => {
            if let Some(state) = state {
                state.restore_tray(event);
            }
            return unsafe { DefWindowProcW(hwnd, event, wparam, lparam) };
        }
    }
    LRESULT(0)
}

fn close_window(hwnd: HWND, state: Option<&Window>) {
    mark_closing();
    if let Some(state) = state {
        state.close_controller();
    }
    let _ = unsafe { DestroyWindow(hwnd) };
}
