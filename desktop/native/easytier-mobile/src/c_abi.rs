use std::ffi::{CStr, CString, c_char, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use crate::engine::{MobileEngine, StateCallback};

/// C state-change callback signature matching `include/easytier_mobile.h`.
pub type SlEtStateCb = unsafe extern "C" fn(user_data: *mut c_void, state_json: *const c_char);

fn c_str_to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Caller guarantees `ptr` is either NULL or a valid NUL-terminated C string.
    let cstr = unsafe { CStr::from_ptr(ptr) };
    Some(cstr.to_string_lossy().into_owned())
}

fn into_c_string(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(cs) => cs.into_raw(),
        Err(err) => {
            let sanitized: Vec<u8> = err
                .into_vec()
                .into_iter()
                .map(|b| if b == 0 { b' ' } else { b })
                .collect();
            CString::new(sanitized)
                .expect("sanitized buffer contains no NUL bytes")
                .into_raw()
        }
    }
}

/// # Safety
/// `state_dir` must be NULL or a valid NUL-terminated UTF-8 C string.
/// `cb` (if non-NULL) must remain valid until `sl_et_destroy` returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_create(
    state_dir: *const c_char,
    cb: Option<SlEtStateCb>,
    user_data: *mut c_void,
) -> *mut c_void {
    let dir = c_str_to_string(state_dir).unwrap_or_default();
    let user_data_addr = user_data as usize;

    let res = catch_unwind(AssertUnwindSafe(move || {
        let on_state: Option<StateCallback> = cb.map(|func| {
            let closure: StateCallback = Box::new(move |json: &str| {
                if let Ok(c_json) = CString::new(json) {
                    // SAFETY: `func` and `user_data` are guaranteed valid by caller until
                    // `sl_et_destroy` returns, and `CallbackSlot::take()` synchronizes teardown.
                    unsafe {
                        func(user_data_addr as *mut c_void, c_json.as_ptr());
                    }
                }
            });
            closure
        });

        match MobileEngine::new(dir, on_state) {
            Ok(engine) => Box::into_raw(Box::new(engine)) as *mut c_void,
            Err(_) => ptr::null_mut(),
        }
    }));

    res.unwrap_or(ptr::null_mut())
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
/// `config_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_start(handle: *mut c_void, config_json: *const c_char) -> *mut c_char {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return into_c_string("easytier handle is null".to_string());
        }
        let Some(cfg_str) = c_str_to_string(config_json) else {
            return into_c_string("config_json is null".to_string());
        };
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        match engine.start(&cfg_str) {
            Ok(()) => ptr::null_mut(),
            Err(err) => into_c_string(format!("{err:#}")),
        }
    }));

    res.unwrap_or_else(|_| into_c_string("internal panic in sl_et_start".to_string()))
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_stop(handle: *mut c_void) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return;
        }
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        engine.stop();
    }));
}

/// # Safety
/// `handle` must be NULL or a live handle returned by `sl_et_create` that has not already been destroyed.
/// No other thread may concurrently use `handle` once `sl_et_destroy` is called.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_destroy(handle: *mut c_void) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return;
        }
        // SAFETY: Caller transfers unique ownership of `handle` back to Rust for destruction.
        let engine = unsafe { Box::from_raw(handle as *mut MobileEngine) };
        engine.destroy();
    }));
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_state_json(handle: *mut c_void) -> *mut c_char {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        into_c_string(engine.state_json())
    }));

    res.unwrap_or(ptr::null_mut())
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_refresh_peers(handle: *mut c_void) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return;
        }
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        engine.refresh_peers();
    }));
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
/// `ips_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_warmup_peers(handle: *mut c_void, ips_json: *const c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return;
        }
        let Some(ips) = c_str_to_string(ips_json) else {
            return;
        };
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        engine.warmup_peers(&ips);
    }));
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
/// `target_ip` must be NULL or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_wait_for_direct(
    handle: *mut c_void,
    target_ip: *const c_char,
    timeout_ms: i32,
) -> *mut c_char {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return into_c_string("idle".to_string());
        }
        let Some(ip) = c_str_to_string(target_ip) else {
            return into_c_string("idle".to_string());
        };
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        into_c_string(engine.wait_for_direct(&ip, timeout_ms))
    }));

    res.unwrap_or_else(|_| into_c_string("idle".to_string()))
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
/// `target_ip` must be NULL or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_probe_host(
    handle: *mut c_void,
    target_ip: *const c_char,
    base_port: i32,
    timeout_ms: i32,
) -> i32 {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        let Some(ip) = c_str_to_string(target_ip) else {
            return 0;
        };
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        i32::from(engine.probe_host(&ip, base_port, timeout_ms))
    }));

    res.unwrap_or(0)
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
/// `target_ip` must be NULL or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_select_target(
    handle: *mut c_void,
    target_ip: *const c_char,
    base_port: i32,
) -> *mut c_char {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return into_c_string("easytier handle is null".to_string());
        }
        let Some(ip) = c_str_to_string(target_ip) else {
            return into_c_string("target_ip is null".to_string());
        };
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        match engine.select_target(&ip, base_port) {
            Ok(()) => ptr::null_mut(),
            Err(err) => into_c_string(format!("{err:#}")),
        }
    }));

    res.unwrap_or_else(|_| into_c_string("internal panic in sl_et_select_target".to_string()))
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_clear_target(handle: *mut c_void) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return;
        }
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        engine.clear_target();
    }));
}

/// # Safety
/// `handle` must be a handle returned by `sl_et_create` (or NULL).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_is_proxying_loopback(handle: *mut c_void) -> i32 {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0;
        }
        // SAFETY: `handle` is a valid non-null `MobileEngine` created by `sl_et_create`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        i32::from(engine.is_proxying_loopback())
    }));

    res.unwrap_or(0)
}

/// # Safety
/// `ptr` must be NULL or a string returned by one of the `sl_et_*` functions and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sl_et_string_free(ptr: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if ptr.is_null() {
            return;
        }
        // SAFETY: `ptr` was created via `CString::into_raw`.
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    struct CallbackGuard {
        destroyed: AtomicBool,
        post_destroy_calls: AtomicUsize,
        total_calls: AtomicUsize,
    }

    unsafe extern "C" fn test_cb(user_data: *mut c_void, state_json: *const c_char) {
        let guard = unsafe { &*(user_data as *const CallbackGuard) };
        guard.total_calls.fetch_add(1, Ordering::SeqCst);
        if guard.destroyed.load(Ordering::SeqCst) {
            guard.post_destroy_calls.fetch_add(1, Ordering::SeqCst);
        }
        assert!(!state_json.is_null());
    }

    #[test]
    fn c_abi_null_safety_and_lifecycle_destroy_barrier() {
        unsafe {
            // Null safety checks
            assert!(sl_et_state_json(ptr::null_mut()).is_null());
            assert_eq!(sl_et_is_proxying_loopback(ptr::null_mut()), 0);
            assert_eq!(sl_et_probe_host(ptr::null_mut(), ptr::null(), 47989, 500), 0);
            sl_et_stop(ptr::null_mut());
            sl_et_clear_target(ptr::null_mut());
            sl_et_refresh_peers(ptr::null_mut());
            sl_et_warmup_peers(ptr::null_mut(), ptr::null());
            sl_et_destroy(ptr::null_mut());
            sl_et_string_free(ptr::null_mut());

            let wait_null = sl_et_wait_for_direct(ptr::null_mut(), ptr::null(), 100);
            assert_eq!(CStr::from_ptr(wait_null).to_str().unwrap(), "idle");
            sl_et_string_free(wait_null);

            let dir = tempfile::tempdir().unwrap();
            let c_dir = CString::new(dir.path().to_str().unwrap()).unwrap();
            let cb_guard = Box::new(CallbackGuard {
                destroyed: AtomicBool::new(false),
                post_destroy_calls: AtomicUsize::new(0),
                total_calls: AtomicUsize::new(0),
            });
            let cb_ptr = (&*cb_guard as *const CallbackGuard) as *mut c_void;

            let handle = sl_et_create(c_dir.as_ptr(), Some(test_cb), cb_ptr);
            assert!(!handle.is_null());

            let state_ptr = sl_et_state_json(handle);
            assert!(!state_ptr.is_null());
            let state_str = CStr::from_ptr(state_ptr).to_str().unwrap().to_string();
            sl_et_string_free(state_ptr);
            let parsed: serde_json::Value = serde_json::from_str(&state_str).unwrap();
            assert_eq!(parsed["phase"], "stopped");
            assert_eq!(parsed["signalingConnected"], false);

            // Reject invalid BYO Node start config (empty peers)
            let bad_cfg = CString::new(
                r#"{"networkName":"net","networkSecret":"sec","peers":[],"hostname":"iPhone"}"#,
            )
            .unwrap();
            let err_ptr = sl_et_start(handle, bad_cfg.as_ptr());
            assert!(!err_ptr.is_null());
            let err_str = CStr::from_ptr(err_ptr).to_str().unwrap().to_string();
            sl_et_string_free(err_ptr);
            assert!(err_str.contains("peer URL"));

            // Start against an unreachable local port so background poll tasks are active,
            // then immediately destroy to verify destroy barrier prevents any post-destroy callback.
            let ln = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let unused_port = ln.local_addr().unwrap().port();
            drop(ln);

            let cfg = CString::new(format!(
                r#"{{"networkName":"sl-cabi-test","networkSecret":"secret123456","peers":["tcp://127.0.0.1:{unused_port}"],"hostname":"iPhone-test"}}"#
            ))
            .unwrap();
            let start_err = sl_et_start(handle, cfg.as_ptr());
            assert!(
                start_err.is_null(),
                "unexpected start error: {:?}",
                CStr::from_ptr(start_err)
            );
            assert!(cb_guard.total_calls.load(Ordering::SeqCst) >= 1);

            sl_et_destroy(handle);
            cb_guard.destroyed.store(true, Ordering::SeqCst);
            std::thread::sleep(std::time::Duration::from_millis(350));
            assert_eq!(cb_guard.post_destroy_calls.load(Ordering::SeqCst), 0);
        }
    }
}
