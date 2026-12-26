package build.agora.astation_mobile

import kotlinx.coroutines.TimeoutCancellationException

/** What agents ask the owner for, as Dart's `AgentRequest.fromJson` and `SessionAccess.fromJson` read it. */
internal object MobileAgentRequests {
    const val UNSENT = "The answer wasn’t sent. Try again."
    const val UNREPLIED = "The reply wasn’t sent. Try again."

    /** An agent by its session's provider, as the Mac names it. */
    fun agent(provider: String) = when (provider) {
        "claude" -> "Claude Code"
        "codex" -> "Codex"
        else -> provider
    }

    /** [kind] is null when the list of names can't be read: the reference's form says it then. */
    fun row(open: MobileCredRequests.Open, kind: String?, session: MobileSessionName?): Map<String, Any> {
        val request = open.request
        val row = mutableMapOf<String, Any>("id" to request.requestId,
            "kind" to (kind ?: if (':' in request.reference) "connection" else "credential"), "ref" to request.reference,
            "why" to request.why, "host" to open.host, "expiresAt" to request.expiresAt.toLong())
        request.sessionId?.let { row["session"] = it }
        request.projectId?.let { row["project"] = it }
        request.repo?.let { row["repo"] = it }
        named(row, session)
        return row
    }

    fun row(host: String, need: MobileAgentNeeds.Need, session: MobileSessionName?): Map<String, Any> {
        val row = mutableMapOf<String, Any>("id" to need.id, "kind" to "need", "why" to need.text, "host" to host, "session" to need.session)
        need.project?.let { row["project"] = it }
        named(row, session)
        return row
    }

    private fun named(row: MutableMap<String, Any>, session: MobileSessionName?) {
        if (session == null) return
        row["agent"] = session.agent
        row["workspace"] = session.workspace
    }

    fun row(access: MobileCredentialStore.SessionAccess, session: MobileSessionName?): Map<String, Any> =
        mapOf("id" to access.id, "name" to access.reference, "host" to access.host) +
            (session?.let { mapOf("agent" to it.agent) } ?: emptyMap())

    /** Why an answer or a reply didn't go, as the gateway's code and the text the sheet shows. */
    fun failure(error: Throwable, replying: Boolean): Pair<String, String> = when {
        error is AgentRequestRefused -> "request_unavailable" to error.message.orEmpty()
        error is HostWorkRefused || error is TimeoutCancellationException || error is IllegalStateException || replying ->
            "request_unavailable" to if (replying) UNREPLIED else UNSENT
        (error as? MobileDeviceIdentityFailure)?.reason == "context_changed" ->
            MobileCredentialStore.CONTEXT_CHANGED to "Review the request again."
        error is MobileCredentialFailure || error is MobileCredentialStationFailure || error is MobileCredentialStaleRevision ||
            error is MobileAgoraPortalFailure || error is MobileLoginFailure -> MobileConnectionsPage.failure(error, saving = true)
        else -> "request_unavailable" to UNSENT
    }
}
