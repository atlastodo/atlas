/** What client-core's `setCoreBackend` takes: one synchronous JSON call. */
export interface CoreWasmBackend {
  call(method: string, args: string): string;
}

/** Fetch and instantiate the module (once) from where the host serves it. */
export function loadCoreWasm(
  source: string | URL | Request | Response | BufferSource | WebAssembly.Module,
): Promise<CoreWasmBackend>;

/** Instantiate the module from its bytes, synchronously. */
export function coreWasmSync(bytes: BufferSource | WebAssembly.Module): CoreWasmBackend;
