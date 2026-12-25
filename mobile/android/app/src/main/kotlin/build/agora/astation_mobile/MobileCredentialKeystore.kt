package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.CredKey
import uniffi.atem_client_ffi.CredScope

internal class MobileCredentialKey(val kid: String, val key: ByteArray) {
    val cred: CredKey get() = CredKey(kid, key)
}

/** A scope this manager holds the key of. [kind] is `global`, `host`, `project` or `repo`. */
internal class MobileCredentialScopeRecord(val kind: String, val id: String?, val key: MobileCredentialKey) {
    constructor(scope: CredScope, key: MobileCredentialKey) : this(MobileCredentialScope.kindName(scope), scope.id, key)

    val scope: CredScope? get() = MobileCredentialScope.of(kind, id)
}

/** `(counter, statement hash)` of the newest statement signed or verified. */
internal data class MobileCredentialFloorRecord(val counter: ULong, val hash: String)

/** A grant this manager sent. [type] is `index` or `scope`; [scope] is the `scope_hmac` of a scope grant. */
internal class MobileCredentialIssuedGrant(val device: String, val devicePub: ByteArray, val type: String, val scope: String?,
    val kid: String, val dirCounter: ULong)

/** A commit signed but not yet seen on the Station: a retry resends exactly [body]. */
internal class MobileCredentialPendingCommit(val base: String?, val body: ByteArray, val directory: MobileCredentialFloorRecord,
    val manifests: Map<String, MobileCredentialFloorRecord>, val index: MobileCredentialKey,
    val scopes: Map<String, MobileCredentialScopeRecord>, val grants: List<MobileCredentialIssuedGrant>)

/**
 * The custodian's keystore for one account and genesis: its keys, its own durable floor, the kids it used, and the
 * exact bytes of an unconfirmed commit. [scopes] and [manifests] are keyed by `scope_hmac`; [scopes] holds the
 * scopes the committed directory pins.
 */
internal data class MobileCredentialKeystore(val account: String, val genesis: String, val signer: String,
    val format: Int = FORMAT, val index: MobileCredentialKey? = null,
    val scopes: Map<String, MobileCredentialScopeRecord> = emptyMap(), val usedKids: List<String> = emptyList(),
    val directory: MobileCredentialFloorRecord? = null, val manifests: Map<String, MobileCredentialFloorRecord> = emptyMap(),
    val grants: List<MobileCredentialIssuedGrant> = emptyList(), val pending: MobileCredentialPendingCommit? = null) {

    fun checked(account: String, genesis: String, signer: String): MobileCredentialKeystore {
        if (format != FORMAT || this.account != account || this.genesis != genesis || this.signer != signer ||
            directory?.let { MobileManagerCoding.hash(it.hash) } == false || index?.let(::validKey) == false ||
            !scopes.values.all { validKey(it.key) && it.scope != null } || !scopes.keys.all(MobileManagerCoding::hash))
            throw MobileCredentialFailure(MobileCredentialFailure.KEYSTORE_UNREADABLE)
        return this
    }

    /** The keystore once the Station holds the pending commit. */
    fun applyPending(): MobileCredentialKeystore {
        val pending = pending ?: return this
        val replaced = pending.grants.map(::slot).toSet()
        // Grants at a superseded kid are gone from the Station too.
        val kept = grants.filter { grant ->
            val current = if (grant.scope != null) pending.scopes[grant.scope]?.key?.kid else pending.index.kid
            slot(grant) !in replaced && grant.kid == current
        }
        return copy(index = pending.index, scopes = pending.scopes, directory = pending.directory,
            manifests = manifests + pending.manifests, grants = kept + pending.grants, pending = null)
    }

    fun record(issued: List<MobileCredentialIssuedGrant>): MobileCredentialKeystore {
        val replaced = issued.map(::slot).toSet()
        return copy(grants = grants.filter { slot(it) !in replaced } + issued)
    }

    /** Whether [device] at [devicePub] holds a grant at [kid] for [scope] (null: the index). */
    fun granted(device: String, devicePub: ByteArray, scope: String?, kid: String): Boolean =
        grants.any { it.device == device && it.devicePub.contentEquals(devicePub) && it.scope == scope && it.kid == kid }

    fun encode(): ByteArray {
        val out = JSONObject().put("format", format).put("account", account).put("genesis", genesis).put("signer", signer)
            .put("index", index?.let { write(it) }).put("scopes", writeScopes(scopes)).put("usedKids", JSONArray(usedKids))
            .put("directory", directory?.let { write(it) }).put("manifests", writeFloors(manifests)).put("grants", writeGrants(grants))
        pending?.let {
            out.put("pending", JSONObject().put("base", it.base).put("body", MobileCredentialWire.text(it.body))
                .put("directory", write(it.directory)).put("manifests", writeFloors(it.manifests)).put("index", write(it.index))
                .put("scopes", writeScopes(it.scopes)).put("grants", writeGrants(it.grants)))
        }
        return out.toString().toByteArray(Charsets.UTF_8)
    }

    companion object {
        const val FORMAT = 2

        fun validKey(key: MobileCredentialKey) = key.key.size == 32 && validKid(key.kid)

        fun validKid(kid: String) = kid.length == 8 && kid.all { it in '0'..'9' || it in 'a'..'f' }

        /** Null for bytes that aren't a keystore. */
        fun decode(data: ByteArray): MobileCredentialKeystore? = try {
            val json = JSONObject(MobileTokenValidator.utf8(data))
            MobileCredentialKeystore(json.get("account") as String, json.get("genesis") as String, json.get("signer") as String,
                json.get("format") as Int, json.optJSONObject("index")?.let { readKey(it) }, readScopes(json.getJSONObject("scopes")),
                json.getJSONArray("usedKids").let { kids -> (0 until kids.length()).map { kids.get(it) as String } },
                json.optJSONObject("directory")?.let { readFloor(it) }, readFloors(json.getJSONObject("manifests")),
                readGrants(json.getJSONArray("grants")), json.optJSONObject("pending")?.let { pending ->
                    MobileCredentialPendingCommit(pending.opt("base") as String?, bytes(pending.get("body")),
                        readFloor(pending.getJSONObject("directory")), readFloors(pending.getJSONObject("manifests")),
                        readKey(pending.getJSONObject("index")), readScopes(pending.getJSONObject("scopes")),
                        readGrants(pending.getJSONArray("grants")))
                })
        } catch (_: Exception) { null }

        private fun slot(grant: MobileCredentialIssuedGrant) =
            listOf(grant.device, MobileManagerCoding.hex(grant.devicePub), grant.scope, grant.kid)

        private fun number(counter: ULong): Long {
            require(counter <= Long.MAX_VALUE.toULong())
            return counter.toLong()
        }

        private fun write(key: MobileCredentialKey) = JSONObject().put("kid", key.kid).put("key", MobileCredentialWire.text(key.key))

        private fun write(floor: MobileCredentialFloorRecord) = JSONObject().put("counter", number(floor.counter)).put("hash", floor.hash)

        private fun writeScopes(scopes: Map<String, MobileCredentialScopeRecord>) = JSONObject().also { out ->
            for ((scope, record) in scopes) out.put(scope, JSONObject().put("kind", record.kind).put("id", record.id).put("key", write(record.key)))
        }

        private fun writeFloors(floors: Map<String, MobileCredentialFloorRecord>) = JSONObject().also { out ->
            for ((scope, floor) in floors) out.put(scope, write(floor))
        }

        private fun writeGrants(grants: List<MobileCredentialIssuedGrant>) = JSONArray().also { out ->
            for (grant in grants) out.put(JSONObject().put("device", grant.device).put("devicePub", MobileCredentialWire.text(grant.devicePub))
                .put("type", grant.type).put("scope", grant.scope).put("kid", grant.kid).put("dirCounter", number(grant.dirCounter)))
        }

        private fun bytes(value: Any?): ByteArray = requireNotNull(MobileCredentialWire.base64(value))

        private fun counter(value: Any?): ULong = requireNotNull(MobileCredentialWire.counter(value))

        private fun readKey(json: JSONObject) = MobileCredentialKey(json.get("kid") as String, bytes(json.get("key")))

        private fun readFloor(json: JSONObject) = MobileCredentialFloorRecord(counter(json.get("counter")), json.get("hash") as String)

        private fun readScopes(json: JSONObject): Map<String, MobileCredentialScopeRecord> = MobileCredentialWire.names(json).associateWith {
            val record = json.getJSONObject(it)
            MobileCredentialScopeRecord(record.get("kind") as String, record.opt("id") as String?, readKey(record.getJSONObject("key")))
        }

        private fun readFloors(json: JSONObject): Map<String, MobileCredentialFloorRecord> =
            MobileCredentialWire.names(json).associateWith { readFloor(json.getJSONObject(it)) }

        private fun readGrants(json: JSONArray): List<MobileCredentialIssuedGrant> = (0 until json.length()).map { index ->
            val grant = json.getJSONObject(index)
            MobileCredentialIssuedGrant(grant.get("device") as String, bytes(grant.get("devicePub")), grant.get("type") as String,
                grant.opt("scope") as String?, grant.get("kid") as String, counter(grant.get("dirCounter")))
        }
    }
}

/** Where a custodian keeps its keystore (per account and genesis). */
internal interface MobileCredentialKeystoreStorage {
    fun read(): ByteArray?
    fun write(data: ByteArray)
}

/**
 * Why a credentials operation stopped. [detail] is the core's or the Station's words; [floor] is the directory this
 * phone already saw (`withheld`); [signer] is who signed the directory this phone holds no keys of (`takeover_required`).
 */
internal class MobileCredentialFailure(val reason: String, val detail: String = "", val floor: ULong? = null,
    val signer: String? = null) : Exception("Credentials: $reason" + if (detail.isEmpty()) "" else " ($detail)") {
    companion object {
        /** This phone's credential keys are unreadable. They were kept; nothing was changed. */
        const val KEYSTORE_UNREADABLE = "keystore_unreadable"
        /** This phone can't sign Atem credentials. */
        const val NOT_MANAGER = "not_manager"
        /** The Station holds no credentials, but this phone already saw a directory. Nothing was changed. */
        const val WITHHELD = "withheld"
        /** The Station's credentials are older than this phone's record. Nothing was changed. */
        const val STALE = "stale"
        /** The Station's credentials didn't verify. Nothing was trusted or changed. */
        const val INVALID_STATION = "invalid_station"
        /** Another manager, or an earlier setup of this phone, wrote this account's credentials. */
        const val TAKEOVER_REQUIRED = "takeover_required"
        /** A local project (no Git remote) has no credential scope. */
        const val LOCAL_PROJECT = "local_project"
        const val INVALID_PROJECT = "invalid_project"
        const val INVALID_NAME = "invalid_name"
        const val INVALID_VALUE = "invalid_value"
        const val INVALID_URL = "invalid_url"
        /** That credential no longer exists. */
        const val NOT_FOUND = "not_found"
        /** That scope no longer exists. */
        const val NO_SCOPE = "no_scope"
        /** Authentication was cancelled. Nothing was changed. */
        const val CANCELLED = "cancelled"
        /** The Station's credentials kept changing while saving. */
        const val STATION_KEPT_CHANGING = "station_kept_changing"
        /** [detail] says what was refused. */
        const val REFUSED = "refused"
    }
}
