# Build targets

Pass a short name or an LLVM triple to `--target` on `blood build`, `blood run` or `blood profile`.
The compiler reads every target from `TARGET_PROFILES` in
[`compiler/codegen/target_profile.blood`](../compiler/codegen/target_profile.blood).

## Supported targets

| Short name | Canonical LLVM triple | Outputs (`--emit`) | Status |
| --- | --- | --- | --- |
| `macos-arm64` | `aarch64-apple-darwin` | `exe`, `cdylib`, `staticlib`, `dylib`, `ir` | Tested in CI (macOS 15.0 floor); release binary |
| `macos-x64` | `x86_64-apple-darwin` | `exe`, `cdylib`, `dylib`, `ir` | Cross-compile only (15.0 floor; no `staticlib`, no CI) |
| `linux-x64` | `x86_64-unknown-linux-gnu` | `exe`, `cdylib`, `staticlib`, `dylib`, `ir` | Tested in CI (Ubuntu 24.04); release binary |
| `linux-arm64` | `aarch64-unknown-linux-gnu` | `exe`, `cdylib`, `staticlib`, `dylib`, `ir` | Release CI (cross-built and QEMU-smoked) |
| *(triple only)* | `x86_64-unknown-linux-musl` | `exe`, `staticlib`, `ir` | Cross-compile (needs `musl-dev` or `BLOOD_MUSL_SYSROOT`) |
| *(triple only)* | `aarch64-unknown-linux-musl` | `exe`, `staticlib`, `ir` | Cross-compile (needs `musl-dev` or `BLOOD_MUSL_SYSROOT`) |
| `windows-x64` | `x86_64-pc-windows-msvc` | `exe`, `cdylib`, `dylib`, `ir` | Experimental; tested in CI (`windows.yml`) |
| `windows-arm64` | `aarch64-pc-windows-msvc` | `exe`, `cdylib`, `dylib`, `ir` | Experimental, cross-compile only (ABI checks only) |
| `wasm32-unknown` | `wasm32-unknown-unknown` | `exe`, `cdylib`, `ir` | Tested in CI (`ui-preview`); needs `wasm-ld` |
| `wasm32-wasi` | `wasm32-wasip1` | `exe`, `cdylib`, `ir` | Cross-compile (no syscalls linked); needs `wasm-ld` |
| `ios-arm64` | `arm64-apple-ios17.0` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK) |
| `ios-sim-arm64` | `arm64-apple-ios17.0-simulator` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK) |
| `maccatalyst-arm64` | `arm64-apple-ios17.0-macabi` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK) |
| `tvos-arm64` | `arm64-apple-tvos17.0` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK) |
| `tvos-sim-arm64` | `arm64-apple-tvos17.0-simulator` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK) |
| `visionos-arm64` | `arm64-apple-xros1.0` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK) |
| `visionos-sim-arm64` | `arm64-apple-xros1.0-simulator` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK) |
| `watchos-arm64` | `arm64-apple-watchos26.0` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK; 26.0+ only) |
| `watchos-sim-arm64` | `arm64-apple-watchos10.0-simulator` | `staticlib`, `ir` | Cross-compile on macOS (Xcode SDK) |
| `android-arm64` | `aarch64-unknown-linux-android28` | `exe`, `cdylib`, `dylib`, `ir` | Cross-compile (Android NDK API 28+, no `staticlib`) |

## Other accepted spellings

- **WebAssembly aliases:** `wasm32` maps to `wasm32-unknown-unknown`; `wasi` and `wasip1` map to `wasm32-wasip1`.
- **Linux triples:** Distro vendor tokens from `clang -dumpmachine` (e.g. `x86_64-redhat-linux-gnu`, `x86_64-alpine-linux-musl`), `amd64` and `arm64` are accepted.
- **Apple triples:** Omitted or newer versions normalize to the floor (macOS 15.0 / `darwin24`); lower `macos`/`macosx`, `darwin<N>` and Apple app versions are refused. Override macOS with `MACOSX_DEPLOYMENT_TARGET` ([defaults](blood-defaults.md#macos-version)). `arm64_32`, `arm64e` and 32-bit Apple targets are unsupported.
- **Android triples:** `android` defaults to API 28; `android<N>` is accepted for `N >= 28`. Set `ANDROID_NDK_HOME`, `ANDROID_HOME` or `BLOOD_CC` when linking.

## Notes

- `staticlib` works only for arm64 Apple and Linux ELF (glibc/musl) targets.
- Linux musl builds isolate `c_sources` via `-nostdlibinc -isystem` (`musl-dev`, native musl, or `BLOOD_MUSL_SYSROOT`); `--emit ir` stays host-free.
- Apple app targets (iOS, Mac Catalyst, tvOS, visionOS, watchOS) link only `--emit staticlib` (`--emit ir` also works).
- `dylib` is a hot-reload image paired with a native host built with `--export-rt`.
- WebAssembly objects and linking (`--emit exe`, `cdylib`; not `ir`) need Clang with `wasm32` and `wasm-ld`; on macOS, Apple CLT lacks `wasm32`, so install Homebrew LLVM/LLD (`brew install llvm lld`) or set `BLOOD_CC` and `BLOOD_WASM_LD`.
- See [`guide/ffi.md`](guide/ffi.md) for C library, Apple SDK and WebAssembly details, and [`windows-bootstrap.md`](windows-bootstrap.md) for building on Windows.
