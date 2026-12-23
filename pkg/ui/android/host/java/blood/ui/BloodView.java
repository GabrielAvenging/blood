package blood.ui;

import android.content.Context;
import android.os.Build;
import android.graphics.Rect;
import android.graphics.Region;
import android.os.Bundle;
import android.os.Parcelable;
import android.provider.Settings;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.*;
import android.view.accessibility.*;
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.OverScroller;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.HashMap;
import java.util.List;

/**
 * A Blood surface as an ordinary view, for any activity, dialog or overlay window.
 *
 * <p>Blood lays out and paints. Android keeps what only it can do: a real {@link EditText} over the
 * focused field (suggestions, composition, selection handles, clipboard), a virtual accessibility
 * tree built from Blood's own nodes, fling, and saved state. The app library must be loaded with
 * {@link System#loadLibrary} before the first instance is created.
 */
public class BloodView extends FrameLayout implements SurfaceHolder.Callback, Choreographer.FrameCallback {
    /** Wire events, see AndroidApp.h. */
    static final int TICK = 1, RESIZE = 2, MOVE = 3, DOWN = 4, UP = 5, SCROLL = 6, KEY = 7, BLUR = 12, FOCUS = 13,
            PREEDIT = 15, COMMIT = 16, A11Y_ACTION = 17, DRAG_START = 20;
    private static final int KEY_ENTER = 13, KEY_ESCAPE = 27;
    private static final long WANTS_FRAME = 1, HANDLED = 8, GRABBED = 16,
            RETRY = 1L << 32, NODES = 1L << 33, TRAPPED = 1L << 34, LOST = 1L << 35, SPEECH = 1L << 36;
    private static final long LIGHT_BACKGROUND = 32, DARK_BACKGROUND = 64;
    private static final int ROLE_HEADING = 5, ROLE_TEXT_FIELD = 8, ROLE_SWITCH = 9;
    private static final int CHECKED = 1, SELECTED = 4, DISABLED = 8;
    private static final int NODE_BYTES = 64;

    private static final class Node {
        long id;
        int virtualId, parent, role, flags, actions, offset, limit;
        final Rect bounds = new Rect();
        String label, value;
    }

    private final SurfaceView surface;
    private final float density;
    private final int slop, minFling, maxFling;
    private final OverScroller fling;
    private final AccessibilityManager accessibility;
    private final AccessibilityManager.AccessibilityStateChangeListener stateListener = enabled -> {
        // A service may attach while Blood is idle. Request a fresh layout before its first query.
        if (enabled) resize();
    };
    private final HashMap<Long, Integer> virtualIds = new HashMap<>();
    private LinkedHashMap<Integer, Node> nodes = new LinkedHashMap<>();
    private long ptr;
    private byte[] restored;
    private boolean ready, framePosted, stopped;
    private int width, height, pointer = -1, gesture, flingY, a11yFocus = View.NO_ID, a11yHover = View.NO_ID;
    private float downX, downY, lastY;
    private VelocityTracker velocity;

    public BloodView(Context context) {
        super(context);
        density = getResources().getDisplayMetrics().density;
        ViewConfiguration vc = ViewConfiguration.get(context);
        slop = vc.getScaledTouchSlop();
        minFling = vc.getScaledMinimumFlingVelocity();
        maxFling = vc.getScaledMaximumFlingVelocity();
        fling = new OverScroller(context);
        accessibility = context.getSystemService(AccessibilityManager.class);
        surface = new SurfaceView(context);
        // The surface owns virtual nodes; the parent owns real editors.
        surface.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        surface.setAccessibilityDelegate(new AccessibilityDelegate() {
            private final Tree tree = new Tree();
            @Override public AccessibilityNodeProvider getAccessibilityNodeProvider(View host) { return tree; }
        });
        surface.getHolder().addCallback(this);
        addView(surface, new LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT));
        if (Build.VERSION.SDK_INT >= 30) watchInsets();
    }

    private WindowInsets insets;
    private int animations;

    private void watchInsets() {
        setWindowInsetsAnimationCallback(new WindowInsetsAnimation.Callback(
                WindowInsetsAnimation.Callback.DISPATCH_MODE_CONTINUE_ON_SUBTREE) {
            @Override public void onPrepare(WindowInsetsAnimation a) { animations++; }
            @Override public WindowInsets onProgress(WindowInsets i, List<WindowInsetsAnimation> running) {
                applyInsets(i);
                return i;
            }
            @Override public void onEnd(WindowInsetsAnimation a) {
                if (--animations == 0 && getRootWindowInsets() != null) {
                    insets = null;
                    applyInsets(getRootWindowInsets());
                }
            }
        });
    }

    @Override public WindowInsets onApplyWindowInsets(WindowInsets i) {
        // The platform delivers final bounds before the first animation frame.
        if (animations == 0) applyInsets(i);
        return i;
    }

    private void applyInsets(WindowInsets i) {
        if (i.equals(insets)) return;
        insets = i;
        if (ready) resize();
    }

    private void publishInsets() {
        WindowInsets i = insets;
        if (i == null) return;
        float font = getResources().getConfiguration().fontScale;
        if (Build.VERSION.SDK_INT >= 30) {
            android.graphics.Insets bars = i.getInsets(WindowInsets.Type.systemBars());
            android.graphics.Insets cut = i.getInsets(WindowInsets.Type.displayCutout());
            android.graphics.Insets ime = i.getInsets(WindowInsets.Type.ime());
            nInsets(ptr, bars.left, bars.top, bars.right, bars.bottom, cut.left, cut.top, cut.right,
                    cut.bottom, ime.left, ime.top, ime.right, ime.bottom, font);
        } else {
            DisplayCutout c = i.getDisplayCutout();
            int bottom = i.getSystemWindowInsetBottom(), nav = Math.min(bottom, i.getStableInsetBottom());
            nInsets(ptr, i.getSystemWindowInsetLeft(), i.getSystemWindowInsetTop(), i.getSystemWindowInsetRight(), nav,
                    c == null ? 0 : c.getSafeInsetLeft(), c == null ? 0 : c.getSafeInsetTop(),
                    c == null ? 0 : c.getSafeInsetRight(), c == null ? 0 : c.getSafeInsetBottom(),
                    0, 0, 0, bottom > nav ? bottom : 0, font);
        }
    }

    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        accessibility.addAccessibilityStateChangeListener(stateListener);
    }

    @Override protected void onDetachedFromWindow() {
        accessibility.removeAccessibilityStateChangeListener(stateListener);
        super.onDetachedFromWindow();
    }

    /** Offers Back to the app as Escape. Returns whether the app used it. */
    public final boolean onBack() { return (send(KEY, 0, KEY_ESCAPE, 0, null) & HANDLED) != 0; }

    /** Stops frames while the activity is not visible. */
    public final void setStopped(boolean stop) {
        if (stop && pending != null) flushEdit();
        stopped = stop;
        if (stop) unpost(); else if (ready) resize();
    }

    /** Frees the Blood surface. The view cannot be used again. */
    public final void close() {
        unpost();
        ready = false;
        if (ptr != 0) nClose(ptr);
        ptr = 0;
    }

    // Surface.

    @Override public void surfaceCreated(SurfaceHolder holder) { }

    @Override public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {
        if (ptr == 0) ptr = nOpen(restored);
        if (ptr == 0) return;
        width = w;
        height = h;
        ready = nSurface(ptr, holder.getSurface(), w, h, density);
        if (!ready) return;
        resize();
    }

    @Override public void surfaceDestroyed(SurfaceHolder holder) {
        if (pending != null) flushEdit();
        ready = false;
        unpost();
        if (ptr != 0) nSurface(ptr, null, 0, 0, 0);
    }

    @Override protected void onConfigurationChanged(android.content.res.Configuration config) {
        super.onConfigurationChanged(config);
        if (ready) resize();
    }

    private void resize() { publishInsets(); send(RESIZE, 0, fixed(width), fixed(height), null); }

    private int fixed(float px) { return Math.round(px / density * 16); }

    // Each Blood event can present a frame. Rendering every character blocks
    // input dispatch until Android starts dropping queued keys as stale.
    private Field pending;
    private final Runnable deliverEdit = this::flushEdit;
    private final Runnable quietEdit = this::flushEdit;

    private void flushEdit() {
        removeCallbacks(quietEdit);
        removeCallbacks(deliverEdit);
        Field f = pending;
        pending = null;
        Editable s = f.getText();
        boolean composing = BaseInputConnection.getComposingSpanStart(s) >= 0;
        send(composing ? PREEDIT : COMMIT, 0, f.getSelectionStart(), f.getSelectionEnd(), s.toString().getBytes(StandardCharsets.UTF_8));
        if (!fling.isFinished()) postFrame();
    }

    private long send(int kind, int mods, int a, int b, byte[] data) { return send(kind, mods, a, b, System.nanoTime(), data); }

    private long send(int kind, int mods, int a, int b, long now, byte[] data) {
        if (!ready) return 0;
        if (pending != null) flushEdit();
        boolean calm = Settings.Global.getFloat(getContext().getContentResolver(), Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f;
        for (Field f : fields.values()) f.placed = false;
        long r = nEvent(ptr, kind, mods, a, b, now, calm, accessibility.isEnabled(), data);
        if ((r & TRAPPED) != 0) { ready = false; return 0; }
        if ((r & LOST) != 0) {
            nSurface(ptr, null, 0, 0, 0);
            ready = nSurface(ptr, surface.getHolder().getSurface(), width, height, density);
            r |= RETRY;
        }
        if ((r & (LIGHT_BACKGROUND | DARK_BACKGROUND)) != 0) systemBars((r & LIGHT_BACKGROUND) != 0);
        retry = (r & RETRY) != 0;
        if ((r & (WANTS_FRAME | RETRY)) != 0) postFrame();
        fields.values().removeIf(f -> {
            if (!f.placed) removeView(f);
            return !f.placed;
        });
        if ((r & NODES) != 0) readNodes(nNodes(ptr));
        if ((r & SPEECH) != 0 && accessibility.isEnabled()) {
            announceForAccessibility(new String(nSpeech(ptr), StandardCharsets.UTF_8));
        }
        return r;
    }

    // Android calls dark icons on a light background "light bars".
    @SuppressWarnings("deprecation")
    private void systemBars(boolean light) {
        if (android.os.Build.VERSION.SDK_INT >= 30) {
            WindowInsetsController c = getWindowInsetsController();
            if (c == null) return;
            int mask = WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS | WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
            if ((c.getSystemBarsAppearance() & mask) != (light ? mask : 0)) c.setSystemBarsAppearance(light ? mask : 0, mask);
        } else {
            View root = getRootView();
            int mask = SYSTEM_UI_FLAG_LIGHT_STATUS_BAR | SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR;
            int flags = root.getSystemUiVisibility();
            root.setSystemUiVisibility(light ? flags | mask : flags & ~mask);
        }
    }

    // Frames. Nothing is posted while nothing moves.

    private boolean retry;

    private void postFrame() {
        if (framePosted || stopped || !ready) return;
        framePosted = true;
        Choreographer.getInstance().postFrameCallback(this);
    }

    private void unpost() {
        framePosted = false;
        Choreographer.getInstance().removeFrameCallback(this);
    }

    @Override public void doFrame(long now) {
        framePosted = false;
        if (pending != null) return; // Delivering the edit resumes frame requests.
        if (fling.computeScrollOffset()) {
            int dy = fling.getCurrY() - flingY;
            flingY = fling.getCurrY();
            if (dy != 0) send(SCROLL, 0, 0, fixed(dy), now, null);
            postFrame();
        } else if (retry) {
            resize();
        } else {
            send(TICK, 0, fixed(width), fixed(height), now, null);
        }
    }

    // Touch.

    @Override public boolean onTouchEvent(MotionEvent e) {
        int action = e.getActionMasked();
        if (action == MotionEvent.ACTION_DOWN) {
            pointer = e.getPointerId(0);
            downX = e.getX();
            downY = lastY = e.getY();
            gesture = fling.isFinished() ? DOWN : SCROLL;
            fling.forceFinished(true);
            velocity = VelocityTracker.obtain();
            velocity.addMovement(e);
            if (gesture == DOWN) send(DOWN, 0, fixed(downX), fixed(downY), null);
            return true;
        }
        if (pointer < 0) return true;
        int i = e.findPointerIndex(pointer);
        if (action == MotionEvent.ACTION_MOVE && i >= 0) {
            velocity.addMovement(e);
            float x = e.getX(i), y = e.getY(i);
            if (gesture == DOWN && Math.hypot(x - downX, y - downY) > slop) {
                getParent().requestDisallowInterceptTouchEvent(true);
                gesture = (send(DRAG_START, 0, fixed(x), fixed(y), null) & GRABBED) != 0 ? MOVE : SCROLL;
            } else if (gesture == MOVE) send(MOVE, 0, fixed(x), fixed(y), null);
            if (gesture == SCROLL && y != lastY) send(SCROLL, 0, 0, fixed(y - lastY), null);
            lastY = y;
            return true;
        }
        if (action == MotionEvent.ACTION_CANCEL) {
            send(BLUR, 0, fixed(downX), fixed(downY), null);
        } else if (action == MotionEvent.ACTION_UP || (action == MotionEvent.ACTION_POINTER_UP && i == e.getActionIndex())) {
            if (gesture == SCROLL) {
                velocity.computeCurrentVelocity(1000, maxFling);
                int v = (int) velocity.getYVelocity(pointer);
                if (Math.abs(v) > minFling) {
                    flingY = 0;
                    fling.fling(0, 0, 0, v, 0, 0, Integer.MIN_VALUE, Integer.MAX_VALUE);
                    postFrame();
                }
            } else if (i >= 0) send(UP, 0, fixed(e.getX(i)), fixed(e.getY(i)), null);
        } else return true;
        pointer = -1;
        velocity.recycle();
        velocity = null;
        return true;
    }

    private final HashMap<Long, Field> fields = new HashMap<>();

    private float sp(float size) {
        return android.util.TypedValue.applyDimension(android.util.TypedValue.COMPLEX_UNIT_SP,
                size, getResources().getDisplayMetrics()) / density;
    }

    // Some IMEs report the same press as an action and a synthetic Enter,
    // even after the first callback has transferred focus to another field.
    private long lastEnter;
    private boolean lastWasKey;

    // Keep the same native layout, typeface and baseline on both sides of a focus change.
    private final class Field extends EditText implements TextWatcher {
        boolean placed, active, updating, message, returnSends;
        byte[] metrics, style;

        Field() {
            super(BloodView.this.getContext());
            setIncludeFontPadding(false);
            setGravity(android.view.Gravity.TOP | android.view.Gravity.START);
            setFocusableInTouchMode(true);
            setSaveEnabled(false);
            addTextChangedListener(this);
            setOnEditorActionListener((v, action, event) -> {
                if (message) return false;
                if (!active || (event != null && (event.getAction() != KeyEvent.ACTION_DOWN || event.getRepeatCount() != 0)))
                    return true;
                long now = android.os.SystemClock.uptimeMillis();
                boolean key = event != null;
                if (key != lastWasKey && now - lastEnter < ViewConfiguration.getTapTimeout()) {
                    lastEnter = 0;
                    return true;
                }
                lastEnter = now;
                lastWasKey = key;
                send(KEY, 0, KEY_ENTER, 0, null);
                return true;
            });
            setOnKeyListener((v, code, e) -> {
                if (!message || (code != KeyEvent.KEYCODE_ENTER && code != KeyEvent.KEYCODE_NUMPAD_ENTER)
                        || (e.getFlags() & KeyEvent.FLAG_SOFT_KEYBOARD) != 0) return false;
                if (e.getAction() == KeyEvent.ACTION_DOWN && e.getRepeatCount() == 0) {
                    if (!e.isShiftPressed() && (returnSends || e.isCtrlPressed() || e.isMetaPressed()))
                        send(KEY, 0, KEY_ENTER, 0, null);
                    else getText().replace(Math.min(getSelectionStart(), getSelectionEnd()),
                            Math.max(getSelectionStart(), getSelectionEnd()), "\n");
                }
                return true;
            });
        }

        // The first tap must reach Blood's focus routing, including for TalkBack.
        @Override public boolean onTouchEvent(MotionEvent e) {
            return active && super.onTouchEvent(e);
        }

        @Override public boolean performClick() {
            if (!active) {
                int x = fixed(getX() + getWidth() / 2f), y = fixed(getY() + getHeight() / 2f);
                send(DOWN, 0, x, y, null);
                send(UP, 0, x, y, null);
                return true;
            }
            return super.performClick();
        }

        @Override public void beforeTextChanged(CharSequence s, int a, int b, int c) { }
        @Override public void onTextChanged(CharSequence s, int a, int b, int c) { }
        @Override protected void onSelectionChanged(int start, int end) {
            super.onSelectionChanged(start, end);
            if (message && active && !updating && start >= 0 && end >= 0) afterTextChanged(getText());
        }

        @Override public void afterTextChanged(Editable s) {
            if (updating || !active) return;
            if (pending == null) postDelayed(deliverEdit, 500);
            else removeCallbacks(quietEdit);
            pending = this;
            // Keep native typing immediate; let a key burst drain before
            // remeasuring the draft and presenting another app frame.
            postDelayed(quietEdit, 60);
        }

        void value(String text, String label) {
            updating = true;
            if (!text.contentEquals(getText())) {
                setText(text);
                setSelection(length());
            }
            if (!android.text.TextUtils.equals(label, getHint())) setHint(label);
            updating = false;
        }

        void configureInput(int type) {
            message = (type & InputType.TYPE_TEXT_FLAG_MULTI_LINE) != 0;
            int flags = EditorInfo.IME_FLAG_NO_EXTRACT_UI | EditorInfo.IME_FLAG_NO_FULLSCREEN;
            if ((type & InputType.TYPE_MASK_VARIATION) == InputType.TYPE_TEXT_VARIATION_PASSWORD)
                flags |= EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING;
            setImeOptions(flags);
            if (getInputType() != type) {
                setSingleLine(!message);
                setInputType(type);
                setMaxLines(message ? 6 : 1);
            }
        }

        void configure(ByteBuffer m, ByteBuffer s) {
            configureInput(s.getInt(0));
            returnSends = s.getInt(4) != 0;
            android.graphics.Typeface base = s.getInt(32) != 0
                    ? android.graphics.Typeface.MONOSPACE : android.graphics.Typeface.DEFAULT;
            setTypeface(android.graphics.Typeface.create(base, s.getInt(8), false));
            setTextSize(android.util.TypedValue.COMPLEX_UNIT_PX, m.getFloat(4));
            setLineHeight(Math.max(1, Math.round(m.getFloat(8))));
            setLetterSpacing(m.getFloat(12));
            setTextColor(s.getInt(12));
            setHintTextColor(s.getInt(16));
            android.graphics.drawable.GradientDrawable bg = new android.graphics.drawable.GradientDrawable();
            bg.setColor(s.getInt(20));
            bg.setCornerRadius(m.getFloat(32));
            setBackground(bg);
            setPadding(Math.round(m.getFloat(16)), Math.round(m.getFloat(20)),
                    Math.round(m.getFloat(24)), Math.round(m.getFloat(28)));
            if (Build.VERSION.SDK_INT >= 29 && getTextCursorDrawable() != null) {
                android.graphics.drawable.Drawable cursor = getTextCursorDrawable().mutate();
                cursor.setTint(s.getInt(24));
                setTextCursorDrawable(cursor);
            }
            setHighlightColor(s.getInt(28));
        }
    }

    private float measureEditor(long id, byte[] metrics, byte[] style, byte[] value, byte[] hint) {
        Field f = fields.get(id);
        if (f == null) {
            f = new Field();
            fields.put(id, f);
            addView(f, new LayoutParams(0, 0));
        }
        f.updating = true;
        ByteBuffer m = ByteBuffer.wrap(metrics).order(ByteOrder.LITTLE_ENDIAN);
        if (!java.util.Arrays.equals(metrics, f.metrics) || !java.util.Arrays.equals(style, f.style)) {
            f.configure(m, ByteBuffer.wrap(style).order(ByteOrder.LITTLE_ENDIAN));
            f.metrics = metrics;
            f.style = style;
        }
        f.value(new String(value, StandardCharsets.UTF_8), new String(hint, StandardCharsets.UTF_8));
        // TextView caches UNSPECIFIED measurements when its parent sets an exact height.
        // Refresh the wrapping layout now, inside the same Blood frame as the edit.
        if (f.getLayout() == null) f.forceLayout();
        f.measure(MeasureSpec.makeMeasureSpec(Math.round(m.getFloat(0)), MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED));
        int lines = Math.max(1, Math.min(f.getLineCount(), f.getMaxLines()));
        return (lines * f.getLineHeight() + f.getPaddingTop() + f.getPaddingBottom()) / density;
    }

    private void placeEditor(long id, float x, float y, float w, float h, int action, int caret) {
        Field f = fields.get(id);
        if (f == null) return;
        f.placed = true;
        if (caret >= 0 && caret <= f.length()) {
            f.updating = true;
            f.setSelection(caret);
            f.updating = false;
        }
        if (action != 0 && !f.message) {
            int options = (f.getImeOptions() & ~EditorInfo.IME_MASK_ACTION) | action;
            if (options != f.getImeOptions()) {
                f.setImeOptions(options);
                if (f.active) getContext().getSystemService(InputMethodManager.class).restartInput(f);
            }
        }
        int left = Math.round(x * density), top = Math.round(y * density);
        int width = Math.round(w * density), height = Math.round(h * density);
        LayoutParams p = (LayoutParams) f.getLayoutParams();
        if (animations > 0 && f.isLaidOut() && p.leftMargin == left && p.width == width && p.height == height) {
            // Insets arrive after layout. Animate only the editor and commit
            // the resting bounds once the keyboard settles.
            f.setTranslationY(top - f.getTop());
        } else {
            f.setTranslationY(0);
            if (p.width != width || p.height != height || p.leftMargin != left || p.topMargin != top) {
                p.width = width;
                p.height = height;
                p.leftMargin = left;
                p.topMargin = top;
                f.setLayoutParams(p);
            }
        }
        focus(f, action != 0);
    }

    private void focus(Field f, boolean focus) {
        if (focus == f.active) return;
        f.active = focus;
        InputMethodManager imm = getContext().getSystemService(InputMethodManager.class);
        if (focus) {
            f.requestFocus();
            f.post(() -> { if (f.active) imm.showSoftInput(f, 0); });
        } else {
            f.clearFocus();
            if (findFocus() == null) imm.hideSoftInputFromWindow(f.getWindowToken(), 0);
        }
    }

    // Saved state. The view needs an id, as every view that saves its state does.

    @Override protected Parcelable onSaveInstanceState() {
        Bundle b = new Bundle();
        b.putParcelable("view", super.onSaveInstanceState());
        if (pending != null) flushEdit();
        b.putByteArray("blood", ptr != 0 ? nSnapshot(ptr) : restored);
        return b;
    }

    @Override protected void onRestoreInstanceState(Parcelable state) {
        Bundle b = (Bundle) state;
        restored = b.getByteArray("blood");
        super.onRestoreInstanceState(b.getParcelable("view"));
    }

    // Our children keep no state of their own: the editor's text lives in Blood.
    @Override protected void dispatchSaveInstanceState(android.util.SparseArray<Parcelable> c) { dispatchFreezeSelfOnly(c); }

    @Override protected void dispatchRestoreInstanceState(android.util.SparseArray<Parcelable> c) { dispatchThawSelfOnly(c); }

    // Accessibility: one virtual child for each visible Blood node.

    private void readNodes(byte[] raw) {
        ByteBuffer b = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN);
        int count = b.getInt(8), text = 16 + count * NODE_BYTES;
        LinkedHashMap<Integer, Node> next = new LinkedHashMap<>(count);
        for (int i = 0; i < count; i++) {
            int at = 16 + i * NODE_BYTES;
            Node n = new Node();
            n.id = b.getLong(at);
            n.virtualId = virtualIds.computeIfAbsent(n.id, k -> virtualIds.size() + 1);
            float x = b.getFloat(at + 16), y = b.getFloat(at + 20), w = b.getFloat(at + 24), h = b.getFloat(at + 28);
            n.bounds.set(Math.round(x * density), Math.round(y * density), Math.round((x + w) * density), Math.round((y + h) * density));
            n.label = new String(raw, text + b.getInt(at + 32), b.getInt(at + 36), StandardCharsets.UTF_8);
            n.value = new String(raw, text + b.getInt(at + 40), b.getInt(at + 44), StandardCharsets.UTF_8);
            n.role = raw[at + 56];
            n.flags = raw[at + 57];
            n.actions = b.getShort(at + 58);
            if ((n.actions & (AccessibilityNodeInfo.ACTION_SCROLL_FORWARD | AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD)) != 0) {
                n.offset = Math.round(b.getInt(at + 48) * density / 16);
                n.limit = Math.round(b.getInt(at + 52) * density / 16);
            }
            if (fields.containsKey(n.id)) continue;
            int parent = virtualIds.getOrDefault(b.getLong(at + 8), View.NO_ID);
            n.parent = next.containsKey(parent) ? parent : View.NO_ID;
            next.put(n.virtualId, n);
        }
        if (a11yFocus != View.NO_ID && !next.containsKey(a11yFocus)) {
            announce(a11yFocus, AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUS_CLEARED);
            a11yFocus = View.NO_ID;
        }
        nodes = next;
        if (accessibility.isEnabled()) surface.sendAccessibilityEvent(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED);
    }

    private void announce(int virtualId, int type) {
        if (!accessibility.isEnabled()) return;
        AccessibilityEvent e = AccessibilityEvent.obtain(type);
        e.setSource(surface, virtualId);
        e.setPackageName(getContext().getPackageName());
        Node n = nodes.get(virtualId);
        if (n != null && type == AccessibilityEvent.TYPE_VIEW_SCROLLED) {
            e.setScrollY(n.offset);
            e.setMaxScrollY(n.limit);
        } else if (n != null) e.getText().add(n.label);
        requestSendAccessibilityEvent(surface, e);
        // The window, not Blood, draws the frame around the focused node: see gatherTransparentRegion.
        requestLayout();
        invalidate();
    }

    // The window is not composited where only the SurfaceView shows, which would hide that frame.
    @Override public boolean gatherTransparentRegion(Region region) {
        boolean opaque = super.gatherTransparentRegion(region);
        // A translated editor can move outside the previous transparent-region hole
        // before the next layout. Keep the window composited while it is present.
        if (region == null || (fields.isEmpty() && a11yFocus == View.NO_ID)) return opaque;
        int[] at = new int[2];
        getLocationInWindow(at);
        region.op(at[0], at[1], at[0] + getWidth(), at[1] + getHeight(), Region.Op.DIFFERENCE);
        return false;
    }

    @Override protected boolean dispatchHoverEvent(MotionEvent e) {
        if (!accessibility.isTouchExplorationEnabled()) return super.dispatchHoverEvent(e);
        for (int i = 0; i < getChildCount(); ++i) {
            View f = getChildAt(i);
            if (!(f instanceof Field) || !f.isShown()) continue;
            if (e.getX() >= f.getX() && e.getX() < f.getX() + f.getWidth()
                    && e.getY() >= f.getY() && e.getY() < f.getY() + f.getHeight()) return super.dispatchHoverEvent(e);
        }
        int at = View.NO_ID;
        if (e.getActionMasked() != MotionEvent.ACTION_HOVER_EXIT) {
            for (Node n : nodes.values()) if (!n.label.isEmpty() && n.bounds.contains((int) e.getX(), (int) e.getY())) at = n.virtualId;
        }
        if (at != a11yHover) {
            int old = a11yHover;
            a11yHover = at;
            if (at != View.NO_ID) announce(at, AccessibilityEvent.TYPE_VIEW_HOVER_ENTER);
            if (old != View.NO_ID) announce(old, AccessibilityEvent.TYPE_VIEW_HOVER_EXIT);
        }
        return true;
    }

    // Indexed by UI_A11Y_ROLE_* in ui_host_abi.h.
    private static final String[] CLASSES = {
        "android.view.ViewGroup", "android.widget.GridView", "android.widget.ScrollView", "android.widget.ListView",
        "android.widget.TextView", "android.widget.TextView", "android.widget.TextView", "android.widget.Button",
        "android.widget.EditText", "android.widget.Switch", "android.view.ViewGroup", "android.view.View"
    };

    private final class Tree extends AccessibilityNodeProvider {
        private android.widget.Switch labels;

        @Override public AccessibilityNodeInfo createAccessibilityNodeInfo(int id) {
            Node n = nodes.get(id);
            if (id != HOST_VIEW_ID && n == null) return null;
            AccessibilityNodeInfo info = AccessibilityNodeInfo.obtain(surface, id);
            if (id == HOST_VIEW_ID) surface.onInitializeAccessibilityNodeInfo(info);
            for (Node child : nodes.values()) {
                if (child.parent != id) continue;
                info.addChild(surface, child.virtualId);
            }
            if (id == HOST_VIEW_ID) return info;
            info.setParent(surface, n.parent);
            info.setPackageName(getContext().getPackageName());
            info.setText(n.role == ROLE_TEXT_FIELD && !n.value.isEmpty() ? n.value : n.label);
            if (n.role == ROLE_TEXT_FIELD) info.setHintText(n.label);
            else if (!n.value.isEmpty()) {
                if (android.os.Build.VERSION.SDK_INT >= 30) info.setStateDescription(n.value);
                else info.setText(n.label + ", " + n.value);
            }
            info.setClassName(n.role >= 0 && n.role < CLASSES.length ? CLASSES[n.role] : "android.view.View");
            if (n.limit > 0) {
                info.setScrollable(true);
                // RangeInfo turns a scroll view into a spoken progress bar.
                info.getExtras().putInt("blood.scrollY", n.offset);
                info.getExtras().putInt("blood.maxScrollY", n.limit);
            }
            info.setHeading(n.role == ROLE_HEADING);
            info.setCheckable(n.role == ROLE_SWITCH || (n.flags & CHECKED) != 0);
            info.setChecked((n.flags & CHECKED) != 0);
            if (n.role == ROLE_SWITCH && n.value.isEmpty() && Build.VERSION.SDK_INT >= 30) {
                if (labels == null) labels = new android.widget.Switch(getContext());
                info.setStateDescription(info.isChecked() ? labels.getTextOn() : labels.getTextOff());
            }
            info.setSelected((n.flags & SELECTED) != 0);
            info.setEnabled((n.flags & DISABLED) == 0);
            info.setVisibleToUser(isShown());
            info.setFocusable(!n.label.isEmpty() || !n.value.isEmpty());
            int[] at = new int[2];
            getLocationOnScreen(at);
            Rect r = new Rect(n.bounds);
            r.offset(at[0], at[1]);
            info.setBoundsInScreen(r);
            info.setClickable((n.actions & AccessibilityNodeInfo.ACTION_CLICK) != 0);
            if (info.isEnabled()) info.addAction(n.actions);
            info.setAccessibilityFocused(id == a11yFocus);
            info.addAction(id == a11yFocus ? AccessibilityAction.ACTION_CLEAR_ACCESSIBILITY_FOCUS : AccessibilityAction.ACTION_ACCESSIBILITY_FOCUS);
            return info;
        }

        @Override public AccessibilityNodeInfo findFocus(int focus) {
            return focus == AccessibilityNodeInfo.FOCUS_ACCESSIBILITY && a11yFocus != View.NO_ID
                    ? createAccessibilityNodeInfo(a11yFocus) : null;
        }

        @Override public boolean performAction(int id, int action, Bundle args) {
            if (id == HOST_VIEW_ID) return surface.performAccessibilityAction(action, args);
            Node n = nodes.get(id);
            if (n == null) return false;
            switch (action) {
                case AccessibilityNodeInfo.ACTION_ACCESSIBILITY_FOCUS:
                    if (a11yFocus == id) return false;
                    a11yFocus = id;
                    announce(id, AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUSED);
                    return true;
                case AccessibilityNodeInfo.ACTION_CLEAR_ACCESSIBILITY_FOCUS:
                    if (a11yFocus != id) return false;
                    a11yFocus = View.NO_ID;
                    announce(id, AccessibilityEvent.TYPE_VIEW_ACCESSIBILITY_FOCUS_CLEARED);
                    return true;
                case AccessibilityNodeInfo.ACTION_SCROLL_FORWARD:
                case AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD:
                case AccessibilityNodeInfo.ACTION_CLICK:
                    if ((n.flags & DISABLED) != 0 || (n.actions & action) == 0) return false;
                    boolean click = action == AccessibilityNodeInfo.ACTION_CLICK;
                    int mod = click ? (n.role == ROLE_TEXT_FIELD ? 2 : 1)
                            : (action == AccessibilityNodeInfo.ACTION_SCROLL_FORWARD ? 4 : 5);
                    send(A11Y_ACTION, mod, (int)n.id, (int)(n.id >> 32), null);
                    announce(id, click ? AccessibilityEvent.TYPE_VIEW_CLICKED : AccessibilityEvent.TYPE_VIEW_SCROLLED);
                    return true;
                default:
                    return false;
            }
        }
    }

    private static native long nOpen(byte[] snapshot);
    private static native void nClose(long ptr);
    private static native boolean nSurface(long ptr, android.view.Surface surface, int w, int h, float scale);
    private static native void nInsets(long ptr, int l, int t, int r, int b, int cl, int ct, int cr, int cb,
                                       int il, int it, int ir, int ib, float fontScale);
    private native long nEvent(long ptr, int kind, int mods, int a, int b, long nowNs, boolean reduceMotion, boolean accessible, byte[] text);
    private static native byte[] nNodes(long ptr);
    private static native byte[] nSnapshot(long ptr);
    private static native byte[] nSpeech(long ptr);
}
