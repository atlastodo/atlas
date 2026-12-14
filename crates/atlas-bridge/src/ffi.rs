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
    let read = |p: *const c_char, name: &str| -> Result<&str, String> {
        if p.is_null() {
            Ok("")
        } else {
            CStr::from_ptr(p)
                .to_str()
                .map_err(|_| format!("{name} is not valid UTF-8"))
        }
    };
    let out = std::panic::catch_unwind(|| match (read(method, "method"), read(args, "args")) {
        (Ok(m), Ok(a)) => crate::call(m, a),
        (Err(msg), _) | (_, Err(msg)) => {
            serde_json::json!({ "err": { "code": "bad_args", "message": msg } }).to_string()
        }
    })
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
