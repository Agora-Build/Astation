package build.agora.astation_mobile

import android.util.Log
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.RowScopeData

/**
 * The Memory and Vaults pages' store: the account's facts and vaults on the Station, sealed under the account key
 * (Atem's memory-and-vault-scopes.md). [device] is this manager, [key] the account key to seal with, and [held] every
 * one this phone has to open with. [name] is a host's or device's name, null without one.
 */
internal class MobileRowsStore(private val http: MobileRowsHTTP, private val device: String, private val key: AccountKey,
    private val held: List<AccountKey>, private val name: (String) -> String?, private val core: MobileRowsCore = MobileRowsCore(),
    private val now: () -> Long = System::currentTimeMillis, private val log: (String) -> Unit = { Log.w("AstationMemory", it) }) {

    /** A listed vault with its summary opened, null when it doesn't open. */
    private class Vault(val row: MobileVaultRow, val summary: String?)

    /**
     * Every fact or vault on the account, in every scope. One that doesn't open, or whose repo has no name, is left
     * out and logged. [whenText] says a time (milliseconds since the Unix epoch): "at 21:40".
     */
    suspend fun items(kind: MobileScopedItem.Kind, whenText: (Long) -> String): List<MobileScopedItem> {
        val vaults = vaults()
        val repos = repos(vaults)
        fun item(id: String, scope: RowScopeData, text: String?, detail: String): MobileScopedItem? {
            val place = place(scope, repos)
            if (text == null || place == null) {
                log("Left out ${kind.wire} $id: " + if (text == null) "it doesn't open" else "its repo has no name")
                return null
            }
            return MobileScopedItem(id, kind, text, detail = detail, scope = place)
        }
        return if (kind == MobileScopedItem.Kind.VAULT)
            vaults.filterNot(::isDirectory).mapNotNull { vault ->
                item(vault.row.id, vault.row.scope, vault.summary?.ifBlank { "Untitled vault" }, detail(vault.row, whenText))
            }
        else facts().mapNotNull { fact -> item(fact.id, fact.scope, readable { text(fact) }, detail(fact, whenText)) }
    }

    /** One change, saved at once: memory and vaults ask for no device check. */
    suspend fun save(change: MobileScopedChange) =
        if (change.item.kind == MobileScopedItem.Kind.VAULT) saveVault(change) else saveFact(change)

    /**
     * Change Scope to Global of everything in [project]: its facts, its vaults and its skills. Throws at the first that
     * can't be moved. What moved before it stays in Global, and doing it again moves the rest.
     */
    suspend fun moveToGlobal(project: String) {
        val from = core.project(project)
        val global = core.global()
        moveFacts(facts().filter { it.scope == from }, global)
        for (vault in http.vaults()) if (vault.scope == from) http.setScope(vault.id, global)
        moveSkills(from, global)
    }

    /**
     * Every row still under an older account key sealed again under [key], before its `on` ([MobileRowReseal]). [kids] are
     * [key]'s, then those of the older keys no `on` has retired: no other one of [held] is used, since a removed device may
     * hold it too. Answers how many rows can't be sealed; [delete] is [MobileRowReseal.run]'s.
     */
    suspend fun reseal(kids: List<String>, delete: Int): Int {
        require(kids.first() == key.kid)
        val keys = held.filter { it.kid in kids }
        return MobileRowReseal(http, core, keys, key.kid, repos(vaults(), keys).values.distinct())
            .run(complete = keys.size == kids.size, delete)
    }

    // Facts

    private suspend fun facts(): List<MobileFactRow> = http.facts().filter { it.valid }

    private fun text(fact: MobileFactRow): String = open(fact.content) { core.openFact(it, fact.id, fact.content) }

    private fun detail(fact: MobileFactRow, whenText: (Long) -> String): String {
        val by = if (fact.machine == device) "on this phone " else name(fact.machine)?.let { "by $it " }.orEmpty()
        // A fact written again in another scope keeps the time it was first saved.
        return "Saved $by${whenText((fact.validAt ?: fact.createdAt) * 1000)}"
    }

    private suspend fun saveFact(change: MobileScopedChange) {
        val item = change.item
        suspend fun stored() = facts().firstOrNull { it.id == item.id } ?: throw MobileRowsFailure(MobileRowsFailure.NOT_FOUND)
        when (change.op) {
            MobileScopedChange.Op.ADD -> http.addFacts(listOf(fact(item.name, scope(item.scope), "medium", "astation", device)))
            MobileScopedChange.Op.MOVE -> moveFacts(listOf(stored()), scope(change.to))
            MobileScopedChange.Op.COPY -> http.addFacts(listOf(copy(stored(), scope(change.to))))
            MobileScopedChange.Op.DELETE -> http.deleteFact(item.id)
            MobileScopedChange.Op.CHANGE_VALUE, MobileScopedChange.Op.MAKE_DEFAULT -> throw IllegalArgumentException()
        }
    }

    /** A new fact, sealed for its own id. */
    private fun fact(text: String, scope: RowScopeData, confidence: String, agent: String, machine: String): Map<String, Any?> {
        val id = UUID.randomUUID().toString()
        val sealed = core.sealFact(key, id, scope, text)
        return sealed.scope.fields() + mapOf("id" to id, "content" to sealed.content, "content_hash" to sealed.contentHash,
            "confidence" to confidence, "source_agent" to agent, "source_machine" to machine, "created_at" to now() / 1000)
    }

    /** The same text as a new fact in [to], still true since when the first was. */
    private fun copy(fact: MobileFactRow, to: RowScopeData): Map<String, Any?> =
        fact(text(fact), to, fact.confidence, fact.agent, fact.machine) + ("valid_at" to (fact.validAt ?: fact.createdAt))

    /** The old facts are outdated only once their copies are stored. One moved to its own scope is its own copy, and stays. */
    private suspend fun moveFacts(facts: List<MobileFactRow>, to: RowScopeData) {
        for (batch in facts.chunked(FACTS)) {
            val stored = http.addFacts(batch.map { copy(it, to) })
            http.invalidateFacts(batch.map { it.id }.zip(stored).filter { (old, new) -> old != new }, now() / 1000)
        }
    }

    // Vaults

    private suspend fun vaults(): List<Vault> = http.vaults().map { row ->
        Vault(row, readable { if (row.summary.isEmpty()) "" else open(row.summary) { core.openSummary(it, row.id, row.summary) } })
    }

    private fun detail(vault: MobileVaultRow, whenText: (Long) -> String): String {
        if (vault.entries == 0L || vault.writtenAt == null) return "No entries yet"
        val by = vault.writer?.let(name)?.let { "by $it " }.orEmpty()
        return (if (vault.entries == 1L) "1 entry" else "${vault.entries} entries") + " · last written $by${whenText(vault.writtenAt)}"
    }

    private suspend fun saveVault(change: MobileScopedChange) {
        val item = change.item
        when (change.op) {
            MobileScopedChange.Op.ADD -> newVault(item.name, scope(item.scope))
            MobileScopedChange.Op.MOVE -> http.setScope(item.id, scope(change.to))
            MobileScopedChange.Op.COPY -> {
                val vault = vaults().firstOrNull { it.row.id == item.id } ?: throw MobileRowsFailure(MobileRowsFailure.NOT_FOUND)
                val summary = vault.summary ?: throw MobileRowsFailure(MobileRowsFailure.MISSING_KEY)
                val entries = http.entries(item.id).map { text ->
                    if (text.isEmpty()) "" else open(text) { core.openEntry(it, item.id, text) }
                }
                newVault(summary, scope(change.to)) { id -> for (entry in entries) http.write(id, core.sealEntry(key, id, entry)) }
            }
            MobileScopedChange.Op.DELETE -> http.deleteVault(item.id)
            MobileScopedChange.Op.CHANGE_VALUE, MobileScopedChange.Op.MAKE_DEFAULT -> throw IllegalArgumentException()
        }
    }

    /** A new vault with [summary] and what [fill] puts in it, or none: one made only in part is deleted again. */
    private suspend fun newVault(summary: String, scope: RowScopeData, fill: suspend (String) -> Unit = {}): String {
        // Its texts are sealed for the id the Station gives it.
        val id = http.newVault(scope)
        try {
            if (summary.isNotEmpty()) http.setSummary(id, core.sealSummary(key, id, summary))
            fill(id)
        } catch (error: Exception) {
            withContext(NonCancellable) { runCatching { http.deleteVault(id) } }
            throw error
        }
        return id
    }

    // Skills

    /** A skill has no page here, so only its project's memory moving takes it along. */
    private suspend fun moveSkills(from: RowScopeData, to: RowScopeData) {
        val newest = http.skills { it == from }.groupBy { it.scope to it.name }.mapValues { (_, versions) -> versions.maxBy { it.version } }
        for (skill in newest.values) {
            if (skill.scope != from || skill.deleted) continue
            val sealed = skill.files ?: throw MobileRowsFailure(MobileRowsFailure.INVALID_RESPONSE)
            val files = if (sealed.isEmpty()) emptyList()
                else open(sealed.keys.first()) { core.openSkill(it, from, skill.name, skill.version, sealed) }
            // A deleted version counts too: the Station takes only the one after the newest.
            val base = newest[to to skill.name]?.version ?: 0
            val copy = try { core.sealSkill(key, to, skill.name, base + 1, files) } finally { files.forEach { it.bytes.fill(0) } }
            http.pushSkill(to.fields() + mapOf("name" to skill.name, "version" to base + 1, "files" to copy.files,
                "content_hash" to copy.contentHash, "source_agent" to skill.agent, "source_machine" to skill.machine,
                "created_at" to now() / 1000), base)
            http.deleteSkill(from, skill.name)
        }
    }

    // Scopes and repo names

    /** The Station sees a repo only as a hash. The global vaults with the reserved summary name them, and aren't shown. */
    private fun isDirectory(vault: Vault) = vault.row.scope == core.global() && vault.summary == core.directorySummary()

    /** The repos the directories name, the ones seen on the hosts: each one's name as Git spells it, by its key. */
    suspend fun repoLabels(): Map<String, String> =
        repos(vaults()).values.sortedDescending().associateBy(core::repoKey)

    /**
     * The label of each repo the directories hold, by its hash under every one of [keys]. Of two spellings the lesser
     * counts, the one with capitals: the core's rule within one read.
     */
    private suspend fun repos(vaults: List<Vault>, keys: List<AccountKey> = held): Map<String, String> {
        val names = mutableMapOf<String, String>()
        for (vault in vaults.filter(::isDirectory)) {
            val entries = http.entries(vault.row.id)
            for (key in keys) for ((hash, label) in core.readRepos(key, vault.row.id, entries))
                names.merge(hash, label) { one, other -> minOf(one, other) }
        }
        return names
    }

    private fun place(scope: RowScopeData, repos: Map<String, String>): MobileConnectionPlace? = when (scope.scope) {
        "host" -> MobileConnectionPlace("host", scope.host)
        "project" -> MobileConnectionPlace("project", scope.project)
        "repo" -> repos[scope.repo]?.let { MobileConnectionPlace("repo", core.repoKey(it)) }
        else -> MobileConnectionPlace("global", null)
    }

    /** [place] as a row's scope. A repo's key is in a directory before its first row is saved, so others can name it. */
    private suspend fun scope(place: MobileConnectionPlace?): RowScopeData {
        val id = place?.id.orEmpty()
        return when (place?.scope) {
            "global" -> core.global()
            "host" -> core.host(id)
            "project" -> core.project(id)
            "repo" -> core.repo(key, id).also { scope ->
                val vaults = vaults()
                if (scope.repo !in repos(vaults)) {
                    val directory = vaults.firstOrNull(::isDirectory)?.row?.id ?: newVault(core.directorySummary(), core.global())
                    http.write(directory, core.sealRepo(key, directory, id))
                }
            }
            else -> throw IllegalArgumentException()
        }
    }

    // Texts

    /** What [use] opens of [text] with the account key it names. */
    private fun <T> open(text: String, use: (AccountKey) -> T): T {
        val kid = core.kid(text)
        return use(held.firstOrNull { it.kid == kid } ?: throw MobileRowsFailure(MobileRowsFailure.MISSING_KEY))
    }

    /** Null for a text that doesn't open. */
    private fun readable(open: () -> String): String? =
        try { open() } catch (_: MobileRowsFailure) { null } catch (_: AtemException) { null }

    companion object {
        const val UNAVAILABLE = "memory_unavailable"
        /** The facts one request moves: well under the Station's 64 ops and 2 MB. */
        private const val FACTS = 32

        /** Why a read or a save ([saving]) of [kind] didn't go through, as the gateway's code and the text the page shows. */
        fun failure(error: Throwable, kind: MobileScopedItem.Kind, saving: Boolean): Pair<String, String> {
            val vault = kind == MobileScopedItem.Kind.VAULT
            return when {
                error is MobileRowsFailure -> when (error.reason) {
                    MobileRowsFailure.UNAUTHORIZED -> UNAVAILABLE to "Sign in to Agora.Build again."
                    MobileRowsFailure.UNAVAILABLE -> UNAVAILABLE to "The Station is unavailable. Retry later."
                    MobileRowsFailure.MISSING_KEY -> UNAVAILABLE to "This phone doesn’t hold the account key that " +
                        (if (vault) "a vault" else "memory") + " is sealed with."
                    MobileRowsFailure.OUT_OF_SCOPE -> MobileCredentialStore.STALE to "That host or project isn’t there any more."
                    MobileRowsFailure.NOT_FOUND -> MobileCredentialStore.STALE to
                        "That ${if (vault) "vault" else "fact"} isn’t there any more."
                    else -> UNAVAILABLE to if (saving) "The Station didn’t save the ${if (vault) "vault" else "memory"}. Try again."
                        else "The Station didn’t give the ${if (vault) "vaults" else "memory"}."
                }
                error is CancellationException || (error as? MobileDeviceIdentityFailure)?.reason == "context_changed" ||
                    (error as? MobileLoginFailure)?.code == "changed" -> MobileCredentialStore.CONTEXT_CHANGED to "Open the page again."
                error is MobileLoginFailure -> UNAVAILABLE to error.message.orEmpty()
                else -> UNAVAILABLE to if (saving) "The change wasn’t saved. Try again." else "The list didn’t load."
            }
        }
    }
}
