package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredDirectory
import uniffi.atem_client_ffi.CredKey
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.MembershipLog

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

/**
 * A commit signed but not yet seen on the Station: a retry resends exactly [body]. [followed]: how many of the device
 * list's entries the credentials have followed once it is there, for one that makes up for all they missed.
 */
internal class MobileCredentialPendingCommit(val base: String?, val body: ByteArray, val directory: MobileCredentialFloorRecord,
    val manifests: Map<String, MobileCredentialFloorRecord>, val index: MobileCredentialKey,
    val scopes: Map<String, MobileCredentialScopeRecord>, val grants: List<MobileCredentialIssuedGrant>, val followed: Int? = null)

/**
 * The custodian's keystore for one account and genesis: its keys, its own durable floor, the kids it used, and the
 * exact bytes of an unconfirmed commit. [scopes] and [manifests] are keyed by `scope_hmac`; [scopes] holds the
 * scopes the committed directory pins. [behind] is set while the credentials haven't followed the device list: how many
 * entries it had before the first one signed on this phone that they missed.
 */
internal data class MobileCredentialKeystore(val account: String, val genesis: String, val signer: String,
    val format: Int = FORMAT, val index: MobileCredentialKey? = null,
    val scopes: Map<String, MobileCredentialScopeRecord> = emptyMap(), val usedKids: List<String> = emptyList(),
    val directory: MobileCredentialFloorRecord? = null, val manifests: Map<String, MobileCredentialFloorRecord> = emptyMap(),
    val grants: List<MobileCredentialIssuedGrant> = emptyList(), val pending: MobileCredentialPendingCommit? = null,
    val behind: Int? = null) {

    fun checked(account: String, genesis: String, signer: String): MobileCredentialKeystore {
        if (format != FORMAT || this.account != account || this.genesis != genesis || this.signer != signer ||
            directory?.let { MobileManagerCoding.hash(it.hash) } == false || index?.let(::validKey) == false ||
            !scopes.values.all { validKey(it.key) && it.scope != null } || !scopes.keys.all(MobileManagerCoding::hash))
            throw MobileCredentialFailure(MobileCredentialFailure.KEYSTORE_UNREADABLE)
        return this
    }

    /** The keystore once the entry after the list's first [place] ones is to be followed too. */
    fun owing(place: Int): MobileCredentialKeystore = copy(behind = minOf(behind ?: place, place))

    /** The keystore once the Station holds the pending commit. */
    fun applyPending(): MobileCredentialKeystore {
        val pending = pending ?: return this
        val replaced = pending.grants.map(::slot).toSet()
        // Grants at a superseded kid are gone from the Station too.
        val kept = grants.filter { grant ->
            val current = if (grant.scope != null) pending.scopes[grant.scope]?.key?.kid else pending.index.kid
            slot(grant) !in replaced && grant.kid == current
        }
        // A new index key renames every scope, so the floors under the old names end with it.
        val floors = if (pending.index.kid == index?.kid) manifests else emptyMap()
        return copy(index = pending.index, scopes = pending.scopes, directory = pending.directory,
            manifests = floors + pending.manifests, grants = kept + pending.grants, pending = null,
            behind = behind?.let { maxOf(it, pending.followed ?: 0) })
    }

    fun record(issued: List<MobileCredentialIssuedGrant>): MobileCredentialKeystore {
        val replaced = issued.map(::slot).toSet()
        return copy(grants = grants.filter { slot(it) !in replaced } + issued)
    }

    /** Whether [device] at [devicePub] holds a grant at [kid] for [scope] (null: the index). */
    fun granted(device: String, devicePub: ByteArray, scope: String?, kid: String): Boolean =
        grants.any { it.device == device && it.devicePub.contentEquals(devicePub) && it.scope == scope && it.kid == kid }

    /** The committed keys, as a handoff carries them to another manager. Null without an index key. */
    fun keySet(): MobileCredentialKeySet? = index?.let { MobileCredentialKeySet.of(it, scopes.toSortedMap().values.toList(), usedKids) }

    /**
     * The keystore once it takes from [set] each key [directory] names that isn't held under that kid, with the set's
     * used kids merged, and whether a key was added. A set with another index kid, or of another shape, is ignored. A
     * key held under a named kid, the floors, the grants and a pending commit stay as they are.
     */
    fun adopt(set: MobileCredentialKeySet, directory: CredDirectory, core: MobileCredentialCore): Pair<MobileCredentialKeystore, Boolean> {
        if (set.index.kid != directory.indexKid) return this to false
        val (handedIndex, handed) = set.records(core) ?: return this to false
        val taken = mutableListOf<String>()
        var index = index
        if (index?.kid != directory.indexKid) {
            index = handedIndex
            taken += handedIndex.kid
        }
        val scopes = scopes.toMutableMap()
        for (pin in directory.entries) {
            if (scopes[pin.scopeHmac]?.key?.kid == pin.kid) continue
            scopes[pin.scopeHmac] = handed[pin.scopeHmac]?.takeIf { it.key.kid == pin.kid } ?: continue
            taken += pin.kid
        }
        return copy(index = index, scopes = scopes, usedKids = (usedKids + set.usedKids + taken).distinct()) to taken.isNotEmpty()
    }

    fun encode(): ByteArray {
        val out = JSONObject().put("format", format).put("account", account).put("genesis", genesis).put("signer", signer)
            .put("index", index?.let { write(it) }).put("scopes", writeScopes(scopes)).put("usedKids", JSONArray(usedKids))
            .put("directory", directory?.let { write(it) }).put("manifests", writeFloors(manifests)).put("grants", writeGrants(grants))
        behind?.let { out.put("behind", it) }
        pending?.let {
            out.put("pending", JSONObject().put("base", it.base).put("body", MobileCredentialWire.text(it.body))
                .put("directory", write(it.directory)).put("manifests", writeFloors(it.manifests)).put("index", write(it.index))
                .put("scopes", writeScopes(it.scopes)).put("grants", writeGrants(it.grants)).putOpt("followed", it.followed))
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
                        readGrants(pending.getJSONArray("grants")), if (pending.has("followed")) pending.get("followed") as Int else null)
                }, if (json.has("behind")) json.get("behind") as Int else null)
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

/** What a manager hands on: its credential keys, and whether it signed the account's credentials as they are now. */
internal class MobileCredentialHanding(val keys: MobileCredentialKeySet, val own: Boolean)

/** This phone's credential keys at a list's head ([MobileCredentialCustodian.handing]), or null when it holds none. */
internal typealias MobileCredentialKeysReader = suspend (MembershipLog) -> MobileCredentialHanding?

/**
 * A manager's credential keys: the index key, each scope's key and the kids already used. Every manager holds them; one
 * that makes or changes a key hands the others this set in its sealed handoff, as native-remote's
 * RemoteCredentialKeySet writes it: keys are 32 bytes in unpadded base64url, and a `global` scope has no `id`.
 */
internal class MobileCredentialKeySet(val index: Key, val scopes: List<Scope>, val usedKids: List<String>) {
    class Key(val kid: String, val key: String) {
        fun json(): Map<String, Any?> = mapOf("kid" to kid, "key" to key)
        override fun equals(other: Any?) = other is Key && other.kid == kid && other.key == key
        override fun hashCode() = kid.hashCode()
    }

    /** [kind] is `global`, `host`, `project` or `repo`. */
    class Scope(val kind: String, val id: String?, val kid: String, val key: String) {
        fun json(): Map<String, Any?> = mapOf("kind" to kind, "kid" to kid, "key" to key) + (id?.let { mapOf("id" to it) } ?: emptyMap())
        override fun equals(other: Any?) = other is Scope && other.kind == kind && other.id == id && other.kid == kid && other.key == key
        override fun hashCode() = kid.hashCode()
    }

    fun json(): Map<String, Any?> = mapOf("index" to index.json(), "scopes" to scopes.map { it.json() }, "used_kids" to usedKids)

    override fun equals(other: Any?) =
        other is MobileCredentialKeySet && other.index == index && other.scopes == scopes && other.usedKids == usedKids
    override fun hashCode() = index.hashCode() * 31 + scopes.hashCode()

    /** What identifies the set: the index kid and each scope with its kid, in any order. Never key bytes. */
    val digest: String
        get() {
            val lines = scopes.map { listOf(it.kind, it.id.orEmpty(), it.kid) }.sortedWith(compareBy<List<String>>({ it[0] }, { it[1] }, { it[2] }))
            return MobileManagerCoding.hex(MobileManagerCoding.sha256(MobileManagerCoding.enc(
                (listOf(DIGEST_LABEL, index.kid) + lines.flatten()).map(MobileManagerCoding::utf8))))
        }

    /**
     * The index key and each scope's record under its `scope_hmac` by that key. Null for a set of another shape: over
     * 1,024 scopes, a scope twice or outside the core's rule, a key that isn't 32 bytes, or a kid that isn't 8 hex digits.
     */
    fun records(core: MobileCredentialCore): Pair<MobileCredentialKey, Map<String, MobileCredentialScopeRecord>>? {
        fun key(kid: String, text: String): MobileCredentialKey? =
            if (MobileCredentialKeystore.validKid(kid)) MobileManagerCoding.bytes(text, 32)?.let { MobileCredentialKey(kid, it) } else null
        if (scopes.size > MAXIMUM_SCOPES || !usedKids.all(MobileCredentialKeystore::validKid)) return null
        val index = key(index.kid, index.key) ?: return null
        val records = LinkedHashMap<String, MobileCredentialScopeRecord>()
        for (entry in scopes) {
            val key = key(entry.kid, entry.key) ?: return null
            val scope = MobileCredentialScope.of(entry.kind, entry.id) ?: return null
            val scopeHmac = try { core.scopeHmac(index.key, scope) } catch (_: AtemException) { return null }
            if (records.put(scopeHmac, MobileCredentialScopeRecord(scope, key)) != null) return null
        }
        return index to records
    }

    companion object {
        const val MAXIMUM_SCOPES = 1_024
        private const val DIGEST_LABEL = "astation-credential-key-set-v1"

        fun of(index: MobileCredentialKey, scopes: List<MobileCredentialScopeRecord>, usedKids: List<String>) = MobileCredentialKeySet(
            Key(index.kid, MobileManagerCoding.text(index.key)),
            scopes.map { Scope(it.kind, it.id, it.key.kid, MobileManagerCoding.text(it.key.key)) }, usedKids)

        /** A set's fields exactly; [records] judges its keys, kids and scopes. */
        fun parse(value: JSONObject): MobileCredentialKeySet {
            if (MobileManagerCoding.keys(value) != setOf("index", "scopes", "used_kids")) throw MobileManagerCoding.invalid()
            val index = value.get("index") as? JSONObject ?: throw MobileManagerCoding.invalid()
            if (MobileManagerCoding.keys(index) != setOf("kid", "key")) throw MobileManagerCoding.invalid()
            val scopes = value.get("scopes") as? JSONArray ?: throw MobileManagerCoding.invalid()
            val kids = value.get("used_kids") as? JSONArray ?: throw MobileManagerCoding.invalid()
            if (scopes.length() > MAXIMUM_SCOPES) throw MobileManagerCoding.invalid()
            return MobileCredentialKeySet(Key(MobileManagerCoding.string(index, "kid"), MobileManagerCoding.string(index, "key")),
                (0 until scopes.length()).map { at ->
                    val scope = scopes.get(at) as? JSONObject ?: throw MobileManagerCoding.invalid()
                    val fields = MobileManagerCoding.keys(scope)
                    if (fields != setOf("kind", "kid", "key") && fields != setOf("kind", "id", "kid", "key")) throw MobileManagerCoding.invalid()
                    Scope(MobileManagerCoding.string(scope, "kind"), if ("id" in fields) MobileManagerCoding.string(scope, "id") else null,
                        MobileManagerCoding.string(scope, "kid"), MobileManagerCoding.string(scope, "key"))
                }, (0 until kids.length()).map { kids.get(it) as? String ?: throw MobileManagerCoding.invalid() })
        }
    }
}

/** Where a custodian keeps its keystore (per account and genesis). */
internal interface MobileCredentialKeystoreStorage {
    fun read(): ByteArray?
    fun write(data: ByteArray)

    /** The stored keystore, a new one where there is none. Bytes that aren't this account's are refused and kept. */
    fun keystore(account: String, genesis: String, signer: String): MobileCredentialKeystore {
        val data = read() ?: return MobileCredentialKeystore(account, genesis, signer)
        val stored = MobileCredentialKeystore.decode(data) ?: throw MobileCredentialFailure(MobileCredentialFailure.KEYSTORE_UNREADABLE)
        return stored.checked(account, genesis, signer)
    }
}

/**
 * Why a credentials operation stopped. [detail] is the core's or the Station's words; [floor] is the directory this
 * phone already saw (`withheld`); [signer] is who signed the directory this phone holds no keys of (`takeover_required`,
 * `waiting_for_keys`).
 */
internal class MobileCredentialFailure(val reason: String, val detail: String = "", val floor: ULong? = null,
    val signer: String? = null) : Exception("Credentials: $reason" + if (detail.isEmpty()) "" else " ($detail)") {
    /** This phone doesn't hold the credentials' keys, or can't verify what the Station holds: it can't sign them again. */
    val unreadable get() = reason in setOf(KEYSTORE_UNREADABLE, WITHHELD, STALE, INVALID_STATION, TAKEOVER_REQUIRED, WAITING_FOR_KEYS)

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
        /** Another current manager made the keys and hasn't handed them to this phone yet. Nothing was changed. */
        const val WAITING_FOR_KEYS = "waiting_for_keys"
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
        /** The account holds more than one commit can seal again, so a removed host's keys couldn't be replaced. */
        const val KEYS_TOO_LARGE = "keys_too_large"
        /** Authentication was cancelled. Nothing was changed. */
        const val CANCELLED = "cancelled"
        /** The Station's credentials kept changing while saving. */
        const val STATION_KEPT_CHANGING = "station_kept_changing"
        /** [detail] says what was refused. */
        const val REFUSED = "refused"
    }
}
