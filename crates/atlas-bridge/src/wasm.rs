//! The WebAssembly export (web, Electron, Bun): `call(method, args)`.

use wasm_bindgen::prelude::wasm_bindgen;

#[wasm_bindgen]
pub fn call(method: &str, args: &str) -> String {
    crate::call(method, args)
}
