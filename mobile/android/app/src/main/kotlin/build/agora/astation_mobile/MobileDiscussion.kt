package build.agora.astation_mobile

import android.app.Activity
import android.content.Intent
import android.media.AudioManager
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.TextureView
import android.view.View
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import io.agora.rtc2.ChannelMediaOptions
import io.agora.rtc2.Constants
import io.agora.rtc2.IRtcEngineEventHandler
import io.agora.rtc2.RtcEngine
import io.agora.rtc2.RtcEngineConfig
import io.agora.rtc2.ScreenCaptureParameters
import io.agora.rtc2.video.VideoCanvas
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
import kotlinx.coroutines.withTimeoutOrNull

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
    /** The Portal still has to hear that the last one is over. */
    private var telling: Job? = null
    private var screen: MobileTalkScreen? = null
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

    fun start(id: Int, chat: Chat, agents: List<*>, voice: MobileTalkVoice, pictures: MobileTalkPictures, link: MobileTalkLink,
        language: String, rooms: MobileTalk.Rooms? = null) {
        end()
        this.id = id
        current = chat
        chats = listOf(chat)
        tellAgents(agents)
        val talk = MobileTalk(chat.chat, chat.canvas, this, voice, link, scope, rooms = rooms, changed = ::show)
        this.talk = talk
        screen = MobileTalkScreen(pictures, scope, ::show)
        talk.start(language)
    }

    fun end(why: String = "") {
        val talk = talk?.takeUnless { it.isOver } ?: return
        talk.end(why)
        // Flutter hears of the end before a next start.
        showNow()
    }

    /** Before a sign-out: ends it while others can still be told. */
    suspend fun finish(within: Long) {
        end()
        showNow()
        withTimeoutOrNull(within) { telling?.join() }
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
    fun addPeople() { talk?.addPeople() }
    /** Null is the user. */
    fun letHear(person: Long?) { talk?.letHear(person) }
    fun notNow(person: Long) { talk?.notNow(person) }
    fun takeOut(person: Long) { talk?.takeOut(person) }
    fun turnLinkOff() { talk?.turnLinkOff() }
    fun bringVoiceAIBack() { talk?.bringVoiceAIBack() }
    fun drawTogether() { talk?.drawTogether() }
    fun drawAlone() { talk?.drawAlone() }
    fun shareScreen() { if (talk?.isInRoom == true) screen?.share() }
    fun stopScreen() { screen?.stop() }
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
        val screen = screen
        if (talk.isOver) { this.screen = null; screen?.stop() }
        sink?.success(talk.presentation + mapOf("id" to id, "target" to current?.target, "sharing" to (screen?.isShared == true),
            "screenTrouble" to screen?.trouble))
        if (talk.isOver) {
            this.talk = null
            telling = scope.launch { talk.finish() }
            app.ended()
        }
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

/** The voice of a discussion or a session on this phone: Agora's engine with the phone's own microphone. It is there only
 * meanwhile, so that voice input and "Listen" find the sound as they left it. */
internal class MobileAgoraVoice(private val activity: FlutterActivity,
    /** Opens the system's question and answers its yes. */
    private val ask: suspend (Intent) -> Intent?) : MobileSessionVoice, MobileTalkPictures, MobileScreens {
    override var received: (Long, ByteArray) -> Unit = { _, _ -> }
    override var failed: (String) -> Unit = {}
    override var passed: (Long, Boolean) -> Unit = { _, _ -> }
    override var ended: () -> Unit = {}
    override var spoke: (Set<Long>) -> Unit = {}
    override var ownSpoke: (Boolean) -> Unit = {}
    override var showed: (Long, Boolean) -> Unit = { _, _ -> }
    /** A discussion ends without the microphone. */
    override var lostMicrophone: ((String) -> Unit)? = null
    override var hearsVoiceAI = true
    private var engine: RtcEngine? = null
    private var events: Events? = null
    private var joined = false
    private var muted = false
    /** In a session that began muted, or lost it, the microphone isn't even opened. */
    private var deaf = false
    private var over = false
    /** Whose screens are wanted, each with a view of its own. Null in a discussion of the owner's, who shares the only one. */
    private var screens: Map<Long, View>? = null
    private var interrupted = false
    private var sharing = false
    private var projection: MediaProjection? = null
    private val audio by lazy { activity.getSystemService(AudioManager::class.java) }
    private val focus = AudioManager.OnAudioFocusChangeListener {}

    override fun join(started: MobileTalkReply.Started) {
        if (engine != null || over) return
        setUp()
        go(started, null)
    }

    private fun setUp() {
        activity.lifecycle.addObserver(left)
        // Other sound waits meanwhile. The new request form needs Android 8.
        @Suppress("DEPRECATION")
        audio.requestAudioFocus(focus, AudioManager.STREAM_VOICE_CALL, AudioManager.AUDIOFOCUS_GAIN_TRANSIENT)
    }

    /** With a fresh engine: a room is on another Agora project. */
    override fun move(place: MobileTalkReply.Started, hearing: Set<Long>) {
        if (over) return
        engine?.let {
            // Since Android 14 the owner's yes is good for one picture, and this engine takes it along.
            lose()
            it.leaveChannel()
            engine = null
            RtcEngine.destroy()
        } ?: setUp()
        go(place, hearing)
    }

    /** Without [hearing] it hears everybody in the channel. */
    private fun go(place: MobileTalkReply.Started, hearing: Set<Long>?) {
        joined = false
        interrupted = false
        val events = Events()
        this.events = events
        try {
            val engine = RtcEngine.create(RtcEngineConfig().apply {
                mContext = activity.applicationContext
                mAppId = place.appId
                mEventHandler = events
                mChannelProfile = Constants.CHANNEL_PROFILE_LIVE_BROADCASTING
                mAudioScenario = if (hearsVoiceAI) Constants.AUDIO_SCENARIO_AI_CLIENT else Constants.AUDIO_SCENARIO_DEFAULT
                mAreaCode = RtcEngineConfig.AreaCode.AREA_CODE_GLOB
                // Else the SDK writes a file about each channel.
                mLogConfig = RtcEngineConfig.LogConfig().apply { level = Constants.LOG_LEVEL_NONE }
            })
            this.engine = engine
            engine.enableAudio()
            mute()
            hearing?.let {
                hear(it)
                engine.enableAudioVolumeIndication(300, 3, false)
            }
            screens?.let {
                deaf = muted
                if (deaf) engine.enableLocalAudio(false)
                engine.enableVideo()
                see(it.keys)
            }
            // Headphones that are connected come first.
            engine.setDefaultAudioRoutetoSpeakerphone(true)
            check(engine.joinChannel(place.token, place.channel, place.uid.toInt(), ChannelMediaOptions().apply {
                clientRoleType = Constants.CLIENT_ROLE_BROADCASTER
                publishMicrophoneTrack = true
                autoSubscribeAudio = hearing == null
                publishCameraTrack = false
                autoSubscribeVideo = false
            }) == 0)
        } catch (_: Exception) { failed(REFUSED) }
    }

    override fun hear(uids: Set<Long>) { engine?.setSubscribeAudioAllowlist(uids.map { it.toInt() }.toIntArray()) }
    override fun renew(token: String) { engine?.renewToken(token) }

    override fun watch(uids: Set<Long>) {
        val old = screens
        if (uids == old?.keys) return
        screens = uids.associateWith { old?.get(it) ?: TextureView(activity) }
        see(uids)
        (uids - old?.keys.orEmpty()).forEach(::show)
    }

    private fun see(uids: Set<Long>) { engine?.setSubscribeVideoAllowlist(uids.map { it.toInt() }.toIntArray()) }

    /** Before the picture comes, as Agora forgets the view of somebody who left. */
    private fun show(uid: Long) { screens?.get(uid)?.let { engine?.setupRemoteVideo(VideoCanvas(it, VideoCanvas.RENDER_MODE_FIT, uid.toInt())) } }

    override fun picture(uid: Long) = screens?.get(uid)

    override fun setMuted(muted: Boolean) {
        this.muted = muted
        if (!muted && deaf) {
            deaf = false
            MobileTalkService.listen()
            engine?.enableLocalAudio(true)
        }
        mute()
    }

    /** A channel's options say that the microphone is published, whatever Agora's mute says. So its sound goes away too. */
    private fun mute() {
        engine?.muteRecordingSignal(muted)
        engine?.muteLocalAudioStream(muted)
    }

    override suspend fun share(): Boolean {
        val screens = activity.getSystemService(MediaProjectionManager::class.java)
        val yes = ask(if (Build.VERSION.SDK_INT >= 34) screens.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
            else screens.createScreenCaptureIntent()) ?: return false
        try {
            sharing = true
            // First, else Android refuses the screen.
            MobileTalkService.shareScreen(true)
            val projection = checkNotNull(screens.getMediaProjection(Activity.RESULT_OK, yes))
            this.projection = projection
            projection.registerCallback(object : MediaProjection.Callback() {
                override fun onStop() { if (projection === this@MobileAgoraVoice.projection) lose() }
            }, Handler(Looper.getMainLooper()))
            val engine = checkNotNull(engine)
            // Without the phone's sound. The size is for either way it is held.
            check(engine.enableVideo() == 0 && engine.setExternalMediaProjection(projection) == 0
                && engine.startScreenCapture(ScreenCaptureParameters().apply {
                    captureVideo = true
                    captureAudio = false
                    videoCaptureParameters.width = 1920
                    videoCaptureParameters.height = 1080
                }) == 0 && engine.updateChannelMediaOptions(ChannelMediaOptions().apply { publishScreenCaptureVideo = true }) == 0)
        } catch (error: Exception) {
            stopSharing()
            throw error
        }
        return true
    }

    override fun stopSharing() {
        if (!sharing) return
        sharing = false
        engine?.updateChannelMediaOptions(ChannelMediaOptions().apply { publishScreenCaptureVideo = false })
        engine?.stopScreenCapture()
        val projection = projection
        this.projection = null
        projection?.stop()
        MobileTalkService.shareScreen(false)
    }

    /** The picture ended by itself. */
    private fun lose() {
        if (!sharing) return
        stopSharing()
        ended()
    }

    /** In a session the others go on, and this phone hears them. */
    private fun loseMicrophone() {
        val lost = lostMicrophone ?: return failed("This phone couldn’t listen, so the discussion ended.")
        if (muted) return
        muted = true
        deaf = true
        interrupted = false
        mute()
        engine?.enableLocalAudio(false)
        lost("This phone couldn’t listen, so you’re muted now.")
    }

    override fun leave() {
        over = true
        if (events == null) return
        events = null
        stopSharing()
        activity.lifecycle.removeObserver(left)
        @Suppress("DEPRECATION")
        audio.abandonAudioFocus(focus)
        engine?.leaveChannel()
        engine = null
        RtcEngine.destroy()
    }

    /** The SDK calls these on a thread of its own, with its 32-bit user IDs as an Int. One that was on its way as its
     * engine went is of no use any more. */
    private inner class Events : IRtcEngineEventHandler() {
        private fun heard(what: () -> Unit) = activity.runOnUiThread { if (events === this) what() }
        private fun id(uid: Int) = uid.toUInt().toLong()
        override fun onJoinChannelSuccess(channel: String?, uid: Int, elapsed: Int) = heard { joined = true }
        override fun onUserJoined(uid: Int, elapsed: Int) = heard {
            show(id(uid))
            passed(id(uid), true)
        }
        override fun onUserOffline(uid: Int, reason: Int) = heard { passed(id(uid), false) }
        /** The owner's own voice comes in a call of its own, as uid 0. */
        override fun onAudioVolumeIndication(speakers: Array<AudioVolumeInfo>?, totalVolume: Int) {
            val loud = speakers.orEmpty().filter { it.volume > 30 }.map { id(it.uid) }.toSet()
            val own = speakers?.singleOrNull()?.uid == 0
            heard { if (own) ownSpoke(loud.isNotEmpty()) else spoke(loud - 0) }
        }
        override fun onRemoteVideoStateChanged(uid: Int, state: Int, reason: Int, elapsed: Int) {
            val on = state == Constants.REMOTE_VIDEO_STATE_DECODING
            if (on || state == Constants.REMOTE_VIDEO_STATE_STOPPED || state == Constants.REMOTE_VIDEO_STATE_FAILED) heard { showed(id(uid), on) }
        }
        override fun onStreamMessage(uid: Int, streamId: Int, data: ByteArray?) = heard { received(id(uid), data ?: return@heard) }
        override fun onError(code: Int) = heard { if (!joined) failed(REFUSED) }
        override fun onLocalAudioStateChanged(state: Int, reason: Int) = heard {
            val failure = state == Constants.LOCAL_AUDIO_STREAM_STATE_FAILED
            interrupted = failure && reason == Constants.LOCAL_AUDIO_STREAM_REASON_INTERRUPTED
            if (failure && !(interrupted && activity.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED))) loseMicrophone()
        }
        override fun onLocalVideoStateChanged(source: Constants.VideoSourceType?, state: Int, reason: Int) {
            if (source == Constants.VideoSourceType.VIDEO_SOURCE_SCREEN_PRIMARY && state == Constants.LOCAL_VIDEO_STREAM_STATE_FAILED) heard(::lose)
        }
    }

    /** In front the engine listens again after a call. Behind another app a call ends it, as on the iPhone. */
    private val left = object : DefaultLifecycleObserver {
        override fun onStop(owner: LifecycleOwner) { if (interrupted) loseMicrophone() }
    }

    private companion object { val REFUSED = MobileTalk.problem("agora_refused") }
}
