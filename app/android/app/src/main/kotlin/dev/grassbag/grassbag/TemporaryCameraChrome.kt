package dev.grassbag.grassbag

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Shader
import android.graphics.Typeface
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.view.Gravity
import android.view.View
import android.view.Window
import android.view.WindowManager
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.graphics.drawable.toDrawable
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import kotlin.math.roundToInt

internal object TemporaryCameraChromeSpec {
    const val CLOSE_DP = 48
    const val SHUTTER_DP = 80
    const val SIDE_GAP_DP = 20
    const val TOP_GAP_DP = 8
    const val BOTTOM_GAP_DP = 14
    const val LANDSCAPE_RAIL_DP = 118
    const val SHADE_FADE_DP = 60
    const val SHADE_EDGE_ARGB = 0xF00A0B0E.toInt()
    const val SHADE_READABLE_ARGB = 0xB20A0B0E.toInt()

    fun sideRail(widthDp: Float, heightDp: Float): Boolean =
        widthDp > heightDp && widthDp >= 520f

    enum class Phase(val label: String) {
        Opening("打开相机…"),
        Ready("拍照"),
        Capturing("处理照片…"),
    }
}

/** Presentation only. Holds controls, not CameraX frames, buffers or session data. */
internal class TemporaryCameraChrome(
    private val root: FrameLayout,
    onCancel: () -> Unit,
    onCapture: () -> Unit,
) {
    private val context = root.context
    private val controls = FrameLayout(context)
    private val topShade = CameraScrim(context)
    private val actionShade = CameraScrim(context)
    private val close = CameraButton(context, shutter = false).apply {
        contentDescription = "关闭临时相机"
        background = RippleDrawable(
            ColorStateList.valueOf(0x28FFFFFF),
            pill(0xA9232630.toInt(), 28f, 0x26FFFFFF),
            null,
        )
        setOnClickListener { onCancel() }
    }
    private val shutter = CameraButton(context, shutter = true).apply {
        contentDescription = "拍照"
        background = null
        setOnClickListener {
            phase(TemporaryCameraChromeSpec.Phase.Capturing)
            onCapture()
        }
    }
    private val stage = textView(13f, 0xFFE9EDF4.toInt(), medium = true).apply {
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        // Keep the height across phase changes (including two-line large text).
        // Legibility comes from the edge scrim, not a second outlined button.
        minLines = 2
    }
    private val headline = textView(18f, Color.WHITE, medium = true).apply {
        text = "临时拍照"
        ViewCompat.setAccessibilityHeading(this, true)
    }
    private val title = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        gravity = Gravity.CENTER
        addView(headline)
        addView(textView(12f, 0xFFD3DAE5.toInt()).apply {
            text = "不存相册"
            setPadding(0, dp(3), 0, 0)
        })
    }
    private val header = LinearLayout(context).apply {
        gravity = Gravity.CENTER_VERTICAL
        addView(close, LinearLayout.LayoutParams(dp(TemporaryCameraChromeSpec.CLOSE_DP), dp(TemporaryCameraChromeSpec.CLOSE_DP)))
        addView(title, LinearLayout.LayoutParams(0, WRAP_CONTENT, 1f).apply {
            marginStart = dp(8)
            marginEnd = dp(8)
        })
        addView(View(context).apply { importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO },
            LinearLayout.LayoutParams(dp(TemporaryCameraChromeSpec.CLOSE_DP), 1))
    }
    private val actions = LinearLayout(context).apply {
        orientation = LinearLayout.VERTICAL
        gravity = Gravity.CENTER
        addView(stage, LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT))
        addView(shutter,
            LinearLayout.LayoutParams(dp(TemporaryCameraChromeSpec.SHUTTER_DP), dp(TemporaryCameraChromeSpec.SHUTTER_DP)).apply {
                topMargin = dp(6)
            })
    }
    private var useRail = false
    private var rtl = root.layoutDirection == View.LAYOUT_DIRECTION_RTL
    private var systemTop = 0
    private var systemBottom = 0
    private var systemLeft = 0
    private var systemRight = 0

    init {
        root.addView(topShade)
        root.addView(actionShade)
        controls.setPadding(dp(TemporaryCameraChromeSpec.SIDE_GAP_DP),
            dp(TemporaryCameraChromeSpec.TOP_GAP_DP), dp(TemporaryCameraChromeSpec.SIDE_GAP_DP),
            dp(TemporaryCameraChromeSpec.BOTTOM_GAP_DP))
        root.addView(controls, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        controls.addView(header)
        controls.addView(actions)
        header.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> updateScrims() }
        actions.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> updateScrims() }
        placeControls()
        phase(TemporaryCameraChromeSpec.Phase.Opening)
        root.addOnLayoutChangeListener { _, l, t, r, b, _, _, _, _ ->
            val density = context.resources.displayMetrics.density
            val rail = TemporaryCameraChromeSpec.sideRail((r - l) / density, (b - t) / density)
            val mirrored = root.layoutDirection == View.LAYOUT_DIRECTION_RTL
            if (rail != useRail || mirrored != rtl) {
                useRail = rail
                rtl = mirrored
                placeControls()
            }
        }
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets ->
            val safe = insets.getInsets(
                WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout(),
            )
            controls.setPadding(
                safe.left + dp(TemporaryCameraChromeSpec.SIDE_GAP_DP),
                safe.top + dp(TemporaryCameraChromeSpec.TOP_GAP_DP),
                safe.right + dp(TemporaryCameraChromeSpec.SIDE_GAP_DP),
                safe.bottom + dp(TemporaryCameraChromeSpec.BOTTOM_GAP_DP),
            )
            systemTop = safe.top
            systemBottom = safe.bottom
            systemLeft = safe.left
            systemRight = safe.right
            updateScrims()
            insets
        }
    }

    fun present(window: Window) {
        window.setBackgroundDrawable(INK.toDrawable())
        WindowCompat.setDecorFitsSystemWindows(window, false)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            }
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.VANILLA_ICE_CREAM) {
            @Suppress("DEPRECATION")
            window.statusBarColor = Color.TRANSPARENT
            @Suppress("DEPRECATION")
            window.navigationBarColor = Color.TRANSPARENT
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            window.isNavigationBarContrastEnforced = false
        }
        WindowCompat.getInsetsController(window, root).apply {
            isAppearanceLightStatusBars = false
            isAppearanceLightNavigationBars = false
        }
        window.setLayout(MATCH_PARENT, MATCH_PARENT)
        ViewCompat.requestApplyInsets(root)
    }

    fun phase(phase: TemporaryCameraChromeSpec.Phase) {
        val isReady = phase == TemporaryCameraChromeSpec.Phase.Ready
        stage.text = phase.label
        stage.visibility = if (isReady) View.INVISIBLE else View.VISIBLE
        shutter.isEnabled = isReady
        shutter.invalidate()
    }

    private fun placeControls() {
        updateScrims()
        header.layoutParams = FrameLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT, Gravity.TOP).apply {
            if (useRail) marginEnd = dp(TemporaryCameraChromeSpec.LANDSCAPE_RAIL_DP)
        }
        actions.layoutParams = if (useRail) {
            FrameLayout.LayoutParams(dp(TemporaryCameraChromeSpec.LANDSCAPE_RAIL_DP),
                WRAP_CONTENT, Gravity.END or Gravity.CENTER_VERTICAL)
        } else {
            FrameLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL)
        }
    }

    private fun updateScrims() {
        // Include the real measured large-font bounds and the corresponding
        // physical inset. The dark portion always covers the labels, even if
        // the current video frame is white and the dock moves inward.
        val fade = dp(TemporaryCameraChromeSpec.SHADE_FADE_DP)
        val head = systemTop + dp(TemporaryCameraChromeSpec.TOP_GAP_DP + 4) +
            maxOf(dp(TemporaryCameraChromeSpec.CLOSE_DP), header.height)
        topShade.place(CameraScrim.Edge.Top, head, fade)
        if (useRail) {
            val end = if (rtl) systemLeft else systemRight
            val rail = end + dp(TemporaryCameraChromeSpec.SIDE_GAP_DP +
                TemporaryCameraChromeSpec.LANDSCAPE_RAIL_DP + 4)
            actionShade.place(if (rtl) CameraScrim.Edge.Left else CameraScrim.Edge.Right, rail, fade)
        } else {
            val bottom = systemBottom + dp(TemporaryCameraChromeSpec.BOTTOM_GAP_DP + 4) +
                maxOf(dp(TemporaryCameraChromeSpec.SHUTTER_DP), actions.height)
            actionShade.place(CameraScrim.Edge.Bottom, bottom, fade)
        }
    }

    private fun dp(value: Int): Int = (value * context.resources.displayMetrics.density).roundToInt()

    private fun textView(sp: Float, color: Int, medium: Boolean = false) = TextView(context).apply {
        gravity = Gravity.CENTER
        textSize = sp
        setTextColor(color)
        typeface = Typeface.create(if (medium) "sans-serif-medium" else "sans-serif", Typeface.NORMAL)
        maxLines = 2
    }

    private fun pill(color: Int, radius: Float, edge: Int) = GradientDrawable().apply {
        setColor(color)
        cornerRadius = radius * context.resources.displayMetrics.density
        setStroke(dp(1), edge)
    }

    private class CameraScrim(context: Context) : View(context) {
        enum class Edge { Top, Bottom, Left, Right }
        private val ink = Paint()
        private var edge = Edge.Top
        private var total = 0
        private var readable = 0

        init { importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO }

        fun place(direction: Edge, dark: Int, fade: Int) {
            val extent = dark + fade
            if (edge == direction && readable == dark && total == extent) return
            edge = direction
            readable = dark
            total = extent
            layoutParams = when (edge) {
                Edge.Top -> FrameLayout.LayoutParams(MATCH_PARENT, total, Gravity.TOP)
                Edge.Bottom -> FrameLayout.LayoutParams(MATCH_PARENT, total, Gravity.BOTTOM)
                Edge.Left -> FrameLayout.LayoutParams(total, MATCH_PARENT, Gravity.LEFT)
                Edge.Right -> FrameLayout.LayoutParams(total, MATCH_PARENT, Gravity.RIGHT)
            }
            updateGradient()
        }

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            updateGradient()
        }

        private fun updateGradient() {
            if (width == 0 || height == 0 || total == 0) return
            val limit = total.toFloat()
            // Transparent stop has matching RGB to avoid colored fringes.
            val colors = intArrayOf(TemporaryCameraChromeSpec.SHADE_EDGE_ARGB,
                TemporaryCameraChromeSpec.SHADE_READABLE_ARGB, 0x000A0B0E)
            val stops = floatArrayOf(0f, readable / limit, 1f)
            ink.shader = when (edge) {
                Edge.Top -> LinearGradient(0f, 0f, 0f, limit, colors, stops, Shader.TileMode.CLAMP)
                Edge.Bottom -> LinearGradient(0f, height.toFloat(), 0f, height - limit, colors, stops, Shader.TileMode.CLAMP)
                Edge.Left -> LinearGradient(0f, 0f, limit, 0f, colors, stops, Shader.TileMode.CLAMP)
                Edge.Right -> LinearGradient(width.toFloat(), 0f, width - limit, 0f, colors, stops, Shader.TileMode.CLAMP)
            }
            invalidate()
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            if (ink.shader != null) canvas.drawRect(0f, 0f, width.toFloat(), height.toFloat(), ink)
        }
    }

    private class CameraButton(context: Context, private val shutter: Boolean) : Button(context) {
        private val ink = Paint(Paint.ANTI_ALIAS_FLAG)
        init {
            text = ""
            setPadding(0, 0, 0, 0)
            minWidth = 0
            minHeight = 0
            stateListAnimator = null
        }

        override fun onDraw(canvas: Canvas) {
            super.onDraw(canvas)
            val x = width / 2f
            val y = height / 2f
            val unit = minOf(x, y)
            ink.strokeCap = Paint.Cap.ROUND
            if (!shutter) {
                val length = unit * .20f
                ink.color = Color.WHITE
                ink.strokeWidth = unit * .092f
                canvas.drawLine(x - length, y - length, x + length, y + length, ink)
                canvas.drawLine(x - length, y + length, x + length, y - length, ink)
                return
            }
            val pressed = if (isEnabled && isPressed) .93f else 1f
            ink.style = Paint.Style.STROKE
            ink.strokeWidth = unit * .064f
            ink.color = if (isEnabled) 0xFFF7FAFF.toInt() else 0xA9D5DEEB.toInt()
            canvas.drawCircle(x, y, unit * .91f * pressed, ink)
            ink.style = Paint.Style.FILL
            ink.color = if (isEnabled) 0xFFF3F7FE.toInt() else 0x607981A0
            canvas.drawCircle(x, y, unit * .735f * pressed, ink)
        }

        override fun drawableStateChanged() {
            super.drawableStateChanged()
            invalidate()
        }
    }

    companion object {
        val INK: Int = 0xFF0A0B0E.toInt()
    }
}
