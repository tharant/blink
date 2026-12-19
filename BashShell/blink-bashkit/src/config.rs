use std::collections::BTreeMap;

use serde_json::{Map, Value};

#[derive(Debug, Clone)]
pub struct LimitsConfig {
    pub max_commands: usize,
    pub exec_timeout_ms: u64,
}

impl Default for LimitsConfig {
    fn default() -> Self {
        Self {
            max_commands: 10_000,
            exec_timeout_ms: 15_000,
        }
    }
}

#[derive(Debug, Clone)]
pub struct Config {
    pub cwd: String,
    pub home: String,
    pub tmp: String,
    pub env: BTreeMap<String, String>,
    pub rc_path: String,
    pub host_commands: Vec<String>,
    pub excluded_interactive: Vec<String>,
    pub limits: LimitsConfig,
}

impl Config {
    pub fn parse(json: &str) -> Result<Self, String> {
        let value: Value =
            serde_json::from_str(json).map_err(|e| format!("invalid config JSON: {e}"))?;
        let obj = value
            .as_object()
            .ok_or_else(|| "config JSON must be an object".to_string())?;

        let cwd = required_string(obj, "cwd")?;
        let home = required_string(obj, "home")?;
        validate_abs_path("cwd", &cwd)?;
        validate_abs_path("home", &home)?;
        let tmp = optional_string(obj, "tmp")?.unwrap_or_default();
        if !tmp.is_empty() {
            validate_abs_path("tmp", &tmp)?;
        }

        let env = optional_env(obj)?;
        let rc_path = optional_string(obj, "rc_path")?.unwrap_or_default();
        if rc_path.contains('\0') {
            return Err("config field `rc_path` must not contain NUL".to_string());
        }
        if !rc_path.is_empty() {
            validate_abs_path("rc_path", &rc_path)?;
        }
        let host_commands = optional_string_array(obj, "host_commands")?;
        let excluded_interactive = optional_string_array(obj, "excluded_interactive")?;
        let limits = optional_limits(obj)?;

        Ok(Self {
            cwd,
            home,
            tmp,
            env,
            rc_path,
            host_commands,
            excluded_interactive,
            limits,
        })
    }
}

fn validate_abs_path(field: &str, value: &str) -> Result<(), String> {
    if value.contains('\0') {
        return Err(format!("config field `{field}` must not contain NUL"));
    }
    if !value.starts_with('/') {
        return Err(format!("config field `{field}` must be an absolute path"));
    }
    Ok(())
}

fn required_string(obj: &Map<String, Value>, field: &str) -> Result<String, String> {
    match obj.get(field) {
        Some(Value::String(s)) => Ok(s.clone()),
        Some(_) => Err(format!("config field `{field}` must be a string")),
        None => Err(format!("config JSON missing string field `{field}`")),
    }
}

fn optional_string(obj: &Map<String, Value>, field: &str) -> Result<Option<String>, String> {
    match obj.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(_) => Err(format!("config field `{field}` must be a string")),
    }
}

fn optional_string_array(obj: &Map<String, Value>, field: &str) -> Result<Vec<String>, String> {
    match obj.get(field) {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Array(items)) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                match item {
                    Value::String(s) => {
                        if s.contains('\0') {
                            return Err(format!("config field `{field}` must not contain NUL"));
                        }
                        if !s.is_empty() {
                            out.push(s.clone());
                        }
                    }
                    _ => {
                        return Err(format!(
                            "config field `{field}` must be an array of strings"
                        ));
                    }
                }
            }
            Ok(out)
        }
        Some(_) => Err(format!(
            "config field `{field}` must be an array of strings"
        )),
    }
}

fn optional_env(obj: &Map<String, Value>) -> Result<BTreeMap<String, String>, String> {
    match obj.get("env") {
        None | Some(Value::Null) => Ok(BTreeMap::new()),
        Some(Value::Object(map)) => {
            let mut env = BTreeMap::new();
            for (k, v) in map {
                match v {
                    Value::String(s) => {
                        if k.contains('\0') || s.contains('\0') {
                            return Err("config field `env` must not contain NUL".to_string());
                        }
                        env.insert(k.clone(), s.clone());
                    }
                    _ => return Err(format!("config field `env.{k}` must be a string")),
                }
            }
            Ok(env)
        }
        Some(_) => Err("config field `env` must be an object".to_string()),
    }
}

fn optional_limits(obj: &Map<String, Value>) -> Result<LimitsConfig, String> {
    let mut limits = LimitsConfig::default();
    let Some(value) = obj.get("limits") else {
        return Ok(limits);
    };
    if value.is_null() {
        return Ok(limits);
    }
    let map = value
        .as_object()
        .ok_or_else(|| "config field `limits` must be an object".to_string())?;

    if let Some(v) = map.get("max_commands") {
        if !v.is_null() {
            let n = v.as_u64().ok_or_else(|| {
                "config field `limits.max_commands` must be a non-negative integer".to_string()
            })?;
            limits.max_commands = usize::try_from(n)
                .map_err(|_| "config field `limits.max_commands` is too large".to_string())?;
        }
    }
    if let Some(v) = map.get("exec_timeout_ms") {
        if !v.is_null() {
            let n = v.as_u64().ok_or_else(|| {
                "config field `limits.exec_timeout_ms` must be a non-negative integer".to_string()
            })?;
            if n == 0 {
                return Err(
                    "config field `limits.exec_timeout_ms` must be greater than zero".to_string(),
                );
            }
            limits.exec_timeout_ms = n;
        }
    }
    Ok(limits)
}
