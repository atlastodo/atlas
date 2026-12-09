# @atlastodo/core-native

The Atlas client core — `crates/atlas-bridge` over `atlas-client` — built for mobile:
`android/jniLibs/<abi>/libatlas_bridge.so` for arm64-v8a, armeabi-v7a and x86_64. An app's native
module loads it and hands client-core a backend (`setCoreBackend`):

- Android: the library's JNI entry is `dev.atlas.core.AtlasCore.call(String, String): String`, a
  static method of a Kotlin `object AtlasCore` that calls `System.loadLibrary("atlas_bridge")`.
- Every platform: the C ABI, `atlas_bridge_call(method, args)` / `atlas_bridge_free`.

iOS is not built here yet: a static library per Apple target (`aarch64-apple-ios`,
`aarch64-apple-ios-sim`, `x86_64-apple-ios`) bundled with `xcodebuild -create-xcframework` needs
macOS.

`bun run build` (in the devenv shell with `{ android.enable = true; }`, or `devenv shell core:native`)
builds `android/`.
