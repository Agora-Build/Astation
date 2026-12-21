package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.UnlockReleaseAlarm
import uniffi.atem_client_ffi.custodyCheckBridge
import uniffi.atem_client_ffi.custodyParse

/**
 * One host's bridge in a manager handoff (e2e-encryption.md "The bridge while locked"), as native-remote's
 * RemoteCustodyBridge: the custody object the handing manager read, as the exact text the Station served it (still
 * sealed to that manager), and the 32-byte storage key it opened, base64url. Only inside a handoff's sealed part or
 * protected storage.
 */
internal class MobileCustodyBridge(val custody: String, val storageKey: String) {
    /** A copy of the key. The caller clears it. */
    fun key(): ByteArray = MobileManagerCoding.bytes(storageKey, 32) ?: throw MobileManagerCoding.invalid()

    fun json(): Map<String, Any?> = mapOf("custody" to custody, "storage_key" to storageKey)

    /** As the sealed part encodes it, escapes included. */
    fun encodedBytes() = MobileManagerCoding.utf8(MobileManagerCoding.jcs(json())).size

    /** Why a handoff can't carry it (`malformed`, `too_large`), or null. [host] reads the copy's host strictly. */
    fun problem(host: (String) -> String = ::host): String? {
        val key = MobileManagerCoding.bytes(storageKey, 32)?.also { it.fill(0) }
        if (key == null || runCatching { host(custody) }.isFailure) return "malformed"
        return if (encodedBytes() <= MAXIMUM_ENCODED_BYTES) null else "too_large"
    }

    override fun equals(other: Any?) = other is MobileCustodyBridge && other.custody == custody && other.storageKey == storageKey
    override fun hashCode() = custody.hashCode() * 31 + storageKey.hashCode()

    companion object {
        /** An honest host's copy comes to about 1 KB, under 1.4 KB with 128-byte ids; a larger one isn't handed on. */
        const val MAXIMUM_ENCODED_BYTES = 2_048

        fun of(custody: String, key: ByteArray) = MobileCustodyBridge(custody, MobileManagerCoding.text(key))

        /** The copy's host, read strictly by the core. */
        fun host(custody: String): String = custodyParse(custody).body.rotation.hostId

        /** A bridge's shape; the core judges its copy where it is used. */
        fun parse(value: JSONObject): MobileCustodyBridge {
            if (MobileManagerCoding.keys(value) != setOf("custody", "storage_key")) throw MobileManagerCoding.invalid()
            val bridge = MobileCustodyBridge(MobileManagerCoding.string(value, "custody"), MobileManagerCoding.string(value, "storage_key"))
            bridge.key().fill(0)
            if (bridge.encodedBytes() > MAXIMUM_ENCODED_BYTES) throw MobileManagerCoding.invalid()
            return bridge
        }
    }
}

/** A host whose copy wasn't handed on, or wasn't taken: the core's code, or the app's. */
internal data class MobileCustodyRefusal(val host: String, val code: String)

/** What one handoff carries for its target, and the copies left out of it. */
internal class MobileCustodyBridging(val bridges: List<MobileCustodyBridge>, val leftOut: List<MobileCustodyRefusal>)

/** Reads the handing manager's copies at a list's head through its open identity ([MobileCustody.handover]). */
internal typealias MobileCustodyHandoverReader = suspend (MembershipLog, MobileCustodyIdentity) -> MobileCustodyHanding?

/** The handing manager's copies at one head, checked for each target it hands off to. */
internal interface MobileCustodyHanding {
    fun bridges(receiver: String): MobileCustodyBridging
    /** Clears the plain storage keys, once the handoffs are sealed. */
    fun wipe()
}

/**
 * The handing manager's copies, read once ([MobileCustodian.handover]) for every target it hands off to at [log]'s head.
 * Holds plain storage keys until [wipe].
 */
internal class MobileCustodyHandover(private val custodian: MobileCustodian, private val log: MembershipLog,
    private val held: List<MobileCustodian.Held>, private val unread: List<MobileCustodyRefusal>) : MobileCustodyHanding {
    /**
     * The core's `check_bridge` for [receiver], run before sealing: a copy it refuses, or one no handoff can carry, is
     * left out with its code, never sent. The receiver's floor is its own, so it is judged again there.
     */
    override fun bridges(receiver: String): MobileCustodyBridging {
        val leftOut = unread.toMutableList()
        val now = try { custodian.now() } catch (_: Exception) {
            return MobileCustodyBridging(emptyList(), leftOut + held.map { MobileCustodyRefusal(it.body.rotation.hostId, "clock_unavailable") })
        }
        val bridges = mutableListOf<MobileCustodyBridge>()
        val hosts = mutableSetOf<String>()
        for (copy in held) {
            val host = copy.body.rotation.hostId
            val bridge = MobileCustodyBridge.of(copy.copy, copy.storageKey)
            val problem = bridge.problem()
            if (problem != null) { leftOut += MobileCustodyRefusal(host, problem); continue }
            if (!hosts.add(host)) { leftOut += MobileCustodyRefusal(host, "duplicate"); continue }
            try {
                custodyCheckBridge(log, copy.copy, custodian.device, receiver, null, now, copy.storageKey)
                bridges += bridge
            } catch (error: AtemException.Custody) { leftOut += MobileCustodyRefusal(host, error.code) }
            catch (_: Exception) { leftOut += MobileCustodyRefusal(host, "malformed") }
        }
        return MobileCustodyBridging(bridges, leftOut)
    }

    override fun wipe() = held.forEach { it.wipe() }
}

/** What a custodian took from a handoff's bridge. */
internal class MobileCustodyReceipt(val refused: List<MobileCustodyRefusal>, val alarms: List<UnlockReleaseAlarm>,
    /** The bridges that now set their host's floor: their keys go to protected storage. */
    val kept: Map<String, MobileCustodyBridge>,
    /** Every host whose floor a bridge set, with that copy. */
    val bridged: Map<String, String>) {
    /** A list behind a copy: the copies are taken again once it catches up. */
    val retake get() = refused.any { it.code == "list_behind" }
}

/**
 * The storage keys of a promoted custodian's bridged floors, by host, in the protected home checkpoint (the custody
 * store holds no plain key). Each stays while its copy is still that host's floor.
 */
internal object MobileCustodyBridgeKeys {
    const val KEY = "custody_bridges"

    /** The key kept for [host]'s bridged [copy], or null. The caller clears it. */
    fun key(state: JSONObject, host: String, copy: String): ByteArray? {
        val row = state.optJSONObject(KEY)?.optJSONObject(host) ?: return null
        val bridge = runCatching { MobileCustodyBridge.parse(row) }.getOrNull() ?: return null
        return if (bridge.custody == copy) bridge.key() else null
    }

    /** Adds [kept] and drops every key whose host's floor isn't its copy any more ([bridged]). True when [state] changed. */
    fun update(state: JSONObject, kept: Map<String, MobileCustodyBridge>, bridged: Map<String, String>): Boolean {
        val saved = state.optJSONObject(KEY) ?: JSONObject()
        val previous = saved.keys().asSequence().associateWith { host ->
            saved.optJSONObject(host)?.let { runCatching { MobileCustodyBridge.parse(it) }.getOrNull() }
        }
        val next = previous.filter { (host, bridge) -> bridge != null && bridged[host] == bridge.custody } +
            kept.filter { (host, bridge) -> bridged[host] == bridge.custody }
        if (next == previous) return false
        if (next.isEmpty()) state.remove(KEY)
        else state.put(KEY, JSONObject().apply { for ((host, bridge) in next) put(host, JSONObject(bridge!!.json())) })
        return true
    }
}
