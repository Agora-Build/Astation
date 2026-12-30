package build.agora.astation_mobile

import java.text.Normalizer
import uniffi.atem_client_ffi.CredAgentTools
import uniffi.atem_client_ffi.CredShownTool
import uniffi.atem_client_ffi.CredToolsEntry
import uniffi.atem_client_ffi.CredToolsKind
import uniffi.atem_client_ffi.CredToolsRefusal

// The Agent Tools page's store, as native-remote's RemoteAgentTools: what agents know from their start, one row of
// Atem's own beside the list of names. Its values are the page's own, in the JSON `mobile/lib/src/agent_tool.dart`
// writes. The core knows the built-in ones and decides every rule, and whether the owner confirms a save.

/** A tool agents may use on their host, or a rule for how they work with each other, as a page saves it. */
internal data class MobileAgentTool(val id: String, val kind: CredToolsKind, val on: Boolean,
    /** Where it applies. */
    val places: List<MobileConnectionPlace>, val name: String = "",
    /** The program that has to be on a host. Null for a rule, and for what Atem does itself. */
    val command: String? = null,
    /** What agents read. Null for a built-in one's own words. */
    val text: String? = null) {

    companion object {
        /** The page's entry, as `AgentTool.toJson` writes it. Null for another shape. */
        fun parse(value: Any?): MobileAgentTool? {
            val json = value as? Map<*, *> ?: return null
            val texts = listOf("name", "command", "text").map { json[it] }
            if (texts.any { it != null && it !is String }) return null
            val (name, command, text) = texts
            return MobileAgentTool(json["id"] as? String ?: return null,
                CredToolsKind.entries.find { it.name.lowercase() == json["kind"] } ?: return null, json["on"] as? Boolean ?: return null,
                (json["places"] as? List<*> ?: return null).map { MobileConnectionPlace.parse(it) ?: return null },
                name as String? ?: "", command as String?, text as String?)
        }

        fun json(shown: CredShownTool): Map<String, Any?> = mapOf("id" to shown.id, "kind" to shown.kind.name.lowercase(),
            "builtIn" to shown.builtIn, "textChanged" to shown.textChanged, "on" to shown.on,
            "places" to shown.scopes.mapNotNull { MobileConnectionPlace.of(it)?.json() }, "name" to shown.name) +
            (shown.command?.let { mapOf("command" to it) } ?: emptyMap()) + (shown.text?.let { mapOf("text" to it) } ?: emptyMap())
    }
}

/** Why agent tools can't be saved: the core's code, and the entry it is about, by its place among those of its kind. */
internal class MobileToolsRefusal(refusal: CredToolsRefusal) : Exception("Agent tools: ${refusal.code}") {
    val details: Map<String, Any?> = mapOf("code" to refusal.code.name.lowercase(), "kind" to refusal.kind?.name?.lowercase(),
        "index" to refusal.index?.toInt())
}

/** What this app says of agent tools that a newer one saved. */
internal const val TOOLS_NEED_UPDATE = "Update Astation to see and change these."

/**
 * `agentTools`: `{revision, version, needsUpdate, entries}`, the rules and the tools each in their order. `version` is
 * the saved row's, 0 while nothing is saved. With `needsUpdate` a newer app saved what this one can't read.
 */
internal suspend fun MobileCredentialStore.agentTools(): Map<String, Any> {
    val read = custodian.toolsRead()
    return mapOf("revision" to read.counter?.toString().orEmpty(), "version" to read.version.toLong(), "needsUpdate" to (read.tools == null),
        "entries" to read.tools?.let(core::toolsEffective).orEmpty().map(MobileAgentTool::json))
}

/**
 * `saveAgentTools`: the whole list in its order, based on the [revision] it was read at; when the account's credentials
 * changed since, it throws [MobileCredentialStaleRevision]. What the core refuses throws [MobileToolsRefusal] before
 * anything is signed. The core asks the owner only for new words and a new entry.
 */
internal suspend fun MobileCredentialStore.saveAgentTools(entries: List<MobileAgentTool>, revision: String?) {
    val read = custodian.toolsRead()
    if (revision != read.counter?.toString()) throw MobileCredentialStaleRevision()
    val before = read.tools ?: throw MobileCredentialFailure(MobileCredentialFailure.REFUSED, TOOLS_NEED_UPDATE)
    val tools = toolsRow(entries)
    core.toolsCheck(tools)?.let { throw MobileToolsRefusal(it) }
    if (core.toolsEffective(tools) == core.toolsEffective(before)) return
    val counter = if (custodian.finish() == null) read.counter else custodian.toolsRead().counter
    custodian.apply(tools, counter)
}

/** The entries as Atem's row. A built-in one has only its tick and its places, and its words where the owner's aren't the core's. */
private fun MobileCredentialStore.toolsRow(entries: List<MobileAgentTool>): CredAgentTools {
    val builtIn = core.toolsBuiltIn().associateBy { it.id }
    fun written(kind: CredToolsKind) = entries.filter { it.kind == kind }.map { entry ->
        val scopes = entry.places.map(::scope)
        val text = entry.text?.let(::oneLine)
        val known = builtIn[entry.id]
        if (known != null) CredToolsEntry(entry.id, entry.on, scopes, null, null, text.takeIf { known.text != null && it != known.text })
        else CredToolsEntry(entry.id.ifEmpty { "my-" + MobileManagerCoding.hex(MobileCredentialCustodian.secureRandom(6)) }, entry.on, scopes,
            oneLine(entry.name), entry.command?.trim(), text)
    }
    return CredAgentTools(written(CredToolsKind.TOOL), written(CredToolsKind.RULE))
}

/** Typed words as the row holds them: NFC, trimmed, and a space for a line break. */
private fun oneLine(text: String): String = Normalizer.normalize(
    text.split(Regex("[\\n\\r\\u000B\\u000C\\u0085\\u2028\\u2029]")).map { it.trim() }.filter { it.isNotEmpty() }.joinToString(" "),
    Normalizer.Form.NFC)
