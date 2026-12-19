use std::ffi::{CStr, CString};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use blink_bashkit::{
    HostFn, HostRequest, HostResponse, OutFn, Shell, ShellError, blink_bash_cancel,
    blink_bash_create, blink_bash_execute, blink_bash_free, blink_bash_free_string,
    blink_bash_last_exit_requested, blink_bash_version,
};

fn make_config(
    cwd: &str,
    home: &str,
    rc_path: &str,
    host_commands: &[&str],
    excluded_interactive: &[&str],
    max_commands: usize,
    exec_timeout_ms: u64,
) -> String {
    serde_json::json!({
        "cwd": cwd,
        "home": home,
        "env": {},
        "rc_path": rc_path,
        "host_commands": host_commands,
        "excluded_interactive": excluded_interactive,
        "limits": {
            "max_commands": max_commands,
            "exec_timeout_ms": exec_timeout_ms,
        },
    })
    .to_string()
}

fn simple_config(max_commands: usize, exec_timeout_ms: u64) -> String {
    make_config(
        "/",
        "/home/blink",
        "",
        &[],
        &[],
        max_commands,
        exec_timeout_ms,
    )
}

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(tag: &str) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "blink-bashkit-{}-{}-{}",
            tag,
            std::process::id(),
            COUNTER.fetch_add(1, Ordering::SeqCst)
        ));
        std::fs::create_dir_all(&path).expect("create temp dir");
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }

    fn str(&self) -> String {
        self.path.to_string_lossy().into_owned()
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

#[derive(Default)]
struct OutLog {
    chunks: Vec<(i32, Vec<u8>)>,
}

impl OutLog {
    fn stdout(&self) -> String {
        let mut bytes = Vec::new();
        for (stream, chunk) in &self.chunks {
            if *stream == 1 {
                bytes.extend_from_slice(chunk);
            }
        }
        String::from_utf8_lossy(&bytes).into_owned()
    }

    fn stderr(&self) -> String {
        let mut bytes = Vec::new();
        for (stream, chunk) in &self.chunks {
            if *stream == 2 {
                bytes.extend_from_slice(chunk);
            }
        }
        String::from_utf8_lossy(&bytes).into_owned()
    }

    fn clear(&mut self) {
        self.chunks.clear();
    }
}

struct Harness {
    shell: Shell,
    out: Arc<Mutex<OutLog>>,
}

impl Harness {
    fn new(config: &str, host: Option<HostFn>) -> Self {
        let out = Arc::new(Mutex::new(OutLog::default()));
        let out_clone = Arc::clone(&out);
        let sink: OutFn = Arc::new(move |stream, bytes| {
            if let Ok(mut log) = out_clone.lock() {
                log.chunks.push((stream, bytes.to_vec()));
            }
        });
        let shell = Shell::new(config, host, Some(sink)).expect("shell create");
        Self { shell, out }
    }

    fn run(&mut self, script: &str) -> (Result<i32, ShellError>, String, String) {
        if let Ok(mut log) = self.out.lock() {
            log.clear();
        }
        let result = self.shell.execute(script);
        let log = self.out.lock().expect("out log");
        (result, log.stdout(), log.stderr())
    }
}

#[test]
fn pipeline_and_substitution_semantics() {
    let mut h = Harness::new(&simple_config(10_000, 5_000), None);

    let (res, out, err) = h.run("printf 'b\\na\\n' | sort");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "a\nb\n");

    let (res, out, err) = h.run(r#"echo "v=$(echo hi)"; x=1; echo $((x+2))"#);
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "v=hi\n3\n");

    let (res, out, err) = h.run("false | true; echo $?");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "0\n");

    let (res, out, err) = h.run("(cd /tmp && pwd); pwd");
    assert_eq!(res, Ok(0), "stderr: {err}");
    let lines: Vec<&str> = out.lines().collect();
    assert_eq!(lines, vec!["/tmp", "/"]);
}

#[test]
fn functions_aliases_rc_are_loaded() {
    let tmp = TempDir::new("rc");
    let rc = tmp.path().join(".bashrc");
    std::fs::write(&rc, "alias ll='echo LL'\nhi() { echo \"hi $1\"; }\n").expect("write rc");
    let tmp_s = tmp.str();
    let rc_s = rc.to_string_lossy().into_owned();
    let config = make_config(&tmp_s, &tmp_s, &rc_s, &[], &[], 10_000, 5_000);
    let mut h = Harness::new(&config, None);

    let (res, out, err) = h.run("shopt -s expand_aliases 2>/dev/null; ll; hi bob");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "LL\nhi bob\n");
}

#[test]
fn streaming_callback_receives_output() {
    let out = Arc::new(Mutex::new(OutLog::default()));
    let out_clone = Arc::clone(&out);
    let sink: OutFn = Arc::new(move |stream, bytes| {
        if let Ok(mut log) = out_clone.lock() {
            log.chunks.push((stream, bytes.to_vec()));
        }
    });
    let mut shell = Shell::new(&simple_config(10_000, 5_000), None, Some(sink)).expect("create");

    let res = shell
        .execute("for i in 1 2 3; do echo $i; done")
        .expect("execute");
    assert_eq!(res, 0);

    let log = out.lock().expect("log");
    let stdout_calls = log.chunks.iter().filter(|(s, _)| *s == 1).count();
    assert!(stdout_calls >= 1, "expected at least one stdout callback");
    assert_eq!(log.stdout(), "1\n2\n3\n");
}

#[test]
fn host_builtin_roundtrip_and_stdin() {
    let seen: Arc<Mutex<Vec<HostRequest>>> = Arc::new(Mutex::new(Vec::new()));
    let seen_clone = Arc::clone(&seen);
    let host: HostFn = Arc::new(move |req| {
        seen_clone.lock().expect("seen").push(req.clone());
        HostResponse {
            handled: true,
            stdout: b"ok\n".to_vec(),
            stderr: b"e".to_vec(),
            exit_code: 7,
        }
    });
    let config = make_config("/", "/home/blink", "", &["echo-host"], &[], 10_000, 5_000);
    let mut h = Harness::new(&config, Some(host));

    let (res, out, err) = h.run("printf 'in' | echo-host a b; echo rc=$?");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert!(out.contains("ok"), "stdout: {out:?}");
    assert!(out.contains("rc=7"), "stdout: {out:?}");
    assert!(err.contains('e'), "stderr: {err:?}");

    let requests = seen.lock().expect("seen");
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].name, "echo-host");
    assert_eq!(requests[0].argv, vec!["echo-host", "a", "b"]);
    assert_eq!(requests[0].stdin, b"in");
}

#[test]
fn host_builtin_shadows_bashkit_builtin() {
    let seen: Arc<Mutex<Vec<HostRequest>>> = Arc::new(Mutex::new(Vec::new()));
    let seen_clone = Arc::clone(&seen);
    let host: HostFn = Arc::new(move |req| {
        seen_clone.lock().expect("seen").push(req.clone());
        HostResponse {
            handled: true,
            stdout: b"blink-curl\n".to_vec(),
            stderr: Vec::new(),
            exit_code: 0,
        }
    });
    let config = make_config("/", "/home/blink", "", &["curl"], &[], 10_000, 5_000);
    let mut h = Harness::new(&config, Some(host));

    let (res, out, err) = h.run("curl http://x");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "blink-curl\n");

    let requests = seen.lock().expect("seen");
    assert_eq!(requests.len(), 1);
    assert_eq!(requests[0].argv, vec!["curl", "http://x"]);
}

#[test]
fn excluded_interactive_never_hits_host_cb() {
    let calls = Arc::new(AtomicUsize::new(0));
    let calls_clone = Arc::clone(&calls);
    let host: HostFn = Arc::new(move |_req| {
        calls_clone.fetch_add(1, Ordering::SeqCst);
        HostResponse {
            handled: true,
            stdout: b"should-not-run\n".to_vec(),
            stderr: Vec::new(),
            exit_code: 0,
        }
    });
    let config = make_config("/", "/home/blink", "", &["ssh"], &["ssh"], 10_000, 5_000);
    let mut h = Harness::new(&config, Some(host));

    let (res, _out, err) = h.run("ssh host");
    assert_eq!(res, Ok(126), "ssh must fail with exit 126");
    assert!(
        err.starts_with("ssh: "),
        "stderr must start with `<name>: `: {err:?}"
    );
    assert!(
        err.contains("interactive command not supported"),
        "stderr: {err:?}"
    );
    assert_eq!(calls.load(Ordering::SeqCst), 0);
}

#[test]
fn cancel_returns_within_one_second() {
    let config = simple_config(10_000, 15_000);
    let out = Arc::new(Mutex::new(OutLog::default()));
    let out_clone = Arc::clone(&out);
    let (started_tx, started_rx) = std::sync::mpsc::channel::<()>();
    let sink: OutFn = Arc::new(move |stream, bytes| {
        if stream == 1 && bytes.windows(7).any(|w| w == b"started") {
            let _ = started_tx.send(());
        }
        if let Ok(mut log) = out_clone.lock() {
            log.chunks.push((stream, bytes.to_vec()));
        }
    });
    let mut shell = Shell::new(&config, None, Some(sink)).expect("create");
    let cancel = shell.cancel_handle();

    let (tx, rx) = std::sync::mpsc::channel();
    let handle = std::thread::spawn(move || {
        let start = Instant::now();
        let result =
            shell.execute("cd /tmp; export BLINK_CANCEL_TEST=kept; echo started; sleep 100");
        let elapsed = start.elapsed();
        let _ = tx.send((shell, result, elapsed));
    });

    started_rx
        .recv_timeout(Duration::from_secs(2))
        .expect("execute did not reach `echo started`");
    let cancel_at = Instant::now();
    cancel.cancel();

    let (mut shell, result, _elapsed) = rx
        .recv_timeout(Duration::from_secs(1))
        .expect("execute did not return within 1s of cancel");
    assert!(
        cancel_at.elapsed() <= Duration::from_secs(1),
        "cancel took {:?}",
        cancel_at.elapsed()
    );
    assert!(
        matches!(result, Err(ShellError::Cancelled)),
        "expected cancelled result, got {result:?}"
    );
    handle.join().expect("execute thread");

    if let Ok(mut log) = out.lock() {
        log.clear();
    }
    let exit = shell.execute("echo ok").expect("shell usable after cancel");
    assert_eq!(exit, 0);
    {
        let log = out.lock().expect("log");
        assert_eq!(log.stdout(), "ok\n");
    }
    if let Ok(mut log) = out.lock() {
        log.clear();
    }
    let exit = shell
        .execute(r#"echo "$BLINK_CANCEL_TEST $(pwd)""#)
        .expect("state preserved after cancel");
    assert_eq!(exit, 0);
    let log = out.lock().expect("log");
    assert_eq!(log.stdout(), "kept /tmp\n");
}

#[test]
fn exec_timeout_bounds_runaway() {
    let config = simple_config(10_000, 300);
    let mut h = Harness::new(&config, None);

    let start = Instant::now();
    let (res, _out, _err) = h.run("sleep 100");
    let elapsed = start.elapsed();
    assert!(
        elapsed <= Duration::from_millis(1_500),
        "elapsed {elapsed:?}"
    );
    assert!(
        matches!(res, Err(ShellError::Timeout) | Err(ShellError::Cancelled)),
        "expected timeout/cancel error, got {res:?}"
    );

    let (res, out, err) = h.run("echo alive");
    assert_eq!(res, Ok(0), "shell unusable after timeout: stderr {err:?}");
    assert_eq!(out, "alive\n");
}

#[test]
fn limits_stop_runaway_loop() {
    let config = simple_config(50, 2_000);
    let mut h = Harness::new(&config, None);

    let start = Instant::now();
    let (res, _out, _err) = h.run("while true; do :; done");
    let elapsed = start.elapsed();
    assert!(
        elapsed <= Duration::from_millis(3_000),
        "elapsed {elapsed:?}"
    );
    match res {
        Err(ShellError::Limit(msg)) => assert!(
            msg.to_lowercase().contains("limit"),
            "unexpected limit message: {msg}"
        ),
        other => panic!("expected limit error, got {other:?}"),
    }
}

#[test]
fn invalid_config_and_bad_input_are_errors() {
    // Rust API: malformed JSON is an error, not a panic.
    match Shell::new("not json", None, None) {
        Err(ShellError::InvalidConfig(msg)) => assert!(!msg.is_empty()),
        Err(other) => panic!("expected InvalidConfig, got {other:?}"),
        Ok(_) => panic!("expected InvalidConfig, got Ok"),
    }

    // C ABI: malformed JSON returns a null handle and a non-empty freeable error.
    let bad = CString::new("not json").expect("cstring");
    let mut err: *mut std::ffi::c_char = ptr::null_mut();
    let h = unsafe { blink_bash_create(bad.as_ptr(), None, None, ptr::null_mut(), &mut err) };
    assert!(h.is_null(), "expected null handle");
    assert!(!err.is_null(), "expected error string");
    let msg = unsafe { CStr::from_ptr(err) }
        .to_string_lossy()
        .into_owned();
    assert!(!msg.is_empty());
    unsafe { blink_bash_free_string(err) };

    // Invalid UTF-8 input is an error, not a panic or crash.
    let mut shell = Shell::new(&simple_config(10_000, 5_000), None, None).expect("create");
    match shell.execute_bytes(&[0xff, 0xfe]) {
        Err(ShellError::InvalidInput(msg)) => assert!(!msg.is_empty()),
        other => panic!("expected InvalidInput, got {other:?}"),
    }
}

#[test]
fn mount_realfs_roundtrip() {
    let tmp = TempDir::new("mount");
    let tmp_s = tmp.str();
    let config = make_config(&tmp_s, &tmp_s, "", &[], &[], 10_000, 5_000);
    let mut h = Harness::new(&config, None);

    let script = format!("echo hi > {tmp_s}/f; cat {tmp_s}/f");
    let (res, out, err) = h.run(&script);
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "hi\n");

    let host_file = tmp.path().join("f");
    assert!(host_file.exists(), "host file was not created");
    assert_eq!(std::fs::read_to_string(host_file).expect("read"), "hi\n");
}

#[test]
fn ffi_abi_roundtrip_and_host_callback() {
    static OUT: Mutex<Vec<(i32, Vec<u8>)>> = Mutex::new(Vec::new());
    static HOST_CALLS: AtomicUsize = AtomicUsize::new(0);
    static HOST_NAME: Mutex<Option<String>> = Mutex::new(None);

    unsafe extern "C" fn host_cb(
        _user_data: *mut std::ffi::c_void,
        name: *const std::ffi::c_char,
        _argv: *const *const std::ffi::c_char,
        _argc: std::ffi::c_int,
        _stdin_bytes: *const std::ffi::c_char,
        _stdin_len: usize,
        _cwd: *const std::ffi::c_char,
        out_stdout: *mut *mut std::ffi::c_char,
        out_stdout_len: *mut usize,
        out_stderr: *mut *mut std::ffi::c_char,
        out_stderr_len: *mut usize,
        out_exit_code: *mut std::ffi::c_int,
    ) -> std::ffi::c_int {
        let name = unsafe { CStr::from_ptr(name) }
            .to_string_lossy()
            .into_owned();
        if let Ok(mut captured) = HOST_NAME.lock() {
            *captured = Some(name);
        }
        HOST_CALLS.fetch_add(1, Ordering::SeqCst);
        let payload = b"ffi-out\n";
        let buf = unsafe { libc::malloc(payload.len()) } as *mut std::ffi::c_char;
        if buf.is_null() {
            return 1;
        }
        unsafe {
            ptr::copy_nonoverlapping(
                payload.as_ptr() as *const std::ffi::c_char,
                buf,
                payload.len(),
            );
            *out_stdout = buf;
            *out_stdout_len = payload.len();
            *out_stderr = ptr::null_mut();
            *out_stderr_len = 0;
            *out_exit_code = 0;
        }
        0
    }

    unsafe extern "C" fn out_cb(
        _ctx: *mut std::ffi::c_void,
        stream: std::ffi::c_int,
        bytes: *const std::ffi::c_char,
        len: usize,
    ) {
        let slice = unsafe { std::slice::from_raw_parts(bytes as *const u8, len) };
        if let Ok(mut out) = OUT.lock() {
            out.push((stream, slice.to_vec()));
        }
    }

    let config = make_config("/", "/home/blink", "", &["ffi-host"], &[], 10_000, 5_000);
    let cfg = CString::new(config).expect("cfg");
    let mut err: *mut std::ffi::c_char = ptr::null_mut();
    let handle = unsafe {
        blink_bash_create(
            cfg.as_ptr(),
            Some(host_cb),
            Some(out_cb),
            ptr::null_mut(),
            &mut err,
        )
    };
    assert!(!handle.is_null(), "create failed: {:?}", unsafe {
        if err.is_null() {
            String::new()
        } else {
            CStr::from_ptr(err).to_string_lossy().into_owned()
        }
    });
    if !err.is_null() {
        unsafe { blink_bash_free_string(err) };
    }

    let script = "ffi-host a; echo rc=$?";
    let mut exit_code: std::ffi::c_int = -1;
    let mut exec_err: *mut std::ffi::c_char = ptr::null_mut();
    let rc = unsafe {
        blink_bash_execute(
            handle,
            script.as_ptr() as *const std::ffi::c_char,
            script.len(),
            &mut exit_code,
            &mut exec_err,
        )
    };
    assert_eq!(rc, 0, "execute error");
    assert!(exec_err.is_null());
    assert_eq!(exit_code, 0);
    assert_eq!(HOST_CALLS.load(Ordering::SeqCst), 1);
    assert_eq!(
        HOST_NAME.lock().expect("host name").as_deref(),
        Some("ffi-host")
    );

    {
        let out = OUT.lock().expect("out");
        let stdout: Vec<u8> = out
            .iter()
            .filter(|(s, _)| *s == 1)
            .flat_map(|(_, b)| b.iter().copied())
            .collect();
        let stdout = String::from_utf8_lossy(&stdout).into_owned();
        assert_eq!(stdout, "ffi-out\nrc=0\n");
    }

    let version = unsafe { CStr::from_ptr(blink_bash_version()) }
        .to_string_lossy()
        .into_owned();
    assert!(version.contains("bashkit 0.24.0"), "version: {version}");

    unsafe { blink_bash_cancel(handle) };
    unsafe { blink_bash_free(handle) };

    // Execute with a null handle returns a non-zero error and a freeable message.
    let mut bad_exit = 0;
    let mut bad_err: *mut std::ffi::c_char = ptr::null_mut();
    let rc = unsafe {
        blink_bash_execute(
            ptr::null_mut(),
            "echo x".as_ptr() as *const std::ffi::c_char,
            6,
            &mut bad_exit,
            &mut bad_err,
        )
    };
    assert_ne!(rc, 0);
    assert!(!bad_err.is_null());
    unsafe { blink_bash_free_string(bad_err) };
}

#[test]
fn cancel_abandons_slow_host_callback_without_leak() {
    use std::sync::atomic::AtomicBool;

    let started = Arc::new(AtomicBool::new(false));
    let completed = Arc::new(AtomicBool::new(false));
    let started_host = Arc::clone(&started);
    let completed_host = Arc::clone(&completed);
    let host: HostFn = Arc::new(move |_req| {
        started_host.store(true, Ordering::SeqCst);
        std::thread::sleep(Duration::from_secs(2));
        completed_host.store(true, Ordering::SeqCst);
        HostResponse {
            handled: true,
            stdout: b"late\n".to_vec(),
            stderr: Vec::new(),
            exit_code: 0,
        }
    });
    let config = make_config("/", "/home/blink", "", &["slow-host"], &[], 10_000, 15_000);
    let out = Arc::new(Mutex::new(OutLog::default()));
    let out_clone = Arc::clone(&out);
    let sink: OutFn = Arc::new(move |stream, bytes| {
        if let Ok(mut log) = out_clone.lock() {
            log.chunks.push((stream, bytes.to_vec()));
        }
    });
    let mut shell = Shell::new(&config, Some(host), Some(sink)).expect("create");
    let cancel = shell.cancel_handle();

    let overall = Instant::now();
    let (tx, rx) = std::sync::mpsc::channel();
    let handle = std::thread::spawn(move || {
        let result = shell.execute("slow-host");
        let _ = tx.send((shell, result));
    });

    let wait_start = Instant::now();
    while !started.load(Ordering::SeqCst) && wait_start.elapsed() < Duration::from_secs(1) {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert!(
        started.load(Ordering::SeqCst),
        "host callback did not start"
    );

    let cancel_at = Instant::now();
    cancel.cancel();
    let (slow_shell, result) = rx
        .recv_timeout(Duration::from_secs(1))
        .expect("execute did not return within 1s of cancel");
    assert!(
        cancel_at.elapsed() <= Duration::from_secs(1),
        "cancel took {:?}",
        cancel_at.elapsed()
    );
    assert!(
        matches!(result, Err(ShellError::Cancelled)),
        "expected cancelled result, got {result:?}"
    );
    handle.join().expect("execute thread");
    assert!(
        !completed.load(Ordering::SeqCst),
        "slow host callback finished before free"
    );

    // A fresh shell works while the abandoned callback is still sleeping.
    let mut fresh = Harness::new(&simple_config(10_000, 5_000), None);
    let (res, fresh_out, fresh_err) = fresh.run("echo ok");
    assert_eq!(res, Ok(0), "fresh shell stderr: {fresh_err}");
    assert_eq!(fresh_out, "ok\n");

    let free_at = Instant::now();
    drop(slow_shell);
    assert!(
        completed.load(Ordering::SeqCst),
        "free returned before the host callback completed"
    );
    assert!(
        free_at.elapsed() >= Duration::from_millis(500),
        "free did not wait for the slow callback (waited {:?})",
        free_at.elapsed()
    );
    assert!(
        overall.elapsed() < Duration::from_secs(5),
        "test took {:?}",
        overall.elapsed()
    );
    let _ = out;
}

#[test]
fn timeout_abandons_slow_host_callback() {
    use std::sync::atomic::AtomicBool;

    let started = Arc::new(AtomicBool::new(false));
    let completed = Arc::new(AtomicBool::new(false));
    let started_host = Arc::clone(&started);
    let completed_host = Arc::clone(&completed);
    let host: HostFn = Arc::new(move |_req| {
        started_host.store(true, Ordering::SeqCst);
        std::thread::sleep(Duration::from_secs(2));
        completed_host.store(true, Ordering::SeqCst);
        HostResponse {
            handled: true,
            stdout: b"late\n".to_vec(),
            stderr: Vec::new(),
            exit_code: 0,
        }
    });
    let config = make_config("/", "/home/blink", "", &["slow-host"], &[], 10_000, 300);
    let mut shell = Shell::new(&config, Some(host), None).expect("create");

    let overall = Instant::now();
    let res = shell.execute("slow-host");
    let elapsed = overall.elapsed();
    assert!(
        elapsed <= Duration::from_millis(1_500),
        "timeout took {elapsed:?}"
    );
    assert!(
        matches!(res, Err(ShellError::Timeout)),
        "expected timeout error, got {res:?}"
    );
    assert!(
        !completed.load(Ordering::SeqCst),
        "slow callback finished before execute returned"
    );

    let free_at = Instant::now();
    drop(shell);
    assert!(
        completed.load(Ordering::SeqCst),
        "free returned before the host callback completed"
    );
    assert!(
        free_at.elapsed() >= Duration::from_millis(500),
        "free did not wait for the slow callback (waited {:?})",
        free_at.elapsed()
    );
    assert!(
        overall.elapsed() < Duration::from_secs(5),
        "test took {:?}",
        overall.elapsed()
    );
}

#[test]
fn rc_outside_home_is_sourced_or_clearly_reported() {
    let rc_dir = TempDir::new("rc-outside");
    let rc = rc_dir.path().join("custom.bashrc");
    std::fs::write(&rc, "BLINK_RC_OUTSIDE=loaded\n").expect("write rc");
    let rc_s = rc.to_string_lossy().into_owned();
    let config = make_config("/", "/home/blink", &rc_s, &[], &[], 10_000, 5_000);
    let mut h = Harness::new(&config, None);
    let (res, out, err) = h.run(r#"echo "${BLINK_RC_OUTSIDE:-missing}""#);
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "loaded\n");

    let missing = rc_dir.path().join("does-not-exist.bashrc");
    let missing_s = missing.to_string_lossy().into_owned();
    let bad_config = make_config("/", "/home/blink", &missing_s, &[], &[], 10_000, 5_000);
    match Shell::new(&bad_config, None, None) {
        Err(ShellError::InvalidConfig(msg)) => {
            assert!(!msg.is_empty());
            assert!(
                msg.contains("rc_path") || msg.contains("rc"),
                "error should name rc_path: {msg:?}"
            );
        }
        Err(other) => panic!("expected InvalidConfig, got {other:?}"),
        Ok(_) => panic!("expected InvalidConfig for missing rc_path, got Ok"),
    }
}

#[test]
fn ffi_host_and_out_callbacks_receive_out_ctx_as_user_data() {
    static HOST_UD: AtomicUsize = AtomicUsize::new(0);
    static OUT_UD: AtomicUsize = AtomicUsize::new(0);
    static HOST_CALLS: AtomicUsize = AtomicUsize::new(0);

    unsafe extern "C" fn host_cb(
        user_data: *mut std::ffi::c_void,
        _name: *const std::ffi::c_char,
        _argv: *const *const std::ffi::c_char,
        _argc: std::ffi::c_int,
        _stdin_bytes: *const std::ffi::c_char,
        _stdin_len: usize,
        _cwd: *const std::ffi::c_char,
        out_stdout: *mut *mut std::ffi::c_char,
        out_stdout_len: *mut usize,
        out_stderr: *mut *mut std::ffi::c_char,
        out_stderr_len: *mut usize,
        out_exit_code: *mut std::ffi::c_int,
    ) -> std::ffi::c_int {
        HOST_UD.store(user_data as usize, Ordering::SeqCst);
        HOST_CALLS.fetch_add(1, Ordering::SeqCst);
        let payload = b"ud-out\n";
        let buf = unsafe { libc::malloc(payload.len()) } as *mut std::ffi::c_char;
        if buf.is_null() {
            return 1;
        }
        unsafe {
            ptr::copy_nonoverlapping(
                payload.as_ptr() as *const std::ffi::c_char,
                buf,
                payload.len(),
            );
            *out_stdout = buf;
            *out_stdout_len = payload.len();
            *out_stderr = ptr::null_mut();
            *out_stderr_len = 0;
            *out_exit_code = 0;
        }
        0
    }

    unsafe extern "C" fn out_cb(
        ctx: *mut std::ffi::c_void,
        _stream: std::ffi::c_int,
        _bytes: *const std::ffi::c_char,
        _len: usize,
    ) {
        OUT_UD.store(ctx as usize, Ordering::SeqCst);
    }

    let marker = 0xCAFE_1234usize;
    let ctx = marker as *mut std::ffi::c_void;
    let config = make_config("/", "/home/blink", "", &["ffi-ud-host"], &[], 10_000, 5_000);
    let cfg = CString::new(config).expect("cfg");
    let mut err: *mut std::ffi::c_char = ptr::null_mut();
    let handle =
        unsafe { blink_bash_create(cfg.as_ptr(), Some(host_cb), Some(out_cb), ctx, &mut err) };
    assert!(!handle.is_null(), "create failed");
    if !err.is_null() {
        unsafe { blink_bash_free_string(err) };
    }

    let script = "ffi-ud-host arg";
    let mut exit_code: std::ffi::c_int = -1;
    let mut exec_err: *mut std::ffi::c_char = ptr::null_mut();
    let rc = unsafe {
        blink_bash_execute(
            handle,
            script.as_ptr() as *const std::ffi::c_char,
            script.len(),
            &mut exit_code,
            &mut exec_err,
        )
    };
    assert_eq!(rc, 0, "execute error");
    assert!(exec_err.is_null());
    assert_eq!(exit_code, 0);
    assert_eq!(HOST_CALLS.load(Ordering::SeqCst), 1);
    assert_eq!(
        HOST_UD.load(Ordering::SeqCst),
        marker,
        "host_cb must receive out_ctx as user_data"
    );
    assert_eq!(
        OUT_UD.load(Ordering::SeqCst),
        marker,
        "out_cb must receive out_ctx as ctx"
    );

    unsafe { blink_bash_free(handle) };
}

#[test]
fn ffi_exit_request_accessor_reports_executed_exit() {
    let config = simple_config(10_000, 5_000);
    let cfg = CString::new(config).expect("cfg");
    let mut err: *mut std::ffi::c_char = ptr::null_mut();
    let handle = unsafe { blink_bash_create(cfg.as_ptr(), None, None, ptr::null_mut(), &mut err) };
    assert!(!handle.is_null(), "create failed");
    if !err.is_null() {
        unsafe { blink_bash_free_string(err) };
    }

    let run = |script: &str| -> (std::ffi::c_int, std::ffi::c_int, std::ffi::c_int) {
        let mut exit_code: std::ffi::c_int = -1;
        let mut exec_err: *mut std::ffi::c_char = ptr::null_mut();
        let rc = unsafe {
            blink_bash_execute(
                handle,
                script.as_ptr() as *const std::ffi::c_char,
                script.len(),
                &mut exit_code,
                &mut exec_err,
            )
        };
        if !exec_err.is_null() {
            unsafe { blink_bash_free_string(exec_err) };
        }
        let exited = unsafe { blink_bash_last_exit_requested(handle) };
        (rc, exit_code, exited)
    };

    assert_eq!(run("true || exit"), (0, 0, 0));
    assert_eq!(run("false && exit"), (0, 1, 0));
    assert_eq!(run("if true; then exit 4; fi"), (0, 4, 1));
    assert_eq!(run("echo still-open"), (0, 0, 0));
    assert_eq!(run("exit 9"), (0, 9, 1));

    unsafe { blink_bash_free(handle) };
}

#[test]
fn tmp_dir_is_mounted_roundtrip() {
    let tmp = TempDir::new("tmp-mount");
    let tmp_s = tmp.str();
    let config = serde_json::json!({
        "cwd": "/",
        "home": "/home/blink",
        "tmp": tmp_s,
        "env": {},
        "rc_path": "",
        "host_commands": [],
        "excluded_interactive": [],
        "limits": {
            "max_commands": 10_000,
            "exec_timeout_ms": 5_000,
        },
    })
    .to_string();
    let mut h = Harness::new(&config, None);

    let script = format!("echo tmp-hi > {tmp_s}/t; cat {tmp_s}/t");
    let (res, out, err) = h.run(&script);
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "tmp-hi\n");
    let host_file = tmp.path().join("t");
    assert!(host_file.exists(), "host file in tmp was not created");
    assert_eq!(
        std::fs::read_to_string(host_file).expect("read"),
        "tmp-hi\n"
    );

    let relative_config = serde_json::json!({
        "cwd": "/",
        "home": "/home/blink",
        "tmp": "relative/tmp",
        "env": {},
        "rc_path": "",
    })
    .to_string();
    match Shell::new(&relative_config, None, None) {
        Err(ShellError::InvalidConfig(msg)) => {
            assert!(msg.contains("tmp"), "error should name tmp: {msg:?}");
        }
        Err(other) => panic!("expected InvalidConfig, got {other:?}"),
        Ok(_) => panic!("expected InvalidConfig for relative tmp, got Ok"),
    }
}

#[test]
fn exit_request_flag_distinguishes_executed_exit() {
    let mut h = Harness::new(&simple_config(10_000, 5_000), None);

    let (res, out, err) = h.run("true || exit; echo open");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "open\n");
    assert!(!h.shell.last_exit_requested());

    let (res, out, err) = h.run("false && exit; echo open");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "open\n");
    assert!(!h.shell.last_exit_requested());

    let (res, out, err) = h.run("(exit 3); echo sub=$?");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "sub=3\n");
    assert!(!h.shell.last_exit_requested());

    let (res, out, err) = h.run("echo $(exit 5); echo after-subst");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "\nafter-subst\n");
    assert!(!h.shell.last_exit_requested());

    let (res, out, err) = h.run("echo before; exit 7; echo after");
    assert_eq!(res, Ok(7), "stderr: {err}");
    assert_eq!(out, "before\n");
    assert!(h.shell.last_exit_requested());

    let (res, out, err) = h.run("if true; then exit 2; fi");
    assert_eq!(res, Ok(2), "stderr: {err}");
    assert!(out.is_empty() || out == "\n", "out: {out:?}");
    assert!(h.shell.last_exit_requested());

    let (res, out, err) = h.run("echo open-again");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(out, "open-again\n");
    assert!(!h.shell.last_exit_requested());
}

#[test]
fn parallel_host_builtins_both_run() {
    use std::sync::atomic::AtomicUsize;

    let calls = Arc::new(AtomicUsize::new(0));
    let active = Arc::new(AtomicUsize::new(0));
    let max_active = Arc::new(AtomicUsize::new(0));
    let calls_cb = Arc::clone(&calls);
    let active_cb = Arc::clone(&active);
    let max_cb = Arc::clone(&max_active);
    let host: HostFn = Arc::new(move |req| {
        calls_cb.fetch_add(1, Ordering::SeqCst);
        let now_active = active_cb.fetch_add(1, Ordering::SeqCst) + 1;
        max_cb.fetch_max(now_active, Ordering::SeqCst);
        std::thread::sleep(Duration::from_millis(100));
        active_cb.fetch_sub(1, Ordering::SeqCst);
        let line = format!("{}\n", req.name);
        HostResponse {
            handled: true,
            stdout: line.into_bytes(),
            stderr: Vec::new(),
            exit_code: 0,
        }
    });
    let config = make_config(
        "/",
        "/home/blink",
        "",
        &["host-a", "host-b"],
        &[],
        10_000,
        5_000,
    );
    let mut h = Harness::new(&config, Some(host));

    let (res, out, err) = h.run("host-a & host-b & wait; echo done");
    assert_eq!(res, Ok(0), "stderr: {err}");
    assert_eq!(calls.load(Ordering::SeqCst), 2);
    assert!(
        max_active.load(Ordering::SeqCst) >= 2,
        "bashkit background jobs should invoke host builtins concurrently; max_active={}",
        max_active.load(Ordering::SeqCst)
    );
    assert!(out.contains("host-a\n"), "stdout: {out:?}");
    assert!(out.contains("host-b\n"), "stdout: {out:?}");
    assert!(out.contains("done\n"), "stdout: {out:?}");
}
