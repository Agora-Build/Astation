package build.agora.astation_mobile

import android.app.Activity
import android.app.Dialog
import android.content.DialogInterface
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Outline
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.util.TypedValue
import android.view.ContextThemeWrapper
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import io.flutter.FlutterInjector

/**
 * A question asked by native code, in the look of the app's own sheets (mobile/lib/src/theme.dart). It is built and
 * answered as an AlertDialog is: a button closes it, and leaving it any other way cancels it.
 */
internal class MobileSheet private constructor(private val activity: Activity) : Dialog(activity, R.style.MobileSheet) {
    private val heading = text(activity, 24f, face(activity, "Serif")).apply {
        ViewCompat.setAccessibilityHeading(this, true)
    }
    private val message = text(activity, 15f)
    private val code = code(activity)
    private val details = text(activity, 12f, face(activity, "Mono")).apply {
        background = box(activity)
        pad(14, 12)
    }
    private val content = column(24, 28, 24, 8)
    private val actions = column(24, 12, 24, 12)
    private val buttons = mutableMapOf<Int, Button>()

    fun setMessage(value: String) = show(message, value)
    /** A code to compare or copy, in large letters. */
    fun setCode(value: String) = show(code, value)
    fun getButton(which: Int): Button = buttons.getValue(which)

    private fun show(view: TextView, value: String) {
        view.text = value
        view.visibility = if (value.isEmpty()) View.GONE else View.VISIBLE
    }

    private fun column(left: Int, top: Int, right: Int, bottom: Int) = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        setPadding(activity.dp(left), activity.dp(top), activity.dp(right), activity.dp(bottom))
    }

    private fun build() {
        val sheet = object : LinearLayout(activity) {
            override fun onMeasure(width: Int, height: Int) = super.onMeasure(
                MeasureSpec.makeMeasureSpec(MeasureSpec.getSize(width).coerceAtMost(activity.dp(560)), MeasureSpec.EXACTLY), height)
        }.apply {
            orientation = LinearLayout.VERTICAL
            isClickable = true
            background = GradientDrawable().apply {
                setColor(SURFACE)
                val r = activity.dp(28).toFloat()
                cornerRadii = floatArrayOf(r, r, r, r, 0f, 0f, 0f, 0f)
            }
            addView(ScrollView(activity).apply { addView(content) }, LinearLayout.LayoutParams(MATCH, 0, 1f))
            addView(actions, LinearLayout.LayoutParams(MATCH, WRAP))
        }
        val root = FrameLayout(activity).apply {
            setOnClickListener { cancel() }
            addView(sheet, FrameLayout.LayoutParams(MATCH, WRAP, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL))
        }
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, insets ->
            val space = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout() or
                WindowInsetsCompat.Type.ime())
            root.setPadding(space.left, space.top + activity.dp(24), space.right, 0)
            sheet.setPadding(0, 0, 0, space.bottom)
            WindowInsetsCompat.CONSUMED
        }
        setContentView(root, ViewGroup.LayoutParams(MATCH, MATCH))
        window?.let {
            it.setLayout(MATCH, MATCH)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) it.attributes = it.attributes.apply {
                layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
            WindowCompat.setDecorFitsSystemWindows(it, false)
            WindowCompat.getInsetsController(it, root).isAppearanceLightNavigationBars = true
        }
    }

    internal class Builder(private val activity: Activity) {
        private val sheet = MobileSheet(activity)
        private var items: Pair<Array<String>, (DialogInterface, Int) -> Unit>? = null
        private var view: View? = null
        private val choices = mutableMapOf<Int, Pair<String, ((DialogInterface, Int) -> Unit)?>>()

        fun setTitle(value: String) = apply { sheet.setTitle(value); sheet.heading.text = value }
        fun setMessage(value: String) = apply { sheet.setMessage(value) }
        fun setCode(value: String) = apply { sheet.setCode(value) }
        /** Exact text, such as IDs, keys or a Recovery Kit. */
        fun setDetails(value: String) = apply { sheet.show(sheet.details, value) }
        fun setView(value: View) = apply { view = value }
        /** Each item's first line is its name; the rest is shown smaller. */
        fun setItems(values: Array<String>, chosen: (DialogInterface, Int) -> Unit) = apply { items = values to chosen }
        fun setPositiveButton(label: String, chosen: ((DialogInterface, Int) -> Unit)?) = choice(DialogInterface.BUTTON_POSITIVE, label, chosen)
        fun setNeutralButton(label: String, chosen: ((DialogInterface, Int) -> Unit)?) = choice(DialogInterface.BUTTON_NEUTRAL, label, chosen)
        fun setNegativeButton(label: String, chosen: ((DialogInterface, Int) -> Unit)?) = choice(DialogInterface.BUTTON_NEGATIVE, label, chosen)
        fun setOnCancelListener(cancelled: (DialogInterface) -> Unit) = apply { sheet.setOnCancelListener(cancelled) }
        private fun choice(which: Int, label: String, chosen: ((DialogInterface, Int) -> Unit)?) = apply { choices[which] = label to chosen }

        fun create(): MobileSheet {
            val rows = items?.let { (values, chosen) -> values.mapIndexed { index, value -> row(activity, value) {
                chosen(sheet, index)
                sheet.dismiss()
            } } }.orEmpty()
            val parts = listOf(sheet.heading, sheet.message, sheet.code, sheet.details) + listOfNotNull(view) + rows
            parts.forEachIndexed { index, part ->
                if (part is TextView && part.text.isEmpty() && part !is EditText) part.visibility = View.GONE
                val space = if (index == 0) 0 else if (part === sheet.message || rows.indexOf(part) > 0) 10 else 18
                sheet.content.addView(part, LinearLayout.LayoutParams(MATCH, WRAP).apply { topMargin = activity.dp(space) })
            }
            for (which in listOf(DialogInterface.BUTTON_POSITIVE, DialogInterface.BUTTON_NEUTRAL, DialogInterface.BUTTON_NEGATIVE)) {
                val (label, chosen) = choices[which] ?: continue
                val button = button(activity, label, primary = which == DialogInterface.BUTTON_POSITIVE)
                button.setOnClickListener { chosen?.invoke(sheet, which); sheet.dismiss() }
                sheet.buttons[which] = button
                sheet.actions.addView(button, LinearLayout.LayoutParams(MATCH, WRAP).apply { topMargin = activity.dp(4) })
            }
            sheet.build()
            return sheet
        }

        fun show() = create().also { it.show() }
    }

    companion object {
        private const val MATCH = ViewGroup.LayoutParams.MATCH_PARENT
        private const val WRAP = ViewGroup.LayoutParams.WRAP_CONTENT
        private val SURFACE = Color.rgb(0xFF, 0xFE, 0xFA)
        private val INK = Color.rgb(0x25, 0x2E, 0x29)
        private val MUTED = Color.rgb(0x77, 0x7C, 0x73)
        private val LINE = Color.rgb(0xE3, 0xE5, 0xDB)
        private val DEEP = Color.rgb(0x45, 0x5C, 0x37)
        private val PRESSED = Color.argb(0x24, 0x45, 0x5C, 0x37)

        private fun Activity.dp(value: Int) = Math.round(value * resources.displayMetrics.density)
        private fun View.pad(x: Int, y: Int) { (context.resources.displayMetrics.density).let { setPadding((x * it).toInt(), (y * it).toInt(), (x * it).toInt(), (y * it).toInt()) } }

        /** The fonts Flutter ships for the app's pages. */
        private fun face(activity: Activity, name: String, weight: Int = 400): Typeface {
            val asset = FlutterInjector.instance().flutterLoader().getLookupKeyForAsset("assets/fonts/Plex$name.ttf")
            if (weight == 400 || Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return Typeface.createFromAsset(activity.assets, asset)
            return Typeface.Builder(activity.assets, asset).setFontVariationSettings("'wght' $weight").build()
        }

        private fun box(activity: Activity) = GradientDrawable().apply {
            setColor(SURFACE)
            cornerRadius = activity.dp(12).toFloat()
            setStroke(activity.dp(1), LINE)
        }

        fun text(activity: Activity, size: Float, face: Typeface = face(activity, "Sans")) = TextView(activity).apply {
            typeface = face
            setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
            setTextColor(INK)
            setLineSpacing(0f, 1.2f)
        }

        fun code(activity: Activity, size: Float = 28f) = text(activity, size, face(activity, "Mono")).apply { gravity = Gravity.CENTER }

        fun button(activity: Activity, label: String, primary: Boolean) = Button(activity).apply {
            text = label
            isAllCaps = false
            typeface = face(activity, "Sans", 500)
            stateListAnimator = null
            minHeight = activity.dp(48)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            val color = if (primary) SURFACE else DEEP
            setTextColor(ColorStateList(arrayOf(intArrayOf(-android.R.attr.state_enabled), intArrayOf()), intArrayOf(MUTED, color)))
            val shape = GradientDrawable().apply {
                cornerRadius = activity.dp(12).toFloat()
                this.color = if (!primary) ColorStateList.valueOf(Color.TRANSPARENT) else
                    ColorStateList(arrayOf(intArrayOf(-android.R.attr.state_enabled), intArrayOf()), intArrayOf(LINE, DEEP))
            }
            background = RippleDrawable(ColorStateList.valueOf(if (primary) Color.argb(0x33, 0xFF, 0xFF, 0xFF) else PRESSED), shape,
                GradientDrawable().apply { cornerRadius = activity.dp(12).toFloat(); setColor(Color.WHITE) })
        }

        fun field(activity: Activity, mono: Boolean = false) = EditText(ContextThemeWrapper(activity, R.style.MobileSheet)).apply {
            typeface = face(activity, if (mono) "Mono" else "Sans")
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 17f)
            setTextColor(INK)
            setHintTextColor(MUTED)
            background = box(activity)
            minHeight = activity.dp(50)
            pad(14, 12)
        }

        private fun row(activity: Activity, value: String, chosen: () -> Unit) = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = activity.dp(56)
            pad(16, 12)
            background = RippleDrawable(ColorStateList.valueOf(PRESSED), box(activity), box(activity))
            addView(text(activity, 16f, face(activity, "Sans", 500)).apply { text = value.substringBefore('\n') })
            value.substringAfter('\n', "").takeIf { it.isNotEmpty() }?.let { rest ->
                addView(text(activity, 13f).apply { text = rest; setTextColor(MUTED) })
            }
            setOnClickListener { chosen() }
        }

        /** Rounds the corners of a camera or a picture. */
        fun rounded(view: View) = view.apply {
            clipToOutline = true
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) =
                    outline.setRoundRect(0, 0, view.width, view.height, 16 * view.resources.displayMetrics.density)
            }
        }
    }
}
