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
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** The real-time discussion of the open chat. Flutter hears of it on a channel of its own: words come often. The twin of
 * the iPhone's `PhoneTalk`. */
internal class MobileDiscussion(private val scope: CoroutineScope) : EventChannel.StreamHandler {
    private var talk: MobileTalk? = null
    /** Flutter's name for it, and its chat. */
    private var id = 0
    private var target: Map<*, *> = emptyMap<String, Any>()
    private var update: Job? = null
    private var sink: EventChannel.EventSink? = null
    val isRunning get() = talk?.isOver == false
    /** It is over, whatever ended it. */
    var ended: () -> Unit = {}

    fun start(id: Int, target: Map<*, *>, chat: MobileTalkChat, voice: MobileTalkVoice, link: MobileTalkLink, language: String) {
        end()
        this.id = id
        this.target = target
        val talk = MobileTalk(chat, voice, link, scope, changed = ::show)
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

    private fun show() {
        if (update?.isActive != true) update = scope.launch { delay(50); showNow() }
    }

    private fun showNow() {
        update?.cancel()
        update = null
        val talk = talk ?: return
        sink?.success(talk.presentation + mapOf("id" to id, "target" to target))
        if (talk.isOver) { this.talk = null; ended() }
    }

    override fun onListen(arguments: Any?, sink: EventChannel.EventSink) { this.sink = sink; showNow() }
    override fun onCancel(arguments: Any?) { sink = null }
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
