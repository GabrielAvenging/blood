# ui.android

Pure-Blood Android surface driver (`namespace ui.android`; `caps: []`) pairing `ui.Scene<Msg>` and `ui.Window` with the C23 `AndroidApp.h` ABI contract for `ANativeActivity` hosts. Mirrors `pkg/ui/ios/surface.blood`. The app links its Blood code and the C23 host into one `NativeActivity` `cdylib`.

## Files

- `package.blood` — package manifest (no `ffi:` block; depends on `ui` and `ui.tokens`)
- `android.blood` — `Surface<Msg>`, `Insets`, `route`, `cancel`, `visible`, `frame`, and `requests`
- `AndroidApp.h` — C23 ABI contract exported by a Blood app `cdylib` (opaque generational handles, wire event kinds, request bits, and trap helpers)
- `android_tests.blood` — pure unit tests
- `host/android_renderer.h` — pluggable C23 renderer vtable (`BloodAndroidRendererOps`) and `blood_android_set_renderer_ops` registration hook (defaults to an inert headless fallback when unset)
- `host/native_activity.c` — C23 `ANativeActivity` host shell (`ALooper`, `AInputQueue`, `AChoreographer`, soft keyboard toggles, Back, instance-state snapshot round-trip, and handle-keyed synchronous `WindowHost` ABI bridge)
- `host/view_host.c` with `host/java/blood/ui/BloodView.java` — alternative host that puts the surface in an ordinary Android `View` and gives screen readers its nodes (see [Accessibility and embedding in a View](#accessibility-and-embedding-in-a-view)); link it instead of `native_activity.c`
- `host/bootstrap_android.c` — opt-in `__attribute__((constructor))` translation unit that auto-registers `blood_android_vulkan_renderer_ops()` during `dlopen` for zero-Java `android:hasCode="false"` `NativeActivity` APKs (list it in `c_sources` so `.init_array` is retained; omit for headless or custom registration)
- `host/vulkan_android.{h,c}`, `host/vulkan_text_android.{h,c}`, `host/shaders_spv.h`, `host/shaders_text_spv.h`, and `host/shaders/{quad,text}.{vert,frag}` — C23 Vulkan 1.1 `VK_KHR_android_surface` renderer. It loads `libvulkan.so` dynamically and draws quads, triangles, images, strokes, icons, then text within each layer and draw band. Call `blood_android_vulkan_set_jvm(vm)` before renderer creation for text and icons. Icons use the Linux Unicode fallbacks in `ui_icons.h` and the density-scaled Android text atlas.
- `host/image_store.h` — the activity retains up to 1,024 straight-alpha RGBA8 uploads totaling 16 MiB. Upload and release through the active event handle. Each Vulkan frame slot copies the pixels after a change or surface replacement; release unused images to reclaim space.
- `host/text_android.{h,c}` — C23 JNI text measurement, font metrics, and R8 alpha rasterization backend for Android API 28+ (`android.graphics.{Paint,Typeface,Rect,Bitmap,Canvas}`); strictly decodes RFC 3629 UTF-8 to UTF-16 and requires no `-ljnigraphics` link dependency
- `host/text_atlas_android.{h,c}` — C23 shelf-packed R8 text-run atlas, collision-free run cache, and single-line `TextRun` quad emitter with single mid-frame reset recovery

## Touch gestures

`Surface.requests` reports an active `View.on_drag` gesture (such as `ui.kit.slider`) in `REQ_DRAGGING` (`BLOOD_ANDROID_REQ_DRAGGING`). When that bit is set on press, sideways movement past touch slop stays with the control as `EV_MOVE` / `EV_UP`, while vertical movement still scrolls the enclosing list. Touch-down on a plain text field defers focus until release so starting a scroll on a field never focuses it or opens the soft keyboard.

## Keys and Back

Arrow keys, Enter, Tab, Escape and Backspace reach the app from a keyboard, a TV remote or a gamepad. A remote's select button (`AKEYCODE_DPAD_CENTER`) and a gamepad's A button arrive as Enter, so they press whatever the arrows focused.

Back arrives as Escape, so the `v.key(.Escape, ui.Mods {}, .CloseDialog)` that closes a dialog on desktop also closes it here. When no binding or `on_input` handler uses the press, Android gets it and leaves the activity. The answer travels in `REQ_HANDLED`, which `Surface.requests` sets for you; a `blood_android_event` that builds its reply by hand must set it too. A Back that ends in `cmds.quit()` also goes to Android, so the activity closes with the scene. While the soft keyboard is open, Back closes the keyboard first and the app doesn't see it.

Android stops sending Back as a key when predictive back is on, which is the default for apps that target API 36. Set `android:enableOnBackInvokedCallback="false"` in the manifest to keep receiving it.

## Native host (C23)

An Android `NativeActivity` APK loads one shared library. Compile the C host into the same `cdylib` as the Blood app. `ui.android` calls the `ui.WindowHost` functions implemented by `native_activity.c`, so linking the host separately fails with undefined `blood_ui_*` symbols.

Manifest native paths cannot leave the app package. Copy `pkg/ui/android/AndroidApp.h` and `pkg/ui/android/host/` into an `android/` directory, copy `pkg/ui/ui_host_abi.h`, `pkg/ui/ui_host_abi_gen.h`, `pkg/ui/ui_clips.h`, and `pkg/ui/ui_icons.h` into the package root, and copy `pkg/ui/mac/ui_types.h` into `mac/`:

```text
myapp/
├── package.blood
├── main.blood
├── ui_host_abi.h
├── ui_host_abi_gen.h
├── ui_clips.h
├── ui_icons.h
├── mac/
│   └── ui_types.h
└── android/
    ├── AndroidApp.h
    └── host/
```

The app's `package.blood` lists all six host sources and grants the `ui` callback used for live relayout. `include_dirs` lets additional C or JNI sources include `AndroidApp.h` directly:

```blood
Package {
    name: "myapp"
    entry: "myapp.main"
    deps: [
        Dep {
            name: "ui"
            source: .Blood
            allow_ffi: true
            allow_callbacks: ["blood_ui_live_relayout_cb"]
        },
        Dep { name: "ui.android", source: .Blood, allow_ffi: true },
    ]
    ffi: Ffi {
        symbols: [
            "blood_android_open",
            "blood_android_close",
            "blood_android_event",
            "blood_android_snapshot",
        ]
        common: Link {
            c_sources: [
                "android/host/native_activity.c",
                "android/host/vulkan_android.c",
                "android/host/vulkan_text_android.c",
                "android/host/text_android.c",
                "android/host/text_atlas_android.c",
                "android/host/bootstrap_android.c",
            ]
            include_dirs: ["android"]
            c_flags: ["-std=c23"]
            libs: ["android", "log", "m", "dl"]
        }
    }
}
```

`main.blood` defines the four `AndroidApp.h` functions with `@export`: `blood_android_open`, `blood_android_close`, `blood_android_event`, and `blood_android_snapshot`. The `ffi.symbols` list declares those exports.

Build the complete library with the Android NDK configured (`ANDROID_NDK_HOME`, `ANDROID_NDK_ROOT`, or `NDK_HOME`):

```sh
blood build myapp.main --emit cdylib --target android-arm64 -o libapp.so
llvm-nm -D --defined-only libapp.so
```

Before installing, run `adb shell getprop ro.product.cpu.abilist`. The `android-arm64` build needs `arm64-v8a` in that list, either native or translated. For example, the Android 9 Google APIs x86_64 emulator image (revision 11) lists only x86_64 and x86. Meeting the minimum SDK alone does not guarantee that the emulator can load the library.

The dynamic symbol table contains `ANativeActivity_onCreate`. Android `cdylib`s also export `JNI_OnLoad` or `JNI_OnUnload` when your C code defines it. The NDK provides `llvm-nm` under `toolchains/llvm/prebuilt/<host-tag>/bin/`.

`bootstrap_android.c` registers `blood_android_vulkan_renderer_ops()` during `dlopen`, and `ANativeActivity_onCreate` forwards `activity->vm` automatically. For custom registration, omit that source and call `blood_android_vulkan_set_jvm(vm)` and `blood_android_set_renderer_ops(...)`. Without `bootstrap_android.c` or a manual call, the host uses the inert headless fallback.

## Accessibility and embedding in a View

The stock `NativeActivity` has no native hook for virtual accessibility nodes, so `native_activity.c` drops them. If the app needs TalkBack, use `BloodView`, which also lets the surface sit in any activity, dialog or overlay window. It needs Android 9 (API 28), compile SDK 30 or newer and a Java class in the APK (`android:hasCode` must not be `false`).

It adds:

- one virtual node for each visible Blood node, with its text, role, state, bounds and click action, scrolling, and speech from `Window.a11y_announce`
- a real `EditText` over the focused field, so suggestions, composition, selection handles and the clipboard work
- fling, Back through `onBack()`, saved state, and a new renderer after device loss

The app library exports the same four `AndroidApp.h` functions. In `c_sources`, list `android/host/view_host.c` instead of `android/host/native_activity.c`. A Blood `cdylib` hides C symbols, so forward `JNI_OnLoad` from the app, and add it and `blood_android_view_onload` to `ffi.symbols`:

```blood
pub extern service AndroidView {
    fn onload(vm: u64) -> i32 = "blood_android_view_onload"
}

@export("JNI_OnLoad")
pub fn onload(vm: u64, _reserved: u64) -> i32 {
    provide { AndroidView } { AndroidView.onload(vm) }
}
```

Copy `BloodView.java` into the Android project, call `System.loadLibrary`, then create the view:

```java
System.loadLibrary("app");
setContentView(new blood.ui.BloodView(this));
```

For edge-to-edge content, tell `BloodView` what is behind the status and navigation bars.
Return `surface.requests(editor_bytes, dirty) | ui.android.REQ_LIGHT_BACKGROUND` for
dark icons, or use `ui.android.REQ_DARK_BACKGROUND` for light icons. Omit both flags
to keep the current window appearance. The flags do not change the bar colours or layout.

Not covered yet: hardware keys other than Back, window insets (pad the view itself), and nested nodes (the tree is flat, in reading order).

## Check & test

```sh
clang -std=c23 -Wall -Wextra -Werror -x c-header -fsyntax-only pkg/ui/android/AndroidApp.h
CC="/path/to/ndk/toolchains/llvm/prebuilt/<host-tag>/bin/aarch64-linux-android28-clang"
"$CC" -std=c23 -Wall -Wextra -Werror -x c-header -fsyntax-only -I pkg/ui pkg/ui/android/host/android_renderer.h
blood check pkg/ui/android/
blood test pkg/ui/android/
```
