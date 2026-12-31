package build.agora.astation_mobile

import android.media.AudioManager
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import io.agora.rtc2.ChannelMediaOptions
import io.agora.rtc2.Constants
import io.agora.rtc2.IRtcEngineEventHandler
import io.agora.rtc2.RtcEngine
import io.agora.rtc2.RtcEngineConfig
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine

/** The real-time discussion of one agent's chat. Flutter hears of it on a channel of its own: words come often. The twin of
 * the iPhone's `PhoneTalk`. */
internal class MobileDiscussion(private val scope: CoroutineScope, private val app: App) : EventChannel.StreamHandler, MobileTalkChats {
    /** A chat it is or was about. [target] is Flutter's name for it. */
    class Chat(val target: Map<*, *>, val chat: MobileTalkChat, val canvas: MobileTalkCanvas) { val key = key(target) }

    interface App {
        /** Flutter opens an agent's chat, has read it and answers its names. Null: the user hasn't allowed it yet. */
        suspend fun open(target: Map<*, *>, allowed: Boolean): Map<*, *>?
        fun chat(target: Map<*, *>, about: Map<*, *>): Chat
        /** It goes on with the chat of this name. */
        fun switched(chat: String)
        /** It is over, whatever ended it. */
        fun ended()
    }

    private var talk: MobileTalk? = null
    /** Flutter's name for it. */
    private var id = 0
    /** The chat it is about, and all it was about. */
    private var current: Chat? = null
    private var chats = emptyList<Chat>()
    /** The agents Flutter could open, with their targets. */
    private var agents = emptyList<Pair<MobileTalkOther, Map<*, *>>>()
    private var opens = 0
    private var update: Job? = null
    private var sink: EventChannel.EventSink? = null
    val isRunning get() = talk?.isOver == false

    fun start(id: Int, chat: Chat, agents: List<*>, voice: MobileTalkVoice, link: MobileTalkLink, language: String) {
        end()
        this.id = id
        current = chat
        chats = listOf(chat)
        tellAgents(agents)
        val talk = MobileTalk(chat.chat, chat.canvas, this, voice, link, scope, changed = ::show)
        this.talk = talk
        talk.start(language)
    }

    fun end(why: String = "") {
        val talk = talk?.takeUnless { it.isOver } ?: return
        talk.end(why)
        // Flutter hears of the end before a next start.
        showNow()
    }

    /** Something of the chat has changed. */
    fun refresh() { talk?.refresh() }
    fun setMuted(muted: Boolean) { talk?.mute(muted) }
    fun edit(text: String?) { talk?.edit(text) }
    fun sendCard() { talk?.sendCard() }
    fun dropCard() { talk?.dropCard() }
    fun usesCanvas() { talk?.usesCanvas() }
    fun leaveOutCanvas() { talk?.leaveOutCanvas() }
    fun allowChat(allowed: Boolean) { talk?.allowChat(allowed) }
    /** Flutter's list of `user` and `voice`. */
    fun remember(rounds: List<*>) {
        talk?.remember(rounds.mapNotNull { row -> (row as? Map<*, *>)?.let { MobileTalkRound(it["user"] as? String ?: "", it["voice"] as? String ?: "") } })
    }
    fun switchTo(target: Map<*, *>) { agents.find { it.first.id == key(target) }?.let { talk?.go(it.first) } }

    /** Whether it is or was about this chat. */
    fun discusses(target: MobileChatTarget) = isRunning && chats.any { it.key == key(target.host, target.session, target.process) }

    /** The host of the chat it is about now. */
    val host get() = if (isRunning) current?.target?.get("host") as? String else null

    /** Flutter's list of `{target, chat, about}`. */
    fun tellAgents(rows: List<*>) {
        agents = rows.filterIsInstance<Map<*, *>>().mapNotNull { row ->
            val target = row["target"] as? Map<*, *> ?: return@mapNotNull null
            MobileTalkOther(key(target), row["chat"] as? String ?: "", row["about"] as? String ?: "") to target
        }
    }

    override val others get() = agents.map { it.first }.filter { it.id != current?.key }

    override suspend fun open(other: MobileTalkOther, allowed: Boolean): MobileTalkChats.Opened? {
        val open = ++opens
        val target = agents.first { it.first.id == other.id }.second
        val about = app.open(target, allowed) ?: return null
        val chat = chats.find { it.key == other.id } ?: app.chat(target, about)
        // Another switch may have come after this one.
        if (open == opens && isRunning) {
            if (chat !in chats) chats += chat
            current = chat
            app.switched(other.chat)
        }
        return MobileTalkChats.Opened(chat.chat, chat.canvas)
    }

    private fun show() {
        if (update?.isActive != true) update = scope.launch { delay(50); showNow() }
    }

    private fun showNow() {
        update?.cancel()
        update = null
        val talk = talk ?: return
        sink?.success(talk.presentation + mapOf("id" to id, "target" to current?.target))
        if (talk.isOver) { this.talk = null; app.ended() }
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) { this.sink = sink; showNow() }
    override fun onCancel(arguments: Any?) { sink = null }

    private companion object {
        fun key(target: Map<*, *>) = key(target["host"], target["session"], target["processGeneration"])
        fun key(host: Any?, session: Any?, process: Any?) = "$host/$session/$process"
    }
}

/** What a discussion asks of Flutter. */
internal fun MethodChannel.ask(method: String, arguments: Map<String, Any?>, then: (Result<Any?>) -> Unit = {}) =
    invokeMethod(method, arguments, object : MethodChannel.Result {
        override fun success(result: Any?) = then(Result.success(result))
        override fun error(code: String, message: String?, details: Any?) = then(Result.failure(AgentRequestRefused(message ?: MobileAgentTalkChat.REFUSED)))
        override fun notImplemented() = then(Result.failure(AgentRequestRefused(MobileAgentTalkChat.REFUSED)))
    })

internal suspend fun MethodChannel.asked(method: String, arguments: Map<String, Any?>) = suspendCancellableCoroutine<Any?> { next ->
    ask(method, arguments) { it.fold(next::resume, next::resumeWithException) }
}

/** The canvas of the chat [target], on Flutter's side. [send] is the chat's, for the IDs of the canvas's files. */
internal class MobileFlutterCanvas(private val flutter: MethodChannel, target: Map<*, *>,
    private val send: (String, List<String>) -> String) : MobileTalkCanvas {
    private val chat = mapOf("target" to target)
    override fun see(then: (String?) -> Unit) = flutter.ask("see", chat) { then(it.getOrNull() as? String) }
    override fun draw(changes: String) = flutter.ask("draw", chat + ("changes" to changes))
    override fun finish(then: (drawn: Int, leftOut: Int) -> Unit) = flutter.ask("finish", chat) {
        val counts = it.getOrNull() as? List<*>
        then(counts?.getOrNull(0) as? Int ?: 0, counts?.getOrNull(1) as? Int ?: 0)
    }

    override suspend fun send(text: String): String {
        val files = flutter.asked("files", chat)
        return send(text, (files as? List<*>)?.filterIsInstance<String>().orEmpty())
    }
}

/** A discussion's voice on this phone: Agora's engine with the phone's own microphone. It is there only meanwhile, so
 * that voice input and "Listen" find the sound as they left it. */
internal class MobileAgoraVoice(private val activity: FlutterActivity) : MobileTalkVoice {
    override var received: (ByteArray) -> Unit = {}
    override var failed: (String) -> Unit = {}
    private var engine: RtcEngine? = null
    private var joined = false
    private var interrupted = false
    private val audio by lazy { activity.getSystemService(AudioManager::class.java) }
    private val focus = AudioManager.OnAudioFocusChangeListener {}

    override fun join(started: MobileTalkReply.Started) {
        if (engine != null) return
        try {
            val engine = RtcEngine.create(RtcEngineConfig().apply {
                mContext = activity.applicationContext
                mAppId = started.appId
                mEventHandler = events
                mChannelProfile = Constants.CHANNEL_PROFILE_LIVE_BROADCASTING
                mAudioScenario = Constants.AUDIO_SCENARIO_AI_CLIENT
                mAreaCode = RtcEngineConfig.AreaCode.AREA_CODE_GLOB
                // Else the SDK writes a file about each channel.
                mLogConfig = RtcEngineConfig.LogConfig().apply { level = Constants.LOG_LEVEL_NONE }
            })
            this.engine = engine
            activity.lifecycle.addObserver(left)
            // Other sound waits meanwhile. The new request form needs Android 8.
            @Suppress("DEPRECATION")
            audio.requestAudioFocus(focus, AudioManager.STREAM_VOICE_CALL, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
            engine.enableAudio()
            // Headphones that are connected come first.
            engine.setDefaultAudioRoutetoSpeakerphone(true)
            check(engine.joinChannel(started.token, started.channel, started.uid, ChannelMediaOptions().apply {
                clientRoleType = Constants.CLIENT_ROLE_BROADCASTER
                publishMicrophoneTrack = true
                autoSubscribeAudio = true
            }) == 0)
        } catch (_: Exception) { failed(REFUSED) }
    }

    override fun setMuted(muted: Boolean) { engine?.muteLocalAudioStream(muted) }

    override fun leave() {
        val engine = engine ?: return
        this.engine = null
        activity.lifecycle.removeObserver(left)
        engine.leaveChannel()
        RtcEngine.destroy()
        @Suppress("DEPRECATION")
        audio.abandonAudioFocus(focus)
    }

    /** The SDK calls these on a thread of its own. */
    private val events = object : IRtcEngineEventHandler() {
        private fun heard(what: () -> Unit) = activity.runOnUiThread { if (engine != null) what() }
        override fun onJoinChannelSuccess(channel: String?, uid: Int, elapsed: Int) = heard { joined = true }
        override fun onStreamMessage(uid: Int, streamId: Int, data: ByteArray?) = heard { received(data ?: return@heard) }
        override fun onError(code: Int) = heard { if (!joined) failed(REFUSED) }
        override fun onLocalAudioStateChanged(state: Int, reason: Int) = heard {
            val failure = state == Constants.LOCAL_AUDIO_STREAM_STATE_FAILED
            interrupted = failure && reason == Constants.LOCAL_AUDIO_STREAM_REASON_INTERRUPTED
            if (failure && !(interrupted && activity.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))) failed(DEAF)
        }
    }

    /** In front the engine listens again after a call. Behind another app a call ends it, as on the iPhone. */
    private val left = object : DefaultLifecycleObserver {
        override fun onStop(owner: LifecycleOwner) { if (interrupted) failed(DEAF) }
    }

    private companion object {
        val REFUSED = MobileTalk.problem("agora_refused")
        const val DEAF = "This phone couldn’t listen, so the discussion ended."
    }
}
