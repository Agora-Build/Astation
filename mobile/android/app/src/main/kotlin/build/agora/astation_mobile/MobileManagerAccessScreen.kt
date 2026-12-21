package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import android.graphics.Typeface
import android.util.TypedValue
import android.view.View
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** What the Manager access screen shows for each state: free of Android so JVM tests pin the texts. */
internal object MobileManagerAccessText {
    data class View(val detail: String, val code: String? = null, val primary: String? = null, val again: Boolean = false,
        val cancel: Boolean = false)

    const val CHECKING = "Checking manager access..."

    private const val RESTORED = "This phone was restored from your Recovery Kit."

    /** [expires] formats the code's deadline. A [restored] phone came from the Recovery Kit, not a manager's approval. */
    fun of(state: MobileManagerAccessState, restored: Boolean = false, expires: (Long) -> String): View = when (state) {
        MobileManagerAccessState.Available -> View("Ask a manager on your account to approve this device.", primary = "Request Manager Access")
        MobileManagerAccessState.Expired -> View("Your code expired.", primary = "Request Manager Access")
        MobileManagerAccessState.Changed -> View("The device list changed. Request a new code.", primary = "Request Manager Access")
        is MobileManagerAccessState.Waiting -> View("Enter this code on your existing manager. It expires at ${expires(state.expires)}.",
            code = state.code, primary = "Check status", cancel = true)
        MobileManagerAccessState.Approved -> View(if (restored) "$RESTORED Finishing manager setup..."
            else "Your manager approved this phone. Finishing manager setup...")
        MobileManagerAccessState.Denied -> View("A manager denied this request.", primary = "Request again")
        MobileManagerAccessState.Cancelled -> View("You cancelled this request.", primary = "Request again")
    }

    fun of(activation: MobileManagerActivation, restored: Boolean = false): View = when (activation) {
        MobileManagerActivation.NOT_MANAGER -> View("Your manager approved this phone. Waiting for it to publish manager access. " +
            "Keep Astation open on that manager. If it can't finish, request a new code.", primary = "Check again", again = true)
        MobileManagerActivation.WAITING_FOR_HANDOFF -> View(if (restored) "$RESTORED Tap Check again to finish manager setup."
            else "This phone holds manager access. Waiting for a manager to send the account keys. On another manager, open " +
                "Review Manager Requests.", primary = "Check again")
        MobileManagerActivation.WAITING_FOR_ENCRYPTION -> View(if (restored) "$RESTORED To pair an Atem, it needs your account's " +
            "encryption setting from another manager. Open Astation on another manager, then check again here."
            else "This phone is a manager. To pair an Atem, turn on encryption on the manager that approved this phone. Then " +
                "open Review Manager Requests there and check again here.", primary = "Check again")
        MobileManagerActivation.STALE_HANDOFF -> View(if (restored) "The account keys changed. Check again here."
            else "The account keys changed. On another manager, open Review Manager Requests, then check again here.",
            primary = "Check again")
        MobileManagerActivation.READY -> View("This phone is now a manager.")
    }

    fun failure(error: Exception): View = View(when {
        (error as? MobileDeviceIdentityFailure)?.reason == "confirmation_required" -> "Manager access wasn't confirmed."
        (error as? MobileManagerRequestFailure)?.reason == MobileManagerRequestFailure.LIMIT -> "Too many requests. Try again later."
        (error as? MobileManagerRequestFailure)?.reason == MobileManagerRequestFailure.CLOCK ->
            "Set this phone's clock to the correct time, then try again."
        else -> "Check the Station connection and try again."
    }, primary = "Try again")
}

/**
 * Request Manager Access on an enrolled phone that doesn't manage the list (native-remote's PhoneManagerAccessViewController):
 * request after the device credential, show the five-minute code, reopen the saved request after an app switch or a lost
 * reply, cancel, and once a manager approves, finish setup from its sealed handoff. Leaving the screen hides the code.
 */
internal class MobileManagerAccessScreen(private val activity: Activity, private val access: Access,
    private val current: () -> Boolean) {
    interface Access {
        suspend fun update(action: MobileManagerAccessAction): MobileManagerAccessState
        suspend fun activate(): MobileManagerActivation
        /** Restored from the Recovery Kit, whose waiting texts differ from a promoted phone's. */
        suspend fun restored(): Boolean
    }

    private lateinit var scope: CoroutineScope
    private lateinit var detail: TextView
    private lateinit var code: TextView
    private lateinit var primary: Button
    private lateinit var again: Button
    private lateinit var cancel: Button
    private lateinit var content: View
    private var state: MobileManagerAccessState? = null
    private var operation: Job? = null
    private var expiry: Job? = null
    private var generation = 0L
    private var paused = false

    suspend fun run() = coroutineScope {
        scope = this
        val closed = CompletableDeferred<Unit>()
        fun button(label: String? = null, action: () -> Unit) = Button(activity).apply {
            label?.let { text = it }
            isAllCaps = false
            setOnClickListener { action() }
        }
        detail = TextView(activity).apply { setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f) }
        code = TextView(activity).apply {
            typeface = Typeface.MONOSPACE
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 36f)
            letterSpacing = 0.1f
        }
        primary = button { advance() }
        again = button("Request a new code") { run(MobileManagerAccessAction.Request) }
        cancel = button("Cancel request") { (state as? MobileManagerAccessState.Waiting)?.let { run(MobileManagerAccessAction.Cancel(it.id)) } }
        val padding = (24 * activity.resources.displayMetrics.density).toInt()
        val stack = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(padding, padding / 2, padding, 0)
            listOf(detail, code, primary, again, cancel).forEach(::addView)
        }
        content = stack
        val dialog = AlertDialog.Builder(activity).setTitle("Manager access").setView(ScrollView(activity).apply { addView(stack) })
            .setNegativeButton("Done") { _, _ -> closed.complete(Unit) }
            .setOnCancelListener { closed.complete(Unit) }.create()
        dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        dialog.show()
        try {
            resume()
            closed.await()
        } finally {
            invalidate()
            dialog.dismiss()
        }
    }

    /** The app left the front: the code is hidden and any check stops. A device credential prompt keeps it. */
    fun pause() {
        if (!::content.isInitialized) return
        paused = true
        content.visibility = View.INVISIBLE
        invalidate()
    }

    fun resume() {
        if (!::content.isInitialized) return
        paused = false
        content.visibility = View.VISIBLE
        if (operation == null && current()) run(MobileManagerAccessAction.Refresh)
    }

    private fun invalidate() {
        generation++
        operation?.cancel(); operation = null
        expiry?.cancel(); expiry = null
        state = null
        if (::code.isInitialized) code.text = ""
    }

    private fun advance() = run(when (state) {
        MobileManagerAccessState.Available, MobileManagerAccessState.Expired, MobileManagerAccessState.Changed,
        MobileManagerAccessState.Denied, MobileManagerAccessState.Cancelled -> MobileManagerAccessAction.Request
        else -> MobileManagerAccessAction.Refresh
    })

    private fun show(view: MobileManagerAccessText.View) {
        detail.text = view.detail
        code.text = view.code.orEmpty()
        code.visibility = if (view.code == null) View.GONE else View.VISIBLE
        primary.text = view.primary.orEmpty()
        primary.visibility = if (view.primary == null) View.GONE else View.VISIBLE
        again.visibility = if (view.again) View.VISIBLE else View.GONE
        cancel.visibility = if (view.cancel) View.VISIBLE else View.GONE
    }

    private fun render(value: MobileManagerAccessState) {
        state = value
        if (value is MobileManagerAccessState.Waiting) {
            val remaining = value.expires - System.currentTimeMillis()
            if (remaining <= 0) return afterExpiry()
            expiry = scope.launch { delay(remaining); afterExpiry() }
        }
        show(MobileManagerAccessText.of(value) { DateFormat.getTimeInstance(DateFormat.MEDIUM).format(Date(it)) })
    }

    private fun afterExpiry() {
        expiry = null
        render(MobileManagerAccessState.Expired)
        if (operation == null) run(MobileManagerAccessAction.Refresh)
    }

    private fun run(action: MobileManagerAccessAction) {
        if (operation != null || paused || !current()) return
        val id = ++generation
        expiry?.cancel(); expiry = null
        state = null
        show(MobileManagerAccessText.View(MobileManagerAccessText.CHECKING))
        fun active() = generation == id && current()
        operation = scope.launch {
            try {
                val value = access.update(action)
                if (!active()) return@launch
                if (value != MobileManagerAccessState.Approved) return@launch render(value)
                val restored = access.restored()
                if (!active()) return@launch
                state = value
                show(MobileManagerAccessText.of(value, restored) { "" })
                val activation = access.activate()
                if (active()) show(MobileManagerAccessText.of(activation, restored))
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) { if (active()) show(MobileManagerAccessText.failure(failure)) }
            finally { if (generation == id) operation = null }
        }
    }
}
