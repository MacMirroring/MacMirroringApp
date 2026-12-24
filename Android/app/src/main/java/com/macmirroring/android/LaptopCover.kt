package com.macmirroring.android

import android.animation.ObjectAnimator
import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Color
import android.view.Gravity
import android.view.animation.AccelerateDecelerateInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import kotlin.math.min

/**
 * The full black cover shown while the laptop layout comes and goes: a copy of the iOS one. "Preparing laptop layout"
 * (laptop icon, spinner), "Restoring layout" (phone icon, spinner) and "Turn your phone to portrait" (a phone that
 * swings upright and back). Sideways while entering it sits centered in the right half, the part you can read when the
 * phone is folded; otherwise it sits at the middle of the upper half. Messages cross-fade in place.
 */
internal class LaptopCover(context: Context) : FrameLayout(context) {
    enum class Mode { PREPARING, RESTORING, TURN }

    private val density = resources.displayMetrics.density
    private fun dp(n: Int) = (n * density).toInt()
    private val content = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL; gravity = Gravity.CENTER_HORIZONTAL }
    private val icon = ImageView(context).apply { scaleType = ImageView.ScaleType.CENTER_INSIDE }
    private val title = TextView(context).apply { setTextColor(Color.WHITE); gravity = Gravity.CENTER; typeface = android.graphics.Typeface.create("sans-serif-medium", android.graphics.Typeface.NORMAL) }
    private val subtitle = TextView(context).apply { setTextColor(Color.argb(179, 255, 255, 255)); textSize = 15f; gravity = Gravity.CENTER }
    private val spinner = ProgressBar(context).apply { indeterminateTintList = android.content.res.ColorStateList.valueOf(Color.WHITE) }
    private var swing: ObjectAnimator? = null
    var mode = Mode.PREPARING
        private set
    /** Sideways and entering: the right half. Otherwise the upper half. */
    var rightHalf = false
        set(value) { field = value; requestLayout() }

    init {
        setBackgroundColor(Color.BLACK)
        isClickable = true
        elevation = dp(20).toFloat()
        content.addView(icon, LinearLayout.LayoutParams(dp(56), dp(56)))
        content.addView(title, LinearLayout.LayoutParams(-2, -2).apply { topMargin = dp(14) })
        content.addView(subtitle, LinearLayout.LayoutParams(-2, -2).apply { topMargin = dp(6) })
        content.addView(spinner, LinearLayout.LayoutParams(dp(28), dp(28)).apply { topMargin = dp(14) })
        addView(content, LayoutParams(-2, -2))
        apply(Mode.PREPARING)
    }

    private fun apply(newMode: Mode) {
        mode = newMode
        swing?.cancel(); swing = null; icon.rotation = 0f
        when (newMode) {
            Mode.PREPARING -> { icon.setImageResource(R.drawable.ic_cover_laptop); title.text = "Preparing laptop layout"; title.textSize = 17f }
            Mode.RESTORING -> { icon.setImageResource(R.drawable.ic_cover_phone); title.text = "Restoring layout"; title.textSize = 17f }
            Mode.TURN -> { icon.setImageResource(R.drawable.ic_cover_phone); title.text = "Turn your phone to portrait"; title.textSize = 20f }
        }
        subtitle.visibility = if (newMode == Mode.TURN) VISIBLE else GONE
        subtitle.text = "The laptop layout needs the phone upright."
        spinner.visibility = if (newMode == Mode.TURN) GONE else VISIBLE
        if (newMode == Mode.TURN) {
            icon.rotation = 90f
            swing = ObjectAnimator.ofFloat(icon, ROTATION, 90f, 0f).apply {
                duration = 1100; repeatCount = ValueAnimator.INFINITE; repeatMode = ValueAnimator.REVERSE
                interpolator = AccelerateDecelerateInterpolator(); start()
            }
        }
    }

    /** Cross-fades to another message in place; nothing slides or tilts. */
    fun setMode(newMode: Mode) {
        if (newMode == mode) return
        content.animate().cancel()
        content.animate().alpha(0f).setDuration(175).withEndAction { apply(newMode); content.animate().alpha(1f).setDuration(175).start() }.start()
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val w = r - l; val h = b - t
        val maxWidth = min(dp(420), if (rightHalf) w / 2 - dp(40) else w - dp(40))
        content.measure(MeasureSpec.makeMeasureSpec(maxWidth, MeasureSpec.AT_MOST), MeasureSpec.makeMeasureSpec(h, MeasureSpec.AT_MOST))
        val cx = if (rightHalf) w * 0.75f else w / 2f
        val cy = if (rightHalf) h / 2f else h * 0.25f
        val left = (cx - content.measuredWidth / 2f).toInt(); val top = (cy - content.measuredHeight / 2f).toInt()
        content.layout(left, top, left + content.measuredWidth, top + content.measuredHeight)
    }

    fun stop() { swing?.cancel(); swing = null }
}
