package build.agora.astation_mobile

import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.VerifiedReport
import uniffi.atem_client_ffi.VerifierInventory
import uniffi.atem_client_ffi.VerifierRequirement

/** What blocks a change that waits for the device check, in the sentence every app shows for it. */
internal class MobileDeviceCheckBlocked(val reason: Reason, val id: String = "") : Exception("Device check: $reason") {
    enum class Reason { HOST_SILENT, HOST_OLD, DEVICE_SILENT, DEVICE_OLD, DEVICE_COPIES, STATION }

    val host get() = reason == Reason.HOST_SILENT || reason == Reason.HOST_OLD

    /** [name] is what the app shows for the host or device [id]. */
    fun sentence(name: String) = when (reason) {
        Reason.HOST_SILENT -> "$name hasn’t confirmed it can read this change. Start Atem on it, or remove it from the account."
        Reason.HOST_OLD -> "$name needs a newer Atem for this change. Update Atem on it, or remove it from the account."
        Reason.DEVICE_SILENT -> "$name hasn’t confirmed it can read this change. Open Astation on it, or remove it from the account."
        Reason.DEVICE_OLD -> "$name needs a newer Astation for this change. Update Astation on it, or remove it from the account."
        Reason.DEVICE_COPIES -> "Your $name answered from two app copies. Open Astation on it and try again, or remove it."
        Reason.STATION -> "The Station didn’t answer. Try again."
    }
}

/**
 * The automatic device check (designs/projects/README.md, 5.2) at one head of the device list: what this phone
 * remembers of each verifier's last answer, the rule a change waits for, and the round that asks member devices.
 * The answers are one map in the home checkpoint, kept for this list only and with no time limit. Free of the native
 * SDK, so a JVM test runs all of it.
 */
internal class MobileDeviceCheck(
    private val genesis: String,
    /** This phone, which answers with its own verifier. */
    private val self: String,
    /** The current hosts, each with its trust generation. */
    private val hosts: Map<String, Long>,
    /** Every other active native member, each with its auth key as text. */
    private val members: Map<String, String>,
) {
    /** What a round heard: the answer for each member slot, and the members two app copies answered for. */
    class Heard(val answers: Map<String, VerifierInventory>, val copies: Set<String>)

    private fun memberSlot(member: String) = "member $member ${members.getValue(member)}"

    private fun answers(state: JSONObject): JSONObject =
        state.optJSONObject(KEY)?.takeIf { it.opt("genesis") == genesis }?.getJSONObject("answers") ?: JSONObject()

    private fun answer(state: JSONObject, slot: String): VerifierInventory? = answers(state).optJSONObject(slot)?.let { row ->
        valid(VerifierInventory(MobileTokenValidator.integer(row, "version").toUInt(),
            MobileDeviceEnrollment.strings(row.getJSONArray("actions"))))
    }

    fun host(state: JSONObject, host: String) = hosts[host]?.let { answer(state, hostSlot(host, it)) }

    fun member(state: JSONObject, member: String) = if (member in members) answer(state, memberSlot(member)) else null

    /**
     * Makes [answer] what [slot]'s verifier last said: it replaces an older one also when it lists less, and null (a
     * welcome with no `verifier`) leaves none. What belongs to no current verifier is forgotten: another list's
     * answers, a removed or re-paired host's, a removed or re-keyed member's. True when [state] changed.
     */
    fun remember(state: JSONObject, slot: String, answer: VerifierInventory?): Boolean {
        val current = hosts.map { (host, trust) -> hostSlot(host, trust) } + members.keys.map(::memberSlot)
        val kept = answers(state)
        val stale = kept.keys().asSequence().filter { it !in current }.toList()
        val next = answer?.let(::valid).takeIf { slot in current }
        if (stale.isEmpty() && next == answer(state, slot)) return false
        stale.forEach { kept.remove(it) }
        if (next == null) kept.remove(slot)
        else kept.put(slot, JSONObject().put("version", next.version.toLong()).put("actions", JSONArray(next.actions)))
        state.put(KEY, JSONObject().put("genesis", genesis).put("answers", kept))
        return true
    }

    /** The first host that blocks [required]: one with no remembered answer, then one whose answer doesn't confirm it. */
    fun hostBlocker(state: JSONObject, required: VerifierRequirement): MobileDeviceCheckBlocked? {
        val heard = hosts.keys.sorted().map { it to host(state, it) }
        heard.firstOrNull { it.second == null }?.let { return MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.HOST_SILENT, it.first) }
        return heard.firstOrNull { !confirms(it.second, required) }
            ?.let { MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.HOST_OLD, it.first) }
    }

    /**
     * The first member device that blocks [required], in the same order. [own] is this app's verifier, which answers
     * for this phone. [copies] are the devices two app copies answered for in this attempt's round.
     */
    fun deviceBlocker(state: JSONObject, required: VerifierRequirement, own: VerifierInventory,
        copies: Set<String> = emptySet()): MobileDeviceCheckBlocked? {
        val heard = (members.keys.sorted().map { it to member(state, it) } + (self to own)).filter { it.first !in copies }
        heard.firstOrNull { it.second == null }?.let { return MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.DEVICE_SILENT, it.first) }
        heard.firstOrNull { !confirms(it.second, required) }
            ?.let { return MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.DEVICE_OLD, it.first) }
        return copies.minOrNull()?.let { MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.DEVICE_COPIES, it) }
    }

    /** The hosts a save reaches once: those with no remembered answer that confirms [required]. */
    fun reaching(state: JSONObject, required: VerifierRequirement): List<String> =
        hosts.keys.sorted().filter { !confirms(host(state, it), required) }

    /**
     * The other member devices a round asks: in the background those with no remembered answer, at a save those with
     * none that confirms [required].
     */
    fun asking(state: JSONObject, required: VerifierRequirement? = null): List<String> = members.keys.sorted().filter { id ->
        val answer = member(state, id)
        answer == null || (required != null && !confirms(answer, required))
    }

    /**
     * The Station's own answer for one save, never remembered: its reply to `GET verifiers`, asked at [askedAt] on the
     * monotonic clock. It must be this list at [head], and every server it lists must confirm [required] under a lease
     * of at most 30 s. Answers when the first lease ends.
     */
    fun stationLease(reply: JSONObject, origin: String, account: String, head: LogHead, required: VerifierRequirement,
        askedAt: Long): Long = try {
        val at = reply.getJSONObject("head")
        require(reply.get("origin") == origin && reply.get("account_id") == account && reply.get("genesis_hash") == genesis &&
            MobileTokenValidator.integer(at, "seq").toULong() == head.seq && at.get("hash") == head.hash)
        val servers = reply.getJSONArray("replicas")
        require(servers.length() in 1..64)
        askedAt + (0 until servers.length()).minOf { index ->
            val server = servers.getJSONObject(index)
            val verifier = server.getJSONObject("verifier")
            require(confirms(valid(VerifierInventory(MobileTokenValidator.integer(verifier, "version").toUInt(),
                MobileDeviceEnrollment.strings(verifier.getJSONArray("actions")))), required))
            MobileTokenValidator.integer(server, "authorization_ms_left").also { require(it in 1..LEASE_MS.toLong()) }
        }
    } catch (_: Exception) { throw MobileDeviceCheckBlocked(MobileDeviceCheckBlocked.Reason.STATION) }

    /**
     * One round: a 30 s challenge from [mint] for each of [asked], given to the Station with the list [head], then read
     * at 5, 10 and 15 s until each has answered. Every report goes through [verify], the core's check against its own
     * challenge, before that challenge ends on this phone's clocks, and counts only at [head]; a later one is dropped.
     * Two processes answering one challenge leave that device with no answer from this round.
     */
    suspend fun ask(asked: List<String>, head: LogHead, now: () -> HostClock, post: suspend (String, JSONObject?) -> JSONObject,
        mint: (String, ULong) -> String, verify: (String, String, ULong) -> VerifiedReport,
        wait: suspend (Long) -> Unit = { delay(it) }): Heard {
        val started = now()
        val expected = JSONObject().put("seq", head.seq.toLong()).put("hash", head.hash)
        val challenges = asked.associateWith { mint(it, started.wallMs) }
        for (challenge in challenges.values) {
            post("verifier-reports", JSONObject().put("challenge", JSONObject(challenge)).put("expected", expected))
        }
        val answers = mutableMapOf<String, VerifierInventory>()
        val copies = mutableSetOf<String>()
        for (at in READS) {
            val waiting = challenges.filterKeys { memberSlot(it) !in answers && it !in copies }
            if (waiting.isEmpty()) break
            wait(at - (now().monoMs.toLong() - started.monoMs.toLong()))
            for ((member, challenge) in waiting) {
                val reply = post("verifier-reports/" + JSONObject(challenge).getString("nonce"), null)
                val time = now()
                if (time.bootId != started.bootId || time.monoMs < started.monoMs || time.monoMs - started.monoMs >= LEASE_MS ||
                    time.wallMs < started.wallMs || time.wallMs - started.wallMs >= LEASE_MS) return Heard(answers, copies)
                val reports = reply.getJSONArray("reports")
                require(reports.length() <= 4)
                val verified = (0 until reports.length()).mapNotNull { index ->
                    runCatching { verify(reports.getJSONObject(index).toString(), challenge, time.wallMs) }.getOrNull()
                }
                if (verified.map { it.process }.distinct().size > 1) copies += member
                else verified.firstOrNull()?.takeIf { it.atHead && it.head == head }?.let { valid(it.inventory) }
                    ?.let { answers[memberSlot(member)] = it }
            }
        }
        return Heard(answers, copies)
    }

    companion object {
        /** The home checkpoint's key for the remembered answers. */
        const val KEY = "verifier_answers"
        /** The one slot every app answers in. */
        const val SLOT = "app"
        const val LEASE_MS = 30_000uL
        private val READS = listOf(5_000L, 10_000L, 15_000L)
        private val ACTION = Regex("[a-z][a-z0-9_]{0,31}")

        fun hostSlot(host: String, trust: Long) = "host $host $trust"

        /** An answer in the contract's shape (session-v1 R9.2), else none. */
        private fun valid(answer: VerifierInventory) = answer.takeIf {
            it.version > 0u && it.actions.size in 1..64 && it.actions == it.actions.distinct().sorted() &&
                it.actions.all(ACTION::matches)
        }

        private fun confirms(answer: VerifierInventory?, required: VerifierRequirement) =
            answer != null && answer.version >= required.minimumVersion && required.action in answer.actions
    }
}
