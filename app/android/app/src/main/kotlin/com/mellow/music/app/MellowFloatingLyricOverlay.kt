package com.mellow.music.app

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Android 原生桌面悬浮歌词卡片控制器
 *
 * 特性：
 * 1. 基于 WindowManager (TYPE_APPLICATION_OVERLAY / TRANSLUCENT / FLAG_NOT_FOCUSABLE) 绘制圆角双行歌词卡片；
 * 2. 支持上下拖拽定位并持久化坐标，拖拽结束后通过回调通知 Flutter；
 * 3. 未锁定时点击卡片切换顶部迷你微控条（上一首、播放暂停、下一首、字号、锁定、关闭），
 *    并经 onOverlayAction 回调分发动作；
 * 4. 锁定时切换 FLAG_NOT_TOUCHABLE 实现 100% 点击穿透与轻盈半透明背景。
 */
class MellowFloatingLyricOverlay(private val context: Context) {

    companion object {
        private const val PREFS_NAME = "mellow_floating_lyric_prefs"
        private const val KEY_POS_X = "overlay_pos_x"
        private const val KEY_POS_Y = "overlay_pos_y"

        const val ACTION_PREV = "prev"
        const val ACTION_TOGGLE_PLAY = "togglePlay"
        const val ACTION_NEXT = "next"
        const val ACTION_CYCLE_FONT = "cycleFont"
        const val ACTION_LOCK = "lock"
        const val ACTION_CLOSE = "close"
    }

    private val appContext = context.applicationContext
    private val windowManager =
        appContext.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    var onPositionChanged: ((x: Double, y: Double) -> Unit)? = null
    var onOverlayAction: ((action: String) -> Unit)? = null

    private var rootView: LinearLayout? = null
    private var controlBar: LinearLayout? = null
    private var dividerView: View? = null
    private var lyricContainer: LinearLayout? = null
    private var primaryTextView: TextView? = null
    private var secondaryTextView: TextView? = null
    private var playPauseButton: ImageButton? = null
    private var playPauseDrawable: ControlIconDrawable? = null
    private var layoutParams: WindowManager.LayoutParams? = null

    @Volatile
    var isVisible: Boolean = false
        private set

    @Volatile
    var isClickThrough: Boolean = false
        private set

    private var isControlBarExpanded: Boolean = false
    private var isPlayingState: Boolean = false
    private var currentFontSizeSp: Float = 17.5f
    private var currentFontLevel: String = "normal"

    private var currentPrimaryText: String = "润音 · Mellow Music"
    private var currentSecondaryText: String = "等待播放歌曲"
    private var currentTrackTitle: String = ""
    private var currentTrackArtist: String = ""

    fun canDrawOverlays(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            Settings.canDrawOverlays(appContext)
        } else {
            true
        }
    }

    fun show(): Boolean {
        if (!canDrawOverlays()) {
            return false
        }
        runOnMain {
            if (rootView == null) {
                createOverlayViews()
            }
            val view = rootView ?: return@runOnMain
            val params = layoutParams ?: return@runOnMain
            if (view.parent == null) {
                try {
                    windowManager.addView(view, params)
                    isVisible = true
                } catch (_: Throwable) {
                    isVisible = false
                    return@runOnMain
                }
            } else {
                view.visibility = View.VISIBLE
                isVisible = true
            }
            applyVisualStyle()
            refreshLyricTexts()
            refreshPlayPauseIcon()
        }
        return true
    }

    fun hide() {
        runOnMain {
            val view = rootView
            if (view != null && view.parent != null) {
                try {
                    windowManager.removeViewImmediate(view)
                } catch (_: Throwable) {
                    try {
                        windowManager.removeView(view)
                    } catch (_: Throwable) {}
                }
            }
            isVisible = false
            isControlBarExpanded = false
            controlBar?.visibility = View.GONE
            dividerView?.visibility = View.GONE
        }
    }

    fun destroy() {
        runOnMain {
            hideInternal()
            rootView = null
            controlBar = null
            dividerView = null
            lyricContainer = null
            primaryTextView = null
            secondaryTextView = null
            playPauseButton = null
            playPauseDrawable = null
            layoutParams = null
        }
    }

    fun setClickThrough(enabled: Boolean) {
        runOnMain {
            isClickThrough = enabled
            if (enabled) {
                isControlBarExpanded = false
                controlBar?.visibility = View.GONE
                dividerView?.visibility = View.GONE
            }
            layoutParams?.let { params ->
                params.flags = buildWindowFlags(enabled)
                safeUpdateLayout()
            }
            applyVisualStyle()
        }
    }

    fun setPlaying(isPlaying: Boolean) {
        runOnMain {
            if (isPlayingState == isPlaying) return@runOnMain
            isPlayingState = isPlaying
            refreshPlayPauseIcon()
        }
    }

    fun updateLyric(
        currentLine: String,
        nextLine: String,
        title: String,
        artist: String
    ) {
        runOnMain {
            val primary = currentLine.trim()
            val secondary = nextLine.trim()
            currentTrackTitle = title.trim()
            currentTrackArtist = artist.trim()

            currentPrimaryText = when {
                primary.isNotEmpty() -> primary
                currentTrackTitle.isNotEmpty() -> {
                    if (currentTrackArtist.isEmpty()) currentTrackTitle
                    else "$currentTrackTitle · $currentTrackArtist"
                }
                else -> "润音 · Mellow Music"
            }

            currentSecondaryText = when {
                secondary.isNotEmpty() -> secondary
                currentTrackTitle.isNotEmpty() && primary.isNotEmpty() -> {
                    if (currentTrackArtist.isEmpty()) currentTrackTitle
                    else "$currentTrackTitle - $currentTrackArtist"
                }
                else -> ""
            }

            refreshLyricTexts()
        }
    }

    fun setFontSize(fontSize: Float?, level: String?) {
        runOnMain {
            val normalizedLevel = level?.lowercase()?.trim()
            if (normalizedLevel == "normal" || normalizedLevel == "large" || normalizedLevel == "xlarge") {
                currentFontLevel = normalizedLevel
            } else if (fontSize != null) {
                currentFontLevel = when {
                    fontSize >= 23.0f -> "xlarge"
                    fontSize >= 19.5f -> "large"
                    else -> "normal"
                }
            }

            val resolvedSize = if (fontSize != null && fontSize > 10f) {
                fontSize
            } else {
                when (currentFontLevel) {
                    "xlarge" -> 22.0f
                    "large" -> 19.5f
                    else -> 17.0f
                }
            }
            currentFontSizeSp = resolvedSize.coerceIn(13f, 30f)

            primaryTextView?.setTextSize(TypedValue.COMPLEX_UNIT_SP, currentFontSizeSp)
            secondaryTextView?.setTextSize(
                TypedValue.COMPLEX_UNIT_SP,
                max(12f, currentFontSizeSp * 0.76f)
            )

            layoutParams?.let { params ->
                val (screenW, screenH) = getScreenBounds()
                val newWidth = computeCardWidthPx(screenW)
                val deltaX = (params.width - newWidth) / 2
                params.width = newWidth
                params.x = (params.x + deltaX).coerceIn(dp(8), max(dp(8), screenW - newWidth - dp(8)))
                params.y = params.y.coerceIn(dp(24), max(dp(24), screenH - dp(96)))
                safeUpdateLayout()
            }
        }
    }

    fun cycleFontLevel() {
        val nextLevel = when (currentFontLevel) {
            "normal" -> "large"
            "large" -> "xlarge"
            else -> "normal"
        }
        setFontSize(null, nextLevel)
    }

    fun setPosition(x: Double, y: Double) {
        runOnMain {
            val (screenW, screenH) = getScreenBounds()
            val params = layoutParams ?: buildInitialLayoutParams()
            layoutParams = params

            val cardWidth = if (params.width > 0) params.width else computeCardWidthPx(screenW)
            val cardHeight = rootView?.height?.takeIf { it > 0 } ?: dp(88)
            val maxX = max(0, screenW - cardWidth)
            val maxY = max(dp(24), screenH - cardHeight)

            params.x = x.roundToInt().coerceIn(0, maxX)
            params.y = y.roundToInt().coerceIn(dp(24), maxY)
            persistPosition(params.x, params.y)
            safeUpdateLayout()
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun createOverlayViews() {
        val (screenW, _) = getScreenBounds()
        val params = buildInitialLayoutParams(screenW)
        layoutParams = params

        val root = LinearLayout(appContext).apply {
            orientation = LinearLayout.VERTICAL
            clipToPadding = false
            clipChildren = true
        }
        rootView = root

        // 顶部迷你微控条（默认隐藏，点击卡片展开）
        val bar = LinearLayout(appContext).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
            setPadding(dp(10), dp(6), dp(10), dp(4))
            visibility = if (isControlBarExpanded && !isClickThrough) View.VISIBLE else View.GONE
        }
        controlBar = bar

        val prevBtn = createControlButton(ACTION_PREV, "上一首")
        val playDrawable = ControlIconDrawable(ACTION_TOGGLE_PLAY, isPlayingState, Color.WHITE)
        playPauseDrawable = playDrawable
        val toggleBtn = createControlButton(ACTION_TOGGLE_PLAY, "播放或暂停", customDrawable = playDrawable)
        playPauseButton = toggleBtn
        val nextBtn = createControlButton(ACTION_NEXT, "下一首")
        val fontBtn = createControlButton(ACTION_CYCLE_FONT, "切换字号")
        val lockBtn = createControlButton(ACTION_LOCK, "锁定穿透")
        val closeBtn = createControlButton(ACTION_CLOSE, "关闭悬浮歌词")

        bar.addView(prevBtn)
        bar.addView(toggleBtn)
        bar.addView(nextBtn)
        bar.addView(fontBtn)
        bar.addView(lockBtn)
        bar.addView(closeBtn)
        root.addView(
            bar,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        val divider = View(appContext).apply {
            setBackgroundColor(0x26FFFFFF)
            visibility = bar.visibility
        }
        dividerView = divider
        root.addView(
            divider,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                max(1, dp(1))
            ).apply {
                leftMargin = dp(16)
                rightMargin = dp(16)
            }
        )

        // 双行歌词主体区域
        val container = LinearLayout(appContext).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            setPadding(dp(16), dp(10), dp(16), dp(11))
        }
        lyricContainer = container

        val primary = TextView(appContext).apply {
            gravity = Gravity.CENTER
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(0xFFF5FAFF.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, currentFontSizeSp)
            setShadowLayer(6f, 0f, 1.5f, 0xCC000000.toInt())
        }
        primaryTextView = primary
        container.addView(
            primary,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        val secondary = TextView(appContext).apply {
            gravity = Gravity.CENTER
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(0xD2CBD5E1.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, max(12f, currentFontSizeSp * 0.76f))
            setShadowLayer(4f, 0f, 1f, 0xAA000000.toInt())
        }
        secondaryTextView = secondary
        container.addView(
            secondary,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(3)
            }
        )

        root.addView(
            container,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        val touchSlop = ViewConfiguration.get(appContext).scaledTouchSlop
        var downRawX = 0f
        var downRawY = 0f
        var startParamX = 0
        var startParamY = 0
        var isDragging = false

        container.setOnTouchListener { _, event ->
            if (isClickThrough) return@setOnTouchListener false
            val currentParams = layoutParams ?: return@setOnTouchListener false

            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downRawX = event.rawX
                    downRawY = event.rawY
                    startParamX = currentParams.x
                    startParamY = currentParams.y
                    isDragging = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = event.rawX - downRawX
                    val dy = event.rawY - downRawY
                    if (!isDragging && (abs(dx) > touchSlop || abs(dy) > touchSlop)) {
                        isDragging = true
                    }
                    if (isDragging) {
                        val (sw, sh) = getScreenBounds()
                        val cardW = root.width.takeIf { it > 0 } ?: currentParams.width
                        val cardH = root.height.takeIf { it > 0 } ?: dp(88)
                        val minX = dp(4)
                        val maxX = max(minX, sw - cardW - dp(4))
                        val minY = dp(24)
                        val maxY = max(minY, sh - cardH - dp(16))

                        currentParams.x = (startParamX + dx.roundToInt()).coerceIn(minX, maxX)
                        currentParams.y = (startParamY + dy.roundToInt()).coerceIn(minY, maxY)
                        safeUpdateLayout()
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    if (isDragging) {
                        persistPosition(currentParams.x, currentParams.y)
                        onPositionChanged?.invoke(
                            currentParams.x.toDouble(),
                            currentParams.y.toDouble()
                        )
                    } else {
                        toggleControlBar()
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    if (isDragging) {
                        persistPosition(currentParams.x, currentParams.y)
                        onPositionChanged?.invoke(
                            currentParams.x.toDouble(),
                            currentParams.y.toDouble()
                        )
                    }
                    true
                }
                else -> false
            }
        }
    }

    private fun createControlButton(
        action: String,
        description: String,
        customDrawable: ControlIconDrawable? = null
    ): ImageButton {
        val drawable = customDrawable ?: ControlIconDrawable(action, false, 0xF2F8FAFC.toInt())
        val buttonBg = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(0x18FFFFFF)
        }
        return ImageButton(appContext).apply {
            contentDescription = description
            background = buttonBg
            scaleType = ImageView.ScaleType.CENTER_INSIDE
            setImageDrawable(drawable)
            setPadding(dp(7), dp(7), dp(7), dp(7))
            layoutParams = LinearLayout.LayoutParams(dp(34), dp(34)).apply {
                marginStart = dp(4)
                marginEnd = dp(4)
            }
            setOnClickListener {
                onOverlayAction?.invoke(action)
            }
        }
    }

    private fun toggleControlBar() {
        if (isClickThrough) return
        isControlBarExpanded = !isControlBarExpanded
        val vis = if (isControlBarExpanded) View.VISIBLE else View.GONE
        controlBar?.visibility = vis
        dividerView?.visibility = vis
        refreshPlayPauseIcon()
    }

    private fun applyVisualStyle() {
        val root = rootView ?: return
        val bg = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dp(18).toFloat()
            if (isClickThrough) {
                // 锁定穿透态：半透明轻盈底板，降低对底层应用的视觉遮挡
                setColor(0x420A0E16)
                setStroke(dp(1), 0x1AFFFFFF)
            } else {
                orientation = GradientDrawable.Orientation.TOP_BOTTOM
                colors = intArrayOf(0xDC141822.toInt(), 0xCC0C1018.toInt())
                setStroke(dp(1), 0x4494A3B8)
            }
        }
        root.background = bg

        primaryTextView?.setTextColor(
            if (isClickThrough) 0xEBF8FAFC.toInt() else 0xFFF5FAFF.toInt()
        )
        secondaryTextView?.setTextColor(
            if (isClickThrough) 0xB8CBD5E1.toInt() else 0xD2CBD5E1.toInt()
        )
    }

    private fun refreshLyricTexts() {
        primaryTextView?.text = currentPrimaryText
        secondaryTextView?.apply {
            text = currentSecondaryText
            visibility = if (currentSecondaryText.isEmpty()) View.GONE else View.VISIBLE
        }
    }

    private fun refreshPlayPauseIcon() {
        playPauseDrawable?.isPlaying = isPlayingState
        playPauseButton?.invalidate()
        playPauseButton?.contentDescription = if (isPlayingState) "暂停" else "播放"
    }

    private fun buildInitialLayoutParams(screenWidthOverride: Int? = null): WindowManager.LayoutParams {
        val (screenW, screenH) = getScreenBounds()
        val effectiveW = screenWidthOverride ?: screenW
        val cardWidth = computeCardWidthPx(effectiveW)

        val defaultX = max(dp(8), (effectiveW - cardWidth) / 2)
        val defaultY = max(dp(48), (screenH * 0.12f).roundToInt())

        val savedX = if (prefs.contains(KEY_POS_X)) {
            prefs.getInt(KEY_POS_X, defaultX)
        } else {
            defaultX
        }
        val savedY = if (prefs.contains(KEY_POS_Y)) {
            prefs.getInt(KEY_POS_Y, defaultY)
        } else {
            defaultY
        }

        val clampedX = savedX.coerceIn(dp(4), max(dp(4), effectiveW - cardWidth - dp(4)))
        val clampedY = savedY.coerceIn(dp(24), max(dp(24), screenH - dp(96)))

        val windowType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }

        return WindowManager.LayoutParams(
            cardWidth,
            WindowManager.LayoutParams.WRAP_CONTENT,
            windowType,
            buildWindowFlags(isClickThrough),
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = clampedX
            y = clampedY
        }
    }

    private fun buildWindowFlags(clickThrough: Boolean): Int {
        var flags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
        if (clickThrough) {
            flags = flags or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
        }
        return flags
    }

    private fun computeCardWidthPx(screenWidthPx: Int): Int {
        val maxCap = when (currentFontLevel) {
            "xlarge" -> dp(460)
            "large" -> dp(420)
            else -> dp(380)
        }
        val sideMargin = when (currentFontLevel) {
            "xlarge" -> dp(16)
            "large" -> dp(24)
            else -> dp(32)
        }
        return min(maxCap, max(dp(220), screenWidthPx - sideMargin))
    }

    private fun getScreenBounds(): Pair<Int, Int> {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bounds = windowManager.currentWindowMetrics.bounds
            bounds.width() to bounds.height()
        } else {
            val dm = appContext.resources.displayMetrics
            dm.widthPixels to dm.heightPixels
        }
    }

    private fun safeUpdateLayout() {
        val view = rootView ?: return
        val params = layoutParams ?: return
        if (view.parent == null) return
        try {
            windowManager.updateViewLayout(view, params)
        } catch (_: Throwable) {}
    }

    private fun hideInternal() {
        val view = rootView
        if (view != null && view.parent != null) {
            try {
                windowManager.removeViewImmediate(view)
            } catch (_: Throwable) {
                try {
                    windowManager.removeView(view)
                } catch (_: Throwable) {}
            }
        }
        isVisible = false
        isControlBarExpanded = false
        controlBar?.visibility = View.GONE
        dividerView?.visibility = View.GONE
    }

    private fun persistPosition(x: Int, y: Int) {
        prefs.edit().putInt(KEY_POS_X, x).putInt(KEY_POS_Y, y).apply()
    }

    private fun dp(value: Int): Int {
        return (value * appContext.resources.displayMetrics.density).roundToInt()
    }

    private fun runOnMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }

    /**
     * 自绘矢量控制图标：无需额外 XML drawable 资产，全 DPI 锐利抗锯齿渲染
     */
    private class ControlIconDrawable(
        private val type: String,
        var isPlaying: Boolean,
        private val iconColor: Int
    ) : Drawable() {

        private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = iconColor
            style = Paint.Style.FILL
        }

        private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = iconColor
            style = Paint.Style.STROKE
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }

        private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = iconColor
            textAlign = Paint.Align.CENTER
            typeface = Typeface.DEFAULT_BOLD
        }

        override fun draw(canvas: Canvas) {
            val b = bounds
            val w = b.width().toFloat()
            val h = b.height().toFloat()
            if (w <= 0f || h <= 0f) return

            val cx = b.left + w / 2f
            val cy = b.top + h / 2f
            val s = min(w, h) * 0.68f
            strokePaint.strokeWidth = max(2f, s * 0.13f)

            when (type) {
                ACTION_PREV -> {
                    val barX = cx - s * 0.36f
                    canvas.drawLine(barX, cy - s * 0.34f, barX, cy + s * 0.34f, strokePaint)
                    val path = Path().apply {
                        moveTo(cx - s * 0.22f, cy)
                        lineTo(cx + s * 0.36f, cy - s * 0.34f)
                        lineTo(cx + s * 0.36f, cy + s * 0.34f)
                        close()
                    }
                    canvas.drawPath(path, fillPaint)
                }
                ACTION_NEXT -> {
                    val barX = cx + s * 0.36f
                    canvas.drawLine(barX, cy - s * 0.34f, barX, cy + s * 0.34f, strokePaint)
                    val path = Path().apply {
                        moveTo(cx + s * 0.22f, cy)
                        lineTo(cx - s * 0.36f, cy - s * 0.34f)
                        lineTo(cx - s * 0.36f, cy + s * 0.34f)
                        close()
                    }
                    canvas.drawPath(path, fillPaint)
                }
                ACTION_TOGGLE_PLAY -> {
                    if (isPlaying) {
                        val offset = s * 0.22f
                        canvas.drawLine(cx - offset, cy - s * 0.34f, cx - offset, cy + s * 0.34f, strokePaint)
                        canvas.drawLine(cx + offset, cy - s * 0.34f, cx + offset, cy + s * 0.34f, strokePaint)
                    } else {
                        val path = Path().apply {
                            moveTo(cx - s * 0.26f, cy - s * 0.38f)
                            lineTo(cx + s * 0.38f, cy)
                            lineTo(cx - s * 0.26f, cy + s * 0.38f)
                            close()
                        }
                        canvas.drawPath(path, fillPaint)
                    }
                }
                ACTION_CYCLE_FONT -> {
                    textPaint.textSize = s * 0.78f
                    val fm = textPaint.fontMetrics
                    val textY = cy - (fm.ascent + fm.descent) / 2f
                    canvas.drawText("Aa", cx, textY, textPaint)
                }
                ACTION_LOCK -> {
                    val bodyTop = cy - s * 0.04f
                    val bodyRect = RectF(
                        cx - s * 0.34f,
                        bodyTop,
                        cx + s * 0.34f,
                        cy + s * 0.42f
                    )
                    canvas.drawRoundRect(bodyRect, s * 0.1f, s * 0.1f, strokePaint)
                    val shackleRect = RectF(
                        cx - s * 0.22f,
                        cy - s * 0.42f,
                        cx + s * 0.22f,
                        bodyTop + s * 0.08f
                    )
                    canvas.drawArc(shackleRect, 180f, 180f, false, strokePaint)
                }
                ACTION_CLOSE -> {
                    val d = s * 0.30f
                    canvas.drawLine(cx - d, cy - d, cx + d, cy + d, strokePaint)
                    canvas.drawLine(cx + d, cy - d, cx - d, cy + d, strokePaint)
                }
            }
        }

        override fun setAlpha(alpha: Int) {
            fillPaint.alpha = alpha
            strokePaint.alpha = alpha
            textPaint.alpha = alpha
        }

        override fun setColorFilter(colorFilter: ColorFilter?) {
            fillPaint.colorFilter = colorFilter
            strokePaint.colorFilter = colorFilter
            textPaint.colorFilter = colorFilter
        }

        @Deprecated("Deprecated in Java")
        override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
    }
}
