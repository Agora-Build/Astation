package build.agora.astation_mobile

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat

/** A discussion goes on behind other apps and on a locked phone only while such a service runs, and its notification
 * is the sign of it. The discussion itself is [MobileDiscussion]'s. */
class MobileTalkService : Service() {
    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == END) end?.invoke("")
        if (end == null) stopSelf()
        else try {
            ServiceCompat.startForeground(this, 1, notification(intent?.getStringExtra(CHAT)),
                if (Build.VERSION.SDK_INT >= 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0)
        } catch (_: RuntimeException) { end?.invoke(MobileTalk.problem("")) }
        return START_NOT_STICKY
    }

    /** Astation was swept away. */
    override fun onTaskRemoved(rootIntent: Intent?) { end?.invoke("") }

    private fun notification(chat: String?) = NotificationCompat.Builder(this, CHANNEL)
        .setSmallIcon(R.drawable.ic_discussion)
        .setContentTitle(TITLE)
        .setContentText(chat)
        .setOngoing(true)
        .setSilent(true)
        .setContentIntent(PendingIntent.getActivity(this, 0, packageManager.getLaunchIntentForPackage(packageName),
            PendingIntent.FLAG_IMMUTABLE))
        .addAction(0, "End", PendingIntent.getService(this, 0, Intent(this, MobileTalkService::class.java).setAction(END),
            PendingIntent.FLAG_IMMUTABLE))
        .build()

    companion object {
        private const val CHANNEL = "discussion"
        private const val TITLE = "Real-time discussion"
        private const val CHAT = "chat"
        private const val END = "build.agora.astation.END_DISCUSSION"
        /** Ends the discussion, with a reason unless the owner did it. */
        private var end: ((String) -> Unit)? = null

        /** Only with Astation in front: Android gives the microphone to no other. */
        fun start(context: Context, chat: String, end: (String) -> Unit) {
            if (Build.VERSION.SDK_INT >= 26) context.getSystemService(NotificationManager::class.java)
                .createNotificationChannel(NotificationChannel(CHANNEL, TITLE, NotificationManager.IMPORTANCE_LOW))
            this.end = end
            try { context.startService(Intent(context, MobileTalkService::class.java).putExtra(CHAT, chat)) }
            catch (_: IllegalStateException) { end(MobileTalk.problem("")) }
        }

        fun stop(context: Context) {
            end = null
            context.stopService(Intent(context, MobileTalkService::class.java))
        }
    }
}
