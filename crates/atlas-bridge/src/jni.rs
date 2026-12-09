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
    let method: String = env.get_string(&method).map(Into::into).unwrap_or_default();
    let args: String = env.get_string(&args).map(Into::into).unwrap_or_default();
    let out = std::panic::catch_unwind(|| crate::call(&method, &args))
        .unwrap_or_else(|_| r#"{"err":{"code":"panic","message":"the core panicked"}}"#.to_owned());
    env.new_string(out)
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}
