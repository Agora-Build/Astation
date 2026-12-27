package build.agora.astation_mobile

import com.google.crypto.tink.hybrid.internal.sealManagerHandoff
import java.security.MessageDigest
import kotlinx.coroutines.CancellationException
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.signedObjectInfo

/**
 * The signed list facts a manager handoff is judged against. [entryHashes] answers the hash of entry `seq` (1-based) of
 * the same list. Free of the native SDK beyond [of], so JVM tests can build one.
 */
internal class MobileHandoffList(val list: MobileManagerList, val seq: Long, val backupKids: List<String>?,
    private val entryHashes: (Long) -> String?) {
    fun entryHash(at: Long): String? = if (at in 1..seq) entryHashes(at) else null

    /** A current native manager with a P-256 `auth_key`: the only kind that signs or receives a handoff. */
    fun isManager(device: String): Boolean = list.member(device)?.let {
        it.kind == "native" && it.status == MemberStatusKind.ACTIVE && "manage" in it.roles && it.authKey.alg == KeyAlg.P256
    } == true

    /** Other managers this device may hand off to. */
    fun otherManagers(self: String): List<String> = list.members.map { it.deviceId }.filter { it != self && isManager(it) }

    companion object {
        fun of(log: MembershipLog): MobileHandoffList {
            val entries = log.entries()
            return MobileHandoffList(MobileManagerList.of(log), log.head().seq.toLong(), log.kBackup()?.kids) { at ->
                entries.getOrNull((at - 1).toInt())?.let { signedObjectInfo(it).entryHash }
            }
        }
    }
}

/** This device as the list should name it. */
internal class MobileManagerSelf(val device: String, val auth: ByteArray, val encryption: ByteArray) {
    fun listed(list: MobileManagerList) = MobileMemberStatus.active(list.member(device), auth, encryption)
}

/** What a promoted or restored manager may do at the current list head: only the keys it holds decide. */
internal sealed class MobileManagerReadiness {
    /** Every key the newest `k_backup` lists, current first; none for an account without a `k_backup`. The caller clears them. */
    class Ready(val keys: List<AccountKey>) : MobileManagerReadiness()
    /** A newer `k_backup` kid this device doesn't hold, or it no longer manages under its own keys. */
    object Stale : MobileManagerReadiness()

    fun clear() { (this as? Ready)?.keys?.forEach { it.k.fill(0) } }

    companion object {
        /** A promoted or restored device's readiness from everything it holds: ready from any, else stale. Null when it holds nothing. */
        fun best(candidates: List<MobileManagerReadiness?>): MobileManagerReadiness? {
            val held = candidates.filterNotNull()
            return held.firstOrNull { it is Ready } ?: held.firstOrNull()
        }

        /** Ready when [keys] hold every kid of [list]'s newest `k_backup`, each matching its key. */
        fun of(list: MobileHandoffList, keys: List<AccountKey>): MobileManagerReadiness {
            val kids = list.backupKids ?: return Ready(emptyList())
            return currentKeys(kids, keys)?.let(::Ready) ?: Stale
        }

        /** Copies of the key for each of [kids], in order, when every one is in [keys] and matches its key. */
        fun currentKeys(kids: List<String>, keys: List<AccountKey>): List<AccountKey>? {
            if (kids.isEmpty()) return null
            val found = mutableListOf<AccountKey>()
            for (kid in kids) {
                val key = keys.firstOrNull { it.kid == kid && it.k.size == 32 && MobileManagerHandoff.kid(it.k) == kid }
                if (key == null) { found.forEach { it.k.fill(0) }; return null }
                found += AccountKey(kid, key.k.copyOf())
            }
            return found
        }
    }
}

/** The Flutter snapshot's `managerSetup`, for a device holding `manage` it got after joining. */
internal enum class MobileManagerActivation(val wire: String?) {
    NOT_MANAGER(null), WAITING_FOR_HANDOFF("waitingForHandoff"), STALE_HANDOFF("staleHandoff"), READY("ready");

    companion object {
        fun of(readiness: MobileManagerReadiness) = when (readiness) {
            is MobileManagerReadiness.Ready -> READY
            MobileManagerReadiness.Stale -> STALE_HANDOFF
        }
    }
}

/**
 * A current manager seals the account keys to another manager's enrolled X25519 key
 * (designs/protocol/mobile-device-enrollment.md, "Activating a promoted manager"), ported from native-remote's
 * RemoteManagerHandoff, with the signer's custody copies (the bridge, [MobileCustodyBridge]) and its credential keys
 * ([MobileCredentialKeySet]).
 */
internal class MobileManagerHandoff private constructor(val context: Context, val enc: String, val ciphertext: String,
    val sig: String) {
    data class Context(val account: String, val genesis: String, val signer: String, val target: String, val seq: Long,
        val head: String) {
        fun json(): Map<String, Any?> = mapOf("version" to VERSION, "account" to account, "genesis" to genesis, "signer" to signer,
            "target" to target, "seq" to seq, "head" to head)
    }

    val signer get() = context.signer
    val target get() = context.target
    val seq get() = context.seq

    fun json(): Map<String, Any?> = mapOf("context" to context.json(), "enc" to enc, "ciphertext" to ciphertext, "sig" to sig)
    val text: String get() = MobileManagerCoding.jcs(json())

    override fun equals(other: Any?) = other is MobileManagerHandoff && other.text == text
    override fun hashCode() = text.hashCode()

    /** The signer and the anchoring head, checked against [list]. */
    fun verify(list: MobileHandoffList) {
        verifyAnchor(list)
        if (!list.isManager(context.signer) || !list.isManager(context.target))
            throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val signer = list.list.member(context.signer) ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        MobileManagerRequest.verify(signer.authKey, sig, signingInput(context, enc, ciphertext))
    }

    /** The account, genesis and anchoring head: what still holds once the signer stops managing. */
    fun verifyAnchor(list: MobileHandoffList) {
        validateShape()
        val facts = list.list
        if (context.account != facts.account || context.genesis != facts.genesis || facts.frozen || context.seq > list.seq ||
            list.entryHash(context.seq) != context.head) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
    }

    /**
     * Verifies against [list], then opens the sealed part with this device's X25519 key through [decrypt]. [host] reads a
     * bridge's host strictly, and [core] judges a credential key set's scopes. A sealed part with no `credentials` opens
     * with none.
     */
    fun open(list: MobileHandoffList, self: MobileManagerSelf, decrypt: (ByteArray, ByteArray, ByteArray, ByteArray) -> ByteArray,
        host: (String) -> String = MobileCustodyBridge::host, core: MobileCredentialCore = MobileCredentialCore()): MobileManagerAuthority {
        verify(list)
        if (context.target != self.device || !self.listed(list.list)) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val plaintext = decrypt(MobileManagerCoding.bytes(enc, 32) ?: throw MobileManagerCoding.invalid(), ciphertextBytes(),
            info(context), aad(context))
        try {
            if (plaintext.size > MAXIMUM_PAYLOAD_BYTES) throw MobileManagerCoding.invalid()
            val payload = JSONObject(MobileTokenValidator.utf8(plaintext))
            val fields = MobileManagerCoding.keys(payload)
            if (fields != setOf("keys", "custody") && fields != setOf("keys", "custody", "credentials")) throw MobileManagerCoding.invalid()
            val rows = payload.get("keys") as? JSONArray ?: throw MobileManagerCoding.invalid()
            val custody = payload.get("custody") as? JSONArray ?: throw MobileManagerCoding.invalid()
            if (custody.length() > MAXIMUM_HOSTS) throw MobileManagerCoding.invalid()
            val bridges = (0 until custody.length()).map { index ->
                MobileCustodyBridge.parse(custody.get(index) as? JSONObject ?: throw MobileManagerCoding.invalid())
            }
            checkCustody(bridges, host)
            val parsed = (0 until rows.length()).map { index ->
                val row = rows.get(index) as? JSONObject ?: throw MobileManagerCoding.invalid()
                if (MobileManagerCoding.keys(row) != setOf("kid", "k")) throw MobileManagerCoding.invalid()
                AccountKey(MobileManagerCoding.string(row, "kid"),
                    MobileManagerCoding.bytes(MobileManagerCoding.string(row, "k"), 32) ?: throw MobileManagerCoding.invalid())
            }
            checkKeys(parsed)
            val credentials = if ("credentials" in fields)
                MobileCredentialKeySet.parse(payload.get("credentials") as? JSONObject ?: throw MobileManagerCoding.invalid()) else null
            checkCredentials(credentials, core)
            return MobileManagerAuthority(this, parsed, bridges, credentials)
        } finally { plaintext.fill(0) }
    }

    /**
     * The credential keys of a handoff sealed to [self], for a manager that keeps no handoff (as the Mac): [open]'s
     * checks against the device's own verified list and keys, and nothing else of the sealed part.
     */
    fun credentials(list: MobileHandoffList, self: MobileManagerSelf, decrypt: (ByteArray, ByteArray, ByteArray, ByteArray) -> ByteArray,
        core: MobileCredentialCore = MobileCredentialCore()): MobileCredentialKeySet? {
        val authority = open(list, self, decrypt, core = core)
        return try { authority.credentials } finally { authority.clear() }
    }

    private fun validateShape() {
        if (context.seq !in 1..MobileManagerCoding.MAX_SAFE || context.signer == context.target ||
            !MobileManagerCoding.hash(context.genesis) || !MobileManagerCoding.hash(context.head) ||
            !validID(context.signer) || !validID(context.target) || MobileManagerCoding.bytes(enc, 32) == null ||
            MobileManagerCoding.bytes(sig, 64) == null) throw MobileManagerCoding.invalid()
        ciphertextBytes()
    }

    private fun ciphertextBytes(): ByteArray = bytes(ciphertext, MAXIMUM_PAYLOAD_BYTES + 16).also {
        if (it.size < 16) throw MobileManagerCoding.invalid()
    }

    companion object {
        const val VERSION = 2
        const val LABEL = "astation-manager-handoff-v2"
        private const val HPKE_LABEL = "astation-manager-handoff-hpke-v2"
        const val MAXIMUM_HOSTS = 64
        /**
         * 32 keys with 128-byte kids and 64 bridges at their largest come to about 140 KB; 1,024 credential scope keys
         * with 256-byte ids to about 360 KB more.
         */
        const val MAXIMUM_PAYLOAD_BYTES = 524_288
        /** The wire object: the ciphertext's base64url and the context. */
        const val MAXIMUM_BYTES = 720_896

        private val ids = Regex("[A-Za-z0-9._:-]{1,128}")

        fun validID(value: String) = ids.matches(value)

        /** Unpadded base64url of 1 to [maximum] bytes, in its one canonical spelling. */
        fun bytes(value: String, maximum: Int): ByteArray {
            if (value.isEmpty() || value.length > (maximum * 4 + 2) / 3) throw MobileManagerCoding.invalid()
            return MobileManagerCoding.bytes(value, value.length * 3 / 4) ?: throw MobileManagerCoding.invalid()
        }

        fun parse(value: JSONObject): MobileManagerHandoff {
            if (MobileManagerCoding.keys(value) != setOf("context", "enc", "ciphertext", "sig")) throw MobileManagerCoding.invalid()
            val row = value.get("context") as? JSONObject ?: throw MobileManagerCoding.invalid()
            if (MobileManagerCoding.keys(row) != setOf("version", "account", "genesis", "signer", "target", "seq", "head") ||
                MobileManagerCoding.integer(row, "version") != VERSION.toLong()) throw MobileManagerCoding.invalid()
            fun text(name: String) = MobileManagerCoding.string(row, name)
            val handoff = MobileManagerHandoff(Context(text("account"), text("genesis"), text("signer"), text("target"),
                MobileManagerCoding.integer(row, "seq"), text("head")), MobileManagerCoding.string(value, "enc"),
                MobileManagerCoding.string(value, "ciphertext"), MobileManagerCoding.string(value, "sig"))
            if (MobileManagerCoding.utf8(handoff.text).size > MAXIMUM_BYTES) throw MobileManagerCoding.invalid()
            handoff.validateShape()
            return handoff
        }

        /**
         * Seals [keys], [custody] (already checked for [target] and [fit]) and [credentials] (the signer's credential key
         * set, [MobileCredentialCustodian.handing]) to [target] at [list]'s head, signed by [signer] through [sign];
         * checked like a received one before it is returned. Account states aren't handed: the target reads them from the
         * Station.
         */
        fun seal(list: MobileHandoffList, signer: String, target: String, keys: List<AccountKey>, sign: (ByteArray) -> ByteArray, custody: List<MobileCustodyBridge> = emptyList(),
            credentials: MobileCredentialKeySet? = null, core: MobileCredentialCore = MobileCredentialCore(),
            hpke: (ByteArray, ByteArray, ByteArray, ByteArray) -> Pair<ByteArray, ByteArray> = ::sealManagerHandoff): MobileManagerHandoff {
            val recipient = list.list.member(target)?.encKey
            if (signer == target || !list.isManager(signer) || !list.isManager(target) || recipient == null ||
                recipient.alg != KeyAlg.X25519 || list.list.frozen) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            checkKeys(keys)
            if (custody.size > MAXIMUM_HOSTS) throw MobileManagerCoding.invalid()
            checkCredentials(credentials, core)
            val context = Context(list.list.account, list.list.genesis, signer, target, list.seq, list.list.head)
            val plaintext = payload(keys, custody, credentials)
            val (enc, sealed) = try {
                if (plaintext.size > MAXIMUM_PAYLOAD_BYTES) throw MobileManagerCoding.invalid()
                hpke(recipient.raw, plaintext, info(context), aad(context))
            } finally { plaintext.fill(0) }
            val encText = MobileManagerCoding.text(enc)
            val ciphertext = MobileManagerCoding.text(sealed)
            val signature = MobileManagerRequest.normalize(sign(signingInput(context, encText, ciphertext)))
            return MobileManagerHandoff(context, encText, ciphertext, MobileManagerCoding.text(signature)).also { it.verify(list) }
        }

        /**
         * What of [custody] a handoff with [keys] and [credentials] can carry, in order: a bridge [checkCustody] would
         * refuse, or one that would take the sealed part past [maximum], is left out with its code.
         */
        fun fit(custody: List<MobileCustodyBridge>, keys: List<AccountKey>, credentials: MobileCredentialKeySet? = null,
            maximum: Int = MAXIMUM_PAYLOAD_BYTES, host: (String) -> String = MobileCustodyBridge::host): MobileCustodyBridging {
            var size = payload(keys, emptyList(), credentials).also { it.fill(0) }.size
            val hosts = mutableSetOf<String>()
            val kept = mutableListOf<MobileCustodyBridge>()
            val leftOut = mutableListOf<MobileCustodyRefusal>()
            for (bridge in custody) {
                val name = runCatching { host(bridge.custody) }.getOrDefault("")
                val problem = bridge.problem(host)
                when {
                    problem != null -> leftOut += MobileCustodyRefusal(name, problem)
                    !hosts.add(name) -> leftOut += MobileCustodyRefusal(name, "duplicate")
                    kept.size == MAXIMUM_HOSTS -> leftOut += MobileCustodyRefusal(name, "too_many")
                    else -> {
                        // Each element after the first adds a comma.
                        val added = bridge.encodedBytes() + if (kept.isEmpty()) 0 else 1
                        if (size + added > maximum) leftOut += MobileCustodyRefusal(name, "too_large")
                        else { size += added; kept += bridge }
                    }
                }
            }
            return MobileCustodyBridging(kept, leftOut)
        }

        /** At most [MAXIMUM_HOSTS] bridges, each one a handoff can carry, for distinct hosts. */
        fun checkCustody(custody: List<MobileCustodyBridge>, host: (String) -> String) {
            val hosts = mutableSetOf<String>()
            if (custody.size > MAXIMUM_HOSTS || !custody.all { bridge ->
                    bridge.problem(host) == null && runCatching { host(bridge.custody) }.getOrNull()?.let(hosts::add) == true
                }) throw MobileManagerCoding.invalid()
        }

        /** A credential key set of the shape its custodian exports: at most 1,024 scopes, each once. */
        fun checkCredentials(credentials: MobileCredentialKeySet?, core: MobileCredentialCore) {
            if (credentials != null && credentials.records(core) == null) throw MobileManagerCoding.invalid()
        }

        /** The sealed part's bytes; `credentials` is left out when the signer holds no credential keys. The caller clears them. */
        private fun payload(keys: List<AccountKey>, custody: List<MobileCustodyBridge>, credentials: MobileCredentialKeySet?): ByteArray {
            val payload = linkedMapOf<String, Any?>("keys" to keys.map { mapOf("kid" to it.kid, "k" to MobileManagerCoding.text(it.k)) },
                "custody" to custody.map { it.json() })
            if (credentials != null) payload["credentials"] = credentials.json()
            return MobileManagerCoding.utf8(MobileManagerCoding.jcs(payload))
        }

        /** Whether [input] is a handoff signing input, so a handoff signer can refuse anything else. */
        fun isSigningInput(input: ByteArray): Boolean {
            val prefix = MobileManagerCoding.prefix(LABEL)
            // The input is shorter than the wire object it signs.
            return input.size in prefix.size + 1..MAXIMUM_BYTES && input.copyOf(prefix.size).contentEquals(prefix)
        }

        /** The kid [key] stands for: the first 4 bytes of its SHA-256, in hex. */
        fun kid(key: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(key).copyOf(4).joinToString("") {
            "%02x".format(it.toInt() and 255)
        }

        /** At most 32 distinct keys of 32 bytes. An account without a `k_backup` has none to hand off. */
        fun checkKeys(keys: List<AccountKey>) {
            if (keys.size > 32 || keys.map { it.kid }.distinct().size != keys.size ||
                !keys.all { validID(it.kid) && it.k.size == 32 }) throw MobileManagerCoding.invalid()
        }

        private fun info(context: Context) = MobileManagerCoding.enc(listOf(HPKE_LABEL, context.account, context.genesis,
            context.signer, context.target).map(MobileManagerCoding::utf8))

        private fun aad(context: Context) = MobileManagerCoding.utf8(MobileManagerCoding.jcs(context.json()))

        fun signingInput(context: Context, enc: String, ciphertext: String): ByteArray = MobileManagerCoding.enc(listOf(
            MobileManagerCoding.utf8(LABEL), aad(context), MobileManagerCoding.utf8(enc), MobileManagerCoding.utf8(ciphertext)))
    }
}

/**
 * Kept only in the promoted device's protected checkpoint. [custody] holds the bridge until this device's custodian
 * takes it ([withoutCustody]); [credentials] are the signer's credential keys, for this device's credential custodian
 * to take.
 */
internal class MobileManagerAuthority(val handoff: MobileManagerHandoff, val keys: List<AccountKey>,
    val custody: List<MobileCustodyBridge> = emptyList(), val credentials: MobileCredentialKeySet? = null) {
    fun json(): JSONObject = JSONObject(MobileManagerCoding.jcs(mapOf("handoff" to handoff.json(),
        "keys" to keys.map { mapOf("kid" to it.kid, "k" to MobileManagerCoding.text(it.k)) }, "custody" to custody.map { it.json() }) +
        (credentials?.let { mapOf("credentials" to it.json()) } ?: emptyMap())))

    fun withoutCustody() = MobileManagerAuthority(handoff, keys, credentials = credentials)

    /**
     * The handoff was verified when opened, so it doesn't depend on its signer staying a manager: this device must still
     * manage under its own keys and hold every key the newest `k_backup` lists, from the handoff or [held].
     */
    fun readiness(list: MobileHandoffList, self: MobileManagerSelf, held: List<AccountKey> = emptyList()): MobileManagerReadiness {
        try { handoff.verifyAnchor(list) } catch (_: Exception) { return MobileManagerReadiness.Stale }
        if (handoff.target != self.device || !list.isManager(self.device) || !self.listed(list.list)) return MobileManagerReadiness.Stale
        return MobileManagerReadiness.of(list, keys + held)
    }

    fun clear() = keys.forEach { it.k.fill(0) }

    companion object {
        const val KEY = "manager_authority"

        /**
         * A device that joined by invitation, or was restored from the Recovery Kit, pairs hosts only with another
         * manager's handoff (as native-remote's promoted checkpoint).
         */
        fun promoted(state: JSONObject) = state.optBoolean("joined") || restored(state)

        /** Restored from the Recovery Kit: its Kit opens the current account keys, so it needs no handoff. */
        fun restored(state: JSONObject) = state.has("restore_kit") && state.optBoolean("recovery_active")

        /**
         * A phone that keeps no handoff opens the credential keys of the one the Station holds for it: one that set up
         * the account, or one its Kit restored that has taken none since.
         */
        fun keepsNoHandoff(state: JSONObject) = !promoted(state) || (restored(state) && !state.has(KEY))

        fun saved(state: JSONObject): MobileManagerAuthority? = state.optJSONObject(KEY)?.let(::parse)

        /** One saved before handoffs carried credential keys has no `credentials`. */
        fun parse(value: JSONObject): MobileManagerAuthority {
            val fields = MobileManagerCoding.keys(value)
            if (fields != setOf("handoff", "keys", "custody") && fields != setOf("handoff", "keys", "custody", "credentials"))
                throw MobileManagerCoding.invalid()
            val keys = MobileKitAuthority.keys(value)
            val custody = value.getJSONArray("custody").let { rows -> (0 until rows.length()).map { MobileCustodyBridge.parse(rows.getJSONObject(it)) } }
            if (custody.size > MobileManagerHandoff.MAXIMUM_HOSTS) throw MobileManagerCoding.invalid()
            val credentials = if ("credentials" in fields) MobileCredentialKeySet.parse(value.getJSONObject("credentials")) else null
            return MobileManagerAuthority(MobileManagerHandoff.parse(value.getJSONObject("handoff")), keys, custody, credentials)
        }
    }
}

/**
 * Kept only in the protected checkpoint of a device restored from the Recovery Kit, which may be the account's only
 * manager (native-remote's RemoteKitManagerAuthority): the current account keys its Kit opened.
 */
internal class MobileKitAuthority(val keys: List<AccountKey>) {
    fun json(): JSONObject = JSONObject(MobileManagerCoding.jcs(mapOf(
        "keys" to keys.map { mapOf("kid" to it.kid, "k" to MobileManagerCoding.text(it.k)) })))

    /** This device must manage under its own keys and hold every key of the newest `k_backup`, from its Kit or [held]. */
    fun readiness(list: MobileHandoffList, self: MobileManagerSelf, held: List<AccountKey> = emptyList()): MobileManagerReadiness {
        if (list.list.frozen || !list.isManager(self.device) || !self.listed(list.list)) return MobileManagerReadiness.Stale
        return MobileManagerReadiness.of(list, keys + held)
    }

    fun clear() = keys.forEach { it.k.fill(0) }

    companion object {
        const val KEY = "manager_kit"

        fun saved(state: JSONObject): MobileKitAuthority? = state.optJSONObject(KEY)?.let(::parse)

        fun parse(value: JSONObject): MobileKitAuthority {
            if (MobileManagerCoding.keys(value) != setOf("keys")) throw MobileManagerCoding.invalid()
            return MobileKitAuthority(keys(value))
        }

        /** A saved `keys` array: at most 32 distinct 32-byte keys. */
        fun keys(value: JSONObject): List<AccountKey> {
            val rows = value.getJSONArray("keys")
            val keys = (0 until rows.length()).map { index ->
                val row = rows.getJSONObject(index)
                AccountKey(MobileManagerCoding.string(row, "kid"),
                    MobileManagerCoding.bytes(MobileManagerCoding.string(row, "k"), 32) ?: throw MobileManagerCoding.invalid())
            }
            MobileManagerHandoff.checkKeys(keys)
            return keys
        }

        /**
         * Activation's reads, a restored phone's Kit keys and the handoff: each can make the phone ready without the
         * other, so a failure is kept for [settle]. Cancellation and a changed context end activation at once.
         */
        suspend fun <T> readKept(read: suspend () -> T): Pair<T?, Exception?> =
            try { read() to null } catch (cancelled: CancellationException) { throw cancelled } catch (failure: Exception) {
                if (failure is MobileDeviceIdentityFailure && failure.reason == "context_changed") throw failure
                null to failure
            }

        /** What activation finds once both are read: a kept failure is thrown only when nothing made it ready. */
        fun settle(found: MobileManagerReadiness?, failure: Exception?): MobileManagerReadiness? {
            if (failure != null && found !is MobileManagerReadiness.Ready) throw failure
            return found
        }
    }
}

/** Station's latest handoff per target under `/api/remote/v1/logs/{genesis}/manager-handoffs/{target}`. */
internal class MobileManagerHandoffStation(private val send: suspend (String, String, JSONObject?) -> Pair<Int, JSONObject>) {
    private fun path(genesis: String, target: String): String {
        if (!MobileManagerCoding.hash(genesis) || !MobileManagerHandoff.validID(target) || target == "." || target == "..")
            throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        return "/api/remote/v1/logs/$genesis/manager-handoffs/$target"
    }

    private fun code(reply: JSONObject) = reply.optJSONObject("error")?.opt("code")

    /** [target]'s latest handoff, or null when Station holds none. */
    suspend fun read(genesis: String, target: String): MobileManagerHandoff? {
        val (status, reply) = send("GET", path(genesis, target), null)
        if (status == 404 && code(reply) == "manager_handoff_not_found") return null
        if (status != 200) throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE)
        return MobileManagerHandoff.parse(reply).also {
            if (it.target != target || it.context.genesis != genesis) throw MobileManagerCoding.invalid()
        }
    }

    /** Stores [handoff]; false when Station already holds one from a newer head. */
    suspend fun publish(handoff: MobileManagerHandoff): Boolean {
        val (status, reply) = send("PUT", path(handoff.context.genesis, handoff.target), JSONObject(handoff.text))
        if (status == 409 && code(reply) == "manager_handoff_superseded") return false
        if (status == 409) throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
        if (status != 200) throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE)
        if (MobileManagerHandoff.parse(reply) != handoff) throw MobileManagerCoding.invalid()
        return true
    }
}

/** How a manager's handoff to another stands after this phone looked. */
internal enum class MobileHandoffOutcome {
    /** Sealed and stored now. */
    SENT,
    /** Station already holds one, which this phone leaves alone. */
    PRESENT,
    /** This phone doesn't hold every current account key. */
    NO_KEYS,
}

/** The marker this phone last sealed each target's handoff under, kept in the protected checkpoint for one list. */
internal object MobileHandoffMarkers {
    const val KEY = "manager_handoffs"

    /**
     * What a handoff from this phone carries apart from its custody copies: the account keys, which a new `k_backup`
     * changes, and its credential keys by their digest.
     */
    fun of(backupHash: String?, credentials: MobileCredentialKeySet? = null): String {
        val keys = backupHash ?: "none"
        return credentials?.let { keys + "+" + it.digest } ?: keys
    }

    fun sealed(state: JSONObject, genesis: String, target: String): String? =
        state.optJSONObject(KEY)?.takeIf { it.opt("genesis") == genesis }?.optJSONObject("markers")?.opt(target) as? String

    fun record(state: JSONObject, genesis: String, target: String, marker: String) {
        val saved = state.optJSONObject(KEY)?.takeIf { it.opt("genesis") == genesis }
            ?: JSONObject().put("genesis", genesis).put("markers", JSONObject())
        saved.getJSONObject("markers").put(target, marker)
        state.put(KEY, saved)
    }
}

/**
 * A manager phone's sealed handoffs (native-remote's RemotePhoneManagerHandoffs). Each other current manager gets one
 * when Station holds none, or holds this phone's under another [marker]. Another manager's is left alone, since it may
 * carry custody copies this phone doesn't hold; only a phone that signed the account's credentials seals over it, once
 * per [marker], because it may hold keys the target can get from no one else. [contents] reads the keys once, or null
 * when it doesn't hold every current key, and [handover] this phone's custody copies; both are cleared afterwards.
 * [credentials] are this phone's credential keys ([MobileCredentialCustodian.handing]), which [marker] covers; null
 * hands none.
 */
internal class MobileManagerHandoffs(private val station: MobileManagerHandoffStation, private val list: MobileHandoffList,
    private val signer: String, private val marker: String,
    private val contents: suspend () -> List<AccountKey>?, private val sign: (ByteArray) -> ByteArray,
    private val sealed: (String) -> String?, private val record: (String, String) -> Unit,
    private val handover: suspend () -> MobileCustodyHanding? = { null },
    private val credentials: MobileCredentialHanding? = null,
    private val hpke: (ByteArray, ByteArray, ByteArray, ByteArray) -> Pair<ByteArray, ByteArray> = ::sealManagerHandoff,
    private val host: (String) -> String = MobileCustodyBridge::host,
    private val core: MobileCredentialCore = MobileCredentialCore()) {
    suspend fun handOff(targets: List<String>, check: () -> Unit): Map<String, MobileHandoffOutcome> {
        val outcomes = linkedMapOf<String, MobileHandoffOutcome>()
        var held: List<AccountKey>? = null
        var custody: MobileCustodyHanding? = null
        try {
            for (target in targets.distinct()) {
                if (target == signer || !list.isManager(target)) continue
                check()
                val present = station.read(list.list.genesis, target)
                if (present != null && ((present.signer != signer && credentials?.own != true) || sealed(target) == marker)) {
                    outcomes[target] = MobileHandoffOutcome.PRESENT
                    continue
                }
                check()
                val keys = held ?: (contents() ?: run {
                    outcomes[target] = MobileHandoffOutcome.NO_KEYS
                    return outcomes
                }).also {
                    held = it
                    // Read once for every target at this head.
                    custody = handover()
                }
                check()
                val bridges = custody?.bridges(target)?.bridges.orEmpty()
                val fitted = MobileManagerHandoff.fit(bridges, keys, credentials?.keys, host = host)
                val handoff = MobileManagerHandoff.seal(list, signer, target, keys, sign, fitted.bridges, credentials?.keys, core, hpke)
                check()
                val stored = try { station.publish(handoff) } catch (failure: MobileManagerRequestFailure) {
                    if (failure.reason != MobileManagerRequestFailure.CHANGED) throw failure
                    false
                }
                if (!stored) {
                    // Another manager handed off first at a newer head; with none there, the list moved.
                    station.read(list.list.genesis, target) ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
                    outcomes[target] = MobileHandoffOutcome.PRESENT
                    continue
                }
                record(target, marker)
                outcomes[target] = MobileHandoffOutcome.SENT
            }
            return outcomes
        } finally {
            held?.forEach { it.k.fill(0) }
            custody?.wipe()
        }
    }
}
