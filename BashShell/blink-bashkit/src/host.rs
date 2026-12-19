use std::sync::Arc;

use bashkit::{Builtin, BuiltinContext, ExecResult, StreamData, async_trait};

use crate::{HostFn, HostRequest, HostResponse, HostTasks};

/// Custom builtin that delegates a host command to the Blink callback.
pub struct HostBuiltin {
    name: String,
    host: Option<HostFn>,
    tasks: Arc<HostTasks>,
}

impl HostBuiltin {
    pub fn new(name: String, host: Option<HostFn>, tasks: Arc<HostTasks>) -> Self {
        Self { name, host, tasks }
    }
}

#[async_trait]
impl Builtin for HostBuiltin {
    async fn execute(&self, ctx: BuiltinContext<'_>) -> bashkit::Result<ExecResult> {
        let mut argv = Vec::with_capacity(ctx.args.len() + 1);
        argv.push(self.name.clone());
        argv.extend(ctx.args.iter().cloned());
        let stdin = ctx.stdin.map(|s| s.as_bytes().to_vec()).unwrap_or_default();
        let cwd = ctx.cwd.to_string_lossy().into_owned();

        let request = HostRequest {
            name: self.name.clone(),
            argv,
            stdin,
            cwd,
        };

        let response = match &self.host {
            Some(callback) => {
                let callback = Arc::clone(callback);
                let name = self.name.clone();
                let task_guard = self.tasks.begin();
                // Run the blocking host bridge off the current-thread runtime so
                // cancel/timeout/deadline can still be polled while it runs.
                let join = tokio::task::spawn_blocking(move || {
                    let _task_guard = task_guard;
                    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        callback(&request)
                    })) {
                        Ok(response) => response,
                        Err(_) => HostResponse {
                            handled: false,
                            stdout: Vec::new(),
                            stderr: format!("{}: host callback panicked\n", name).into_bytes(),
                            exit_code: 1,
                        },
                    }
                });
                match join.await {
                    Ok(response) => response,
                    Err(e) => HostResponse {
                        handled: false,
                        stdout: Vec::new(),
                        stderr: format!("{}: host callback task failed: {e}\n", self.name)
                            .into_bytes(),
                        exit_code: 1,
                    },
                }
            }
            None => HostResponse {
                handled: false,
                stdout: Vec::new(),
                stderr: format!("{}: no host callback available\n", self.name).into_bytes(),
                exit_code: 1,
            },
        };

        if !response.handled {
            let stderr = if response.stderr.is_empty() {
                format!("{}: host command failed\n", self.name).into_bytes()
            } else {
                response.stderr
            };
            let exit_code = if response.exit_code != 0 {
                response.exit_code
            } else {
                1
            };
            let mut result = ExecResult::err(StreamData::from(stderr), exit_code);
            result.stdout = StreamData::from(response.stdout);
            return Ok(result);
        }

        let mut result = ExecResult::ok_bytes(response.stdout);
        result.stderr = StreamData::from(response.stderr);
        result.exit_code = response.exit_code;
        Ok(result)
    }
}

/// Builtin that rejects interactive commands before they reach the host bridge.
pub struct ExcludedInteractiveBuiltin {
    name: String,
}

impl ExcludedInteractiveBuiltin {
    pub fn new(name: String) -> Self {
        Self { name }
    }
}

#[async_trait]
impl Builtin for ExcludedInteractiveBuiltin {
    async fn execute(&self, _ctx: BuiltinContext<'_>) -> bashkit::Result<ExecResult> {
        let message = format!(
            "{}: interactive command not supported inside bash; run it from blink> or a host tab\n",
            self.name
        );
        Ok(ExecResult::err(StreamData::from(message), 126))
    }
}
