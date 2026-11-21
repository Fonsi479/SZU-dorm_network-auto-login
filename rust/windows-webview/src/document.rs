//! Serve exactly one bundled document and accept messages only from its origin.

use crate::{Callback, MAX_MESSAGE, RENDERER_ERROR};
use std::ffi::CString;
use std::rc::Rc;
use webview2_com::Microsoft::Web::WebView2::Win32::*;
use webview2_com::{
    take_pwstr, DownloadStartingEventHandler, NavigationCompletedEventHandler,
    NavigationStartingEventHandler, NewWindowRequestedEventHandler,
    PermissionRequestedEventHandler, ProcessFailedEventHandler, WebMessageReceivedEventHandler,
    WebResourceRequestedEventHandler,
};
use windows::core::{w, Error, Interface, Result, PCWSTR, PWSTR};
use windows::Win32::Foundation::E_FAIL;
use windows::Win32::UI::Shell::SHCreateMemStream;
use zeroize::Zeroize;

use crate::window::Window;

// .invalid is reserved. This URI is served only by the in-memory request
// handler, with no mapping to a local directory or an HTTP listener.
const UI_URL: PCWSTR = w!("https://szunet.invalid/");
const UI_SOURCE: &str = "https://szunet.invalid/";

pub(crate) fn configure(
    state: &Rc<Window>,
    webview: &ICoreWebView2,
    environment: &ICoreWebView2Environment,
    html: Vec<u8>,
    callback: Callback,
) -> Result<()> {
    unsafe {
        let settings = webview.Settings()?;
        settings.SetIsWebMessageEnabled(true)?;
        settings.SetAreHostObjectsAllowed(false)?;
        settings.SetAreDevToolsEnabled(false)?;
        settings.SetAreDefaultContextMenusEnabled(false)?;
        settings.SetAreDefaultScriptDialogsEnabled(false)?;
        settings.SetIsBuiltInErrorPageEnabled(false)?;
        settings.SetIsStatusBarEnabled(false)?;
        settings
            .cast::<ICoreWebView2Settings3>()?
            .SetAreBrowserAcceleratorKeysEnabled(false)?;
        let form_settings: ICoreWebView2Settings4 = settings.cast()?;
        form_settings.SetIsPasswordAutosaveEnabled(false)?;
        form_settings.SetIsGeneralAutofillEnabled(false)?;

        let mut token = 0;
        restrict_resources(webview, environment, html)?;

        let weak = Rc::downgrade(state);
        webview.add_NavigationStarting(
            &NavigationStartingEventHandler::create(Box::new(move |_, args| {
                if let Some(args) = args {
                    let mut uri = PWSTR::null();
                    let mut id = 0;
                    let allow = args.Uri(&mut uri).is_ok()
                        && take_pwstr(uri) == UI_SOURCE
                        && args.NavigationId(&mut id).is_ok()
                        && weak
                            .upgrade()
                            .is_some_and(|state| state.claim_navigation(id));
                    args.SetCancel(!allow)?;
                }
                Ok(())
            })),
            &mut token,
        )?;

        webview.add_FrameNavigationStarting(
            &NavigationStartingEventHandler::create(Box::new(|_, args| {
                if let Some(args) = args {
                    args.SetCancel(true)?;
                }
                Ok(())
            })),
            &mut token,
        )?;

        webview.add_NewWindowRequested(
            &NewWindowRequestedEventHandler::create(Box::new(|_, args| {
                if let Some(args) = args {
                    args.SetHandled(true)?;
                }
                Ok(())
            })),
            &mut token,
        )?;

        webview.add_PermissionRequested(
            &PermissionRequestedEventHandler::create(Box::new(|_, args| {
                if let Some(args) = args {
                    args.SetState(COREWEBVIEW2_PERMISSION_STATE_DENY)?;
                    args.cast::<ICoreWebView2PermissionRequestedEventArgs3>()?
                        .SetSavesInProfile(false)?;
                }
                Ok(())
            })),
            &mut token,
        )?;

        webview.cast::<ICoreWebView2_4>()?.add_DownloadStarting(
            &DownloadStartingEventHandler::create(Box::new(|_, args| {
                if let Some(args) = args {
                    args.SetCancel(true)?;
                    args.SetHandled(true)?;
                }
                Ok(())
            })),
            &mut token,
        )?;

        let weak = Rc::downgrade(state);
        webview.add_WebMessageReceived(
            &WebMessageReceivedEventHandler::create(Box::new(move |_, args| {
                if weak.upgrade().is_some_and(|state| state.accepts_messages()) {
                    if let Some(args) = args {
                        deliver_message(&args, callback)?;
                    }
                }
                Ok(())
            })),
            &mut token,
        )?;

        let weak = Rc::downgrade(state);
        webview.add_NavigationCompleted(
            &NavigationCompletedEventHandler::create(Box::new(move |_, args| {
                if let (Some(state), Some(args)) = (weak.upgrade(), args) {
                    let mut id = 0;
                    args.NavigationId(&mut id)?;
                    if state.is_initial_navigation(id) {
                        let mut successful = windows::core::BOOL(0);
                        args.IsSuccess(&mut successful)?;
                        if successful.as_bool() {
                            state.document_loaded();
                        } else {
                            state.fail(RENDERER_ERROR);
                        }
                    }
                }
                Ok(())
            })),
            &mut token,
        )?;

        let weak = Rc::downgrade(state);
        webview.add_ProcessFailed(
            &ProcessFailedEventHandler::create(Box::new(move |_, args| {
                if let (Some(state), Some(args)) = (weak.upgrade(), args) {
                    let mut kind = COREWEBVIEW2_PROCESS_FAILED_KIND::default();
                    args.ProcessFailedKind(&mut kind)?;
                    if matches!(
                        kind,
                        COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED
                            | COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED
                            | COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_UNRESPONSIVE
                    ) {
                        state.fail(RENDERER_ERROR);
                    }
                }
                Ok(())
            })),
            &mut token,
        )?;
        webview.Navigate(UI_URL)
    }
}

fn restrict_resources(
    webview: &ICoreWebView2,
    environment: &ICoreWebView2Environment,
    html: Vec<u8>,
) -> Result<()> {
    unsafe {
        webview
            .cast::<ICoreWebView2_22>()?
            .AddWebResourceRequestedFilterWithRequestSourceKinds(
                w!("*"),
                COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL,
                COREWEBVIEW2_WEB_RESOURCE_REQUEST_SOURCE_KINDS_ALL,
            )?;
        let blocked = environment.CreateWebResourceResponse(
            None,
            403,
            w!("Forbidden"),
            w!("Cache-Control: no-store\r\n"),
        )?;
        let environment = environment.clone();
        let mut token = 0;
        webview.add_WebResourceRequested(
            &WebResourceRequestedEventHandler::create(Box::new(move |_, args| {
                let Some(args) = args else { return Ok(()); };
                // Leave the forbidden response in place even if a subsequent
                // request or stream cannot be decoded or allocated.
                args.SetResponse(&blocked)?;
                let mut context = COREWEBVIEW2_WEB_RESOURCE_CONTEXT::default();
                args.ResourceContext(&mut context)?;
                if context != COREWEBVIEW2_WEB_RESOURCE_CONTEXT_DOCUMENT {
                    return Ok(());
                }
                let request = args.Request()?;
                let mut uri = PWSTR::null();
                request.Uri(&mut uri)?;
                if take_pwstr(uri) != UI_SOURCE {
                    return Ok(());
                }
                let mut method = PWSTR::null();
                request.Method(&mut method)?;
                if take_pwstr(method) != "GET" {
                    return Ok(());
                }
                let stream = SHCreateMemStream(Some(&html)).ok_or_else(|| Error::from(E_FAIL))?;
                let document = environment.CreateWebResourceResponse(
                    &stream, 200, w!("OK"),
                    w!("Content-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n"),
                )?;
                args.SetResponse(&document)
            })),
            &mut token,
        )
    }
}

unsafe fn deliver_message(
    args: &ICoreWebView2WebMessageReceivedEventArgs,
    callback: Callback,
) -> Result<()> {
    let mut source = PWSTR::null();
    unsafe { args.Source(&mut source)? };
    if take_pwstr(source) != UI_SOURCE {
        return Ok(());
    }
    let mut value = PWSTR::null();
    unsafe { args.WebMessageAsJson(&mut value)? };
    let mut json = take_pwstr(value);
    if json.len() <= MAX_MESSAGE {
        if let Ok(bytes) = CString::new(json.as_str()) {
            callback(bytes.as_ptr());
            bytes.into_bytes_with_nul().zeroize();
        }
    }
    json.zeroize();
    Ok(())
}
