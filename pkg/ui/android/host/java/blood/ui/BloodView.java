package blood.ui;

import android.content.Context;
import android.content.res.TypedArray;
import android.graphics.Rect;
import android.graphics.Region;
import android.os.Bundle;
import android.os.Parcel;
import android.os.Parcelable;
import android.provider.Settings;
import android.text.Editable;
import android.text.InputType;
import android.text.TextWatcher;
import android.view.Choreographer;
import android.view.KeyEvent;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.VelocityTracker;
import android.view.View;
import android.view.WindowInsetsController;
import android.view.ViewConfiguration;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityManager;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction;
import android.view.accessibility.AccessibilityNodeProvider;
import android.view.inputmethod.BaseInputConnection;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputMethodManager;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.OverScroller;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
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
            PREEDIT = 15, COMMIT = 16, A11Y_ACTION = 17;
    private static final int KEY_ENTER = 13, KEY_ESCAPE = 27;
    private static final long WANTS_FRAME = 1, WANTS_KEYBOARD = 2, HANDLED = 8, GRABBED = 16,
            RETRY = 1L << 32, NODES = 1L << 33, TRAPPED = 1L << 34, LOST = 1L << 35, SPEECH = 1L << 36;
    private static final long LIGHT_BACKGROUND = 32, DARK_BACKGROUND = 64;
    private static final int ROLE_GROUP = 0, ROLE_GRID = 1, ROLE_SCROLL_VIEW = 2, ROLE_LIST = 3, ROLE_HEADING = 5,
            ROLE_BUTTON = 7, ROLE_TEXT_FIELD = 8, ROLE_SWITCH = 9;
    private static final int CHECKED = 1, SELECTED = 4, DISABLED = 8;
    private static final int NODE_BYTES = 64;

    private static final class Node {
        long id;
        int virtualId, role, flags;
        final Rect bounds = new Rect();
        String label, value;
    }

    private final SurfaceView surface;
    private final EditText editor;
    private final float density;
    private final int slop, minFling, maxFling;
    private final OverScroller fling;
    private final AccessibilityManager accessibility;
    private final Tree tree = new Tree();
    private final AccessibilityManager.AccessibilityStateChangeListener stateListener = enabled -> {
        // A service may attach while Blood is idle. Request a fresh layout before its first query.
        if (enabled) resize();
    };
    private final HashMap<Long, Integer> virtualIds = new HashMap<>();
    private List<Node> nodes = new ArrayList<>();
    private long ptr, focusId;
    private byte[] restored;
    private boolean ready, framePosted, stopped, editing, syncing, dragging, grabbed, sliding;
    private int width, height, pointer = -1, flingY, a11yFocus = View.NO_ID, a11yHover = View.NO_ID;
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
        // The nodes hang from the surface, beside the editor, so no view has both real and virtual children.
        surface.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_YES);
        surface.setAccessibilityDelegate(new AccessibilityDelegate() {
            @Override public AccessibilityNodeProvider getAccessibilityNodeProvider(View host) { return tree; }
        });
        surface.getHolder().addCallback(this);
        addView(surface, new LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT));
        editor = new EditText(context);
        editor.setVisibility(GONE);
        editor.setSingleLine(true);
        editor.setPadding(0, 0, 0, 0);
        // Blood still paints the field below us, including its caret and placeholder.
        // Cover it while editing. Apps can match their own field color via getEditor().
        TypedArray colors = context.obtainStyledAttributes(new int[]{android.R.attr.colorBackground});
        editor.setBackgroundColor(colors.getColor(0, 0) | 0xff000000);
        colors.recycle();
        editor.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_SENTENCES | InputType.TYPE_TEXT_FLAG_AUTO_CORRECT);
        editor.setOnEditorActionListener((v, action, event) -> {
            if (event != null && event.getAction() != KeyEvent.ACTION_DOWN) return true;
            send(KEY, 0, KEY_ENTER, 0, null);
            return true;
        });
        editor.addTextChangedListener(new TextWatcher() {
            @Override public void beforeTextChanged(CharSequence s, int a, int b, int c) { }
            @Override public void onTextChanged(CharSequence s, int a, int b, int c) { }
            @Override public void afterTextChanged(Editable s) {
                if (syncing) return;
                boolean composing = BaseInputConnection.getComposingSpanStart(s) >= 0;
                send(composing ? PREEDIT : COMMIT, 0, 0, 0, s.toString().getBytes(StandardCharsets.UTF_8));
            }
        });
        addView(editor, new LayoutParams(0, 0));
    }

    @Override protected void onAttachedToWindow() {
        super.onAttachedToWindow();
        accessibility.addAccessibilityStateChangeListener(stateListener);
    }

    @Override protected void onDetachedFromWindow() {
        accessibility.removeAccessibilityStateChangeListener(stateListener);
        super.onDetachedFromWindow();
    }

    /** The Android field shown over the focused Blood field; style it to match the app. */
    public final EditText getEditor() { return editor; }

    /** Offers Back to the app as Escape. Returns whether the app used it. */
    public final boolean onBack() { return (send(KEY, 0, KEY_ESCAPE, 0, null) & HANDLED) != 0; }

    /** Stops frames while the activity is not visible. */
    public final void setStopped(boolean stop) {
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
        ready = false;
        unpost();
        if (ptr != 0) nSurface(ptr, null, 0, 0, 0);
    }

    private void resize() { send(RESIZE, 0, fixed(width), fixed(height), null); }

    private int fixed(float px) { return Math.round(px / density * 16); }

    private long send(int kind, int mods, int a, int b, byte[] data) { return send(kind, mods, a, b, System.nanoTime(), data); }

    private long send(int kind, int mods, int a, int b, long now, byte[] data) {
        if (!ready || syncing) return 0;
        boolean calm = Settings.Global.getFloat(getContext().getContentResolver(), Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f;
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
        if ((r & NODES) != 0) readNodes(nNodes(ptr));
        syncEditor((r & WANTS_KEYBOARD) != 0);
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
        float x = e.getX(), y = e.getY();
        switch (e.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                boolean stoppedFling = !fling.isFinished();
                fling.forceFinished(true);
                pointer = e.getPointerId(0);
                downX = x;
                downY = lastY = y;
                dragging = stoppedFling;
                velocity = VelocityTracker.obtain();
                velocity.addMovement(e);
                sliding = false;
                grabbed = !dragging && (send(DOWN, 0, fixed(x), fixed(y), null) & GRABBED) != 0;
                return true;
            case MotionEvent.ACTION_MOVE: {
                int i = e.findPointerIndex(pointer);
                if (i < 0) return true;
                velocity.addMovement(e);
                x = e.getX(i);
                y = e.getY(i);
                if (!dragging && !sliding && Math.hypot(x - downX, y - downY) > slop) {
                    getParent().requestDisallowInterceptTouchEvent(true);
                    // Sideways on a control with on_drag moves the control; anything else scrolls.
                    sliding = grabbed && Math.abs(x - downX) > Math.abs(y - downY);
                    dragging = !sliding;
                    if (dragging) send(BLUR, 0, fixed(downX), fixed(downY), null);
                }
                if (sliding) send(MOVE, 0, fixed(x), fixed(y), null);
                if (dragging && y != lastY) send(SCROLL, 0, 0, fixed(y - lastY), null);
                lastY = y;
                return true;
            }
            case MotionEvent.ACTION_POINTER_UP:
                if (e.getPointerId(e.getActionIndex()) != pointer) return true;
                // The tracked finger left: end the gesture here. Falls through.
            case MotionEvent.ACTION_UP: {
                if (pointer < 0) return true;
                if (dragging) {
                    velocity.computeCurrentVelocity(1000, maxFling);
                    int v = (int) velocity.getYVelocity(pointer);
                    if (Math.abs(v) > minFling) {
                        flingY = 0;
                        fling.fling(0, 0, 0, v, 0, 0, Integer.MIN_VALUE, Integer.MAX_VALUE);
                        postFrame();
                    }
                } else {
                    send(UP, 0, fixed(x), fixed(y), null);
                }
                endTouch();
                return true;
            }
            case MotionEvent.ACTION_CANCEL:
                if (pointer >= 0) send(BLUR, 0, fixed(downX), fixed(downY), null);
                endTouch();
                return true;
            default:
                return true;
        }
    }

    private void endTouch() {
        pointer = -1;
        dragging = grabbed = sliding = false;
        if (velocity != null) velocity.recycle();
        velocity = null;
    }

    // Text: the EditText is the only editor. Blood always receives the whole value.

    private void syncEditor(boolean wanted) {
        Node field = null;
        if (wanted) for (Node n : nodes) if (n.id == focusId && n.role == ROLE_TEXT_FIELD) field = n;
        InputMethodManager imm = getContext().getSystemService(InputMethodManager.class);
        if (field == null) {
            if (!editing) return;
            editing = false;
            syncing = true;
            imm.hideSoftInputFromWindow(editor.getWindowToken(), 0);
            editor.setVisibility(GONE);
            syncing = false;
            return;
        }
        LayoutParams p = (LayoutParams) editor.getLayoutParams();
        Rect b = field.bounds;
        if (p.leftMargin != b.left || p.topMargin != b.top || p.width != b.width() || p.height != b.height()) {
            p.leftMargin = b.left;
            p.topMargin = b.top;
            p.width = b.width();
            p.height = b.height();
            editor.setLayoutParams(p);
        }
        if (!editor.getText().toString().equals(field.value)) {
            syncing = true;
            editor.setText(field.value);
            editor.setSelection(editor.length());
            syncing = false;
        }
        if (!editing) {
            editing = true;
            if (a11yFocus == field.virtualId) a11yFocus = View.NO_ID;  // its node gives way to the editor
            editor.setHint(field.label);
            editor.setVisibility(VISIBLE);
            editor.requestFocus();
            imm.showSoftInput(editor, 0);
        }
    }

    // Saved state. The view needs an id, as every view that saves its state does.

    @Override protected Parcelable onSaveInstanceState() {
        Bundle b = new Bundle();
        b.putParcelable("view", super.onSaveInstanceState());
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
        focusId = b.getLong(0);
        int count = b.getInt(8), text = 16 + count * NODE_BYTES;
        List<Node> next = new ArrayList<>(count);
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
            next.add(n);
        }
        nodes = next;
        if (accessibility.isEnabled()) {
            AccessibilityEvent e = AccessibilityEvent.obtain(AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED);
            e.setContentChangeTypes(AccessibilityEvent.CONTENT_CHANGE_TYPE_SUBTREE);
            e.setSource(surface);
            e.setPackageName(getContext().getPackageName());
            requestSendAccessibilityEvent(surface, e);
        }
    }

    private Node node(int virtualId) {
        for (Node n : nodes) if (n.virtualId == virtualId) return n;
        return null;
    }

    private void announce(int virtualId, int type) {
        if (!accessibility.isEnabled()) return;
        AccessibilityEvent e = AccessibilityEvent.obtain(type);
        e.setSource(surface, virtualId);
        e.setPackageName(getContext().getPackageName());
        Node n = node(virtualId);
        if (n != null) e.getText().add(n.label);
        requestSendAccessibilityEvent(surface, e);
        // The window, not Blood, draws the frame around the focused node: see gatherTransparentRegion.
        requestLayout();
        invalidate();
    }

    // The window is not composited where only the SurfaceView shows, which would hide that frame.
    @Override public boolean gatherTransparentRegion(Region region) {
        boolean opaque = super.gatherTransparentRegion(region);
        if (a11yFocus == View.NO_ID || region == null) return opaque;
        int[] at = new int[2];
        getLocationInWindow(at);
        region.op(at[0], at[1], at[0] + getWidth(), at[1] + getHeight(), Region.Op.DIFFERENCE);
        return false;
    }

    @Override protected boolean dispatchHoverEvent(MotionEvent e) {
        if (!accessibility.isTouchExplorationEnabled()) return super.dispatchHoverEvent(e);
        if (editing && editor.getLeft() <= e.getX() && e.getX() < editor.getRight()
                && editor.getTop() <= e.getY() && e.getY() < editor.getBottom()) return super.dispatchHoverEvent(e);
        int at = View.NO_ID;
        if (e.getActionMasked() != MotionEvent.ACTION_HOVER_EXIT) {
            for (Node n : nodes) if (n.bounds.contains((int) e.getX(), (int) e.getY())) at = n.virtualId;
        }
        if (at != a11yHover) {
            int old = a11yHover;
            a11yHover = at;
            if (at != View.NO_ID) announce(at, AccessibilityEvent.TYPE_VIEW_HOVER_ENTER);
            if (old != View.NO_ID) announce(old, AccessibilityEvent.TYPE_VIEW_HOVER_EXIT);
        }
        return true;
    }

    private static String className(int role) {
        switch (role) {
            case ROLE_GROUP: return "android.view.ViewGroup";
            case ROLE_GRID: return "android.widget.GridView";
            case ROLE_SCROLL_VIEW: return "android.widget.ScrollView";
            case ROLE_LIST: return "android.widget.ListView";
            case ROLE_BUTTON: return "android.widget.Button";
            case ROLE_TEXT_FIELD: return "android.widget.EditText";
            case ROLE_SWITCH: return "android.widget.Switch";
            default: return "android.widget.TextView";
        }
    }

    private final class Tree extends AccessibilityNodeProvider {
        @Override public AccessibilityNodeInfo createAccessibilityNodeInfo(int id) {
            if (id == HOST_VIEW_ID) {
                AccessibilityNodeInfo info = AccessibilityNodeInfo.obtain(surface);
                surface.onInitializeAccessibilityNodeInfo(info);
                info.setScrollable(true);
                info.addAction(AccessibilityAction.ACTION_SCROLL_FORWARD);
                info.addAction(AccessibilityAction.ACTION_SCROLL_BACKWARD);
                for (Node n : nodes) if (!(editing && n.id == focusId)) info.addChild(surface, n.virtualId);
                return info;
            }
            Node n = node(id);
            if (n == null) return null;
            AccessibilityNodeInfo info = AccessibilityNodeInfo.obtain(surface, id);
            info.setParent(surface);
            info.setPackageName(getContext().getPackageName());
            info.setText(n.role == ROLE_TEXT_FIELD && !n.value.isEmpty() ? n.value : n.label);
            if (n.role == ROLE_TEXT_FIELD) info.setHintText(n.label);
            else if (!n.value.isEmpty()) {
                if (android.os.Build.VERSION.SDK_INT >= 30) info.setStateDescription(n.value);
                else info.setText(n.label + ", " + n.value);
            }
            info.setClassName(className(n.role));
            info.setHeading(n.role == ROLE_HEADING);
            info.setCheckable(n.role == ROLE_SWITCH);
            info.setChecked((n.flags & CHECKED) != 0);
            info.setSelected((n.flags & SELECTED) != 0);
            info.setEnabled((n.flags & DISABLED) == 0);
            info.setVisibleToUser(isShown());
            info.setFocusable(true);
            int[] at = new int[2];
            getLocationOnScreen(at);
            Rect r = new Rect(n.bounds);
            r.offset(at[0], at[1]);
            info.setBoundsInScreen(r);
            if (n.role == ROLE_BUTTON || n.role == ROLE_SWITCH || n.role == ROLE_TEXT_FIELD) {
                info.setClickable(true);
                if (info.isEnabled()) info.addAction(AccessibilityAction.ACTION_CLICK);
            }
            info.setAccessibilityFocused(id == a11yFocus);
            info.addAction(id == a11yFocus ? AccessibilityAction.ACTION_CLEAR_ACCESSIBILITY_FOCUS : AccessibilityAction.ACTION_ACCESSIBILITY_FOCUS);
            return info;
        }

        @Override public boolean performAction(int id, int action, Bundle args) {
            if (id == HOST_VIEW_ID) {
                if (action != AccessibilityNodeInfo.ACTION_SCROLL_FORWARD && action != AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD) {
                    return surface.performAccessibilityAction(action, args);
                }
                send(MOVE, 0, fixed(width / 2f), fixed(height / 2f), null);
                send(SCROLL, 0, 0, fixed(action == AccessibilityNodeInfo.ACTION_SCROLL_FORWARD ? -height / 3f : height / 3f), null);
                return true;
            }
            Node n = node(id);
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
                case AccessibilityNodeInfo.ACTION_CLICK:
                    if ((n.flags & DISABLED) != 0) return false;
                    send(A11Y_ACTION, n.role == ROLE_TEXT_FIELD ? 2 : 1, (int) n.id, (int) (n.id >> 32), null);
                    announce(id, AccessibilityEvent.TYPE_VIEW_CLICKED);
                    return true;
                default:
                    return false;
            }
        }
    }

    private static native long nOpen(byte[] snapshot);
    private static native void nClose(long ptr);
    private static native boolean nSurface(long ptr, android.view.Surface surface, int w, int h, float scale);
    private static native long nEvent(long ptr, int kind, int mods, int a, int b, long nowNs, boolean reduceMotion, boolean accessible, byte[] text);
    private static native byte[] nNodes(long ptr);
    private static native byte[] nSnapshot(long ptr);
    private static native byte[] nSpeech(long ptr);
}
