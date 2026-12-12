package build.agora.astation_mobile

import android.app.Activity
import android.app.AlertDialog
import android.os.Build
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.FrameLayout
import com.google.zxing.BarcodeFormat
import com.journeyapps.barcodescanner.BarcodeView
import com.journeyapps.barcodescanner.CameraPreview
import com.journeyapps.barcodescanner.DefaultDecoderFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

internal class MobileDeviceJoinScreen(private val activity: Activity, private val current: () -> Boolean,
    private val cameraPermission: suspend () -> Boolean, private val confirm: suspend (String, String) -> Boolean) {
    suspend fun run(applicant: MobileDeviceApplicant): String? {
        val pending = applicant.pending() ?: run {
            if (!cameraPermission()) throw MobileDeviceIdentityFailure("camera_permission")
            if (!current()) throw MobileDeviceIdentityFailure("context_changed")
            val qr = scan() ?: return null
            val name = Build.MODEL.trim().takeIf { it.isNotEmpty() && it.toByteArray().size <= 80 &&
                it.none { ch -> Character.getType(ch) in setOf(Character.CONTROL.toInt(), Character.FORMAT.toInt()) } } ?: "Android"
            applicant.apply(qr, name) { roles ->
                current() && confirm("Join this device list", "Request " + roles.joinToString(" and ") + " access for this phone?")
            }
        }
        return waitForApproval(applicant, pending)
    }

    /** The decoded setup secret stays inside the app. No scanner intent, clipboard, or Flutter bridge carries it. */
    private suspend fun scan(): String? {
        val camera = BarcodeView(activity).apply { decoderFactory = DefaultDecoderFactory(listOf(BarcodeFormat.QR_CODE)) }
        val viewport = FrameLayout(activity).apply {
            val height = (activity.resources.displayMetrics.heightPixels * 0.45).toInt()
            addView(camera, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, height))
        }
        var dialog: AlertDialog? = null
        try {
            return suspendCancellableCoroutine { waiter ->
                camera.addStateListener(object : CameraPreview.StateListener {
                    override fun previewSized() {}
                    override fun previewStarted() {}
                    override fun previewStopped() {}
                    override fun cameraClosed() {}
                    override fun cameraError(error: Exception) {
                        if (waiter.isActive) waiter.resumeWithException(MobileDeviceIdentityFailure("camera_unavailable"))
                    }
                })
                dialog = AlertDialog.Builder(activity).setTitle("Scan setup code")
                    .setMessage("Point the camera at the QR code on your trusted device.").setView(viewport)
                    .setNegativeButton("Cancel") { _, _ -> if (waiter.isActive) waiter.resume(null) }
                    .setOnCancelListener { if (waiter.isActive) waiter.resume(null) }.create().also {
                        it.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        it.show()
                    }
                camera.decodeSingle { result -> if (waiter.isActive && current()) waiter.resume(result.text) }
                camera.resume()
            }
        } finally {
            camera.pause()
            dialog?.dismiss()
        }
    }

    private suspend fun waitForApproval(applicant: MobileDeviceApplicant, pending: MobileDeviceApplicant.Pending): String? = coroutineScope {
        var discard = false
        var reconnecting = false
        val instructions = pending.code + "\n\nApprove this phone on your trusted device if both codes match."
        val waiting = AlertDialog.Builder(activity).setTitle("Compare the safety code")
            .setMessage(instructions)
            .setPositiveButton("Close") { _, _ -> coroutineContext[Job]?.cancel(CancellationException("Setup closed")) }
            .setNegativeButton("Cancel setup") { _, _ ->
                discard = true
                coroutineContext[Job]?.cancel(CancellationException("Setup cancelled"))
            }
            .setOnCancelListener { coroutineContext[Job]?.cancel(CancellationException("Setup closed")) }.create()
        waiting.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        waiting.show()
        try {
            while (current()) {
                try {
                    if (applicant.refresh(pending)) return@coroutineScope "Access approved. Open Agents to choose a paired host."
                    if (reconnecting) waiting.setMessage(instructions)
                    reconnecting = false
                } catch (failure: Exception) {
                    val reason = when (failure) {
                        is MobileEnrollmentTransportFailure -> failure.reason
                        is MobileLoginFailure -> failure.code
                        else -> throw failure
                    }
                    when (reason) {
                        "closed", "conflict", "not_found" -> {
                            waiting.setMessage("This code is no longer available. Tap Cancel setup, then scan a new code from your trusted device.")
                            awaitCancellation()
                        }
                        "unavailable" -> {
                            reconnecting = true
                            waiting.setMessage(pending.code + "\n\nWaiting to reconnect to Station.")
                        }
                        else -> throw failure
                    }
                }
                delay(2_000)
            }
            null
        } finally {
            waiting.dismiss()
            if (discard && current()) applicant.cancel(pending)
        }
    }
}
