#![cfg(target_os = "android")]

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;

use jni::JNIEnv;
use jni::objects::{JClass, JObject, JString, JValue};
use jni::sys::{JNI_FALSE, JNI_TRUE, jboolean, jint, jlong, jstring};

use crate::engine::{MobileEngine, StateCallback};

fn jstring_to_option(env: &mut JNIEnv<'_>, s: &JString<'_>) -> Option<String> {
    if s.is_null() {
        return None;
    }
    env.get_string(s).ok().map(Into::into)
}

fn string_to_jstring(env: &mut JNIEnv<'_>, s: &str) -> jstring {
    env.new_string(s)
        .map(JString::into_raw)
        .unwrap_or(ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeCreate<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    state_dir: JString<'local>,
    listener: JObject<'local>,
) -> jlong {
    let res = catch_unwind(AssertUnwindSafe(|| {
        let dir = jstring_to_option(&mut env, &state_dir).unwrap_or_default();
        let on_state: Option<StateCallback> = if !listener.is_null() {
            match (env.get_java_vm(), env.new_global_ref(listener)) {
                (Ok(vm), Ok(global_ref)) => {
                    let cb: StateCallback = Box::new(move |json: &str| {
                        if let Ok(mut guard) = vm.attach_current_thread() {
                            let _ = guard.with_local_frame(8, |env| -> jni::errors::Result<()> {
                                if let Ok(j_json) = env.new_string(json) {
                                    let _ = env.call_method(
                                        &global_ref,
                                        "onStateChanged",
                                        "(Ljava/lang/String;)V",
                                        &[JValue::Object(&j_json)],
                                    );
                                }
                                if env.exception_check().unwrap_or(false) {
                                    let _ = env.exception_clear();
                                }
                                Ok(())
                            });
                        }
                    });
                    Some(cb)
                }
                _ => None,
            }
        } else {
            None
        };

        match MobileEngine::new(dir, on_state) {
            Ok(engine) => Box::into_raw(Box::new(engine)) as jlong,
            Err(_) => 0,
        }
    }));

    res.unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeStart<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
    config_json: JString<'local>,
) -> jstring {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return string_to_jstring(&mut env, "easytier handle is null");
        }
        let Some(cfg) = jstring_to_option(&mut env, &config_json) else {
            return string_to_jstring(&mut env, "configJson is null");
        };
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        match engine.start(&cfg) {
            Ok(()) => ptr::null_mut(),
            Err(err) => string_to_jstring(&mut env, &format!("{err:#}")),
        }
    }));

    res.unwrap_or_else(|_| string_to_jstring(&mut env, "internal panic in nativeStart"))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeStop<'local>(
    _env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return;
        }
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        engine.stop();
    }));
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeDestroy<'local>(
    _env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return;
        }
        // SAFETY: Caller transfers unique ownership of `handle` back to Rust for teardown.
        // `destroy()` clears the callback slot first, shuts down the runtime, and then drops
        // the JNI `GlobalRef` cleanly on this attached JVM thread.
        let engine = unsafe { Box::from_raw(handle as *mut MobileEngine) };
        engine.destroy();
    }));
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeStateJson<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
) -> jstring {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        string_to_jstring(&mut env, &engine.state_json())
    }));

    res.unwrap_or(ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeRefreshPeers<'local>(
    _env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return;
        }
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        engine.refresh_peers();
    }));
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeWarmupPeers<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
    ips_json: JString<'local>,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return;
        }
        let Some(ips) = jstring_to_option(&mut env, &ips_json) else {
            return;
        };
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        engine.warmup_peers(&ips);
    }));
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeWaitForDirect<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
    target_ip: JString<'local>,
    timeout_ms: jint,
) -> jstring {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return string_to_jstring(&mut env, "idle");
        }
        let Some(ip) = jstring_to_option(&mut env, &target_ip) else {
            return string_to_jstring(&mut env, "idle");
        };
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        let mode = engine.wait_for_direct(&ip, timeout_ms);
        string_to_jstring(&mut env, &mode)
    }));

    res.unwrap_or(ptr::null_mut())
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeProbeHost<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
    target_ip: JString<'local>,
    base_port: jint,
    timeout_ms: jint,
) -> jboolean {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return JNI_FALSE;
        }
        let Some(ip) = jstring_to_option(&mut env, &target_ip) else {
            return JNI_FALSE;
        };
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        if engine.probe_host(&ip, base_port, timeout_ms) {
            JNI_TRUE
        } else {
            JNI_FALSE
        }
    }));

    res.unwrap_or(JNI_FALSE)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeSelectTarget<'local>(
    mut env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
    target_ip: JString<'local>,
    base_port: jint,
) -> jstring {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return string_to_jstring(&mut env, "easytier handle is null");
        }
        let Some(ip) = jstring_to_option(&mut env, &target_ip) else {
            return string_to_jstring(&mut env, "targetIp is null");
        };
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        match engine.select_target(&ip, base_port) {
            Ok(()) => ptr::null_mut(),
            Err(err) => string_to_jstring(&mut env, &format!("{err:#}")),
        }
    }));

    res.unwrap_or_else(|_| string_to_jstring(&mut env, "internal panic in nativeSelectTarget"))
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeClearTarget<'local>(
    _env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return;
        }
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        engine.clear_target();
    }));
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_limelight_easytier_EasyTierNative_nativeIsProxyingLoopback<'local>(
    _env: JNIEnv<'local>,
    _class: JClass<'local>,
    handle: jlong,
) -> jboolean {
    let res = catch_unwind(AssertUnwindSafe(|| {
        if handle == 0 {
            return JNI_FALSE;
        }
        // SAFETY: `handle` is a valid non-zero pointer returned by `nativeCreate`.
        let engine = unsafe { &*(handle as *const MobileEngine) };
        if engine.is_proxying_loopback() {
            JNI_TRUE
        } else {
            JNI_FALSE
        }
    }));

    res.unwrap_or(JNI_FALSE)
}
