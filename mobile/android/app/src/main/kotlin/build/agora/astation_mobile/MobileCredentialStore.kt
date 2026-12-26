package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredField
import uniffi.atem_client_ffi.CredListDefault
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.CredRequest
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.CredScopeKind
import uniffi.atem_client_ffi.DefaultScope
import uniffi.atem_client_ffi.HostDefault

// The Credentials and Connections pages' store, kept in Atem's credentials, as native-remote's RemoteCredentialStore.
// Its values are the pages' own, in the JSON `mobile/lib/src/scoped_item.dart` and `account_connection.dart` write. A
// save is one commit of the rows and the list of names that describes them. The signer shows its own summary of the
// commit, so a page's `reason` isn't passed.

/** One of Atem's four scopes. [scope] is "repo", "project", "host" or "global"; [id] is null for every host. */
internal data class MobileConnectionPlace(val scope: String, val id: String?) {
    fun json(): Map<String, Any?> = mapOf("scope" to scope) + (id?.let { mapOf("id" to it) } ?: emptyMap())

    companion object {
        fun of(scope: CredScope): MobileConnectionPlace? {
            val id = if (scope.kind == CredScopeKind.GLOBAL) null else scope.id ?: return null
            return MobileConnectionPlace(MobileCredentialScope.kindName(scope), id)
        }

        fun parse(value: Any?): MobileConnectionPlace? {
            val json = value as? Map<*, *> ?: return null
            val id = json["id"]
            if (id != null && id !is String) return null
            return MobileConnectionPlace(json["scope"] as? String ?: return null, id as String?)
        }
    }
}

/** A credential, a fact or a vault. Each is in exactly one scope. */
internal data class MobileScopedItem(
    /** What the store names it by. Empty until it is saved. */
    val id: String = "", val kind: Kind, val name: String, val description: String = "",
    /** What the store knows of it: "Version 2 · last used by dev-1 at 21:40". */
    val detail: String = "", val scope: MobileConnectionPlace, val service: String? = null, val isDefault: Boolean = false) {
    enum class Kind(val wire: String) { CREDENTIAL("credential"), FACT("fact"), VAULT("vault") }

    fun json(): Map<String, Any?> = mapOf("id" to id, "kind" to kind.wire, "name" to name, "description" to description,
        "detail" to detail, "scope" to scope.json(), "isDefault" to isDefault) + (service?.let { mapOf("service" to it) } ?: emptyMap())

    companion object {
        /** The page's item, as `ScopedItem.toJson` writes it. Null for another shape. */
        fun parse(value: Any?): MobileScopedItem? {
            val json = value as? Map<*, *> ?: return null
            val service = json["service"]
            if (service != null && service !is String) return null
            return MobileScopedItem(json["id"] as? String ?: return null, Kind.entries.find { it.wire == json["kind"] } ?: return null,
                json["name"] as? String ?: return null, json["description"] as? String ?: return null,
                json["detail"] as? String ?: return null, MobileConnectionPlace.parse(json["scope"]) ?: return null,
                service as String?, json["isDefault"] as? Boolean ?: return null)
        }
    }
}

/** One change to the scoped lists. */
internal data class MobileScopedChange(val op: Op, val item: MobileScopedItem, val to: MobileConnectionPlace? = null,
    val value: String? = null) {
    enum class Op(val wire: String) {
        /** A new item, with a credential's `value`. */
        ADD("add"),
        /** The credential's `value` takes the place of the old one, where the credential is. */
        CHANGE_VALUE("changeValue"),
        /** The item leaves its scope for `to`. */
        MOVE("move"),
        /** A separate item in `to`. A credential's copy is no service's default. */
        COPY("copy"),
        /** The credential becomes its service's default, in place of any other. */
        MAKE_DEFAULT("makeDefault"),
        DELETE("delete"),
    }

    /** Never the value. */
    override fun toString() = "MobileScopedChange(${op.wire} ${item.name})"

    companion object {
        /** The page's change, as `ScopedChange.toJson` writes it. Null for another shape. */
        fun parse(value: Any?): MobileScopedChange? {
            val json = value as? Map<*, *> ?: return null
            val to = json["to"]
            val text = json["value"]
            if (text != null && text !is String) return null
            return MobileScopedChange(Op.entries.find { it.wire == json["op"] } ?: return null,
                MobileScopedItem.parse(json["item"]) ?: return null,
                if (to == null) null else MobileConnectionPlace.parse(to) ?: return null, text as String?)
        }
    }
}

/** A service you sign in to, whose API hands over the key, with what it brings: for Agora Console, the Agora projects. */
internal data class MobileAccountConnection(val id: String,
    /** Where you sign in: "Agora Console". */
    val source: String,
    /** What agents ask for: "Agora". */
    val service: String,
    /** What agents do with it. */
    val does: String = "",
    /** The items ticked for Atem to see. One the connection gains later isn't among them, so it stays hidden. */
    val only: Set<String> = emptySet(), val items: List<Item>) {

    data class Item(val id: String, val name: String,
        /** Atem's reference to it, which the store gives when it reads. A save works it out again. */
        val ref: String? = null, val description: String = "", val places: List<MobileConnectionPlace> = emptyList(),
        /** Its service's default for the account. */
        val isDefault: Boolean = false,
        /** Projects where it is the default instead. */
        val defaultIn: List<String> = emptyList()) {

        fun json(): Map<String, Any?> = mapOf("id" to id, "name" to name, "description" to description,
            "places" to places.map { it.json() }, "isDefault" to isDefault, "defaultIn" to defaultIn) +
            (ref?.let { mapOf("ref" to it) } ?: emptyMap())

        companion object {
            fun parse(value: Any?): Item? {
                val json = value as? Map<*, *> ?: return null
                val ref = json["ref"]
                if (ref != null && ref !is String) return null
                val places = (json["places"] as? List<*> ?: return null).map { MobileConnectionPlace.parse(it) ?: return null }
                val defaultIn = (json["defaultIn"] as? List<*> ?: return null).map { it as? String ?: return null }
                return Item(json["id"] as? String ?: return null, json["name"] as? String ?: return null, ref as String?,
                    json["description"] as? String ?: return null, places, json["isDefault"] as? Boolean ?: return null, defaultIn)
            }
        }
    }

    fun json(): Map<String, Any?> = mapOf("id" to id, "source" to source, "service" to service, "does" to does,
        "only" to only.sorted(), "items" to items.map { it.json() })

    companion object {
        private val serviceName = Regex("[A-Za-z0-9]([A-Za-z0-9 ._\\-]{0,30}[A-Za-z0-9])?")

        /** Atem's rule for a service's name: 1 to 32 letters, digits, spaces, `.`, `_` or `-`, with a letter or digit at each end. */
        fun isService(name: String) = serviceName.matches(name)

        /** Agora Console's connection as it is now, named as the Mac names it: every Agora project, by its App ID. */
        fun agora(projects: List<MobileAgoraPortal.Project>) = MobileAccountConnection("agora", "Agora Console", "Agora",
            items = projects.map { Item(it.appId, it.name) })

        /** The page's connection, as `AccountConnection.toJson` writes it. Null for another shape. */
        fun parse(value: Any?): MobileAccountConnection? {
            val json = value as? Map<*, *> ?: return null
            val only = (json["only"] as? List<*> ?: return null).map { it as? String ?: return null }
            val items = (json["items"] as? List<*> ?: return null).map { Item.parse(it) ?: return null }
            return MobileAccountConnection(json["id"] as? String ?: return null, json["source"] as? String ?: return null,
                json["service"] as? String ?: return null, json["does"] as? String ?: return null, only.toSet(), items)
        }
    }
}

/**
 * What hosts read of the connections, in the shape of Atem's list of names: an entry for each item Atem can see, and
 * the defaults.
 */
internal data class MobileConnectionNames(val entries: List<Entry>, val defaults: List<Default>) {
    /** [scopes] are where agents can use it: one row of its key for each. */
    data class Entry(val ref: String, val description: String, val scopes: List<MobileConnectionPlace>)

    /** [projectId] is null for everywhere. */
    data class Default(val service: String, val ref: String, val projectId: String?)

    /** The names without the places that are [gone]. */
    fun without(gone: List<MobileConnectionPlace>) = MobileConnectionNames(entries.map { it.copy(scopes = it.scopes - gone.toSet()) },
        defaults.filterNot { it.projectId != null && MobileConnectionPlace("project", it.projectId) in gone })

    companion object {
        /** The page's names, as `ConnectionNames.toJson` writes them. Null for another shape. */
        fun parse(value: Any?): MobileConnectionNames? {
            val json = value as? Map<*, *> ?: return null
            val entries = (json["entries"] as? List<*> ?: return null).map { row ->
                val entry = row as? Map<*, *> ?: return null
                val scopes = (entry["scopes"] as? List<*> ?: return null).map { MobileConnectionPlace.parse(it) ?: return null }
                Entry(entry["ref"] as? String ?: return null, entry["description"] as? String ?: return null, scopes)
            }
            val defaults = (json["defaults"] as? List<*> ?: return null).map { row ->
                val default = row as? Map<*, *> ?: return null
                val project = default["project_id"]
                if (project != null && project !is String) return null
                Default(default["service"] as? String ?: return null, default["ref"] as? String ?: return null, project as String?)
            }
            return MobileConnectionNames(entries, defaults)
        }
    }
}

/** An Agora project's key, as Agora Console gives it. A project with no certificate has an empty one. */
internal class MobileAgoraKey(val appId: String, val certificate: String)

/** The account's credentials changed since the `revision` that a save is based on. */
internal class MobileCredentialStaleRevision : Exception("Credentials store: stale revision")

internal class MobileCredentialStore(private val custodian: MobileCredentialCustodian,
    private val core: MobileCredentialCore = MobileCredentialCore()) {

    /** A reference as Atem compares it: two that differ only in ASCII case are one. */
    private fun key(reference: String): String = try { core.reference(reference).key } catch (_: AtemException) { reference }

    fun same(one: String, other: String) = key(one) == key(other)

    /** Service names that differ only in case are one to Atem, as references are. */
    private fun sameService(one: String, other: String) = one.lowercase() == other.lowercase()

    /** A `:` makes a reference a connection's. */
    private fun isConnection(reference: String) = ':' in reference

    /** A place as the scope of a row. One that names no scope is refused. */
    private fun scope(place: MobileConnectionPlace?): CredScope = place?.let { MobileCredentialScope.of(it.scope, it.id) }
        ?: throw MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)

    /** What this phone can read: not credentials whose keys it doesn't hold, or doesn't hold yet. */
    private suspend fun readable(): MobileCredentialOverview {
        val overview = custodian.overview(holders = false)
        (overview.status as? MobileCredentialOverview.Status.TakeoverRequired)?.let {
            throw MobileCredentialFailure(if (overview.waitingForKeys) MobileCredentialFailure.WAITING_FOR_KEYS
                else MobileCredentialFailure.TAKEOVER_REQUIRED, signer = it.signer)
        }
        return overview
    }

    /**
     * Every credential on the account, in every scope: its named values. [whenText] says a time (milliseconds since the
     * Unix epoch): "at 21:40".
     */
    suspend fun items(whenText: (Long) -> String): List<MobileScopedItem> {
        val overview = readable()
        val list = overview.names
        return list.entries.mapNotNull { entry ->
            // A named value is in one scope; a `:` makes a reference a connection's.
            val scope = entry.scopes.firstOrNull()
            val place = scope?.let(MobileConnectionPlace::of)
            if (':' in entry.reference || scope == null || place == null) return@mapNotNull null
            val row = overview.scopes.firstOrNull { it.scope == scope }?.rows?.firstOrNull { key(it.reference) == key(entry.reference) }
            var detail = row?.let { "Version ${it.version}" }.orEmpty()
            if (row != null && !overview.fetchLogUnavailable)
                detail += " · " + (row.lastFetch?.let { "last used by ${it.host} ${whenText(it.at)}" } ?: "never fetched")
            // A default names a reference, so the same name with the same service in another scope is that default there.
            val isDefault = entry.service?.let { service ->
                list.defaults.any { it.projectId == null && sameService(it.service, service) && key(it.reference) == key(entry.reference) }
            } ?: false
            MobileScopedItem(listOf(place.scope, place.id.orEmpty(), key(entry.reference)).joinToString(" "),
                MobileScopedItem.Kind.CREDENTIAL, entry.reference, entry.description, detail, place, entry.service, isDefault)
        }
    }

    /**
     * One change to a credential, as one commit. The core says whether the owner confirms it; one they don't confirm
     * throws [MobileCredentialFailure.CANCELLED]. What the credentials missed is made up for first: a new value is never
     * sealed under a key that a removed host still holds. Only a deletion goes on while they hold too much for that: it is
     * what makes room.
     */
    suspend fun save(change: MobileScopedChange) {
        try { custodian.finish() } catch (failure: MobileCredentialFailure) {
            if (failure.reason != MobileCredentialFailure.KEYS_TOO_LARGE || change.op != MobileScopedChange.Op.DELETE) throw failure
        }
        val overview = readable()
        custodian.apply(changes(change, overview.names), read = overview)
    }

    /** `scopedItems` for the credentials: `{items}`, and `unfinished` while they haven't followed a change to the hosts or projects. */
    suspend fun read(whenText: (Long) -> String): Map<String, Any> =
        mapOf("items" to items(whenText).map { it.json() }) + if (custodian.unfinished()) mapOf("unfinished" to true) else emptyMap()

    suspend fun finish() { custodian.finish() }

    /**
     * What a host's `credentials` launch mode refuses, refused before it is saved: a base URL or a key that it can't
     * use, and both keys in one scope. [holds] says whether the value's scope has a name already.
     */
    fun refusal(name: String, value: String, holds: (String) -> Boolean): MobileCredentialFailure? {
        if (name == "ANTHROPIC_BASE_URL" && !core.baseUrlValid(value)) return MobileCredentialFailure(MobileCredentialFailure.INVALID_URL)
        val keys = listOf("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN")
        if (name !in keys) return null
        if (!core.keyValid(value))
            return MobileCredentialFailure(MobileCredentialFailure.REFUSED, "$name must be 1 to 4,096 bytes of visible ASCII.")
        val other = keys.firstOrNull { it != name && holds(it) } ?: return null
        return MobileCredentialFailure(MobileCredentialFailure.REFUSED,
            "This scope already holds $other. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN.")
    }

    /** One change as the rows it writes and the list of names that describes them. */
    private suspend fun changes(change: MobileScopedChange, list: CredNamesList): List<MobileCredentialChange> {
        val item = change.item
        require(item.kind == MobileScopedItem.Kind.CREDENTIAL)
        val own = scope(item.scope)
        val entries = list.entries.toMutableList()
        var defaults = list.defaults
        /** Where the item's entry is in the list: a named value's one scope finds it. */
        fun index(): Int {
            val index = entries.indexOfFirst { key(it.reference) == key(item.name) && it.scopes == listOf(own) }
            if (index < 0) throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
            return index
        }
        /** A value's row in a scope. What a sheet refuses isn't written, whoever asks. */
        fun put(value: String, scope: CredScope): MobileCredentialChange {
            refusal(item.name, value) { other -> entries.any { key(it.reference) == key(other) && scope in it.scopes } }?.let { throw it }
            return MobileCredentialChange.Put(scope, item.name, CredContent.Value(value, emptyList()))
        }
        /** The item's value as a row of another scope. */
        suspend fun carry(scope: CredScope): MobileCredentialChange {
            val content = custodian.content(own, item.name) as? CredContent.Value
                ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
            return put(content.value, scope)
        }
        /** A service has one default with no project. */
        fun makeDefault(reference: String, service: String) {
            defaults = defaults.filterNot { it.projectId == null && sameService(it.service, service) } +
                CredListDefault(service, reference, null)
        }
        var rows = emptyList<MobileCredentialChange>()
        when (change.op) {
            MobileScopedChange.Op.ADD -> {
                val value = change.value ?: throw MobileCredentialFailure(MobileCredentialFailure.INVALID_VALUE)
                rows = listOf(put(value, own))
                entries += CredListEntry(item.name, item.service, item.description, listOf(own))
                // The page's list may be old: a default set meanwhile stays.
                if (item.isDefault && item.service != null && defaults.none { it.projectId == null && sameService(it.service, item.service) })
                    makeDefault(item.name, item.service)
            }
            MobileScopedChange.Op.CHANGE_VALUE -> {
                val value = change.value ?: throw MobileCredentialFailure(MobileCredentialFailure.INVALID_VALUE)
                index()
                // Only the row changes, so the list of names isn't written again.
                return listOf(put(value, own))
            }
            MobileScopedChange.Op.MOVE -> {
                val place = scope(change.to)
                val index = index()
                rows = listOf(carry(place), MobileCredentialChange.Delete(own, item.name))
                entries[index] = entries[index].copy(scopes = listOf(place))
            }
            MobileScopedChange.Op.COPY -> {
                val place = scope(change.to)
                val copy = entries[index()].copy(scopes = listOf(place))
                rows = listOf(carry(place))
                entries += copy
            }
            MobileScopedChange.Op.MAKE_DEFAULT -> {
                val entry = entries[index()]
                makeDefault(entry.reference, entry.service ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND))
            }
            MobileScopedChange.Op.DELETE -> {
                val gone = entries.removeAt(index())
                rows = listOf(MobileCredentialChange.Delete(own, item.name))
                // A default names a reference, so it stays while another scope has the name.
                if (entries.none { key(it.reference) == key(gone.reference) })
                    defaults = defaults.filterNot { key(it.reference) == key(gone.reference) }
            }
        }
        return rows + MobileCredentialChange.Names(list.copy(entries = entries, defaults = defaults))
    }

    // Connections

    /** Atem's reference to an item, `Service:name`. Null when the service or the item's name can't be part of one. */
    fun reference(service: String, name: String): String? =
        if (MobileAccountConnection.isService(service)) core.displayName(name.trim())?.let { "$service:$it" } else null

    /**
     * The ids of the items Atem can refer to. References that differ only in ASCII case are one to Atem, so the first
     * keeps it.
     */
    fun nameable(connection: MobileAccountConnection): Set<String> {
        val taken = mutableSetOf<String>()
        return connection.items.filter { item ->
            reference(connection.service, item.name)
                ?.let { ref -> taken.add(ref.map { if (it in 'A'..'Z') it.lowercaseChar() else it }.joinToString("")) } ?: false
        }.map { it.id }.toSet()
    }

    /** What Atem sees: what is ticked, of the items it can refer to. */
    fun shown(connection: MobileAccountConnection): List<MobileAccountConnection.Item> {
        val ids = nameable(connection).intersect(connection.only)
        return connection.items.filter { it.id in ids }
    }

    /** An Agora project's key as a row's content: every host that sees it reads the App ID, and the certificate is secret. */
    private fun content(agora: MobileAgoraKey, sessions: List<String> = emptyList()): CredContent = CredContent.Connection(
        listOf(CredField("app_id", agora.appId)),
        if (agora.certificate.isEmpty()) emptyList() else listOf(CredField("certificate", agora.certificate)), sessions)

    /** The directory's counter, which every commit to the account's credentials raises. Null while there is none. */
    private fun revision(overview: MobileCredentialOverview): String? = overview.directoryCounter?.toString()

    /**
     * What the list of names holds of a connection, for a page to carry into its next change, with the revision it was
     * read at. [connection] is the service's as it is now: its items by id and name. The list has only what is ticked.
     */
    suspend fun read(connection: MobileAccountConnection): Pair<MobileAccountConnection, String?> {
        val overview = readable()
        val nameable = nameable(connection)
        val ticked = mutableSetOf<String>()
        val items = connection.items.map { item ->
            val ref = reference(connection.service, item.name)
            val read = MobileAccountConnection.Item(item.id, item.name, ref)
            if (ref == null || item.id !in nameable) return@map read
            val entry = overview.names.entries.firstOrNull { key(it.reference) == key(ref) } ?: return@map read
            val defaults = overview.names.defaults.filter { key(it.reference) == key(ref) }
            ticked += item.id
            read.copy(description = entry.description, places = entry.scopes.mapNotNull(MobileConnectionPlace::of),
                isDefault = defaults.any { it.projectId == null }, defaultIn = defaults.mapNotNull { it.projectId })
        }
        return connection.copy(only = ticked, items = items) to revision(overview)
    }

    /**
     * The connections' choices as one commit: a row of an Agora project's key in every place it is ticked for, and its
     * entry and defaults in the list of names. [connections] are the choices to keep, each item's `id` finding its key;
     * [names] is what hosts read of them, and [fetch] gets one project's App ID and certificate. [revision] is the read
     * that the save is based on: when the account's credentials changed since, it throws
     * [MobileCredentialStaleRevision] and writes nothing. What the credentials missed is made up for first, as in the
     * other save, and the places that went with it aren't saved again.
     */
    suspend fun save(connections: List<MobileAccountConnection>, names: MobileConnectionNames, revision: String?,
        fetch: suspend (id: String) -> MobileAgoraKey) {
        val read = readable()
        if (revision != revision(read)) throw MobileCredentialStaleRevision()
        val gone = custodian.finish()?.mapNotNull(MobileConnectionPlace::of)
        val overview = if (gone == null) read else readable()
        custodian.apply(changes(connections, names.without(gone.orEmpty()), overview.names, fetch), read = overview)
    }

    /**
     * Brings the stored keys up to date with nobody asked, because who can use them doesn't change. [connections] are
     * the services' as they are now, and [fetch] gets one project's App ID and certificate. Each entry that has a place
     * and whose item is still there is fetched, and one whose fetch fails is skipped. The keys that changed are written
     * in one commit, the list of names untouched, and it answers how many entries that is. A commit that the core says
     * the owner confirms throws, and nothing is written.
     */
    suspend fun update(connections: List<MobileAccountConnection>, fetch: suspend (id: String) -> MobileAgoraKey): Int {
        val overview = readable()
        val ids = LinkedHashMap<String, String>()
        for (connection in connections) {
            val nameable = nameable(connection)
            for (item in connection.items) if (item.id in nameable)
                reference(connection.service, item.name)?.let { ids.putIfAbsent(key(it), item.id) }
        }
        val rows = mutableListOf<MobileCredentialChange>()
        var updated = 0
        for (entry in overview.names.entries) {
            val first = entry.scopes.firstOrNull()
            val id = ids[key(entry.reference)]
            if (!isConnection(entry.reference) || first == null || id == null) continue
            val agora = try { fetch(id) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { continue }
            if (custodian.content(first, entry.reference) == content(agora)) continue
            entry.scopes.mapTo(rows) { MobileCredentialChange.Put(it, entry.reference, content(agora)) }
            // A host's row that the entry doesn't name is the key for some sessions there, which it keeps.
            for (held in overview.scopes) {
                if (held.scope.kind != CredScopeKind.HOST || held.scope in entry.scopes ||
                    held.rows.none { key(it.reference) == key(entry.reference) }) continue
                val sessions = (custodian.content(held.scope, entry.reference) as? CredContent.Connection)?.sessions ?: continue
                rows += MobileCredentialChange.Put(held.scope, entry.reference, content(agora, sessions))
            }
            updated += 1
        }
        if (rows.isNotEmpty()) custodian.apply(rows, read = overview, routineOnly = true)
        return updated
    }

    /**
     * The rows and the list for the choices to keep. The connections' entries and defaults become [names]'; the named
     * values' stay as they are stored.
     */
    private suspend fun changes(connections: List<MobileAccountConnection>, names: MobileConnectionNames, stored: CredNamesList,
        fetch: suspend (String) -> MobileAgoraKey): List<MobileCredentialChange> {
        val ids = LinkedHashMap<String, String>()
        for (connection in connections) for (item in shown(connection))
            reference(connection.service, item.name)?.let { ids.putIfAbsent(it, item.id) }
        val before = stored.entries.filter { isConnection(it.reference) }
        val rows = mutableListOf<MobileCredentialChange>()
        val entries = mutableListOf<CredListEntry>()
        for (entry in names.entries) {
            val scopes = entry.scopes.map { scope(it) }
            val had = before.firstOrNull { key(it.reference) == key(entry.ref) }?.scopes.orEmpty()
            entries += CredListEntry(entry.ref, null, entry.description, scopes)
            // A connection's rows are written together with one content, so one that gains a place is put in all of its
            // places. Only then is its certificate fetched.
            if (scopes.all { it in had }) continue
            val id = ids[entry.ref] ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
            val agora = content(fetch(id))
            scopes.mapTo(rows) { MobileCredentialChange.Put(it, entry.ref, agora) }
        }
        // A place that was unticked, or a connection that Atem no longer sees, loses its row.
        for (old in before) {
            val kept = entries.firstOrNull { key(it.reference) == key(old.reference) }?.scopes.orEmpty()
            old.scopes.filterNot { it in kept }.mapTo(rows) { MobileCredentialChange.Delete(it, old.reference) }
        }
        val defaults = names.defaults.map { CredListDefault(it.service, it.ref, it.projectId) }
        // A service has one default in each project and one with none, so a named value keeps its own only where no
        // connection has it now.
        val others = stored.defaults.filter { other ->
            !isConnection(other.reference) && defaults.none { it.projectId == other.projectId && sameService(it.service, other.service) }
        }
        return rows + MobileCredentialChange.Names(CredNamesList(entries + stored.entries.filterNot { isConnection(it.reference) },
            defaults + others))
    }

    // What agents ask access for

    /** Whether an agent's [reference] means a named value, else a connection. */
    private fun namesValue(reference: String, list: CredNamesList) =
        !isConnection(reference) && list.entries.any { key(it.reference) == key(reference) }

    /** "credential" or "connection", as Dart's `AgentRequestKind` names them, for each of [references]. */
    suspend fun kinds(references: Set<String>): Map<String, String> {
        val list = readable().names
        return references.associateWith { reference ->
            // A service is what its credentials are.
            val value = namesValue(reference, list) || list.entries.any { it.service?.let { sameService(it, reference) } == true }
            if (value) "credential" else "connection"
        }
    }

    /**
     * What [request]'s reference means on [host], by its spelling in the list of names (Atem credentials.md "Lookup"): a
     * reference, an App ID, or a service, whose closest default it is, else its only credential.
     */
    private suspend fun meant(request: CredRequest, host: List<HostDefault>, list: CredNamesList,
        project: suspend (appId: String) -> String?): String {
        val asked = request.reference
        fun listed(reference: String?) = reference?.let { list.entries.firstOrNull { entry -> key(entry.reference) == key(it) }?.reference }
            ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
        if (isConnection(asked) || namesValue(asked, list)) return listed(asked)
        if (APP_ID.matches(asked)) return listed(project(asked)?.let { reference("Agora", it) })
        fun reported(scope: DefaultScope) = host.firstOrNull { it.scope == scope && sameService(it.service, asked) }?.reference
        fun saved(project: String?) = list.defaults.firstOrNull { it.projectId == project && sameService(it.service, asked) }?.reference
        val default = request.sessionId?.let { reported(DefaultScope.Session(it)) } ?: request.projectId?.let { reported(DefaultScope.Project(it)) }
            ?: request.projectId?.let { saved(it) } ?: reported(DefaultScope.Host) ?: saved(null)
        if (default != null) return listed(default)
        return list.entries.filter { sameService(if (isConnection(it.reference)) it.reference.substringBefore(':') else it.service.orEmpty(), asked) }
            .map { it.reference }.distinctBy { key(it) }.singleOrNull()
            ?: throw MobileCredentialFailure(MobileCredentialFailure.REFUSED, "$asked has several credentials here and no default. " +
                "Set its default first, then approve the request.")
    }

    /**
     * The owner's [answer] to an agent's [request] on [host], as one ordinary change that they confirm: the credential
     * gets a row where the answer says. For this session that is a row of the host for this session alone, or the
     * session joins the ones it names. Where agents have the access already, nothing is written. [defaults] are the
     * host's own; [project] names the Agora project of an App ID, and [fetch] gets a project's key by its reference.
     */
    suspend fun approve(request: CredRequest, host: String, answer: CredAnswer, defaults: List<HostDefault>,
        project: suspend (appId: String) -> String?, fetch: suspend (reference: String) -> MobileAgoraKey) {
        val place = scope(when (answer) {
            CredAnswer.SESSION, CredAnswer.HOST -> MobileConnectionPlace("host", host)
            CredAnswer.REPO -> request.repo?.let { MobileConnectionPlace("repo", it) }
            CredAnswer.PROJECT -> request.projectId?.let { MobileConnectionPlace("project", it) }
            CredAnswer.GLOBAL -> MobileConnectionPlace("global", null)
            CredAnswer.DENIED -> null
        })
        val session = if (answer != CredAnswer.SESSION) null
            else request.sessionId ?: throw MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)
        custodian.finish()
        val overview = readable()
        val list = overview.names
        val ref = meant(request, defaults, list, project)
        val entries = list.entries.filter { key(it.reference) == key(ref) }
        if (entries.any { place in it.scopes }) return
        val content = if (isConnection(ref)) entries.single().scopes.firstOrNull()?.let { custodian.content(it, ref) }
            ?: content(fetch(ref))
            else value(ref, entries)
        // The host's row for some sessions, which its list of names doesn't show.
        val sessions = if (session == null) emptyList() else overview.scopes.firstOrNull { it.scope == place }?.rows
            ?.firstOrNull { key(it.reference) == key(ref) }?.let { sessions(custodian.content(place, it.reference)) }.orEmpty()
        if (session != null) {
            if (session in sessions) return
            return custodian.apply(listOf(MobileCredentialChange.Put(place, ref, withSessions(content, sessions + session))), read = overview)
        }
        val rows: List<MobileCredentialChange>
        val names: List<CredListEntry>
        if (isConnection(ref)) {
            // Its rows are written together, one in each of its places.
            val entry = entries.single().let { it.copy(scopes = it.scopes + place) }
            rows = entry.scopes.map { MobileCredentialChange.Put(it, ref, content) }
            names = list.entries.map { if (key(it.reference) == key(ref)) entry else it }
        } else {
            refusal(ref, (content as CredContent.Value).value) { other ->
                list.entries.any { key(it.reference) == key(other) && place in it.scopes }
            }?.let { throw it }
            rows = listOf(MobileCredentialChange.Put(place, ref, content))
            names = list.entries + entries.first().copy(scopes = listOf(place))
        }
        custodian.apply(rows + MobileCredentialChange.Names(list.copy(entries = names)), read = overview)
    }

    /** A named value has its own value in each scope: only one that is the same everywhere can be given without asking which. */
    private suspend fun value(name: String, entries: List<CredListEntry>): CredContent {
        val values = entries.map { custodian.content(it.scopes.single(), it.reference) }.distinct()
        return values.singleOrNull() ?: throw MobileCredentialFailure(MobileCredentialFailure.REFUSED,
            "$name has different values in different scopes. In Credentials, copy the one the agent needs.")
    }

    private fun sessions(content: CredContent) = when (content) {
        is CredContent.Value -> content.sessions
        is CredContent.Connection -> content.sessions
        is CredContent.Names -> emptyList()
    }

    private fun withSessions(content: CredContent, sessions: List<String>) = when (content) {
        is CredContent.Value -> content.copy(sessions = sessions)
        is CredContent.Connection -> content.copy(sessions = sessions)
        is CredContent.Names -> content
    }

    // For one session

    /** What the session [session] of [host] alone can use. */
    data class SessionAccess(val host: String, val session: String, val reference: String) {
        /** A reference may hold spaces, the ids don't. */
        val id get() = "$host $session $reference"

        companion object {
            fun parse(id: String?): SessionAccess? = id?.split(" ", limit = 3)?.takeIf { parts -> parts.size == 3 && parts.none { it.isEmpty() } }
                ?.let { (host, session, reference) -> SessionAccess(host, session, reference) }
        }
    }

    /** Every credential row that names sessions: a host's row that the list of names doesn't show. */
    suspend fun sessionAccesses(): List<SessionAccess> = sessionAccesses(readable())

    private suspend fun sessionAccesses(overview: MobileCredentialOverview) = overview.scopes.filter { it.scope.kind == CredScopeKind.HOST }
        .flatMap { held ->
            held.rows.filter { row -> overview.names.entries.none { held.scope in it.scopes && key(it.reference) == key(row.reference) } }
                .flatMap { row -> sessions(custodian.content(held.scope, row.reference)).map {
                    SessionAccess(requireNotNull(held.scope.id), it, row.reference) } }
        }

    /** Ends the [ended] ones, with nobody asked: a change that only takes access away. One that is gone already is left. */
    suspend fun endSessionAccesses(ended: (SessionAccess) -> Boolean) {
        val overview = readable()
        val gone = sessionAccesses(overview).filter(ended)
        if (gone.isEmpty()) return
        custodian.apply(gone.groupBy({ it.host to it.reference }) { it.session }.map { (row, sessions) ->
            MobileCredentialChange.RemoveSessions(MobileCredentialScope.host(row.first), row.second, sessions)
        }, read = overview, routineOnly = true)
    }

    companion object {
        private val APP_ID = Regex("[0-9a-f]{32}")
        const val CONTEXT_CHANGED = "context_changed"
        /** The gateway's `GatewayFailure.stale`: what a change was based on changed meanwhile, and nothing was written. */
        const val STALE = "stale"
        const val UNAVAILABLE = "credentials_unavailable"

        /**
         * Why a read or a save ([saving]) didn't go through, as the gateway's code and the text the page shows, in the
         * words of native-remote's errors. Never a value.
         */
        fun failure(error: Throwable, saving: Boolean): Pair<String, String> = when {
            error is MobileCredentialStaleRevision -> STALE to "This changed on another device. Check it and try again."
            error is MobileCredentialFailure -> {
                val gone = error.reason in setOf(MobileCredentialFailure.NOT_FOUND, MobileCredentialFailure.NO_SCOPE,
                    MobileCredentialFailure.STATION_KEPT_CHANGING)
                (if (gone) STALE else UNAVAILABLE) to text(error)
            }
            error is MobileCredentialStationFailure ->
                (if (error.reason == MobileCredentialStationFailure.CONFLICT) STALE else UNAVAILABLE) to text(error)
            error is CancellationException || (error as? MobileDeviceIdentityFailure)?.reason == "context_changed" ->
                CONTEXT_CHANGED to "Open the page again."
            else -> UNAVAILABLE to if (saving) "The change wasn’t saved. Try again." else "The list didn’t load."
        }

        private fun text(failure: MobileCredentialFailure): String = when (failure.reason) {
            MobileCredentialFailure.KEYSTORE_UNREADABLE -> "This phone's credential keys are unreadable. They were kept; nothing was changed."
            MobileCredentialFailure.NOT_MANAGER -> "This phone can't sign Atem credentials: ${failure.detail}"
            MobileCredentialFailure.WITHHELD -> "The Station holds no credentials, but this phone already saw directory " +
                "${failure.floor ?: 0uL}. The Station may be withholding them; nothing was changed."
            MobileCredentialFailure.STALE -> "The Station's credentials are older than this phone's record (${failure.detail}). Nothing was changed."
            MobileCredentialFailure.INVALID_STATION -> "The Station's credentials didn't verify (${failure.detail}). Nothing was trusted or changed."
            MobileCredentialFailure.TAKEOVER_REQUIRED -> "Another manager, or an earlier setup of this phone, wrote this account's " +
                "credentials. This phone doesn't hold their keys."
            MobileCredentialFailure.WAITING_FOR_KEYS -> "This device is waiting for the credential keys from another manager of this " +
                "account. Nothing was changed."
            MobileCredentialFailure.LOCAL_PROJECT -> "A local project (no Git remote) has no credential scope. Use Global, or a project with a remote."
            MobileCredentialFailure.INVALID_PROJECT -> "Enter a Git remote or a project key such as github.com/owner/repo."
            MobileCredentialFailure.INVALID_NAME -> "Use a name of 1 to 64 letters, digits, '.', '_' or '-', starting with a letter or digit."
            MobileCredentialFailure.INVALID_VALUE -> "Enter a value of 1 to 65,536 bytes with no NUL character."
            MobileCredentialFailure.INVALID_URL -> "ANTHROPIC_BASE_URL must be an https:// URL with a DNS host name, and no user info, query or fragment."
            MobileCredentialFailure.NOT_FOUND -> "That credential no longer exists. Refresh and try again."
            MobileCredentialFailure.NO_SCOPE -> "That scope no longer exists. Refresh and try again."
            MobileCredentialFailure.KEYS_TOO_LARGE -> MobileCredentialFollow.KEYS_TOO_LARGE
            MobileCredentialFailure.CANCELLED -> "Authentication was cancelled. Nothing was changed."
            MobileCredentialFailure.STATION_KEPT_CHANGING -> "The Station's credentials kept changing while saving. Refresh and try again."
            else -> failure.detail
        }

        private fun text(failure: MobileCredentialStationFailure): String = when (failure.reason) {
            MobileCredentialStationFailure.UNAUTHORIZED -> "Sign in to Agora.Build again."
            MobileCredentialStationFailure.NOT_FOUND -> "This Station doesn't hold this account's device list for your sign-in."
            MobileCredentialStationFailure.TOO_LARGE -> "This change is too large for one Station commit."
            MobileCredentialStationFailure.RATE_LIMITED -> "The Station is rate limiting credential requests. Retry in a moment."
            MobileCredentialStationFailure.UNAVAILABLE -> "The Station's credentials store is unavailable. Retry later."
            MobileCredentialStationFailure.INVALID_RESPONSE -> "The Station returned credential data that could not be read. Nothing was trusted from it."
            MobileCredentialStationFailure.INSECURE_URL -> "Credentials need an HTTPS Station, or a local loopback one."
            MobileCredentialStationFailure.CONFLICT -> "The Station's credentials changed (${failure.detail})."
            MobileCredentialStationFailure.REJECTED -> "The Station refused a credential statement: ${failure.detail}"
            else -> "The Station refused the request (${failure.status ?: 0}${if (failure.detail.isEmpty()) "" else ": " + failure.detail})."
        }
    }
}

/**
 * The Connections page's calls, answered as the Mac's page is: Agora Console's projects come from the Portal, and what
 * is chosen for them is kept in Atem's credentials. The answers are the page's own JSON.
 */
internal class MobileConnectionsPage(private val store: MobileCredentialStore, private val portal: MobileAgoraPortal) {
    /** Agora Console's projects now. Null while Agora Console isn't connected on the Portal. */
    private suspend fun projects(): List<MobileAgoraPortal.Project>? = try {
        val agora = portal.connection()
        if (agora.ready && agora.connected && agora.reconnect != true) portal.projects() else null
    } catch (failure: MobileAgoraPortalFailure) {
        if (failure.reason != MobileAgoraPortalFailure.CONNECT_AGORA) throw failure
        null
    }

    /** A project's key by its App ID, which is its item's id: its certificate now, an empty one when it has none. */
    private suspend fun key(appId: String, projects: List<MobileAgoraPortal.Project>): MobileAgoraKey {
        val project = projects.firstOrNull { it.appId == appId }
            ?: throw MobileAgoraPortalFailure(MobileAgoraPortalFailure.INVALID_RESPONSE)
        return MobileAgoraKey(project.appId, portal.certificate(project.projectId, project.appId).orEmpty())
    }

    /** The name of the Agora project with this App ID. */
    suspend fun projectName(appId: String): String? = projects()?.firstOrNull { it.appId == appId }?.name

    /** An Agora project's key by its [reference]. */
    suspend fun key(reference: String): MobileAgoraKey {
        val projects = projects() ?: throw MobileAgoraPortalFailure(MobileAgoraPortalFailure.CONNECT_AGORA)
        val project = projects.firstOrNull { project -> store.reference("Agora", project.name)?.let { store.same(it, reference) } == true }
            ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
        return key(project.appId, projects)
    }

    /**
     * `accountConnections`: `{connections, revision}`. Agora Console's connection with what is saved for it, and no
     * connection while Agora Console isn't connected. The saved certificates are brought up to date on the way with
     * nobody asked; when that fails, the page still reads.
     */
    suspend fun read(): Map<String, Any?> {
        val projects = projects()
        val agora = MobileAccountConnection.agora(projects.orEmpty())
        var read = store.read(agora)
        if (projects != null) {
            val updated = try {
                store.update(listOf(agora)) { key(it, projects) }
            } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { 0 }
            if (updated > 0) read = store.read(agora)
        }
        // The page's revision is a string, so the empty one says there is none yet.
        return mapOf("connections" to if (projects == null) emptyList() else listOf(read.first.json()),
            "revision" to read.second.orEmpty())
    }

    /** `saveAccountConnections`: the page's choices as one commit, based on the `revision` it read. */
    suspend fun save(connections: List<MobileAccountConnection>, names: MobileConnectionNames, revision: String) {
        var projects: List<MobileAgoraPortal.Project>? = null
        store.save(connections, names, revision.ifEmpty { null }) { id ->
            key(id, projects ?: portal.projects().also { projects = it })
        }
    }

    companion object {
        /** This phone has no Portal permission yet: the page offers Continue to Agora.Build. */
        const val NEEDS_CONSENT = "needs_consent"
        const val NEEDS_CONSENT_TEXT = "Allow Astation to read your Agora projects and their certificates in Agora.Build Portal."

        /**
         * Why a read or a save ([saving]) didn't go through, as the gateway's code and the text the page shows: the
         * store's, and for the Portal the Mac's sentences.
         */
        fun failure(error: Throwable, saving: Boolean): Pair<String, String> = when {
            error is MobileAgoraPortalFailure -> MobileCredentialStore.UNAVAILABLE to when (error.reason) {
                MobileAgoraPortalFailure.SIGN_IN_REQUIRED -> "Sign in to Agora.Build again."
                MobileAgoraPortalFailure.CONNECT_AGORA -> "Connect or reconnect Agora Console through Agora.Build, then try again."
                MobileAgoraPortalFailure.PERMISSION -> "Agora.Build has not granted the requested project or certificate access. " +
                    "Sign in again with the required permissions."
                MobileAgoraPortalFailure.UNAVAILABLE -> "Agora projects are unavailable. Check your Agora.Build connection and try again."
                else -> "The Agora.Build service returned an invalid project response."
            }
            error is MobileLoginFailure && error.code == "changed" -> MobileCredentialStore.CONTEXT_CHANGED to "Open the page again."
            error is MobileLoginFailure -> MobileCredentialStore.UNAVAILABLE to error.message.orEmpty()
            else -> MobileCredentialStore.failure(error, saving)
        }
    }
}
