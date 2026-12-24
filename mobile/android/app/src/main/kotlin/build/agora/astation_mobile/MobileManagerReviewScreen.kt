package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import android.content.DialogInterface
import android.os.Build
import android.os.SystemClock
import android.text.Editable
import android.text.InputFilter
import android.text.InputType
import android.text.TextWatcher
import android.view.View
import android.view.WindowManager
import android.widget.EditText
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume

/**
 * Review Manager Requests on a manager phone: pick a verified request, check its device ID and keys, enter the code it
 * shows, and approve or deny with the device credential. Seen is reported for the request on screen while the app is
 * resumed. Notices never answer a request; only this does. Free of Android so JVM tests drive it.
 */
internal class MobileManagerReviewFlow(private val reviewer: Reviewer, private val ui: Ui, private val resumed: () -> Boolean,
    private val elapsed: () -> Long) {

    interface Reviewer {
        /** The approval this phone owes a role entry for, verified at the current list head; anything else saved is cleared. */
        suspend fun owed(): MobileManagerOwed?
        /** Publishes [promotion]'s role entry once the owner confirms. */
        suspend fun publish(promotion: MobileManagerPendingPromotion)
        /** Forgets [promotion]; its device requests manager access again. */
        suspend fun discard(promotion: MobileManagerPendingPromotion)
        suspend fun inbox(): MobileManagerInbox
        suspend fun seen(review: MobileManagerReview)
        suspend fun decide(review: MobileManagerReview, code: String?): MobileManagerResolution
        /** Seals the account keys to [target], now a manager, unless Station holds a handoff for it. */
        suspend fun handOff(target: String): MobileHandoffOutcome
        /** Hands off to every other manager without one, or holding this phone's under an older marker. */
        suspend fun fillHandoffs()
    }

    sealed interface Answer {
        class Approve(val code: String) : Answer
        object Deny : Answer
        object Back : Answer
    }

    enum class Owed { PUBLISH, DISCARD, BACK }

    interface Ui {
        suspend fun ask(title: String, message: String, accept: String): Boolean
        suspend fun inform(title: String, message: String)
        /** The chosen request's ID, "" to refresh, or null to close. */
        suspend fun pick(pending: List<MobileManagerReview>): String?
        /** The owner's answer to [review], whose code expires in [remaining] ms. */
        suspend fun enter(review: MobileManagerReview, notice: String?, remaining: Long): Answer
        /** Publish or discard [promotion], an approval whose manager access isn't published, or go back. */
        suspend fun owed(promotion: MobileManagerPendingPromotion): Owed
    }

    suspend fun run(preselect: String?) {
        settle()
        // A manager left without its account keys, as after a lost reply, gets them now; retried on the next open.
        try { reviewer.fillHandoffs() } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {}
        var select = preselect
        var choose = false
        var notice: String? = null
        while (true) {
            val inbox = try { reviewer.inbox() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) {
                if (!ui.ask("Couldn't load requests", "Check the Station connection and try again.", "Retry")) return
                continue
            }
            // Station's clock, which the inbox was judged by; the device clock may be far off.
            val received = elapsed()
            fun remaining(review: MobileManagerReview) = review.expires - (inbox.now + elapsed() - received)
            val pending = inbox.requests.filter { remaining(it) > 0 }
            if (pending.isEmpty()) {
                select = null
                notice = null
                val expired = inbox.recentlyExpired || inbox.requests.isNotEmpty()
                val shown = if (expired) ui.ask("Request expired",
                    "On the requesting device, tap Request Manager Access for a new code. Then tap Refresh here.", "Refresh")
                else ui.ask("No pending requests",
                    "On the other device, open Account > Devices and Security, tap Ask to be a manager, then Request Manager Access. When it shows a code, tap Refresh here.", "Refresh")
                if (!shown) return
                continue
            }
            val review = pending.firstOrNull { it.id == select }
                ?: pending.singleOrNull()?.takeIf { !choose }
                ?: when (val picked = ui.pick(pending)) {
                    null -> return
                    "" -> continue
                    else -> pending.first { it.id == picked }
                }
            select = review.id
            val answer = show(review, notice, remaining(review))
            notice = null
            when (answer) {
                null -> {
                    select = null
                    choose = true
                    ui.inform("Request expired", "The code for ${review.name} expired. On that device, request manager access again.")
                    continue
                }
                Answer.Back -> { select = null; choose = true; continue }
                else -> {}
            }
            val code = (answer as? Answer.Approve)?.code
            val outcome = try { reviewer.decide(review, code) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (owed: MobileManagerPromotionPending) {
                // An earlier approval for another device blocks this one, or this one's role entry failed.
                if (!settle() || owed.promotion.request == review.id) { select = null; choose = true }
                else notice = "Enter the code again to approve ${review.name}."
                continue
            }
            catch (unfinished: MobileManagerApprovalUnfinished) {
                select = null
                if (unfinished.denied) ui.inform("Already approved", "${review.name} was already approved, so it wasn't " +
                    "denied. It can't manage this account until its manager access is added.")
                else ui.inform("Manager setup", "The approval for ${review.name} (${review.target}) couldn't be finished, " +
                    "so it can't manage this account yet. On that device, request manager access again.")
                continue
            }
            catch (failure: Exception) {
                when ((failure as? MobileManagerRequestFailure)?.reason ?: (failure as? MobileDeviceIdentityFailure)?.reason) {
                    MobileManagerRequestFailure.WRONG_CODE -> notice = "That code doesn't match. Check the code on the requesting device."
                    "confirmation_required" -> notice = "The decision wasn't confirmed."
                    "approval_pending", "decision_pending" -> notice = "Finish the pending signed device-list change first."
                    "offer_pending" -> notice = MobileManagerOfferMade.PENDING
                    MobileManagerRequestFailure.EXPIRED -> {
                        select = null
                        ui.inform("Request expired", "The code for ${review.name} expired. On that device, request manager access again.")
                    }
                    MobileManagerRequestFailure.CHANGED, MobileManagerRequestFailure.REVIEW -> {
                        select = null
                        ui.inform("Request changed", "The device list or the request changed. Check the current requests.")
                    }
                    else -> notice = "The decision wasn't sent. Check the connection and try again."
                }
                continue
            }
            select = null
            // Approved comes back only once the list names the device a manager.
            when (outcome) {
                MobileManagerResolution.APPROVED -> if (code == null) ui.inform("Already a manager",
                    "${review.name} is already a manager of this account, so it wasn't denied.")
                    else ui.inform("Manager added", added(review.name, review.target))
                MobileManagerResolution.DENIED -> ui.inform("Request denied", "The device can request access again from Account.")
                MobileManagerResolution.CANCELLED -> ui.inform("Request cancelled", "The requesting device cancelled its request.")
            }
        }
    }

    /** Hands [target], now a manager, the account keys, and says how that went. */
    private suspend fun added(name: String, target: String): String {
        val outcome = try { reviewer.handOff(target) } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) { null }
        return when (outcome) {
            MobileHandoffOutcome.SENT, MobileHandoffOutcome.PRESENT -> "On $name, open Account > Devices and Security and tap Finish Manager Setup."
            MobileHandoffOutcome.NO_KEYS -> "$name is now a manager, but this phone doesn't hold the current account keys. " +
                "Open Review Manager Requests on another manager to send them."
            null -> "$name is now a manager, but its account keys weren't sent. Open Review Manager Requests again to send them."
        }
    }

    /** Null once the code expires. */
    private suspend fun show(review: MobileManagerReview, notice: String?, remaining: Long): Answer? = coroutineScope {
        val seen = launch {
            while (!resumed()) delay(250)
            try { reviewer.seen(review) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {}
        }
        try { withTimeoutOrNull(remaining.coerceAtLeast(1)) { ui.enter(review, notice, remaining) } }
        finally { seen.cancel() }
    }

    /** Settles an approval this phone still owes a role entry for, named by its own saved device. False while it's owed. */
    private suspend fun settle(): Boolean {
        val owed = try { reviewer.owed() }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            ui.inform("Manager setup", "Checking an approval whose manager access isn't published didn't finish. " +
                "Check the connection and try again.")
            return false
        } ?: return true
        val promotion = owed.promotion
        val device = "${promotion.name} (${promotion.device})"
        if (!owed.approved) {
            ui.inform("Manager setup", "The approval for $device couldn't be finished. On that device, request manager access again.")
            return true
        }
        return when (ui.owed(promotion)) {
            Owed.BACK -> false
            Owed.PUBLISH -> try {
                reviewer.publish(promotion)
                ui.inform("Manager added", added(promotion.name, promotion.device))
                true
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                ui.inform("Manager setup", if ((failure as? MobileDeviceIdentityFailure)?.reason == "confirmation_required")
                    "Publishing manager access for $device wasn't confirmed."
                    else "Publishing manager access for $device didn't finish. Check the connection and try again.")
                false
            }
            Owed.DISCARD -> try {
                reviewer.discard(promotion)
                ui.inform("Approval discarded", "On ${promotion.name}, request manager access again.")
                true
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) {
                ui.inform("Manager setup", "Discarding the approval for $device didn't finish. Try again.")
                false
            }
        }
    }
}

/** [MobileManagerReviewFlow]'s dialogs. */
internal class MobileManagerReviewScreen(private val activity: Activity, reviewer: MobileManagerReviewFlow.Reviewer,
    resumed: () -> Boolean) : MobileManagerReviewFlow.Ui {
    private val flow = MobileManagerReviewFlow(reviewer, this, resumed, SystemClock::elapsedRealtime)

    suspend fun run(preselect: String?) = flow.run(preselect)

    override suspend fun pick(pending: List<MobileManagerReview>): String? = suspendCancellableCoroutine { waiter ->
        // Names repeat across devices; each row also shows the device ID.
        val rows = pending.map { "${it.name}\n${it.target}" }.toTypedArray()
        val dialog = AlertDialog.Builder(activity).setTitle("Manager requests")
            .setItems(rows) { _, index -> if (waiter.isActive) waiter.resume(pending[index].id) }
            .setNeutralButton("Refresh") { _, _ -> if (waiter.isActive) waiter.resume("") }
            .setNegativeButton("Close") { _, _ -> if (waiter.isActive) waiter.resume(null) }
            .setOnCancelListener { if (waiter.isActive) waiter.resume(null) }.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
    }

    override suspend fun enter(review: MobileManagerReview, notice: String?, remaining: Long): MobileManagerReviewFlow.Answer =
        suspendCancellableCoroutine { waiter ->
            val field = EditText(activity).apply {
                inputType = InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD
                filters = arrayOf(InputFilter.LengthFilter(6))
                hint = "Six-digit code"
                if (Build.VERSION.SDK_INT >= 26) importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
            }
            fun code() = field.text.toString().takeIf { text -> text.length == 6 && text.all { it in '0'..'9' } }
            val expires = DateFormat.getTimeInstance(DateFormat.MEDIUM).format(Date(System.currentTimeMillis() + remaining))
            val message = "${review.name} asks to manage this account.\n\nDevice ID\n${review.target}\n\nSigning key\n" +
                "${review.signingKey}\n\nEncryption key\n${review.encryptionKey}\n\nEnter the code shown on that device. " +
                "It expires at $expires." + (notice?.let { "\n\n$it" } ?: "")
            val dialog = AlertDialog.Builder(activity).setTitle("Manager request").setMessage(message).setView(field)
                .setPositiveButton("Approve", null).setNegativeButton("Deny", null).setNeutralButton("Back", null)
                .setOnCancelListener { if (waiter.isActive) waiter.resume(MobileManagerReviewFlow.Answer.Back) }.create()
            fun finish(answer: MobileManagerReviewFlow.Answer) {
                if (!waiter.isActive) return
                field.text.clear()
                waiter.resume(answer)
                dialog.dismiss()
            }
            dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
            dialog.setOnShowListener {
                val approve = dialog.getButton(DialogInterface.BUTTON_POSITIVE)
                approve.isEnabled = false
                field.addTextChangedListener(object : TextWatcher {
                    override fun beforeTextChanged(text: CharSequence?, start: Int, count: Int, after: Int) {}
                    override fun onTextChanged(text: CharSequence?, start: Int, before: Int, count: Int) {}
                    override fun afterTextChanged(text: Editable?) { approve.isEnabled = code() != null }
                })
                approve.setOnClickListener { code()?.let { finish(MobileManagerReviewFlow.Answer.Approve(it)) } }
                dialog.getButton(DialogInterface.BUTTON_NEGATIVE).setOnClickListener { finish(MobileManagerReviewFlow.Answer.Deny) }
                dialog.getButton(DialogInterface.BUTTON_NEUTRAL).setOnClickListener { finish(MobileManagerReviewFlow.Answer.Back) }
            }
            dialog.show()
            waiter.invokeOnCancellation { activity.runOnUiThread { field.text.clear(); dialog.dismiss() } }
        }

    override suspend fun owed(promotion: MobileManagerPendingPromotion): MobileManagerReviewFlow.Owed =
        suspendCancellableCoroutine { waiter ->
            fun finish(choice: MobileManagerReviewFlow.Owed) { if (waiter.isActive) waiter.resume(choice) }
            val dialog = AlertDialog.Builder(activity).setTitle("Finish manager setup")
                .setMessage("You approved ${promotion.name} as a manager, but its manager access isn't published yet." +
                    "\n\nDevice ID\n${promotion.device}\n\nPublish it now, or discard the approval and request manager " +
                    "access again on that device.")
                .setPositiveButton("Publish") { _, _ -> finish(MobileManagerReviewFlow.Owed.PUBLISH) }
                .setNegativeButton("Discard") { _, _ -> finish(MobileManagerReviewFlow.Owed.DISCARD) }
                .setNeutralButton("Back") { _, _ -> finish(MobileManagerReviewFlow.Owed.BACK) }
                .setOnCancelListener { finish(MobileManagerReviewFlow.Owed.BACK) }.show()
            waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
        }

    override suspend fun ask(title: String, message: String, accept: String): Boolean = suspendCancellableCoroutine { waiter ->
        val dialog = AlertDialog.Builder(activity).setTitle(title).setMessage(message)
            .setPositiveButton(accept) { _, _ -> if (waiter.isActive) waiter.resume(true) }
            .setNegativeButton("Close") { _, _ -> if (waiter.isActive) waiter.resume(false) }
            .setOnCancelListener { if (waiter.isActive) waiter.resume(false) }.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
    }

    override suspend fun inform(title: String, message: String) {
        suspendCancellableCoroutine { waiter ->
            val dialog = AlertDialog.Builder(activity).setTitle(title).setMessage(message)
                .setPositiveButton("OK") { _, _ -> if (waiter.isActive) waiter.resume(Unit) }
                .setOnCancelListener { if (waiter.isActive) waiter.resume(Unit) }.show()
            waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
        }
    }
}
