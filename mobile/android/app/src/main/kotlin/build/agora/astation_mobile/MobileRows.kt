package build.agora.astation_mobile

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.ResealedRowData
import uniffi.atem_client_ffi.RowScopeData
import uniffi.atem_client_ffi.SealedFactData
import uniffi.atem_client_ffi.SealedSkillData
import uniffi.atem_client_ffi.SkillFileData
import uniffi.atem_client_ffi.StoredFactData
import uniffi.atem_client_ffi.StoredSkillData
import uniffi.atem_client_ffi.StoredVaultData
import uniffi.atem_client_ffi.StoredVaultEntryData
import uniffi.atem_client_ffi.factOpen
import uniffi.atem_client_ffi.factReseal
import uniffi.atem_client_ffi.factSeal
import uniffi.atem_client_ffi.fieldKid
import uniffi.atem_client_ffi.repoDirectoryEntrySeal
import uniffi.atem_client_ffi.repoDirectoryRead
import uniffi.atem_client_ffi.repoDirectorySummary
import uniffi.atem_client_ffi.repoKeyOfRemote
import uniffi.atem_client_ffi.rowScopeGlobal
import uniffi.atem_client_ffi.rowScopeHost
import uniffi.atem_client_ffi.rowScopeProject
import uniffi.atem_client_ffi.rowScopeRepo
import uniffi.atem_client_ffi.skillOpen
import uniffi.atem_client_ffi.skillReseal
import uniffi.atem_client_ffi.skillSeal
import uniffi.atem_client_ffi.vaultEntryOpen
import uniffi.atem_client_ffi.vaultEntrySeal
import uniffi.atem_client_ffi.vaultReseal
import uniffi.atem_client_ffi.vaultSummaryOpen
import uniffi.atem_client_ffi.vaultSummarySeal

/**
 * The shared core's part of memory, skills and vaults: every seal, open and keyed hash. Open because a JVM test can't
 * call the core and stands in for it.
 */
internal open class MobileRowsCore {
    open fun kid(text: String): String = fieldKid(text)

    open fun global(): RowScopeData = rowScopeGlobal()
    open fun host(id: String): RowScopeData = rowScopeHost(id)
    open fun project(id: String): RowScopeData = rowScopeProject(id)
    open fun repo(key: AccountKey, repoKey: String): RowScopeData = rowScopeRepo(key.kid, key.k, repoKey)

    open fun sealFact(key: AccountKey, id: String, scope: RowScopeData, content: String): SealedFactData =
        factSeal(key.kid, key.k, id, scope, content)
    open fun openFact(key: AccountKey, id: String, content: String): String = factOpen(key.kid, key.k, id, content)

    open fun sealSkill(key: AccountKey, scope: RowScopeData, name: String, version: Long, files: List<SkillFileData>): SealedSkillData =
        skillSeal(key.kid, key.k, scope, name, version.toULong(), files)
    open fun openSkill(key: AccountKey, scope: RowScopeData, name: String, version: Long, files: Map<String, String>): List<SkillFileData> =
        skillOpen(key.kid, key.k, scope, name, version.toULong(), files)

    open fun sealSummary(key: AccountKey, vault: String, summary: String): String = vaultSummarySeal(key.kid, key.k, vault, summary)
    open fun openSummary(key: AccountKey, vault: String, text: String): String = vaultSummaryOpen(key.kid, key.k, vault, text)
    open fun sealEntry(key: AccountKey, vault: String, content: String): String = vaultEntrySeal(key.kid, key.k, vault, content)
    open fun openEntry(key: AccountKey, vault: String, text: String): String = vaultEntryOpen(key.kid, key.k, vault, text)

    /** The summary of a vault that names repos. */
    open fun directorySummary(): String = repoDirectorySummary()
    open fun sealRepo(key: AccountKey, vault: String, label: String): String = repoDirectoryEntrySeal(key.kid, key.k, vault, label)
    /** The repos' labels in a directory's sealed entries, by the hash under [key] that a `repo` scope carries. */
    open fun readRepos(key: AccountKey, vault: String, entries: List<String>): Map<String, String> =
        repoDirectoryRead(key.kid, key.k, vault, entries).names
    /** The key of a repo's label: its name as Git spells it, in lowercase. */
    open fun repoKey(label: String): String = requireNotNull(repoKeyOfRemote("https://$label"))

    /** A stored row sealed again under the one of [keys] that [kid] names. [keys] never holds a retired key. */
    open fun reseal(keys: List<AccountKey>, kid: String, repoKeys: List<String>, row: StoredFactData): ResealedRowData =
        factReseal(keys, kid, repoKeys, row)
    open fun reseal(keys: List<AccountKey>, kid: String, repoKeys: List<String>, row: StoredSkillData): ResealedRowData =
        skillReseal(keys, kid, repoKeys, row)
    open fun reseal(keys: List<AccountKey>, kid: String, repoKeys: List<String>, row: StoredVaultData): ResealedRowData =
        vaultReseal(keys, kid, repoKeys, row)
}

/** Why a call for memory, skills or vaults failed: its [reason], and the HTTP [status] of a `refused`. */
internal class MobileRowsFailure(val reason: String, val status: Int? = null) : Exception("Memory and vaults: $reason") {
    companion object {
        const val UNAUTHORIZED = "unauthorized"
        const val UNAVAILABLE = "unavailable"
        const val INVALID_RESPONSE = "invalid_response"
        /** This phone doesn't hold the account key a text is sealed under, or the one to seal with. */
        const val MISSING_KEY = "missing_key"
        /** The host or the project of a row's scope isn't on the account any more. */
        const val OUT_OF_SCOPE = "out_of_scope"
        const val NOT_FOUND = "not_found"
        const val REFUSED = "refused"
    }
}

/** A fact as the Station keeps it. Its times are seconds since the Unix epoch. */
internal data class MobileFactRow(val id: String, val scope: RowScopeData, val content: String, val contentHash: String,
    val confidence: String, val agent: String, val machine: String, val createdAt: Long, val validAt: Long?, val deleted: Boolean,
    /** Neither deleted nor outdated. */
    val valid: Boolean)

/** One version of a skill. [files] is null when they aren't sealed. */
internal data class MobileSkillRow(val scope: RowScopeData, val name: String, val version: Long, val files: Map<String, String>?,
    val contentHash: String, val agent: String, val machine: String, val deleted: Boolean)

/** A vault as the Station lists it. [writtenAt] is milliseconds since the Unix epoch. */
internal data class MobileVaultRow(val id: String, val scope: RowScopeData, val summary: String, val entries: Long,
    val writer: String?, val writtenAt: Long?)

/** The four members a row's scope travels as. */
internal fun RowScopeData.fields(): Map<String, Any?> = mapOf("scope" to scope, "host" to host, "project" to project, "repo" to repo)

/**
 * The Station's memory, skill and vault calls (relay-server/README.md), as a manager's app makes them: with the
 * account's sign-in and this device's signature of the path and the body. [sign] is the routine `auth_key` signature of
 * a rows request, [time] milliseconds since the Unix epoch. Open because a device test has no Station to connect to.
 */
internal open class MobileRowsHTTP(private val station: String, private val device: String, private val genesis: String,
    private val sign: (ByteArray) -> ByteArray, private val time: () -> Long = System::currentTimeMillis,
    private val token: suspend () -> String) {

    init { require(MobileDeviceEnrollment.id(device) && MobileDeviceEnrollment.hash(genesis)) }

    /** Every fact, deleted and outdated ones too. One that changes between two pages comes again: the later one counts. */
    suspend fun facts(): Collection<MobileFactRow> {
        val facts = linkedMapOf<String, MobileFactRow>()
        eachFacts { page -> page.associateByTo(facts) { it.id } }
        return facts.values
    }

    /** [facts], a page at a time. */
    suspend fun eachFacts(use: suspend (List<MobileFactRow>) -> Unit) = pages("memory", "memories", PAGE, MEMORY_PAGE, { row ->
        val deleted = row.optBoolean("deleted")
        MobileFactRow(row.getString("id"), scope(row), row.getString("content"), row.getString("content_hash"),
            row.getString("confidence"), row.getString("source_agent"), row.getString("source_machine"), row.getLong("created_at"),
            if (row.isNull("valid_at")) null else row.getLong("valid_at"), deleted, !deleted && row.isNull("invalid_at"))
    }, use)

    /** Adds facts and answers the id each is kept under: an equal fact's, when the Station had one. */
    suspend fun addFacts(facts: List<Map<String, Any?>>): List<String> =
        batch("memory", facts.map { mapOf("op" to "add", "memory" to it) }) {
            it.getString(if (it.isNull("canonical_id")) "id" else "canonical_id")
        }

    /** Marks each fact outdated since [at] (seconds), by its id and the id of the one that replaced it. */
    suspend fun invalidateFacts(replaced: List<Pair<String, String>>, at: Long) {
        if (replaced.isEmpty()) return
        batch("memory", replaced.map { (old, new) ->
            mapOf("op" to "invalidate", "id" to old, "invalid_at" to at, "superseded_by" to new)
        }) {}
    }

    suspend fun deleteFact(id: String) { batch("memory", listOf(mapOf("op" to "delete", "id" to id))) {} }

    /** Every version of every skill. The files of one that [keep] refuses are left out, so they don't fill the memory. */
    suspend fun skills(keep: (RowScopeData) -> Boolean): List<MobileSkillRow> =
        mutableListOf<MobileSkillRow>().also { all -> eachSkills(PAGE, keep) { all.addAll(it) } }

    /** [skills], a page of at most [limit] at a time. */
    suspend fun eachSkills(limit: Int, keep: (RowScopeData) -> Boolean = { true }, use: suspend (List<MobileSkillRow>) -> Unit) =
        pages("skills", "skills", limit, SKILLS_PAGE, { row ->
            val scope = scope(row)
            val files = row.getJSONObject("files").takeIf { keep(scope) && row.getString("files_encoding") == SEALED_FILES }
            MobileSkillRow(scope, row.getString("name"), row.getLong("version"),
                files?.let { all -> all.keys().asSequence().associateWith(all::getString) }, row.getString("content_hash"),
                row.getString("source_agent"), row.getString("source_machine"), row.optBoolean("deleted"))
        }, use)

    /** Adds one version of a skill, the one after [base] (0 for a skill's first). */
    suspend fun pushSkill(skill: Map<String, Any?>, base: Long) {
        batch("skills", listOf(mapOf("op" to "push", "skill" to skill + ("files_encoding" to SEALED_FILES), "base_version" to base))) {}
    }

    suspend fun deleteSkill(scope: RowScopeData, name: String) {
        batch("skills", listOf(mapOf("op" to "delete", "name" to name) + scope.fields())) {}
    }

    /** Every vault, the oldest first. */
    suspend fun vaults(): List<MobileVaultRow> = call("GET", "/api/vault") { text ->
        objects(JSONArray(text)).map { row ->
            MobileVaultRow(row.getString("vault_id"), scope(row), row.getString("summary"), row.getLong("entries"),
                if (row.isNull("last_writer")) null else row.getString("last_writer"),
                if (row.isNull("last_written_at")) null else MobilePortalIntegrations.expiryMillis(row.getString("last_written_at")))
        }
    }

    /** Makes an empty vault with no summary and answers its id, which its texts are sealed for. */
    suspend fun newVault(scope: RowScopeData): String =
        call("POST", "/api/vault", mapOf("summary" to "") + scope.fields()) { JSONObject(it).getString("vault_id") }

    suspend fun setSummary(vault: String, text: String) = call("POST", path(vault) + "/summary", mapOf("text" to text)) {}
    suspend fun setScope(vault: String, scope: RowScopeData) = call("POST", path(vault) + "/scope", scope.fields()) {}
    suspend fun deleteVault(vault: String) = call("DELETE", path(vault)) {}

    /** The current text of each entry, in order. */
    suspend fun entries(vault: String): List<String> = call("GET", path(vault)) { text ->
        objects(JSONArray(text)).sortedBy { it.getLong("entry_no") }.map { it.getString("content") }
    }

    /** Every version of every entry, in the history's order. */
    suspend fun history(vault: String): List<StoredVaultEntryData> =
        call("GET", path(vault), query = "&history=true", maximum = HISTORY) { text ->
            objects(JSONArray(text)).sortedBy { it.getLong("seq") }.map {
                StoredVaultEntryData(it.getInt("entry_no").toUInt(), it.getInt("version").toUInt(), it.getString("content"))
            }
        }

    /** Adds an entry. */
    suspend fun write(vault: String, text: String) = call("POST", path(vault), mapOf("text" to text)) {}

    /** Replaces the texts of a vault that [body], from [MobileRowsCore.reseal], names. */
    suspend fun rewrite(vault: String, body: String) = call("POST", path(vault) + "/encryption", text = body) {}

    /** Sends [ops], each JSON text, in one request of [route]. False when the Station refused one: its row changed since it was read. */
    suspend fun send(route: String, ops: List<String>): Boolean =
        call("POST", "/api/$route/batch", text = ops.joinToString(",", "{\"ops\":[", "]}")) { text ->
            val results = objects(JSONObject(text).getJSONArray("results"))
            require(results.size == ops.size)
            results.all { it.getBoolean("ok") }
        }

    private fun path(vault: String): String {
        require(vaultId.matches(vault))
        return "/api/vault/$vault"
    }

    private fun scope(row: JSONObject) =
        RowScopeData(row.getString("scope"), row.getString("host"), row.getString("project"), row.getString("repo"))

    private fun objects(rows: JSONArray): List<JSONObject> = (0 until rows.length()).map(rows::getJSONObject)

    /** Every row from the first on. The Station names no cursor: a page's highest `seq` is where the next one starts. */
    private suspend fun <T> pages(route: String, member: String, limit: Int, maximum: Int, row: (JSONObject) -> T,
        use: suspend (List<T>) -> Unit) {
        var since = 0L
        while (true) {
            val page = call("GET", "/api/$route", query = "&since=$since&limit=$limit", maximum = maximum) { text ->
                objects(JSONObject(text).getJSONArray(member)).map { it.getLong("seq") to row(it) }
            }
            use(page.map { it.second })
            if (page.size < limit) return
            since = page.maxOf { it.first }.also { if (it <= since) throw MobileRowsFailure(MobileRowsFailure.INVALID_RESPONSE) }
        }
    }

    /** Ops in one request, with what [read] takes of each result. An op the Station refused fails them all, though the others stand. */
    private suspend fun <T> batch(route: String, ops: List<Map<String, Any?>>, read: (JSONObject) -> T): List<T> =
        call("POST", "/api/$route/batch", mapOf("ops" to ops)) { text ->
            val results = objects(JSONObject(text).getJSONArray("results"))
            require(results.size == ops.size)
            results.map { result ->
                if (!result.getBoolean("ok")) throw MobileRowsFailure(if (result.opt("error") == OUT_OF_SCOPE)
                    MobileRowsFailure.OUT_OF_SCOPE else MobileRowsFailure.REFUSED)
                read(result)
            }
        }

    /** One signed call and what [read] makes of its answer. [text] is the body as it is sent. */
    private suspend fun <T> call(method: String, path: String, body: Map<String, Any?>? = null, query: String = "",
        maximum: Int = ANSWER, text: String? = body?.let(MobileManagerCoding::jcs), read: (String) -> T): T {
        val access = token()
        if (access.isEmpty() || !access.all { it.code in 0x21..0x7e }) throw MobileRowsFailure(MobileRowsFailure.UNAUTHORIZED)
        return withContext(Dispatchers.IO) {
            // The device signs the path with its query string and the body exactly as they are sent.
            val target = "$path?id=$device&genesis=$genesis$query"
            val sent = text?.toByteArray(Charsets.UTF_8)
            val headers = MobileRowsRequest.headers(device, genesis, method, target, sent ?: ByteArray(0), time(), sign)
            val (status, bytes) = try { send(method, target, access, headers, sent, maximum) }
                catch (_: IOException) { throw MobileRowsFailure(MobileRowsFailure.UNAVAILABLE) }
            when (status) {
                200 -> try { read(MobileTokenValidator.utf8(bytes)) } catch (refused: MobileRowsFailure) { throw refused }
                    catch (_: Exception) { throw MobileRowsFailure(MobileRowsFailure.INVALID_RESPONSE) }
                401 -> throw MobileRowsFailure(MobileRowsFailure.UNAUTHORIZED)
                404 -> throw MobileRowsFailure(MobileRowsFailure.NOT_FOUND)
                in 400..499 -> throw if (status == 403 && error(bytes) == OUT_OF_SCOPE) MobileRowsFailure(MobileRowsFailure.OUT_OF_SCOPE)
                    else MobileRowsFailure(MobileRowsFailure.REFUSED, status)
                in 500..599 -> throw MobileRowsFailure(MobileRowsFailure.UNAVAILABLE)
                else -> throw MobileRowsFailure(MobileRowsFailure.INVALID_RESPONSE)
            }
        }
    }

    private fun error(answer: ByteArray): Any? = try { JSONObject(String(answer)).opt("error") } catch (_: Exception) { null }

    protected open fun send(method: String, target: String, access: String, headers: Map<String, String>, body: ByteArray?,
        maximum: Int): Pair<Int, ByteArray> {
        val connection = URI(station.trimEnd('/') + target).toURL().openConnection() as HttpURLConnection
        try {
            connection.instanceFollowRedirects = false
            connection.connectTimeout = 10_000
            connection.readTimeout = 20_000
            connection.useCaches = false
            connection.requestMethod = method
            connection.setRequestProperty("Authorization", "Bearer $access")
            headers.forEach(connection::setRequestProperty)
            if (body != null) {
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", "application/json")
                connection.outputStream.use { it.write(body) }
            }
            val status = connection.responseCode
            val bytes = (if (status in 200..299) connection.inputStream else connection.errorStream)?.use { stream ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(16_384)
                while (true) {
                    val count = stream.read(buffer)
                    if (count < 0) break
                    if (output.size() + count > maximum) throw MobileRowsFailure(MobileRowsFailure.INVALID_RESPONSE)
                    output.write(buffer, 0, count)
                }
                output.toByteArray()
            } ?: ByteArray(0)
            return status to bytes
        } finally { connection.disconnect() }
    }

    companion object {
        /** The most rows the Station gives in one page. */
        const val PAGE = 500
        private const val ANSWER = 2 shl 20
        private const val MEMORY_PAGE = 8 shl 20
        private const val SKILLS_PAGE = 32 shl 20
        private const val HISTORY = 32 shl 20
        /** The Station's words for a scope whose host or project isn't live. */
        private const val OUT_OF_SCOPE = "out of scope"
        /** How a skill's sealed files travel. */
        private const val SEALED_FILES = "e1-text"
        private val vaultId = Regex("[A-Za-z0-9_-]{1,64}")
    }
}
