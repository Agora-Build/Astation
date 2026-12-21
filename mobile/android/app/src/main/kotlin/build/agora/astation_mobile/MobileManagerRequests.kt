package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import com.google.crypto.tink.subtle.EcdsaVerifyJce
import com.google.crypto.tink.subtle.Ed25519Verify
import com.google.crypto.tink.subtle.EllipticCurves
import com.google.crypto.tink.subtle.Enums
import com.google.crypto.tink.subtle.Hkdf
import java.math.BigInteger
import java.nio.ByteBuffer
import java.security.MessageDigest
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PublicKeyData

/**
 * Manager requests from same-account devices (designs/protocol/mobile-device-enrollment.md, "Request manager access
 * from an enrolled device" and "Routing manager request notices"), ported from native-remote's
 * RemoteManagerAccessRequest/Review. Free of the native SDK so JVM tests pin the shared vectors.
 */
internal class MobileManagerRequestFailure(val reason: String) : Exception("Manager request: $reason") {
    companion object {
        const val REVIEW = "requires_review"
        const val INVALID = "invalid"
        const val WRONG_CODE = "wrong_code"
        const val EXPIRED = "expired"
        const val CHANGED = "changed"
        const val NOT_FOUND = "not_found"
        const val LIMIT = "limit"
        const val CLOCK = "clock_skew"
        const val UNAVAILABLE = "unavailable"
        /** The offered device asked for manager access itself. */
        const val REQUEST_OPEN = "request_open"
    }
}

internal object MobileManagerCoding {
    const val MAX_SAFE = 9_007_199_254_740_991L

    fun utf8(value: String): ByteArray = value.toByteArray(Charsets.UTF_8)

    /** The SDK's `enc`: each field with a 4-byte big-endian length. */
    fun enc(fields: List<ByteArray>): ByteArray {
        val buffer = ByteBuffer.allocate(fields.sumOf { it.size + 4 })
        for (field in fields) buffer.putInt(field.size).put(field)
        return buffer.array()
    }

    fun input(label: String, body: Map<String, Any?>): ByteArray = enc(listOf(utf8(label), utf8(jcs(body))))

    fun prefix(label: String): ByteArray = enc(listOf(utf8(label)))

    fun sha256(bytes: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(bytes)

    fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it.toInt() and 255) }

    fun hash(value: String) = value.length == 64 && value.all { it in '0'..'9' || it in 'a'..'f' }

    fun text(bytes: ByteArray): String = Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP)

    /** Unpadded base64url of exactly [count] bytes, in its one canonical spelling. */
    fun bytes(value: String, count: Int): ByteArray? {
        if (value.isEmpty() || !value.all { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' || it == '-' || it == '_' }) return null
        val decoded = try { Base64.decode(value, Base64.URL_SAFE or Base64.NO_PADDING or Base64.NO_WRAP) }
            catch (_: IllegalArgumentException) { return null }
        return decoded.takeIf { it.size == count && text(it) == value }
    }

    /** RFC 8785 for the objects signed here: strings, safe integers, booleans and nested objects. */
    fun jcs(value: Any?): String = StringBuilder().also { write(it, value) }.toString()

    private fun write(out: StringBuilder, value: Any?) {
        when (value) {
            null -> out.append("null")
            is Boolean -> out.append(value)
            is Int, is Long -> {
                val number = (value as Number).toLong()
                require(number in -MAX_SAFE..MAX_SAFE)
                out.append(number)
            }
            is String -> string(out, value)
            is List<*> -> {
                out.append('[')
                value.forEachIndexed { index, item -> if (index > 0) out.append(','); write(out, item) }
                out.append(']')
            }
            is Map<*, *> -> {
                out.append('{')
                // String order is UTF-16 code unit order, as JCS sorts.
                value.entries.map { (it.key as String) to it.value }.sortedBy { it.first }.forEachIndexed { index, (key, item) ->
                    if (index > 0) out.append(',')
                    string(out, key)
                    out.append(':')
                    write(out, item)
                }
                out.append('}')
            }
            else -> throw IllegalArgumentException("unsupported JSON value")
        }
    }

    private fun string(out: StringBuilder, value: String) {
        out.append('"')
        var index = 0
        while (index < value.length) {
            val char = value[index]
            when {
                char == '"' -> out.append("\\\"")
                char == '\\' -> out.append("\\\\")
                char == '\b' -> out.append("\\b")
                char == '\u000c' -> out.append("\\f")
                char == '\n' -> out.append("\\n")
                char == '\r' -> out.append("\\r")
                char == '\t' -> out.append("\\t")
                char < ' ' -> out.append("\\u%04x".format(char.code))
                char.isHighSurrogate() -> {
                    require(index + 1 < value.length && value[index + 1].isLowSurrogate())
                    out.append(char).append(value[++index])
                }
                char.isLowSurrogate() -> throw IllegalArgumentException("unpaired surrogate")
                else -> out.append(char)
            }
            index++
        }
        out.append('"')
    }

    fun string(value: JSONObject, name: String): String = value.get(name) as? String ?: throw invalid()

    fun integer(value: JSONObject, name: String): Long {
        val number = value.get(name)
        if (number !is Int && number !is Long) throw invalid()
        return (number as Number).toLong().takeIf { it in 0..MAX_SAFE } ?: throw invalid()
    }

    fun keys(value: JSONObject): Set<String> = value.keys().asSequence().toSet()

    fun invalid() = MobileManagerRequestFailure(MobileManagerRequestFailure.INVALID)
}

/** The signed device list facts a manager request is judged against. */
internal data class MobileManagerList(val account: String, val genesis: String, val head: String, val frozen: Boolean,
    val members: List<MemberInfo>) {
    fun member(device: String) = members.firstOrNull { it.deviceId == device }

    fun managers(): Set<String> = members.filter(::isManager).map { it.deviceId }.toSet()

    fun isManager(device: String) = member(device)?.let(::isManager) == true

    companion object {
        fun of(log: MembershipLog) = MobileManagerList(log.accountId(), log.genesisHash(), log.head().hash, log.frozen() != null, log.members())

        private fun isManager(member: MemberInfo) =
            member.kind == "native" && member.status == MemberStatusKind.ACTIVE && "manage" in member.roles
    }
}

internal object MobileManagerRequest {
    const val REQUEST_LABEL = "astation-manager-request-v1"
    const val DECISION_LABEL = "astation-manager-decision-v1"
    private const val CODE_LABEL = "astation-manager-code-v1"
    private const val OPENING_LABEL = "astation-manager-code-opening-v1"
    const val LIFETIME_MS = 300_000L

    private val order = BigInteger("ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551", 16)

    fun opening(code: String, id: String, station: String, account: String, genesis: String, head: String,
        target: String, manager: String, sharedSecret: ByteArray): ByteArray {
        val salt = MobileManagerCoding.bytes(id, 32)
        if (code.length != 6 || !code.all { it in '0'..'9' } || sharedSecret.size != 32 || sharedSecret.all { it == 0.toByte() } ||
            salt == null) throw MobileManagerRequestFailure(MobileManagerRequestFailure.INVALID)
        val info = MobileManagerCoding.enc(listOf(CODE_LABEL, station, account, genesis, head, target, manager, code)
            .map(MobileManagerCoding::utf8))
        return Hkdf.computeHkdf("HmacSha256", sharedSecret, salt, info, 32)
    }

    fun commitment(opening: ByteArray): String =
        MobileManagerCoding.hex(MobileManagerCoding.sha256(MobileManagerCoding.enc(listOf(MobileManagerCoding.utf8(OPENING_LABEL), opening))))

    /** A low-S P-256 (or Ed25519) signature, raw and base64url, over [input]. */
    fun verify(key: PublicKeyData, sig: String, input: ByteArray) {
        val raw = MobileManagerCoding.bytes(sig, 64) ?: throw MobileManagerCoding.invalid()
        val valid = when (key.alg) {
            KeyAlg.P256 -> lowS(raw) && runCatching {
                val public = EllipticCurves.getEcPublicKey(EllipticCurves.CurveType.NIST_P256,
                    EllipticCurves.PointFormatType.UNCOMPRESSED, key.raw)
                EcdsaVerifyJce(public, Enums.HashType.SHA256, EllipticCurves.EcdsaEncoding.IEEE_P1363).verify(raw, input)
            }.isSuccess
            KeyAlg.ED25519 -> runCatching { Ed25519Verify(key.raw).verify(raw, input) }.isSuccess
            else -> false
        }
        if (!valid) throw MobileManagerCoding.invalid()
    }

    fun lowS(raw: ByteArray): Boolean {
        if (raw.size != 64) return false
        val r = BigInteger(1, raw.copyOfRange(0, 32))
        val s = BigInteger(1, raw.copyOfRange(32, 64))
        return r.signum() > 0 && r < order && s.signum() > 0 && s <= order.shiftRight(1)
    }

    /** The one low-S form of a raw r||s signature, as Station and the SDK require. */
    fun normalize(raw: ByteArray): ByteArray {
        require(raw.size == 64)
        val r = BigInteger(1, raw.copyOfRange(0, 32))
        val s = BigInteger(1, raw.copyOfRange(32, 64))
        require(r.signum() > 0 && r < order && s.signum() > 0 && s < order)
        fun fixed(value: BigInteger) = value.toByteArray().let { if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it }
        return fixed(r) + fixed(if (s > order.shiftRight(1)) order - s else s)
    }
}

internal data class MobileManagerRequestBody(val station: String, val account: String, val genesis: String, val head: String,
    val id: String, val target: String, val name: String, val created: Long, val expires: Long, val commitments: Map<String, String>) {
    fun json(): Map<String, Any?> = mapOf("station" to station, "account" to account, "genesis" to genesis, "head" to head,
        "id" to id, "target" to target, "name" to name, "created" to created, "expires" to expires, "commitments" to commitments)

    val signingInput: ByteArray get() = MobileManagerCoding.input(MobileManagerRequest.REQUEST_LABEL, json())

    /** Lowercase hex SHA-256 of the signing input: what decisions and seen reports name. */
    val digest: String get() = MobileManagerCoding.hex(MobileManagerCoding.sha256(signingInput))

    companion object {
        private val fields = setOf("station", "account", "genesis", "head", "id", "target", "name", "created", "expires", "commitments")

        fun parse(value: JSONObject): MobileManagerRequestBody {
            if (MobileManagerCoding.keys(value) != fields) throw MobileManagerCoding.invalid()
            val rows = value.get("commitments") as? JSONObject ?: throw MobileManagerCoding.invalid()
            val commitments = MobileManagerCoding.keys(rows).associateWith { MobileManagerCoding.string(rows, it) }
            fun text(name: String) = MobileManagerCoding.string(value, name)
            return MobileManagerRequestBody(text("station"), text("account"), text("genesis"), text("head"), text("id"),
                text("target"), text("name"), MobileManagerCoding.integer(value, "created"), MobileManagerCoding.integer(value, "expires"),
                commitments)
        }
    }
}

internal data class MobileManagerEnvelope(val body: MobileManagerRequestBody, val sig: String) {
    val digest: String get() = body.digest

    fun json(): Map<String, Any?> = mapOf("body" to body.json(), "sig" to sig)

    companion object {
        fun parse(value: JSONObject): MobileManagerEnvelope {
            if (MobileManagerCoding.keys(value) != setOf("body", "sig")) throw MobileManagerCoding.invalid()
            val body = value.get("body") as? JSONObject ?: throw MobileManagerCoding.invalid()
            return MobileManagerEnvelope(MobileManagerRequestBody.parse(body), MobileManagerCoding.string(value, "sig"))
        }
    }
}

internal enum class MobileManagerResolution { APPROVED, DENIED, CANCELLED }

/** A signed decision: `{request, signer, answer}` under `astation-manager-decision-v1`. */
internal data class MobileManagerSignedDecision(val request: String, val signer: String, val action: String, val opening: String?,
    val sig: String) {
    fun body(): Map<String, Any?> = mapOf("request" to request, "signer" to signer,
        "answer" to if (opening == null) mapOf("action" to action) else mapOf("action" to action, "opening" to opening))

    fun json(): Map<String, Any?> = mapOf("body" to body(), "sig" to sig)

    companion object {
        fun parse(value: JSONObject): MobileManagerSignedDecision {
            if (MobileManagerCoding.keys(value) != setOf("body", "sig")) throw MobileManagerCoding.invalid()
            val body = value.get("body") as? JSONObject ?: throw MobileManagerCoding.invalid()
            if (MobileManagerCoding.keys(body) != setOf("request", "signer", "answer")) throw MobileManagerCoding.invalid()
            val answer = body.get("answer") as? JSONObject ?: throw MobileManagerCoding.invalid()
            val keys = MobileManagerCoding.keys(answer)
            if (keys != setOf("action") && keys != setOf("action", "opening")) throw MobileManagerCoding.invalid()
            return MobileManagerSignedDecision(MobileManagerCoding.string(body, "request"), MobileManagerCoding.string(body, "signer"),
                MobileManagerCoding.string(answer, "action"), if ("opening" in keys) MobileManagerCoding.string(answer, "opening") else null,
                MobileManagerCoding.string(value, "sig"))
        }
    }
}

/** Station's `{request, decision}` for one request. A decision changes only what the UI shows. */
internal class MobileManagerRecord(val request: MobileManagerEnvelope, val decision: MobileManagerSignedDecision?) {
    fun resolution(list: MobileManagerList): MobileManagerResolution? {
        val body = request.body
        if (list.account != body.account || list.genesis != body.genesis || list.head != body.head || list.frozen)
            throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val answer = decision ?: return null
        val signer = list.member(answer.signer)
        if (answer.request != request.digest || signer == null || signer.kind != "native" || signer.status != MemberStatusKind.ACTIVE)
            throw MobileManagerCoding.invalid()
        MobileManagerRequest.verify(signer.authKey, answer.sig, MobileManagerCoding.input(MobileManagerRequest.DECISION_LABEL, answer.body()))
        val manages = "manage" in signer.roles
        return when {
            answer.action == "cancel" && answer.signer == body.target && answer.opening == null -> MobileManagerResolution.CANCELLED
            answer.action == "deny" && manages && answer.opening == null -> MobileManagerResolution.DENIED
            answer.action == "approve" && manages -> {
                val opening = answer.opening?.let { MobileManagerCoding.bytes(it, 32) } ?: throw MobileManagerCoding.invalid()
                if (body.commitments[answer.signer] != MobileManagerRequest.commitment(opening)) throw MobileManagerCoding.invalid()
                MobileManagerResolution.APPROVED
            }
            else -> throw MobileManagerCoding.invalid()
        }
    }

    companion object {
        fun parse(value: JSONObject): MobileManagerRecord {
            if (MobileManagerCoding.keys(value) != setOf("request", "decision")) throw MobileManagerCoding.invalid()
            val request = value.get("request") as? JSONObject ?: throw MobileManagerCoding.invalid()
            val decision = value.get("decision")
            return MobileManagerRecord(MobileManagerEnvelope.parse(request), when {
                decision == JSONObject.NULL -> null
                decision is JSONObject -> MobileManagerSignedDecision.parse(decision)
                else -> throw MobileManagerCoding.invalid()
            })
        }
    }
}

/** Only an authenticated request for the selected Station and signed list can be presented for consent. */
internal class MobileManagerReview private constructor(val envelope: MobileManagerEnvelope, val manager: String,
    val signingKey: String, val encryptionKey: String) {
    val id get() = envelope.body.id
    val station get() = envelope.body.station
    val name get() = envelope.body.name
    val target get() = envelope.body.target
    val expires get() = envelope.body.expires

    override fun equals(other: Any?) = other is MobileManagerReview && other.envelope == envelope && other.manager == manager
    override fun hashCode() = envelope.hashCode() * 31 + manager.hashCode()

    /** The code and the device's X25519 secret stay local; Station sees only the opening. */
    fun prepare(code: String?, list: MobileManagerList, now: Long, sharedSecret: (ByteArray) -> ByteArray): MobileManagerDecision {
        verify(envelope, id, station, manager, list, now)
        val (action, opening) = if (code == null) "deny" to null else {
            val peer = list.member(target)?.encKey ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            val opening = MobileManagerRequest.opening(code, id, station, list.account, list.genesis, list.head, target, manager,
                sharedSecret(peer.raw))
            if (MobileManagerRequest.commitment(opening) != envelope.body.commitments[manager])
                throw MobileManagerRequestFailure(MobileManagerRequestFailure.WRONG_CODE)
            "approve" to MobileManagerCoding.text(opening)
        }
        return MobileManagerDecision(this, envelope.digest, action, opening)
    }

    /**
     * Whether this reviewer publishes the device's role before it reports [result]: a device is added only once [list]
     * names it with `manage`. An approval can win without it, after a lost reply or from a manager whose role entry
     * never arrived. Only an approving owner adds it, and only at the head the request was made at.
     */
    fun owesRole(result: MobileManagerResolution, approving: Boolean, list: MobileManagerList): Boolean {
        if (result != MobileManagerResolution.APPROVED || list.isManager(target)) return false
        if (!approving) throw MobileManagerApprovalUnfinished(name, denied = true)
        if (list.head != envelope.body.head) throw MobileManagerApprovalUnfinished(name, denied = false)
        return true
    }

    companion object {
        /** No control or format character, judged per code point as Swift does, so supplementary ones (tags, U+1D173…) fail too. */
        fun validName(name: String): Boolean {
            if (name.isEmpty() || MobileManagerCoding.utf8(name).size > 80 || name.trim() != name) return false
            var index = 0
            while (index < name.length) {
                val point = name.codePointAt(index)
                // An unpaired surrogate stands for itself: no Swift or Rust string holds one.
                val type = Character.getType(point)
                if (type == Character.CONTROL.toInt() || type == Character.FORMAT.toInt() || type == Character.SURROGATE.toInt()) return false
                index += Character.charCount(point)
            }
            return true
        }

        fun verify(request: MobileManagerEnvelope, id: String, station: String, manager: String, list: MobileManagerList,
            now: Long): MobileManagerReview {
            val body = request.body
            if (body.id != id || body.station != station || !MobileOAuthConfig.validOrigin(station) ||
                MobileManagerCoding.bytes(id, 32) == null || body.account != list.account || body.genesis != list.genesis ||
                body.head != list.head || list.frozen || body.created > now || body.created >= body.expires ||
                body.expires - body.created > MobileManagerRequest.LIFETIME_MS || body.expires > MobileManagerCoding.MAX_SAFE)
                throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            if (now >= body.expires) throw MobileManagerRequestFailure(MobileManagerRequestFailure.EXPIRED)
            val member = list.member(body.target)
            val encKey = member?.encKey
            if (!validName(body.name) || member == null || member.kind != "native" || member.status != MemberStatusKind.ACTIVE ||
                "manage" in member.roles || encKey == null || encKey.alg != KeyAlg.X25519) throw MobileManagerCoding.invalid()
            val managers = list.managers()
            if (manager !in managers || body.commitments.keys != managers || !body.commitments.values.all(MobileManagerCoding::hash))
                throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            MobileManagerRequest.verify(member.authKey, request.sig, body.signingInput)
            return MobileManagerReview(request, manager, MobileManagerCoding.text(member.authKey.raw), MobileManagerCoding.text(encKey.raw))
        }
    }
}

/** A prepared, unsigned decision. Only [MobileManagerReview.prepare] makes one. */
internal class MobileManagerDecision internal constructor(val review: MobileManagerReview, val request: String, val action: String,
    val opening: String?) {
    val manager get() = review.manager
    val approves get() = action == "approve"

    fun body(): Map<String, Any?> = MobileManagerSignedDecision(request, manager, action, opening, "").body()

    val signingInput: ByteArray get() = MobileManagerCoding.input(MobileManagerRequest.DECISION_LABEL, body())

    /** The signature checked against the manager's listed key, so a stale or substituted key fails here. */
    fun signed(signature: ByteArray, list: MobileManagerList): MobileManagerSignedDecision {
        val key = list.member(manager)?.authKey ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val sig = MobileManagerCoding.text(signature)
        MobileManagerRequest.verify(key, sig, signingInput)
        return MobileManagerSignedDecision(request, manager, action, opening, sig)
    }
}

/** When each kind of manager device shows a request's notice: Station times in Unix ms, null for never. */
internal data class MobileManagerSchedule(val desktop: Long?, val mobile: Long?) {
    /** [now] is Station's, from the same inbox reply: the device clock never decides. */
    fun due(desktop: Boolean, now: Long): Boolean {
        val from = (if (desktop) this.desktop else mobile) ?: return false
        return now >= from
    }

    /** Milliseconds after the reply until it falls due, or null when it is due or never will be. */
    fun wait(desktop: Boolean, now: Long): Long? {
        val from = (if (desktop) this.desktop else mobile) ?: return null
        return if (from > now) from - now else null
    }
}

/**
 * Open requests whose own signatures verified against the signed list, with Station's schedule. [behind]: a listed
 * request names another list head than the one it was judged against, as when the list moved after it was read.
 */
internal class MobileManagerInbox(val now: Long, val requests: List<MobileManagerReview>, val recentlyExpired: Boolean,
    val schedule: Map<String, MobileManagerSchedule>, val behind: Boolean = false) {
    fun due(desktop: Boolean) = requests.filter { schedule[it.id]?.due(desktop, now) == true }

    fun nextDue(desktop: Boolean): Long? = requests.mapNotNull { schedule[it.id]?.wait(desktop, now) }.minOrNull()
}

/** An approval whose `set_roles` entry this phone still owes, saved before its decision is sent. */
internal data class MobileManagerPendingPromotion(val request: String, val device: String, val name: String) {
    fun json(): JSONObject = JSONObject().put("request", request).put("target", device).put("name", name)

    enum class State { APPROVED, PROMOTED, OPEN, LOST }

    /** Finishable only as an approval of this exact request that verifies at [list]'s head. */
    fun judge(record: MobileManagerRecord?, station: String, list: MobileManagerList): State {
        if (list.isManager(device)) return State.PROMOTED
        val body = record?.request?.body ?: return State.LOST
        if (body.id != request || body.target != device || body.station != station || body.name != name) return State.LOST
        return when (runCatching { record.resolution(list) }.getOrElse { return State.LOST }) {
            MobileManagerResolution.APPROVED -> State.APPROVED
            null -> State.OPEN
            else -> State.LOST
        }
    }

    companion object {
        const val KEY = "manager_promotion"

        fun saved(state: JSONObject): MobileManagerPendingPromotion? = state.optJSONObject(KEY)?.let {
            MobileManagerPendingPromotion(it.getString("request"), it.getString("target"), it.getString("name"))
        }

        /** An approval saved for another request, which must be finished or discarded before [request] is approved. */
        fun blocking(state: JSONObject, request: String) = saved(state)?.takeIf { it.request != request }
    }
}

/**
 * An approval won, but the device's `manage` role isn't on the list. [denied]: the owner's denial lost to it, and only an
 * approving owner adds the role. Otherwise this phone couldn't add it, and the device requests manager access again.
 */
internal class MobileManagerApprovalUnfinished(val name: String, val denied: Boolean) : Exception("Manager request: approval_unfinished")

/** A saved approval still owed: [approved] when it can be finished, otherwise it was cleared and its device asks again. */
internal data class MobileManagerOwed(val promotion: MobileManagerPendingPromotion, val approved: Boolean)

/** An approval still owes its role entry: the owner is shown [promotion]'s own device, never the request on screen. */
internal class MobileManagerPromotionPending(val promotion: MobileManagerPendingPromotion) : Exception("Manager request: promotion_pending")

/** Station's inbox listing: discovery hints whose names are never shown. */
internal class MobileManagerListing(val now: Long, val ids: List<String>, val recentlyExpired: Boolean,
    val schedule: Map<String, MobileManagerSchedule>) {
    companion object {
        fun parse(value: JSONObject): MobileManagerListing {
            val keys = MobileManagerCoding.keys(value)
            if (!keys.containsAll(setOf("now", "requests"))) throw MobileManagerCoding.invalid()
            val rows = value.get("requests") as? JSONArray ?: throw MobileManagerCoding.invalid()
            if (rows.length() > 32) throw MobileManagerCoding.invalid()
            val recentlyExpired = if (value.isNull("recently_expired")) false
                else value.get("recently_expired") as? Boolean ?: throw MobileManagerCoding.invalid()
            val schedule = linkedMapOf<String, MobileManagerSchedule>()
            for (index in 0 until rows.length()) {
                val row = rows.get(index) as? JSONObject ?: throw MobileManagerCoding.invalid()
                val id = MobileManagerCoding.string(row, "id")
                val notify = row.opt("notify") as? JSONObject ?: throw MobileManagerCoding.invalid()
                fun time(name: String) = if (notify.isNull(name)) null else MobileManagerCoding.integer(notify, name)
                if (MobileManagerCoding.bytes(id, 32) == null || schedule.put(id, MobileManagerSchedule(time("desktop"), time("mobile"))) != null)
                    throw MobileManagerCoding.invalid()
            }
            return MobileManagerListing(MobileManagerCoding.integer(value, "now"), schedule.keys.toList(), recentlyExpired, schedule)
        }
    }
}

/** Presence and seen: routine reports a manager signs with its enrolled `auth_key`, with no owner prompt. Neither decides. */
internal object MobileManagerReports {
    const val PRESENCE_LABEL = "astation-manager-presence-v1"
    const val SEEN_LABEL = "astation-manager-seen-v1"

    /** Whether [input] is a presence or seen signing input, so a routine signer can refuse anything else. */
    fun isReportInput(input: ByteArray): Boolean = input.size <= 4096 && listOf(PRESENCE_LABEL, SEEN_LABEL).any { label ->
        val prefix = MobileManagerCoding.prefix(label)
        input.size >= prefix.size && input.copyOf(prefix.size).contentEquals(prefix)
    }

    fun presence(station: String, list: MobileManagerList, device: String, at: Long, active: Boolean): Map<String, Any?> =
        mapOf("station" to station, "account" to list.account, "genesis" to list.genesis, "device" to device, "at" to at, "active" to active)

    fun seen(review: MobileManagerReview, list: MobileManagerList, at: Long): Map<String, Any?> =
        mapOf("station" to review.station, "account" to list.account, "genesis" to list.genesis,
            "request" to review.envelope.digest, "device" to review.manager, "at" to at)

    /** `{body, sig}` with [sign]'s signature normalized and checked against [key] before it leaves the device. */
    fun signed(body: Map<String, Any?>, label: String, key: PublicKeyData, sign: (ByteArray) -> ByteArray): Map<String, Any?> {
        val input = MobileManagerCoding.input(label, body)
        val sig = MobileManagerCoding.text(MobileManagerRequest.normalize(sign(input)))
        MobileManagerRequest.verify(key, sig, input)
        return mapOf("body" to body, "sig" to sig)
    }
}
