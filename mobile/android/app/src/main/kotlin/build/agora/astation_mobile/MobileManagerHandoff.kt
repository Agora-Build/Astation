package build.agora.astation_mobile

import com.google.crypto.tink.hybrid.internal.sealManagerHandoff
import com.google.crypto.tink.subtle.Base64
import java.nio.ByteBuffer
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

/** A signed `atem-account-state-v1`: the statement and its 64-byte low-S P-256 signature. */
internal class MobileSignedState(val statement: ByteArray, val signature: ByteArray) {
    fun json(): Map<String, Any?> = mapOf("statement" to MobileManagerCoding.text(statement), "signature" to MobileManagerCoding.text(signature))

    override fun equals(other: Any?) = other is MobileSignedState && other.statement.contentEquals(statement) &&
        other.signature.contentEquals(signature)
    override fun hashCode() = statement.contentHashCode() * 31 + signature.contentHashCode()

    companion object {
        fun parse(value: JSONObject): MobileSignedState {
            if (MobileManagerCoding.keys(value) != setOf("statement", "signature")) throw MobileManagerCoding.invalid()
            return MobileSignedState(MobileManagerHandoff.bytes(MobileManagerCoding.string(value, "statement"), 8192),
                MobileManagerCoding.bytes(MobileManagerCoding.string(value, "signature"), 64) ?: throw MobileManagerCoding.invalid())
        }

        /** A home phone's saved account state ([MobileAccountEncryption.Policy.signed]), whose fields are standard base64. */
        fun policy(signed: String): MobileSignedState {
            val value = JSONObject(signed)
            if (MobileManagerCoding.keys(value) != setOf("statement", "signature")) throw MobileManagerCoding.invalid()
            fun field(name: String) = try { Base64.decode(MobileManagerCoding.string(value, name), Base64.NO_WRAP) }
                catch (_: IllegalArgumentException) { throw MobileManagerCoding.invalid() }
            return MobileSignedState(field("statement"), field("signature")).also {
                if (it.statement.size !in 1..8192 || it.signature.size != 64) throw MobileManagerCoding.invalid()
            }
        }
    }
}

/** What a promoted manager may do with its opened handoff at the current list head. */
internal sealed class MobileManagerReadiness {
    /** [key] is null only for an account without a `k_backup`, whose mode is `off`. */
    class Ready(val mode: String, val key: AccountKey?) : MobileManagerReadiness()
    /** Neither this device's own signed state nor a handed `enabling` or `on` state that verified at opening. */
    object WaitingForEncryption : MobileManagerReadiness()
    /** A newer `k_backup` kid this device doesn't hold, or it no longer manages under its own keys. */
    object Stale : MobileManagerReadiness()

    companion object {
        /**
         * A promoted or restored device's readiness from everything it holds: ready from any, else waiting for encryption
         * with current keys, else stale. Null when it holds nothing.
         */
        fun best(candidates: List<MobileManagerReadiness?>): MobileManagerReadiness? {
            val held = candidates.filterNotNull()
            return held.firstOrNull { it is Ready } ?: held.firstOrNull { it === WaitingForEncryption } ?: held.firstOrNull()
        }
    }
}

/** The Flutter snapshot's `managerSetup`, for a device holding `manage` it got after joining. */
internal enum class MobileManagerActivation(val wire: String?) {
    NOT_MANAGER(null), WAITING_FOR_HANDOFF("waitingForHandoff"), WAITING_FOR_ENCRYPTION("waitingForEncryption"),
    STALE_HANDOFF("staleHandoff"), READY("ready");

    companion object {
        fun of(readiness: MobileManagerReadiness) = when (readiness) {
            is MobileManagerReadiness.Ready -> READY
            MobileManagerReadiness.WaitingForEncryption -> WAITING_FOR_ENCRYPTION
            MobileManagerReadiness.Stale -> STALE_HANDOFF
        }
    }
}

/**
 * A current manager seals the account keys and its signed account state to another manager's enrolled X25519 key
 * (designs/protocol/mobile-device-enrollment.md, "Activating a promoted manager"), ported from native-remote's
 * RemoteManagerHandoff, with the signer's custody copies (the bridge, [MobileCustodyBridge]).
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
     * bridge's host strictly.
     */
    fun open(list: MobileHandoffList, self: MobileManagerSelf, decrypt: (ByteArray, ByteArray, ByteArray, ByteArray) -> ByteArray,
        host: (String) -> String = MobileCustodyBridge::host): MobileManagerAuthority {
        verify(list)
        if (context.target != self.device || !self.listed(list.list)) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        val plaintext = decrypt(MobileManagerCoding.bytes(enc, 32) ?: throw MobileManagerCoding.invalid(), ciphertextBytes(),
            info(context), aad(context))
        try {
            if (plaintext.size > MAXIMUM_PAYLOAD_BYTES) throw MobileManagerCoding.invalid()
            val payload = JSONObject(MobileTokenValidator.utf8(plaintext))
            val keys = MobileManagerCoding.keys(payload)
            if (keys != setOf("keys", "custody") && keys != setOf("keys", "custody", "state")) throw MobileManagerCoding.invalid()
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
            val state = if ("state" in keys) MobileSignedState.parse(payload.get("state") as? JSONObject ?: throw MobileManagerCoding.invalid())
                else null
            return MobileManagerAuthority(this, parsed, state, bridges, MobileManagerAuthority.handedMode(state, context.signer, list))
        } finally { plaintext.fill(0) }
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
        const val MAXIMUM_PAYLOAD_BYTES = 163_840
        const val MAXIMUM_BYTES = 229_376
        private const val STATE_LABEL = "atem-account-state-v1"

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
         * Seals [keys], [state] and [custody] (already checked for [target] and [fit]) to [target] at [list]'s head,
         * signed by [signer] through [sign]; checked like a received one before it is returned.
         */
        fun seal(list: MobileHandoffList, signer: String, target: String, keys: List<AccountKey>, state: MobileSignedState?,
            sign: (ByteArray) -> ByteArray, custody: List<MobileCustodyBridge> = emptyList(),
            hpke: (ByteArray, ByteArray, ByteArray, ByteArray) -> Pair<ByteArray, ByteArray> = ::sealManagerHandoff): MobileManagerHandoff {
            val recipient = list.list.member(target)?.encKey
            if (signer == target || !list.isManager(signer) || !list.isManager(target) || recipient == null ||
                recipient.alg != KeyAlg.X25519 || list.list.frozen) throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
            checkKeys(keys)
            if (custody.size > MAXIMUM_HOSTS) throw MobileManagerCoding.invalid()
            val context = Context(list.list.account, list.list.genesis, signer, target, list.seq, list.list.head)
            val plaintext = payload(keys, state, custody)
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
         * What of [custody] a handoff with [keys] and [state] can carry, in order: a bridge [checkCustody] would refuse,
         * or one that would take the sealed part past [maximum], is left out with its code.
         */
        fun fit(custody: List<MobileCustodyBridge>, keys: List<AccountKey>, state: MobileSignedState?,
            maximum: Int = MAXIMUM_PAYLOAD_BYTES, host: (String) -> String = MobileCustodyBridge::host): MobileCustodyBridging {
            var size = payload(keys, state, emptyList()).also { it.fill(0) }.size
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

        /** The sealed part's bytes. The caller clears them. */
        private fun payload(keys: List<AccountKey>, state: MobileSignedState?, custody: List<MobileCustodyBridge>): ByteArray {
            val payload = linkedMapOf<String, Any?>("keys" to keys.map { mapOf("kid" to it.kid, "k" to MobileManagerCoding.text(it.k)) },
                "custody" to custody.map { it.json() })
            state?.let { payload["state"] = it.json() }
            return MobileManagerCoding.utf8(MobileManagerCoding.jcs(payload))
        }

        /** Whether [input] is a handoff signing input, so a handoff signer can refuse anything else. */
        fun isSigningInput(input: ByteArray): Boolean {
            val prefix = MobileManagerCoding.prefix(LABEL)
            return input.size in prefix.size + 1..262_144 && input.copyOf(prefix.size).contentEquals(prefix)
        }

        /**
         * Copies of every key of the newest `k_backup` ([kids], its first kid first) found in [held], or null when one is
         * missing. The caller clears both.
         */
        fun currentKeys(kids: List<String>, held: List<AccountKey>): List<AccountKey>? =
            kids.map { kid -> AccountKey(kid, (held.firstOrNull { it.kid == kid } ?: return null).k.copyOf()) }

        /** The kid [key] stands for: the first 4 bytes of its SHA-256, in hex. */
        fun kid(key: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(key).copyOf(4).joinToString("") {
            "%02x".format(it.toInt() and 255)
        }

        /** At most 32 distinct keys of 32 bytes. An account without a `k_backup` has none to hand off. */
        fun checkKeys(keys: List<AccountKey>) {
            if (keys.size > 32 || keys.map { it.kid }.distinct().size != keys.size ||
                !keys.all { validID(it.kid) && it.k.size == 32 }) throw MobileManagerCoding.invalid()
        }

        fun stateStatement(account: String, mode: String, kid: String, epoch: Long): ByteArray =
            MobileManagerCoding.enc(listOf(MobileManagerCoding.utf8(STATE_LABEL), MobileManagerCoding.utf8(account), number(1),
                MobileManagerCoding.utf8(mode), MobileManagerCoding.utf8(kid), number(epoch)))

        /** The mode a signed state names for [account] and [kid], or null unless it is a valid `enabling` or `on`. */
        fun stateMode(statement: ByteArray, account: String, kid: String): String? {
            if (statement.size > 8192) return null
            val buffer = ByteBuffer.wrap(statement)
            val fields = mutableListOf<ByteArray>()
            while (buffer.hasRemaining()) {
                if (fields.size == 6 || buffer.remaining() < 4) return null
                val size = buffer.int
                if (size < 0 || size > buffer.remaining()) return null
                fields += ByteArray(size).also(buffer::get)
            }
            fun text(index: Int) = fields[index].takeIf { it.size in 1..256 }?.let { runCatching { MobileTokenValidator.utf8(it) }.getOrNull() }
            if (fields.size != 6 || text(0) != STATE_LABEL || text(1) != account || fields[2].size != 8 ||
                ByteBuffer.wrap(fields[2]).long != 1L || text(4) != kid || fields[5].size != 8) return null
            return text(3)?.takeIf { it == "enabling" || it == "on" }
        }

        private fun number(value: Long) = ByteBuffer.allocate(8).putLong(value).array()

        private fun info(context: Context) = MobileManagerCoding.enc(listOf(HPKE_LABEL, context.account, context.genesis,
            context.signer, context.target).map(MobileManagerCoding::utf8))

        private fun aad(context: Context) = MobileManagerCoding.utf8(MobileManagerCoding.jcs(context.json()))

        fun signingInput(context: Context, enc: String, ciphertext: String): ByteArray = MobileManagerCoding.enc(listOf(
            MobileManagerCoding.utf8(LABEL), aad(context), MobileManagerCoding.utf8(enc), MobileManagerCoding.utf8(ciphertext)))
    }
}

/**
 * Kept only in the promoted device's protected checkpoint. [custody] holds the bridge until this device's custodian
 * takes it ([withoutCustody]). [opened] is what [state] vouched for when this device opened [handoff], its signer then a
 * current manager; null when it didn't verify, and such a state is never used.
 */
internal class MobileManagerAuthority(val handoff: MobileManagerHandoff, val keys: List<AccountKey>, val state: MobileSignedState?,
    val custody: List<MobileCustodyBridge> = emptyList(), val opened: Opened? = null) {
    data class Opened(val mode: String, val kid: String) {
        fun json(): Map<String, Any?> = mapOf("mode" to mode, "kid" to kid)
    }

    fun json(): JSONObject = JSONObject(MobileManagerCoding.jcs(mapOf("handoff" to handoff.json(),
        "keys" to keys.map { mapOf("kid" to it.kid, "k" to MobileManagerCoding.text(it.k)) }, "state" to state?.json(),
        "custody" to custody.map { it.json() }, "opened" to opened?.json())))

    fun withoutCustody() = MobileManagerAuthority(handoff, keys, state, opened = opened)

    /**
     * Atem's interim rule (Atem #120), once opened. The handoff was verified then, so it doesn't depend on its signer
     * staying a manager: this device must still manage under its own keys, and hold a key for every kid of the newest
     * `k_backup`, each the first 4 bytes of its key's SHA-256. With no `k_backup` the mode is `off`. Otherwise it is this
     * device's [own] signed mode for the first kid, or else the handed one from opening, while the state still verifies
     * or its signer no longer manages.
     */
    fun readiness(list: MobileHandoffList, self: MobileManagerSelf, own: String? = null): MobileManagerReadiness {
        try { handoff.verifyAnchor(list) } catch (_: Exception) { return MobileManagerReadiness.Stale }
        if (handoff.target != self.device || !list.isManager(self.device) || !self.listed(list.list)) return MobileManagerReadiness.Stale
        val kids = list.backupKids ?: return MobileManagerReadiness.Ready("off", null)
        val kid = kids.firstOrNull() ?: return MobileManagerReadiness.Stale
        if (!kids.all { held -> keys.any { it.kid == held && MobileManagerHandoff.kid(it.k) == held } }) return MobileManagerReadiness.Stale
        val mode = own ?: opened?.takeIf {
            it.kid == kid && (!list.isManager(handoff.signer) || handedMode(state, handoff.signer, list) == it)
        }?.mode
        return mode?.let { MobileManagerReadiness.Ready(it, AccountKey(kid, key(kid))) } ?: MobileManagerReadiness.WaitingForEncryption
    }

    /** A copy of the handed key [kid]. The caller clears it. */
    fun key(kid: String): ByteArray = requireNotNull(keys.firstOrNull { it.kid == kid }).k.copyOf()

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

        fun saved(state: JSONObject): MobileManagerAuthority? = state.optJSONObject(KEY)?.let(::parse)

        /**
         * What [state] vouches for under [signer]'s `auth_key` on [list]: this account and the newest `k_backup`'s first
         * kid, in `enabling` or `on`.
         */
        fun handedMode(state: MobileSignedState?, signer: String, list: MobileHandoffList): Opened? {
            val kid = list.backupKids?.firstOrNull() ?: return null
            val member = list.list.member(signer) ?: return null
            if (state == null || runCatching {
                    MobileManagerRequest.verify(member.authKey, MobileManagerCoding.text(state.signature), state.statement)
                }.isFailure) return null
            return MobileManagerHandoff.stateMode(state.statement, list.list.account, kid)?.let { Opened(it, kid) }
        }

        /** What a copy the Station keeps vouches for: [handedMode], while [signer] is a current manager. */
        fun stationMode(state: MobileSignedState?, signer: String, list: MobileHandoffList): Opened? =
            if (list.isManager(signer)) handedMode(state, signer, list) else null

        fun parse(value: JSONObject): MobileManagerAuthority {
            if (MobileManagerCoding.keys(value) - "state" - "opened" != setOf("handoff", "keys", "custody")) throw MobileManagerCoding.invalid()
            val rows = value.getJSONArray("keys")
            val keys = (0 until rows.length()).map { index ->
                val row = rows.getJSONObject(index)
                AccountKey(MobileManagerCoding.string(row, "kid"),
                    MobileManagerCoding.bytes(MobileManagerCoding.string(row, "k"), 32) ?: throw MobileManagerCoding.invalid())
            }
            MobileManagerHandoff.checkKeys(keys)
            val state = if (value.isNull("state")) null else MobileSignedState.parse(value.getJSONObject("state"))
            val custody = value.getJSONArray("custody").let { rows -> (0 until rows.length()).map { MobileCustodyBridge.parse(rows.getJSONObject(it)) } }
            if (custody.size > MobileManagerHandoff.MAXIMUM_HOSTS) throw MobileManagerCoding.invalid()
            val opened = if (value.isNull("opened")) null else value.getJSONObject("opened").let { row ->
                if (MobileManagerCoding.keys(row) != setOf("mode", "kid")) throw MobileManagerCoding.invalid()
                Opened(MobileManagerCoding.string(row, "mode"), MobileManagerCoding.string(row, "kid")).also {
                    if (it.mode !in setOf("enabling", "on") || !MobileManagerHandoff.validID(it.kid)) throw MobileManagerCoding.invalid()
                }
            }
            return MobileManagerAuthority(MobileManagerHandoff.parse(value.getJSONObject("handoff")), keys, state, custody, opened)
        }
    }
}

/**
 * Kept only in the protected checkpoint of a device restored from the Recovery Kit, which may be the account's only
 * manager (native-remote's RemoteKitManagerAuthority): the current account keys its Kit opened, and the signed state of
 * another current manager the Station kept when it last checked, with that manager's ID.
 */
internal class MobileKitAuthority(val keys: List<AccountKey>, val signer: String?, val state: MobileSignedState?) {
    fun json(): JSONObject = JSONObject(MobileManagerCoding.jcs(mapOf(
        "keys" to keys.map { mapOf("kid" to it.kid, "k" to MobileManagerCoding.text(it.k)) }, "signer" to signer,
        "state" to state?.json())))

    /**
     * Atem's interim rule (Atem #120) for keys the Kit opened. This device must manage under its own keys and hold a key
     * for every kid of the newest `k_backup`, each the first 4 bytes of its key's SHA-256. With no `k_backup` the mode
     * is `off`. Otherwise it is this device's [own] signed mode for the first kid, or else the Station's copy while its
     * signer is a current manager whose `auth_key` signed it. Nothing else counts.
     */
    fun readiness(list: MobileHandoffList, self: MobileManagerSelf, own: String? = null): MobileManagerReadiness {
        if (list.list.frozen || !list.isManager(self.device) || !self.listed(list.list)) return MobileManagerReadiness.Stale
        val kids = list.backupKids ?: return MobileManagerReadiness.Ready("off", null)
        val kid = kids.firstOrNull() ?: return MobileManagerReadiness.Stale
        if (!kids.all { held -> keys.any { it.kid == held && MobileManagerHandoff.kid(it.k) == held } }) return MobileManagerReadiness.Stale
        val mode = own ?: signer?.takeIf { it != self.device }?.let { MobileManagerAuthority.stationMode(state, it, list) }?.mode
        return mode?.let { MobileManagerReadiness.Ready(it, AccountKey(kid, key(kid))) } ?: MobileManagerReadiness.WaitingForEncryption
    }

    /** A copy of the key [kid]. The caller clears it. */
    fun key(kid: String): ByteArray = requireNotNull(keys.firstOrNull { it.kid == kid }).k.copyOf()

    fun clear() = keys.forEach { it.k.fill(0) }

    companion object {
        const val KEY = "manager_kit"

        fun saved(state: JSONObject): MobileKitAuthority? = state.optJSONObject(KEY)?.let(::parse)

        fun parse(value: JSONObject): MobileKitAuthority {
            if (MobileManagerCoding.keys(value) - "signer" - "state" != setOf("keys")) throw MobileManagerCoding.invalid()
            val rows = value.getJSONArray("keys")
            val keys = (0 until rows.length()).map { index ->
                val row = rows.getJSONObject(index)
                AccountKey(MobileManagerCoding.string(row, "kid"),
                    MobileManagerCoding.bytes(MobileManagerCoding.string(row, "k"), 32) ?: throw MobileManagerCoding.invalid())
            }
            MobileManagerHandoff.checkKeys(keys)
            val signer = if (value.isNull("signer")) null else MobileManagerCoding.string(value, "signer").also {
                if (!MobileManagerHandoff.validID(it)) throw MobileManagerCoding.invalid()
            }
            val state = if (value.isNull("state")) null else MobileSignedState.parse(value.getJSONObject("state"))
            if ((signer == null) != (state == null)) throw MobileManagerCoding.invalid()
            return MobileKitAuthority(keys, signer, state)
        }

        /** The copy among [copies] (by signer) this device would use on [list]: an On state before an Enabling one. */
        fun choose(copies: Map<String, MobileSignedState>, list: MobileHandoffList,
            self: MobileManagerSelf): Pair<String, MobileSignedState>? {
            val usable = copies.toSortedMap().mapNotNull { (signer, state) ->
                if (signer == self.device) null
                else MobileManagerAuthority.stationMode(state, signer, list)?.let { Triple(signer, state, it.mode) }
            }
            return (usable.firstOrNull { it.third == "on" } ?: usable.firstOrNull())?.let { it.first to it.second }
        }

        /**
         * The copy [choose] picks among the other current managers' copies [copy] reads. A copy that can't be read
         * doesn't keep another that verifies from counting. With none verified, the first failed read is thrown, so the
         * phone can retry rather than wait for encryption.
         */
        suspend fun read(list: MobileHandoffList, self: MobileManagerSelf,
            copy: suspend (String) -> MobileSignedState?): Pair<String, MobileSignedState>? {
            val copies = linkedMapOf<String, MobileSignedState>()
            var failure: Exception? = null
            for (signer in list.otherManagers(self.device)) {
                try { copy(signer)?.let { copies[signer] = it } }
                catch (cancelled: CancellationException) { throw cancelled }
                catch (error: Exception) { failure = failure ?: error }
            }
            return choose(copies, list, self) ?: failure?.let { throw it }
        }

        /**
         * A restored phone's Kit reads (its keys and the Station's copies) come before its handoff, which can still make
         * it ready, so a failure is kept for [settle]. Cancellation and a changed context end activation at once.
         */
        suspend fun readKept(read: suspend () -> MobileKitAuthority): Pair<MobileKitAuthority?, Exception?> =
            try { read() to null } catch (cancelled: CancellationException) { throw cancelled } catch (failure: Exception) {
                if (failure is MobileDeviceIdentityFailure && failure.reason == "context_changed") throw failure
                null to failure
            }

        /** What activation finds once the handoff is read: the Kit's failure is thrown only when nothing made it ready. */
        fun settle(found: MobileManagerReadiness?, failure: Exception?): MobileManagerReadiness? {
            if (failure != null && found !is MobileManagerReadiness.Ready) throw failure
            return found
        }
    }
}

/**
 * Station's copy of each native manager's latest signed account state, under
 * `/api/remote/v1/logs/{genesis}/account-states/{signer}`. Station is never trusted with it: a reader verifies it
 * against its own list ([MobileManagerAuthority.stationMode]).
 */
internal class MobileManagerStateStation(private val send: suspend (String, String, JSONObject?) -> Pair<Int, JSONObject>) {
    private fun path(genesis: String, signer: String): String {
        if (!MobileManagerCoding.hash(genesis) || !MobileManagerHandoff.validID(signer) || signer == "." || signer == "..")
            throw MobileManagerRequestFailure(MobileManagerRequestFailure.REVIEW)
        return "/api/remote/v1/logs/$genesis/account-states/$signer"
    }

    private fun code(reply: JSONObject) = reply.optJSONObject("error")?.opt("code")

    /** [signer]'s latest signed state, or null when Station keeps none. */
    suspend fun read(genesis: String, signer: String): MobileSignedState? {
        val (status, reply) = send("GET", path(genesis, signer), null)
        if (status == 404 && code(reply) == "account_state_not_found") return null
        if (status != 200) throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE)
        return MobileSignedState.parse(reply)
    }

    /** Stores this manager's own [state]; false when Station keeps a later one from it. */
    suspend fun publish(genesis: String, signer: String, state: MobileSignedState): Boolean {
        val (status, reply) = send("PUT", path(genesis, signer), JSONObject(state.json()))
        if (status == 409 && code(reply) == "account_state_superseded") return false
        if (status == 409) throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED)
        if (status != 200) throw MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE)
        if (MobileSignedState.parse(reply) != state) throw MobileManagerCoding.invalid()
        return true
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

    /** What a handoff from this phone carries: the newest `k_backup` and the mode it vouches for. */
    fun of(backupHash: String?, mode: String?) = "${backupHash ?: "none"}:${mode ?: "none"}"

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
 * carry custody copies this phone doesn't hold. [contents] reads the keys and this phone's signed state once, or null
 * when it doesn't hold every current key, and [handover] this phone's custody copies; both are cleared afterwards.
 */
internal class MobileManagerHandoffs(private val station: MobileManagerHandoffStation, private val list: MobileHandoffList,
    private val signer: String, private val marker: String,
    private val contents: suspend () -> Pair<List<AccountKey>, MobileSignedState?>?, private val sign: (ByteArray) -> ByteArray,
    private val sealed: (String) -> String?, private val record: (String, String) -> Unit,
    private val handover: suspend () -> MobileCustodyHanding? = { null },
    private val hpke: (ByteArray, ByteArray, ByteArray, ByteArray) -> Pair<ByteArray, ByteArray> = ::sealManagerHandoff,
    private val host: (String) -> String = MobileCustodyBridge::host) {
    suspend fun handOff(targets: List<String>, check: () -> Unit): Map<String, MobileHandoffOutcome> {
        val outcomes = linkedMapOf<String, MobileHandoffOutcome>()
        var held: Pair<List<AccountKey>, MobileSignedState?>? = null
        var custody: MobileCustodyHanding? = null
        try {
            for (target in targets.distinct()) {
                if (target == signer || !list.isManager(target)) continue
                check()
                val present = station.read(list.list.genesis, target)
                if (present != null && (present.signer != signer || sealed(target) == marker)) {
                    outcomes[target] = MobileHandoffOutcome.PRESENT
                    continue
                }
                check()
                val (keys, state) = held ?: (contents() ?: run {
                    outcomes[target] = MobileHandoffOutcome.NO_KEYS
                    return outcomes
                }).also {
                    held = it
                    // Read once for every target at this head.
                    custody = handover()
                }
                check()
                val bridges = custody?.bridges(target)?.bridges.orEmpty()
                val fitted = MobileManagerHandoff.fit(bridges, keys, state, host = host)
                val handoff = MobileManagerHandoff.seal(list, signer, target, keys, state, sign, fitted.bridges, hpke)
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
            held?.first?.forEach { it.k.fill(0) }
            custody?.wipe()
        }
    }
}
