use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

const MIN_AUTO_AUTH_INTERVAL: f64 = 120.0;
const DORM_DISCONNECT_RETRY_DELAY: f64 = 30.0;

#[derive(Default, Deserialize, Serialize)]
struct Machine {
    generation: u64,
    state: State,
    history: BTreeMap<String, History>,
}

#[derive(Default, Deserialize, Serialize)]
struct History {
    failures: usize,
    until: Option<f64>,
    #[serde(default)]
    last_error_code: Option<String>,
    fatal: Option<String>,
    #[serde(default)]
    auto_not_before: Option<f64>,
    #[serde(default)]
    disconnect_retry_at: Option<f64>,
    #[serde(default)]
    disconnect_retry_requires_priority: bool,
}

#[derive(Default, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum State {
    #[default]
    Idle,
    Probing,
    Ambiguous,
    NonCampus,
    CheckingSession {
        provider: String,
    },
    Online {
        provider: String,
    },
    Offline {
        provider: String,
    },
    AuthorizingCredentialUse {
        provider: String,
    },
    LoggingIn {
        provider: String,
        #[serde(default)]
        can_arm_disconnect_retry: bool,
    },
    LoggingOut {
        provider: String,
    },
    BackingOff {
        provider: String,
        until: f64,
    },
    Cancelled,
    Fatal {
        provider: String,
        code: String,
    },
}

#[derive(Clone, Copy, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Operation {
    Login,
    Force,
    Recover,
    Logout,
    Status,
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct Request {
    machine: Option<Machine>,
    generation: Option<u64>,
    operation: Option<Operation>,
    requested: Option<String>,
    automatic: bool,
    automatic_enabled: bool,
    prefer_this_mac: bool,
    paused: bool,
    cancelled: bool,
    providers: Vec<Provider>,
    probes: Vec<Probe>,
    provider: Option<String>,
    session: Option<Session>,
    outcome: Option<String>,
    error_code: Option<String>,
    retryable: bool,
    now: Option<f64>,
    jitter: f64,
}

#[derive(Deserialize)]
struct Provider {
    id: String,
    enabled: bool,
    environment_verified: bool,
}

#[derive(Deserialize)]
struct Probe {
    id: String,
    support: String,
    confidence: String,
    source_verified: bool,
    error_code: Option<String>,
}

impl Probe {
    fn verified(&self) -> bool {
        self.support == "supported" && self.confidence == "verified" && self.source_verified
    }

    fn ambiguous(&self) -> bool {
        self.support == "ambiguous"
    }
}

#[derive(Deserialize)]
struct Session {
    state: String,
    account_match: Option<bool>,
    #[serde(default)]
    session_matches: bool,
    #[serde(default)]
    account_conflict: bool,
    exact_online_record_present: Option<bool>,
    #[allow(dead_code)]
    online_device_count: Option<u64>,
    #[allow(dead_code)]
    online_device_limit: Option<u64>,
    error_code: Option<String>,
}

pub(crate) fn dispatch(op: &str, args: &Value) -> Result<Value, String> {
    if op == "automatic_action" {
        return Ok(automatic_action(args));
    }
    let mut request: Request =
        serde_json::from_value(args.clone()).map_err(|_| "INVALID_COORDINATOR_INPUT".to_owned())?;
    if op == "legacy_session" {
        if !matches!(request.operation, Some(Operation::Login | Operation::Force)) {
            return Err("INVALID_COORDINATOR_INPUT".to_owned());
        }
        let provider = "dorm";
        request.provider = Some(provider.to_owned());
        if request.session.as_ref().is_some_and(|session| {
            session.account_match == Some(false)
                || session.error_code.as_deref() == Some("SESSION_UNKNOWN")
        }) {
            return Ok(blocked(Some(provider), "SESSION_UNKNOWN"));
        }
        let mut machine = Machine {
            state: State::CheckingSession {
                provider: provider.to_owned(),
            },
            ..Machine::default()
        };
        return Ok(session(&mut machine, &request));
    }
    if op == "new" {
        return Ok(json!({
            "machine": Machine { generation: request.generation.ok_or("INVALID_COORDINATOR_INPUT")?, ..Machine::default() },
            "decision": { "action": "ready" }
        }));
    }
    let mut machine = request.machine.take().ok_or("INVALID_COORDINATOR_STATE")?;
    let decision = match op {
        "network_changed" => {
            let generation = request.generation.ok_or("INVALID_COORDINATOR_INPUT")?;
            if generation != machine.generation {
                machine.generation = generation;
                // Failure backoff, fatal fuses, and the automatic authentication
                // pacing budget survive network/path churn so flapping interfaces
                // cannot bypass rate limits or create login loops.
                if let Some(history) = machine.history.get_mut("dorm") {
                    history.disconnect_retry_at = None;
                }
                machine.state = State::Cancelled;
            }
            json!({"action": "ready"})
        }
        "clear_safety_state" => {
            if let Some(provider) = request.provider.as_deref() {
                machine.history.remove(provider);
                match &machine.state {
                    State::Fatal {
                        provider: active, ..
                    }
                    | State::BackingOff {
                        provider: active, ..
                    } if active == provider => {
                        machine.state = State::Idle;
                    }
                    _ => {}
                }
            } else {
                machine.history.clear();
                if matches!(
                    machine.state,
                    State::Fatal { .. } | State::BackingOff { .. }
                ) {
                    machine.state = State::Idle;
                }
            }
            json!({"action": "ready"})
        }
        "validate" => {
            if let Some(code) = stale_code(&machine, &request) {
                blocked(request.provider.as_deref(), code)
            } else {
                json!({"action": "ready"})
            }
        }
        "preflight" | "prepare" | "select" | "session" | "credential" | "complete" => {
            if let Some(code) = stale_code(&machine, &request) {
                // A completion from an old operation cannot alter the new
                // network's state or install a backoff for that network.
                if code == "OPERATION_CANCELLED" {
                    machine.state = State::Cancelled;
                }
                blocked(request.provider.as_deref(), code)
            } else {
                match op {
                    "preflight" => preflight(&request),
                    "prepare" => {
                        let decision = preflight(&request);
                        if decision["action"] == "probe" {
                            machine.state = State::Probing;
                        }
                        decision
                    }
                    "select" => select(&mut machine, &request),
                    "session" => session(&mut machine, &request),
                    "credential" => credential(&mut machine, &request),
                    "complete" => complete(&mut machine, &request),
                    _ => unreachable!(),
                }
            }
        }
        _ => return Err("UNKNOWN_COORDINATOR_OPERATION".to_owned()),
    };
    Ok(json!({"machine": machine, "decision": decision}))
}

fn stale_code(machine: &Machine, input: &Request) -> Option<&'static str> {
    if input.generation != Some(machine.generation) {
        Some("ENV_NETWORK_CHANGED")
    } else if input.cancelled {
        Some("OPERATION_CANCELLED")
    } else {
        None
    }
}

fn blocked(provider: Option<&str>, code: &str) -> Value {
    json!({"action": "blocked", "provider": provider, "error_code": code})
}

fn preflight(input: &Request) -> Value {
    let requested = input.requested.as_deref();
    let Some(operation) = input.operation else {
        return blocked(requested, "INTERNAL_ERROR");
    };
    if operation != Operation::Status && operation != Operation::Logout {
        if input.paused || input.automatic && !input.automatic_enabled {
            return blocked(requested, "OPERATION_CANCELLED");
        }
        if operation == Operation::Force
            && (input.automatic || requested.is_some_and(|id| id != "dorm"))
        {
            return blocked(requested, "AUTH_DEVICE_REPLACEMENT_UNSUPPORTED");
        }
    }

    let explicit = input
        .providers
        .iter()
        .find(|entry| Some(entry.id.as_str()) == requested);
    if explicit.is_some_and(|entry| !entry.enabled) {
        return blocked(requested, "PROVIDER_DISABLED");
    }
    if operation == Operation::Logout && requested.is_some() && explicit.is_none() {
        return blocked(requested, "PROVIDER_DISABLED");
    }

    let providers = input
        .providers
        .iter()
        .filter(|entry| {
            entry.enabled
                && (operation != Operation::Logout
                    || requested.is_none()
                    || Some(entry.id.as_str()) == requested)
        })
        .map(|entry| entry.id.as_str())
        .collect::<Vec<_>>();
    if providers.is_empty() && operation != Operation::Status {
        return blocked(requested, "PROVIDER_DISABLED");
    }
    json!({"action": "probe", "providers": providers})
}

fn select(machine: &mut Machine, input: &Request) -> Value {
    let requested = input.requested.as_deref();
    if !matches!(machine.state, State::Probing) {
        return blocked(requested, "INTERNAL_ERROR");
    }
    let verified = input
        .probes
        .iter()
        .filter(|probe| probe.verified() && is_enabled(input, &probe.id))
        .collect::<Vec<_>>();
    let ambiguous = verified.len() > 1 || input.probes.iter().any(Probe::ambiguous);
    let disabled = input
        .providers
        .iter()
        .filter(|entry| !entry.enabled && entry.environment_verified)
        .collect::<Vec<_>>();
    let uncertain = input.probes.iter().any(|probe| {
        matches!(probe.support.as_str(), "supported" | "unknown") && probe.confidence != "verified"
    });
    if input.operation == Some(Operation::Status) {
        let chosen = verified
            .first()
            .filter(|_| !ambiguous)
            .map(|probe| probe.id.as_str());
        let rows = input
            .providers
            .iter()
            .map(|entry| {
                let (state, error_code) = if !entry.enabled {
                    ("blocked", Some("PROVIDER_DISABLED"))
                } else if ambiguous {
                    ("blocked", Some("ENV_AMBIGUOUS"))
                } else if Some(entry.id.as_str()) == chosen {
                    ("query", None)
                } else {
                    let error = input
                        .probes
                        .iter()
                        .find(|probe| probe.id == entry.id)
                        .and_then(|probe| probe.error_code.as_deref());
                    ("unknown", error.or(Some("ENV_NON_CAMPUS")))
                };
                (
                    entry.id.as_str(),
                    json!({"enabled": entry.enabled, "state": state, "error_code": error_code}),
                )
            })
            .collect::<BTreeMap<_, _>>();
        if let Some(provider) = chosen {
            machine.state = State::CheckingSession {
                provider: provider.to_owned(),
            };
            return json!({
                "action": "session", "provider": provider, "network_context": provider, "rows": rows,
            });
        }
        let (network_context, error_code, state) = if ambiguous {
            ("ambiguous", "ENV_AMBIGUOUS", State::Ambiguous)
        } else if input.providers.iter().all(|provider| !provider.enabled) {
            ("nonCampus", "PROVIDER_DISABLED", State::NonCampus)
        } else {
            ("nonCampus", "ENV_NON_CAMPUS", State::NonCampus)
        };
        machine.state = state;
        return json!({
            "action": "done", "network_context": network_context, "rows": rows, "error_code": error_code,
        });
    }
    if ambiguous
        || (!disabled.is_empty()
            && !verified.is_empty()
            && input.operation != Some(Operation::Logout))
    {
        machine.state = State::Ambiguous;
        return blocked(
            requested.or_else(|| verified.first().map(|probe| probe.id.as_str())),
            "ENV_AMBIGUOUS",
        );
    }
    let Some(probe) = verified.first() else {
        if input.operation == Some(Operation::Logout) && requested.is_some() {
            let error = input
                .probes
                .first()
                .and_then(|probe| probe.error_code.as_deref());
            return blocked(requested, error.unwrap_or("ENV_AMBIGUOUS"));
        }
        if let [single] = disabled.as_slice() {
            return blocked(Some(&single.id), "PROVIDER_DISABLED");
        }
        if uncertain || disabled.len() > 1 {
            machine.state = State::Ambiguous;
            return blocked(requested, "ENV_AMBIGUOUS");
        }
        machine.state = State::NonCampus;
        return blocked(requested, "ENV_NON_CAMPUS");
    };
    let provider = probe.id.as_str();
    if requested.is_some_and(|requested| requested != provider) {
        return blocked(requested, "ENV_AMBIGUOUS");
    }
    if input.operation == Some(Operation::Logout) {
        machine.state = State::LoggingOut {
            provider: provider.to_owned(),
        };
        return json!({"action": "logout", "provider": provider});
    }
    if input.operation == Some(Operation::Force) && provider != "dorm" {
        return blocked(Some(provider), "AUTH_DEVICE_REPLACEMENT_UNSUPPORTED");
    }
    if let Some(history) = machine.history.get(provider) {
        if let Some(code) = &history.fatal {
            machine.state = State::Fatal {
                provider: provider.to_owned(),
                code: code.clone(),
            };
            return blocked(Some(provider), code);
        }
    }
    machine.state = State::CheckingSession {
        provider: provider.to_owned(),
    };
    json!({"action": "session", "provider": provider})
}

fn is_enabled(input: &Request, provider: &str) -> bool {
    input
        .providers
        .iter()
        .any(|entry| entry.id == provider && entry.enabled)
}

fn session(machine: &mut Machine, input: &Request) -> Value {
    let provider = input.provider.as_deref();
    let (Some(provider), Some(session)) = (provider, input.session.as_ref()) else {
        return blocked(provider, "INTERNAL_ERROR");
    };
    if !matches!(&machine.state, State::CheckingSession { provider: active } if active == provider)
    {
        return blocked(Some(provider), "INTERNAL_ERROR");
    }
    if input.operation == Some(Operation::Status) {
        machine.state = match session.state.as_str() {
            "online" => State::Online {
                provider: provider.to_owned(),
            },
            "offline" => State::Offline {
                provider: provider.to_owned(),
            },
            _ => State::Idle,
        };
        return json!({
            "action": "done",
            "auto_login_provider": (session.state == "offline").then_some(provider),
        });
    }
    if session.account_conflict {
        let code = session.error_code.as_deref().unwrap_or("SESSION_UNKNOWN");
        return blocked(Some(provider), code);
    }
    let confirmed_dorm_offline = provider == "dorm"
        && session.state == "offline"
        && session.exact_online_record_present != Some(true)
        && !session.account_conflict;
    if input.operation == Some(Operation::Recover) && !confirmed_dorm_offline {
        if provider != "dorm" {
            return blocked(Some(provider), "PROVIDER_DISABLED");
        }
        match session.exact_online_record_present {
            Some(true) => return blocked(Some(provider), "NET_CAMPUS_EGRESS_UNAVAILABLE"),
            Some(false) => {}
            None => return blocked(Some(provider), "SESSION_UNKNOWN"),
        }
    } else if session.state == "online" && session.account_match == Some(true) {
        return json!({"action": "unchanged", "provider": provider, "error_code": "SESSION_ONLINE"});
    } else if session.state != "offline" {
        return blocked(
            Some(provider),
            session.error_code.as_deref().unwrap_or("SESSION_UNKNOWN"),
        );
    } else if session.exact_online_record_present == Some(true) {
        return blocked(Some(provider), "SESSION_UNKNOWN");
    }

    // Read-only online detection remains available during cooldown. Only an
    // actual authentication is held, before credentials are accessed.
    if let (Some(now), Some(history)) = (input.now, machine.history.get(provider)) {
        if let Some(until) = history.until.filter(|until| now < *until) {
            if input.automatic
                || history.last_error_code.as_deref() != Some("NET_SERVICE_UNAVAILABLE")
            {
                machine.state = State::BackingOff {
                    provider: provider.to_owned(),
                    until,
                };
                return blocked(Some(provider), "PROVIDER_BACKING_OFF");
            }
        }
        if input.automatic {
            // Check the local preference when spending a consecutive retry so
            // disabling priority takes effect even after a verified login.
            // A stale-session recovery or ambiguous portal result cannot use it.
            let retry_at = history.disconnect_retry_at.filter(|_| {
                input.operation == Some(Operation::Login)
                    && confirmed_dorm_offline
                    && (!history.disconnect_retry_requires_priority || input.prefer_this_mac)
                    && session.account_match != Some(false)
                    && session.error_code.is_none()
            });
            let earliest = history
                .auto_not_before
                .map(|until| retry_at.map_or(until, |retry| retry.min(until)));
            if let Some(until) = earliest.filter(|until| now < *until) {
                machine.state = State::BackingOff {
                    provider: provider.to_owned(),
                    until,
                };
                return blocked(Some(provider), "PROVIDER_BACKING_OFF");
            }
        }
    }
    machine.state = State::AuthorizingCredentialUse {
        provider: provider.to_owned(),
    };
    json!({"action": "credential", "provider": provider})
}

fn credential(machine: &mut Machine, input: &Request) -> Value {
    let provider = input.provider.as_deref();
    let Some(provider) = provider else {
        return blocked(provider, "INTERNAL_ERROR");
    };
    if !matches!(&machine.state, State::AuthorizingCredentialUse { provider: active } if active == provider)
    {
        return blocked(Some(provider), "INTERNAL_ERROR");
    }
    // The platform calls this immediately before opening the credential.
    // Re-read enablement and automatic mode after provider I/O finished.
    let gate = preflight(input);
    if gate["action"] != "probe" {
        return gate;
    }
    if !is_enabled(input, provider) {
        return blocked(Some(provider), "PROVIDER_DISABLED");
    }
    let mut can_arm_disconnect_retry = false;
    if let Some(now) = input.now {
        let history = machine.history.entry(provider.to_owned()).or_default();
        // Consume before opening credentials, even if this operation is cancelled.
        history.disconnect_retry_at = None;
        history.disconnect_retry_requires_priority =
            history.auto_not_before.is_some_and(|until| now < until);
        can_arm_disconnect_retry =
            provider == "dorm" && input.automatic && input.operation == Some(Operation::Login);
        let next = now + MIN_AUTO_AUTH_INTERVAL;
        history.auto_not_before = Some(
            history
                .auto_not_before
                .map_or(next, |existing| existing.max(next)),
        );
    }
    machine.state = State::LoggingIn {
        provider: provider.to_owned(),
        can_arm_disconnect_retry,
    };
    json!({"action": "login", "provider": provider})
}

fn complete(machine: &mut Machine, input: &Request) -> Value {
    if input.operation == Some(Operation::Logout) {
        if let Some(history) = input
            .provider
            .as_ref()
            .and_then(|id| machine.history.get_mut(id))
        {
            history.disconnect_retry_at = None;
        }
        if matches!(machine.state, State::Probing | State::LoggingOut { .. }) {
            machine.state = State::Idle;
        }
        return json!({"action": "done"});
    }
    if let Some(provider) = input.provider.as_deref() {
        let history = machine.history.entry(provider.to_owned()).or_default();
        if matches!(&machine.state, State::LoggingIn {
            provider: active, can_arm_disconnect_retry: true,
        } if active == provider)
            && input.outcome.as_deref() == Some("succeeded")
            && input
                .session
                .as_ref()
                .is_some_and(|s| s.state == "online" && s.session_matches)
        {
            history.disconnect_retry_at = input.now.map(|now| now + DORM_DISCONNECT_RETRY_DELAY);
        }
        machine.state = match input.outcome.as_deref() {
            Some("succeeded" | "unchanged") => {
                history.failures = 0;
                history.until = None;
                history.last_error_code = None;
                if input
                    .session
                    .as_ref()
                    .is_some_and(|session| session.state == "online")
                {
                    State::Online {
                        provider: provider.to_owned(),
                    }
                } else {
                    State::Idle
                }
            }
            Some("cancelled") => State::Cancelled,
            _ => {
                let code = input.error_code.as_deref().unwrap_or("INTERNAL_ERROR");
                if matches!(
                    code,
                    "AUTH_BAD_PASSWORD"
                        | "AUTH_ACCOUNT_NOT_FOUND"
                        | "AUTH_ACCOUNT_BLOCKED"
                        | "AUTH_PRODUCT_SUFFIX_INVALID"
                        | "NET_TLS_FAILED"
                        | "CRED_STORE_FAILURE"
                        | "CRED_MIGRATION_REQUIRED"
                ) {
                    history.fatal = Some(code.to_owned());
                    State::Fatal {
                        provider: provider.to_owned(),
                        code: code.to_owned(),
                    }
                } else if input.retryable && code != "AUTH_DEVICE_LIMIT" {
                    let delays = [120.0, 300.0, 600.0, 900.0];
                    let delay = delays[history.failures.min(delays.len() - 1)];
                    history.failures = (history.failures + 1).min(delays.len());
                    let now = input.now.unwrap_or(0.0);
                    let until = now + delay * (1.0 + input.jitter.clamp(0.0, 0.15));
                    history.until = Some(until);
                    history.last_error_code = Some(code.to_owned());
                    State::BackingOff {
                        provider: provider.to_owned(),
                        until,
                    }
                } else if code == "PROVIDER_BACKING_OFF"
                    || code == "ENV_AMBIGUOUS"
                    || code == "ENV_NON_CAMPUS"
                {
                    std::mem::take(&mut machine.state)
                } else {
                    State::Idle
                }
            }
        };
    }
    json!({"action": "done"})
}

fn automatic_action(args: &Value) -> Value {
    let provider = args["provider"].as_str();
    let state = args["state"].as_str();
    let egress = args["egress"].as_str();
    let error_code = args["error_code"].as_str().filter(|code| !code.is_empty());
    let initial_login = args["initial_login"].as_bool() == Some(true);
    let action = if args["enabled"].as_bool() != Some(true) {
        return json!({"action": "blocked", "error_code": "OPERATION_CANCELLED"});
    } else if initial_login && !matches!(error_code, Some("SESSION_ONLINE" | "SESSION_UNKNOWN")) {
        "keep"
    } else if provider == Some("dorm")
        && (matches!(state, Some("online" | "unknown")) || initial_login)
        && matches!(
            error_code,
            None | Some("SESSION_ONLINE" | "SESSION_UNKNOWN")
        )
    {
        match egress {
            None => "probe_egress",
            Some("available") => "online",
            Some("unavailable") => "recover",
            _ if initial_login => "keep",
            _ => return json!({"action": "blocked", "error_code": "ENV_SOURCE_ROUTE_UNVERIFIED"}),
        }
    } else if initial_login {
        "keep"
    } else if matches!(provider, Some("dorm" | "teaching")) && state == Some("offline") {
        "login"
    } else if matches!(provider, Some("dorm" | "teaching")) && state == Some("online") {
        "online"
    } else {
        let fallback = match provider {
            Some("dorm" | "teaching") => "SESSION_UNKNOWN",
            Some("ambiguous") => "ENV_AMBIGUOUS",
            _ => "ENV_NON_CAMPUS",
        };
        return json!({"action": "blocked", "error_code": error_code.unwrap_or(fallback)});
    };
    json!({"action": action})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clear_safety_state_resets_fatal_and_backoff_for_target_provider() {
        let created = dispatch("new", &json!({"generation": 0})).unwrap();
        let machine = created["machine"].clone();
        let completed = dispatch(
            "complete",
            &json!({
                "machine": machine,
                "generation": 0,
                "operation": "login",
                "provider": "dorm",
                "outcome": "failed",
                "error_code": "AUTH_BAD_PASSWORD",
                "retryable": false,
                "now": 100.0
            }),
        )
        .unwrap();
        assert_eq!(completed["machine"]["state"]["kind"], "fatal");

        let cleared = dispatch(
            "clear_safety_state",
            &json!({
                "machine": completed["machine"],
                "provider": "dorm"
            }),
        )
        .unwrap();
        assert_eq!(cleared["machine"]["state"]["kind"], "idle");
        assert!(cleared["machine"]["history"]
            .as_object()
            .unwrap()
            .is_empty());
    }
}
