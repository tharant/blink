mod config;
pub mod ffi;
mod host;

use std::collections::BTreeSet;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::Duration;

use bashkit::hooks::{ExitEvent, HookAction};
use bashkit::{
    Bash, BuiltinRegistry, ExecutionLimits, ExecutionProfile, ExecutionProfileName, OutputCallback,
    StreamData,
};
use tokio::sync::Notify;

pub use ffi::{
    blink_bash, blink_bash_cancel, blink_bash_create, blink_bash_execute, blink_bash_free,
    blink_bash_free_string, blink_bash_host_cb, blink_bash_last_exit_requested, blink_bash_out_cb,
    blink_bash_version,
};

use config::Config;
use host::{ExcludedInteractiveBuiltin, HostBuiltin};

pub const VERSION: &str = "blink-bashkit 0.1.0 (bashkit 0.24.0)";

#[derive(Debug, Clone)]
pub struct HostRequest {
    pub name: String,
    pub argv: Vec<String>,
    pub stdin: Vec<u8>,
    pub cwd: String,
}

#[derive(Debug, Clone, Default)]
pub struct HostResponse {
    pub handled: bool,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    pub exit_code: i32,
}

pub type HostFn = Arc<dyn Fn(&HostRequest) -> HostResponse + Send + Sync>;
pub type OutFn = Arc<dyn Fn(i32, &[u8]) + Send + Sync>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShellError {
    InvalidConfig(String),
    InvalidInput(String),
    Cancelled,
    Timeout,
    Limit(String),
    Execution(String),
}

impl fmt::Display for ShellError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ShellError::InvalidConfig(m) => write!(f, "{m}"),
            ShellError::InvalidInput(m) => write!(f, "{m}"),
            ShellError::Cancelled => write!(f, "execution cancelled"),
            ShellError::Timeout => write!(f, "execution timed out"),
            ShellError::Limit(m) => write!(f, "{m}"),
            ShellError::Execution(m) => write!(f, "{m}"),
        }
    }
}

impl std::error::Error for ShellError {}

struct CancelStatus {
    epoch: u64,
    cancelled: bool,
}

struct CancelShared {
    token: Arc<AtomicBool>,
    notify: Notify,
    status: Mutex<CancelStatus>,
}

#[derive(Clone)]
pub struct CancelHandle {
    inner: Arc<CancelShared>,
}

fn lock_status(mutex: &Mutex<CancelStatus>) -> MutexGuard<'_, CancelStatus> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

impl CancelHandle {
    pub fn cancel(&self) {
        {
            let mut status = lock_status(&self.inner.status);
            status.epoch = status.epoch.wrapping_add(1);
            status.cancelled = true;
        }
        self.inner.token.store(true, Ordering::SeqCst);
        self.inner.notify.notify_one();
    }

    fn reset_for_execute(&self) -> u64 {
        let epoch = {
            let mut status = lock_status(&self.inner.status);
            status.cancelled = false;
            status.epoch
        };
        self.inner.token.store(false, Ordering::SeqCst);
        epoch
    }

    fn was_cancelled(&self, epoch: u64) -> bool {
        let status = lock_status(&self.inner.status);
        status.cancelled && status.epoch != epoch
    }
}

pub(crate) struct HostTasks {
    pending: Mutex<usize>,
    done: Condvar,
}

pub(crate) struct HostTaskGuard {
    tracker: Arc<HostTasks>,
}

impl HostTasks {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            pending: Mutex::new(0),
            done: Condvar::new(),
        })
    }

    pub(crate) fn begin(self: &Arc<Self>) -> HostTaskGuard {
        {
            let mut pending = match self.pending.lock() {
                Ok(guard) => guard,
                Err(poisoned) => poisoned.into_inner(),
            };
            *pending += 1;
        }
        HostTaskGuard {
            tracker: Arc::clone(self),
        }
    }

    pub(crate) fn wait_all(&self) {
        let mut pending = match self.pending.lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        };
        while *pending > 0 {
            pending = match self.done.wait(pending) {
                Ok(guard) => guard,
                Err(poisoned) => poisoned.into_inner(),
            };
        }
    }
}

impl Drop for HostTaskGuard {
    fn drop(&mut self) {
        match self.tracker.pending.lock() {
            Ok(mut pending) => {
                *pending = pending.saturating_sub(1);
                if *pending == 0 {
                    self.tracker.done.notify_all();
                }
            }
            Err(poisoned) => {
                let mut pending = poisoned.into_inner();
                *pending = pending.saturating_sub(1);
                if *pending == 0 {
                    self.tracker.done.notify_all();
                }
            }
        }
    }
}

pub struct Shell {
    rt: tokio::runtime::Runtime,
    bash: Bash,
    cancel: CancelHandle,
    timeout: Duration,
    out: Option<OutFn>,
    host_tasks: Arc<HostTasks>,
    exit_requested: Arc<AtomicBool>,
}

impl Drop for Shell {
    fn drop(&mut self) {
        // Wait for any abandoned/blocking host callback before the host context
        // and runtime are torn down (blink_bash_free documents this contract).
        self.host_tasks.wait_all();
    }
}

impl Shell {
    pub fn new(
        config_json: &str,
        host: Option<HostFn>,
        out: Option<OutFn>,
    ) -> Result<Shell, ShellError> {
        let cfg = Config::parse(config_json).map_err(ShellError::InvalidConfig)?;
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .map_err(|e| ShellError::Execution(format!("failed to build runtime: {e}")))?;

        let rc_host: Option<PathBuf> = if cfg.rc_path.is_empty() {
            None
        } else {
            let path = PathBuf::from(&cfg.rc_path);
            let metadata = std::fs::metadata(&path).map_err(|e| {
                ShellError::InvalidConfig(format!(
                    "rc_path is not accessible ({}): {e}",
                    cfg.rc_path
                ))
            })?;
            if !metadata.is_file() {
                return Err(ShellError::InvalidConfig(format!(
                    "rc_path is not a regular file: {}",
                    cfg.rc_path
                )));
            }
            Some(path)
        };

        let host_tasks = HostTasks::new();
        let excluded: BTreeSet<&str> = cfg
            .excluded_interactive
            .iter()
            .map(String::as_str)
            .collect();
        let registry = BuiltinRegistry::new();
        for name in &cfg.host_commands {
            if excluded.contains(name.as_str()) {
                continue;
            }
            registry.insert(
                name.clone(),
                Arc::new(HostBuiltin::new(
                    name.clone(),
                    host.clone(),
                    Arc::clone(&host_tasks),
                )),
            );
        }
        for name in &cfg.excluded_interactive {
            registry.insert(
                name.clone(),
                Arc::new(ExcludedInteractiveBuiltin::new(name.clone())),
            );
        }

        let timeout_ms = cfg.limits.exec_timeout_ms.max(1);
        let limits = ExecutionLimits::new()
            .max_commands(cfg.limits.max_commands)
            .timeout(Duration::from_millis(timeout_ms));

        // Plan real-fs mounts: home, cwd, and the rc file's parent directory
        // when the rc lives outside home/cwd. Each host directory is mounted at
        // the same absolute VFS path and allowlisted.
        let mut mounts: Vec<(PathBuf, PathBuf, bool)> = Vec::new();
        let mut allowed: Vec<PathBuf> = Vec::new();

        let home_host = PathBuf::from(&cfg.home);
        if let Some(host_dir) = mount_host_dir(&home_host) {
            mounts.push((host_dir.clone(), PathBuf::from(&cfg.home), false));
            allowed.push(host_dir);
        }
        let cwd_host = PathBuf::from(&cfg.cwd);
        let cwd_covered = mounts
            .iter()
            .any(|(host, _, _)| cwd_host == *host || cwd_host.starts_with(host));
        if !cwd_covered {
            if let Some(host_dir) = mount_host_dir(&cwd_host) {
                mounts.push((host_dir.clone(), PathBuf::from(&cfg.cwd), false));
                if !allowed.contains(&host_dir) {
                    allowed.push(host_dir);
                }
            }
        }
        if !cfg.tmp.is_empty() {
            let tmp_host = PathBuf::from(&cfg.tmp);
            let tmp_covered = mounts
                .iter()
                .any(|(host, _, _)| tmp_host == *host || tmp_host.starts_with(host));
            if !tmp_covered {
                if let Some(host_dir) = mount_host_dir(&tmp_host) {
                    mounts.push((host_dir.clone(), PathBuf::from(&cfg.tmp), false));
                    if !allowed.contains(&host_dir) {
                        allowed.push(host_dir);
                    }
                }
            }
        }

        let mut rc_text: Option<(String, String)> = None;
        if let Some(rc_path) = rc_host.as_ref() {
            let covered = mounts
                .iter()
                .any(|(host, _, _)| rc_path == host || rc_path.starts_with(host));
            if !covered {
                let parent = rc_path
                    .parent()
                    .map(Path::to_path_buf)
                    .unwrap_or_else(|| PathBuf::from("/"));
                if parent != Path::new("/") {
                    if let Some(parent_dir) = mount_host_dir(&parent) {
                        let already = mounts
                            .iter()
                            .any(|(host, vfs, _)| *host == parent_dir && *vfs == parent_dir);
                        if !already {
                            mounts.push((parent_dir.clone(), parent_dir.clone(), true));
                            if !allowed.contains(&parent_dir) {
                                allowed.push(parent_dir);
                            }
                        }
                    } else {
                        let bytes = std::fs::read(rc_path).map_err(|e| {
                            ShellError::InvalidConfig(format!(
                                "rc_path could not be read ({}): {e}",
                                cfg.rc_path
                            ))
                        })?;
                        rc_text = Some((
                            cfg.rc_path.clone(),
                            String::from_utf8_lossy(&bytes).into_owned(),
                        ));
                    }
                } else {
                    let bytes = std::fs::read(rc_path).map_err(|e| {
                        ShellError::InvalidConfig(format!(
                            "rc_path could not be read ({}): {e}",
                            cfg.rc_path
                        ))
                    })?;
                    rc_text = Some((
                        cfg.rc_path.clone(),
                        String::from_utf8_lossy(&bytes).into_owned(),
                    ));
                }
            }
        }

        let exit_requested = Arc::new(AtomicBool::new(false));
        let exit_flag = Arc::clone(&exit_requested);
        let mut builder = Bash::builder()
            .profile(ExecutionProfile::named(ExecutionProfileName::Interactive))
            .username("blink")
            .hostname("blink")
            .cwd(&cfg.cwd)
            .limits(limits)
            .on_exit(Box::new(move |event: ExitEvent| {
                exit_flag.store(true, Ordering::SeqCst);
                HookAction::Continue(event)
            }))
            .builtin_registry(registry);
        for (key, value) in &cfg.env {
            builder = builder.env(key.clone(), value.clone());
        }
        builder = builder.env("HOME", cfg.home.clone());
        for (host, vfs, readonly) in mounts {
            builder = if readonly {
                builder.mount_real_readonly_at(host, vfs)
            } else {
                builder.mount_real_readwrite_at(host, vfs)
            };
        }
        if let Some((path, content)) = rc_text {
            builder = builder.mount_readonly_text(path, content);
        }
        if !allowed.is_empty() {
            builder = builder.allowed_mount_paths(allowed);
        }

        let bash = builder.build();
        let token = bash.cancellation_token();
        let cancel = CancelHandle {
            inner: Arc::new(CancelShared {
                token,
                notify: Notify::new(),
                status: Mutex::new(CancelStatus {
                    epoch: 0,
                    cancelled: false,
                }),
            }),
        };

        let mut shell = Shell {
            rt,
            bash,
            cancel,
            timeout: Duration::from_millis(timeout_ms),
            out,
            host_tasks,
            exit_requested,
        };

        // bashkit's shopt expand_aliases defaults off; interactive bash turns
        // it on by default so aliases from ~/.bashrc work in the REPL.
        let _ = shell.execute("shopt -s expand_aliases");

        if !cfg.rc_path.is_empty() {
            let rc_path = cfg.rc_path.clone();
            let fs = shell.bash.fs();
            let exists = shell
                .rt
                .block_on(async move { fs.exists(Path::new(&rc_path)).await.unwrap_or(false) });
            if !exists {
                return Err(ShellError::InvalidConfig(format!(
                    "rc_path is not visible in the shell filesystem: {}",
                    cfg.rc_path
                )));
            }
            let script = format!("source {}", shell_single_quote(&cfg.rc_path));
            let _ = shell.execute(&script);
        }

        Ok(shell)
    }

    pub fn execute(&mut self, script: &str) -> Result<i32, ShellError> {
        self.execute_bytes(script.as_bytes())
    }

    pub fn execute_bytes(&mut self, script: &[u8]) -> Result<i32, ShellError> {
        let script = std::str::from_utf8(script)
            .map_err(|e| ShellError::InvalidInput(format!("script is not valid UTF-8: {e}")))?;

        let my_epoch = self.cancel.reset_for_execute();
        self.exit_requested.store(false, Ordering::SeqCst);
        let cancel = self.cancel.clone();
        let out = self.out.clone();
        let timeout = self.timeout;
        let rt = &self.rt;
        let bash = &mut self.bash;

        let result = rt.block_on(async move {
            enum Outcome {
                Done(bashkit::Result<bashkit::ExecResult>),
                Cancelled,
                Timeout,
            }

            let callback: OutputCallback = Box::new(move |stdout: &StreamData, stderr: &StreamData| {
                if let Some(sink) = &out {
                    if !stdout.is_empty() {
                        sink(1, stdout.as_bytes());
                    }
                    if !stderr.is_empty() {
                        sink(2, stderr.as_bytes());
                    }
                }
            });

            let outer_timeout = timeout
                .checked_add(Duration::from_millis(250))
                .unwrap_or(timeout);
            let now = tokio::time::Instant::now();
            let deadline = now
                .checked_add(outer_timeout)
                .unwrap_or_else(|| now + Duration::from_secs(365 * 24 * 3600));
            let fut = bash.exec_streaming(script, callback);
            tokio::pin!(fut);

            let outcome = loop {
                tokio::select! {
                    res = &mut fut => break Outcome::Done(res),
                    _ = cancel.inner.notify.notified() => {
                        if cancel.was_cancelled(my_epoch) {
                            // Give bashkit's cooperative cancel a brief chance
                            // to unwind at a command boundary, then drop the
                            // execute future as the task-abort fallback.
                            match tokio::time::timeout(Duration::from_millis(100), fut.as_mut()).await {
                                Ok(res) => break Outcome::Done(res),
                                Err(_) => break Outcome::Cancelled,
                            }
                        }
                    }
                    _ = tokio::time::sleep_until(deadline) => break Outcome::Timeout,
                }
            };

            match outcome {
                Outcome::Done(Ok(result)) => Ok(result.exit_code),
                Outcome::Done(Err(err)) => Err(map_bashkit_error(err)),
                Outcome::Cancelled => Err(ShellError::Cancelled),
                Outcome::Timeout => Err(ShellError::Timeout),
            }
        });
        if !matches!(&result, Ok(_)) {
            // A cancelled/timed-out/failed execute did not exit the shell.
            self.exit_requested.store(false, Ordering::SeqCst);
        }
        result
    }

    /// Whether the last completed `execute` took the shell `exit` control
    /// flow (e.g. `exit`, `exit N`, or a compound `if ...; then exit; fi`).
    /// Non-executed `exit` words (`true || exit`, `false && exit`) do not set
    /// this flag; exits consumed by a subshell or pipeline stage do not either.
    pub fn last_exit_requested(&self) -> bool {
        self.exit_requested.load(Ordering::SeqCst)
    }

    pub fn cancel(&self) {
        self.cancel.cancel();
    }

    pub fn cancel_handle(&self) -> CancelHandle {
        self.cancel.clone()
    }
}

fn map_bashkit_error(err: bashkit::Error) -> ShellError {
    match err {
        bashkit::Error::Cancelled => ShellError::Cancelled,
        bashkit::Error::ResourceLimit(limit) => match limit {
            bashkit::LimitExceeded::Timeout(_) => ShellError::Timeout,
            other => ShellError::Limit(format!("resource limit exceeded: {other}")),
        },
        other => ShellError::Execution(other.to_string()),
    }
}

fn mount_host_dir(path: &Path) -> Option<PathBuf> {
    if !path.is_absolute() || path == Path::new("/") {
        return None;
    }
    if path.is_dir() {
        Some(path.to_path_buf())
    } else {
        None
    }
}

fn shell_single_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

pub fn version() -> &'static str {
    VERSION
}
