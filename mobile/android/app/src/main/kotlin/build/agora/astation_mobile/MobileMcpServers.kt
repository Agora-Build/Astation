package build.agora.astation_mobile

import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredField
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredMcpRefusal
import uniffi.atem_client_ffi.CredScope

// The account's MCP servers, as native-remote's RemoteMcpServers: each is a connection `MCP:<name>` with a row in every
// place it is ticked for. Its values are the page's own, in the JSON `mobile/lib/src/mcp_server.dart` writes. The core
// decides every rule, and whether the owner confirms a save.

/** One of the keys that go to a server: a header, a variable of its command, or what follows its address's `?` (with no name). */
internal data class MobileMcpKey(val kind: Kind, val name: String,
    /** A new value. Null keeps the stored one, and a read never has one. */
    val value: String? = null) {
    enum class Kind(val wire: String, val member: String) { HEADER("header", "headers"), VARIABLE("variable", "env"), QUERY("query", "query") }

    /** Never the value. */
    override fun toString() = "MobileMcpKey(${kind.wire} $name)"

    fun json(): Map<String, Any?> = mapOf("kind" to kind.wire, "name" to name) + (value?.let { mapOf("value" to it) } ?: emptyMap())

    companion object {
        fun parse(value: Any?): MobileMcpKey? {
            val json = value as? Map<*, *> ?: return null
            val text = json["value"]
            if (text != null && text !is String) return null
            return MobileMcpKey(kind(json["kind"]) ?: return null, json["name"] as? String ?: return null, text as String?)
        }

        fun kind(name: Any?): Kind? = Kind.entries.find { it.wire == name }
    }
}

/** A tool server that the owner typed, for agents to connect to. */
internal data class MobileMcpServer(
    /** Atem's reference to it. Null for a new one. */
    val ref: String?, val name: String, val on: Boolean, val places: List<MobileConnectionPlace>,
    /** Its address, else its [command]. */
    val url: String? = null, val command: String? = null, val args: List<String> = emptyList(), val keys: List<MobileMcpKey> = emptyList()) {

    fun json(): Map<String, Any?> = mapOf("ref" to ref, "name" to name, "on" to on, "places" to places.map { it.json() }, "url" to url,
        "command" to command).filterValues { it != null } + mapOf("args" to args, "keys" to keys.map { it.json() })

    companion object {
        private const val SERVICE = "MCP"

        fun reference(name: String) = "$SERVICE:$name"

        /** The name of the MCP server that a reference is to, and null for any other reference. */
        fun name(reference: String): String? =
            if (reference.startsWith("$SERVICE:", ignoreCase = true)) reference.substring(SERVICE.length + 1) else null

        /** What the owner reads for a reference: "MCP server GitHub", and any other by itself. */
        fun label(reference: String): String = name(reference)?.let { "MCP server $it" } ?: reference

        /** The page's server, as `McpServer.toJson` writes it. Null for another shape. */
        fun parse(value: Any?): MobileMcpServer? {
            val json = value as? Map<*, *> ?: return null
            val texts = listOf("ref", "url", "command").map { json[it] }
            if (texts.any { it != null && it !is String }) return null
            val (ref, url, command) = texts
            return MobileMcpServer(ref as String?, json["name"] as? String ?: return null, json["on"] as? Boolean ?: return null,
                (json["places"] as? List<*> ?: return null).map { MobileConnectionPlace.parse(it) ?: return null }, url as String?,
                command as String?, (json["args"] as? List<*> ?: return null).map { it as? String ?: return null },
                (json["keys"] as? List<*> ?: return null).map { MobileMcpKey.parse(it) ?: return null })
        }
    }
}

/**
 * Why an MCP server can't be saved or read from pasted settings: the core's code, and the member, the header or the
 * variable it is about. Never a value.
 */
internal class MobileMcpRefusal(val code: String, member: String? = null, name: String? = null) : Exception("MCP server: $code") {
    constructor(refusal: CredMcpRefusal) : this(refusal.code.name.lowercase(), refusal.member, refusal.name)

    val details: Map<String, Any?> = mapOf("code" to code, "member" to member, "name" to name)
}

/** A server's connection: its members, of which the arguments, the headers and the variables are JSON as text. */
private data class McpFields(val shown: Map<String, String>, val secret: Map<String, String>) {
    constructor(shown: List<CredField>, secret: List<CredField>) :
        this(shown.associate { it.name to it.value }, secret.associate { it.name to it.value })

    val publicFields get() = fields(shown)
    val secretFields get() = fields(secret)
    private fun fields(members: Map<String, String>) = members.toSortedMap().map { (name, value) -> CredField(name, value) }

    fun content(sessions: List<String> = emptyList()): CredContent = CredContent.Connection(publicFields, secretFields, sessions)

    val args: List<String> get() = shown["args"]?.let { text ->
        json { JSONArray(text).let { list -> (0 until list.length()).map(list::getString) } }
    }.orEmpty()

    fun values(kind: MobileMcpKey.Kind): Map<String, String> {
        val text = secret[kind.member] ?: return emptyMap()
        return if (kind == MobileMcpKey.Kind.QUERY) mapOf("" to text)
            else json { JSONObject(text).let { values -> values.keys().asSequence().associateWith(values::getString) } }.orEmpty()
    }

    /** The keys with their values, by name. */
    val keys: List<MobileMcpKey> get() = MobileMcpKey.Kind.entries.flatMap { kind ->
        values(kind).toSortedMap(compareBy<String>({ it.lowercase() }, { it })).map { (name, value) -> MobileMcpKey(kind, name, value) }
    }

    companion object {
        private fun <T> json(read: () -> T): T? = try { read() } catch (_: JSONException) { null }

        fun of(content: CredContent): McpFields = (content as? CredContent.Connection)?.let { McpFields(it.publicFields, it.secretFields) }
            ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)

        /** The members of a page's [server]. A key with no value has the one that [stored] holds. */
        fun of(server: MobileMcpServer, stored: McpFields?, core: MobileCredentialCore): McpFields {
            val shown = mutableMapOf<String, String>()
            val secret = mutableMapOf<String, String>()
            server.url?.let { typed ->
                val address = core.mcpSplitAddress(typed.trim())
                address.refusal?.let { throw MobileMcpRefusal(it) }
                address.url?.let { shown["url"] = it }
                address.query?.let { secret["query"] = it }
            }
            server.command?.let { shown["command"] = it }
            // What didn't change keeps its text: the core compares a tick's members byte by byte.
            if (server.args.isNotEmpty()) shown["args"] = stored?.shown?.get("args").takeIf { server.args == stored?.args }
                ?: MobileManagerCoding.jcs(server.args)
            if (!server.on) shown["off"] = "1"
            for (kind in MobileMcpKey.Kind.entries) {
                val old = stored?.values(kind).orEmpty()
                val keys = server.keys.filter { it.kind == kind }.map { key ->
                    key.name to (key.value ?: old[key.name] ?: throw MobileCredentialFailure(MobileCredentialFailure.INVALID_VALUE))
                }
                if (keys.isEmpty()) continue
                // One typed with the address takes the place of the stored one.
                if (kind == MobileMcpKey.Kind.QUERY) secret.putIfAbsent(kind.member, keys.first().second)
                else secret[kind.member] = stored?.secret?.get(kind.member).takeIf { keys.size == old.size && keys.all { (name, value) -> old[name] == value } }
                    // A name that is there twice is the core's to refuse.
                    ?: keys.joinToString(",", "{", "}") { (name, value) -> MobileManagerCoding.jcs(name) + ":" + MobileManagerCoding.jcs(value) }
            }
            return McpFields(shown, secret)
        }
    }
}

/**
 * `readMcpSettings`: the settings that a server's own instructions print, read for the form. Its keys have their
 * values, so nothing logs or keeps it.
 */
internal fun MobileCredentialCore.mcpPasted(text: String): Map<String, Any?> {
    val pasted = mcpReadPasted(text)
    return mapOf("servers" to pasted.servers.map { server ->
        val fields = McpFields(server.publicFields, server.secretFields)
        mapOf("name" to server.name, "nameRefusal" to server.nameRefusal?.name?.lowercase(), "url" to fields.shown["url"],
            "command" to fields.shown["command"], "args" to fields.args, "keys" to fields.keys.map { it.json() },
            "refusal" to server.refusal?.let { MobileMcpRefusal(it).details })
    }, "refusal" to pasted.refusal?.let { MobileMcpRefusal(it).details })
}

/** The account's MCP servers with their keys' names, in the order they were added, and the revision of the read. */
internal suspend fun MobileCredentialStore.mcpServers(): Pair<List<MobileMcpServer>, String?> {
    val overview = readable()
    val entries = overview.names.entries.filter { MobileMcpServer.name(it.reference) != null && it.scopes.isNotEmpty() }
    val contents = custodian.contents(entries.map { it.scopes.first() to it.reference })
    return entries.zip(contents).map { (entry, content) ->
        val fields = McpFields.of(content)
        MobileMcpServer(entry.reference, checkNotNull(MobileMcpServer.name(entry.reference)), "off" !in fields.shown,
            entry.scopes.mapNotNull(MobileConnectionPlace::of), fields.shown["url"], fields.shown["command"], fields.args,
            fields.keys.map { it.copy(value = null) })
    } to revision(overview)
}

/**
 * Saves a server, new or in place of the one its `ref` is to, as one commit. A key with no value keeps the stored one,
 * and one that is left out goes. [revision] is the read that it is based on: when the account's credentials changed
 * since, it throws [MobileCredentialStaleRevision]. What the core refuses throws [MobileMcpRefusal] before anything is
 * signed. A change of `on` alone is the core's routine: the owner isn't asked.
 */
internal suspend fun MobileCredentialStore.saveMcpServer(server: MobileMcpServer, revision: String?) {
    var overview = readable()
    if (revision != revision(overview)) throw MobileCredentialStaleRevision()
    val name = server.name.trim()
    var old = server.ref?.let { mcpEntry(it, overview) }
    val stored = old?.let { entry -> entry.scopes.firstOrNull()?.let { McpFields.of(custodian.content(it, entry.reference)) } }
    val fields = McpFields.of(server, stored, core)
    core.mcpCheck(name, fields.publicFields, fields.secretFields)?.let { throw MobileMcpRefusal(it) }
    val seen = core.mcpAgentName(name)
    if (overview.names.entries.any { entry ->
        entry.reference != old?.reference && MobileMcpServer.name(entry.reference)?.let(core::mcpAgentName) == seen
    }) throw MobileMcpRefusal("name_twice")
    var scopes = server.places.map(::scope).distinct()
    custodian.finish()?.let { gone ->
        overview = readable()
        scopes = scopes - gone.toSet()
        old = old?.let { mcpEntry(it.reference, overview) }
    }
    if (scopes.isEmpty()) throw MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)

    val entry = old
    // The name as it was typed, unless it is the entry's.
    val reference = entry?.reference?.takeIf { MobileMcpServer.name(it) == name } ?: MobileMcpServer.reference(name)
    val had = entry?.scopes.orEmpty()
    val sessions = entry?.let { sessionScopes(it, overview) }.orEmpty()
    val renamed = entry != null && !same(entry.reference, reference)
    val written = fields != stored || reference != entry?.reference
    val rows = mutableListOf<MobileCredentialChange>()
    // A connection's rows are written together with one content.
    if (written || scopes.any { it !in had }) scopes.mapTo(rows) { MobileCredentialChange.Put(it, reference, fields.content()) }
    if (entry != null) {
        // The rows for some sessions there, which they keep.
        if (written) for (scope in sessions - scopes.toSet()) {
            val held = (custodian.content(scope, entry.reference) as? CredContent.Connection)?.sessions.orEmpty()
            rows += MobileCredentialChange.Put(scope, reference, fields.content(held))
        }
        (if (renamed) had + sessions else had - scopes.toSet()).mapTo(rows) { MobileCredentialChange.Delete(it, entry.reference) }
    }
    // The list says who can use it, not what it is, so a tick leaves the list alone.
    if (reference != entry?.reference || scopes.toSet() != had.toSet()) {
        val list = overview.names
        val next = CredListEntry(reference, null, entry?.description.orEmpty(), scopes)
        rows += MobileCredentialChange.Names(list.copy(
            entries = if (entry == null) list.entries + next else list.entries.map { if (it.reference == entry.reference) next else it },
            defaults = if (renamed) list.defaults.filterNot { same(it.reference, checkNotNull(entry).reference) } else list.defaults))
    }
    if (rows.isNotEmpty()) custodian.apply(rows, read = overview)
}

/** A new [value] for one of a server's keys, everywhere the server is. [revision] as for a save. */
internal suspend fun MobileCredentialStore.changeMcpKey(ref: String, kind: MobileMcpKey.Kind, name: String, value: String, revision: String?) {
    val (servers, read) = mcpServers()
    if (revision != read) throw MobileCredentialStaleRevision()
    val server = servers.firstOrNull { same(checkNotNull(it.ref), ref) && it.keys.any { key -> key.kind == kind && key.name == name } }
        ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
    saveMcpServer(server.copy(keys = server.keys.map { if (it.kind == kind && it.name == name) it.copy(value = value) else it }), revision)
}

/** Deletes a server with its keys, everywhere. [revision] as for a save. */
internal suspend fun MobileCredentialStore.deleteMcpServer(ref: String, revision: String?) {
    var overview = readable()
    if (revision != revision(overview)) throw MobileCredentialStaleRevision()
    // Deleting makes the room that replacing the keys waits for.
    try { if (custodian.finish() != null) overview = readable() } catch (failure: MobileCredentialFailure) {
        if (failure.reason != MobileCredentialFailure.KEYS_TOO_LARGE) throw failure
    }
    val entry = mcpEntry(ref, overview)
    val list = overview.names
    val rows: List<MobileCredentialChange> = (entry.scopes + sessionScopes(entry, overview)).map { scope: CredScope ->
        MobileCredentialChange.Delete(scope, entry.reference)
    }
    custodian.apply(rows + MobileCredentialChange.Names(list.copy(entries = list.entries - entry,
        defaults = list.defaults.filterNot { same(it.reference, entry.reference) })), read = overview)
}

private fun MobileCredentialStore.mcpEntry(ref: String, overview: MobileCredentialOverview): CredListEntry =
    overview.names.entries.firstOrNull { MobileMcpServer.name(ref) != null && same(it.reference, ref) }
        ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
