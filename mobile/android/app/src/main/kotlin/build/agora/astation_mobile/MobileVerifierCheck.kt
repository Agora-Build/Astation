package build.agora.astation_mobile

import java.util.UUID
import org.json.JSONObject
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.parseVerifierReportChallenge
import uniffi.atem_client_ffi.signedObjectInfo
import uniffi.atem_client_ffi.verifierInventory
import uniffi.atem_client_ffi.verifierReportProcess
import uniffi.atem_client_ffi.verifyVerifierReport

/** A short reason for a check that the screen retries; never the raw failure. */
internal fun verifierFailureText(failure: Throwable): String = when (failure) {
    is MobileStationRefusal -> when (failure.reason) {
        "verifier_report_not_found", "verifier_report_closed" -> "The manager's request ended."
        "verifier_report_context_changed" -> "The device list changed on the Station."
        "delegated_host_work_not_verified" -> "This Station can't run the check yet."
        else -> when (failure.status) {
            403 -> "The Station refused this sign-in."
            429 -> "The Station is busy."
            in 500..599 -> "The Station is unavailable right now."
            else -> "The Station refused the check (HTTP ${failure.status})."
        }
    }
    is MobileLoginFailure -> when (failure.code) {
        "sign_in_required" -> "Sign in to Agora.Build again."
        // http() also folds failed requests and unreadable replies into this code.
        "unavailable" -> "Can't reach the Station. Check the connection."
        "storage" -> "Unlock this phone to continue."
        "busy" -> "Finish the current sign-in first."
        "invalid_response" -> "The Station's reply could not be verified."
        else -> "The check failed."
    }
    is MobileEnrollmentTransportFailure -> "The Station couldn't send the device list."
    is MobileDeviceIdentityFailure -> when (failure.reason) {
        "locked" -> "Unlock this phone to continue."
        "storage" -> "Could not save the device list on this phone."
        "busy" -> "Another account task is running."
        "recovery_pending" -> "This phone's recovery is still pending."
        else -> "The check failed."
    }
    else -> "The check failed."
}

internal class MobileVerifierCheck(val member: String, val station: String, log: MembershipLog) {
    val id = UUID.randomUUID().toString()
    val anchor = MobileVerifierReportAnchor(log)
    val head = log.head()
    val slot = MobileDeviceCheck.SLOT
    private val signer = "member:$member"
    private val accepted = mutableSetOf<String>()
    private val outstanding = mutableMapOf<String, String>()
    private var answered = 0
    private var polling = false

    fun presentation() = mapOf("id" to id, "member" to member, "slot" to slot,
        "process" to verifierReportProcess(), "version" to verifierInventory().version.toInt())

    fun requireHead(log: MembershipLog) {
        anchor.check(log)
        if (log.head() != head) throw MobileDeviceIdentityFailure("context_changed")
    }

    suspend fun answer(log: MembershipLog, current: suspend () -> Unit, now: () -> ULong,
        post: suspend (String, JSONObject) -> JSONObject, sign: suspend (String) -> String): Int {
        check(!polling)
        polling = true
        try {
            current()
            requireHead(log)
            val expected = JSONObject().put("seq", head.seq.toLong()).put("hash", head.hash)
            val inbox = post("verifier-requests", JSONObject().put("signer", signer).put("slot", slot).put("expected", expected))
            current()
            require(inbox.keys().asSequence().toSet() == setOf("challenges"))
            val challenges = inbox.getJSONArray("challenges")
            require(challenges.length() <= 16)
            val batch = (0 until challenges.length()).map { i ->
                val json = canonicalJson(challenges.getJSONObject(i).toString())
                json to parseVerifierReportChallenge(json)
            }
            require(batch.distinctBy { it.second.nonce }.size == batch.size &&
                batch.all { (_, c) -> c.signer == signer && c.slot == slot && c.origin == station })
            val live = batch.map { it.first }.toSet()
            accepted.retainAll(live)
            outstanding.keys.retainAll(live)
            for ((challenge, fields) in batch) {
                current()
                if (challenge in accepted || now() >= fields.expiresAt) continue
                val report = outstanding[challenge] ?: sign(challenge).also { outstanding[challenge] = it }
                current()
                val receipt = post("verifier-reports/" + fields.nonce, JSONObject().put("report", JSONObject(report)))
                current()
                require(receipt.keys().asSequence().toSet() == setOf("challenge","expected","reports") &&
                    canonicalJson(receipt.getJSONObject("challenge").toString()) == challenge &&
                    canonicalJson(receipt.getJSONObject("expected").toString()) == canonicalJson(expected.toString()))
                val reports = receipt.getJSONArray("reports")
                require(reports.length() in 1..4)
                val body = signedObjectInfo(report).bodyJcs
                val received = now()
                val found = (0 until reports.length()).any { i ->
                    val returned = canonicalJson(reports.getJSONObject(i).toString())
                    returned.toByteArray().size <= 16_384 && runCatching {
                        verifyVerifierReport(log, returned, challenge, received).atHead && signedObjectInfo(returned).bodyJcs == body
                    }.getOrDefault(false)
                }
                require(found)
                outstanding.remove(challenge)
                accepted.add(challenge)
                answered++
            }
            return answered
        } finally { polling = false }
    }
}
