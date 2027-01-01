package build.agora.astation_mobile

import android.Manifest
import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat

/** A discussion or a session goes on behind other apps and on a locked phone only while such a service runs, and its notification
 * is the sign of it. They themselves are [MobileDiscussion]'s and [MobileSessionBridge]'s. */
class MobileTalkService : Service() {
    override fun onBind(intent: Intent?) = null

    private var chat: String? = null
    private var sharesScreen = false

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == END) end?.invoke("")
        if (end == null) stopSelf()
        else try {
            running = this
            chat = intent?.getStringExtra(CHAT)
            show()
        } catch (_: RuntimeException) { end?.invoke(kind.problem) }
        return START_NOT_STICKY
    }

    /** Android refuses one that listens without the permission to. */
    private fun show() = ServiceCompat.startForeground(this, NOTIFICATION, notification(this, chat),
        (if (Build.VERSION.SDK_INT < 30) 0
            else if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            else ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK) or
            (if (sharesScreen && Build.VERSION.SDK_INT >= 29) ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION else 0))

    override fun onDestroy() { if (running === this) running = null }

    /** Astation was swept away. */
    override fun onTaskRemoved(rootIntent: Intent?) { end?.invoke("") }

    enum class Kind(val channel: String, val title: String, val problem: String) {
        DISCUSSION("discussion", "Real-time discussion", MobileTalk.problem("")),
        SESSION("session", "Session", "The session couldn’t start. Try again."),
    }

    companion object {
        private const val NOTIFICATION = 1
        private const val CHAT = "chat"
        private const val END = "build.agora.astation.END_DISCUSSION"
        /** Ends the discussion, with a reason unless the owner did it. */
        private var end: ((String) -> Unit)? = null
        private var kind = Kind.DISCUSSION
        private var running: MobileTalkService? = null

        /** Only with Astation in front: Android gives the microphone to no other. */
        fun start(context: Context, kind: Kind, chat: String?, end: (String) -> Unit) {
            if (Build.VERSION.SDK_INT >= 26) context.getSystemService(NotificationManager::class.java)
                .createNotificationChannel(NotificationChannel(kind.channel, kind.title, NotificationManager.IMPORTANCE_LOW))
            this.end = end
            this.kind = kind
            try { context.startService(Intent(context, MobileTalkService::class.java).putExtra(CHAT, chat)) }
            catch (_: IllegalStateException) { end(kind.problem) }
        }

        /** It goes on about another chat. Started again from behind another app, the service could lose the microphone. */
        @SuppressLint("NotificationPermission") // Shown only where it may be, as from [start]: a discussion asks for nothing more.
        fun rename(context: Context, chat: String) {
            running?.chat = chat
            if (end != null) context.getSystemService(NotificationManager::class.java).notify(NOTIFICATION, notification(context, chat))
        }

        private fun notification(context: Context, chat: String?) = NotificationCompat.Builder(context, kind.channel)
            .setSmallIcon(R.drawable.ic_discussion)
            .setContentTitle(kind.title)
            .setContentText(chat)
            .setOngoing(true)
            .setSilent(true)
            .setContentIntent(PendingIntent.getActivity(context, 0, context.packageManager.getLaunchIntentForPackage(context.packageName),
                PendingIntent.FLAG_IMMUTABLE))
            .apply {
                // A session ends for everybody, which the page asks about.
                if (kind == Kind.DISCUSSION) addAction(0, "End", PendingIntent.getService(context, 0, Intent(context, MobileTalkService::class.java).setAction(END),
                    PendingIntent.FLAG_IMMUTABLE))
            }
            .build()

        /** After the owner's yes, and only while the screen is shared. */
        fun shareScreen(shares: Boolean) {
            if (shares) return checkNotNull(running).run { sharesScreen = true; show() }
            running?.sharesScreen = false
            // Behind another app Android may refuse to change it. It goes with the discussion then.
            try { running?.show() } catch (_: RuntimeException) {}
        }

        /** The microphone was off until now. */
        fun listen() { try { running?.show() } catch (_: RuntimeException) {} }

        fun stop(context: Context) {
            end = null
            context.stopService(Intent(context, MobileTalkService::class.java))
        }
    }
}
