package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import io.agora.rtm.ErrorInfo
import io.agora.rtm.LinkStateEvent
import io.agora.rtm.MessageEvent
import io.agora.rtm.PublishOptions
import io.agora.rtm.ResultCallback
import io.agora.rtm.RtmClient
import io.agora.rtm.RtmConfig
import io.agora.rtm.RtmConstants.RtmErrorCode
import io.agora.rtm.RtmConstants.RtmLinkState
import io.agora.rtm.RtmConstants.RtmLogLevel
import io.agora.rtm.RtmEventListener
import io.agora.rtm.RtmLogConfig
import io.agora.rtm.SubscribeOptions
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Takes the messages of a shared canvas to Agora's Signaling and back. Flutter has the canvas. All runs on [scope]'s one
 * thread. The twin of `SignalingWire`. */
internal class MobileSignaling(private val flutter: MethodChannel, private val scope: CoroutineScope) {
    /** Where the canvas is, and this phone's login there. */
    private data class Place(val appId: String, val uid: Long, val channel: String, val key: String, val token: String)

    /** Flutter's number for it. What an old one still hears is for nobody. */
    private var id = 0
    private var place: Place? = null
    private var client: RtmClient? = null
    /** One that still sends its last message. */
    private var leaving: RtmClient? = null
    private var wasAway = false

    init {
        flutter.setMethodCallHandler { call, result ->
            if (call.method == "join" || call.argument<Int>("id") == id) handle(call)
            result.success(null)
        }
    }

    private fun handle(call: MethodCall) {
        when (call.method) {
            "join" -> {
                id = call.argument<Int>("id") ?: return
                join(Place(call.argument("appId") ?: return, call.argument<Number>("uid")?.toLong() ?: return,
                    call.argument("channel") ?: return, call.argument("key") ?: return, call.argument("token") ?: return))
            }
            "renew" -> {
                val token = call.argument<String>("token") ?: return
                place = place?.copy(token = token)
                client?.renewToken(token, Done {})
            }
            "send" -> send(call.argument("message") ?: return)
            "leave" -> leave()
        }
    }

    private fun tell(what: String, more: Map<String, Any> = emptyMap()) = flutter.invokeMethod(what, more + ("id" to id))

    private fun join(place: Place) {
        close()
        this.place = place
        val config = RtmConfig.Builder(place.appId, place.uid.toString())
            // Else the SDK writes a file about each channel.
            .logConfig(RtmLogConfig().apply { setLevel(RtmLogLevel.NONE) }).build()
        val client = try { RtmClient.create(config) } catch (_: Exception) { null }
        this.client = client ?: return tryAgain()
        client.addEventListener(Events(client))
        client.login(place.token, Done { error ->
            if (client !== this.client) return@Done
            tell("refused", mapOf("refused" to isRefusal(error)))
            if (error == null) subscribe() else tryAgain()
        })
    }

    private fun subscribe() {
        val client = client ?: return
        client.subscribe(place?.channel ?: return, SubscribeOptions(true, false, false, false, false), Done { error ->
            if (client !== this.client) return@Done
            if (error == null) tell("isIn") else tryAgain()
        })
    }

    private fun tryAgain() {
        val client = client
        scope.launch {
            delay(AGAIN)
            if (client === this@MobileSignaling.client) place?.let(::join)
        }
    }

    private fun send(message: ByteArray) {
        val client = client ?: return
        val place = place ?: return
        client.publish(place.channel, seal(message, place.key) ?: return, PublishOptions(), Done { error ->
            if (error != null && client === this.client) tell("failed")
        })
    }

    private fun leave() {
        place = null
        val last = client ?: return close()
        client = null
        leaving = last
        scope.launch {
            delay(1000)
            if (last === leaving) last.logout(Done { if (last === leaving) close() })
        }
    }

    /** The library makes no second one while there is a first. */
    fun close() {
        listOfNotNull(client, leaving).forEach { it.release() }
        client = null
        leaving = null
        wasAway = false
    }

    /** The SDK answers on a thread of its own. */
    private inner class Done(private val then: (RtmErrorCode?) -> Unit) : ResultCallback<Void> {
        override fun onSuccess(response: Void?) { scope.launch { then(null) } }
        override fun onFailure(error: ErrorInfo?) { scope.launch { then(error?.errorCode ?: RtmErrorCode.NOT_CONNECTED) } }
    }

    private inner class Events(private val of: RtmClient) : RtmEventListener {
        private fun heard(what: (Place) -> Unit) { scope.launch { if (of === client) place?.let(what) } }

        override fun onMessageEvent(event: MessageEvent) = heard { place ->
            val uid = event.publisherId.toLongOrNull()
            val message = (event.message.data as? String)?.let { open(it, place.key) }
            if (event.channelName == place.channel && uid != null && message != null) tell("heard", mapOf("uid" to uid, "message" to message))
        }

        override fun onLinkStateEvent(event: LinkStateEvent) = heard { place ->
            when (event.currentState) {
                RtmLinkState.DISCONNECTED, RtmLinkState.SUSPENDED -> wasAway = true
                // It doesn't come back by itself, for one with a token that has ended.
                RtmLinkState.FAILED -> tryAgain()
                RtmLinkState.CONNECTED -> if (wasAway) {
                    wasAway = false
                    if (place.channel in event.unrestoredChannels) subscribe() else tell("isIn")
                }
                else -> {}
            }
        }
    }

    companion object {
        /** So long until it tries again. */
        private const val AGAIN = 5_000L
        private const val MARK = "e1."
        private const val IV = 12
        private const val TAG = 128

        /** Both are what Agora says for a project without Signaling. */
        fun isRefusal(error: RtmErrorCode?) = error == RtmErrorCode.LOGIN_NOT_AUTHORIZED || error == RtmErrorCode.LOGIN_REJECTED

        /** As the Portal's page encrypts, instead of Signaling's own way. */
        fun seal(message: ByteArray, key: String, iv: ByteArray = ByteArray(IV).also(SecureRandom()::nextBytes)): String? =
            cipher(Cipher.ENCRYPT_MODE, key, iv)?.let { MARK + Base64.encode(iv + it.doFinal(message)) }

        fun open(text: String, key: String): ByteArray? = try {
            val sealed = if (text.startsWith(MARK)) Base64.decode(text.drop(MARK.length)) else ByteArray(0)
            if (sealed.size < IV) null else cipher(Cipher.DECRYPT_MODE, key, sealed.copyOf(IV))?.doFinal(sealed, IV, sealed.size - IV)
        } catch (_: Exception) { null }

        private fun cipher(mode: Int, key: String, iv: ByteArray): Cipher? = try {
            Cipher.getInstance("AES/GCM/NoPadding").apply {
                init(mode, SecretKeySpec(Base64.decode(key), "AES"), GCMParameterSpec(TAG, iv))
            }
        } catch (_: Exception) { null }
    }
}
