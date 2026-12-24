package com.macmirroring.android

import android.content.Context
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.content.res.ColorStateList
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.roundToInt

/**
 * The lower half of a half-folded phone: the whole half is a multitouch trackpad. A round button at the bottom
 * right brings up the compact Mac keyboard, flush with the bottom edge; the trackpad stays live above it. One row
 * above the keyboard holds the voice button (when a Mac text field is focused), the Touch Bar style shortcuts
 * and that button. Everything slides up with the keyboard and again with its function rows.
 */
internal class LaptopLowerHalf(
    context: Context,
    private val forwardTouch: (MotionEvent) -> Boolean,
    private val sendKey: (code: Int, down: Boolean, modifiers: Int) -> Unit,
    private val lockMac: () -> Unit,
    private val onVoice: () -> Unit
) : FrameLayout(context) {
    private val density = resources.displayMetrics.density
    private fun dp(n: Int) = (n * density).roundToInt()
    private fun circle(color: Int) = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(color) }
    private val glass = Color.argb(238, 38, 40, 46)

    private val pad = View(context).apply {
        setBackgroundColor(Color.rgb(24, 24, 26))
        contentDescription = "Trackpad"
        setOnTouchListener { _, e -> forwardTouch(e) }
    }
    private var keyboard: MacKeyboardPanel? = null
    private val row = LinearLayout(context).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
    private val mic = ImageButton(context).apply {
        setImageResource(android.R.drawable.ic_btn_speak_now); setColorFilter(Color.WHITE)
        scaleType = android.widget.ImageView.ScaleType.CENTER; contentDescription = "Voice typing"
        background = RippleDrawable(ColorStateList.valueOf(0x33ffffff), circle(glass), null)
        elevation = dp(4).toFloat(); visibility = View.INVISIBLE
        setOnClickListener { performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK); onVoice() }
    }
    private val toggle = ImageButton(context).apply {
        setImageResource(R.drawable.ic_keyboard_toggle); scaleType = android.widget.ImageView.ScaleType.CENTER
        contentDescription = "Show keyboard"
        background = RippleDrawable(ColorStateList.valueOf(0x33ffffff), circle(glass), null)
        elevation = dp(4).toFloat()
        setOnClickListener { performHapticFeedback(HapticFeedbackConstants.CONTEXT_CLICK); toggleKeyboard() }
    }
    private val pillHolder = FrameLayout(context)
    private val pillScroll = HorizontalScrollView(context).apply {
        isHorizontalScrollBarEnabled = false; overScrollMode = OVER_SCROLL_NEVER
        background = GradientDrawable().apply { cornerRadius = dp(24).toFloat(); setColor(glass) }
        elevation = dp(4).toFloat(); clipToOutline = true
    }
    private val pill = LinearLayout(context).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(dp(6), 0, dp(6), 0) }

    var frontApp: String? = null
        set(value) { if (MacShortcut.setName(field) != MacShortcut.setName(value)) { field = value; rebuildPill() } else field = value }
    var fieldFocused = false
        set(value) { field = value; mic.visibility = if (value) View.VISIBLE else View.INVISIBLE }
    val keyboardShown get() = keyboard != null

    init {
        setBackgroundColor(Color.BLACK)
        addView(pad, LayoutParams(-1, -1))
        pillScroll.addView(pill, LayoutParams(-2, dp(44)))
        pillHolder.addView(pillScroll, LayoutParams(-2, dp(44), Gravity.CENTER))
        row.addView(mic, LinearLayout.LayoutParams(dp(48), dp(48)))
        row.addView(pillHolder, LinearLayout.LayoutParams(0, dp(48), 1f).apply { marginStart = dp(8); marginEnd = dp(8) })
        row.addView(toggle, LinearLayout.LayoutParams(dp(48), dp(48)))
        addView(row, LayoutParams(-1, dp(48), Gravity.BOTTOM).apply { leftMargin = dp(12); rightMargin = dp(12); bottomMargin = dp(12) })
        rebuildPill()
    }

    private fun chip(shortcut: MacShortcut) = TextView(context).apply {
        text = shortcut.label; textSize = 13f; setTextColor(if (shortcut.contextual) 0xFF6CB6FF.toInt() else Color.WHITE)
        gravity = Gravity.CENTER; typeface = android.graphics.Typeface.create("sans-serif-medium", android.graphics.Typeface.NORMAL)
        minWidth = dp(44); setPadding(dp(10), 0, dp(10), 0); contentDescription = shortcut.id
        background = RippleDrawable(ColorStateList.valueOf(0x33ffffff), null, GradientDrawable().apply { cornerRadius = dp(20).toFloat(); setColor(Color.WHITE) })
        setOnClickListener { performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP); send(shortcut) }
    }

    private fun send(shortcut: MacShortcut) {
        var flags = 0
        for (code in shortcut.modifiers) { flags = flags or (MacShortcut.BITS[code] ?: 0); sendKey(code, true, flags) }
        sendKey(shortcut.key, true, flags); sendKey(shortcut.key, false, flags)
        for (code in shortcut.modifiers.reversed()) { flags = flags and (MacShortcut.BITS[code] ?: 0).inv(); sendKey(code, false, flags) }
    }

    private fun rebuildPill() {
        pill.removeAllViews()
        MacShortcut.general.forEach { pill.addView(chip(it), LinearLayout.LayoutParams(-2, -1)) }
        val extras = MacShortcut.contextual(frontApp)
        if (extras.isNotEmpty()) {
            pill.addView(View(context).apply { setBackgroundColor(0x55ffffff) }, LinearLayout.LayoutParams(dp(1), dp(22)).apply { marginStart = dp(4); marginEnd = dp(4) })
            extras.forEach { pill.addView(chip(it), LinearLayout.LayoutParams(-2, -1)) }
        }
    }

    /** Sized for the lower half: about 58% of it, within sensible key heights. */
    private fun rowDp(): Int {
        val half = height / density
        return (((half * 0.58f) - 9f) / 4f).coerceIn(56f, 84f).roundToInt()
    }

    fun toggleKeyboard() { if (keyboard == null) showKeyboard() else hideKeyboard() }

    private fun showKeyboard() {
        if (keyboard != null) return
        val panel = MacKeyboardPanel(context, onVoice = onVoice, send = sendKey, lockMac = lockMac).also { it.rowDpOverride = rowDp() }
        keyboard = panel
        panel.addOnLayoutChangeListener { _, _, top, _, bottom, _, _, _, _ -> raiseRow(bottom - top) }
        addView(panel, LayoutParams(-1, -2, Gravity.BOTTOM))
        panel.translationY = dp(300).toFloat()
        panel.animate().translationY(0f).setDuration(220).start()
        toggle.contentDescription = "Show trackpad only"
        raiseRow(panel.baseLayoutHeight)
    }

    private fun hideKeyboard() {
        val panel = keyboard ?: return
        keyboard = null
        toggle.contentDescription = "Show keyboard"
        panel.animate().translationY(dp(300).toFloat()).setDuration(200).withEndAction { removeView(panel) }.start()
        raiseRow(0)
    }

    private fun raiseRow(keyboardHeight: Int) {
        val lp = row.layoutParams as LayoutParams
        val wanted = keyboardHeight + dp(12)
        if (lp.bottomMargin != wanted) { lp.bottomMargin = wanted; row.layoutParams = lp }
    }
}
