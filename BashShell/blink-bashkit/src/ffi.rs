use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::ptr;
use std::sync::{Arc, Mutex};

use crate::{CancelHandle, HostFn, HostRequest, HostResponse, OutFn, Shell, ShellError};

#[allow(non_camel_case_types)]
pub type blink_bash_host_cb = Option<
    unsafe extern "C" fn(
        user_data: *mut c_void,
        name: *const c_char,
        argv: *const *const c_char,
        argc: c_int,
        stdin_bytes: *const c_char,
        stdin_len: usize,
        cwd: *const c_char,
        out_stdout: *mut *mut c_char,
        out_stdout_len: *mut usize,
        out_stderr: *mut *mut c_char,
        out_stderr_len: *mut usize,
        out_exit_code: *mut c_int,
    ) -> c_int,
>;

#[allow(non_camel_case_types)]
pub type blink_bash_out_cb =
    Option<unsafe extern "C" fn(ctx: *mut c_void, stream: c_int, bytes: *const c_char, len: usize)>;

#[repr(C)]
pub struct blink_bash {
    _private: [u8; 0],
}

struct BlinkBash {
    shell: Mutex<Shell>,
    cancel: CancelHandle,
}

struct COutSink {
    cb: unsafe extern "C" fn(ctx: *mut c_void, stream: c_int, bytes: *const c_char, len: usize),
    ctx: *mut c_void,
}

// The sink only forwards to the C callback with the opaque context supplied by
// the caller; thread-safety is part of the C ABI contract.
unsafe impl Send for COutSink {}
unsafe impl Sync for COutSink {}

fn make_out_fn(cb: blink_bash_out_cb, ctx: *mut c_void) -> Option<OutFn> {
    let cb = cb?;
    let sink = Arc::new(COutSink { cb, ctx });
    Some(Arc::new(move |stream: i32, bytes: &[u8]| {
        if bytes.is_empty() {
            return;
        }
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| unsafe {
            (sink.cb)(
                sink.ctx,
                stream as c_int,
                bytes.as_ptr() as *const c_char,
                bytes.len(),
            );
        }));
    }))
}

struct CHost {
    cb: unsafe extern "C" fn(
        user_data: *mut c_void,
        name: *const c_char,
        argv: *const *const c_char,
        argc: c_int,
        stdin_bytes: *const c_char,
        stdin_len: usize,
        cwd: *const c_char,
        out_stdout: *mut *mut c_char,
        out_stdout_len: *mut usize,
        out_stderr: *mut *mut c_char,
        out_stderr_len: *mut usize,
        out_exit_code: *mut c_int,
    ) -> c_int,
    user_data: *mut c_void,
}

unsafe impl Send for CHost {}
unsafe impl Sync for CHost {}

fn make_host_fn(cb: blink_bash_host_cb, user_data: *mut c_void) -> Option<HostFn> {
    let cb = cb?;
    let host = Arc::new(CHost { cb, user_data });
    Some(Arc::new(move |req: &HostRequest| call_host_cb(&host, req)))
}

fn failure(message: String) -> HostResponse {
    HostResponse {
        handled: false,
        stdout: Vec::new(),
        stderr: message.into_bytes(),
        exit_code: 1,
    }
}

fn call_host_cb(host: &CHost, req: &HostRequest) -> HostResponse {
    let name = match CString::new(req.name.as_str()) {
        Ok(v) => v,
        Err(_) => return failure(format!("{}: command name contains NUL\n", req.name)),
    };
    let cwd = match CString::new(req.cwd.as_str()) {
        Ok(v) => v,
        Err(_) => return failure(format!("{}: working directory contains NUL\n", req.name)),
    };
    if req.argv.len() > c_int::MAX as usize {
        return failure(format!("{}: too many arguments\n", req.name));
    }

    let mut arg_cstrings = Vec::with_capacity(req.argv.len());
    for arg in &req.argv {
        match CString::new(arg.as_str()) {
            Ok(v) => arg_cstrings.push(v),
            Err(_) => return failure(format!("{}: argument contains NUL\n", req.name)),
        }
    }
    let mut argv_ptrs: Vec<*const c_char> = arg_cstrings.iter().map(|c| c.as_ptr()).collect();
    argv_ptrs.push(ptr::null());

    let empty: &[u8] = b"";
    let stdin_slice: &[u8] = if req.stdin.is_empty() {
        empty
    } else {
        &req.stdin
    };

    let mut out_stdout: *mut c_char = ptr::null_mut();
    let mut out_stdout_len: usize = 0;
    let mut out_stderr: *mut c_char = ptr::null_mut();
    let mut out_stderr_len: usize = 0;
    let mut out_exit_code: c_int = 0;

    let rc = unsafe {
        (host.cb)(
            host.user_data,
            name.as_ptr(),
            argv_ptrs.as_ptr(),
            req.argv.len() as c_int,
            stdin_slice.as_ptr() as *const c_char,
            stdin_slice.len(),
            cwd.as_ptr(),
            &mut out_stdout,
            &mut out_stdout_len,
            &mut out_stderr,
            &mut out_stderr_len,
            &mut out_exit_code,
        )
    };

    // Buffers returned by the host callback are malloc-allocated; the shim owns
    // and frees them with libc free on every path, including failures.
    let stdout = unsafe { take_c_buffer(out_stdout, out_stdout_len) };
    let stderr = unsafe { take_c_buffer(out_stderr, out_stderr_len) };

    if rc == 0 {
        HostResponse {
            handled: true,
            stdout,
            stderr,
            exit_code: out_exit_code as i32,
        }
    } else {
        HostResponse {
            handled: false,
            stdout,
            stderr,
            exit_code: 1,
        }
    }
}

unsafe fn take_c_buffer(ptr: *mut c_char, len: usize) -> Vec<u8> {
    if ptr.is_null() {
        return Vec::new();
    }
    let bytes = if len == 0 {
        Vec::new()
    } else {
        unsafe { std::slice::from_raw_parts(ptr as *const u8, len) }.to_vec()
    };
    unsafe {
        libc::free(ptr as *mut c_void);
    }
    bytes
}

fn alloc_c_string(msg: &str) -> *mut c_char {
    let msg = msg.split('\0').next().unwrap_or("");
    let bytes = msg.as_bytes();
    let len = bytes.len();
    let ptr = unsafe { libc::malloc(len + 1) } as *mut u8;
    if ptr.is_null() {
        return ptr::null_mut();
    }
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr(), ptr, len);
        *ptr.add(len) = 0;
    }
    ptr as *mut c_char
}

unsafe fn set_err(out_err: *mut *mut c_char, msg: &str) {
    if !out_err.is_null() {
        unsafe {
            *out_err = alloc_c_string(msg);
        }
    }
}

fn error_exit_code(err: &ShellError) -> c_int {
    match err {
        ShellError::Cancelled => 130,
        ShellError::Timeout => 124,
        _ => 1,
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn blink_bash_create(
    config_json: *const c_char,
    host_cb: blink_bash_host_cb,
    out_cb: blink_bash_out_cb,
    out_ctx: *mut c_void,
    out_err: *mut *mut c_char,
) -> *mut blink_bash {
    unsafe {
        if !out_err.is_null() {
            *out_err = ptr::null_mut();
        }
    }

    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if config_json.is_null() {
            unsafe { set_err(out_err, "config_json is null") };
            return ptr::null_mut();
        }
        let config = match unsafe { CStr::from_ptr(config_json) }.to_str() {
            Ok(s) => s,
            Err(e) => {
                unsafe { set_err(out_err, &format!("config_json is not valid UTF-8: {e}")) };
                return ptr::null_mut();
            }
        };

        // out_ctx is overloaded: the output callback receives it as its ctx and
        // the host callback receives the same pointer as user_data.
        let host = make_host_fn(host_cb, out_ctx);
        let out = make_out_fn(out_cb, out_ctx);
        let shell = match Shell::new(config, host, out) {
            Ok(shell) => shell,
            Err(e) => {
                unsafe { set_err(out_err, &e.to_string()) };
                return ptr::null_mut();
            }
        };
        let cancel = shell.cancel_handle();
        let boxed = Box::new(BlinkBash {
            shell: Mutex::new(shell),
            cancel,
        });
        Box::into_raw(boxed) as *mut blink_bash
    }));

    match result {
        Ok(handle) => handle,
        Err(_) => {
            unsafe { set_err(out_err, "blink_bash_create panicked") };
            ptr::null_mut()
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn blink_bash_execute(
    h: *mut blink_bash,
    script: *const c_char,
    script_len: usize,
    out_exit_code: *mut c_int,
    out_err: *mut *mut c_char,
) -> c_int {
    unsafe {
        if !out_err.is_null() {
            *out_err = ptr::null_mut();
        }
    }

    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !out_exit_code.is_null() {
            unsafe {
                *out_exit_code = 1;
            }
        }
        if h.is_null() {
            unsafe { set_err(out_err, "blink_bash_execute: null handle") };
            return 1;
        }
        if script.is_null() && script_len > 0 {
            unsafe { set_err(out_err, "blink_bash_execute: null script") };
            return 1;
        }
        let bytes: &[u8] = if script.is_null() {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(script as *const u8, script_len) }
        };

        let handle = unsafe { &*(h as *const BlinkBash) };
        let mut shell = match handle.shell.lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        };
        match shell.execute_bytes(bytes) {
            Ok(code) => {
                if !out_exit_code.is_null() {
                    unsafe {
                        *out_exit_code = code as c_int;
                    }
                }
                0
            }
            Err(err) => {
                if !out_exit_code.is_null() {
                    unsafe {
                        *out_exit_code = error_exit_code(&err);
                    }
                }
                unsafe { set_err(out_err, &err.to_string()) };
                1
            }
        }
    }));

    match result {
        Ok(rc) => rc,
        Err(_) => {
            unsafe { set_err(out_err, "blink_bash_execute panicked") };
            1
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn blink_bash_last_exit_requested(h: *mut blink_bash) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if h.is_null() {
            return 0;
        }
        let handle = unsafe { &*(h as *const BlinkBash) };
        let shell = match handle.shell.lock() {
            Ok(guard) => guard,
            Err(poisoned) => poisoned.into_inner(),
        };
        c_int::from(shell.last_exit_requested())
    }))
    .unwrap_or(0)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn blink_bash_cancel(h: *mut blink_bash) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !h.is_null() {
            let handle = unsafe { &*(h as *const BlinkBash) };
            handle.cancel.cancel();
        }
    }));
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn blink_bash_free(h: *mut blink_bash) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !h.is_null() {
            unsafe {
                drop(Box::from_raw(h as *mut BlinkBash));
            }
        }
    }));
}

static VERSION_CSTR: &[u8] = b"blink-bashkit 0.1.0 (bashkit 0.24.0)\0";

#[unsafe(no_mangle)]
pub unsafe extern "C" fn blink_bash_version() -> *const c_char {
    VERSION_CSTR.as_ptr() as *const c_char
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn blink_bash_free_string(s: *mut c_char) {
    if !s.is_null() {
        unsafe {
            libc::free(s as *mut c_void);
        }
    }
}
