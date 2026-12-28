package dev.hermesscreens.hermes_screens

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.accessibilityservice.GestureDescription
import android.accessibilityservice.GestureDescription.StrokeDescription
import android.content.Intent
import android.graphics.Path
import android.graphics.Point
import android.graphics.PointF
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.InputType
import android.view.Display
import android.view.KeyEvent
import android.view.accessibility.AccessibilityEvent
import android.view.inputmethod.EditorInfo
import kotlin.math.abs
import kotlin.math.min

/** Only explicit input from the connected viewer. No node tree or key listener. */
class PhoneInputService : AccessibilityService() {
    companion object {
        var current: PhoneInputService? = null
            private set
    }
    private val handler = Handler(Looper.getMainLooper())
    private var armed = false
    private var ctrl = false
    private val gestures = TouchQueue()

    override fun onServiceConnected() {
        current = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit
    override fun onInterrupt() = release()
    override fun onUnbind(intent: Intent?): Boolean {
        detach()
        return super.onUnbind(intent)
    }
    override fun onDestroy() {
        detach()
        super.onDestroy()
    }
    private fun detach() {
        if (current !== this) return
        current = null
        disarm()
        ScreenShareService.controlLost()
    }

    fun arm(): Boolean {
        if (!ScreenShareService.canControl()) return false
        armed = true
        return true
    }
    private fun allowed() = armed && current === this && ScreenShareService.canControl()

    // Bind Android's editing connection only while the viewer has control.
    fun enableTyping(enable: Boolean) {
        if (Build.VERSION.SDK_INT < 33 || (enable && !allowed())) return
        val info = serviceInfo ?: return
        val flag = AccessibilityServiceInfo.FLAG_INPUT_METHOD_EDITOR
        val flags = if (enable) info.flags or flag else info.flags and flag.inv()
        if (flags != info.flags) {
            info.flags = flags
            serviceInfo = info
        }
    }

    fun disarm() {
        release()
        armed = false
    }
    fun release() {
        gestures.reset()
        ctrl = false
        enableTyping(false)
    }

    fun input(data: List<*>): Boolean {
        if (!allowed()) return false
        when (data.firstOrNull()) {
            "pointer" -> {
                val x = (data.getOrNull(1) as? Number)?.toFloat() ?: return false
                val y = (data.getOrNull(2) as? Number)?.toFloat() ?: return false
                val mask = data.getOrNull(3) as? Int ?: return false
                if (x !in 0f..1f || y !in 0f..1f || mask !in 0..127) return false
                val display = getSystemService(DisplayManager::class.java)
                    .getDisplay(Display.DEFAULT_DISPLAY) ?: return false
                val size = Point()
                @Suppress("DEPRECATION")
                display.getRealSize(size)
                val w = data.getOrNull(4) as? Int
                val h = data.getOrNull(5) as? Int
                if (w != null && h != null && (h <= 0 || w <= 0 ||
                    abs(w.toDouble() * size.y / h / size.x - 1.0) > .06)) {
                    gestures.reset() // still displaying a frame from before rotation
                    return true
                }
                gestures.pointer(PointF(x*(size.x-1), y*(size.y-1)), mask, size)
            }
            "navigate" -> navigate(data.getOrNull(1) as? String)
            "key" -> {
                val key = data.getOrNull(1) as? Int ?: return false
                val down = data.getOrNull(2) as? Boolean ?: return false
                if (key == 0xffe3 || key == 0xffe4) ctrl = down
                else if (down && key == 0xff1b) navigate("back")
                else if (down && Build.VERSION.SDK_INT >= 33) edit(key, null)
            }
            "text" -> {
                val value = data.getOrNull(1) as? String ?: return false
                if (Build.VERSION.SDK_INT >= 33 && value.length <= 2048) edit(0, value)
            }
            else -> return false
        }
        return true
    }

    private fun navigate(action: String?) {
        gestures.reset()
        performGlobalAction(when (action) {
            "back" -> GLOBAL_ACTION_BACK
            "home" -> GLOBAL_ACTION_HOME
            "recent" -> GLOBAL_ACTION_RECENTS
            else -> return
        })
    }

    @android.annotation.TargetApi(33)
    private fun edit(key: Int, text: String?) {
        val ime = inputMethod ?: return
        val field = ime.currentInputEditorInfo ?: return
        val connection = ime.currentInputConnection ?: return
        val type = field.inputType
        val variation = type and InputType.TYPE_MASK_VARIATION
        if (type and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_TEXT &&
            variation in listOf(InputType.TYPE_TEXT_VARIATION_PASSWORD,
                InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD,
                InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD)) return
        if (type and InputType.TYPE_MASK_CLASS == InputType.TYPE_CLASS_NUMBER &&
            variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD) return
        if (text != null) {
            connection.commitText(text, 1, null)
            return
        }
        if (ctrl) {
            if (key == 97 || key == 65) connection.performContextMenuAction(android.R.id.selectAll)
            return
        }
        val code = when (key) {
            0xff08 -> KeyEvent.KEYCODE_DEL
            0xffff -> KeyEvent.KEYCODE_FORWARD_DEL
            0xff09 -> KeyEvent.KEYCODE_TAB
            0xff0d -> {
                val action = field.imeOptions and EditorInfo.IME_MASK_ACTION
                if (action > EditorInfo.IME_ACTION_NONE &&
                    field.imeOptions and EditorInfo.IME_FLAG_NO_ENTER_ACTION == 0) {
                    connection.performEditorAction(action)
                    return
                }
                KeyEvent.KEYCODE_ENTER
            }
            0xff51 -> KeyEvent.KEYCODE_DPAD_LEFT
            0xff52 -> KeyEvent.KEYCODE_DPAD_UP
            0xff53 -> KeyEvent.KEYCODE_DPAD_RIGHT
            0xff54 -> KeyEvent.KEYCODE_DPAD_DOWN
            0xff50 -> KeyEvent.KEYCODE_MOVE_HOME
            0xff57 -> KeyEvent.KEYCODE_MOVE_END
            else -> {
                val rune = when (key) {
                    in 32..126, in 160..255 -> key
                    in 0x01000100..0x0110ffff -> key - 0x01000000
                    else -> return
                }
                if (rune !in 0xd800..0xdfff) connection.commitText(String(Character.toChars(rune)),1,null)
                return
            }
        }
        connection.sendKeyEvent(KeyEvent(KeyEvent.ACTION_DOWN,code))
        connection.sendKeyEvent(KeyEvent(KeyEvent.ACTION_UP,code))
    }

    /** Serialize gestures because Android cancels the last dispatch on overlap.
     * Coalesce motion while a segment is in flight, never replay a stale drag. */
    private inner class TouchQueue {
        private var generation = 0
        private var busy = false
        private var buttons = 0
        private var down: PointF? = null
        private var target: PointF? = null
        private var since = 0L
        private var previous: StrokeDescription? = null
        private var wheel = 0
        private var steps = 0
        private var wheelPoint = PointF()
        private var screen = Point()
        private val tick = Runnable { pump() }
        fun reset() {
            // Lift any continuing stroke when switching to Watch or disconnecting.
            val stroke = previous
            val point = down
            if (Build.VERSION.SDK_INT >= 26 && stroke != null && point != null && allowed()) {
                runCatching {
                    val path = Path().apply { moveTo(point.x, point.y) }
                    val end = stroke.continueStroke(path, 0, 1, false)
                    dispatchGesture(GestureDescription.Builder().addStroke(end).build(), null, handler)
                }
            }
            generation++
            handler.removeCallbacks(tick)
            busy = false
            buttons = 0
            down = null
            target = null
            previous = null
            wheel = 0
            steps = 0
        }
        fun pointer(p: PointF, mask: Int, size: Point) {
            if (screen != size) {
                reset()
                screen = size
            }
            if (mask and 4 != 0 && buttons and 4 == 0) {
                navigate("back")
                buttons = mask
                return
            }
            if (mask and 2 != 0 && buttons and 2 == 0) {
                navigate("home")
                buttons = mask
                return
            }
            val press = mask and 1 != 0
            val wasDown = buttons and 1 != 0
            buttons = mask
            if (press && !wasDown) {
                if (down != null) return
                down = p
                since = SystemClock.uptimeMillis()
                steps = 0
                handler.postDelayed(tick, 45)
            }
            if (press || wasDown) {
                target = p
                if (!press || wasDown) pump()
            } else if (mask and 120 != 0) {
                val direction = mask and 120
                if (wheel != direction) steps = 0
                wheel = direction
                steps = min(6, steps + 1)
                wheelPoint = p
                pump()
            }
        }
        private fun pump() {
            if (busy) return
            try {
                nextSegment()
            } catch (_: IllegalArgumentException) {
                reset()
            } catch (_: IllegalStateException) {
                reset()
            }
        }
        private fun nextSegment() {
            if (!allowed()) { reset(); return }
            val start = down
            if (start != null) {
                val point = target ?: return
                val held = buttons and 1 != 0
                val elapsed = SystemClock.uptimeMillis() - since
                val path = Path().apply {
                    moveTo(start.x,start.y)
                    if (start != point) lineTo(point.x,point.y)
                }
                if (held && elapsed > 15000) { reset(); return }
                if (Build.VERSION.SDK_INT >= 26) {
                    val duration = if (held) 32L else 18L
                    val stroke = previous?.continueStroke(path,0,duration,held)
                        ?: StrokeDescription(path,0,duration,held)
                    previous = if (held) stroke else null
                    down = if (held) point else null
                    dispatch(stroke)
                } else if (!held) {
                    down = null
                    dispatch(StrokeDescription(path,0,elapsed.coerceIn(35,1200)))
                }
            } else if (steps > 0) {
                val horizontal = wheel == 32 || wheel == 64
                val dimension = if (horizontal) screen.x else screen.y
                val length = dimension * min(.52f, .103f*steps)
                val sign = if (wheel == 8 || wheel == 32) 1 else -1
                val p = wheelPoint
                val center = (if (horizontal) p.x else p.y).coerceIn(
                    length/2 + dimension*.05f, dimension*.95f - length/2)
                val a = center-sign*length/2
                val b = center+sign*length/2
                val path = Path().apply {
                    if (horizontal) { moveTo(a,p.y); lineTo(b,p.y) }
                    else { moveTo(p.x,a); lineTo(p.x,b) }
                }
                steps = 0
                dispatch(StrokeDescription(path,0,130))
            }
        }
        private fun dispatch(stroke: StrokeDescription) {
            busy = true
            val serial = generation
            val callback = object : GestureResultCallback() {
                override fun onCompleted(gesture: GestureDescription) {
                    if (serial != generation) return
                    busy = false
                    pump()
                }
                override fun onCancelled(gesture: GestureDescription) {
                    if (serial == generation) {
                        previous = null
                        reset()
                    }
                }
            }
            if (!dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), callback, handler)) reset()
        }
    }
}
