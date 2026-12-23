// Loaded only by View apps. Each view serializes all calls on its render thread.
// Reuse the NativeActivity host's handles, image storage and WindowHost callbacks.
#include <android/native_window_jni.h>
#include "vulkan_android.h"

static jlong view_open(JNIEnv *env, jclass cls, jobject context, jbyteArray state) {
    (void)cls;
    BloodAndroidHost *s = calloc(1, sizeof(*s));
    if (!s) return 0;
    s->ui_thread = pthread_self();
    s->renderer_ops = *blood_android_vulkan_renderer_ops();
    s->frame_token = blood_android_slot_alloc(s);
    if (!s->frame_token) {
        free(s);
        return 0;
    }
    jsize len = state ? (*env)->GetArrayLength(env, state) : 0;
    jbyte *bytes = len ? (*env)->GetByteArrayElements(env, state, NULL) : NULL;
    if (bytes || !len) s->handle = blood_android_open((const uint8_t *)bytes, len);
    if (bytes) (*env)->ReleaseByteArrayElements(env, state, bytes, JNI_ABORT);
    if (!s->handle) {
        blood_android_slot_release(s->frame_token);
        free(s);
        return 0;
    }
    s->fonts.context = (*env)->NewGlobalRef(env, context);
    return (jlong)s->frame_token;
}

static void view_release_window(BloodAndroidHost *s) {
    if (s->renderer) s->renderer_ops.destroy(s->renderer);
    if (s->window) ANativeWindow_release(s->window);
    s->renderer = NULL;
    s->window = NULL;
    s->has_renderer = false;
    s->configured = false;
    s->retry = false;
}

static void view_close(JNIEnv *env, jclass cls, jlong token) {
    (void)cls;
    BloodAndroidHost *s = blood_android_host_from_token(token);
    if (!s) return;
    blood_android_slot_release(token);
    view_release_window(s);
    blood_android_fonts_close(&s->fonts, env);
    (*env)->DeleteGlobalRef(env, s->fonts.context);
    blood_android_pin(s);
    s->destroy_pending = true;
    (void)blood_android_unpin(s);
}

static jboolean view_window(JNIEnv *env, jclass cls, jlong token, jobject surface,
                            jint width, jint height, jfloat density) {
    (void)cls;
    BloodAndroidHost *s = blood_android_host_from_token(token);
    if (!s) return JNI_FALSE;
    if (!surface || width <= 0 || height <= 0 || !(density > 0)) {
        view_release_window(s);
        return JNI_FALSE;
    }
    ANativeWindow *window = ANativeWindow_fromSurface(env, surface);
    if (!window) return JNI_FALSE;
    if (window == s->window) {
        ANativeWindow_release(window);
        s->renderer_ops.resize(s->renderer, width, height, density);
    } else {
        view_release_window(s);
        s->window = window;
        s->renderer = s->renderer_ops.create(window, width, height, density);
        if (!s->renderer) {
            view_release_window(s);
            return JNI_FALSE;
        }
        if (s->renderer_ops.set_fonts) s->renderer_ops.set_fonts(s->renderer, &s->fonts);
        s->renderer_ops.set_images(s->renderer, &s->images);
    }
    s->width_px = width;
    s->height_px = height;
    s->scale = density;
    s->configured = true;
    s->has_renderer = true;
    return JNI_TRUE;
}

static jint view_event(JNIEnv *env, jclass cls, jlong token, jint kind, jint mods,
                       jint a, jint b, jlong time_ns, jbyteArray text) {
    (void)cls;
    BloodAndroidHost *s = blood_android_host_from_token(token);
    if (!s || s->trapped) return 0;
    jsize len = text ? (*env)->GetArrayLength(env, text) : 0;
    jbyte *bytes = len ? (*env)->GetByteArrayElements(env, text, NULL) : NULL;
    if (len && !bytes) return 0;
    uint32_t slot;
    uint32_t flags = 0;
    if (blood_android_borrow_insert(s->handle, s, pthread_self(), &slot)) {
        blood_android_pin(s);
        s->event_in_flight = true;
        if (kind == BLOOD_ANDROID_EV_TICK && s->retry) {
            s->retry = false;
            blood_android_event(s->handle, BLOOD_ANDROID_EV_RESIZE, 0,
                blood_android_fixed16_px(s->width_px, s->scale),
                blood_android_fixed16_px(s->height_px, s->scale), time_ns, false, NULL, 0);
        }
        flags = blood_android_event(s->handle, kind, mods, a, b, time_ns, false,
                                    (const uint8_t *)bytes, len);
        s->event_in_flight = false;
        blood_android_borrow_remove(slot, s->handle, s);
        if (blood_last_trap_code()) {
            __android_log_print(ANDROID_LOG_ERROR, BLOOD_ANDROID_LOG_TAG, "%s", blood_last_trap_msg());
            s->trapped = true;
        }
        if (s->retry) flags |= BLOOD_ANDROID_REQ_WANTS_FRAME;
        (void)blood_android_unpin(s);
    }
    if (bytes) (*env)->ReleaseByteArrayElements(env, text, bytes, JNI_ABORT);
    return (jint)flags;
}

extern uint64_t blood_android_reader(uint64_t, uint8_t *, uint64_t) __attribute__((weak));
extern uint64_t blood_android_editor(uint64_t, uint8_t *, uint64_t) __attribute__((weak));

static jbyteArray view_bytes(JNIEnv *env, jlong token, uint64_t (*read)(uint64_t, uint8_t *, uint64_t)) {
    if (!read) return NULL;
    BloodAndroidHost *s = blood_android_host_from_token(token);
    if (!s || s->trapped) return NULL;
    uint64_t size = read(s->handle, NULL, 0);
    if (!size || size > (read == blood_android_snapshot ? BLOOD_ANDROID_MAX_SNAPSHOT_BYTES : INT32_MAX)) return NULL;
    uint8_t *data = malloc(size);
    if (!data) return NULL;
    jbyteArray state = NULL;
    if (read(s->handle, data, size) == size) {
        state = (*env)->NewByteArray(env, (jsize)size);
        if (state) (*env)->SetByteArrayRegion(env, state, 0, (jsize)size, (const jbyte *)data);
    }
    free(data);
    return state;
}

static jbyteArray view_save(JNIEnv *env, jclass cls, jlong token) {
    (void)cls;
    return view_bytes(env, token, blood_android_snapshot);
}

static jbyteArray view_reader(JNIEnv *env, jclass cls, jlong token) {
    (void)cls;
    return view_bytes(env, token, blood_android_reader);
}

static jbyteArray view_editor(JNIEnv *env, jclass cls, jlong token) {
    (void)cls;
    return view_bytes(env, token, blood_android_editor);
}

static jobject view_typeface(JNIEnv *env, jclass cls, jlong token, jint face) {
    (void)cls;
    BloodAndroidHost *s = blood_android_host_from_token(token);
    if (!s || face < 0 || face > 255 || !s->fonts.slots[face]) return NULL;
    return (*env)->NewLocalRef(env, s->fonts.slots[face]->typeface);
}

int32_t blood_android_register_view(uint64_t java_vm) {
    JavaVM *vm = (JavaVM *)(uintptr_t)java_vm;
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    jclass cls = (*env)->FindClass(env, "org/bloodlang/ui/BloodView");
    if (!cls) return JNI_ERR;
    const JNINativeMethod methods[] = {
        {"open", "(Landroid/content/Context;[B)J", view_open},
        {"typeface", "(JI)Landroid/graphics/Typeface;", view_typeface},
        {"close", "(J)V", view_close},
        {"window", "(JLandroid/view/Surface;IIF)Z", view_window},
        {"event", "(JIIIIJ[B)I", view_event},
        {"readerState", "(J)[B", view_reader},
        {"editorState", "(J)[B", view_editor},
        {"save", "(J)[B", view_save},
    };
    if ((*env)->RegisterNatives(env, cls, methods, sizeof(methods) / sizeof(methods[0])) != JNI_OK)
        return JNI_ERR;
    blood_android_vulkan_set_jvm(vm);
    return JNI_VERSION_1_6;
}
