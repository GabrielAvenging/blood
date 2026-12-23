# ui.android

Pure-Blood Android surface driver (`namespace ui.android`; `caps: []`) pairing `ui.Scene<Msg>` and `ui.Window` with the C23 `AndroidApp.h` ABI contract for `ANativeActivity` hosts. Mirrors `pkg/ui/ios/surface.blood`. The app links its Blood code and the C23 host into one `NativeActivity` `cdylib`.

## Files

- `package.blood` — package manifest (no `ffi:` block; depends on `ui` and `ui.tokens`)
- `android.blood` — `Surface<Msg>`, `Insets`, `route`, `cancel`, `visible`, `frame`, and `requests`
- `AndroidApp.h` — C23 ABI contract exported by a Blood app `cdylib` (opaque generational handles, wire event kinds, request bits, and trap helpers)
- `android_tests.blood` — pure unit tests
- `host/android_renderer.h` — pluggable C23 renderer vtable (`BloodAndroidRendererOps`) and `blood_android_set_renderer_ops` registration hook (defaults to an inert headless fallback when unset)
- `host/native_activity.c` — C23 `ANativeActivity` host shell (`ALooper`, `AInputQueue`, `AChoreographer`, soft keyboard toggles, Back, instance-state snapshot round-trip, and handle-keyed synchronous `WindowHost` ABI bridge)
- `host/bootstrap_android.c` — opt-in `__attribute__((constructor))` translation unit that auto-registers `blood_android_vulkan_renderer_ops()` during `dlopen` for zero-Java `android:hasCode="false"` `NativeActivity` APKs (list it in `c_sources` so `.init_array` is retained; omit for headless or custom registration)
- `host/vulkan_android.{h,c}`, `host/vulkan_text_android.{h,c}`, `host/shaders_spv.h`, `host/shaders_text_spv.h`, and `host/shaders/{quad,text}.{vert,frag}` — C23 Vulkan 1.1 `VK_KHR_android_surface` renderer. It loads `libvulkan.so` dynamically and draws quads, triangles, images, strokes, icons, then text within each layer and draw band. Call `blood_android_vulkan_set_jvm(vm)` before renderer creation for text and icons. Icons use the Linux Unicode fallbacks in `ui_icons.h` and the density-scaled Android text atlas.
- `host/image_store.h` — the activity retains up to 1,024 straight-alpha RGBA8 uploads totaling 16 MiB. Upload and release through the active event handle. Each Vulkan frame slot copies the pixels after a change or surface replacement; release unused images to reclaim space.
- `host/text_android.{h,c}` — C23 JNI text measurement, font metrics, and R8 alpha rasterization backend for Android API 28+ (`android.graphics.{Paint,Typeface,Rect,Bitmap,Canvas}`); strictly decodes RFC 3629 UTF-8 to UTF-16 and requires no `-ljnigraphics` link dependency
- `host/text_atlas_android.{h,c}` — C23 shelf-packed R8 text-run atlas, collision-free run cache, and single-line `TextRun` quad emitter with single mid-frame reset recovery

## Embedding in an Activity

Compile `java/org/bloodlang/ui/BloodView.java` with the app (compile SDK 30+,
minimum 28). With R8 use `-keep class org.bloodlang.ui.BloodView { native <methods>; }`.

Use the native host manifest below without `bootstrap_android.c`. Add
`-DBLOOD_ANDROID_VIEW` to `c_flags` and `JNI_OnLoad` to `symbols`. Register
the View when Android loads the app library:

```blood
extern service Bridge { fn register(vm: u64) -> i32 = "blood_android_register_view"; }

@export("JNI_OnLoad")
pub fn load(vm: u64, reserved: u64) -> i32 needs { Bridge } {
    let _ = reserved
    Bridge.register(vm)
}
```

In the Activity's `onCreate`:

```java
System.loadLibrary("app");
BloodView view = new BloodView(this);
view.setId(R.id.blood); // stable across recreation so Android restores the snapshot
view.setDarkStatusBarIcons(true);
setContentView(view);
```

Each View serializes `AndroidApp.h` callbacks on its own render thread. Keep
state there. Route inputs as usual, then call `surface.frame` only on `EV_TICK`.
Return `surface.requests` after every event. For external work, call
`view.requestFrame()` on Android's main thread and drain the app's queue on
the next tick. Use `blood_android_snapshot` to save app state for activity
recreation. Losing the Surface alone keeps the same app and images.

For edge-to-edge content, let the window draw behind the bars and pass insets
through to the View. On `ui.android.EV_EDGES`, decode the byte payload with
`ui.android.Edges.decode`, update the model and invalidate the scene. Layout
can use `edges.combined()` or handle each source separately. API 30+ reports
animated insets. Older releases provide stable bars and a bottom keyboard
estimate from window insets. `ui.android.EV_PINCH` carries the distance ratio
as float bits in `mods` and the center in `a,b` (1/16 dp). Handle these two
events before routing common window events.

## Touch gestures

`Surface.requests` reports an active `View.on_drag` gesture (such as `ui.kit.slider`) in `REQ_DRAGGING` (`BLOOD_ANDROID_REQ_DRAGGING`). When that bit is set on press, sideways movement past touch slop stays with the control as `EV_MOVE` / `EV_UP`, while vertical movement still scrolls the enclosing list. Touch-down on a plain text field defers focus until release so starting a scroll on a field never focuses it or opens the soft keyboard.

## Keys and Back

Arrow keys, Enter, Tab, Escape and Backspace reach the app from a keyboard, a TV remote or a gamepad. A remote's select button (`AKEYCODE_DPAD_CENTER`) and a gamepad's A button arrive as Enter, so they press whatever the arrows focused.

Back arrives as Escape, so the `v.key(.Escape, ui.Mods {}, .CloseDialog)` that closes a dialog on desktop also closes it here. When no binding or `on_input` handler uses the press, Android gets it and leaves the activity. The answer travels in `REQ_HANDLED`, which `Surface.requests` sets for you; a `blood_android_event` that builds its reply by hand must set it too. A Back that ends in `cmds.quit()` also goes to Android, so the activity closes with the scene. While the soft keyboard is open, Back closes the keyboard first and the app doesn't see it.

Android stops sending Back as a key when predictive back is on, which is the default for apps that target API 36. Set `android:enableOnBackInvokedCallback="false"` in the manifest to keep receiving it.

## App fonts

Package fonts as uncompressed APK assets (for example, `aapt2 link -0 ttf`).
In the first event for each host, before measuring or drawing, call
`ui.android.font(handle, ui.FACE_REGULAR, "fonts/body.ttf", 440, false)`
with `ui.WindowHost`. Use 0 for a static font or 1–1000 for a variable
font's weight. Pass true for an italic variant. Bind a different slot for
each style; additional slots start at `ui.FACE_USER`.

A successful call reserves the slot for this host's lifetime. The first use
opens the asset through Android's Typeface.Builder. Android supplies missing
glyphs and the original system face stays in use if loading fails. A native
field on the UI thread can call `blood_android_typeface(env, &host->fonts, face)`
from `text_android.h` and pass the borrowed reference to setTypeface. Use its
normal system style for NULL. The host owns the reference across surface changes.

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

## Check & test

```sh
clang -std=c23 -Wall -Wextra -Werror -x c-header -fsyntax-only pkg/ui/android/AndroidApp.h
CC="/path/to/ndk/toolchains/llvm/prebuilt/<host-tag>/bin/aarch64-linux-android28-clang"
"$CC" -std=c23 -Wall -Wextra -Werror -x c-header -fsyntax-only -I pkg/ui pkg/ui/android/host/android_renderer.h
blood check pkg/ui/android/
blood test pkg/ui/android/
```
