package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume

/**
 * Manager access on an enrolled phone that doesn't manage: show the offer a manager made to it, and accept (after the
 * device credential) or decline it. Free of Android so JVM tests drive it.
 */
internal class MobileManagerOfferFlow(private val target: Target, private val ui: Ui, private val elapsed: () -> Long) {

    interface Target {
        /** This phone's saved answer, settled, or else the open offer to it. */
        suspend fun status(): MobileManagerOfferState
        /** Answers [review]; [now] is Station's clock, estimated from the listing that carried it. */
        suspend fun answer(review: MobileManagerOfferReview, accept: Boolean, now: Long): MobileManagerOfferState
    }

    enum class Choice { ACCEPT, DECLINE, CLOSE }

    interface Ui {
        /** Shows [message]. With [again], true checks again; false closes. */
        suspend fun show(message: String, again: Boolean): Boolean
        /** The owner's answer to [review], which expires in [remaining] ms. */
        suspend fun offer(message: String, review: MobileManagerOfferReview, remaining: Long): Choice
    }

    /** True once the list names this phone a manager, so the caller continues into its setup. */
    suspend fun run(): Boolean {
        var next: MobileManagerOfferState? = null
        while (true) {
            val state = next ?: try { target.status() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) {
                if (!ui.show(UNAVAILABLE, again = true)) return false
                continue
            }
            next = null
            if (state == MobileManagerOfferState.Manager) return true
            if (state !is MobileManagerOfferState.Open) {
                if (!ui.show(MobileManagerOfferState.message(state), again = true)) return false
                continue
            }
            val received = elapsed()
            val remaining = state.review.expires - state.now
            val choice = withTimeoutOrNull(remaining.coerceAtLeast(1)) {
                ui.offer(MobileManagerOfferState.message(state), state.review, remaining)
            }
            when (choice) {
                null -> { next = MobileManagerOfferState.Expired; continue }
                Choice.CLOSE -> return false
                else -> {}
            }
            next = try { target.answer(state.review, choice == Choice.ACCEPT, state.now + elapsed() - received) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                when ((failure as? MobileManagerRequestFailure)?.reason ?: (failure as? MobileDeviceIdentityFailure)?.reason) {
                    // Not confirmed: the offer is shown again.
                    "confirmation_required" -> null
                    MobileManagerRequestFailure.EXPIRED -> MobileManagerOfferState.Expired
                    MobileManagerRequestFailure.CHANGED, MobileManagerRequestFailure.REVIEW -> MobileManagerOfferState.Changed
                    else -> {
                        if (!ui.show(NOT_SENT, again = true)) return false
                        null
                    }
                }
            }
        }
    }

    companion object {
        const val UNAVAILABLE = "Couldn't check for manager offers. Check the connection and try again."
        const val NOT_SENT = "Your answer wasn't sent. Check the connection and try again."
    }
}

/** [MobileManagerOfferFlow]'s dialogs. */
internal class MobileManagerOfferScreen(private val activity: Activity, target: MobileManagerOfferFlow.Target,
    elapsed: () -> Long) : MobileManagerOfferFlow.Ui {
    private val flow = MobileManagerOfferFlow(target, this, elapsed)

    suspend fun run() = flow.run()

    override suspend fun show(message: String, again: Boolean): Boolean = suspendCancellableCoroutine { waiter ->
        fun finish(value: Boolean) { if (waiter.isActive) waiter.resume(value) }
        val builder = AlertDialog.Builder(activity).setTitle(TITLE).setMessage(message)
            .setOnCancelListener { finish(false) }
        if (again) builder.setPositiveButton("Check again") { _, _ -> finish(true) }.setNegativeButton("Close") { _, _ -> finish(false) }
        else builder.setPositiveButton("OK") { _, _ -> finish(false) }
        val dialog = builder.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
    }

    override suspend fun offer(message: String, review: MobileManagerOfferReview, remaining: Long): MobileManagerOfferFlow.Choice =
        suspendCancellableCoroutine { waiter ->
            fun finish(choice: MobileManagerOfferFlow.Choice) { if (waiter.isActive) waiter.resume(choice) }
            val expires = DateFormat.getTimeInstance(DateFormat.MEDIUM).format(Date(System.currentTimeMillis() + remaining))
            // Names repeat across devices, so the manager's device ID is shown too.
            val dialog = AlertDialog.Builder(activity).setTitle(TITLE)
                .setMessage("$message\n\nOffered by\n${review.manager}\n\nIt expires at $expires.")
                .setPositiveButton("Accept") { _, _ -> finish(MobileManagerOfferFlow.Choice.ACCEPT) }
                .setNegativeButton("Decline") { _, _ -> finish(MobileManagerOfferFlow.Choice.DECLINE) }
                .setNeutralButton("Close") { _, _ -> finish(MobileManagerOfferFlow.Choice.CLOSE) }
                .setOnCancelListener { finish(MobileManagerOfferFlow.Choice.CLOSE) }.show()
            waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
        }

    private companion object {
        const val TITLE = "Manager access"
    }
}
