# Changelog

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
