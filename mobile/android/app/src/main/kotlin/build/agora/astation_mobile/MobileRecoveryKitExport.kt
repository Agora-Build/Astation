package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import android.app.KeyguardManager
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.view.WindowManager
import java.io.IOException
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume

internal class MobileRecoveryKitExport(private val activity: Activity) {
    private enum class Choice { FILE, SAVED, LATER }
    private class Picker(val request: Int, val waiter: CancellableContinuation<Uri?>) {
        var returned = false
        var destination: Uri? = null
    }
    private var picker: Picker? = null
    val choosingFile get() = picker != null

    suspend fun review(text: String, current: () -> Boolean, alreadySaved: Boolean = false): Boolean {
        fun checkReview() {
            if (!current() || activity.getSystemService(KeyguardManager::class.java).isDeviceLocked)
                throw MobileDeviceIdentityFailure("context_changed")
        }
        var message = "Keep a private copy somewhere you can reach if you lose this phone."
        while (true) {
            checkReview()
            when (choose(message, text, alreadySaved)) {
                Choice.LATER -> return false
                Choice.SAVED -> { checkReview(); return true }
                Choice.FILE -> {
                    checkReview()
                    try {
                        val destination = selectDestination() ?: continue
                        checkReview()
                        require(destination.scheme == ContentResolver.SCHEME_CONTENT && !destination.authority.isNullOrBlank())
                        withContext(Dispatchers.IO) {
                            val output = activity.contentResolver.openOutputStream(destination, "wt") ?: throw IOException()
                            output.use {
                                withContext(Dispatchers.Main.immediate) { checkReview() }
                                currentCoroutineContext().ensureActive()
                                val bytes = text.toByteArray(Charsets.UTF_8)
                                try { it.write(bytes) } finally { bytes.fill(0) }
                            }
                        }
                        message = "Recovery Kit saved to the selected file."
                    } catch (error: CancellationException) { throw error }
                    catch (error: MobileDeviceIdentityFailure) { throw error }
                    catch (_: Exception) { message = "Could not save the file. Choose a location and try again." }
                }
            }
        }
    }

    private suspend fun choose(message: String, text: String, alreadySaved: Boolean): Choice = suspendCancellableCoroutine { waiter ->
        fun select(choice: Choice) { if (waiter.isActive) waiter.resume(choice) }
        val dialog = AlertDialog.Builder(activity).setTitle(if (alreadySaved) "Recovery Kit" else "Save your Recovery Kit").setMessage("$message\n\n$text")
            .setNeutralButton("Save to file") { _, _ -> select(Choice.FILE) }
            .setPositiveButton(if (alreadySaved) "Done" else "I saved the kit") { _, _ -> select(Choice.SAVED) }
            .apply { if (!alreadySaved) setNegativeButton("Later") { _, _ -> select(Choice.LATER) } }
            .setOnCancelListener { select(Choice.LATER) }.create()
        dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        dialog.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
    }

    @Suppress("DEPRECATION")
    private suspend fun selectDestination(): Uri? = suspendCancellableCoroutine { waiter ->
        check(picker == null)
        val pending = Picker(nextRequest, waiter)
        nextRequest = if (nextRequest == 3099) 2000 else nextRequest + 1
        picker = pending
        waiter.invokeOnCancellation { activity.runOnUiThread { if (picker === pending) picker = null } }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
            .setType("text/plain").putExtra(Intent.EXTRA_TITLE, "Astation Recovery Kit.txt")
        try { activity.startActivityForResult(intent, pending.request) }
        catch (error: Exception) { picker = null; throw error }
    }

    fun onResult(request: Int, result: Int, data: Intent?): Boolean {
        val pending = picker ?: return false
        if (pending.request != request || pending.returned) return false
        pending.returned = true
        pending.destination = if (result == Activity.RESULT_OK) data?.data else null
        return true
    }

    // Android delivers the result while the activity can still be stopped.
    fun onPostResume() {
        val pending = picker?.takeIf { it.returned } ?: return
        picker = null
        if (pending.waiter.isActive) pending.waiter.resume(pending.destination)
    }

    private companion object {
        // Distinct from the login, camera and device-credential request codes.
        var nextRequest = 2000
    }
}
