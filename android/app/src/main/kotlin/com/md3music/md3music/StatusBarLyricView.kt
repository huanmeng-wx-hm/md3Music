package com.md3music.md3music

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.os.SystemClock
import android.view.View
import kotlin.math.abs
import kotlin.math.min

/**
 * 酷狗式单行状态栏歌词画笔。所有尺寸/位置由 FloatingLyricService 设置；
 * 本 View 无背景、不消费触摸。
 *
 * 在官方 6.5.0 实现基础上扩展：连续字号、自定义文字颜色、文本描边、
 * 居左对齐、由服务侧控制的可见性（播放页隐藏 / 暂停隐藏）。
 */
internal class StatusBarLyricView(context: Context) : View(context) {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        color = Color.rgb(91, 200, 255)
        textAlign = Paint.Align.LEFT
    }
    /** 描边专用：只画轮廓，不参与逐字二分色，避免 clip 叠加出双层色块。 */
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.SUBPIXEL_TEXT_FLAG).apply {
        typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        style = Paint.Style.STROKE
        strokeJoin = Paint.Join.ROUND
        textAlign = Paint.Align.LEFT
    }
    private var line = ""
    private var words: List<WordTiming> = emptyList()
    private var basePositionMs = 0L
    private var baseElapsedMs = 0L
    private var playing = false
    private var scrollX = 0f
    private var lastFrameElapsed = 0L
    private var fontDp = 13f
    private var sungColor = 0xFF5BC8FF.toInt()
    private var unsungColor = 0xFF9EDEFF.toInt()
    private var outline = false
    private var alignLeft = false
    private var shown = true

    init {
        setWillNotDraw(false)
        isClickable = false
        setFontDp(fontDp)
    }

    fun setFontDp(value: Float) {
        fontDp = value.coerceIn(8f, 24f)
        // 酷狗 BaseLyricView 用 density 换算的整数像素，不是 scaledDensity(sp)。
        paint.textSize = (fontDp * resources.displayMetrics.density).toInt().toFloat()
        strokePaint.textSize = paint.textSize
        strokePaint.strokeWidth = (resources.displayMetrics.density * 1.2f).coerceAtLeast(1f)
        paint.typeface = Typeface.create(Typeface.DEFAULT, Typeface.BOLD)
        strokePaint.typeface = paint.typeface
        scrollX = 0f
        invalidate()
    }

    /** 颜色 / 描边 / 对齐一次性下发；未唱色由主色与白色混合派生。 */
    fun setAppearance(color: Int, outlineEnabled: Boolean, leftAlign: Boolean) {
        sungColor = color or 0xFF000000.toInt()
        unsungColor = blendWithWhite(sungColor, 0.45f)
        // 描边取与文字亮度相反的对比色，浅色字用黑边、深色字用白边。
        val luminance = (Color.red(sungColor) * 299 +
            Color.green(sungColor) * 587 + Color.blue(sungColor) * 114) / 1000
        strokePaint.color = if (luminance > 150) 0x99000000.toInt() else 0x99FFFFFF.toInt()
        outline = outlineEnabled
        alignLeft = leftAlign
        scrollX = 0f
        invalidate()
    }

    private fun blendWithWhite(color: Int, ratio: Float): Int {
        val r = (Color.red(color) + (255 - Color.red(color)) * ratio).toInt()
        val g = (Color.green(color) + (255 - Color.green(color)) * ratio).toInt()
        val b = (Color.blue(color) + (255 - Color.blue(color)) * ratio).toInt()
        return Color.argb(255, r.coerceIn(0, 255), g.coerceIn(0, 255), b.coerceIn(0, 255))
    }

    /** 服务侧统一门控（播放页隐藏 + 暂停隐藏）；隐藏时停掉自续重绘。 */
    fun setShown(value: Boolean) {
        if (shown == value) return
        shown = value
        if (!value) lastFrameElapsed = 0L
        invalidate()
    }

    fun setLine(text: String, wordTimings: List<WordTiming>, positionMs: Long, isPlaying: Boolean) {
        val changed = line != text || words != wordTimings
        line = text
        words = wordTimings
        basePositionMs = positionMs
        baseElapsedMs = SystemClock.elapsedRealtime()
        playing = isPlaying
        if (changed) scrollX = 0f
        lastFrameElapsed = 0L
        invalidate()
    }

    fun syncPosition(positionMs: Long, isPlaying: Boolean) {
        val predicted = estimatePositionMs()
        if (!isPlaying || !playing || abs(positionMs - predicted) > 150L) {
            basePositionMs = positionMs
            baseElapsedMs = SystemClock.elapsedRealtime()
        }
        playing = isPlaying
        if (!isPlaying) lastFrameElapsed = 0L
        invalidate()
    }

    fun setPlaying(isPlaying: Boolean) {
        basePositionMs = estimatePositionMs()
        baseElapsedMs = SystemClock.elapsedRealtime()
        playing = isPlaying
        if (!isPlaying) lastFrameElapsed = 0L
        invalidate()
    }

    private fun estimatePositionMs(): Long =
        if (playing) basePositionMs + (SystemClock.elapsedRealtime() - baseElapsedMs)
        else basePositionMs

    private fun sungWidth(): Float {
        if (words.isEmpty()) return paint.measureText(line)
        val pos = estimatePositionMs()
        var px = 0f
        for (w in words) {
            val width = paint.measureText(w.text)
            val ratio = if (w.durMs <= 0L) {
                if (pos >= w.startMs) 1f else 0f
            } else {
                ((pos - w.startMs).toFloat() / w.durMs).coerceIn(0f, 1f)
            }
            px += width * ratio
            if (ratio < 1f) break
        }
        return px.coerceIn(0f, paint.measureText(line))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (!shown || line.isEmpty() || width <= 0 || height <= 0) return
        val w = width.toFloat()
        val h = height.toFloat()
        val textW = paint.measureText(line)
        if (textW <= 0f) return
        val inset = resources.displayMetrics.density * 2f
        val usableW = (w - inset * 2f).coerceAtLeast(1f)
        val now = SystemClock.elapsedRealtime()
        val sung = sungWidth()

        // 当前字保持在窗口 55% 附近；无字时间戳（LRC）时 600ms 后慢速跑马灯。
        val maxScroll = (textW - usableW).coerceAtLeast(0f)
        val target = if (maxScroll == 0f) 0f else if (words.isNotEmpty()) {
            (sung - usableW * 0.55f).coerceIn(0f, maxScroll)
        } else {
            val sinceLine = if (playing) now - baseElapsedMs else 0L
            (((sinceLine - 600L).coerceAtLeast(0L)) *
                resources.displayMetrics.density * 25f / 1000f).coerceIn(0f, maxScroll)
        }
        val dt = if (lastFrameElapsed == 0L) 0L else (now - lastFrameElapsed).coerceIn(0L, 100L)
        lastFrameElapsed = now
        scrollX = if (dt == 0L) target else scrollX +
            (target - scrollX) * min(1f, dt.toFloat() / 110f)
        if (maxScroll == 0f) scrollX = 0f

        val baseline = h / 2f - (paint.ascent() + paint.descent()) / 2f
        // 居左对齐：短文本也贴左边；否则在设定宽度内居中。
        val x = if (alignLeft) inset - scrollX
        else if (textW <= usableW) (w - textW) / 2f else inset - scrollX
        val save = canvas.save()
        canvas.clipRect(inset, 0f, w - inset, h)
        if (outline) canvas.drawText(line, x, baseline, strokePaint)
        paint.color = if (words.isEmpty()) sungColor else unsungColor
        canvas.drawText(line, x, baseline, paint)
        if (words.isNotEmpty() && sung > 0f) {
            val colorSave = canvas.save()
            canvas.clipRect(x, 0f, x + sung, h)
            paint.color = sungColor
            canvas.drawText(line, x, baseline, paint)
            canvas.restoreToCount(colorSave)
        }
        canvas.restoreToCount(save)
        if (shown && playing && FloatingLyricService.screenOn &&
            (maxScroll > 0.5f || (words.isNotEmpty() && sung < textW))) {
            postInvalidateDelayed(32L)
        }
    }
}
