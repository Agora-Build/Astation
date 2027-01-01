package build.agora.astation_mobile

import android.content.Context
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/** The session this phone is in: the user's own without an agent, or somebody else's. Flutter hears of it on a channel of
 * its own. The twin of the iPhone's `PhoneSession`. */
internal class MobileSessionBridge(private val scope: CoroutineScope,
    /** It is over, whatever ended it. */
    private val ended: () -> Unit) : EventChannel.StreamHandler {
    private var session: MobileSession? = null
    /** The Portal still has to hear that the last one is over. */
    private var telling: Job? = null
    private var screen: MobileTalkScreen? = null
    private var screens: MobileScreens? = null
    /** Flutter's name for it. */
    private var id = 0
    private var update: Job? = null
    private var sink: EventChannel.EventSink? = null
    val isRunning get() = session?.isOver == false

    fun start(id: Int, door: MobileSession.Door, muted: Boolean, portal: MobileRoomHTTP, voice: MobileSessionVoice, pictures: MobileTalkPictures,
        screens: MobileScreens) {
        close()
        this.id = id
        this.screens = screens
        val session = MobileSession(portal, voice, scope, changed = ::show)
        this.session = session
        screen = MobileTalkScreen(pictures, scope, ::show)
        session.start(door, muted)
    }

    /** Astation can't go on: [why] then. */
    fun close(why: String = "") {
        val session = session?.takeUnless { it.isOver } ?: return
        session.stop(why)
        // Flutter hears of the end before a next start.
        showNow()
    }

    /** Stops it while others can still be told. */
    suspend fun finish(within: Long) {
        close()
        showNow()
        withTimeoutOrNull(within) { telling?.join() }
    }

    /** Before the account goes. A guest's has nothing to do with it. */
    suspend fun accountLeaves(within: Long) { if (session?.isGuest != true) finish(within) }

    /** The account has gone. */
    fun accountLeft() { if (session?.isGuest == false) close() }

    /** What Flutter asks of the one that runs. */
    fun handle(method: String, args: Map<*, *>) {
        val session = session?.takeIf { args["id"] == id } ?: return
        when (method) {
            "endSession" -> session.end()
            "leaveSession" -> session.leave()
            "muteSession" -> session.setMuted(args["muted"] == true)
            "askInSession" -> session.ask(args["asks"] == true)
            "addSessionPeople" -> session.addPeople()
            "turnSessionLinkOff" -> session.turnLinkOff()
            "takeOutOfSession" -> session.others.find { it.id == (args["person"] as? Number)?.toLong() }?.let(session::takeOut)
            "shareSessionScreen" -> if (session.state == MobileSession.State.On && !session.isGuest) screen?.share()
            "stopSessionScreen" -> screen?.stop()
        }
    }

    /** Where somebody's screen is shown. */
    fun picture(uid: Long) = screens?.picture(uid)

    private fun show() {
        if (update?.isActive != true) update = scope.launch { delay(50); showNow() }
    }

    private fun showNow() {
        update?.cancel()
        update = null
        val session = session ?: return
        val screen = screen
        if (session.isOver) { this.screen = null; screen?.stop() }
        sink?.success(session.presentation + mapOf("id" to id, "sharing" to (screen?.isShared == true), "screenTrouble" to screen?.trouble))
        if (session.isOver) {
            this.session = null
            screens = null
            telling = scope.launch { session.finish() }
            ended()
        }
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) { this.sink = sink; showNow() }
    override fun onCancel(arguments: Any?) { sink = null }
}

/** The screens of the others, each in a view that Agora draws in. */
internal interface MobileScreens { fun picture(uid: Long): View? }

/** Puts such a view into Flutter's page. */
internal class MobileScreenViews(private val picture: (Long) -> View?) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?) = object : PlatformView {
        private val frame = FrameLayout(context).apply {
            val picture = (args as? Number)?.let { picture(it.toLong()) } ?: return@apply
            (picture.parent as? ViewGroup)?.removeView(picture)
            addView(picture)
        }
        override fun getView() = frame
        override fun dispose() = frame.removeAllViews()
    }
}
