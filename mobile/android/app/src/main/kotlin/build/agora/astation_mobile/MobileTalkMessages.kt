package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

/** What an app says on a real-time discussion's socket, `GET /api/remote/v1/talk` in relay-server/README.md. */
internal sealed interface MobileTalkRequest {
    /** [names]: the other chats', for the voice to understand them. */
    data class Start(val about: String, val agent: String, val chat: String, val language: String,
        val names: List<String> = emptyList()) : MobileTalkRequest
    data class Resume(val talk: String) : MobileTalkRequest
    /** [canvas]: the voice AI may see the chat's canvas. */
    data class Context(val about: String, val canvas: Boolean = false) : MobileTalkRequest
    /** News for the voice AI. Words in square brackets come first. */
    data class Tell(val text: String) : MobileTalkRequest
    data class Result(val call: String, val result: Outcome) : MobileTalkRequest
    data object Stop : MobileTalkRequest

    /** What became of a tool call. */
    sealed interface Outcome {
        data object Shown : Outcome
        data object Sent : Outcome
        data object Asked : Outcome
        /** What the voice AI sees of the canvas, a JSON object. */
        data class Canvas(val seen: String) : Outcome
        data class Drew(val drawn: Int, val leftOut: Int) : Outcome
        /** The voice AI goes on with this chat in the same answer. */
        data class Switched(val chat: String, val context: String) : Outcome
        data object Leaving : Outcome
        data class Error(val reason: String) : Outcome
    }

    val json: JSONObject get() = when (this) {
        is Start -> op("start").put("about", about).put("agent", name(agent)).put("chat", name(chat)).put("language", language)
            .apply { if (names.isNotEmpty()) put("names", JSONArray(names.take(100).map(::name))) }
        is Resume -> op("resume").put("talk", talk)
        is Context -> op("context").put("about", about).apply { if (canvas) put("canvas", true) }
        is Tell -> op("tell").put("text", text)
        is Result -> op("result").put("call", call).put("result", when (result) {
            Outcome.Shown -> JSONObject().put("shown", true)
            Outcome.Sent -> JSONObject().put("sent", true)
            Outcome.Asked -> JSONObject().put("asked", true)
            is Outcome.Canvas -> JSONObject(result.seen)
            is Outcome.Drew -> JSONObject().put("drawn", result.drawn).apply { if (result.leftOut > 0) put("left_out", result.leftOut) }
            is Outcome.Switched -> JSONObject().put("switched", result.chat).put("context", result.context)
            Outcome.Leaving -> JSONObject().put("leaving", true)
            is Outcome.Error -> JSONObject().put("error", result.reason)
        })
        Stop -> op("stop")
    }

    private companion object {
        fun op(name: String) = JSONObject().put("op", name)
        /** The Station takes 100 characters, and none that control something. */
        fun name(name: String) = name.filterNot(Char::isISOControl).first(100)
    }
}

/** What the Station says there. */
internal sealed interface MobileTalkReply {
    /** The voice's channel, and how the app joins it. */
    data class Started(val talk: String, val appId: String, val channel: String, val uid: Int, val token: String) : MobileTalkReply
    data object Resumed : MobileTalkReply
    data class Call(val id: String, val tool: Tool) : MobileTalkReply
    /** Changes on the canvas, a JSON array, as soon as the voice AI has written them. A call for `draw` with the same ID ends them. */
    data class Draw(val call: String, val changes: String) : MobileTalkReply
    data class Ended(val reason: String) : MobileTalkReply
    /** Before [Started] nothing comes after it. Later the discussion goes on. */
    data class Error(val code: String) : MobileTalkReply

    sealed interface Tool {
        data class ShowMessage(val text: String, val canvas: Boolean = false) : Tool
        data object SendMessage : Tool
        data class AskAgent(val question: String) : Tool
        data object SeeCanvas : Tool
        data object Draw : Tool
        data class SwitchChat(val chat: String) : Tool
        data object HangUp : Tool
        /** Without the words it needs, or one this app doesn't have. */
        data object Unknown : Tool
    }

    companion object {
        /** Null for one this app doesn't know. */
        fun read(text: String): MobileTalkReply? = try {
            val said = JSONObject(text)
            when (said.opt("op")) {
                // Agora's user IDs have 32 bits, which its SDK takes as an Int.
                "started" -> Started(said.getString("talk"), said.getString("app_id"), said.getString("channel"),
                    said.getLong("uid").toInt(), said.getString("token"))
                "resumed" -> Resumed
                "call" -> {
                    val arguments = said.optJSONObject("arguments")
                    fun argument(name: String) = arguments?.opt(name) as? String
                    Call(said.getString("call"), when (said.getString("tool")) {
                        "show_message" -> argument("text")?.let { Tool.ShowMessage(it, arguments?.opt("canvas") == true) }
                        "send_message" -> Tool.SendMessage
                        "ask_agent" -> argument("question")?.let(Tool::AskAgent)
                        "see_canvas" -> Tool.SeeCanvas
                        "draw" -> Tool.Draw
                        "switch_chat" -> argument("chat")?.let(Tool::SwitchChat)
                        "hang_up" -> Tool.HangUp
                        else -> null
                    } ?: Tool.Unknown)
                }
                "draw" -> Draw(said.getString("call"), said.getJSONArray("changes").toString())
                "ended" -> Ended(said.getString("reason"))
                "error" -> Error(said.getString("code"))
                else -> null
            }
        } catch (_: JSONException) { null }
    }
}
