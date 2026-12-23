// C23 JNI host behind `java/blood/ui/BloodView.java`: a Blood surface as an ordinary Android View.
//
// `native_activity.c` owns a whole `ANativeActivity`, which has no `InputConnection`, no
// accessibility tree and no way to sit beside other views. Here Java keeps those jobs and this
// file only owns the Blood handle and its renderer. Link one of the two hosts, never both: each
// defines the `blood_ui_*` functions of `ui.WindowHost`.
//
// Everything runs on the UI thread. A Blood handle can reach its host only while an event is
// being delivered to it, through `g_active`.
#include <android/log.h>
#include <android/native_window.h>
#include <android/native_window_jni.h>
#include <jni.h>
#include <stdlib.h>
#include <string.h>

#include "../AndroidApp.h"
#include "android_renderer.h"
#include "image_store.h"
#include "text_android.h"

#define LOG_TAG "BloodView"
#define JNI(ret, name) static ret JNICALL name

// Reply bits above the 32 request bits of `blood_android_event`.
#define REPLY_RETRY    (1LL << 32)
#define REPLY_NODES    (1LL << 33)
#define REPLY_TRAPPED  (1LL << 34)
#define REPLY_LOST     (1LL << 35)
#define REPLY_SPEECH   (1LL << 36)

#define SPEECH_CAP 1024u

typedef struct BloodViewHost {
    uint64_t handle;
    // Local JNI references, valid only inside nEvent.
    JNIEnv *env;
    jobject view;
    ANativeWindow *window;
    BloodAndroidRenderer *renderer;
    BloodAndroidRendererOps ops;
    AndroidImages images;  // Owned by this view across SurfaceHolder callbacks.
    uint8_t *nodes;  // u64 focus, u32 count, u32 text length, A11yNode[count], UTF-8 text
    size_t nodes_len, nodes_cap, speech_len;
    uint32_t width, height;
    float scale;
    // Physical pixels: bars, cutout, keyboard and text scale.
    float insets[13];
    uint8_t speech[SPEECH_CAP];  // the last `blood_ui_a11y_announce` of this event
    bool accessible, nodes_changed, retry, lost;
} BloodViewHost;

static jmethodID g_sp, g_editor, g_place;
static BloodAndroidRendererOps g_ops;
static bool g_has_ops;
static BloodViewHost *g_active;

BLOOD_ANDROID_EXPORT void blood_android_set_renderer_ops(const BloodAndroidRendererOps *ops) {
    g_has_ops = ops != NULL;
    if (g_has_ops) g_ops = *ops;
}

static BloodViewHost *active(uint64_t handle) {
    return g_active != NULL && g_active->handle == handle ? g_active : NULL;
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_image(uint64_t h, uint64_t id, const uint8_t *rgba,
                                            uint64_t len, uint64_t width, uint64_t height) {
    BloodViewHost *s = active(h);
    return s == NULL ? 0 : android_image_put(&s->images, id, rgba, len, width, height);
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_image_release(uint64_t h, uint64_t id) {
    BloodViewHost *s = active(h);
    return s != NULL && android_image_release(&s->images, id);
}

BLOOD_ANDROID_EXPORT float blood_ui_measure_text(uint64_t h, const uint8_t *p, uint64_t n, float pt,
                                                 uint64_t weight, const uint8_t *family, uint64_t len) {
    BloodViewHost *s = active(h);
    if (s == NULL || s->renderer == NULL || weight > UINT32_MAX) return 0.0f;
    return s->ops.measure_text(s->renderer, p, n, pt, (uint32_t)weight, family, len);
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_font_metrics(uint64_t h, float pt, uint64_t face, float *out, uint64_t cap) {
    BloodViewHost *s = active(h);
    if (s == NULL || s->renderer == NULL || out == NULL || cap < 4u || face > UINT32_MAX) return 0u;
    float m[4] = { 0 };
    if (!s->ops.font_metrics(s->renderer, pt, (uint32_t)face, m)) return 0u;
    memcpy(out, m, sizeof m);
    return 4u;
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_toggle_fullscreen(uint64_t h) { (void)h; return 0u; }

BLOOD_ANDROID_EXPORT uint64_t blood_ui_a11y_announce(uint64_t h, const uint8_t *p, uint64_t n, uint64_t polite) {
    // Android queues an announcement by itself and has no urgent variant for apps.
    (void)polite;
    BloodViewHost *s = active(h);
    if (s == NULL || !s->accessible || p == NULL || n == 0u || n > SPEECH_CAP) return 0u;
    memcpy(s->speech, p, (size_t)n);
    s->speech_len = (size_t)n;
    return 1u;
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_window_display(uint64_t h, DisplayMetrics *out, uint64_t cap) {
    BloodViewHost *s = active(h);
    if (s == NULL || out == NULL || cap < 1u || s->width == 0u || s->height == 0u || !(s->scale > 0.0f)) return 0u;
    DisplayMetrics dm = { 0 };
    dm.frame = (blood_f32x4){ 0.0f, 0.0f, (float)s->width / s->scale, (float)s->height / s->scale };
    for (int i = 0; i < 4; ++i) {
        float edge = s->insets[i];
        if (s->insets[i + 4] > edge) edge = s->insets[i + 4];
        if (s->insets[i + 8] > edge) edge = s->insets[i + 8];
        dm.safe_insets[i] = edge / s->scale;
    }
    dm.visible = (blood_f32x4){ dm.safe_insets[0], dm.safe_insets[1],
        dm.frame[2] - dm.safe_insets[0] - dm.safe_insets[2],
        dm.frame[3] - dm.safe_insets[1] - dm.safe_insets[3] };
    if (dm.visible[2] < 0) dm.visible[2] = 0;
    if (dm.visible[3] < 0) dm.visible[3] = 0;
    dm.scale = s->scale;
    dm.flags = UI_DISPLAY_IS_PRIMARY | UI_DISPLAY_TOP_LEFT_ORIGIN;
    memcpy(out, &dm, sizeof dm);
    return 1u;
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_present_frame(uint64_t h, const QuadInst *q, uint64_t nq, const TriInst *tri, uint64_t nt,
    const IconRun *icons, uint64_t ni, const TextRun *runs, uint64_t nr, const uint8_t *bytes, uint64_t nb,
    const StrokeInst *lines, uint64_t nl, const ImageInst *images, uint64_t nm, const ClipRect *clips, uint64_t nc,
    uint64_t flags, uint64_t sidebar) {
    (void)sidebar;
    BloodViewHost *s = active(h);
    if (s == NULL || s->renderer == NULL || (nq | nt | ni | nr | nl | nm | nc) > UINT32_MAX) return 0u;
    bool offscreen = (flags & UI_PRESENT_OFFSCREEN) != 0u;
    uint64_t before = s->ops.dropped_frames(s->renderer);
    uint64_t us = s->ops.present(s->renderer, q, (uint32_t)nq, tri, (uint32_t)nt, icons, (uint32_t)ni, runs, (uint32_t)nr,
        bytes, nb, lines, (uint32_t)nl, images, (uint32_t)nm, clips, (uint32_t)nc, offscreen);
    s->retry = s->ops.dropped_frames(s->renderer) != before;
    // A renderer that lost its device draws nothing and drops nothing, for ever.
    s->lost = us == 0u && !s->retry && !offscreen;
    return us;
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_a11y_update(uint64_t h, const A11yNode *nodes, uint64_t count,
    const uint64_t *removed, uint64_t nremoved, const uint8_t *text, uint64_t n, uint64_t focus, uint64_t focus_changed) {
    // `Surface.frame` sends the whole visible tree each time, so removed ids are simply absent.
    (void)removed; (void)nremoved; (void)focus_changed;
    BloodViewHost *s = active(h);
    if (s == NULL || count > 65536u || n > (16u << 20) || (count > 0u && nodes == NULL) || (n > 0u && text == NULL)) return 0u;
    // After the tree, `Surface.frame` sends the focused field again as a lone node with no area, for
    // hosts that keep the editor state natively. Here the tree already has its value.
    if (count == 1u && nodes[0].role == UI_A11Y_ROLE_TEXT_FIELD && nodes[0].w == 0.0f && nodes[0].h == 0.0f) return 1u;
    // The IME also needs the focused field. Otherwise skip comparison, copying and JNI delivery.
    if (!s->accessible) {
        bool editing = false;
        for (size_t i = 0; focus != 0 && i < count; i++) {
            if (nodes[i].id == focus && nodes[i].role == UI_A11Y_ROLE_TEXT_FIELD) {
                editing = true;
                break;
            }
        }
        if (!editing) {
            s->nodes_len = 0;
            return 1u;
        }
    }
    size_t body = (size_t)count * sizeof *nodes, len = 16u + body + (size_t)n;
    uint32_t head[2] = { (uint32_t)count, (uint32_t)n };
    if (len == s->nodes_len && memcmp(s->nodes, &focus, 8) == 0 && memcmp(s->nodes + 8, head, 8) == 0 &&
        (body == 0u || memcmp(s->nodes + 16, nodes, body) == 0) && (n == 0u || memcmp(s->nodes + 16 + body, text, (size_t)n) == 0)) {
        return 1u;
    }
    if (len > s->nodes_cap) {
        uint8_t *grown = realloc(s->nodes, len * 2u);
        if (grown == NULL) return 0u;
        s->nodes = grown;
        s->nodes_cap = len * 2u;
    }
    memcpy(s->nodes, &focus, 8);
    memcpy(s->nodes + 8, head, 8);
    if (body > 0u) memcpy(s->nodes + 16, nodes, body);
    if (n > 0u) memcpy(s->nodes + 16 + body, text, (size_t)n);
    s->nodes_len = len;
    s->nodes_changed = true;
    return 1u;
}

static void drop_renderer(BloodViewHost *s) {
    if (s->renderer != NULL) s->ops.destroy(s->renderer);
    if (s->window != NULL) ANativeWindow_release(s->window);
    s->renderer = NULL;
    s->window = NULL;
}

JNI(jlong, nOpen)(JNIEnv *env, jclass cls, jbyteArray snapshot) {
    (void)cls;
    BloodViewHost *s = calloc(1, sizeof *s);
    if (s == NULL) return 0;
    jsize n = snapshot != NULL ? (*env)->GetArrayLength(env, snapshot) : 0;
    jbyte *p = n > 0 ? (*env)->GetByteArrayElements(env, snapshot, NULL) : NULL;
    s->handle = blood_android_open((const uint8_t *)p, p != NULL ? (size_t)n : 0u);
    if (p != NULL) (*env)->ReleaseByteArrayElements(env, snapshot, p, JNI_ABORT);
    if (s->handle == 0u) {
        __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, "Cannot open surface: %s", blood_last_trap_msg());
        free(s);
        return 0;
    }
    return (jlong)(intptr_t)s;
}

JNI(void, nClose)(JNIEnv *env, jclass cls, jlong ptr) {
    (void)env; (void)cls;
    BloodViewHost *s = (BloodViewHost *)(intptr_t)ptr;
    drop_renderer(s);
    (void)blood_android_close(s->handle);
    for (unsigned i = 1; i <= ANDROID_IMAGE_SLOTS; ++i) android_image_release(&s->images, i);
    free(s->nodes);
    free(s);
}

// Create, resize or (with a null surface) destroy the renderer. Returns whether one is ready.
JNI(jboolean, nSurface)(JNIEnv *env, jclass cls, jlong ptr, jobject surface, jint w, jint h, jfloat scale) {
    (void)cls;
    BloodViewHost *s = (BloodViewHost *)(intptr_t)ptr;
    if (surface == NULL) { drop_renderer(s); return JNI_FALSE; }
    ANativeWindow *window = ANativeWindow_fromSurface(env, surface);
    if (window == NULL) return JNI_FALSE;
    s->width = w > 0 ? (uint32_t)w : 0u;
    s->height = h > 0 ? (uint32_t)h : 0u;
    s->scale = scale;
    if (s->renderer != NULL && window == s->window) {
        ANativeWindow_release(window);
        s->ops.resize(s->renderer, (uint32_t)w, (uint32_t)h, scale);
        return JNI_TRUE;
    }
    drop_renderer(s);
    s->window = window;
    s->ops = g_ops;
    s->renderer = g_has_ops ? s->ops.create(window, (uint32_t)w, (uint32_t)h, scale) : NULL;
    if (s->renderer == NULL) {
        __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, "Cannot create renderer");
        drop_renderer(s);
    }
    if (s->renderer != NULL && s->ops.set_images != NULL) s->ops.set_images(s->renderer, &s->images);
    return s->renderer != NULL;
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_android_insets(uint64_t h, float *out, uint64_t count) {
    BloodViewHost *s = active(h);
    if (!s || !out || count < 13 || !(s->scale > 0)) return 0;
    for (int i = 0; i < 12; ++i) out[i] = s->insets[i] / s->scale;
    out[12] = s->insets[12] > 0 ? s->insets[12] : 1;
    return 13;
}

JNI(void, nInsets)(JNIEnv *env, jclass cls, jlong ptr, jint l, jint t, jint r, jint b,
                   jint cl, jint ct, jint cr, jint cb, jint il, jint it, jint ir, jint ib, jfloat font) {
    (void)env;
    (void)cls;
    BloodViewHost *s = (BloodViewHost *)(intptr_t)ptr;
    float values[] = { l, t, r, b, cl, ct, cr, cb, il, it, ir, ib, font };
    memcpy(s->insets, values, sizeof values);
}

JNI(jlong, nEvent)(JNIEnv *env, jobject view, jlong ptr, jint kind, jint mods, jint a, jint b, jlong now_ns,
                   jboolean reduce_motion, jboolean accessible, jbyteArray text) {
    BloodViewHost *s = (BloodViewHost *)(intptr_t)ptr;
    if (g_active != NULL || s->renderer == NULL) return 0;
    jsize n = text != NULL ? (*env)->GetArrayLength(env, text) : 0;
    jbyte *p = n > 0 ? (*env)->GetByteArrayElements(env, text, NULL) : NULL;
    s->retry = s->lost = s->nodes_changed = false;
    s->accessible = accessible == JNI_TRUE;
    s->speech_len = 0u;
    s->env = env;
    s->view = view;
    g_active = s;
    uint32_t req = blood_android_event(s->handle, (uint32_t)kind, (uint32_t)mods, a, b, (uint64_t)now_ns,
                                       reduce_motion == JNI_TRUE, (const uint8_t *)p, p != NULL ? (size_t)n : 0u);
    g_active = NULL;
    s->view = NULL;
    s->env = NULL;
    if (p != NULL) (*env)->ReleaseByteArrayElements(env, text, p, JNI_ABORT);
    if (blood_last_trap_code() != 0) {
        __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, "Frame failed: %s", blood_last_trap_msg());
        return REPLY_TRAPPED;
    }
    return (jlong)req | (s->retry ? REPLY_RETRY : 0) | (s->nodes_changed ? REPLY_NODES : 0) | (s->lost ? REPLY_LOST : 0) |
           (s->speech_len > 0u ? REPLY_SPEECH : 0);
}

static jbyteArray bytes_of(JNIEnv *env, const uint8_t *p, size_t n) {
    jbyteArray out = (*env)->NewByteArray(env, (jsize)n);
    if (out != NULL && n > 0u) (*env)->SetByteArrayRegion(env, out, 0, (jsize)n, (const jbyte *)p);
    return out;
}

BLOOD_ANDROID_EXPORT float blood_ui_android_sp(uint64_t h, float sp) {
    BloodViewHost *s = active(h);
    if (!s || !s->view) return sp;
    return (*s->env)->CallFloatMethod(s->env, s->view, g_sp, sp);
}

BLOOD_ANDROID_EXPORT float blood_ui_android_editor(uint64_t h, uint64_t id, const float *metrics, uint64_t nm,
        const uint32_t *style, uint64_t ns, const uint8_t *text, uint64_t nt, const uint8_t *hint, uint64_t nh) {
    BloodViewHost *s = active(h);
    if (!s || !s->view || nm != 9 || ns != 8 || nt > INT32_MAX || nh > INT32_MAX) return 0;
    JNIEnv *env = s->env;
    // Convert logical distances to pixels and tracking to em for Android.
    float px[9];
    for (int i = 0; i < 9; ++i) px[i] = metrics[i] * s->scale;
    px[3] = metrics[1] > 0 ? metrics[3] / metrics[1] : 0;
    uint32_t android_style[9];
    memcpy(android_style, style, 8 * sizeof *style);
    uint32_t face = style[2] < BLOOD_TEXT_FACE_SLOTS ? style[2] : 0;
    android_style[2] = (uint32_t)k_face_weights[face];
    android_style[8] = blood_android_face_mono(face);
    jbyteArray m = bytes_of(env, (const uint8_t *)px, sizeof px);
    jbyteArray colors = bytes_of(env, (const uint8_t *)android_style, sizeof android_style);
    jbyteArray value = bytes_of(env, text, nt);
    jbyteArray label = bytes_of(env, hint, nh);
    if (!m || !colors || !value || !label) return 0;
    float height = (*env)->CallFloatMethod(env, s->view, g_editor, (jlong)id, m, colors, value, label);
    (*env)->DeleteLocalRef(env, m);
    (*env)->DeleteLocalRef(env, colors);
    (*env)->DeleteLocalRef(env, value);
    (*env)->DeleteLocalRef(env, label);
    return height;
}

BLOOD_ANDROID_EXPORT uint64_t blood_ui_android_place(uint64_t h, uint64_t id, float x, float y, float w, float height, uint64_t focus) {
    BloodViewHost *s = active(h);
    if (!s || !s->view) return 0;
    (*s->env)->CallVoidMethod(s->env, s->view, g_place, (jlong)id, x, y, w, height, (jboolean)focus);
    return 1;
}

JNI(jbyteArray, nNodes)(JNIEnv *env, jclass cls, jlong ptr) {
    (void)cls;
    BloodViewHost *s = (BloodViewHost *)(intptr_t)ptr;
    return bytes_of(env, s->nodes, s->nodes_len);
}

JNI(jbyteArray, nSnapshot)(JNIEnv *env, jclass cls, jlong ptr) {
    (void)cls;
    BloodViewHost *s = (BloodViewHost *)(intptr_t)ptr;
    uint64_t n = blood_android_snapshot(s->handle, NULL, 0u);
    // The saved state of every view in an activity shares one Binder transaction of about 1 MiB.
    if (n == 0u || n > (512u << 10)) return NULL;
    uint8_t *buf = malloc((size_t)n);
    if (buf == NULL) return NULL;
    jbyteArray out = blood_android_snapshot(s->handle, buf, (size_t)n) == n ? bytes_of(env, buf, (size_t)n) : NULL;
    free(buf);
    return out;
}

JNI(jbyteArray, nSpeech)(JNIEnv *env, jclass cls, jlong ptr) {
    (void)cls;
    BloodViewHost *s = (BloodViewHost *)(intptr_t)ptr;
    return bytes_of(env, s->speech, s->speech_len);
}

// Call from the library's `JNI_OnLoad` and return its result. A Blood cdylib exports only its own
// `@export` functions, so the app forwards that one symbol and the natives are registered here.
BLOOD_ANDROID_EXPORT jint blood_android_view_onload(JavaVM *vm) {
    static const JNINativeMethod k_natives[] = {
        { "nOpen", "([B)J", (void *)nOpen },
        { "nClose", "(J)V", (void *)nClose },
        { "nSurface", "(JLandroid/view/Surface;IIF)Z", (void *)nSurface },
        { "nInsets", "(JIIIIIIIIIIIIF)V", (void *)nInsets },
        { "nEvent", "(JIIIIJZZ[B)J", (void *)nEvent },
        { "nNodes", "(J)[B", (void *)nNodes },
        { "nSnapshot", "(J)[B", (void *)nSnapshot },
        { "nSpeech", "(J)[B", (void *)nSpeech },
    };
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    jclass cls = (*env)->FindClass(env, "blood/ui/BloodView");
    if (cls == NULL || (*env)->RegisterNatives(env, cls, k_natives, sizeof k_natives / sizeof k_natives[0]) != JNI_OK) return JNI_ERR;
    g_sp = (*env)->GetMethodID(env, cls, "sp", "(F)F");
    g_editor = (*env)->GetMethodID(env, cls, "measureEditor", "(J[B[B[B[B)F");
    g_place = (*env)->GetMethodID(env, cls, "placeEditor", "(JFFFFZ)V");
    if (!g_sp || !g_editor || !g_place) return JNI_ERR;
    (*env)->DeleteLocalRef(env, cls);
    if (g_has_ops && g_ops.on_activity_create != NULL) g_ops.on_activity_create(vm);
    return JNI_VERSION_1_6;
}
