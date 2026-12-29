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

    /** The code the chat explains. */
    fun code(error: Exception): String = when {
        error is MobileStationRefusal && error.reason.isNotEmpty() -> error.reason
        error is MobileLoginFailure && error.code == "sign_in_required" -> error.code
        else -> "unavailable"
    }
}
