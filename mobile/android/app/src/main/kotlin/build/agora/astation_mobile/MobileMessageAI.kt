package build.agora.astation_mobile

import org.json.JSONObject

/** The Station's answers to `POST /api/remote/v1/message-ai`. */
internal object MobileMessageAI {
    fun check(status: Int, reply: JSONObject) {
        if (status == 401) throw MobileLoginFailure("sign_in_required")
        if (status != 200) throw MobileStationRefusal(status, reply.optJSONObject("error")?.optString("code").orEmpty())
    }

    fun read(reply: JSONObject): String =
        (reply.opt("text") as? String)?.takeIf(String::isNotEmpty) ?: throw MobileLoginFailure("invalid_response")

    /** What the AI says about [task] before it is sent, as Flutter reads it. It goes unchecked without an answer in time.
     * [everyHours] is how often a repeated one runs. */
    suspend fun checkTask(task: String, language: String, everyHours: Int?,
        send: suspend (ask: JSONObject, timeout: Int) -> JSONObject): Map<String, Any> {
        val reply = send(JSONObject().put("action", "check").put("message", task).put("language", language)
            .putOpt("every_hours", everyHours), 10_000)
        val texts = reply.optJSONArray("texts")
        return mapOf(
            "verdict" to ((reply.opt("verdict") as? String) ?: throw MobileLoginFailure("invalid_response")),
            "question" to (reply.opt("question") as? String).orEmpty(),
            "texts" to List(texts?.length() ?: 0) { texts!!.opt(it) as? String ?: throw MobileLoginFailure("invalid_response") })
    }

    /** The code the chat explains. */
    fun code(error: Exception): String = when {
        error is MobileStationRefusal && error.reason.isNotEmpty() -> error.reason
        error is MobileLoginFailure && error.code == "sign_in_required" -> error.code
        else -> "unavailable"
    }
}
