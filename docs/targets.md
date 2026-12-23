# Build targets

Pass a short name or LLVM triple to `--target` on `blood build`, `blood run` or `blood profile`.
Targets come from `TARGET_PROFILES` in
[`compiler/codegen/target_profile.blood`](../compiler/codegen/target_profile.blood).

## Supported targets

| Short name | Canonical LLVM triple | Outputs (`--emit`) | Status |
|---|---|---|---|
| `macos-arm64` | `aarch64-apple-darwin` | `exe`, `cdylib`, `staticlib`, `dylib`, `ir` | CI (macOS 15.0 floor); release binary |
| `macos-x64` | `x86_64-apple-darwin` | `exe`, `cdylib`, `dylib`, `ir` | Cross-compile (15.0 floor; no `staticlib`, no CI) |
| `linux-x64` | `x86_64-unknown-linux-gnu` | `exe`, `cdylib`, `staticlib`, `dylib`, `ir` | CI (Ubuntu 24.04); release binary |
| `linux-arm64` | `aarch64-unknown-linux-gnu` | `exe`, `cdylib`, `staticlib`, `dylib`, `ir` | Release CI (cross-built, QEMU-smoked) |
| *(triple only)* | `x86_64-unknown-linux-musl` | `exe`, `staticlib`, `ir` | Cross-compile (`musl-dev` or `BLOOD_MUSL_SYSROOT`) |
| *(triple only)* | `aarch64-unknown-linux-musl` | `exe`, `staticlib`, `ir` | Cross-compile (`musl-dev` or `BLOOD_MUSL_SYSROOT`) |
| `windows-x64` | `x86_64-pc-windows-msvc` | `exe`, `cdylib`, `dylib`, `ir` | Experimental; CI (`windows.yml`) |
| `windows-arm64` | `aarch64-pc-windows-msvc` | `exe`, `cdylib`, `dylib`, `ir` | Experimental, cross-compile (ABI checks only) |
| `wasm32-unknown` | `wasm32-unknown-unknown` | `exe`, `cdylib`, `ir` | CI (`ui-preview`); needs `wasm-ld` |
| `wasm32-wasi` | `wasm32-wasip1` | `exe`, `cdylib`, `ir` | Cross-compile (no syscalls); needs `wasm-ld` |
| `ios-arm64` | `arm64-apple-ios17.0` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK) |
| `ios-sim-arm64` | `arm64-apple-ios17.0-simulator` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK) |
| `maccatalyst-arm64` | `arm64-apple-ios17.0-macabi` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK) |
| `tvos-arm64` | `arm64-apple-tvos17.0` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK) |
| `tvos-sim-arm64` | `arm64-apple-tvos17.0-simulator` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK) |
| `visionos-arm64` | `arm64-apple-xros1.0` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK) |
| `visionos-sim-arm64` | `arm64-apple-xros1.0-simulator` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK) |
| `watchos-arm64` | `arm64-apple-watchos26.0` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK; 26.0+ only) |
| `watchos-sim-arm64` | `arm64-apple-watchos10.0-simulator` | `staticlib`, `ir` | macOS cross-compile (Xcode SDK) |
| `android-arm64` | `aarch64-unknown-linux-android28` | `exe`, `cdylib`, `dylib`, `ir` | Cross-compile (Android NDK API 28+, no `staticlib`) |
| `none-x64` | `x86_64-unknown-none` | `staticlib`, `ir` | Bare ELF (not freestanding; needs host C/TLS) |

## Other accepted spellings

- **WebAssembly:** `wasm32` -> `wasm32-unknown-unknown`; `wasi` and `wasip1` -> `wasm32-wasip1`.
- **Linux triples:** Distro vendor tokens from `clang -dumpmachine` (e.g. `x86_64-redhat-linux-gnu`, `x86_64-alpine-linux-musl`), `amd64` and `arm64`.
- **Apple triples:** Omitted/newer versions normalize to the floor (macOS 15.0 / `darwin24`); lower `macos`/`macosx`, `darwin<N>` and Apple app versions fail. Override macOS via `MACOSX_DEPLOYMENT_TARGET` ([defaults](blood-defaults.md#macos-version)). `arm64_32`, `arm64e` and 32-bit Apple targets are unsupported.
- **Android triples:** `android` defaults to API 28; `android<N>` works for `N >= 28`. Set `ANDROID_NDK_HOME`, `ANDROID_HOME` or `BLOOD_CC` to link.
- **Bare ELF triples:** `-elf` is an accepted environment alias (e.g. `x86_64-unknown-none-elf`).

## Notes

- `staticlib` works only for arm64 Apple, Linux ELF (glibc/musl) and bare ELF (`none-x64`, not freestanding yet) targets.
- Linux musl builds isolate `c_sources` via `-nostdlibinc -isystem` (`musl-dev`, native musl, or `BLOOD_MUSL_SYSROOT`); `--emit ir` stays host-free.
- Apple app targets (iOS, Mac Catalyst, tvOS, visionOS, watchOS) link only `--emit staticlib` (`--emit ir` also works).
- `dylib` hot-reloads into a native `--export-rt` host.
- WebAssembly objects/linking (`exe`, `cdylib`; not `ir`) need Clang `wasm32` and `wasm-ld`; macOS Apple CLT lacks `wasm32`, so install Homebrew LLVM/LLD (`brew install llvm lld`) or set `BLOOD_CC` and `BLOOD_WASM_LD`.
- See [`guide/ffi.md`](guide/ffi.md) for C library, Apple SDK and WebAssembly details, and [`windows-bootstrap.md`](windows-bootstrap.md) for Windows builds.
