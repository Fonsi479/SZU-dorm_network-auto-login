//! Host timers deliver events. The core decides when a retry becomes eligible.
use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize)]
struct Schedule {
    intervals: Vec<f64>,
    success_interval: f64,
    advance_before_failure: bool,
    index: usize,
    interval: f64,
    deadline: f64,
    now: f64,
}

pub(crate) fn dispatch(event: &str, args: &Value) -> Result<Value, String> {
    let mut s: Schedule =
        serde_json::from_value(args.clone()).map_err(|_| "CORE_INVALID_REQUEST")?;
    if s.index >= s.intervals.len()
        || s.intervals.iter().any(|i| *i <= 0.0)
        || s.success_interval <= 0.0
    {
        return Err("CORE_INVALID_REQUEST".into());
    }
    let due = s.now >= s.deadline;
    match event {
        "consume" if !due => (),
        "consume" => {
            s.interval = s.intervals[s.index];
            s.deadline = s.now + s.interval;
        }
        "success" => {
            s.index = 0;
            s.interval = s.success_interval;
            s.deadline = s.now + s.interval;
        }
        "immediate" => {
            s.index = 0;
            s.interval = s.intervals[0];
            s.deadline = s.deadline.min(s.now);
        }
        "failure" => {
            let next = (s.index + 1).min(s.intervals.len() - 1);
            s.interval = s.intervals[if s.advance_before_failure {
                next
            } else {
                s.index
            }];
            s.index = next;
            s.deadline = s.now + s.interval;
        }
        _ => return Err("CORE_UNKNOWN_OPERATION".into()),
    }
    Ok(json!({"due": due, "index": s.index, "interval": s.interval, "deadline": s.deadline}))
}
