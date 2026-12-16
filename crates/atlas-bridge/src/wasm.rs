//! The WebAssembly export (web, Electron, Bun): `call(method, args)`.

use wasm_bindgen::prelude::wasm_bindgen;

#[wasm_bindgen]
pub fn call(method: &str, args: &str) -> String {
    std::panic::catch_unwind(|| crate::call(method, args))
        .unwrap_or_else(|_| r#"{"err":{"code":"panic","message":"the core panicked"}}"#.to_owned())
}
