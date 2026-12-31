package build.agora.astation_mobile

import android.annotation.SuppressLint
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
            ServiceCompat.startForeground(this, NOTIFICATION, notification(this, intent?.getStringExtra(CHAT)),
                if (Build.VERSION.SDK_INT >= 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0)
        } catch (_: RuntimeException) { end?.invoke(MobileTalk.problem("")) }
        return START_NOT_STICKY
    }

    /** Astation was swept away. */
    override fun onTaskRemoved(rootIntent: Intent?) { end?.invoke("") }

    companion object {
        private const val NOTIFICATION = 1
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

        /** It goes on about another chat. Started again from behind another app, the service could lose the microphone. */
        @SuppressLint("NotificationPermission") // Shown only where it may be, as from [start]: a discussion asks for nothing more.
        fun rename(context: Context, chat: String) {
            if (end != null) context.getSystemService(NotificationManager::class.java).notify(NOTIFICATION, notification(context, chat))
        }

        private fun notification(context: Context, chat: String?) = NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_discussion)
            .setContentTitle(TITLE)
            .setContentText(chat)
            .setOngoing(true)
            .setSilent(true)
            .setContentIntent(PendingIntent.getActivity(context, 0, context.packageManager.getLaunchIntentForPackage(context.packageName),
                PendingIntent.FLAG_IMMUTABLE))
            .addAction(0, "End", PendingIntent.getService(context, 0, Intent(context, MobileTalkService::class.java).setAction(END),
                PendingIntent.FLAG_IMMUTABLE))
            .build()

        fun stop(context: Context) {
            end = null
            context.stopService(Intent(context, MobileTalkService::class.java))
        }
    }
}
