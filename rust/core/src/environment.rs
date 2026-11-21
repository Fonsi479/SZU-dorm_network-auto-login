use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize)]
struct Observations {
    dorm_verified: bool,
    teaching_verified: bool,
    probes_off_campus: bool,
}

pub(crate) fn dispatch(operation: &str, args: &Value) -> Result<Value, String> {
    if operation != "classify" {
        return Err("CORE_UNKNOWN_OPERATION".into());
    }
    let observations: Observations =
        serde_json::from_value(args.clone()).map_err(|_| "CORE_INVALID_REQUEST")?;
    let category = match (observations.dorm_verified, observations.teaching_verified) {
        (true, true) => "ambiguous",
        (true, false) => "dorm",
        (false, true) => "teaching",
        (false, false) if observations.probes_off_campus => "nonCampus",
        (false, false) => "unknown",
    };
    Ok(json!({"category":category}))
}
