package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject

/** Why the Portal refused something about a discussion with other people, or why it is over. [code] is the Portal's or
 * the Station's; for [Kind.OVER] `ended`, `taken_out`, `lost`, or `time_limit` after the 60 minutes a room has. */
internal class MobileRoomFailure(val kind: Kind, val code: String = "") : Exception("Room: $kind $code") {
    enum class Kind { SIGN_IN_REQUIRED, PERMISSION, REFUSED, OVER, UNAVAILABLE, INVALID_RESPONSE }

    companion object {
        private const val SIGN_IN = "Sign in to Agora.Build again."
        private const val SCOPE = "Sign in to Agora.Build again. Adding people needs one more permission."
        private const val SESSION_SCOPE = "Sign in to Agora.Build again. Sessions need one more permission."
        private const val ENDED = "The session ended."
        private const val AWAY = "Agora.Build can’t be reached. Try again."

        /** In plain words, also for what the sign-in or the network says. */
        fun words(error: Exception): String = when (error) {
            is MobileLoginFailure -> if (error.code == "sign_in_required") SIGN_IN else AWAY
            is MobileRoomFailure -> when (error.kind) {
                Kind.SIGN_IN_REQUIRED -> SIGN_IN
                Kind.PERMISSION -> SCOPE
                Kind.UNAVAILABLE -> AWAY
                Kind.REFUSED -> when (error.code) {
                    "room_open" -> "You already have a discussion with other people. End it there, or try again in 5 minutes."
                    "daily_limit" -> "You’ve used today’s discussions with other people. Try again tomorrow."
                    "too_many_tries" -> "Too many tries. Wait a minute, then try again."
                    "agora_unavailable" -> "Agora can’t be reached. Try again."
                    "agora_refused" -> "The voice AI couldn’t come along. Try again."
                    else -> "Agora.Build couldn’t do it. Try again."
                }
                Kind.OVER -> when (error.code) {
                    "lost" -> "The connection to the discussion was lost."
                    "taken_out" -> "You were taken out of the discussion."
                    "time_limit" -> "The discussion ended after 60 minutes."
                    else -> "The discussion ended."
                }
                Kind.INVALID_RESPONSE -> "Agora.Build couldn’t do it. Try again."
            }
            else -> AWAY
        }

        /** The same about a session without an agent. */
        fun inSession(error: Exception): String = when {
            error !is MobileRoomFailure -> words(error)
            error.kind == Kind.PERMISSION -> SESSION_SCOPE
            error.kind == Kind.OVER -> when (error.code) {
                "lost" -> "The connection to the session was lost."
                "taken_out" -> "You were taken out of the session."
                "time_limit" -> "The session ended after 60 minutes."
                else -> ENDED
            }
            error.kind == Kind.REFUSED -> when (error.code) {
                "room_open" -> "You already have a session or a discussion with other people. End it there, or try again in 5 minutes."
                "daily_limit" -> "You’ve used today’s sessions. Try again tomorrow."
                "ended" -> ENDED
                "link_off" -> "This link doesn’t work any more. Ask for a new one."
                "full" -> "The session is full. Up to 8 people can be in it."
                "name" -> "Choose another name."
                else -> words(error)
            }
            else -> words(error)
        }
    }
}

/** The Portal's requests for a discussion with other people, for its owner or for a guest. No repo, host or agent name
 * goes there. The twin of `RemoteRoomHTTP`. [send] is as [MobileAgoraPortal]'s, with the method and who asks. */
internal class MobileRoomHTTP(private val pass: Pass = Pass.Owner,
    private val send: suspend (method: String, path: String, body: JSONObject?, pass: Pass, status: (Int) -> Unit) -> JSONObject) {
    /** A guest never shows the account, whose sign-in may end before the session does. */
    sealed interface Pass {
        data object Owner : Pass
        /** Somebody who has only a link. */
        data object Nobody : Pass
        /** [token] is only in memory. */
        class Guest(val token: String) : Pass
    }

    data class Made(val id: String, val link: String)
    /** The account's open one, wherever it was started. [people]: how many are in it. */
    data class Open(val id: String, val voiceAI: Boolean, val people: Int)

    /** [token]: only a new one, once this phone is in. */
    /** [expiresAt] is the new token's, in milliseconds. */
    data class Me(val uid: Long, val token: String?, val expiresAt: Long?)
    /** [asks]: a guest who wants to talk to the voice AI. */
    data class Person(val uid: Long, val name: String, val isOwner: Boolean, val asks: Boolean = false)
    /** This phone's login at Agora's Signaling, where the canvas is. [token] as in [Me]. [keeper] is the uid of the owner's
     * device that keeps it, null while none is in. */
    data class Live(val channel: String, val key: String, val token: String?, val keeper: Long?)
    /** [voice]: the voice AI's uid, null in a session without one. It [hears] one person, or nobody while it isn't there.
     * [linkOn]: somebody new can join. [canvas]: everybody draws on one. */
    data class Entry(val id: String, val lease: String, val epoch: Int, val appId: String, val channel: String, val me: Me,
        val people: List<Person>, val voiceAI: Boolean = true, val voice: Long? = null, val hears: Long? = null,
        val canvas: Boolean = false, val live: Live? = null, val linkOn: Boolean = true)

    /** The voice AI's place in a room. [expiresAt] in milliseconds. */
    data class Voice(val epoch: Int, val appId: String, val channel: String, val uid: Long, val token: String, val expiresAt: Long)

    suspend fun create(voiceAI: Boolean): Made = read("POST", "", JSONObject().put("voiceAI", voiceAI)) {
        Made(it.get("id") as String, it.get("link") as String)
    }

    suspend fun open(): Open? = read("GET", "", null) { reply ->
        reply.optJSONObject("room")?.let { Open(it.get("id") as String, it.getBoolean("voiceAI"), it.getInt("people")) }
    }

    suspend fun enter(id: String): Entry = read("POST", "/$id/enter", JSONObject(), ::entry)

    /** In with a link, and the requests from then on. */
    suspend fun join(token: String, name: String): Pair<MobileRoomHTTP, Entry> =
        read("POST", "/join", JSONObject().put("token", token).put("name", name)) {
            MobileRoomHTTP(Pass.Guest(it.get("guestToken") as String), send) to entry(it)
        }

    /** The voice AI hears this person from now on. Each time with a new token. */
    suspend fun voice(id: String, hears: Long): Voice = read("POST", "/$id/voice", JSONObject().put("hears", hears)) { reply ->
        val voice = reply.getJSONObject("voice")
        Voice(reply.getInt("epoch"), reply.get("appId") as String, reply.get("channel") as String, voice.getLong("uid"),
            voice.get("token") as String, voice.getLong("expiresAt"))
    }

    /** The voice AI has left. */
    suspend fun voiceLeft(id: String) { request("POST", "/$id/voice", JSONObject().put("hears", JSONObject.NULL)) }

    /** Whether this guest wants to talk to the voice AI. The owner can only say no, and a guest only something of themselves. */
    suspend fun setAsks(id: String, uid: Long, asks: Boolean) { request("PUT", "/$id/people/$uid", JSONObject().put("asks", asks)) }

    /** Switched on, it makes a new link, and the old one stops working. */
    suspend fun setLink(id: String, on: Boolean): String? =
        read("PUT", "/$id/link", JSONObject().put("on", on)) { reply -> (reply.opt("link") as? String)?.takeIf { on } }

    /** The new link, since the old one would let them in again. */
    suspend fun takeOut(id: String, uid: Long): String? = read("DELETE", "/$id/people/$uid", null) { it.opt("link") as? String }

    /** Whether everybody draws on the canvas. The canvas itself never goes there. */
    suspend fun setCanvas(id: String, on: Boolean) { request("PUT", "/$id/canvas", JSONObject().put("on", on)) }

    /** [renew] asks for new tokens, whether the Portal gave some before or not. */
    suspend fun beat(id: String, lease: String, epoch: Int, renew: Boolean = false): Entry =
        read("POST", "/$id/beat", JSONObject().put("lease", lease).put("epoch", epoch).apply { if (renew) put("renew", true) }, ::entry)

    /** Only this device. */
    suspend fun leave(id: String, lease: String) { request("POST", "/$id/leave", JSONObject().put("lease", lease)) }

    /** For everybody, also when it is over already. */
    suspend fun end(id: String) {
        try { request("POST", "/$id/end", JSONObject()) } catch (failure: MobileRoomFailure) {
            if (failure.kind != MobileRoomFailure.Kind.OVER) throw failure
        }
    }

    private fun entry(reply: JSONObject): Entry {
        val me = reply.getJSONObject("me")
        val entry = Entry(reply.get("id") as String, reply.get("lease") as String, reply.getInt("epoch"), reply.get("appId") as String,
            reply.get("channel") as String, Me(me.getLong("uid"), me.opt("token") as? String, (me.opt("expiresAt") as? Number)?.toLong()), reply.getJSONArray("people").rows {
                Person(it.getLong("uid"), it.get("name") as String, when (it.get("role")) {
                    "owner" -> true
                    "guest" -> false
                    else -> throw IllegalArgumentException()
                }, it.optBoolean("asks"))
            }, reply.optBoolean("voiceAI", true), reply.uid("voice"), reply.uid("hears"), reply.optBoolean("canvas"), reply.optJSONObject("live")?.let {
                Live(it.get("channel") as String, it.get("key") as String, it.opt("token") as? String, it.uid("keeper"))
            }, reply.optBoolean("linkOn", true))
        require(entry.people.any { it.uid == entry.me.uid } && entry.people.all { it.uid > 0 } && entry.voice != 0L)
        require(entry.appId.isNotEmpty() && entry.channel.isNotEmpty())
        return entry
    }

    private fun JSONObject.uid(key: String) = if (isNull(key)) null else getLong(key)

    private fun <T> JSONArray.rows(read: (JSONObject) -> T) = (0 until length()).map { read(getJSONObject(it)) }

    private suspend fun <T> read(method: String, path: String, body: JSONObject?, read: (JSONObject) -> T): T {
        val reply = request(method, path, body)
        return try { read(reply) } catch (_: Exception) { throw MobileRoomFailure(MobileRoomFailure.Kind.INVALID_RESPONSE) }
    }

    private suspend fun request(method: String, path: String, body: JSONObject?): JSONObject {
        var status = 0
        val reply = try { send(method, "/api/v1/stoa/discussions$path", body, pass) { status = it } } catch (failure: MobileLoginFailure) {
            // An answer without a JSON object, as to the end, is read by its status.
            if (status == 0 || failure.code != "unavailable") throw failure
            JSONObject()
        }
        if (status in 200..299) return reply
        val code = reply.opt("code") as? String
        throw when {
            status == 410 -> MobileRoomFailure(MobileRoomFailure.Kind.OVER, if (reply.opt("reason") == "time_limit") "time_limit" else code ?: "ended")
            code in REFUSALS -> MobileRoomFailure(MobileRoomFailure.Kind.REFUSED, code!!)
            // Whom the voice AI shall hear has just left.
            status == 422 -> MobileRoomFailure(MobileRoomFailure.Kind.REFUSED, "not_there")
            status != 401 && status != 403 || pass == Pass.Nobody -> MobileRoomFailure(MobileRoomFailure.Kind.UNAVAILABLE)
            pass is Pass.Guest -> MobileRoomFailure(MobileRoomFailure.Kind.OVER, "lost")
            status == 401 -> MobileRoomFailure(MobileRoomFailure.Kind.SIGN_IN_REQUIRED)
            else -> MobileRoomFailure(MobileRoomFailure.Kind.PERMISSION)
        }
    }

    private companion object {
        val REFUSALS = setOf("room_open", "daily_limit", "too_many_tries", "agora_unavailable",
            "link_off", "ended", "full", "name")
    }
}
