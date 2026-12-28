package build.agora.astation_mobile

import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.ResealedRowData
import uniffi.atem_client_ffi.RowScopeData
import uniffi.atem_client_ffi.StoredFactData
import uniffi.atem_client_ffi.StoredSkillData
import uniffi.atem_client_ffi.StoredVaultData
import uniffi.atem_client_ffi.StoredVaultEntryData

/**
 * The rows no host sealed again under the account key [kid], sealed by this manager before the key's `on`
 * (memory-and-vault-scopes.md, "Changing the account key"). [keys] are that key and the older ones no `on` has retired:
 * a removed device may have forged a row under a retired one, and every host would trust it under the new key.
 * [repoLabels] are the names in the directory of repo names.
 */
internal class MobileRowReseal(private val http: MobileRowsHTTP, private val core: MobileRowsCore, private val keys: List<AccountKey>,
    private val kid: String, private val repoLabels: List<String>) {
    /** The rows nobody can seal: their text doesn't open, or no name has their repo's hash. */
    private val left = mutableSetOf<Any>()
    /** What moves the deleted rows of a repo nobody can name, by the row: nothing but its hash is left of one. */
    private val goneFacts = mutableMapOf<Any, String>()
    private val goneSkills = mutableMapOf<Any, String>()
    /** The Station refused a call, since its row changed after it was read. */
    private var changed = false
    private var deleting = false

    /**
     * Answers how many rows can't be sealed. When there are some, but at most [delete], it deletes them. [complete] is
     * false when this phone lacks one of the older keys: then nobody can say yet that a row can't be sealed.
     */
    suspend fun run(complete: Boolean, delete: Int): Int {
        var left = pass()
        if (left > 0 && !complete) throw MobileRowsFailure(MobileRowsFailure.MISSING_KEY)
        if (left > delete) return left
        if (left > 0) {
            deleting = true
            pass()
            deleting = false
            // What it deleted still has its hash.
            left = pass()
        }
        // Not before: the versions of a deleted skill that somebody can still name go with its last one.
        if (left == 0) {
            send("memory", goneFacts.values.toList(), FACTS, FACT_BYTES)
            send("skills", goneSkills.values.toList(), SKILLS, SKILL_BYTES)
        }
        return left
    }

    private suspend fun pass(): Int {
        repeat(PASSES) {
            for (rows in listOf(goneFacts, goneSkills)) rows.clear()
            left.clear()
            changed = false
            http.eachFacts { page -> send("memory", page.mapNotNull(::fact), FACTS, FACT_BYTES) }
            http.eachSkills(SKILL_PAGE) { page -> send("skills", page.mapNotNull(::skill), SKILLS, SKILL_BYTES) }
            for (vault in http.vaults()) vault(vault)
            if (!changed) return left.size
        }
        throw MobileRowsFailure(MobileRowsFailure.REFUSED)
    }

    private fun fact(row: MobileFactRow): String? =
        op(row.id, resealed { core.reseal(keys, kid, repoLabels, StoredFactData(row.id, row.scope, row.content, row.contentHash)) },
            goneFacts.takeIf { row.deleted }, { mapOf("op" to "rewrite", "id" to row.id, "repo" to standIn(row.scope),
                "content" to "", "content_hash" to "") }) { mapOf("op" to "delete", "id" to row.id) }

    private fun skill(row: MobileSkillRow): String? {
        val files = if (row.deleted) emptyMap() else row.files
        val result = if (files == null) ResealedRowData.UnnamedRepo else resealed {
            core.reseal(keys, kid, repoLabels, StoredSkillData(row.scope, row.name, row.version.toULong(), files, row.contentHash))
        }
        return op(Triple(row.scope, row.name, row.version), result, goneSkills.takeIf { row.deleted }, {
            row.scope.fields() + mapOf("op" to "rewrite", "files_encoding" to "base64", "old_repo" to row.scope.repo,
                "repo" to standIn(row.scope), "name" to row.name, "version" to row.version, "files" to emptyMap<String, String>(),
                "content_hash" to "")
        }) { mapOf("op" to "purge", "name" to row.name, "versions" to listOf(row.version)) + row.scope.fields() }
    }

    /** The hash of a name no repo has, one for each repo without a name. */
    private fun standIn(scope: RowScopeData) = core.repo(keys.first { it.kid == kid }, "deleted.invalid/" + scope.repo.substringAfterLast('.')).repo

    /** The op that a row's [result] asks for. [gone] is where a deleted row waits for its [move]. */
    private fun op(row: Any, result: ResealedRowData, gone: MutableMap<Any, String>?, move: () -> Map<String, Any?>,
        delete: () -> Map<String, Any?>): String? {
        // A row that changes meanwhile comes again.
        left -= row
        gone?.remove(row)
        return when (result) {
            ResealedRowData.Unchanged -> null
            is ResealedRowData.Rewrite -> result.body
            ResealedRowData.UnnamedRepo -> when {
                gone != null -> null.also { gone[row] = MobileManagerCoding.jcs(move()) }
                deleting -> MobileManagerCoding.jcs(delete())
                else -> null.also { left += row }
            }
        }
    }

    private suspend fun vault(row: MobileVaultRow) {
        try {
            val parts = parts(http.history(row.id), Int.MAX_VALUE, VAULT_BYTES) { it.content.length }
            // One without entries still has its summary.
            for (part in parts.ifEmpty { listOf(emptyList()) }) {
                if (resealed(row, part) == ResealedRowData.Unchanged) continue
                // Each body replaces the summary, so it carries the one stored now.
                val stored = http.vaults().firstOrNull { it.id == row.id } ?: return
                when (val result = resealed(stored, part)) {
                    ResealedRowData.Unchanged -> {}
                    is ResealedRowData.Rewrite -> http.rewrite(row.id, result.body)
                    ResealedRowData.UnnamedRepo -> {
                        if (deleting) http.deleteVault(row.id) else left += row.id
                        return
                    }
                }
            }
        } catch (failure: MobileRowsFailure) {
            if (failure.reason != MobileRowsFailure.NOT_FOUND && failure.status != 409) throw failure
            changed = true
        }
    }

    private fun resealed(row: MobileVaultRow, entries: List<StoredVaultEntryData>) =
        resealed { core.reseal(keys, kid, repoLabels, StoredVaultData(row.id, row.scope, row.summary, entries)) }

    /** A row that doesn't open can't be sealed again any more than one whose repo has no name. */
    private fun resealed(seal: () -> ResealedRowData): ResealedRowData = try { seal() } catch (refused: AtemException.Field) {
        if (refused.code == "bad_key" || refused.code == "key_conflict") throw refused
        ResealedRowData.UnnamedRepo
    }

    private suspend fun send(route: String, ops: List<String>, count: Int, size: Int) {
        for (part in parts(ops, count, size, String::length)) if (!http.send(route, part)) changed = true
    }

    /** [all] in its order, in parts of at most [count] and [size]. One larger than [size] goes alone. */
    private fun <T> parts(all: List<T>, count: Int, size: Int, length: (T) -> Int): List<List<T>> {
        val parts = mutableListOf<MutableList<T>>()
        var room = 0
        for (one in all) {
            if (parts.isEmpty() || parts.last().size == count || length(one) > room) {
                parts += mutableListOf<T>()
                room = size
            }
            parts.last() += one
            room -= length(one)
        }
        return parts
    }

    companion object {
        private const val PASSES = 3
        /** Of the Station's 64 ops and 2 MB, 16 ops and 16 MB, and 16 MB, what a host uses too. */
        private const val FACTS = 64
        private const val FACT_BYTES = 3 shl 19
        private const val SKILLS = 16
        private const val SKILL_BYTES = 12 shl 20
        private const val VAULT_BYTES = 3 shl 18
        /** Each version comes with all of its files. */
        private const val SKILL_PAGE = 50
    }
}
