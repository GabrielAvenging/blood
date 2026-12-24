package org.bloodlang.ui;

import android.content.Context;
import android.graphics.Insets;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Parcelable;
import android.util.TypedValue;
import android.view.Choreographer;
import android.view.DisplayCutout;
import android.view.MotionEvent;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.VelocityTracker;
import android.view.ViewConfiguration;
import android.view.WindowInsets;
import android.view.WindowInsetsAnimation;
import android.view.WindowInsetsController;
import android.widget.FrameLayout;
import android.widget.OverScroller;

import android.view.KeyEvent;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayDeque;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Load the application's Blood library before constructing this view. */
public final class BloodView extends FrameLayout implements SurfaceHolder.Callback {
    private static native long open(Context context, byte[] state);
    private static native android.graphics.Typeface typeface(long token, int face);
    private static native void close(long token);
    private static native boolean window(long token, Surface surface, int w, int h, float scale);
    private static native int event(long token, int kind, int mods, int a, int b, long ns, byte[] text, boolean[] surface, boolean reduced);
    final BloodEditor editor;
    private static native byte[] readerState(long token);
    private static native byte[] editorState(long token);
    private static native byte[] save(long token);

    private static final int TICK = 1, RESIZE = 2, MOVE = 3, DOWN = 4, UP = 5, SCROLL = 6;
    private static final int BLUR = 12, FOCUS = 13;
    private static final int EDGES = 257, PINCH = 259, IME = 268;
    private static final int FRAME = 1, SNAPSHOT = 4, DRAGGING = 16, BACK = 32, CAPTURE = 64;
    private static final int PREVIEW = 128, BACK_GESTURE = 267;
    private static final int BEGAN = 2, CHANGED = 3, ENDED = 5, CANCELLED = 6;
    private static final int PRECISE = 1 << 22;
    private final Choreographer clock = Choreographer.getInstance();
    private final ViewConfiguration config;
    private final OverScroller fling;
    private volatile Handler worker;
    private HandlerThread thread;
    private final Handler main = new Handler(android.os.Looper.getMainLooper());
    private volatile byte[] restored;
    // One gate per Surface. Only the render thread starts GPU work.
    private static final int LIVE = 0, BUSY = 1;
    private boolean[] surfaceLive;
    private volatile float density;
    private volatile boolean visible, ready;
    private volatile boolean reduced;
    private boolean scheduled, inFlight, pending;
    private Boolean darkIcons;
    private WindowInsets edges;
    private int animations;
    // Only accessed by the render thread, including during save and detach.
    private long token;
    private boolean configured, dragging;

    public BloodView(Context context) {
        super(context);
        config = ViewConfiguration.get(context);
        fling = new OverScroller(context);
        SurfaceView canvas = new SurfaceView(context);
        canvas.getHolder().addCallback(this);
        addView(canvas, LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT);
        reader = new BloodAccessibility(this);
        setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        canvas.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
        editor = new BloodEditor(this);
        editor.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
        addView(editor, 1, 1);
        setFocusableInTouchMode(true);
        if (Build.VERSION.SDK_INT >= 30) observeAnimations();
    }

    private void observeAnimations() {
        setWindowInsetsAnimationCallback(new WindowInsetsAnimation.Callback(
                WindowInsetsAnimation.Callback.DISPATCH_MODE_CONTINUE_ON_SUBTREE) {
            private WindowInsetsAnimation keyboard;
            private int low, high;

            private void reportKeyboard(WindowInsets current, int phase) {
                if (!ready || current == null) return;
                int nav = current.getInsets(WindowInsets.Type.navigationBars()).bottom;
                int ime = current.getInsets(WindowInsets.Type.ime()).bottom;
                int height = dp(Math.max(0, ime - nav));
                byte[] upper = ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN)
                        .putInt(dp(Math.max(0, high - nav))).array();
                send(IME, phase, height, dp(Math.max(0, low - nav)), System.nanoTime(), upper);
            }

            @Override public void onPrepare(WindowInsetsAnimation animation) {
                animations++;
            }
            @Override public WindowInsetsAnimation.Bounds onStart(WindowInsetsAnimation animation,
                    WindowInsetsAnimation.Bounds bounds) {
                if ((animation.getTypeMask() & WindowInsets.Type.ime()) != 0) {
                    keyboard = animation;
                    low = bounds.getLowerBound().bottom;
                    high = bounds.getUpperBound().bottom;
                }
                return bounds;
            }
            @Override public WindowInsets onProgress(WindowInsets current, List<WindowInsetsAnimation> running) {
                updateEdges(current);
                if (keyboard != null && running.contains(keyboard)) reportKeyboard(current, 1);
                return current;
            }
            @Override public void onEnd(WindowInsetsAnimation animation) {
                if (keyboard == animation) {
                    keyboard = null;
                    reportKeyboard(getRootWindowInsets(), 0);
                }
                if (--animations == 0) updateEdges(getRootWindowInsets());
            }
        });
    }
    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        if (thread == null) {
            thread = new HandlerThread("BloodView");
            thread.start();
        }
        Handler owner = new Handler(thread.getLooper());
        owner.post(() -> token = open(getContext(), restored));
        worker = owner;
        reduced = !android.animation.ValueAnimator.areAnimatorsEnabled();
        lastFontScale = 0;
        reportTextScale();
        reader.attach();
        if (getRootView().findFocus() == null) requestFocus();
        applyIcons();
        requestApplyInsets();
    }

    @Override public void surfaceCreated(SurfaceHolder holder) {
        surfaceLive = new boolean[] { true, false };
    }

    @Override public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {
        density = getResources().getDisplayMetrics().density;
        float d = density;
        Surface surface = holder.getSurface();
        boolean[] live = surfaceLive;
        Handler owner = worker;
        ready = true;
        owner.post(() -> {
            cancelTouch(System.nanoTime());
            synchronized (live) {
                if (!live[LIVE]) return;
                live[BUSY] = true;
            }
            try {
                configured = window(token, surface, w, h, d);
            } finally {
                finishGpuWork(live);
            }
            if (!configured) {
                post(() -> { if (worker == owner) ready = false; });
                return;
            }
            event(token, RESIZE, 0, Math.round(16 * w / d), Math.round(16 * h / d), System.nanoTime(), null, null, reduced);
        });
        accessChanged();
        edges = null;
        updateEdges(getRootWindowInsets());
        requestFrame();
    }

    private static void finishGpuWork(boolean[] live) {
        synchronized (live) {
            live[BUSY] = false;
            live.notifyAll();
        }
    }

    // Prevent new work, then give an in-flight call a bounded time to finish.
    // The worker retains its ANativeWindow and renderer until that call returns.
    @Override public void surfaceDestroyed(SurfaceHolder holder) {
        ready = false;
        stopFrames();
        synchronized (surfaceLive) {
            surfaceLive[LIVE] = false;
            long end = android.os.SystemClock.uptimeMillis() + 400;
            while (surfaceLive[BUSY]) {
                long remaining = end - android.os.SystemClock.uptimeMillis();
                if (remaining <= 0) break;
                try {
                    surfaceLive.wait(remaining);
                } catch (InterruptedException interrupted) {
                    Thread.currentThread().interrupt();
                    break;
                }
            }
        }
        if (worker == null) return;
        worker.post(() -> {
            window(token, null, 0, 0, 0);
            configured = false;
        });
    }

    private void snapshot() {
        if (token != 0) restored = save(token);
    }

    @Override protected Parcelable onSaveInstanceState() {
        if (worker != null) {
            CountDownLatch saved = new CountDownLatch(1);
            worker.post(() -> {
                snapshot();
                saved.countDown();
            });
            // Give an idle app one frame to save; otherwise use the last snapshot.
            try {
                saved.await(16, TimeUnit.MILLISECONDS);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
            }
        }
        Bundle state = new Bundle();
        state.putParcelable("view", super.onSaveInstanceState());
        state.putByteArray("snapshot", restored);
        return state;
    }

    @Override protected void onRestoreInstanceState(Parcelable parcel) {
        Bundle state = (Bundle)parcel;
        restored = state.getByteArray("snapshot");
        super.onRestoreInstanceState(state.getParcelable("view"));
    }

    @Override protected void onDetachedFromWindow() {
        backMode = 0;
        backDown = false;
        updateBack();
        stopFrames();
        Handler owner = worker;
        worker = null;
        owner.post(() -> {
            snapshot();
            if (token != 0) close(token);
            token = 0;
            requestedBack = 0;
            main.post(() -> {
                // A quick reattach queues open behind close on this same thread.
                if (worker == null && thread == owner.getLooper().getThread()) {
                    thread.quitSafely();
                    thread = null;
                }
            });
        });
        reader.detach();
        pendingKeys.clear();
        changingFocus = false;
        ready = visible = inFlight = false;
        super.onDetachedFromWindow();
    }

    @Override public void onVisibilityAggregated(boolean shown) {
        super.onVisibilityAggregated(shown);
        visible = shown;
        updateBack();
        if (shown) requestFrame();
        else stopFrames();
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (focused) {
            reduced = !android.animation.ValueAnimator.areAnimatorsEnabled();
            applyIcons();
        } else stopTouch();
        send(focused ? FOCUS : BLUR, 0, 0, 0, System.nanoTime(), null);
    }

    /** Set the status bar foreground without changing the navigation bar or Activity callbacks. */
    public void setDarkStatusBarIcons(boolean dark) {
        darkIcons = dark;
        applyIcons();
    }

    private void applyIcons() {
        if (darkIcons == null) return;
        if (Build.VERSION.SDK_INT < 30) {
            int appearance = getSystemUiVisibility();
            setSystemUiVisibility(darkIcons ? appearance | SYSTEM_UI_FLAG_LIGHT_STATUS_BAR
                    : appearance & ~SYSTEM_UI_FLAG_LIGHT_STATUS_BAR);
            return;
        }
        WindowInsetsController controller = getWindowInsetsController();
        if (controller == null) return;
        int mask = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS;
        controller.setSystemBarsAppearance(darkIcons ? mask : 0, mask);
    }

    @Override public WindowInsets onApplyWindowInsets(WindowInsets current) {
        if (animations == 0) updateEdges(current);
        return current;
    }

    private static final int TEXT_SCALE = 266;
    private int lastFontScale;

    private void reportTextScale() {
        android.util.DisplayMetrics metrics = getResources().getDisplayMetrics();
        int scale = Math.round(getResources().getConfiguration().fontScale * 1000);
        if (scale == lastFontScale) return;
        lastFontScale = scale;
        ByteBuffer table = ByteBuffer.allocate(101 * 4).order(ByteOrder.LITTLE_ENDIAN);
        for (int sp = 0; sp <= 100; sp++) {
            float pixels = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, sp, metrics);
            table.putFloat(pixels / metrics.density);
        }
        send(TEXT_SCALE, 0, scale, 0, System.nanoTime(), table.array());
    }

    @Override protected void onConfigurationChanged(android.content.res.Configuration config) {
        super.onConfigurationChanged(config);
        if (worker != null) reportTextScale();
    }

    private void updateEdges(WindowInsets current) {
        if (!ready || current == null || current.equals(edges)) return;
        edges = current;
        ByteBuffer data = ByteBuffer.allocate(64).order(ByteOrder.LITTLE_ENDIAN);
        if (Build.VERSION.SDK_INT >= 30) putEdges(data, current);
        else putLegacyEdges(data, current);
        int fontScale = Math.round(getResources().getConfiguration().fontScale * 1000);
        send(EDGES, 0, fontScale, 0, System.nanoTime(), data.array());
    }

    private void putLegacyEdges(ByteBuffer data, WindowInsets current) {
        data.position(4);
        data.putInt(dp(current.getStableInsetTop()));
        data.position(16);
        data.putInt(dp(current.getStableInsetLeft())).putInt(0)
                .putInt(dp(current.getStableInsetRight())).putInt(dp(current.getStableInsetBottom()));
        DisplayCutout cutout = current.getDisplayCutout();
        if (cutout != null) {
            data.putInt(dp(cutout.getSafeInsetLeft())).putInt(dp(cutout.getSafeInsetTop()))
                    .putInt(dp(cutout.getSafeInsetRight())).putInt(dp(cutout.getSafeInsetBottom()));
        }
        if (current.getSystemWindowInsetBottom() > current.getStableInsetBottom())
            data.putInt(60, dp(current.getSystemWindowInsetBottom()));
    }

    private void putEdges(ByteBuffer data, WindowInsets current) {
        put(data, current.getInsets(WindowInsets.Type.statusBars()));
        put(data, current.getInsets(WindowInsets.Type.navigationBars()));
        put(data, current.getInsets(WindowInsets.Type.displayCutout()));
        put(data, current.getInsets(WindowInsets.Type.ime()));
    }

    private void put(ByteBuffer data, Insets insets) {
        data.putInt(dp(insets.left)).putInt(dp(insets.top)).putInt(dp(insets.right)).putInt(dp(insets.bottom));
    }

    private final BloodAccessibility reader;

    void accessChanged() {
        if (ready) send(263, 0, reader.enabled ? 1 : 0, 0, System.nanoTime(), null);
    }

    void accessAction(int action, long key, String text) {
        byte[] payload = text == null ? null : text.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        send(action <= 2 ? 17 : 264, action, (int)key, (int)(key >>> 32), System.nanoTime(), payload);
    }

    @Override public android.view.accessibility.AccessibilityNodeProvider getAccessibilityNodeProvider() {
        return reader != null && reader.enabled ? reader : null;
    }

    @Override public boolean dispatchHoverEvent(MotionEvent event) {
        if (reader.enabled && reader.explore(event)) return true;
        return super.dispatchHoverEvent(event);
    }

    void editorEvent(int kind, int a, int b, byte[] data) {
        send(kind, 0, a, b, System.nanoTime(), data);
    }

    // Tab changes Blood's focus on the render thread. Hold subsequent keys until
    // a frame that includes the Tab installs the new Editable on this thread.
    private final ArrayDeque<KeyEvent> pendingKeys = new ArrayDeque<>();
    private boolean changingFocus;
    private long lastNavigationKey;

    void tab(boolean reverse) {
        navigate(reverse ? 2 : 0, System.nanoTime());
    }

    private void navigate(int mods, long time) {
        changingFocus = true;
        send(7, mods, 9, KeyEvent.KEYCODE_TAB, time, null);
        requestFrame();
    }

    private void resumeKeys() {
        lastNavigationKey = android.os.SystemClock.uptimeMillis();
        changingFocus = false;
        while (!changingFocus && !pendingKeys.isEmpty()) dispatchKeyEvent(pendingKeys.removeFirst());
    }

    private int backMode;
    private int requestedBack;
    private boolean backDown;
    private android.window.OnBackInvokedCallback backCallback;

    // Only loaded on Android 14+, where Android supplies gesture progress.
    private final class Preview implements android.window.OnBackAnimationCallback {
        private int edge = -1;

        private void move(int phase, android.window.BackEvent event) {
            if ((backMode & PREVIEW) == 0) return;
            int side = event.getSwipeEdge();
            if (side != android.window.BackEvent.EDGE_LEFT && side != android.window.BackEvent.EDGE_RIGHT) return;
            edge = side;
            send(BACK_GESTURE, phase, Math.round(event.getProgress() * 10000), edge, System.nanoTime(), null);
        }

        @Override public void onBackStarted(android.window.BackEvent event) { move(BEGAN, event); }
        @Override public void onBackProgressed(android.window.BackEvent event) { move(CHANGED, event); }

        @Override public void onBackCancelled() {
            if (edge != -1) send(BACK_GESTURE, CANCELLED, 0, edge, System.nanoTime(), null);
            edge = -1;
        }

        @Override public void onBackInvoked() {
            back(edge);
            edge = -1;
        }
    }

    private void back(int edge) {
        if ((backMode & PREVIEW) != 0) {
            send(BACK_GESTURE, ENDED, 10000, edge, System.nanoTime(), null);
            return;
        }
        long time = System.nanoTime();
        send(7, 0, 27, KeyEvent.KEYCODE_BACK, time, null);
        send(18, 0, 27, KeyEvent.KEYCODE_BACK, time, null);
    }

    private void updateBack() {
        if (Build.VERSION.SDK_INT < 33) return;
        android.window.OnBackInvokedDispatcher dispatcher = findOnBackInvokedDispatcher();
        if (dispatcher == null) return;
        if (backMode != 0 && visible) {
            if (backCallback != null) return;
            backCallback = Build.VERSION.SDK_INT >= 34 ? new Preview() : () -> back(-1);
            dispatcher.registerOnBackInvokedCallback(
                    android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT, backCallback);
        } else if (backCallback != null) {
            dispatcher.unregisterOnBackInvokedCallback(backCallback);
            backCallback = null;
        }
    }

    @Override public boolean dispatchKeyEventPreIme(KeyEvent e) {
        // restartInput is asynchronous. Keep a rapid sequence of navigation
        // keys and the following keystroke together in the new EditText.
        boolean burst = editor.hasFocus() && e.getEventTime() - lastNavigationKey < ViewConfiguration.getDoubleTapTimeout();
        if (burst && !e.isPrintingKey()) lastNavigationKey = e.getEventTime();
        if (e.getKeyCode() == KeyEvent.KEYCODE_TAB ||
                ((changingFocus || burst) && e.getKeyCode() != KeyEvent.KEYCODE_BACK)) {
            return dispatchKeyEvent(e);
        }
        return super.dispatchKeyEventPreIme(e);
    }

    @Override public boolean dispatchKeyEvent(KeyEvent e) {
        if (e.getKeyCode() == KeyEvent.KEYCODE_BACK) {
            if (e.getAction() == KeyEvent.ACTION_DOWN && e.getRepeatCount() == 0) {
                backDown = backMode != 0;
            }
            if (!backDown) return super.dispatchKeyEvent(e);
            if (e.getAction() == KeyEvent.ACTION_UP) {
                backDown = false;
                if (!e.isCanceled()) back(-1);
            }
            return true;
        }
        if (changingFocus) {
            pendingKeys.addLast(new KeyEvent(e));
            return true;
        }
        int code = e.getKeyCode();
        int key;
        switch (code) {
            case KeyEvent.KEYCODE_TAB: key = 9; break;
            case KeyEvent.KEYCODE_ESCAPE: key = 27; break;
            case KeyEvent.KEYCODE_DPAD_CENTER:
            case KeyEvent.KEYCODE_BUTTON_A:
            case KeyEvent.KEYCODE_NUMPAD_ENTER:
            case KeyEvent.KEYCODE_ENTER: key = 13; break;
            case KeyEvent.KEYCODE_SPACE: key = 32; break;
            case KeyEvent.KEYCODE_DPAD_UP: key = 63232; break;
            case KeyEvent.KEYCODE_DPAD_DOWN: key = 63233; break;
            case KeyEvent.KEYCODE_DPAD_LEFT: key = 63234; break;
            case KeyEvent.KEYCODE_DPAD_RIGHT: key = 63235; break;
            default: return super.dispatchKeyEvent(e);
        }
        if (editor.hasFocus() && key != 9 && key != 27) return super.dispatchKeyEvent(e);
        int mods = (e.isMetaPressed() ? 1 : 0) | (e.isShiftPressed() ? 2 : 0)
                | (e.isAltPressed() ? 4 : 0) | (e.isCtrlPressed() ? 8 : 0)
                | (e.getRepeatCount() > 0 ? 16 : 0);
        if (key == 9 && e.getAction() == KeyEvent.ACTION_DOWN) {
            navigate(mods, e.getEventTime() * 1000000L);
            return true;
        }
        send(e.getAction() == KeyEvent.ACTION_UP ? 18 : 7, mods, key, code, e.getEventTime() * 1000000L, null);
        return true;
    }
    private int dp(float px) { return Math.round(16 * px / density); }

    private void send(int kind, int mods, int a, int b, long ns, byte[] bytes) {
        Handler owner = worker;
        if (owner == null) return;
        if (owner.getLooper().isCurrentThread()) dispatch(owner, kind, mods, a, b, ns, bytes);
        else owner.post(() -> dispatch(owner, kind, mods, a, b, ns, bytes));
    }

    private int dispatch(Handler owner, int kind, int mods, int a, int b, long ns, byte[] bytes) {
        int flags = event(token, kind, mods, a, b, ns, bytes, null, reduced);
        if ((flags & SNAPSHOT) != 0) snapshot();
        reportBack(owner, flags);
        if (kind == DOWN) {
            dragging = (flags & DRAGGING) != 0;
            scrubbing = (flags & CAPTURE) != 0;
        }
        if ((flags & FRAME) != 0) post(() -> {
            if (worker == owner) requestFrame();
        });
        return flags;
    }

    private void reportBack(Handler owner, int flags) {
        int enabled = flags & (BACK | PREVIEW);
        if (enabled != requestedBack) {
            requestedBack = enabled;
            main.post(() -> {
                if (worker != owner) return;
                backMode = enabled;
                updateBack();
            });
        }
    }

    /**
     * Queue a callback on the app thread, even without a Surface. Call from
     * any thread. A detached View rejects new work.
     */
    public boolean postEvent(int code, byte[] data) {
        Handler owner = worker;
        if (owner == null) return false;
        long ns = System.nanoTime();
        byte[] copy = data == null ? null : data.clone();
        return owner.post(() -> {
            if (worker == owner && token != 0) dispatch(owner, 265, 0, code, 0, ns, copy);
        });
    }

    /** Request a single display tick on the UI thread. */
    public void requestFrame() {
        pending = true;
        if (!visible || !ready || scheduled || inFlight) return;
        scheduled = true;
        clock.postFrameCallback(frame);
    }

    private void stopFrames() {
        clock.removeFrameCallback(frame);
        scheduled = false;
        stopTouch();
    }

    private final Choreographer.FrameCallback frame = this::drawFrame;

    private int tick(long ns, boolean[] live) {
        try {
            return event(token, TICK, 0, 0, 0, ns, null, live, reduced);
        } finally {
            finishGpuWork(live);
        }
    }

    private void drawFrame(long ns) {
        flushMove();
        scheduled = pending = false;
        inFlight = true;
        boolean afterTab = changingFocus;
        boolean[] live = surfaceLive;
        Handler owner = worker;
        owner.post(() -> {
            if (visible && ready) advanceFling(owner, ns);
            boolean moving = !fling.isFinished();
            int flags = visible && ready && configured ? tick(ns, live) : 0;
            if ((flags & SNAPSHOT) != 0) snapshot();
            if (visible && ready) reportBack(owner, flags);
            byte[] tree = reader.enabled && visible && ready ? readerState(token) : null;
            byte[] state = (flags & 2) != 0 ? editorState(token) : null;
            android.graphics.Typeface font = state == null ? null : typeface(token, state[68] & 255);
            post(() -> {
                if (worker != owner) return;
                if (visible && ready && surfaceLive == live) {
                    editor.sync(state, density, font);
                    if (afterTab) resumeKeys();
                    if (tree != null) reader.update(tree, density);
                }
                inFlight = false;
                if (pending || (flags & FRAME) != 0 || moving) requestFrame();
            });
        });
    }

    private VelocityTracker velocity;

    private float x, y;
    private boolean scrolling, scrubbing;
    private int flingX, flingY;

    private void stopTouch() {
        if (latestMove != null) {
            latestMove.recycle();
            latestMove = null;
        }
        long ns = System.nanoTime();
        if (worker != null) worker.post(() -> cancelTouch(ns));
    }

    private void cancelTouch(long ns) {
        if (!fling.isFinished()) {
            fling.forceFinished(true);
            send(SCROLL, PRECISE | CANCELLED << 19, 0, 0, ns, null);
        }
        if (velocity != null) {
            if (scrolling) send(SCROLL, PRECISE | CANCELLED << 16, 0, 0, ns, null);
            else send(BLUR, 0, 0, 0, ns, null);
            velocity.recycle();
            velocity = null;
        }
        span = 0;
        dragging = scrolling = scrubbing = false;
    }

    private void advanceFling(Handler owner, long ns) {
        if (fling.isFinished()) return;
        fling.computeScrollOffset();
        int nextX = fling.getCurrX(), nextY = fling.getCurrY();
        if (!fling.isFinished() && nextX == flingX && nextY == flingY) return;
        int phase = fling.isFinished() ? ENDED : CHANGED;
        int flags = dispatch(owner, SCROLL, PRECISE | phase << 19,
                dp(nextX - flingX), dp(nextY - flingY), ns, null);
        // No paint requested for a nonzero delta: the list hit its limit.
        if (phase == CHANGED && (flags & FRAME) == 0) {
            fling.forceFinished(true);
            send(SCROLL, PRECISE | ENDED << 19, 0, 0, ns, null);
        }
        flingX = nextX;
        flingY = nextY;
    }

    // Keep the samples for VelocityTracker, but deliver a single displacement
    // to Blood per refresh. A terminal event must never pass a pending move.
    private MotionEvent latestMove;

    private void flushMove() {
        if (latestMove == null) return;
        MotionEvent move = latestMove;
        latestMove = null;
        postTouch(move);
    }

    @Override public boolean onTouchEvent(MotionEvent e) {
        if (!ready) return false;
        if (e.getActionMasked() == MotionEvent.ACTION_MOVE && e.getPointerCount() == 1) {
            if (latestMove != null) {
                for (int i = 0; i < e.getHistorySize(); i++) {
                    latestMove.addBatch(e.getHistoricalEventTime(i), e.getHistoricalX(i),
                            e.getHistoricalY(i), e.getHistoricalPressure(i), e.getHistoricalSize(i), e.getMetaState());
                }
                latestMove.addBatch(e.getEventTime(), e.getX(), e.getY(), e.getPressure(), e.getSize(), e.getMetaState());
                return true;
            }
            latestMove = MotionEvent.obtain(e);
            requestFrame();
            return true;
        }
        flushMove();
        postTouch(MotionEvent.obtain(e));
        requestFrame();
        return true;
    }

    private void postTouch(MotionEvent copy) {
        Handler owner = worker;
        editor.afterTyping(() -> {
            if (worker != owner || !ready) {
                copy.recycle();
                return;
            }
            owner.post(() -> {
                handleTouch(copy);
                copy.recycle();
            });
        });
    }

    private float span;
    private int centerX, centerY;
    private void pinch(MotionEvent e, long ns) {
        int action = e.getActionMasked();
        if (e.getPointerCount() != 2 || action == MotionEvent.ACTION_POINTER_UP ||
                action == MotionEvent.ACTION_CANCEL) {
            span = 0;
            return;
        }
        float dx = e.getX(1) - e.getX(0);
        float dy = e.getY(1) - e.getY(0);
        float next = (float)Math.hypot(dx, dy);
        float ratio = span > 0 && next > 0 ? next / span : 1;
        int cx = dp(e.getX(0) + dx / 2);
        int cy = dp(e.getY(0) + dy / 2);
        byte[] pan = null;
        if (action == MotionEvent.ACTION_MOVE && span > 0) {
            pan = ByteBuffer.allocate(8).order(ByteOrder.LITTLE_ENDIAN)
                    .putInt(cx - centerX).putInt(cy - centerY).array();
        }
        span = next;
        centerX = cx;
        centerY = cy;
        send(PINCH, Float.floatToIntBits(ratio), cx, cy, ns, pan);
    }

    private void moveTouch(MotionEvent e, long ns) {
        float dx = e.getX() - x, dy = e.getY() - y;
        if (!scrolling && !scrubbing) {
            if (Math.hypot(dx, dy) <= config.getScaledTouchSlop()) return;
            scrubbing = dragging && Math.abs(dx) >= Math.abs(dy);
            if (dragging && !scrubbing) send(BLUR, 0, 0, 0, ns, null);
        }
        if (scrubbing) {
            send(MOVE, 0, dp(e.getX()), dp(e.getY()), ns, null);
        } else {
            send(SCROLL, PRECISE | (scrolling ? CHANGED : BEGAN) << 16,
                    dp(e.getX()) - dp(x), dp(e.getY()) - dp(y), ns, null);
            scrolling = true;
            x = e.getX();
            y = e.getY();
        }
    }

    private void handleTouch(MotionEvent e) {
        long ns = e.getEventTime() * 1000000L;
        int action = e.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            cancelTouch(ns);
            x = e.getX();
            y = e.getY();
            velocity = VelocityTracker.obtain();
            send(DOWN, 0, dp(x), dp(y), ns, null);
        }
        if (action == MotionEvent.ACTION_POINTER_DOWN) cancelTouch(ns);
        if (e.getPointerCount() > 1) {
            pinch(e, ns);
            return;
        }
        if (velocity == null) return;
        velocity.addMovement(e);
        if (action == MotionEvent.ACTION_CANCEL) cancelTouch(ns);
        else if (action == MotionEvent.ACTION_MOVE) moveTouch(e, ns);
        else if (action == MotionEvent.ACTION_UP) {
            // A quick swipe may arrive as just DOWN and UP.
            if (!scrubbing && (e.getX() != x || e.getY() != y)) moveTouch(e, ns);
            if (scrolling) {
                send(SCROLL, PRECISE | ENDED << 16, 0, 0, ns, null);
                velocity.computeCurrentVelocity(1000, config.getScaledMaximumFlingVelocity());
                int vx = (int)velocity.getXVelocity(), vy = (int)velocity.getYVelocity();
                if (Math.hypot(vx, vy) >= config.getScaledMinimumFlingVelocity()) {
                    flingX = flingY = 0;
                    fling.fling(0, 0, vx, vy, Integer.MIN_VALUE, Integer.MAX_VALUE, Integer.MIN_VALUE, Integer.MAX_VALUE);
                    send(SCROLL, PRECISE | BEGAN << 19, 0, 0, ns, null);
                    post(this::requestFrame);
                }
            } else send(UP, 0, dp(e.getX()), dp(e.getY()), ns, null);
            velocity.recycle();
            velocity = null;
        }
    }

    @Override public boolean onHoverEvent(MotionEvent e) {
        boolean exit = e.getActionMasked() == MotionEvent.ACTION_HOVER_EXIT;
        send(MOVE, 0, exit ? -16 : dp(e.getX()), exit ? -16 : dp(e.getY()), e.getEventTime() * 1000000L, null);
        return true;
    }

    @Override public boolean onGenericMotionEvent(MotionEvent e) {
        if (e.getActionMasked() != MotionEvent.ACTION_SCROLL) return super.onGenericMotionEvent(e);
        long ns = e.getEventTime() * 1000000L;
        send(MOVE, 0, dp(e.getX()), dp(e.getY()), ns, null);
        send(SCROLL, 0, dp(-e.getAxisValue(MotionEvent.AXIS_HSCROLL) * config.getScaledHorizontalScrollFactor()),
                dp(e.getAxisValue(MotionEvent.AXIS_VSCROLL) * config.getScaledVerticalScrollFactor()), ns, null);
        return true;
    }
}
