# Changelog

## 2.0.0-beta.3 - 2026-12-30

Checked offline with synthetic fixtures only. Campus behaviour is `PENDING_CAMPUS_VALIDATION`.

### First use

- Both packages include Chinese setup instructions: `README-CN.txt` on Windows and `使用说明.txt` on macOS.
- macOS opens its settings window on first launch, with the account and password at the top. Opening the app again while it runs also shows this window.
- Windows shows the setup steps until an account is entered. If WebView2 is missing, the client offers to open Microsoft's download page.
- The full version, such as `2.0.0-beta.3`, now appears in both clients and in diagnostic reports.

### Windows

- A Dorm session is left alone when only one of the two test sites answers. Earlier builds treated this as an outage. They could log in again over a working session, or stretch the next check to as long as 15 minutes.
- Automatic checks now repeat every 30 seconds after any result. The shared core still applies the login cooldown and failure backoff. A verified online check clears earlier failures, so a later drop is not delayed by old ones.
- Closing the window now keeps the client in the notification area, so automatic recovery continues. Choose **退出程序** from the icon's menu to stop it. Opening the program again shows the running window instead of starting a second client.
- If the page process crashes while the window is hidden, recovery keeps running and the window is rebuilt when it is next opened.
- After a network change or a resume from sleep, the client waits 10 seconds for the connection to settle, then checks at once.
- If the login response is lost to a timeout or a 5xx error, the client re-reads the portal session before reporting a failure.

### macOS

- The 10-second wait before automatic login can now restart once if the Mac was off campus when it began. Previously it could end before the network was ready, and the failed login started a backoff.
- The standalone app also reacts when the Mac moves between networks without going offline, such as from Ethernet to Wi-Fi. It previously waited for the next timed check.

## 2.0.0-beta.2 - 2026-12-21

### Dorm login and recovery

- macOS, Windows and iPad now allow an ordinary login when the local device is offline, even if the portal lists three or more devices. Server policy still applies.
- macOS and Windows prioritize this computer after a verified automatic login. If it goes offline again on the same network, the next check can retry after 30 seconds. macOS keeps an existing opt-out.
- Windows no longer prompts for a second login after a device-limit rejection. The iPad shortcut makes at most one attempt per trigger. Reimport the updated shortcut to use this change.

### Windows 2.0.0-beta.2

- The Windows overview, account settings and diagnostics now use a local TypeScript interface with light and dark themes.
- The GUI uses Microsoft Edge WebView2 Evergreen Runtime. The JSON CLI can run independently of WebView2.

### Shared Rust Core & Reliability Hardening

- Aligned Dorm Dr.COM login/logout/error handling in `rust/core` with SZU's deployed gateway (`172.30.255.42` `a41/a43/a44/a78.js` + `loadConfig`):
  - Completed official Portal 4.1.3 login parameters (`jsVersion`, `terminal_type`, `lang`, anti-cache nonce `v`, `wlan_user_ipv6`, `wlan_ac_ip`, `wlan_ac_name`) while keeping local MAC unguessed.
  - Replaced boolean `ret_code` parsing with integer `a43.js` semantics (`ret_code=2` already-online verification, `ret_code=3/5/6/7/8` retryable busy/timeout, `ret_code=998` incomplete params) and full `a78.js` Radius error mapping (`userid error1/2/3`, `auth error4/5/9/80/99/198/199`, `set_onlinet error`, `In use`, `ErrCode=04/05/09/85/94`, `User dial-in so soon`).
  - Added read-only `/eportal/portal/err_code` lookup when `ret_code` is `1` or `4` with an empty `msg`.
  - Widened logout offline-confirmation schedule to ~4.5s (matching official 5s async `mac/unbind`), added immediate post-unbind offline check before redundant `/eportal/portal/logout`, and defaulted `/a79.htm` and `/drcom/chkstatus` to port 80 across both platforms.
- Consolidated shared pure logic into `rust/core` (`redact.rs`, `cli.rs`, `config.rs`, `coordinator.clear_safety_state`) and removed duplicated Swift/Python regex redaction and CLI validation logic.
- Synced all macOS & Windows bugfixes from `main` (operation-slot queueing and outer task cancellation, password/settings save clearing fatal/backoff fuse, dynamic legacy config hot-reload, Teaching SRun `E2553` & same-host HTTPS redirect support, non-blocking detector probes, symlink-safe authentication lock, and untruncated diagnostic logs).

## 2.0.0-beta.1 - 2026-07-28

### Added

- Teaching-area SRun Provider with dynamic ACID/client-IP discovery, strict JSONP, BX1 crypto vectors and post-login confirmation.
- Single Dorm/Teaching Coordinator with independent switches, mutual exclusion, generation cancellation, bounded backoff and fatal-error fuse.
- Independent macOS and Windows JSON CLI surfaces for optional Codex Butler integration.
- Per-Provider credential references and sanitized dual-Provider status in native desktop clients.
- Shared schemas, fixtures, error codes, offline acceptance evidence and release safety documentation.

### Security

- Credential reads moved behind environment, source-route, portal-identity and explicit-offline gates.
- Authentication transports require the verified local source address; SRun retains default TLS validation and bypasses system proxy settings.
- Extended log/diagnostic redaction and permission checks for SRun-derived fields and authentication URLs.
- Teaching logout remains disabled until a campus-safe contract is verified.
- Optional `SZUNETFeature` integration is a password-free CLI consumer only; it cannot instantiate Core, Provider, Coordinator, Keychain/configuration ownership or its own automatic-login scheduler.
- Windows status/check, Provider selection, login and logout now share the same Coordinator and cross-process operation lock; status remains credential-free.

### Compatibility

- Dorm Dr.COM/ePortal remains enabled by default and preserves its existing behavior/tests.
- Teaching is disabled by default after migration.
- Existing credentials are referenced in place; no password is copied to configuration.

### Validation boundary

All Teaching results in this prerelease are offline/synthetic. Real campus login, Apple notarization, Windows Authenticode and Defender/SmartScreen results must be recorded separately before promotion to RC or a public stable release.
