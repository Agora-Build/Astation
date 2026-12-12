package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import android.app.KeyguardManager
import android.content.ContentResolver
import android.content.Intent
import android.view.WindowManager
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume

internal class MobileRecoveryKitExport(private val activity: Activity, private val external: MobileActivityResult) {
    private enum class Choice { FILE, SAVED, LATER }
    suspend fun review(text: String, current: () -> Boolean, alreadySaved: Boolean = false, title: String = "Recovery Kit"): Boolean {
        fun checkReview() {
            if (!current() || activity.getSystemService(KeyguardManager::class.java).isDeviceLocked)
                throw MobileDeviceIdentityFailure("context_changed")
        }
        var message = "Keep a private copy somewhere you can reach if you lose this phone."
        while (true) {
            checkReview()
            when (choose(message, text, alreadySaved, title)) {
                Choice.LATER -> return false
                Choice.SAVED -> { checkReview(); return true }
                Choice.FILE -> {
                    checkReview()
                    try {
                        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE)
                            .setType("text/plain").putExtra(Intent.EXTRA_TITLE, "Astation $title.txt")
                        val destination = external.open(intent)?.data ?: continue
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
                        message = "$title saved to the selected file."
                    } catch (error: CancellationException) { throw error }
                    catch (error: MobileDeviceIdentityFailure) { throw error }
                    catch (_: Exception) { message = "Could not save the file. Choose a location and try again." }
                }
            }
        }
    }

    private suspend fun choose(message: String, text: String, alreadySaved: Boolean, title: String): Choice = suspendCancellableCoroutine { waiter ->
        fun select(choice: Choice) { if (waiter.isActive) waiter.resume(choice) }
        val dialog = AlertDialog.Builder(activity).setTitle(if (alreadySaved) title else "Save your Recovery Kit").setMessage("$message\n\n$text")
            .setNeutralButton("Save to file") { _, _ -> select(Choice.FILE) }
            .setPositiveButton(if (alreadySaved) "Done" else "I saved the kit") { _, _ -> select(Choice.SAVED) }
            .apply { if (!alreadySaved) setNegativeButton("Later") { _, _ -> select(Choice.LATER) } }
            .setOnCancelListener { select(Choice.LATER) }.create()
        dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        dialog.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
    }
}
