package com.macmirroring.android

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.SystemClock
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.widget.PopupWindow
import android.widget.TextView
import java.util.TreeSet
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * The Mac keyboard, laid out and behaving exactly like the iOS one: a 14.5-unit grid, four rows on a phone with
 * the "fn" key sliding an extra Esc/F-key and number row in above, and the full six-row board on tablets.
 * Modifier taps latch for the next key; holding one while pressing another makes a real chord.
 */
internal class MacKeyboardPanel(
    context: Context,
    private val onVoice: () -> Unit,
    private val send: (code: Int, down: Boolean, modifiers: Int) -> Unit,
    private val lockMac: () -> Unit
) : View(context) {
    private class Spec(val code: Int, val label: String, val x: Float, val y: Float, val w: Float, val h: Float = 1f)
    private class Stroke(val code: Int, val down: Boolean, val modifiers: Int)
    private class Touch(val spec: Spec, val downAt: Long) { var inside = true; var preview: PopupWindow? = null }

    // ---- Key policy: a direct port of the iOS FullKeyboardState ----
    private class Policy {
        val held = TreeSet<Int>()
        val latched = TreeSet<Int>()
        private val used = HashSet<Int>()
        private val unlatching = HashSet<Int>()
        private val sent = HashMap<Int, Int>()
        var caps = false
        val modifiers: Int get() = held.union(latched).fold(if (caps) 1 shl 16 else 0) { acc, code -> acc or (BITS[code] ?: 0) }
        fun selected(code: Int) = if (code == 57) caps else held.contains(code) || latched.contains(code)

        fun begin(code: Int): List<Stroke> {
            if (BITS.containsKey(code)) {
                val alternate = when (code) { 225 -> 229; 229 -> 225; else -> null }
                val latchedCode = alternate?.takeIf { latched.contains(it) } ?: code
                if (latched.remove(latchedCode)) {
                    unlatching.add(code)
                    return listOf(Stroke(latchedCode, false, modifiers))
                }
                val events = mutableListOf<Stroke>()
                if (held.remove(code)) {
                    used.remove(code)
                    events += Stroke(code, false, modifiers)
                }
                held.add(code)
                used.remove(code)
                events += Stroke(code, true, modifiers)
                return events
            }
            if (code == 57) {
                caps = !caps
                return listOf(Stroke(code, true, modifiers), Stroke(code, false, modifiers))
            }
            val events = mutableListOf<Stroke>()
            if (held.remove(code)) events += Stroke(sent.remove(code) ?: code, false, modifiers)
            held.add(code)
            used.addAll(held.filter { BITS.containsKey(it) })
            val actual = if (modifiers and (1 shl 23) != 0) NAVIGATION[code] ?: code else code
            sent[code] = actual
            events += Stroke(actual, true, modifiers)
            return events
        }

        fun end(code: Int, cancelled: Boolean = false): List<Stroke> {
            if (unlatching.remove(code)) return emptyList()
            if (!held.remove(code)) return emptyList()
            if (BITS.containsKey(code)) {
                if (!cancelled && !used.contains(code)) { latched.add(code); return emptyList() }
                used.remove(code)
                return listOf(Stroke(code, false, modifiers))
            }
            val events = mutableListOf(Stroke(sent.remove(code) ?: code, false, modifiers))
            for (modifier in latched.toList()) {
                latched.remove(modifier)
                events += Stroke(modifier, false, modifiers)
            }
            return events
        }

        fun cancel(): List<Stroke> {
            val events = mutableListOf<Stroke>()
            for (code in held.toList()) if (!BITS.containsKey(code)) {
                held.remove(code)
                events += Stroke(sent.remove(code) ?: code, false, modifiers)
            }
            for (code in held.union(latched).toList().sorted()) {
                held.remove(code); latched.remove(code)
                events += Stroke(code, false, modifiers)
            }
            used.clear(); unlatching.clear(); sent.clear()
            return events
        }

        companion object {
            val BITS = mapOf(224 to (1 shl 18), 225 to (1 shl 17), 226 to (1 shl 19), 227 to (1 shl 20),
                229 to (1 shl 17), 230 to (1 shl 19), 231 to (1 shl 20), 255 to (1 shl 23))
            val NAVIGATION = mapOf(42 to 76, 80 to 74, 79 to 77, 82 to 75, 81 to 78)
        }
    }

    // ---- Layout: the iOS 14.5-unit grid ----
    private val compact = true // The iOS phone layout on every screen; fn slides the F-key and number rows in.
    private val landscape = resources.configuration.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
    private val baseKeys: List<Spec>
    private val extensionKeys: List<Spec>
    private var functionPage = false
    private var extProgress = 0f
    private var slide: android.animation.ValueAnimator? = null
    private val policy = Policy()
    private val touches = HashMap<Int, Touch>()
    private var voiceListening = false

    private val shiftedLegends = mapOf("`" to "~", "1" to "!", "2" to "@", "3" to "#", "4" to "$", "5" to "%", "6" to "^",
        "7" to "&", "8" to "*", "9" to "(", "0" to ")", "−" to "_", "=" to "+", "[" to "{", "]" to "}", "\\" to "|",
        ";" to ":", "'" to "\"", "," to "<", "." to ">", "/" to "?")

    private val screenshotCode = 257
    private fun dp(n: Float) = n * resources.displayMetrics.density
    private fun dp(n: Int) = dp(n.toFloat())

    init {
        val all = mutableListOf<Spec>()
        fun row(index: Int, items: List<Triple<Int, String, Float>>) {
            var x = 0f
            for ((code, label, width) in items) { all += Spec(code, label, x, index.toFloat(), width); x += width }
        }
        fun letters(codes: List<Int>, text: String) = codes.zip(text.map { it.toString() }).map { Triple(it.first, it.second, 1f) }
        row(0, listOf(Triple(41, "esc", 1.5f)) + (0 until 12).map { Triple(58 + it, "F${it + 1}", 1f) } + Triple(256, "Lock Mac", 1f))
        row(1, listOf(Triple(53, "`", 1f), Triple(30, "1", 1f), Triple(31, "2", 1f), Triple(32, "3", 1f), Triple(33, "4", 1f),
            Triple(34, "5", 1f), Triple(35, "6", 1f), Triple(36, "7", 1f), Triple(37, "8", 1f), Triple(38, "9", 1f),
            Triple(39, "0", 1f), Triple(45, "−", 1f), Triple(46, "=", 1f), Triple(42, "DEL", 1.5f)))
        row(2, listOf(Triple(43, "⇥", 1.5f)) + letters(listOf(20, 26, 8, 21, 23, 28, 24, 12, 18, 19), "QWERTYUIOP") +
            listOf(Triple(47, "[", 1f), Triple(48, "]", 1f), Triple(49, "\\", 1f)))
        row(3, listOf(Triple(57, "⇪", 1.75f)) + letters(listOf(4, 22, 7, 9, 10, 11, 13, 14, 15), "ASDFGHJKL") +
            listOf(Triple(51, ";", 1f), Triple(52, "'", 1f), Triple(40, "return", 1.75f)))
        row(4, listOf(Triple(225, "⇧", 2.25f)) + letters(listOf(29, 27, 6, 25, 5, 17, 16), "ZXCVBNM") +
            listOf(Triple(54, ",", 1f), Triple(55, ".", 1f), Triple(56, "/", 1f), Triple(229, "⇧", 2.25f)))
        row(5, listOf(Triple(255, "fn", 1f), Triple(224, "⌃", 1f), Triple(226, "⌥", 1f), Triple(227, "⌘", 1.25f),
            Triple(44, "", 5f), Triple(231, "⌘", 1.25f), Triple(230, "⌥", 1f)))
        for ((code, label, x, y) in listOf(Arrow(80, "←", 11.5f, 5.5f), Arrow(81, "↓", 12.5f, 5.5f),
            Arrow(79, "→", 13.5f, 5.5f), Arrow(82, "↑", 12.5f, 5f))) all += Spec(code, label, x, y, 1f, 0.5f)

        if (compact) {
            val bottomRow = 3f
            val modifierKeys = all.filter { it.y == 5f && it.h == 1f }.map {
                Spec(it.code, it.label, it.x, bottomRow, if (it.code == 230) it.w + 0.75f else it.w)
            }
            val arrows = listOf(Arrow(80, "←", 12.25f, bottomRow), Arrow(81, "↓", 13f, bottomRow),
                Arrow(79, "→", 13.75f, bottomRow), Arrow(82, "↑", 13f, bottomRow - 1)).map { Spec(it.code, it.label, it.x, it.y, 0.75f) }
            val typing = all.filter { it.y < 5f && it.y >= 2f }.map {
                var spec = Spec(it.code, it.label, it.x, it.y - 2f, if (it.code == 229) 0.75f else it.w)
                if (it.code == 49) spec = Spec(42, "DEL", it.x, it.y - 2f, it.w)
                spec
            }
            val screenshot = Spec(screenshotCode, "Screenshot", 13.75f, bottomRow - 1, 0.75f)
            baseKeys = typing + modifierKeys + arrows + screenshot
            // Delete stays in the base keyboard; its slot in the number row becomes backslash.
            extensionKeys = all.filter { it.y < 2f }.map { if (it.code == 42) Spec(49, "\\", it.x, it.y, it.w) else it }
        } else {
            baseKeys = all
            extensionKeys = emptyList()
        }
        isClickable = true
    }

    private data class Arrow(val code: Int, val label: String, val x: Float, val y: Float)

    // ---- Geometry ----
    private val lift get() = if (compact) dp(12) else 0f
    /** Row height in dp for roomier layouts (the half-folded lower half); null keeps the normal size. */
    var rowDpOverride: Int? = null
        set(value) { field = value; requestLayout() }
    private val baseHeight get() = if (compact) dp(4 * (rowDpOverride ?: (if (landscape) 46 else 60)) + 9) else dp(6 * (if (landscape) 40 else 46) + 16)
    private val extensionHeight get() = if (compact) (baseHeight - dp(9)) / 4 * 2 * extProgress else 0f
    /** The height the desktop should leave for the keyboard; the sliding function rows overlay the desktop instead. */
    val baseLayoutHeight: Int get() = (baseHeight + lift).roundToInt()
    private val rects = HashMap<Spec, RectF>()

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(MeasureSpec.getSize(widthMeasureSpec), (baseHeight + extensionHeight + lift).roundToInt())
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        super.onLayout(changed, left, top, right, bottom)
        layoutKeys()
    }

    private fun layoutKeys() {
        rects.clear()
        val width = width.toFloat()
        val inX = if (compact) dp(5) else dp(8)
        val inY = if (compact) dp(3) else dp(8)
        val areaLeft = inX
        val areaWidth = width - 2 * inX
        val areaTop: Float
        val areaHeight: Float
        if (compact) {
            areaTop = extensionHeight + dp(3)
            areaHeight = max(1f, baseHeight - dp(9))
        } else {
            areaTop = inY
            areaHeight = max(1f, baseHeight - 2 * inY)
        }
        val unitX = areaWidth / 14.5f
        val unitY = areaHeight / (if (compact) 4f else 6f)
        fun place(spec: Spec, originY: Float) {
            val left = areaLeft + spec.x * unitX + dp(3)
            val top = originY + spec.y * unitY + dp(3)
            rects[spec] = RectF(left, top, left + max(1f, spec.w * unitX - dp(6)), top + max(1f, spec.h * unitY - dp(6)))
        }
        baseKeys.forEach { place(it, areaTop) }
        if (extProgress > 0f) extensionKeys.forEach { place(it, extensionHeight - 2 * unitY) }
    }

    private fun visibleKeys(): List<Spec> = if (extProgress > 0f) baseKeys + extensionKeys else baseKeys

    // ---- Legends ----
    private fun legend(spec: Spec): String {
        val flags = policy.modifiers
        val shift = flags and (1 shl 17) != 0
        val caps = flags and (1 shl 16) != 0
        return if (spec.code in 4..29) (if (shift != caps) spec.label else spec.label.lowercase())
        else if (shift) shiftedLegends[spec.label] ?: spec.label else spec.label
    }

    private fun isSelected(spec: Spec): Boolean = when {
        compact && spec.code == 255 -> functionPage
        else -> (spec.code == 57 || Policy.BITS.containsKey(spec.code)) && policy.selected(spec.code)
    }

    // ---- Drawing ----
    private val panelColor = Color.rgb(28, 28, 30)
    private val keyColor = Color.rgb(44, 44, 46)
    private val pressedColor = Color.rgb(72, 72, 74)
    private val selectedColor = Color.rgb(10, 132, 255)
    private val facePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER; typeface = Typeface.DEFAULT }
    private val lockIcon = context.getDrawable(android.R.drawable.ic_lock_lock)?.mutate()

    private val glyphPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE; color = Color.WHITE; strokeCap = Paint.Cap.ROUND }

    /** Viewfinder corners around a dot, like the Mac screenshot symbol. */
    private fun drawScreenshotGlyph(canvas: Canvas, rect: RectF) {
        val half = dp(10); val arm = dp(5)
        val l = rect.centerX() - half; val r = rect.centerX() + half
        val t = rect.centerY() - half; val b = rect.centerY() + half
        glyphPaint.style = Paint.Style.STROKE; glyphPaint.strokeWidth = dp(2)
        for ((x, dx) in listOf(l to 1f, r to -1f)) for ((y, dy) in listOf(t to 1f, b to -1f)) {
            canvas.drawLine(x, y, x + dx * arm, y, glyphPaint)
            canvas.drawLine(x, y, x, y + dy * arm, glyphPaint)
        }
        glyphPaint.style = Paint.Style.FILL
        canvas.drawCircle(rect.centerX(), rect.centerY(), dp(2.5f), glyphPaint)
    }

    override fun onDraw(canvas: Canvas) {
        canvas.drawColor(panelColor)
        if (rects.isEmpty()) layoutKeys()
        val pressed = touches.values.filter { it.inside }.map { it.spec }.toSet()
        for (spec in visibleKeys()) {
            val rect = rects[spec] ?: continue
            val selected = isSelected(spec)
            facePaint.color = Color.argb(46, 0, 0, 0)
            canvas.drawRoundRect(rect.left, rect.top + dp(1), rect.right, rect.bottom + dp(1), dp(5), dp(5), facePaint)
            facePaint.color = if (selected) selectedColor else if (spec in pressed) pressedColor else keyColor
            canvas.drawRoundRect(rect, dp(5), dp(5), facePaint)
            val icon = when {
                spec.code == 256 -> lockIcon
                else -> null
            }
            if (icon != null) {
                val size = dp(20).roundToInt()
                icon.setTint(Color.WHITE)
                icon.setBounds((rect.centerX() - size / 2).roundToInt(), (rect.centerY() - size / 2).roundToInt(),
                    (rect.centerX() + size / 2).roundToInt(), (rect.centerY() + size / 2).roundToInt())
                icon.draw(canvas)
                continue
            }
            if (spec.code == screenshotCode) { drawScreenshotGlyph(canvas, rect); continue }
            val text = if (spec.code == 40) "↵" else legend(spec)
            if (text.isEmpty()) continue
            val base = if (compact) (if (spec.label.length > 1 && spec.code != 40) 14f else 19f)
                else if (spec.y == 0f || spec.code == 255 || spec.code == 42) 13f else 19f
            val size = min(base, max(9f, rect.height() / resources.displayMetrics.density * 0.65f))
            textPaint.textSize = dp(size)
            textPaint.color = Color.WHITE
            canvas.drawText(text, rect.centerX(), rect.centerY() - (textPaint.ascent() + textPaint.descent()) / 2, textPaint)
        }
    }

    // ---- Touch ----
    private fun hit(x: Float, y: Float): Spec? {
        var best: Spec? = null
        var bestDistance = Float.MAX_VALUE
        for (spec in visibleKeys()) {
            val rect = rects[spec] ?: continue
            val dx = max(max(rect.left - x, 0f), x - rect.right)
            val dy = max(max(rect.top - y, 0f), y - rect.bottom)
            val distance = hypot(dx, dy)
            if (distance <= dp(10) && distance < bestDistance) { best = spec; bestDistance = distance }
        }
        return best
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> {
                val index = event.actionIndex
                val id = event.getPointerId(index)
                val spec = hit(event.getX(index), event.getY(index)) ?: return true
                touches.remove(id)?.let { dismissPreview(it) }
                val touch = Touch(spec, SystemClock.uptimeMillis())
                touches[id] = touch
                performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                showPreview(touch)
                phase(spec, 1)
                invalidate()
            }
            MotionEvent.ACTION_MOVE -> {
                for (index in 0 until event.pointerCount) {
                    val touch = touches[event.getPointerId(index)] ?: continue
                    val rect = rects[touch.spec] ?: continue
                    val inside = rect.contains(event.getX(index), event.getY(index))
                    if (inside != touch.inside) {
                        touch.inside = inside
                        if (inside) showPreview(touch) else dismissPreview(touch)
                        invalidate()
                    }
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP -> {
                val index = event.actionIndex
                val touch = touches.remove(event.getPointerId(index)) ?: return true
                dismissPreview(touch)
                val rect = rects[touch.spec]
                val releasedInside = rect != null &&
                    RectF(rect).apply { inset(-dp(12), -dp(12)) }.contains(event.getX(index), event.getY(index))
                val quick = SystemClock.uptimeMillis() - touch.downAt <= 450
                phase(touch.spec, if (releasedInside && quick) 2 else 3)
                invalidate()
            }
            MotionEvent.ACTION_CANCEL -> {
                val all = touches.values.toList()
                touches.clear()
                all.forEach { dismissPreview(it); phase(it.spec, 3) }
                invalidate()
            }
        }
        return true
    }

    /** 1 = began, 2 = lifted inside, 3 = cancelled. */
    private fun phase(spec: Spec, phase: Int) {
        if (compact && spec.code == 255) {
            if (phase == 2) {
                releaseKeys()
                functionPage = !functionPage
                slide?.cancel()
                slide = android.animation.ValueAnimator.ofFloat(extProgress, if (functionPage) 1f else 0f).apply {
                    duration = 180
                    interpolator = android.view.animation.DecelerateInterpolator()
                    addUpdateListener { extProgress = it.animatedValue as Float; rects.clear(); requestLayout(); invalidate() }
                    start()
                }
            }
            return
        }
        if (spec.code == screenshotCode) {
            if (phase == 2) {
                releaseKeys()
                // Shift-Command-3: the Mac saves a full-screen screenshot to its Desktop.
                val command = 1 shl 20; val shift = 1 shl 17
                send(227, true, command)
                send(225, true, command or shift)
                send(32, true, command or shift)
                send(32, false, command or shift)
                send(225, false, command)
                send(227, false, 0)
            }
            return
        }
        if (spec.code == 256) {
            if (phase == 2) { releaseKeys(); lockMac() }
            return
        }
        deliver(if (phase == 1) policy.begin(spec.code) else policy.end(spec.code, cancelled = phase == 3))
    }

    private fun deliver(events: List<Stroke>) {
        events.forEach { send(it.code, it.down, it.modifiers) }
        invalidate()
    }

    fun releaseKeys() = deliver(policy.cancel())

    fun setVoiceListening(listening: Boolean) {
        if (voiceListening == listening) return
        voiceListening = listening
        invalidate()
    }

    // ---- Key preview ----
    private fun previewable(spec: Spec) = spec.code in 4..39 || spec.code in 45..56

    private fun showPreview(touch: Touch) {
        if (!previewable(touch.spec) || touch.preview != null) return
        val rect = rects[touch.spec] ?: return
        val width = if (compact) max(dp(38), min(dp(68), rect.width() + dp(4))) else max(dp(60), rect.width() + dp(14))
        val height = if (compact) dp(42) else min(dp(64), max(dp(44), rect.height() + dp(8)))
        val glyph = TextView(context).apply {
            text = legend(touch.spec)
            gravity = Gravity.CENTER
            textSize = 30f
            setTextColor(Color.WHITE)
            background = GradientDrawable().apply { cornerRadius = dp(10); setColor(panelColor) }
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        val origin = IntArray(2)
        getLocationOnScreen(origin)
        touch.preview = PopupWindow(glyph, width.roundToInt(), height.roundToInt(), false).apply {
            isTouchable = false
            elevation = dp(6)
            animationStyle = 0
            showAtLocation(this@MacKeyboardPanel, Gravity.NO_GRAVITY,
                (origin[0] + rect.centerX() - width / 2).roundToInt(),
                (origin[1] + rect.top - (if (compact) dp(5) else -dp(3)) - height).roundToInt())
        }
    }

    private fun dismissPreview(touch: Touch) {
        touch.preview?.dismiss()
        touch.preview = null
    }

    override fun onDetachedFromWindow() {
        touches.values.forEach { dismissPreview(it) }
        touches.clear()
        releaseKeys()
        super.onDetachedFromWindow()
    }
}
