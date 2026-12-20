package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import android.content.DialogInterface
import android.os.Build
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
 * resumed. Notices never answer a request; only this screen does.
 */
internal class MobileManagerReviewScreen(private val activity: Activity, private val reviewer: Reviewer,
    private val resumed: () -> Boolean) {

    interface Reviewer {
        /** Finishes an approval whose role entry is still owed; a message for the owner, or null. */
        suspend fun resume(): String?
        suspend fun inbox(): MobileManagerInbox
        suspend fun seen(review: MobileManagerReview)
        suspend fun decide(review: MobileManagerReview, code: String?): MobileManagerResolution
    }

    private sealed interface Answer {
        class Approve(val code: String) : Answer
        object Deny : Answer
        object Back : Answer
        object Expired : Answer
    }

    suspend fun run(preselect: String?) {
        try { reviewer.resume()?.let { inform("Manager setup", it) } }
        catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) {
            inform("Manager setup", "Publishing manager access for a device you approved didn't finish. " +
                "Check the connection and reopen Review Manager Requests.")
        }
        var select = preselect
        var choose = false
        var notice: String? = null
        while (true) {
            val inbox = try { reviewer.inbox() }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (_: Exception) {
                if (!ask("Couldn't load requests", "Check the Station connection and try again.", "Retry")) return
                continue
            }
            val now = System.currentTimeMillis()
            val pending = inbox.requests.filter { now < it.expires }
            if (pending.isEmpty()) {
                select = null
                notice = null
                val expired = inbox.recentlyExpired || inbox.requests.isNotEmpty()
                val shown = if (expired) ask("Request expired",
                    "On the requesting device, tap Request Manager Access for a new code. Then tap Refresh here.", "Refresh")
                else ask("No pending requests",
                    "On the other device, open Account and tap Request Manager Access. When it shows a code, tap Refresh here.", "Refresh")
                if (!shown) return
                continue
            }
            val review = pending.firstOrNull { it.id == select }
                ?: pending.singleOrNull()?.takeIf { !choose }
                ?: when (val picked = pick(pending)) {
                    null -> return
                    "" -> continue
                    else -> pending.first { it.id == picked }
                }
            select = review.id
            val answer = show(review, notice)
            notice = null
            when (answer) {
                Answer.Back -> { select = null; choose = true; continue }
                Answer.Expired -> {
                    select = null
                    choose = true
                    inform("Request expired", "The code for ${review.name} expired. On that device, request manager access again.")
                    continue
                }
                else -> {}
            }
            val code = (answer as? Answer.Approve)?.code
            val outcome = try { reviewer.decide(review, code) }
            catch (cancelled: CancellationException) { throw cancelled }
            catch (failure: Exception) {
                val reason = (failure as? MobileManagerRequestFailure)?.reason ?: (failure as? MobileDeviceIdentityFailure)?.reason
                when (reason) {
                    MobileManagerRequestFailure.WRONG_CODE -> notice = "That code doesn't match. Check the code on the requesting device."
                    "confirmation_required" -> notice = "The decision wasn't confirmed."
                    "promotion_pending" -> {
                        select = null
                        inform("Approval recorded", "${review.name} was approved, but its manager access isn't published yet. " +
                            "Reopen Review Manager Requests to finish.")
                    }
                    "approval_pending", "decision_pending" -> notice = "Finish the pending signed device-list change first."
                    MobileManagerRequestFailure.EXPIRED -> {
                        select = null
                        inform("Request expired", "The code for ${review.name} expired. On that device, request manager access again.")
                    }
                    MobileManagerRequestFailure.CHANGED, MobileManagerRequestFailure.REVIEW -> {
                        select = null
                        inform("Request changed", "The device list or the request changed. Check the current requests.")
                    }
                    else -> notice = "The decision wasn't sent. Check the connection and try again."
                }
                continue
            }
            select = null
            when (outcome) {
                MobileManagerResolution.APPROVED -> inform("Manager added", "${review.name} can now manage this account. " +
                    "This phone doesn't hand over the account keys: open Review Manager Requests on a manager Mac to send " +
                    "them, then finish setup on that device.")
                MobileManagerResolution.DENIED -> inform("Request denied", "The device can request access again from Account.")
                MobileManagerResolution.CANCELLED -> inform("Request cancelled", "The requesting device cancelled its request.")
            }
        }
    }

    /** The chosen request's ID, "" to refresh, or null to close. */
    private suspend fun pick(pending: List<MobileManagerReview>): String? = suspendCancellableCoroutine { waiter ->
        // Names repeat across devices; each row also shows the device ID.
        val rows = pending.map { "${it.name}\n${it.target}" }.toTypedArray()
        val dialog = AlertDialog.Builder(activity).setTitle("Manager requests")
            .setItems(rows) { _, index -> if (waiter.isActive) waiter.resume(pending[index].id) }
            .setNeutralButton("Refresh") { _, _ -> if (waiter.isActive) waiter.resume("") }
            .setNegativeButton("Close") { _, _ -> if (waiter.isActive) waiter.resume(null) }
            .setOnCancelListener { if (waiter.isActive) waiter.resume(null) }.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
    }

    private suspend fun show(review: MobileManagerReview, notice: String?): Answer = coroutineScope {
        val seen = launch {
            while (!resumed()) delay(250)
            try { reviewer.seen(review) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {}
        }
        try {
            withTimeoutOrNull((review.expires - System.currentTimeMillis()).coerceAtLeast(1)) { codeEntry(review, notice) }
                ?: Answer.Expired
        } finally { seen.cancel() }
    }

    private suspend fun codeEntry(review: MobileManagerReview, notice: String?): Answer = suspendCancellableCoroutine { waiter ->
        val field = EditText(activity).apply {
            inputType = InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD
            filters = arrayOf(InputFilter.LengthFilter(6))
            hint = "Six-digit code"
            if (Build.VERSION.SDK_INT >= 26) importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO
        }
        fun code() = field.text.toString().takeIf { text -> text.length == 6 && text.all { it in '0'..'9' } }
        val expires = DateFormat.getTimeInstance(DateFormat.MEDIUM).format(Date(review.expires))
        val message = "${review.name} asks to manage this account.\n\nDevice ID\n${review.target}\n\nSigning key\n" +
            "${review.signingKey}\n\nEncryption key\n${review.encryptionKey}\n\nEnter the code shown on that device. " +
            "It expires at $expires." + (notice?.let { "\n\n$it" } ?: "")
        val dialog = AlertDialog.Builder(activity).setTitle("Manager request").setMessage(message).setView(field)
            .setPositiveButton("Approve", null).setNegativeButton("Deny", null).setNeutralButton("Back", null)
            .setOnCancelListener { if (waiter.isActive) waiter.resume(Answer.Back) }.create()
        fun finish(answer: Answer) {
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
            approve.setOnClickListener { code()?.let { finish(Answer.Approve(it)) } }
            dialog.getButton(DialogInterface.BUTTON_NEGATIVE).setOnClickListener { finish(Answer.Deny) }
            dialog.getButton(DialogInterface.BUTTON_NEUTRAL).setOnClickListener { finish(Answer.Back) }
        }
        dialog.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { field.text.clear(); dialog.dismiss() } }
    }

    private suspend fun ask(title: String, message: String, accept: String): Boolean = suspendCancellableCoroutine { waiter ->
        val dialog = AlertDialog.Builder(activity).setTitle(title).setMessage(message)
            .setPositiveButton(accept) { _, _ -> if (waiter.isActive) waiter.resume(true) }
            .setNegativeButton("Close") { _, _ -> if (waiter.isActive) waiter.resume(false) }
            .setOnCancelListener { if (waiter.isActive) waiter.resume(false) }.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
    }

    private suspend fun inform(title: String, message: String) {
        suspendCancellableCoroutine { waiter ->
            val dialog = AlertDialog.Builder(activity).setTitle(title).setMessage(message)
                .setPositiveButton("OK") { _, _ -> if (waiter.isActive) waiter.resume(Unit) }
                .setOnCancelListener { if (waiter.isActive) waiter.resume(Unit) }.show()
            waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
        }
    }
}
