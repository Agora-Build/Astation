package build.agora.astation_mobile

import android.app.Activity
import android.content.Intent
import kotlinx.coroutines.CancellableContinuation
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

/** Return a browser or file-picker result only after the managing activity resumes. */
internal class MobileActivityResult(private val activity: Activity) {
    private class Pending(val code: Int, val waiter: CancellableContinuation<Intent?>) {
        var returned = false
        var data: Intent? = null
    }
    private var pending: Pending? = null
    val waiting get() = pending != null

    @Suppress("DEPRECATION")
    suspend fun open(intent: Intent): Intent? = suspendCancellableCoroutine { waiter ->
        check(pending == null)
        val call = Pending(nextRequest, waiter)
        nextRequest = if (nextRequest == 3099) 2000 else nextRequest + 1
        pending = call
        waiter.invokeOnCancellation { activity.runOnUiThread { if (pending === call) pending = null } }
        try { activity.startActivityForResult(intent, call.code) }
        catch (error: Exception) { pending = null; throw error }
    }

    fun onResult(request: Int, result: Int, data: Intent?): Boolean {
        val call = pending ?: return false
        if (call.code != request || call.returned) return false
        call.returned = true
        call.data = data.takeIf { result == Activity.RESULT_OK }
        return true
    }

    fun onPostResume() {
        val call = pending?.takeIf { it.returned } ?: return
        pending = null
        if (call.waiter.isActive) call.waiter.resume(call.data)
    }

    private companion object {
        // Distinct from the account login, camera and device-credential requests.
        var nextRequest = 2000
    }
}
