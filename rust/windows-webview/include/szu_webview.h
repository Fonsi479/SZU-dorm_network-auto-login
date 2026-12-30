#ifndef SZU_WEBVIEW_H
#define SZU_WEBVIEW_H

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*szu_ui_callback)(const char *json_utf8);

/* Call on the Windows UI thread. Keep callback alive until it returns.
 * Callback JSON belongs to the window and is valid only during the callback.
 * With resident != 0, closing the window hides it behind a notification-area
 * icon, and only one such client runs per session. Shutdown requests, startup
 * failures, sign-out and a missing taskbar still end the call.
 * Return 0 on close, 1 invalid input, 2 already running, 3 Win32/COM error,
 * 4 missing Evergreen WebView2, 5 WebView setup error, 6 startup timeout,
 * 7 navigation/renderer failure, 8 lost outbound response, or 9 when another
 * resident client was brought to the front instead. */
int szu_ui_run(const char *html_utf8, const char *profile_dir_utf8, szu_ui_callback callback,
               int resident);

/* Queue one response from any thread. Return 0 if queued, 1 for invalid input,
 * 8 when the window has closed or its response queue is full. */
int szu_ui_post(const char *json_utf8);

/* Request shutdown from any thread. Late response posts are rejected. */
void szu_ui_close(void);

#ifdef __cplusplus
}
#endif
#endif
