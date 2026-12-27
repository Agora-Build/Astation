package build.agora.astation_mobile

import org.json.JSONObject

internal class MobileAgoraPortalFailure(val reason: String) : Exception("Agora portal: $reason") {
    companion object {
        const val SIGN_IN_REQUIRED = "sign_in_required"
        /** Agora Console must be connected again through the Portal; the Agora.Build sign-in stays. */
        const val CONNECT_AGORA = "connect_agora"
        const val PERMISSION = "permission"
        const val UNAVAILABLE = "unavailable"
        const val INVALID_RESPONSE = "invalid_response"
    }
}

/**
 * The Portal's bearer API for Agora Console, with the checks the Mac and iPhone make (native-remote's
 * PortalAgoraHTTP). [send] carries the account's Portal token, reports the HTTP status before it reads the body and
 * answers the body's JSON object; its other failures pass through. Upstream Agora tokens stay on the Portal.
 */
internal class MobileAgoraPortal(
    private val send: suspend (path: String, body: JSONObject?, status: (Int) -> Unit) -> JSONObject) {
    data class Connection(val ready: Boolean, val connect: Boolean, val connected: Boolean, val name: String?,
        val reconnect: Boolean?)
    data class Project(val projectId: String, val appId: String, val name: String, val status: String)

    /** Whether Agora Console is connected, and under which name. */
    suspend fun connection(): Connection = parsed(request("/api/v1/connections")) { reply ->
        val agora = reply.get("agora") as JSONObject
        Connection(agora.get("ready") as Boolean, agora.get("connect") as Boolean, agora.get("connected") as Boolean,
            if (agora.isNull("name")) null else agora.get("name") as String,
            if (agora.isNull("reconnect")) null else agora.get("reconnect") as Boolean)
    }

    suspend fun projects(): List<Project> = parsed(request("/api/v1/connections/agora/projects")) { reply ->
        val rows = reply.getJSONArray("projects")
        val projects = (0 until rows.length()).map {
            val row = rows.get(it) as JSONObject
            Project(row.get("projectId") as String, row.get("appId") as String, row.get("name") as String,
                row.get("status") as String)
        }
        require(projects.all { it.projectId.isNotEmpty() && it.appId.isNotEmpty() } &&
            projects.distinctBy { it.projectId }.size == projects.size &&
            projects.distinctBy { it.appId }.size == projects.size)
        projects
    }

    /** The project's certificate, null when it has none. The reply must name the asked project and App ID. */
    suspend fun certificate(projectId: String, appId: String): String? =
        parsed(request("/api/v1/connections/agora/certificate", JSONObject().put("projectId", projectId))) { reply ->
            require(reply.get("projectId") == projectId && reply.get("appId") == appId)
            if (reply.isNull("certificate")) null else reply.get("certificate") as String
        }

    private suspend fun request(path: String, body: JSONObject? = null): JSONObject {
        var status = 0
        val reply = try { send(path, body) { status = it } } catch (failure: MobileLoginFailure) {
            // A refusal is read by its status, even when its body could not be read as a JSON object.
            val refused = status != 0 && status != 200
            if (!refused || failure.code != "unavailable") throw failure
            JSONObject()
        }
        if (status == 200) return reply
        throw MobileAgoraPortalFailure(when {
            status == 401 && reply.opt("reconnect") == true -> MobileAgoraPortalFailure.CONNECT_AGORA
            status == 401 -> MobileAgoraPortalFailure.SIGN_IN_REQUIRED
            status == 403 -> MobileAgoraPortalFailure.PERMISSION
            else -> MobileAgoraPortalFailure.UNAVAILABLE
        })
    }

    private fun <T> parsed(reply: JSONObject, read: (JSONObject) -> T): T =
        try { read(reply) } catch (_: Exception) { throw MobileAgoraPortalFailure(MobileAgoraPortalFailure.INVALID_RESPONSE) }
}
