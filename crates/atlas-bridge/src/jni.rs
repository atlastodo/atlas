//! JNI for the React Native module on Android: `dev.atlas.core.AtlasCore.call(String, String)`.

use jni::objects::{JClass, JString};
use jni::sys::jstring;
use jni::JNIEnv;

#[no_mangle]
pub extern "system" fn Java_dev_atlas_core_AtlasCore_call<'l>(
    mut env: JNIEnv<'l>,
    _class: JClass<'l>,
    method: JString<'l>,
    args: JString<'l>,
) -> jstring {
    if env.exception_check().unwrap_or(true) {
        return std::ptr::null_mut();
    }
    let method: String = if method.is_null() {
        return env
            .new_string(r#"{"err":{"code":"bad_args","message":"method is null"}}"#)
            .map(|s| s.into_raw())
            .unwrap_or(std::ptr::null_mut());
    } else {
        match env.get_string(&method) {
            Ok(s) => s.into(),
            Err(_) => {
                if env.exception_check().unwrap_or(true) {
                    return std::ptr::null_mut();
                }
                return env
                    .new_string(r#"{"err":{"code":"bad_args","message":"invalid method string"}}"#)
                    .map(|s| s.into_raw())
                    .unwrap_or(std::ptr::null_mut());
            }
        }
    };
    let args: String = if args.is_null() {
        String::new()
    } else {
        match env.get_string(&args) {
            Ok(s) => s.into(),
            Err(_) => {
                if env.exception_check().unwrap_or(true) {
                    return std::ptr::null_mut();
                }
                return env
                    .new_string(r#"{"err":{"code":"bad_args","message":"invalid args string"}}"#)
                    .map(|s| s.into_raw())
                    .unwrap_or(std::ptr::null_mut());
            }
        }
    };
    let out = std::panic::catch_unwind(|| crate::call(&method, &args))
        .unwrap_or_else(|_| r#"{"err":{"code":"panic","message":"the core panicked"}}"#.to_owned());
    if env.exception_check().unwrap_or(true) {
        return std::ptr::null_mut();
    }
    env.new_string(out)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}
