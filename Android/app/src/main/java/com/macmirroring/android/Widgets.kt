package com.macmirroring.android

import android.content.Context
import android.graphics.*
import android.view.View
import kotlin.math.sin

/**
 * The sign-off at the bottom of Settings, matching the iPad and iPhone app: a small Golden Gate Bridge with a
 * car crossing every 9 s, fog drifting past the towers and two slow waves. Drawn at 150 x 56 dp. It stands
 * still when animations are turned off in system settings.
 */
class GoldenGateView(context: Context) : View(context) {
    private val orange = Color.rgb(0xC7, 0x38, 0x29)
    private val sun = Color.rgb(0xFF, 0xD6, 0x0A)
    private val water = Color.rgb(0x0A, 0x84, 0xFF)
    private val car = Color.rgb(0x30, 0xB0, 0xC7)
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val start = System.nanoTime()
    private val animated = android.provider.Settings.Global.getFloat(
        context.contentResolver, android.provider.Settings.Global.ANIMATOR_DURATION_SCALE, 1f) > 0f

    private fun withAlpha(color: Int, alpha: Float) = Color.argb((alpha.coerceIn(0f, 1f) * 255).toInt(), Color.red(color), Color.green(color), Color.blue(color))

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val d = resources.displayMetrics.density
        setMeasuredDimension((150 * d).toInt(), (56 * d).toInt())
    }

    override fun onDraw(canvas: Canvas) {
        val time = if (animated) (System.nanoTime() - start) / 1e9 else 3.0
        // Work in the 150 x 56 design space so every number matches the iOS drawing.
        canvas.save()
        canvas.scale(width / 150f, height / 56f)
        val w = 150f; val h = 56f
        val deckY = h * 0.66f
        val towers = floatArrayOf(w * 0.28f, w * 0.72f)
        val towerTop = h * 0.10f

        val pulse = (0.5 + 0.5 * sin(time * 0.8)).toFloat()
        paint.style = Paint.Style.FILL; paint.color = withAlpha(sun, 0.22f + 0.1f * pulse)
        canvas.drawOval(RectF(w * 0.10f, h * 0.06f, w * 0.10f + 22, h * 0.06f + 22), paint)

        paint.style = Paint.Style.STROKE; paint.strokeCap = Paint.Cap.ROUND; paint.strokeJoin = Paint.Join.ROUND; paint.strokeWidth = 1.4f
        for ((index, offset) in listOf(h * 0.84f, h * 0.93f).withIndex()) {
            val wave = Path()
            var x = 0f
            while (x <= w) {
                val y = (offset + sin(x / 9.0 + time * (1.6 + index * 0.5) + index) * 1.4).toFloat()
                if (x == 0f) wave.moveTo(x, y) else wave.lineTo(x, y)
                x += 2f
            }
            paint.color = withAlpha(water, if (index == 0) 0.45f else 0.28f)
            canvas.drawPath(wave, paint)
        }

        val cable = Path()
        cable.moveTo(0f, deckY - 4)
        cable.quadTo(towers[0] * 0.55f, deckY - 4, towers[0], towerTop)
        cable.quadTo(w / 2, deckY - 2, towers[1], towerTop)
        cable.quadTo(towers[1] + (w - towers[1]) * 0.45f, deckY - 4, w, deckY - 4)
        paint.color = orange; paint.strokeWidth = 1.6f
        canvas.drawPath(cable, paint)

        paint.strokeCap = Paint.Cap.BUTT; paint.strokeWidth = 0.7f; paint.color = withAlpha(orange, 0.7f)
        var hx = towers[0] + 6
        while (hx <= towers[1] - 6) {
            val t = (hx - towers[0]) / (towers[1] - towers[0])
            val cableY = towerTop + 2 * t * (1 - t) * (deckY - 2 - towerTop)
            canvas.drawLine(hx, cableY + 1, hx, deckY, paint)
            hx += 6f
        }

        paint.strokeCap = Paint.Cap.ROUND; paint.strokeWidth = 2.6f; paint.color = orange
        canvas.drawLine(0f, deckY, w, deckY, paint)

        paint.strokeCap = Paint.Cap.BUTT
        for (x in towers) {
            paint.strokeWidth = 2.2f
            for (dx in floatArrayOf(-2.6f, 2.6f)) canvas.drawLine(x + dx, towerTop - 1, x + dx, deckY + 5, paint)
            paint.strokeWidth = 1.2f
            for (fraction in floatArrayOf(0f, 0.3f, 0.6f)) {
                val y = towerTop + 5 + (deckY - towerTop - 10) * fraction
                canvas.drawLine(x - 2.6f, y, x + 2.6f, y, paint)
            }
        }

        paint.style = Paint.Style.FILL
        val travel = (time % 9) / 9 * 1.6 - 0.3
        if (travel > -0.1 && travel < 1.1) {
            val x = (w * travel).toFloat()
            paint.color = car
            canvas.drawRoundRect(RectF(x - 4, deckY - 5, x + 4, deckY - 1.4f), 1.5f, 1.5f, paint)
            paint.color = withAlpha(Color.WHITE, 0.7f)
            canvas.drawOval(RectF(x - 3, deckY - 2, x - 1, deckY), paint)
            canvas.drawOval(RectF(x + 1, deckY - 2, x + 3, deckY), paint)
        }

        paint.color = withAlpha(Color.WHITE, 0.22f)
        for ((index, speed) in doubleArrayOf(14.0, 9.0).withIndex()) {
            val x = ((time * speed + index * 70) % (w + 60) - 40).toFloat()
            val top = h * (0.50f + 0.07f * index)
            canvas.drawRoundRect(RectF(x, top, x + 46, top + 6), 3f, 3f, paint)
        }
        canvas.restore()
        if (animated) postInvalidateOnAnimation()
    }
}

/**
 * The picture at the top of a Mac card, matching the iPad and iPhone home screen. Reachable Macs get the
 * small desktop illustration (menu bar, two windows, dock); unreachable ones get a dim gradient with a moon.
 * It is an illustration, not a capture of the Mac's screen.
 */
class MacPreviewView(context: Context) : View(context) {
    var asleep = false
        set(value) { if (field != value) { field = value; invalidate() } }
    /** 1 draws the full 188 dp picture; smaller values draw the same picture scaled down for wide screens. */
    var scale = 1f
    private val density = resources.displayMetrics.density
    private val d get() = density * scale
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(MeasureSpec.getSize(widthMeasureSpec), (188 * d).toInt())
    }

    private fun gradient(w: Float, h: Float, vararg colors: Int) =
        LinearGradient(0f, 0f, w, h, colors, null, Shader.TileMode.CLAMP)

    private fun a(color: Int, alpha: Float) = Color.argb((alpha * 255).toInt(), Color.red(color), Color.green(color), Color.blue(color))

    private fun card(c: Canvas, r: RectF, radius: Float, fill: Int, shadow: Boolean = false) {
        paint.style = Paint.Style.FILL
        paint.color = fill
        if (shadow) paint.setShadowLayer(12f, 0f, 10f, a(Color.rgb(30, 10, 60), 0.35f)) else paint.clearShadowLayer()
        c.drawRoundRect(r, radius, radius, paint)
        paint.clearShadowLayer()
    }

    private fun bar(c: Canvas, x: Float, y: Float, w: Float, height: Float, color: Int) {
        paint.style = Paint.Style.FILL; paint.color = color
        c.drawRoundRect(RectF(x, y, x + w, y + height), height / 2, height / 2, paint)
    }

    override fun onDraw(canvas: Canvas) {
        val w = width / d; val h = height / d
        canvas.save()
        canvas.scale(d, d)
        val shape = Path().apply { addRoundRect(RectF(0f, 0f, w, h), 26f, 26f, Path.Direction.CW) }
        canvas.clipPath(shape)
        paint.style = Paint.Style.FILL
        if (!asleep) {
            paint.shader = gradient(w, h, Color.rgb(0xFF, 0x9D, 0x6C), Color.rgb(0xC8, 0x50, 0x9E), Color.rgb(0x4A, 0x3F, 0xB8))
            canvas.drawRect(0f, 0f, w, h, paint)
            paint.shader = null
            art(canvas, w, h)
        } else {
            paint.shader = gradient(w, h, Color.rgb(0x5A, 0x4A, 0x6A), Color.rgb(0x3A, 0x33, 0x50), Color.rgb(0x26, 0x2A, 0x48))
            canvas.drawRect(0f, 0f, w, h, paint)
            paint.shader = null
            val white = a(Color.WHITE, 0.85f)
            val moon = Path().apply {
                addCircle(w / 2, h / 2 - 14, 15f, Path.Direction.CW)
                op(Path().apply { addCircle(w / 2 + 8, h / 2 - 20, 13f, Path.Direction.CW) }, Path.Op.DIFFERENCE)
            }
            paint.color = white; canvas.drawPath(moon, paint)
            paint.textSize = 15f * 1f; paint.typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
            paint.textAlign = Paint.Align.CENTER
            canvas.drawText("Asleep or offline", w / 2, h / 2 + 30, paint)
            paint.textAlign = Paint.Align.LEFT; paint.typeface = Typeface.DEFAULT
        }
        canvas.restore()
        // Hairline border, drawn unclipped so it keeps its full width.
        canvas.save(); canvas.scale(d, d)
        paint.style = Paint.Style.STROKE; paint.strokeWidth = 1f
        paint.color = a(Color.WHITE, if (asleep) 0.16f else 0.25f)
        canvas.drawRoundRect(RectF(0.5f, 0.5f, w - 0.5f, h - 0.5f), 26f, 26f, paint)
        canvas.restore()
    }

    /** Menu bar, two windows and a dock, in the iOS drawing's coordinates (1 unit = 1 dp). */
    private fun art(c: Canvas, w: Float, h: Float) {
        // Menu bar.
        paint.style = Paint.Style.FILL; paint.color = a(Color.BLACK, 0.28f)
        c.drawRect(0f, 0f, w, 14f, paint)
        paint.color = a(Color.WHITE, 0.8f); c.drawCircle(13f, 7f, 3f, paint)
        bar(c, 22f, 5f, 22f, 4f, a(Color.WHITE, 0.55f))
        bar(c, 50f, 5f, 16f, 4f, a(Color.WHITE, 0.4f))

        // Front window.
        val ink = Color.rgb(40, 30, 80)
        card(c, RectF(26f, 34f, 176f, 130f), 10f, a(Color.WHITE, 0.88f), shadow = true)
        for ((i, hex) in intArrayOf(0xFF5F57, 0xFEBC2E, 0x28C840).withIndex()) {
            paint.style = Paint.Style.FILL; paint.color = Color.rgb(hex shr 16 and 255, hex shr 8 and 255, hex and 255)
            c.drawCircle(26f + 10f + 3.5f + i * 12f, 34f + 8f + 3.5f, 3.5f, paint)
        }
        val inner = 130f
        bar(c, 36f, 59f, inner * 0.70f, 6f, a(ink, 0.25f))
        bar(c, 36f, 73f, inner * 0.85f, 6f, a(ink, 0.18f))
        bar(c, 36f, 87f, inner * 0.50f, 6f, a(ink, 0.18f))

        // Back window, trailing edge.
        val x2 = w - 22f - 110f
        card(c, RectF(x2, 52f, x2 + 110f, 130f), 10f, a(Color.rgb(20, 16, 40), 0.78f), shadow = true)
        bar(c, x2 + 12f, 66f, 86f * 0.60f, 5f, a(Color.WHITE, 0.4f))
        bar(c, x2 + 12f, 79f, 86f * 0.80f, 5f, a(Color.rgb(120, 200, 255), 0.7f))
        bar(c, x2 + 12f, 92f, 86f * 0.45f, 5f, a(Color.WHITE, 0.3f))

        // Dock.
        val dockW = 5 * 18f + 4 * 6f + 20f
        val left = (w - dockW) / 2; val top = h - 8f - 30f
        card(c, RectF(left, top, left + dockW, top + 30f), 14f, a(Color.WHITE, 0.28f))
        paint.style = Paint.Style.STROKE; paint.strokeWidth = 1f; paint.color = a(Color.WHITE, 0.3f)
        c.drawRoundRect(RectF(left + 0.5f, top + 0.5f, left + dockW - 0.5f, top + 29.5f), 14f, 14f, paint)
        for ((i, hex) in intArrayOf(0x4AA8FF, 0xFFD24A, 0x5FD37A, 0xFF7A6B, 0xC9C9D6).withIndex()) {
            paint.style = Paint.Style.FILL; paint.color = Color.rgb(hex shr 16 and 255, hex shr 8 and 255, hex and 255)
            val x = left + 10f + i * 24f
            c.drawRoundRect(RectF(x, top + 6f, x + 18f, top + 24f), 5f, 5f, paint)
        }
    }
}
