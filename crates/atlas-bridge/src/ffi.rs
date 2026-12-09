//! The C ABI (`dart:ffi`, Swift, JNI shims): `atlas_bridge_call` answers in a string the caller
//! frees with `atlas_bridge_free`.

use std::ffi::{c_char, CStr, CString};

/// # Safety
/// `method` and `args` are NUL-terminated UTF-8 strings (`args` may be null for no arguments).
#[no_mangle]
pub unsafe extern "C" fn atlas_bridge_call(
    method: *const c_char,
    args: *const c_char,
) -> *mut c_char {
    let read = |p: *const c_char| {
        if p.is_null() {
            String::new()
        } else {
            CStr::from_ptr(p).to_string_lossy().into_owned()
        }
    };
    let out = std::panic::catch_unwind(|| crate::call(&read(method), &read(args)))
        .unwrap_or_else(|_| r#"{"err":{"code":"panic","message":"the core panicked"}}"#.to_owned());
    CString::new(out)
        .unwrap_or_else(|_| {
            CString::new(r#"{"err":{"code":"nul","message":"NUL in result"}}"#).unwrap()
        })
        .into_raw()
}

/// # Safety
/// `s` is a pointer `atlas_bridge_call` returned, freed at most once.
#[no_mangle]
pub unsafe extern "C" fn atlas_bridge_free(s: *mut c_char) {
    if !s.is_null() {
        drop(CString::from_raw(s));
    }
}
