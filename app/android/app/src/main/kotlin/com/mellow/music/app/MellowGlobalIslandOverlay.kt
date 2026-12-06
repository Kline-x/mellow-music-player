package com.mellow.music.app

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.BitmapShader
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.Shader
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
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowInsets
import android.view.WindowManager
import android.view.animation.LinearInterpolator
import android.view.animation.PathInterpolator
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.Space
import android.widget.TextView
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * 跨应用系统级悬浮原子岛引擎（vivo / 全品牌免 Root 兜底全局悬浮胶囊与展开播控大卡）
 *
 * 核心设计：
 * 1. 基于 WindowManager (TYPE_APPLICATION_OVERLAY / TRANSLUCENT) +
 *    FLAG_NOT_FOCUSABLE | FLAG_LAYOUT_IN_SCREEN | FLAG_LAYOUT_NO_LIMITS | FLAG_WATCH_OUTSIDE_TOUCH；
 * 2. 精确读取系统状态栏高度（WindowInsets.Type.statusBars() + status_bar_height）与 DisplayCutout，
 *    将锚点 anchorY 置于 max(statusBarInsetTop, cutoutSafeTop) + 4dp，彻底避开免 Root 系统 StatusBar 图层触摸拦截，
 *    同时保持横竖屏自适应与零遮挡状态栏/挖孔；
 * 3. 紧凑胶囊态（宽 min(screenWidthDp - 40dp, 256dp) × 高 36dp，#F20B0D12 黑曜圆角 + #29FFFFFF 细描边）：
 *    左侧匀速旋转圆形封面（无封面自绘黑胶圆盘）、中间单行实时歌词（无词回退歌名，切句 120ms 轻柔过渡）、
 *    右侧四柱动态声波律动；短按展开大卡，长按直接唤回润音主界面；
 * 4. 展开大卡态（宽 min(screenW - 24dp, 360dp)，圆角 26dp）：
 *    52dp 圆角封面 + 歌名/歌手 + 打开润音/收起按钮 + 单行实时高亮歌词 + 可拖拽定位进度条 + 底部居中播控；
 *    支持外部点击 (ACTION_OUTSIDE)、上滑手势或 5000ms 无交互自动平滑收起；
 * 5. 严格零耗电守卫：窗口隐藏或 !isPlaying 时 100% 停止所有 ValueAnimator 与定时回调。
 */
class MellowGlobalIslandOverlay(private val context: Context) {

    companion object {
        const val ACTION_PREV = "prev"
        const val ACTION_TOGGLE_PLAY = "togglePlay"
        const val ACTION_NEXT = "next"
        const val ACTION_OPEN_APP = "openApp"

        private const val AUTO_COLLAPSE_DELAY_MS = 5000L
        private const val EXPAND_ANIM_DURATION_MS = 340L
        private const val COLLAPSE_ANIM_DURATION_MS = 260L
        private const val CAPSULE_TEXT_FADE_DURATION_MS = 120L
        private const val CAPSULE_MAX_WIDTH_DP = 256
        private const val CAPSULE_MIN_WIDTH_DP = 160
        private const val CAPSULE_SIDE_MARGIN_DP = 40
        private const val CAPSULE_HEIGHT_DP = 36
        private const val CARD_MAX_WIDTH_DP = 360
        private const val CARD_CORNER_DP = 26
        private const val CARD_SIDE_MARGIN_DP = 24
        private const val DEFAULT_NO_CUTOUT_TOP_DP = 6
    }

    private data class CutoutMetrics(
        val anchorY: Int,
        val hasCenterCutout: Boolean,
        val centerCutoutWidthPx: Int,
        val safeContentTopPadPx: Int
    )

    private val appContext = context.applicationContext
    private val windowManager =
        appContext.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val mainHandler = Handler(Looper.getMainLooper())

    var onAction: ((action: String) -> Unit)? = null
    var onSeekTo: ((positionMs: Long) -> Unit)? = null

    private var rootView: IslandRootFrame? = null
    private var containerFrame: FrameLayout? = null
    private var containerBackground: GradientDrawable? = null
    private var capsuleView: LinearLayout? = null
    private var capsuleDiscView: CoverDiscView? = null
    private var capsuleTitleView: TextView? = null
    private var capsuleCutoutSpacer: Space? = null
    private var capsuleWaveformView: WaveformBarsView? = null

    private var expandedView: LinearLayout? = null
    private var expandedTopSpacer: Space? = null
    private var expandedCoverView: RoundedCoverView? = null
    private var expandedTitleView: TextView? = null
    private var expandedArtistView: TextView? = null
    private var expandedLyricView: TextView? = null
    private var expandedSeekBar: SeekProgressBarView? = null
    private var expandedPosText: TextView? = null
    private var expandedDurText: TextView? = null
    private var expandedPlayPauseButton: ImageButton? = null
    private var expandedPlayPauseDrawable: IslandIconDrawable? = null

    private var layoutParams: WindowManager.LayoutParams? = null
    private var morphAnimator: ValueAnimator? = null
    private var discAnimator: ValueAnimator? = null
    private var waveAnimator: ValueAnimator? = null
    private var capsuleTextAnimator: ValueAnimator? = null

    private var isSeekingByUser: Boolean = false
    private var isCapsuleLongPressed: Boolean = false
    private var currentTitle: String = "润音 Mellow Music"
    private var currentArtist: String = ""
    private var currentAlbum: String = ""
    private var currentLyric: String = ""
    private var currentCoverBitmap: Bitmap? = null
    private var currentDurationMs: Long = 0L
    private var currentPositionMs: Long = 0L
    private var isPlayingState: Boolean = false

    private var capsuleWidthPx: Int = dp(CAPSULE_MAX_WIDTH_DP)
    private var capsuleHeightPx: Int = dp(CAPSULE_HEIGHT_DP)
    private var cardWidthPx: Int = dp(CARD_MAX_WIDTH_DP)
    private var currentCutoutMetrics: CutoutMetrics = CutoutMetrics(
        anchorY = dp(DEFAULT_NO_CUTOUT_TOP_DP),
        hasCenterCutout = false,
        centerCutoutWidthPx = 0,
        safeContentTopPadPx = 0
    )

    @Volatile
    var isVisible: Boolean = false
        private set

    @Volatile
    var isExpanded: Boolean = false
        private set

    private val autoCollapseRunnable = Runnable {
        if (isVisible && isExpanded && !isSeekingByUser) {
            collapseToCapsule()
        }
    }

    private val longPressRunnable = Runnable {
        if (!isExpanded && isVisible && canDrawOverlays()) {
            isCapsuleLongPressed = true
            capsuleView?.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            onAction?.invoke(ACTION_OPEN_APP)
        }
    }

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
            if (!canDrawOverlays()) {
                return@runOnMain
            }
            if (rootView == null) {
                createOverlayViews()
            }
            recomputeGeometry()
            applyGeometryToViews()
            val view = rootView ?: return@runOnMain
            val params = layoutParams ?: return@runOnMain

            if (view.parent == null) {
                try {
                    windowManager.addView(view, params)
                    isVisible = true
                } catch (_: Throwable) {
                    isVisible = false
                    stopIdleAnimations()
                    return@runOnMain
                }
                // 首次挂载后再次异步校准一次 rootWindowInsets（兼容 API 28-29 无 currentWindowMetrics）
                view.post {
                    if (isVisible) {
                        recomputeGeometry()
                        applyGeometryToViews()
                        safeUpdateLayout()
                        refreshAllContent()
                    }
                }
            } else {
                view.visibility = View.VISIBLE
                isVisible = true
                safeUpdateLayout()
            }

            refreshAllContent()
            syncIdleAnimations()
        }
        return true
    }

    fun hide() {
        runOnMain {
            hideInternal()
        }
    }

    fun destroy() {
        runOnMain {
            hideInternal()
            mainHandler.removeCallbacks(autoCollapseRunnable)
            mainHandler.removeCallbacks(longPressRunnable)
            morphAnimator?.cancel()
            morphAnimator = null
            discAnimator?.cancel()
            discAnimator = null
            waveAnimator?.cancel()
            waveAnimator = null
            cancelCapsuleTextAnimator(resetAlpha = true)
            rootView = null
            containerFrame = null
            containerBackground = null
            capsuleView = null
            capsuleDiscView = null
            capsuleTitleView = null
            capsuleCutoutSpacer = null
            capsuleWaveformView = null
            expandedView = null
            expandedTopSpacer = null
            expandedCoverView = null
            expandedTitleView = null
            expandedArtistView = null
            expandedLyricView = null
            expandedSeekBar = null
            expandedPosText = null
            expandedDurText = null
            expandedPlayPauseButton = null
            expandedPlayPauseDrawable = null
            layoutParams = null
            currentCoverBitmap = null
        }
    }

    fun onConfigurationChanged() {
        runOnMain {
            if (rootView == null) return@runOnMain
            recomputeGeometry()
            applyGeometryToViews()
            if (isVisible) {
                safeUpdateLayout()
            }
        }
    }

    fun updateMetadata(
        title: String,
        artist: String,
        album: String,
        lyric: String,
        coverBitmap: Bitmap?,
        durationMs: Long,
        positionMs: Long,
        isPlaying: Boolean
    ) {
        runOnMain {
            currentTitle = title.trim().ifEmpty { "润音 Mellow Music" }
            currentArtist = artist.trim()
            currentAlbum = album.trim()
            currentLyric = lyric.trim()
            currentCoverBitmap = coverBitmap?.takeIf { !it.isRecycled }
            currentDurationMs = durationMs.coerceAtLeast(0L)
            if (!isSeekingByUser) {
                currentPositionMs = clampPos(positionMs, currentDurationMs)
            }
            isPlayingState = isPlaying

            refreshAllContent()
            if (ensureOverlayPermissionOrHide()) {
                syncIdleAnimations()
            }
        }
    }

    fun updateLyric(lyric: String) {
        runOnMain {
            val clean = lyric.trim()
            if (currentLyric == clean) return@runOnMain
            currentLyric = clean
            refreshLyricView(animateCapsule = true)
        }
    }

    fun updateProgress(positionMs: Long, durationMs: Long) {
        runOnMain {
            if (!ensureOverlayPermissionOrHide()) return@runOnMain
            if (durationMs > 0L) {
                currentDurationMs = durationMs
            }
            if (!isSeekingByUser) {
                currentPositionMs = clampPos(positionMs, currentDurationMs)
                refreshProgressViews()
            }
        }
    }

    fun setPlaying(isPlaying: Boolean) {
        runOnMain {
            if (isPlayingState != isPlaying) {
                isPlayingState = isPlaying
                refreshPlayPauseIcons()
                refreshLyricView(animateCapsule = false)
            }
            if (ensureOverlayPermissionOrHide()) {
                syncIdleAnimations()
            }
        }
    }

    private fun ensureOverlayPermissionOrHide(): Boolean {
        if (isVisible && !canDrawOverlays()) {
            hideInternal()
            return false
        }
        return true
    }

    private fun hideInternal() {
        mainHandler.removeCallbacks(autoCollapseRunnable)
        mainHandler.removeCallbacks(longPressRunnable)
        isSeekingByUser = false
        isCapsuleLongPressed = false
        isExpanded = false
        val runningMorph = morphAnimator
        morphAnimator = null
        runningMorph?.cancel()
        cancelCapsuleTextAnimator(resetAlpha = true)
        stopIdleAnimations()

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
        expandedView?.visibility = View.GONE
        expandedView?.alpha = 1f
        capsuleView?.visibility = View.VISIBLE
        capsuleView?.alpha = 1f

        // 彻底复位 WindowManager.LayoutParams 与内部容器至紧凑胶囊尺寸，防止下次弹出残留 360dp 触控遮挡
        layoutParams?.apply {
            width = capsuleWidthPx
            height = WindowManager.LayoutParams.WRAP_CONTENT
            y = currentCutoutMetrics.anchorY
        }
        containerFrame?.let { container ->
            val lp = container.layoutParams
            if (lp != null) {
                lp.width = capsuleWidthPx
                lp.height = capsuleHeightPx
                container.layoutParams = lp
            }
        }
        containerBackground?.cornerRadius = capsuleHeightPx / 2f
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun createOverlayViews() {
        recomputeGeometry()
        val params = buildInitialLayoutParams()
        layoutParams = params

        val root = IslandRootFrame(appContext).apply {
            clipChildren = false
            clipToPadding = false
            onConfigChanged = { onConfigurationChanged() }
            onOutsideTouch = {
                if (isExpanded && !isSeekingByUser) {
                    collapseToCapsule()
                }
            }
        }
        rootView = root

        val bg = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = capsuleHeightPx / 2f
            setColor(0xF20B0D12.toInt())
            setStroke(max(1, dp(1)), 0x29FFFFFF)
        }
        containerBackground = bg

        val container = FrameLayout(appContext).apply {
            background = bg
            clipChildren = true
            clipToOutline = true
            elevation = dp(10).toFloat()
        }
        containerFrame = container

        // 1. 紧凑胶囊态子视图
        val capsule = createCapsuleView()
        capsuleView = capsule
        container.addView(
            capsule,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.MATCH_PARENT
            )
        )

        // 2. 展开播控大卡子视图
        val expanded = createExpandedCardView()
        expanded.visibility = View.GONE
        expandedView = expanded
        container.addView(
            expanded,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT
            )
        )

        root.addView(
            container,
            FrameLayout.LayoutParams(
                capsuleWidthPx,
                capsuleHeightPx,
                Gravity.TOP or Gravity.CENTER_HORIZONTAL
            )
        )
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun createCapsuleView(): LinearLayout {
        val capsule = LinearLayout(appContext).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(7), 0, dp(9), 0)
        }

        val disc = CoverDiscView(appContext).apply {
            layoutParams = LinearLayout.LayoutParams(dp(24), dp(24))
        }
        capsuleDiscView = disc
        capsule.addView(disc)

        val titleTv = TextView(appContext).apply {
            setSingleLine(true)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(0xFFF8FAFC.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            gravity = Gravity.CENTER
        }
        capsuleTitleView = titleTv
        capsule.addView(
            titleTv,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(8)
                marginEnd = dp(7)
            }
        )

        val spacer = Space(appContext).apply {
            visibility = View.GONE
        }
        capsuleCutoutSpacer = spacer
        capsule.addView(spacer, LinearLayout.LayoutParams(0, dp(20)))

        val wave = WaveformBarsView(appContext).apply {
            layoutParams = LinearLayout.LayoutParams(dp(20), dp(14))
        }
        capsuleWaveformView = wave
        capsule.addView(wave)

        // 短按展开大卡，长按直接唤回润音主界面
        val touchSlop = ViewConfiguration.get(appContext).scaledTouchSlop
        val longPressTimeout = ViewConfiguration.getLongPressTimeout().toLong().coerceIn(350L, 650L)
        var downX = 0f
        var downY = 0f
        var moved = false

        capsule.setOnTouchListener { _, event ->
            if (isExpanded) return@setOnTouchListener false
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = event.rawX
                    downY = event.rawY
                    moved = false
                    isCapsuleLongPressed = false
                    mainHandler.removeCallbacks(longPressRunnable)
                    mainHandler.postDelayed(longPressRunnable, longPressTimeout)
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    if (!moved && (abs(event.rawX - downX) > touchSlop || abs(event.rawY - downY) > touchSlop)) {
                        moved = true
                        mainHandler.removeCallbacks(longPressRunnable)
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    mainHandler.removeCallbacks(longPressRunnable)
                    if (!moved && !isCapsuleLongPressed) {
                        expandToCard()
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    mainHandler.removeCallbacks(longPressRunnable)
                    true
                }
                else -> false
            }
        }
        return capsule
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun createExpandedCardView(): LinearLayout {
        val card = LinearLayout(appContext).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(14), dp(16), dp(14))
        }

        // 居中挖孔保护占位（当大卡顶部覆盖前摄挖孔时自动下让内容行）
        val topSpacer = Space(appContext)
        expandedTopSpacer = topSpacer
        card.addView(topSpacer, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0))

        // 1. 顶部行：52dp 圆角封面 + 歌名/歌手 + 打开润音 / 收起
        val headerRow = LinearLayout(appContext).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        val coverView = RoundedCoverView(appContext, dp(12).toFloat()).apply {
            layoutParams = LinearLayout.LayoutParams(dp(52), dp(52))
        }
        expandedCoverView = coverView
        headerRow.addView(coverView)

        val metaCol = LinearLayout(appContext).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val titleTv = TextView(appContext).apply {
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            typeface = Typeface.DEFAULT_BOLD
            setTextColor(0xFFF8FAFC.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
        }
        expandedTitleView = titleTv
        metaCol.addView(
            titleTv,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        val artistTv = TextView(appContext).apply {
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(0xFF94A3B8.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
        }
        expandedArtistView = artistTv
        metaCol.addView(
            artistTv,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(2)
            }
        )

        headerRow.addView(
            metaCol,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = dp(12)
                marginEnd = dp(8)
            }
        )

        val openAppBtn = createHeaderActionButton(
            type = IslandIconDrawable.TYPE_OPEN_APP,
            description = "打开润音"
        ) {
            scheduleAutoCollapse()
            onAction?.invoke(ACTION_OPEN_APP)
        }
        headerRow.addView(openAppBtn)

        val collapseBtn = createHeaderActionButton(
            type = IslandIconDrawable.TYPE_COLLAPSE,
            description = "收起原子岛"
        ) {
            collapseToCapsule()
        }.apply {
            (layoutParams as LinearLayout.LayoutParams).marginStart = dp(6)
        }
        headerRow.addView(collapseBtn)

        card.addView(
            headerRow,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        // 2. 中段实时单行高亮歌词
        val lyricTv = TextView(appContext).apply {
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(0xFFE0F2FE.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            typeface = Typeface.create(Typeface.DEFAULT, Typeface.NORMAL)
        }
        expandedLyricView = lyricTv
        card.addView(
            lyricTv,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(10)
            }
        )

        // 3. 可点击/拖拽定位的原生播放进度条 + 时间标签
        val seekBar = SeekProgressBarView(appContext).apply {
            onSeekStart = {
                isSeekingByUser = true
                mainHandler.removeCallbacks(autoCollapseRunnable)
            }
            onSeekPreview = { previewMs ->
                expandedPosText?.text = formatDuration(previewMs)
            }
            onSeekCommit = { commitMs ->
                isSeekingByUser = false
                currentPositionMs = commitMs
                refreshProgressViews()
                scheduleAutoCollapse()
                onSeekTo?.invoke(commitMs)
            }
            onSeekCancel = {
                isSeekingByUser = false
                refreshProgressViews()
                scheduleAutoCollapse()
            }
        }
        expandedSeekBar = seekBar
        card.addView(
            seekBar,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dp(22)
            ).apply {
                topMargin = dp(6)
            }
        )

        val timeRow = LinearLayout(appContext).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val posTv = TextView(appContext).apply {
            setTextColor(0xFF94A3B8.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            text = "00:00"
        }
        expandedPosText = posTv
        val durTv = TextView(appContext).apply {
            setTextColor(0xFF94A3B8.toInt())
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            gravity = Gravity.END
            text = "00:00"
        }
        expandedDurText = durTv
        timeRow.addView(posTv, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        timeRow.addView(durTv, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        card.addView(
            timeRow,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            )
        )

        // 4. 底部居中播控按钮组（上一首、大号圆形播停、下一首）
        val controlRow = LinearLayout(appContext).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        val prevBtn = createMediaControlButton(
            type = IslandIconDrawable.TYPE_PREV,
            sizeDp = 40,
            iconColor = 0xFFF1F5F9.toInt(),
            bgColor = 0x16FFFFFF,
            description = "上一首"
        ) {
            scheduleAutoCollapse()
            onAction?.invoke(ACTION_PREV)
        }
        val playDrawable = IslandIconDrawable(
            type = IslandIconDrawable.TYPE_PLAY_PAUSE,
            iconColor = 0xFF0B0D12.toInt(),
            isPlaying = isPlayingState
        )
        expandedPlayPauseDrawable = playDrawable
        val playPauseBtn = createMediaControlButton(
            type = IslandIconDrawable.TYPE_PLAY_PAUSE,
            sizeDp = 46,
            iconColor = 0xFF0B0D12.toInt(),
            bgColor = 0xFFF8FAFC.toInt(),
            description = "播放或暂停",
            customDrawable = playDrawable
        ) {
            scheduleAutoCollapse()
            onAction?.invoke(ACTION_TOGGLE_PLAY)
        }.apply {
            (layoutParams as LinearLayout.LayoutParams).apply {
                marginStart = dp(20)
                marginEnd = dp(20)
            }
        }
        expandedPlayPauseButton = playPauseBtn

        val nextBtn = createMediaControlButton(
            type = IslandIconDrawable.TYPE_NEXT,
            sizeDp = 40,
            iconColor = 0xFFF1F5F9.toInt(),
            bgColor = 0x16FFFFFF,
            description = "下一首"
        ) {
            scheduleAutoCollapse()
            onAction?.invoke(ACTION_NEXT)
        }

        controlRow.addView(prevBtn)
        controlRow.addView(playPauseBtn)
        controlRow.addView(nextBtn)
        card.addView(
            controlRow,
            LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT
            ).apply {
                topMargin = dp(8)
            }
        )

        // 卡片空白区域支持上滑手势收起与触摸重置自动收起计时
        var startY = 0f
        var startX = 0f
        val swipeThreshold = dp(28)
        card.setOnTouchListener { _, event ->
            if (!isExpanded) return@setOnTouchListener false
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    startX = event.rawX
                    startY = event.rawY
                    scheduleAutoCollapse()
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dy = event.rawY - startY
                    val dx = event.rawX - startX
                    if (dy < -swipeThreshold && abs(dy) > abs(dx)) {
                        collapseToCapsule()
                    }
                    true
                }
                else -> false
            }
        }

        return card
    }

    private fun createHeaderActionButton(
        type: String,
        description: String,
        onClick: () -> Unit
    ): ImageButton {
        val drawable = IslandIconDrawable(type = type, iconColor = 0xE6E2E8F0.toInt())
        val bg = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(0x1EFFFFFF)
        }
        return ImageButton(appContext).apply {
            contentDescription = description
            background = bg
            scaleType = ImageView.ScaleType.CENTER_INSIDE
            setImageDrawable(drawable)
            setPadding(dp(7), dp(7), dp(7), dp(7))
            layoutParams = LinearLayout.LayoutParams(dp(30), dp(30))
            setOnClickListener { onClick() }
        }
    }

    private fun createMediaControlButton(
        type: String,
        sizeDp: Int,
        iconColor: Int,
        bgColor: Int,
        description: String,
        customDrawable: IslandIconDrawable? = null,
        onClick: () -> Unit
    ): ImageButton {
        val drawable = customDrawable ?: IslandIconDrawable(type = type, iconColor = iconColor)
        val bg = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(bgColor)
        }
        return ImageButton(appContext).apply {
            contentDescription = description
            background = bg
            scaleType = ImageView.ScaleType.CENTER_INSIDE
            setImageDrawable(drawable)
            setPadding(dp(10), dp(10), dp(10), dp(10))
            layoutParams = LinearLayout.LayoutParams(dp(sizeDp), dp(sizeDp))
            setOnClickListener { onClick() }
        }
    }

    private fun expandToCard() {
        mainHandler.removeCallbacks(longPressRunnable)
        val container = containerFrame ?: return
        val capsule = capsuleView ?: return
        val expanded = expandedView ?: return
        val params = layoutParams ?: return
        if (isExpanded) {
            scheduleAutoCollapse()
            return
        }

        val startWidth = container.width.takeIf { it > 0 } ?: capsuleWidthPx
        val startHeight = container.height.takeIf { it > 0 } ?: capsuleHeightPx
        val startRadius = capsuleHeightPx / 2f
        val endRadius = dp(CARD_CORNER_DP).toFloat()

        isExpanded = true
        cancelCapsuleTextAnimator(resetAlpha = true)
        recomputeGeometry()

        // 预先将窗口扩宽至大卡宽度，动画期间保持 startWidth -> cardWidthPx 平滑阻尼变形
        params.y = currentCutoutMetrics.anchorY
        params.width = cardWidthPx
        capsuleCutoutSpacer?.visibility = View.GONE
        expandedTopSpacer?.layoutParams = (expandedTopSpacer?.layoutParams as? LinearLayout.LayoutParams
            ?: LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0)).apply {
            height = 0
        }
        safeUpdateLayout()

        expanded.visibility = View.VISIBLE
        expanded.alpha = 0f
        val widthSpec = View.MeasureSpec.makeMeasureSpec(cardWidthPx, View.MeasureSpec.EXACTLY)
        val heightSpec = View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED)
        expanded.measure(widthSpec, heightSpec)
        val targetHeight = max(dp(156), expanded.measuredHeight)

        val prevMorph = morphAnimator
        morphAnimator = null
        prevMorph?.cancel()

        val anim = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = EXPAND_ANIM_DURATION_MS
            interpolator = PathInterpolator(0.22f, 1f, 0.36f, 1f)
            addUpdateListener { a ->
                if (this !== morphAnimator) return@addUpdateListener
                val f = a.animatedValue as Float
                val lp = container.layoutParams
                lp.width = (startWidth + (cardWidthPx - startWidth) * f).roundToInt()
                lp.height = (startHeight + (targetHeight - startHeight) * f).roundToInt()
                container.layoutParams = lp
                containerBackground?.cornerRadius = startRadius + (endRadius - startRadius) * f
                capsule.alpha = (1f - f * 2.2f).coerceIn(0f, 1f)
                expanded.alpha = ((f - 0.18f) / 0.82f).coerceIn(0f, 1f)
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (animation !== morphAnimator || !isExpanded) return
                    val lp = container.layoutParams
                    lp.width = cardWidthPx
                    lp.height = FrameLayout.LayoutParams.WRAP_CONTENT
                    container.layoutParams = lp
                    containerBackground?.cornerRadius = endRadius
                    capsule.visibility = View.GONE
                    capsule.alpha = 1f
                    expanded.visibility = View.VISIBLE
                    expanded.alpha = 1f
                }
            })
        }
        morphAnimator = anim
        anim.start()

        scheduleAutoCollapse()
    }

    private fun collapseToCapsule() {
        mainHandler.removeCallbacks(autoCollapseRunnable)
        mainHandler.removeCallbacks(longPressRunnable)
        val container = containerFrame ?: return
        val capsule = capsuleView ?: return
        val expanded = expandedView ?: return
        val params = layoutParams ?: return
        if (!isExpanded) return

        isExpanded = false
        isSeekingByUser = false
        isCapsuleLongPressed = false
        cancelCapsuleTextAnimator(resetAlpha = true)
        recomputeGeometry()

        val startWidth = container.width.takeIf { it > 0 } ?: cardWidthPx
        val startHeight = container.height.takeIf { it > 0 } ?: dp(164)
        val startRadius = dp(CARD_CORNER_DP).toFloat()
        val endRadius = capsuleHeightPx / 2f

        capsule.visibility = View.VISIBLE
        capsule.alpha = 0f

        val prevMorph = morphAnimator
        morphAnimator = null
        prevMorph?.cancel()

        val anim = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = COLLAPSE_ANIM_DURATION_MS
            interpolator = PathInterpolator(0.22f, 1f, 0.36f, 1f)
            addUpdateListener { a ->
                if (this !== morphAnimator) return@addUpdateListener
                val f = a.animatedValue as Float
                val lp = container.layoutParams
                lp.width = (startWidth + (capsuleWidthPx - startWidth) * f).roundToInt()
                lp.height = (startHeight + (capsuleHeightPx - startHeight) * f).roundToInt()
                container.layoutParams = lp
                containerBackground?.cornerRadius = startRadius + (endRadius - startRadius) * f
                expanded.alpha = (1f - f * 2.4f).coerceIn(0f, 1f)
                capsule.alpha = ((f - 0.25f) / 0.75f).coerceIn(0f, 1f)
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (animation !== morphAnimator || isExpanded) return
                    expanded.visibility = View.GONE
                    expanded.alpha = 1f
                    capsule.visibility = View.VISIBLE
                    capsule.alpha = 1f
                    val lp = container.layoutParams
                    lp.width = capsuleWidthPx
                    lp.height = capsuleHeightPx
                    container.layoutParams = lp
                    containerBackground?.cornerRadius = endRadius
                    params.y = currentCutoutMetrics.anchorY
                    params.width = capsuleWidthPx
                    safeUpdateLayout()
                }
            })
        }
        morphAnimator = anim
        anim.start()
    }

    private fun scheduleAutoCollapse() {
        mainHandler.removeCallbacks(autoCollapseRunnable)
        if (isVisible && isExpanded && !isSeekingByUser) {
            mainHandler.postDelayed(autoCollapseRunnable, AUTO_COLLAPSE_DELAY_MS)
        }
    }

    private fun refreshAllContent() {
        capsuleDiscView?.setCoverBitmap(currentCoverBitmap)
        expandedCoverView?.setCoverBitmap(currentCoverBitmap)

        // 锚点已置于状态栏与前摄挖孔下方 4dp，任何机型收起态胶囊中央均完整可见展示实时歌词或歌名
        capsuleTitleView?.visibility = View.VISIBLE
        capsuleCutoutSpacer?.visibility = View.GONE

        expandedTitleView?.text = currentTitle
        expandedArtistView?.text = when {
            currentArtist.isNotEmpty() -> currentArtist
            currentAlbum.isNotEmpty() -> currentAlbum
            else -> "润音 · Mellow Music"
        }
        refreshLyricView(animateCapsule = false)
        refreshProgressViews()
        refreshPlayPauseIcons()
    }

    private fun refreshLyricView(animateCapsule: Boolean = true) {
        expandedLyricView?.text = when {
            currentLyric.isNotEmpty() -> currentLyric
            currentAlbum.isNotEmpty() -> "专辑 · $currentAlbum"
            isPlayingState -> "正在播放 · $currentTitle"
            else -> "已暂停 · $currentTitle"
        }

        val capsuleTv = capsuleTitleView ?: return
        capsuleTv.visibility = View.VISIBLE
        val targetText = if (currentLyric.isNotEmpty()) currentLyric else currentTitle
        val prevText = capsuleTv.text?.toString() ?: ""
        val targetColor = if (currentLyric.isNotEmpty()) 0xFFE0F2FE.toInt() else 0xFFF8FAFC.toInt()
        capsuleTv.setTextColor(targetColor)

        val shouldAnimate =
            animateCapsule &&
                isVisible &&
                isPlayingState &&
                !isExpanded &&
                prevText.isNotEmpty() &&
                prevText != targetText

        if (!shouldAnimate) {
            cancelCapsuleTextAnimator(resetAlpha = true)
            if (prevText != targetText) {
                capsuleTv.text = targetText
            }
            return
        }

        cancelCapsuleTextAnimator(resetAlpha = false)
        capsuleTv.text = targetText
        val fadeAnim = ValueAnimator.ofFloat(0.45f, 1f).apply {
            duration = CAPSULE_TEXT_FADE_DURATION_MS
            addUpdateListener { a ->
                if (this !== capsuleTextAnimator) return@addUpdateListener
                capsuleTitleView?.alpha = a.animatedValue as Float
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (animation === capsuleTextAnimator) {
                        capsuleTextAnimator = null
                        capsuleTitleView?.alpha = 1f
                    }
                }
            })
        }
        capsuleTextAnimator = fadeAnim
        fadeAnim.start()
    }

    private fun cancelCapsuleTextAnimator(resetAlpha: Boolean) {
        val running = capsuleTextAnimator
        capsuleTextAnimator = null
        running?.cancel()
        if (resetAlpha) {
            capsuleTitleView?.alpha = 1f
        }
    }

    private fun refreshProgressViews() {
        expandedSeekBar?.updateProgress(currentPositionMs, currentDurationMs)
        expandedPosText?.text = formatDuration(currentPositionMs)
        expandedDurText?.text = formatDuration(currentDurationMs)
    }

    private fun refreshPlayPauseIcons() {
        expandedPlayPauseDrawable?.isPlaying = isPlayingState
        expandedPlayPauseButton?.invalidate()
        expandedPlayPauseButton?.contentDescription = if (isPlayingState) "暂停" else "播放"
    }

    private fun syncIdleAnimations() {
        // 零耗电守卫：权限撤销立即隐身，隐藏或暂停态 100% 停止全部 ValueAnimator
        if (!ensureOverlayPermissionOrHide()) {
            return
        }
        if (!isVisible || !isPlayingState) {
            stopIdleAnimations()
            return
        }
        startIdleAnimations()
    }

    private fun startIdleAnimations() {
        if (discAnimator == null) {
            discAnimator = ValueAnimator.ofFloat(0f, 360f).apply {
                duration = 10_000L
                repeatCount = ValueAnimator.INFINITE
                repeatMode = ValueAnimator.RESTART
                interpolator = LinearInterpolator()
                addUpdateListener { anim ->
                    val angle = anim.animatedValue as Float
                    capsuleDiscView?.setDiscRotation(angle)
                }
            }
        }
        if (discAnimator?.isStarted != true) {
            discAnimator?.start()
        }

        if (waveAnimator == null) {
            waveAnimator = ValueAnimator.ofFloat(0f, (2.0 * PI).toFloat()).apply {
                duration = 900L
                repeatCount = ValueAnimator.INFINITE
                repeatMode = ValueAnimator.RESTART
                interpolator = LinearInterpolator()
                addUpdateListener { anim ->
                    val phase = anim.animatedValue as Float
                    capsuleWaveformView?.setPhase(phase, true)
                }
            }
        }
        if (waveAnimator?.isStarted != true) {
            waveAnimator?.start()
        }
    }

    private fun stopIdleAnimations() {
        cancelCapsuleTextAnimator(resetAlpha = true)
        discAnimator?.cancel()
        waveAnimator?.cancel()
        capsuleWaveformView?.setPhase(0f, false)
    }

    private fun recomputeGeometry() {
        val (screenW, _) = getScreenBounds()
        val metrics = detectCutoutMetrics(screenW)
        currentCutoutMetrics = metrics

        capsuleHeightPx = dp(CAPSULE_HEIGHT_DP)
        val maxCapsuleByScreen = max(dp(CAPSULE_MIN_WIDTH_DP), screenW - dp(CAPSULE_SIDE_MARGIN_DP))
        capsuleWidthPx = min(maxCapsuleByScreen, dp(CAPSULE_MAX_WIDTH_DP))
        cardWidthPx = min(dp(CARD_MAX_WIDTH_DP), max(dp(260), screenW - dp(CARD_SIDE_MARGIN_DP)))
    }

    private fun applyGeometryToViews() {
        val params = layoutParams
        if (params != null) {
            params.y = currentCutoutMetrics.anchorY
            params.width = if (isExpanded) cardWidthPx else capsuleWidthPx
        }
        capsuleCutoutSpacer?.visibility = View.GONE
        expandedTopSpacer?.layoutParams = (expandedTopSpacer?.layoutParams as? LinearLayout.LayoutParams
            ?: LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0)).apply {
            height = 0
        }

        if (!isExpanded && morphAnimator?.isRunning != true) {
            val container = containerFrame
            val lp = container?.layoutParams
            if (container != null && lp != null) {
                lp.width = capsuleWidthPx
                lp.height = capsuleHeightPx
                container.layoutParams = lp
            }
            containerBackground?.cornerRadius = capsuleHeightPx / 2f
        } else if (isExpanded && morphAnimator?.isRunning != true) {
            val container = containerFrame
            val lp = container?.layoutParams
            if (container != null && lp != null) {
                lp.width = cardWidthPx
                lp.height = FrameLayout.LayoutParams.WRAP_CONTENT
                container.layoutParams = lp
            }
        }
    }

    private fun resolveStatusBarInsetTop(): Int {
        var insetTop = 0
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            insetTop = try {
                val wmTop = windowManager.currentWindowMetrics.windowInsets
                    .getInsetsIgnoringVisibility(WindowInsets.Type.statusBars()).top
                val viewTop = rootView?.rootWindowInsets
                    ?.getInsetsIgnoringVisibility(WindowInsets.Type.statusBars())?.top ?: 0
                max(wmTop, viewTop)
            } catch (_: Throwable) {
                0
            }
        } else {
            @Suppress("DEPRECATION")
            val rootSysTop = try {
                rootView?.rootWindowInsets?.systemWindowInsetTop ?: 0
            } catch (_: Throwable) {
                0
            }
            insetTop = max(insetTop, rootSysTop)
        }

        val resId = appContext.resources.getIdentifier("status_bar_height", "dimen", "android")
        val resHeight = if (resId > 0) {
            try {
                appContext.resources.getDimensionPixelSize(resId)
            } catch (_: Throwable) {
                0
            }
        } else {
            0
        }
        return max(insetTop, resHeight)
    }

    private fun resolveCutoutSafeTop(): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return 0
        val cutout = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            try {
                windowManager.currentWindowMetrics.windowInsets.displayCutout
                    ?: rootView?.rootWindowInsets?.displayCutout
            } catch (_: Throwable) {
                null
            }
        } else {
            try {
                rootView?.rootWindowInsets?.displayCutout
            } catch (_: Throwable) {
                null
            }
        } ?: return 0

        var safeTop = max(0, cutout.safeInsetTop)
        val maxTopTolerance = dp(24)
        for (rect in cutout.boundingRects) {
            if (rect.top <= maxTopTolerance && rect.height() > 0 && rect.width() > 0) {
                safeTop = max(safeTop, rect.bottom)
            }
        }
        return safeTop
    }

    private fun detectCutoutMetrics(@Suppress("UNUSED_PARAMETER") screenWidthPx: Int): CutoutMetrics {
        val statusBarInsetTop = resolveStatusBarInsetTop()
        val cutoutSafeTop = resolveCutoutSafeTop()
        // 统一锚定在 max(statusBarInsetTop, cutoutSafeTop) + 4dp，彻底避开 StatusBar 图层触摸拦截
        val safeTop = max(statusBarInsetTop, cutoutSafeTop)
        val anchorY = max(dp(DEFAULT_NO_CUTOUT_TOP_DP), safeTop + dp(4))
        return CutoutMetrics(
            anchorY = anchorY,
            hasCenterCutout = false,
            centerCutoutWidthPx = 0,
            safeContentTopPadPx = 0
        )
    }

    private fun buildInitialLayoutParams(): WindowManager.LayoutParams {
        val windowType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }

        val flags = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or
            WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH

        return WindowManager.LayoutParams(
            capsuleWidthPx,
            WindowManager.LayoutParams.WRAP_CONTENT,
            windowType,
            flags,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            x = 0
            y = currentCutoutMetrics.anchorY
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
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

    private fun clampPos(positionMs: Long, durationMs: Long): Long {
        val pos = positionMs.coerceAtLeast(0L)
        return if (durationMs > 0L) min(pos, durationMs) else pos
    }

    private fun formatDuration(ms: Long): String {
        val totalSec = (ms.coerceAtLeast(0L) / 1000L)
        val minutes = totalSec / 60L
        val seconds = totalSec % 60L
        return String.format("%02d:%02d", minutes, seconds)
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

    // =========================================================================
    // 原生自定义视图与 60fps 自绘组件
    // =========================================================================

    private class IslandRootFrame(context: Context) : FrameLayout(context) {
        var onConfigChanged: (() -> Unit)? = null
        var onOutsideTouch: (() -> Unit)? = null

        override fun onConfigurationChanged(newConfig: Configuration?) {
            super.onConfigurationChanged(newConfig)
            onConfigChanged?.invoke()
        }

        override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
            if (ev.actionMasked == MotionEvent.ACTION_OUTSIDE) {
                onOutsideTouch?.invoke()
                return false
            }
            return super.dispatchTouchEvent(ev)
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(event: MotionEvent): Boolean {
            if (event.actionMasked == MotionEvent.ACTION_OUTSIDE) {
                onOutsideTouch?.invoke()
                return false
            }
            return super.onTouchEvent(event)
        }
    }

    /**
     * 胶囊态左侧旋转圆形封面 / 精致黑胶圆盘视图
     */
    private class CoverDiscView(context: Context) : View(context) {
        private var coverBitmap: Bitmap? = null
        private var shaderBitmap: Bitmap? = null
        private var bitmapShader: BitmapShader? = null
        private val shaderMatrix = Matrix()
        private var discRotationDeg: Float = 0f

        private val coverPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        private val vinylBasePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF1A1F2B.toInt()
            style = Paint.Style.FILL
        }
        private val vinylGroovePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0x33FFFFFF
            style = Paint.Style.STROKE
            strokeWidth = 1.2f
        }
        private val vinylCenterPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF60A5FA.toInt()
            style = Paint.Style.FILL
        }
        private val centerHolePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF0B0D12.toInt()
            style = Paint.Style.FILL
        }
        private val ringPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0x38FFFFFF
            style = Paint.Style.STROKE
            strokeWidth = 1.5f
        }

        fun setCoverBitmap(bitmap: Bitmap?) {
            val valid = bitmap?.takeIf { !it.isRecycled }
            if (coverBitmap === valid) return
            coverBitmap = valid
            bitmapShader = null
            shaderBitmap = null
            invalidate()
        }

        fun setDiscRotation(degrees: Float) {
            discRotationDeg = degrees
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 0f || h <= 0f) return
            val cx = w / 2f
            val cy = h / 2f
            val radius = min(w, h) / 2f - 1f

            canvas.save()
            canvas.rotate(discRotationDeg, cx, cy)

            val bmp = coverBitmap?.takeIf { !it.isRecycled && it.width > 0 && it.height > 0 }
            if (bmp != null) {
                if (bitmapShader == null || shaderBitmap !== bmp) {
                    bitmapShader = BitmapShader(bmp, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP)
                    shaderBitmap = bmp
                }
                val scale = max(w / bmp.width.toFloat(), h / bmp.height.toFloat())
                val dx = (w - bmp.width * scale) / 2f
                val dy = (h - bmp.height * scale) / 2f
                shaderMatrix.setScale(scale, scale)
                shaderMatrix.postTranslate(dx, dy)
                bitmapShader?.setLocalMatrix(shaderMatrix)
                coverPaint.shader = bitmapShader
                canvas.drawCircle(cx, cy, radius, coverPaint)
                canvas.drawCircle(cx, cy, radius, ringPaint)
            } else {
                // 无封面时自绘黑胶圆盘
                canvas.drawCircle(cx, cy, radius, vinylBasePaint)
                canvas.drawCircle(cx, cy, radius * 0.76f, vinylGroovePaint)
                canvas.drawCircle(cx, cy, radius * 0.56f, vinylGroovePaint)
                canvas.drawCircle(cx, cy, radius * 0.34f, vinylCenterPaint)
                canvas.drawCircle(cx, cy, radius * 0.13f, centerHolePaint)
                canvas.drawCircle(cx, cy, radius, ringPaint)
            }

            canvas.restore()
        }
    }

    /**
     * 展开大卡左上 52dp 圆角封面视图
     */
    private class RoundedCoverView(
        context: Context,
        private val cornerRadiusPx: Float
    ) : View(context) {
        private var coverBitmap: Bitmap? = null
        private var shaderBitmap: Bitmap? = null
        private var bitmapShader: BitmapShader? = null
        private val shaderMatrix = Matrix()
        private val boundsRect = RectF()
        private val clipPath = Path()

        private val coverPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
        private val fallbackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF1A202C.toInt()
        }
        private val vinylAccentPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF38BDF8.toInt()
        }
        private val holePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF0B0D12.toInt()
        }
        private val borderPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0x2EFFFFFF
            style = Paint.Style.STROKE
            strokeWidth = 1.5f
        }

        fun setCoverBitmap(bitmap: Bitmap?) {
            val valid = bitmap?.takeIf { !it.isRecycled }
            if (coverBitmap === valid) return
            coverBitmap = valid
            bitmapShader = null
            shaderBitmap = null
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 0f || h <= 0f) return

            boundsRect.set(0f, 0f, w, h)
            clipPath.reset()
            clipPath.addRoundRect(boundsRect, cornerRadiusPx, cornerRadiusPx, Path.Direction.CW)

            val bmp = coverBitmap?.takeIf { !it.isRecycled && it.width > 0 && it.height > 0 }
            if (bmp != null) {
                if (bitmapShader == null || shaderBitmap !== bmp) {
                    bitmapShader = BitmapShader(bmp, Shader.TileMode.CLAMP, Shader.TileMode.CLAMP)
                    shaderBitmap = bmp
                }
                val scale = max(w / bmp.width.toFloat(), h / bmp.height.toFloat())
                val dx = (w - bmp.width * scale) / 2f
                val dy = (h - bmp.height * scale) / 2f
                shaderMatrix.setScale(scale, scale)
                shaderMatrix.postTranslate(dx, dy)
                bitmapShader?.setLocalMatrix(shaderMatrix)
                coverPaint.shader = bitmapShader
                canvas.drawPath(clipPath, coverPaint)
            } else {
                canvas.drawPath(clipPath, fallbackPaint)
                val cx = w / 2f
                val cy = h / 2f
                val r = min(w, h) * 0.36f
                canvas.drawCircle(cx, cy, r, vinylAccentPaint)
                canvas.drawCircle(cx, cy, r * 0.32f, holePaint)
            }
            canvas.drawRoundRect(
                0.75f,
                0.75f,
                w - 0.75f,
                h - 0.75f,
                cornerRadiusPx,
                cornerRadiusPx,
                borderPaint
            )
        }
    }

    /**
     * 胶囊态右侧动态四柱声波律动条
     */
    private class WaveformBarsView(context: Context) : View(context) {
        private var animPhase: Float = 0f
        private var active: Boolean = false
        private val barRect = RectF()
        private val barPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
        }

        fun setPhase(phaseRad: Float, isPlaying: Boolean) {
            animPhase = phaseRad
            active = isPlaying
            invalidate()
        }

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            if (h > 0) {
                barPaint.shader = LinearGradient(
                    0f,
                    0f,
                    0f,
                    h.toFloat(),
                    0xFF7DD3FC.toInt(),
                    0xFF38BDF8.toInt(),
                    Shader.TileMode.CLAMP
                )
            }
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 0f || h <= 0f) return

            val barCount = 4
            val barWidth = w / 7f
            val gap = barWidth
            val totalWidth = barCount * barWidth + (barCount - 1) * gap
            val startX = (w - totalWidth) / 2f
            val corner = barWidth / 2f

            val phaseOffsets = floatArrayOf(0f, 1.3f, 2.5f, 0.7f)
            val idleRatios = floatArrayOf(0.32f, 0.42f, 0.36f, 0.28f)

            for (i in 0 until barCount) {
                val ratio = if (active) {
                    val s1 = sin((animPhase + phaseOffsets[i]).toDouble()).toFloat()
                    val s2 = sin((animPhase * 2f + phaseOffsets[i] * 1.4f).toDouble()).toFloat()
                    (0.55f + 0.30f * s1 + 0.15f * s2).coerceIn(0.24f, 1.0f)
                } else {
                    idleRatios[i]
                }
                val barH = max(barWidth, h * ratio)
                val top = (h - barH) / 2f
                val left = startX + i * (barWidth + gap)
                barRect.set(left, top, left + barWidth, top + barH)
                canvas.drawRoundRect(barRect, corner, corner, barPaint)
            }
        }
    }

    /**
     * 展开大卡内原生可拖拽/点击播放进度条
     */
    private class SeekProgressBarView(context: Context) : View(context) {
        var onSeekStart: (() -> Unit)? = null
        var onSeekPreview: ((positionMs: Long) -> Unit)? = null
        var onSeekCommit: ((positionMs: Long) -> Unit)? = null
        var onSeekCancel: (() -> Unit)? = null

        private var positionMs: Long = 0L
        private var durationMs: Long = 0L
        private var isDragging: Boolean = false
        private var dragFraction: Float = 0f

        private val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0x33FFFFFF
            style = Paint.Style.FILL
        }
        private val activePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = 0xFF7DD3FC.toInt()
            style = Paint.Style.FILL
        }
        private val thumbPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.FILL
        }
        private val trackRect = RectF()
        private val activeRect = RectF()

        fun updateProgress(posMs: Long, durMs: Long) {
            positionMs = posMs.coerceAtLeast(0L)
            durationMs = durMs.coerceAtLeast(0L)
            if (!isDragging) {
                invalidate()
            }
        }

        private fun currentFraction(): Float {
            if (isDragging) return dragFraction.coerceIn(0f, 1f)
            if (durationMs <= 0L) return 0f
            return (positionMs.toFloat() / durationMs.toFloat()).coerceIn(0f, 1f)
        }

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(event: MotionEvent): Boolean {
            if (durationMs <= 0L || width <= 0) return false
            val pad = height / 4f
            val usableW = max(1f, width - pad * 2f)
            val fraction = ((event.x - pad) / usableW).coerceIn(0f, 1f)
            val targetMs = (fraction * durationMs).toLong().coerceIn(0L, durationMs)

            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    parent?.requestDisallowInterceptTouchEvent(true)
                    isDragging = true
                    dragFraction = fraction
                    invalidate()
                    onSeekStart?.invoke()
                    onSeekPreview?.invoke(targetMs)
                    return true
                }
                MotionEvent.ACTION_MOVE -> {
                    if (isDragging) {
                        dragFraction = fraction
                        invalidate()
                        onSeekPreview?.invoke(targetMs)
                    }
                    return true
                }
                MotionEvent.ACTION_UP -> {
                    parent?.requestDisallowInterceptTouchEvent(false)
                    if (isDragging) {
                        isDragging = false
                        dragFraction = fraction
                        positionMs = targetMs
                        invalidate()
                        onSeekCommit?.invoke(targetMs)
                    }
                    return true
                }
                MotionEvent.ACTION_CANCEL -> {
                    parent?.requestDisallowInterceptTouchEvent(false)
                    if (isDragging) {
                        isDragging = false
                        invalidate()
                        onSeekCancel?.invoke()
                    }
                    return true
                }
            }
            return super.onTouchEvent(event)
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val w = width.toFloat()
            val h = height.toFloat()
            if (w <= 0f || h <= 0f) return

            val trackH = max(3f, h * 0.18f)
            val cy = h / 2f
            val pad = h / 4f
            val startX = pad
            val endX = max(startX + 1f, w - pad)
            val r = trackH / 2f

            trackRect.set(startX, cy - r, endX, cy + r)
            canvas.drawRoundRect(trackRect, r, r, trackPaint)

            val frac = currentFraction()
            val activeEndX = startX + (endX - startX) * frac
            if (activeEndX > startX) {
                activeRect.set(startX, cy - r, activeEndX, cy + r)
                canvas.drawRoundRect(activeRect, r, r, activePaint)
            }

            val thumbRadius = if (isDragging) h * 0.28f else h * 0.21f
            canvas.drawCircle(activeEndX, cy, thumbRadius, thumbPaint)
        }
    }

    /**
     * 自绘矢量控制图标（上一首 / 播停 / 下一首 / 打开润音 / 收起）
     */
    private class IslandIconDrawable(
        private val type: String,
        private val iconColor: Int,
        var isPlaying: Boolean = false
    ) : Drawable() {

        companion object {
            const val TYPE_PREV = "prev"
            const val TYPE_PLAY_PAUSE = "playPause"
            const val TYPE_NEXT = "next"
            const val TYPE_OPEN_APP = "openApp"
            const val TYPE_COLLAPSE = "collapse"
        }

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

        override fun draw(canvas: Canvas) {
            val b = bounds
            val w = b.width().toFloat()
            val h = b.height().toFloat()
            if (w <= 0f || h <= 0f) return

            val cx = b.left + w / 2f
            val cy = b.top + h / 2f
            val s = min(w, h) * 0.68f
            strokePaint.strokeWidth = max(2.2f, s * 0.14f)

            when (type) {
                TYPE_PREV -> {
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
                TYPE_NEXT -> {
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
                TYPE_PLAY_PAUSE -> {
                    if (isPlaying) {
                        val offset = s * 0.22f
                        canvas.drawLine(cx - offset, cy - s * 0.34f, cx - offset, cy + s * 0.34f, strokePaint)
                        canvas.drawLine(cx + offset, cy - s * 0.34f, cx + offset, cy + s * 0.34f, strokePaint)
                    } else {
                        val path = Path().apply {
                            moveTo(cx - s * 0.22f, cy - s * 0.38f)
                            lineTo(cx + s * 0.38f, cy)
                            lineTo(cx - s * 0.22f, cy + s * 0.38f)
                            close()
                        }
                        canvas.drawPath(path, fillPaint)
                    }
                }
                TYPE_COLLAPSE -> {
                    val path = Path().apply {
                        moveTo(cx - s * 0.34f, cy + s * 0.16f)
                        lineTo(cx, cy - s * 0.20f)
                        lineTo(cx + s * 0.34f, cy + s * 0.16f)
                    }
                    canvas.drawPath(path, strokePaint)
                }
                TYPE_OPEN_APP -> {
                    // 外跳方框 + 右上角箭头
                    val box = Path().apply {
                        moveTo(cx - s * 0.04f, cy - s * 0.34f)
                        lineTo(cx - s * 0.34f, cy - s * 0.34f)
                        lineTo(cx - s * 0.34f, cy + s * 0.34f)
                        lineTo(cx + s * 0.34f, cy + s * 0.34f)
                        lineTo(cx + s * 0.34f, cy + s * 0.04f)
                    }
                    canvas.drawPath(box, strokePaint)
                    canvas.drawLine(cx - s * 0.04f, cy + s * 0.04f, cx + s * 0.34f, cy - s * 0.34f, strokePaint)
                    val arrow = Path().apply {
                        moveTo(cx + s * 0.10f, cy - s * 0.34f)
                        lineTo(cx + s * 0.34f, cy - s * 0.34f)
                        lineTo(cx + s * 0.34f, cy - s * 0.10f)
                    }
                    canvas.drawPath(arrow, strokePaint)
                }
            }
        }

        override fun setAlpha(alpha: Int) {
            fillPaint.alpha = alpha
            strokePaint.alpha = alpha
        }

        override fun setColorFilter(colorFilter: ColorFilter?) {
            fillPaint.colorFilter = colorFilter
            strokePaint.colorFilter = colorFilter
        }

        @Deprecated("Deprecated in Java")
        override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
    }
}
