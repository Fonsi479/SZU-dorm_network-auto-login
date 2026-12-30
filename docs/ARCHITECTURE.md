# Architecture

```text
MacManager ---- SZUNETEmbedded ----+
                                    |
Standalone App --------------------+---- high-level product controller
                                    |
scripts / legacy host -- JSON CLI -+
             |
   Rust coordinator and scheduler
     /                   \
Rust DrCOM            Rust SRun
     \                   /
source-bound transport + system credential broker
```

The Coordinator is the only Provider decision owner and authentication scheduler. Credential-free status/check, provider selection, login and logout all pass through its global mutual exclusion, network generation and cancellation gates; authentication additionally uses the cross-process lease. UI, product services and adapters cannot call a Provider or credential store directly.

Dorm and Teaching have separate enablement, account labels and credential references. Status probes are credential-free. Exactly one Provider must be verified before a credential is opened; two verified Providers are an ambiguous environment and fail closed.

Dorm recovery checks the local session on a timer and on network changes. A stale Portal-online result requires a failed source-bound, proxy-free egress probe, `exactOnlineRecordPresent=false` and no account conflict before an ordinary login. Aggregate occupancy is display-only. The iPad shortcut also ignores occupancy and submits at most one login per invocation.

On macOS and Windows, a verified automatic Dorm login can permit another attempt after 30 seconds if the computer goes offline again on the same network. Consecutive early retries require desktop priority, enabled by default. An existing macOS opt-out is preserved. A rejected login cannot grant an early retry.

`SZUNETEmbedded` is the public in-process owner surface for macOS hosts; it composes Core, shared state, ownership, credential mode and management UI without importing private host code. MacManager and the standalone App use different lifecycle shells around that same runtime. `SZUNETFeature` stays transport-neutral and retains the JSON CLI client without depending on `SZUNetCore`.

Shared automation has exactly one persistent owner. Non-owners may issue explicit manual operations, while scheduled authentication must revalidate ownership immediately before Core can open a credential. There is no automatic failover.

The Rust crate in `rust/core/` owns protocol interpretation, request planning, environment classification, login decisions, retry deadlines and coordinator state transitions. Swift and Python adapters execute the requested effects using their native source-bound transports, clocks, cancellation primitives, operation locks and credential stores. The coordinator state belongs to its host instance and is passed back to Rust on each transition.

Both adapters call the same in-process C ABI. Input and output are length-delimited JSON. The host frees each response through `szu_core_free`. The public JSON CLI is a separate command interface; credentials and protocol replies passed through the private ABI must never be written to the CLI, logs or state files.

On macOS SwiftPM links the universal static XCFramework into the menu-bar app, CLI and embedded hosts. Windows packages the matching Rust authentication DLL inside each x64 or ARM64 executable. The GUI embeds a local TypeScript document and a separate native WebView2 window library. A bounded in-process message bridge hands UI actions to the Python service and returns masked state. Closing that window hides it behind a notification-area icon while the Python service keeps running, and one resident client is allowed per user session. The JSON CLI runs independently of WebView2. The two releases continue to use separate platform-specific UI, packaging and signing. `protocol-spec/` contains the shared contracts and synthetic fixtures.
