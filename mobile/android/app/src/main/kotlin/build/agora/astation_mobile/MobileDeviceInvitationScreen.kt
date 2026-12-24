package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import android.graphics.Bitmap
import android.graphics.Color
import android.view.WindowManager
import android.widget.ImageView
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

internal class MobileDeviceInvitationScreen(private val activity: Activity,
    private val review: suspend (String, String, String) -> Boolean,
    private val owner: suspend (String, String) -> Boolean) {

    suspend fun run(manager: MobileDeviceInvitations): String? = coroutineScope {
        var qr: AlertDialog? = null
        var displayed: String? = null
        var cancelInvitation = false
        var roles: List<String>? = null
        fun closeCode() { qr?.dismiss(); qr = null; displayed = null }
        try {
            while (true) {
                if (cancelInvitation) { manager.cancel(); return@coroutineScope "Invitation cancelled." }
                val step = manager.read(roles)
                roles = null
                if (cancelInvitation) continue
                if (step !is MobileDeviceInvitations.Step.Scan) closeCode()
                when (step) {
                    MobileDeviceInvitations.Step.Choose -> roles = chooseAccess() ?: return@coroutineScope null
                    is MobileDeviceInvitations.Step.Scan -> {
                        val id = step.invitation.value().getString("id")
                        if (displayed != id) {
                            closeCode()
                            qr = showCode(step.invitation, { cancelInvitation = true }, {
                                this@coroutineScope.coroutineContext[kotlinx.coroutines.Job]?.cancel(CancellationException("Invitation closed"))
                            })
                            displayed = id
                        }
                        delay(2_000)
                    }
                    is MobileDeviceInvitations.Step.Review -> {
                        val applicant = org.json.JSONObject(step.request).getJSONObject("body")
                        val name = applicant.getString("name")
                        val access = MobileDeviceEnrollment.strings(applicant.getJSONArray("roles")).joinToString(" and ")
                        val code = MobileDeviceEnrollment.safetyCode(step.request)
                        if (!review("Compare the safety code", "$name\n\n$code\n\nCompare both devices before granting $access access.", "Codes match")) {
                            manager.cancel()
                            return@coroutineScope null
                        }
                        manager.approve(step) { owner("Approve trusted device", "Grant $access access to $name?") }
                    }
                    MobileDeviceInvitations.Step.Approved -> {
                        manager.cancel() // Keeps the sealed response available until its original expiry.
                        return@coroutineScope "Access approved. Finish setup on the other device."
                    }
                    is MobileDeviceInvitations.Step.DeviceIdAlreadyUsed -> {
                        val detail = "Device ID " + step.device + " was used on this list before. Check its access in Account > Devices and Security."
                        if (review("Device ID already used", detail, "Close invitation")) manager.cancel()
                        return@coroutineScope null
                    }
                    is MobileDeviceInvitations.Step.ExpiredPending -> {
                        val detail = "The code expired before Station confirmed " + step.roles.joinToString(" and ") + " access for " +
                            step.device + ". Retry to record the saved approval. The expired code can no longer deliver setup keys."
                        if (!review("Check signed approval", detail, "Retry signed approval")) return@coroutineScope null
                        manager.retryExpired(step) { owner("Record signed approval", step.device) }
                    }
                    is MobileDeviceInvitations.Step.ExpiredRecorded -> {
                        manager.cancel()
                        return@coroutineScope "Station recorded the approval for " + step.device + ". The setup code has expired."
                    }
                }
            }
            @Suppress("UNREACHABLE_CODE") null
        } finally { closeCode() }
    }

    private suspend fun chooseAccess(): List<String>? = suspendCancellableCoroutine { waiter ->
        val dialog = AlertDialog.Builder(activity).setTitle("Add a trusted device")
            .setItems(arrayOf("View only", "View and control")) { _, index ->
                if (waiter.isActive) waiter.resume(if (index == 0) listOf("view") else listOf("control", "view"))
            }.setNegativeButton("Cancel") { _, _ -> if (waiter.isActive) waiter.resume(null) }
            .setOnCancelListener { if (waiter.isActive) waiter.resume(null) }.show()
        waiter.invokeOnCancellation { activity.runOnUiThread { dialog.dismiss() } }
    }

    private fun showCode(invitation: MobileEnrollmentInvitation, cancel: () -> Unit, close: () -> Unit): AlertDialog {
        val size = activity.resources.displayMetrics.widthPixels.coerceIn(280, 840)
        val matrix = QRCodeWriter().encode(invitation.json(), BarcodeFormat.QR_CODE, size, size,
            mapOf(EncodeHintType.CHARACTER_SET to "UTF-8", EncodeHintType.MARGIN to 4))
        val pixels = IntArray(size * size) { index -> if (matrix[index % size, index / size]) Color.BLACK else Color.WHITE }
        val bitmap = Bitmap.createBitmap(pixels, size, size, Bitmap.Config.ARGB_8888)
        val image = ImageView(activity).apply {
            contentDescription = "Private device setup QR code"
            adjustViewBounds = true
            maxHeight = (activity.resources.displayMetrics.heightPixels * 0.45).toInt()
            setImageBitmap(bitmap)
        }
        return AlertDialog.Builder(activity).setTitle("Scan on the other device")
            .setMessage("Sign in to the same Agora.Build account and scan this code in Astation.")
            .setView(image).setNegativeButton("Cancel invitation") { _, _ -> cancel() }
            .setPositiveButton("Close") { _, _ -> close() }.setOnCancelListener { close() }.create().also {
                it.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                it.setOnDismissListener { image.setImageDrawable(null) }
                it.show()
            }
    }
}
