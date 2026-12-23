package org.bloodlang.ui;

import android.content.Context;
import android.graphics.Insets;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Parcelable;
import android.view.Choreographer;
import android.view.DisplayCutout;
import android.view.MotionEvent;
import android.view.ScaleGestureDetector;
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

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.List;
import java.util.concurrent.FutureTask;

/** Load the application's Blood library before constructing this view. */
public final class BloodView extends FrameLayout implements SurfaceHolder.Callback {
    private static native long open(byte[] state);
    private static native void close(long token);
    private static native boolean window(long token, Surface surface, int w, int h, float scale);
    private static native int event(long token, int kind, int mods, int a, int b, long ns, byte[] text);
    private static native byte[] save(long token);

    private static final int TICK = 1, RESIZE = 2, MOVE = 3, DOWN = 4, UP = 5, SCROLL = 6;
    private static final int BLUR = 12, FOCUS = 13;
    private static final int EDGES = 257, PINCH = 259;
    private static final int FRAME = 1, DRAGGING = 16;
    private static final int BEGAN = 2, CHANGED = 3, ENDED = 5, CANCELLED = 6;
    private static final int PRECISE = 1 << 22;
    private final Choreographer clock = Choreographer.getInstance();
    private final ViewConfiguration config;
    private final ScaleGestureDetector scale;
    private final OverScroller fling;
    private Handler worker;
    private byte[] restored;
    private volatile float density;
    private volatile boolean visible, ready;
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
        scale = new ScaleGestureDetector(context, new ScaleGestureDetector.SimpleOnScaleGestureListener() {
            @Override public boolean onScale(ScaleGestureDetector detector) {
                send(PINCH, Float.floatToIntBits(detector.getScaleFactor()),
                        dp(detector.getFocusX()), dp(detector.getFocusY()), detector.getEventTime() * 1000000L, null);
                return true;
            }
        });
        scale.setQuickScaleEnabled(false);
        SurfaceView canvas = new SurfaceView(context);
        canvas.getHolder().addCallback(this);
        addView(canvas, LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT);
        setFocusableInTouchMode(true);
        if (Build.VERSION.SDK_INT >= 30) observeAnimations();
    }

    private void observeAnimations() {
        setWindowInsetsAnimationCallback(new WindowInsetsAnimation.Callback(
                WindowInsetsAnimation.Callback.DISPATCH_MODE_CONTINUE_ON_SUBTREE) {
            @Override public void onPrepare(WindowInsetsAnimation animation) {
                animations++;
            }
            @Override public WindowInsets onProgress(WindowInsets current, List<WindowInsetsAnimation> running) {
                updateEdges(current);
                return current;
            }
            @Override public void onEnd(WindowInsetsAnimation animation) {
                if (--animations == 0) updateEdges(getRootWindowInsets());
            }
        });
    }

    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        HandlerThread thread = new HandlerThread("BloodView");
        thread.start();
        worker = new Handler(thread.getLooper());
        applyIcons();
        requestApplyInsets();
    }

    @Override public void surfaceCreated(SurfaceHolder holder) {}

    @Override public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {
        density = getResources().getDisplayMetrics().density;
        float d = density;
        Surface surface = holder.getSurface();
        byte[] state = restored;
        Handler owner = worker;
        ready = true;
        owner.post(() -> {
            cancelTouch(System.nanoTime());
            if (token == 0) token = open(state);
            configured = window(token, surface, w, h, d);
            if (!configured) {
                post(() -> { if (worker == owner) ready = false; });
                return;
            }
            event(token, RESIZE, 0, Math.round(16 * w / d), Math.round(16 * h / d), System.nanoTime(), null);
        });
        edges = null;
        updateEdges(getRootWindowInsets());
        requestFrame();
    }

    // Android requires the renderer to stop using the Surface before returning.
    @Override public void surfaceDestroyed(SurfaceHolder holder) {
        ready = false;
        stopFrames();
        barrier(() -> {
            window(token, null, 0, 0, 0);
            configured = false;
        });
    }

    private void barrier(Runnable action) {
        FutureTask<Void> task = new FutureTask<>(action, null);
        worker.post(task);
        try {
            task.get();
        } catch (Exception error) {
            throw new IllegalStateException(error);
        }
    }

    @Override protected Parcelable onSaveInstanceState() {
        if (worker != null) barrier(() -> { if (token != 0) restored = save(token); });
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
        stopFrames();
        barrier(() -> {
            if (token != 0) {
                restored = save(token);
                close(token);
                token = 0;
            }
        });
        worker.getLooper().quitSafely();
        worker = null;
        ready = visible = inFlight = false;
        super.onDetachedFromWindow();
    }

    @Override public void onVisibilityAggregated(boolean shown) {
        super.onVisibilityAggregated(shown);
        visible = shown;
        if (shown) requestFrame();
        else stopFrames();
    }

    @Override public void onWindowFocusChanged(boolean focused) {
        super.onWindowFocusChanged(focused);
        if (focused) applyIcons();
        else stopTouch();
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

    private void updateEdges(WindowInsets current) {
        if (!ready || current == null || current.equals(edges)) return;
        edges = current;
        ByteBuffer data = ByteBuffer.allocate(64).order(ByteOrder.LITTLE_ENDIAN);
        if (Build.VERSION.SDK_INT >= 30) putEdges(data, current);
        else putLegacyEdges(data, current);
        send(EDGES, 0, 0, 0, System.nanoTime(), data.array());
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

    private int dp(float px) { return Math.round(16 * px / density); }

    private void send(int kind, int mods, int a, int b, long ns, byte[] bytes) {
        Handler owner = worker;
        if (owner == null) return;
        if (owner.getLooper().isCurrentThread()) dispatch(owner, kind, mods, a, b, ns, bytes);
        else owner.post(() -> dispatch(owner, kind, mods, a, b, ns, bytes));
    }

    private void dispatch(Handler owner, int kind, int mods, int a, int b, long ns, byte[] bytes) {
        int flags = event(token, kind, mods, a, b, ns, bytes);
        if (kind == DOWN) dragging = (flags & DRAGGING) != 0;
        if ((flags & FRAME) != 0) post(() -> {
            if (worker == owner) requestFrame();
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

    private void drawFrame(long ns) {
        scheduled = pending = false;
        inFlight = true;
        Handler owner = worker;
        owner.post(() -> {
            if (visible && ready) advanceFling(ns);
            boolean moving = !fling.isFinished();
            int flags = visible && ready && configured ? event(token, TICK, 0, 0, 0, ns, null) : 0;
            post(() -> {
                if (worker != owner) return;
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
        dragging = scrolling = scrubbing = false;
    }

    private void advanceFling(long ns) {
        if (fling.isFinished()) return;
        fling.computeScrollOffset();
        int nextX = fling.getCurrX(), nextY = fling.getCurrY();
        int phase = fling.isFinished() ? ENDED : CHANGED;
        send(SCROLL, PRECISE | phase << 19, dp(nextX - flingX), dp(nextY - flingY), ns, null);
        flingX = nextX;
        flingY = nextY;
    }

    @Override public boolean onTouchEvent(MotionEvent e) {
        if (!ready) return false;
        MotionEvent copy = MotionEvent.obtain(e);
        worker.post(() -> {
            handleTouch(copy);
            copy.recycle();
        });
        return true;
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
        scale.onTouchEvent(e);
        if (velocity == null) return;
        velocity.addMovement(e);
        if (action == MotionEvent.ACTION_CANCEL) cancelTouch(ns);
        else if (action == MotionEvent.ACTION_POINTER_DOWN) {
            cancelTouch(ns);
        } else if (action == MotionEvent.ACTION_MOVE) {
            float dx = e.getX() - x, dy = e.getY() - y;
            if (!scrolling && !scrubbing) {
                if (Math.hypot(dx, dy) <= config.getScaledTouchSlop()) return;
                scrubbing = dragging && Math.abs(dx) >= Math.abs(dy);
                if (dragging && !scrubbing) send(BLUR, 0, 0, 0, ns, null);
            }
            if (scrubbing) {
                send(MOVE, 0, dp(e.getX()), dp(e.getY()), ns, null);
            } else {
                send(SCROLL, PRECISE | (scrolling ? CHANGED : BEGAN) << 16, dp(dx), dp(dy), ns, null);
                scrolling = true;
                x = e.getX();
                y = e.getY();
            }
        } else if (action == MotionEvent.ACTION_UP) {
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
