package build.agora.astation_mobile

import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.RowScopeData
import uniffi.atem_client_ffi.SealedFactData
import uniffi.atem_client_ffi.SealedSkillData
import uniffi.atem_client_ffi.SkillFileData

/**
 * Stands in for the core. A sealed text is `e1.`, the kid, the key, then the record and the field it is sealed for and
 * the text; it opens only as the same record and field.
 */
private object RowsCore : MobileRowsCore() {
    private fun hash(key: AccountKey, text: String) =
        "h1.${key.kid}." + MobileManagerCoding.hex(MobileManagerCoding.sha256(key.k + text.toByteArray()))

    private fun head(key: AccountKey, record: String, field: String) = "e1.${key.kid}.${MobileManagerCoding.hex(key.k)}.$record.$field."
    private fun seal(key: AccountKey, record: String, field: String, text: String) =
        if (text.isEmpty()) "" else head(key, record, field) + text
    private fun open(key: AccountKey, record: String, field: String, text: String): String {
        if (text.isEmpty()) return ""
        if (!text.startsWith(head(key, record, field))) throw AtemException.Field("auth_failed", "")
        return text.removePrefix(head(key, record, field))
    }

    private fun record(scope: RowScopeData, name: String, version: Long) = "${scope.scope}:${scope.project}:$name:$version"

    override fun kid(text: String) = Regex("e1\\.([0-9a-f]{8})\\..*", RegexOption.DOT_MATCHES_ALL).matchEntire(text)?.groupValues?.get(1)
        ?: throw AtemException.Field("malformed", "")

    override fun global() = RowScopeData("global", "", "", "")
    override fun host(id: String) = RowScopeData("host", id, "", "")
    override fun project(id: String) = RowScopeData("project", "", id, "")
    override fun repo(key: AccountKey, repoKey: String) = RowScopeData("repo", "", "", hash(key, repoKey))

    override fun sealFact(key: AccountKey, id: String, scope: RowScopeData, content: String) =
        SealedFactData(scope, seal(key, id, "content", content), hash(key, content))
    override fun openFact(key: AccountKey, id: String, content: String) = open(key, id, "content", content)

    override fun sealSkill(key: AccountKey, scope: RowScopeData, name: String, version: Long, files: List<SkillFileData>): SealedSkillData {
        val record = record(scope, name, version)
        return SealedSkillData(files.associate { seal(key, record, "path", it.path) to seal(key, record, "file", String(it.bytes)) },
            hash(key, files.joinToString { it.path + String(it.bytes) }))
    }
    override fun openSkill(key: AccountKey, scope: RowScopeData, name: String, version: Long, files: Map<String, String>): List<SkillFileData> {
        val record = record(scope, name, version)
        return files.map { (path, file) -> SkillFileData(open(key, record, "path", path), open(key, record, "file", file).toByteArray()) }
    }

    override fun sealSummary(key: AccountKey, vault: String, summary: String) = seal(key, vault, "summary", summary)
    override fun openSummary(key: AccountKey, vault: String, text: String) = open(key, vault, "summary", text)
    override fun sealEntry(key: AccountKey, vault: String, content: String) = seal(key, vault, "content", content)
    override fun openEntry(key: AccountKey, vault: String, text: String) = open(key, vault, "content", text)

    override fun directorySummary() = "atem.repos"
    override fun sealRepo(key: AccountKey, vault: String, repoKey: String) = sealEntry(key, vault, repoKey)
    override fun readRepos(key: AccountKey, vault: String, entries: List<String>) = entries.mapNotNull {
        try { openEntry(key, vault, it) } catch (_: AtemException) { null }
    }.associateBy { hash(key, it) }
}

/**
 * The Memory and Vaults pages' store and its Station calls on the JVM, against a loopback Station that keeps rows as
 * relay-server/README.md says. [RowsCore] stands in for the core, which needs a device.
 */
class MobileRowsTest {
    private val genesis = "12".repeat(32)
    private val phone = "dev-phone"
    private val truck = "dev-truck"
    private val genie = "atem-genie"
    private val project = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private val other = "7b1e2c3d-4f5a-4b6c-8d7e-9f0a1b2c3d4e"
    private val atem = "github.com/agora-build/atem"
    private val astation = "github.com/agora-build/astation"
    private val time = 1_798_761_600_000L
    private val seconds = time / 1000
    private val key = AccountKey("0123abcd", ByteArray(32) { 0x55 })
    private val old = AccountKey("4567cdef", ByteArray(32) { 0x66 })
    private val lost = AccountKey("89ab0123", ByteArray(32) { 0x77 })
    private val names = mapOf(truck to "Truck", genie to "Genie")

    private val global = RowsCore.global()
    private val inProject = RowsCore.project(project)
    private val here = MobileConnectionPlace("global", null)
    private val projectPlace = MobileConnectionPlace("project", project)
    private fun repoPlace(repo: String) = MobileConnectionPlace("repo", repo)

    private class Vault(val id: String, var scope: RowScopeData, var summary: String, val entries: MutableList<String> = mutableListOf(),
        val writer: String? = null, val writtenAt: String? = null)

    /** What the Station keeps. */
    private val facts = linkedMapOf<String, JSONObject>()
    private val skills = mutableListOf<JSONObject>()
    private val vaults = mutableListOf<Vault>()
    private var seq = 0L
    /** Answers a call in the Station's place when it gives one. */
    private var instead: (LoopbackStation.Call) -> Pair<Int, String>? = { null }

    private val signed = mutableListOf<ByteArray>()
    private val signature = ByteArray(64) { 1 }
    private val logged = mutableListOf<String>()
    private val station = LoopbackStation { call -> (instead(call) ?: answer(call)).let { (status, text) -> status to text.toByteArray() } }

    @After fun close() = station.close()

    private fun scope(row: JSONObject) =
        RowScopeData(row.getString("scope"), row.getString("host"), row.getString("project"), row.getString("repo"))

    private fun JSONObject.at(scope: RowScopeData) = apply { scope.fields().forEach { (name, value) -> put(name, value) } }

    private fun ops(call: LoopbackStation.Call) = JSONObject(String(call.body)).getJSONArray("ops").let { ops ->
        (0 until ops.length()).map(ops::getJSONObject)
    }

    private fun members(json: JSONObject): Map<String, Any?> = json.keys().asSequence().associateWith(json::get)

    private fun live(row: JSONObject) = !row.getBoolean("deleted") && row.isNull("invalid_at")

    private fun page(rows: Collection<JSONObject>, member: String, query: String): String {
        val (since, limit) = checkNotNull(Regex(".*&since=(\\d+)&limit=(\\d+)").matchEntire(query)).destructured
        val page = rows.filter { it.getLong("seq") > since.toLong() }.sortedBy { it.getLong("seq") }.take(limit.toInt())
        return JSONObject().put(member, JSONArray(page)).toString()
    }

    private fun answer(call: LoopbackStation.Call): Pair<Int, String> {
        val body = if (call.body.isEmpty()) JSONObject() else JSONObject(String(call.body))
        val path = call.target.substringBefore('?')
        fun results(each: (JSONObject) -> JSONObject) = 200 to JSONObject().put("results", JSONArray(ops(call).map(each))).toString()
        val done = JSONObject().put("ok", true)
        if (path == "/api/memory") return 200 to page(facts.values, "memories", call.target)
        if (path == "/api/skills") return 200 to page(skills, "skills", call.target)
        if (path == "/api/memory/batch") return results { op ->
            when (op.getString("op")) {
                "add" -> {
                    val row = op.getJSONObject("memory")
                    val same = facts.values.find { live(it) && scope(it) == scope(row) && it.get("content_hash") == row.get("content_hash") }
                    if (same == null) facts[row.getString("id")] = row.put("deleted", false).put("seq", ++seq)
                    JSONObject().put("ok", true).put("id", row.get("id")).apply { if (same != null) put("canonical_id", same.get("id")) }
                }
                "invalidate" -> done.also {
                    facts[op.getString("id")]?.put("invalid_at", op.get("invalid_at"))?.put("superseded_by", op.get("superseded_by"))?.put("seq", ++seq)
                }
                else -> done.also { facts[op.getString("id")]?.put("deleted", true)?.put("content", "")?.put("seq", ++seq) }
            }
        }
        if (path == "/api/skills/batch") return results { op ->
            val row = op.optJSONObject("skill") ?: op
            val versions = skills.filter { scope(it) == scope(row) && it.get("name") == row.get("name") }
            val newest = versions.maxOfOrNull { it.getLong("version") } ?: 0
            if (op.get("op") == "push" && op.getLong("base_version") != newest)
                JSONObject().put("ok", false).put("error", "version_conflict")
            else done.also {
                skills += if (op.get("op") == "push") row.put("deleted", false).put("seq", ++seq)
                    else skill(scope(row), row.getString("name"), newest + 1, emptyMap(), deleted = true)
            }
        }
        if (path == "/api/vault") {
            if (call.method == "GET") return 200 to JSONArray(vaults.map { vault ->
                JSONObject().put("vault_id", vault.id).put("summary", vault.summary).put("entries", vault.entries.size)
                    .put("last_writer", vault.writer ?: JSONObject.NULL).put("last_written_at", vault.writtenAt ?: JSONObject.NULL).at(vault.scope)
            }).toString()
            vaults += Vault("v-${vaults.size + 1}", scope(body), body.getString("summary"))
            return 200 to JSONObject().put("vault_id", vaults.last().id).toString()
        }
        val vault = vaults.find { it.id == path.removePrefix("/api/vault/").substringBefore('/') } ?: return 404 to """{"error":"no such vault"}"""
        when {
            call.method == "DELETE" -> vaults -= vault
            call.method == "GET" -> return 200 to JSONArray(vault.entries.mapIndexed { index, text ->
                JSONObject().put("entry_no", index + 1).put("version", 1).put("content", text)
            }.reversed()).toString()
            path.endsWith("/summary") -> vault.summary = body.getString("text")
            path.endsWith("/scope") -> vault.scope = scope(body)
            else -> vault.entries += body.getString("text")
        }
        return 200 to "{}"
    }

    private fun http(token: String = "synthetic-test-token") = MobileRowsHTTP(station.origin, phone, genesis,
        { input -> signed += input; signature }, { time }) { token }

    private fun store(http: MobileRowsHTTP = http()) =
        MobileRowsStore(http, phone, key, listOf(old, key), names::get, RowsCore, { time }) { logged += it }

    private fun items(kind: MobileScopedItem.Kind) = runBlocking { store().items(kind) { "at ${it / 1000}" } }
    private fun facts() = items(MobileScopedItem.Kind.FACT)
    private fun listed() = items(MobileScopedItem.Kind.VAULT)

    private fun save(op: MobileScopedChange.Op, item: MobileScopedItem, to: MobileConnectionPlace? = null) =
        runBlocking { store().save(MobileScopedChange(op, item, to)) }

    private fun item(kind: MobileScopedItem.Kind, name: String, scope: MobileConnectionPlace) =
        MobileScopedItem(kind = kind, name = name, scope = scope)

    /** The changing calls the Station got: method and path. */
    private fun changes() = station.calls.filter { it.method != "GET" }.map { "${it.method} ${it.target.substringBefore('?')}" }

    /** Puts a fact on the Station, as another device saved it. */
    private fun fact(id: String, text: String, scope: RowScopeData = global, machine: String = truck, with: AccountKey = key, validAt: Long? = null) {
        facts[id] = JSONObject().put("id", id).put("content", RowsCore.sealFact(with, id, scope, text).content)
            .put("content_hash", RowsCore.sealFact(with, id, scope, text).contentHash).put("confidence", "high").put("source_agent", "claude")
            .put("source_machine", machine).put("created_at", 1_798_000_000L).put("deleted", false).put("seq", ++seq)
            .put("valid_at", validAt ?: JSONObject.NULL).at(scope)
    }

    private fun skill(scope: RowScopeData, name: String, version: Long, files: Map<String, String>, deleted: Boolean = false,
        with: AccountKey = key): JSONObject = JSONObject().put("name", name).put("version", version).put("files",
            JSONObject(RowsCore.sealSkill(with, scope, name, version, files.map { SkillFileData(it.key, it.value.toByteArray()) }).files))
            .put("files_encoding", if (deleted) "" else "e1-text").put("source_agent", "claude").put("source_machine", truck)
            .put("deleted", deleted).put("seq", ++seq).at(scope)

    private fun vault(summary: String, scope: RowScopeData = global, vararg entries: String, with: AccountKey = key, writer: String? = genie,
        writtenAt: String = "2026-12-25T10:00:00.250Z"): Vault {
        val id = "v-${vaults.size + 1}"
        return Vault(id, scope, RowsCore.sealSummary(with, id, summary), entries.mapTo(mutableListOf()) { RowsCore.sealEntry(with, id, it) },
            writer.takeIf { entries.isNotEmpty() }, writtenAt.takeIf { entries.isNotEmpty() }).also { vaults += it }
    }

    private fun failure(block: () -> Unit): MobileRowsFailure = assertThrows(MobileRowsFailure::class.java) { block() }

    // The Station's calls

    @Test fun everyCallIsSignedForItsPathAndBodyAsSent() {
        fact("mem_1", "Old", inProject)
        vault("Notes", global, "one")
        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.FACT, "Run tests", here))
        facts()
        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.VAULT, "Plans", projectPlace))
        val listed = listed().first { it.name == "Notes" }
        save(MobileScopedChange.Op.MOVE, listed, projectPlace)
        save(MobileScopedChange.Op.DELETE, listed)
        assertEquals(setOf("GET", "POST", "DELETE"), station.methods.toSet())
        assertEquals(station.calls.size, signed.size)
        station.calls.zip(signed).forEach { (call, input) ->
            assertTrue(call.target, Regex("/api/[a-z0-9/-]+\\?id=dev-phone&genesis=$genesis(&since=\\d+&limit=500)?").matches(call.target))
            assertArrayEquals(call.target, MobileRowsRequest.input(phone, genesis, call.method, call.target, call.body, time), input)
            assertEquals("Bearer synthetic-test-token", call.headers["authorization"])
            assertEquals("1798761600000", call.headers["astation-device-time"])
            assertEquals(MobileManagerCoding.text(signature), call.headers["astation-device-signature"])
            if (call.method != "POST") assertEquals(call.target, 0, call.body.size)
        }
        assertEquals("/api/memory?id=dev-phone&genesis=$genesis&since=0&limit=500",
            station.calls.first { it.target.startsWith("/api/memory?") }.target)
    }

    @Test fun aListIsReadPageByPageFromTheHighestSequence() {
        for (number in 1..1000) fact("mem_$number", "Fact $number")
        assertEquals((1..1000).map { "Fact $it" }, facts().map { it.name })
        assertEquals(listOf("0", "500", "1000"), station.calls.filter { it.target.startsWith("/api/memory") }
            .map { it.target.substringAfter("&since=").substringBefore('&') })
    }

    @Test fun aPageThatDoesntMoveOnEndsTheRead() {
        fact("mem_1", "Fact")
        val page = JSONObject().put("memories", JSONArray(List(500) { JSONObject(facts.getValue("mem_1").toString()).put("seq", 0) })).toString()
        instead = { if (it.target.startsWith("/api/memory")) 200 to page else null }
        assertEquals("invalid_response", failure { facts() }.reason)
    }

    @Test fun eachStationAnswerIsItsOwnFailure() {
        for ((answer, reason) in listOf(
            (401 to """{"error":"account login required"}""") to "unauthorized",
            (403 to """{"error":"this request isn't signed by a device of this login's device list"}""") to "refused",
            (403 to """{"error":"out of scope"}""") to "out_of_scope",
            (404 to """{"error":"no such vault"}""") to "not_found",
            (429 to "") to "refused",
            (503 to """{"error":"temporarily unavailable"}""") to "unavailable",
            (302 to "") to "invalid_response",
            (200 to "[7]") to "invalid_response",
            (200 to "x".repeat((2 shl 20) + 1)) to "invalid_response",
        )) {
            instead = { answer }
            val failed = failure { listed() }
            assertEquals("${answer.first}", reason, failed.reason)
            assertEquals("${answer.first}", answer.first.takeIf { reason == "refused" }, failed.status)
        }
        station.close()
        assertEquals("unavailable", failure { listed() }.reason)
    }

    @Test fun nothingIsSentWithoutASignIn() {
        for (token in listOf("", "two words")) assertEquals("unauthorized",
            failure { runBlocking { store(http(token)).items(MobileScopedItem.Kind.VAULT) { "" } } }.reason)
        assertTrue(station.calls.isEmpty())
        assertTrue(signed.isEmpty())
    }

    // Facts

    @Test fun factsSayWhoSavedThemAndWhen() {
        fact("mem_1", "From Truck")
        fact("mem_2", "From here", RowsCore.host(genie), machine = phone, with = old)
        fact("mem_3", "From a device that is gone", inProject, machine = "dev-gone", validAt = 1_700_000_000)
        fact("mem_4", "Deleted")
        fact("mem_5", "Outdated")
        facts.getValue("mem_4").put("deleted", true)
        facts.getValue("mem_5").put("invalid_at", seconds)
        assertEquals(listOf(
            MobileScopedItem("mem_1", MobileScopedItem.Kind.FACT, "From Truck", detail = "Saved by Truck at 1798000000", scope = here),
            MobileScopedItem("mem_2", MobileScopedItem.Kind.FACT, "From here", detail = "Saved on this phone at 1798000000",
                scope = MobileConnectionPlace("host", genie)),
            MobileScopedItem("mem_3", MobileScopedItem.Kind.FACT, "From a device that is gone", detail = "Saved at 1700000000", scope = projectPlace),
        ), facts())
        assertTrue(logged.isEmpty())
    }

    @Test fun rowsThatDontOpenAreLeftOutAndLoggedByTheirId() {
        fact("mem_1", "Opens")
        fact("mem_2", "Sealed under a lost key", with = lost)
        fact("mem_3", "Another row's text")
        facts.getValue("mem_3").put("content", facts.getValue("mem_1").get("content"))
        fact("mem_4", "Not sealed")
        facts.getValue("mem_4").put("content", "plain text")
        fact("mem_5", "In a repo without a name", RowsCore.repo(key, atem))
        vault("Notes", with = lost)
        assertEquals(listOf("Opens"), facts().map { it.name })
        assertEquals(listOf("Left out fact mem_2: it doesn't open", "Left out fact mem_3: it doesn't open",
            "Left out fact mem_4: it doesn't open", "Left out fact mem_5: its repo has no name"), logged)
        logged.clear()
        assertEquals(emptyList<MobileScopedItem>(), listed())
        assertEquals(listOf("Left out vault v-1: it doesn't open"), logged)
    }

    @Test fun aNewFactIsSealedForItsOwnId() {
        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.FACT, "Run tests before committing", projectPlace))
        val call = station.calls.single()
        assertEquals("POST /api/memory/batch", changes().single())
        val op = ops(call).single()
        assertEquals(setOf("op", "memory"), members(op).keys)
        val row = op.getJSONObject("memory")
        val id = row.getString("id")
        assertEquals(id, UUID.fromString(id).toString())
        assertEquals(inProject.fields() + mapOf("id" to id, "content" to RowsCore.sealFact(key, id, inProject, "Run tests before committing").content,
            "content_hash" to RowsCore.sealFact(key, id, inProject, "Run tests before committing").contentHash, "confidence" to "medium",
            "source_agent" to "astation", "source_machine" to phone, "created_at" to seconds.toInt()),
            members(row))
        assertEquals(listOf("Saved on this phone at $seconds"), facts().map { it.detail })

        // The same fact again is kept as the one that is there.
        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.FACT, "Run tests before committing", projectPlace))
        assertEquals(1, facts.size)
    }

    @Test fun aMovedFactIsANewOneThatReplacesTheOld() {
        fact("mem_1", "Ship on Fridays", inProject, with = old)
        fact("mem_2", "Since long ago", inProject, validAt = 1_700_000_000)
        for (item in facts()) save(MobileScopedChange.Op.MOVE, item, here)
        assertEquals(List(4) { "POST /api/memory/batch" }, changes())
        assertEquals("the copy first", listOf("add", "invalidate"), station.calls.filter { it.method == "POST" }.take(2).map { ops(it).single().get("op") })
        val moved = facts.values.filter(::live)
        assertEquals(listOf(1_798_000_000L, 1_700_000_000L), moved.map { it.getLong("valid_at") })
        for ((row, first) in moved.zip(listOf("mem_1", "mem_2"))) {
            assertEquals(global, scope(row))
            assertEquals(listOf("high", "claude", truck, seconds), listOf(row.get("confidence"), row.get("source_agent"), row.get("source_machine"),
                row.getLong("created_at")))
            assertEquals(listOf(seconds, row.get("id")), facts.getValue(first).let { listOf(it.getLong("invalid_at"), it.get("superseded_by")) })
        }
        assertEquals(listOf("Ship on Fridays", "Since long ago"), facts().map { it.name })
        assertTrue(facts().all { it.scope == here })
    }

    @Test fun aFactMovedToWhereItsEqualIsPointsToThatOne() {
        fact("mem_1", "Ship on Fridays", inProject)
        fact("mem_2", "Ship on Fridays")
        save(MobileScopedChange.Op.MOVE, facts().first { it.id == "mem_1" }, here)
        assertEquals("mem_2", facts.getValue("mem_1").get("superseded_by"))
        assertEquals(listOf("mem_2"), facts().map { it.id })

        save(MobileScopedChange.Op.MOVE, facts().single(), here)
        assertTrue("moved to where it is, it stays", live(facts.getValue("mem_2")))
    }

    @Test fun aCopiedFactLeavesTheFirstAndADeletedOneIsGone() {
        fact("mem_1", "Ship on Fridays", inProject)
        save(MobileScopedChange.Op.COPY, facts().single(), MobileConnectionPlace("host", genie))
        assertEquals(listOf(projectPlace, MobileConnectionPlace("host", genie)), facts().map { it.scope })
        save(MobileScopedChange.Op.DELETE, facts().first())
        assertEquals("""{"op":"delete","id":"mem_1"}""".let(::JSONObject).toString(), ops(station.calls.last { it.method == "POST" }).single().toString())
        assertEquals(listOf(MobileConnectionPlace("host", genie)), facts().map { it.scope })
    }

    @Test fun aRefusedFactFailsTheSave() {
        fact("mem_1", "Ship on Fridays", inProject)
        val item = facts().single()
        for ((error, reason) in listOf("out of scope" to "out_of_scope", "possible credential: content" to "refused")) {
            instead = { if (it.method == "POST") 200 to """{"results":[{"ok":false,"error":"$error"}]}""" else null }
            assertEquals(reason, failure { save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.FACT, "New", here)) }.reason)
            assertEquals(reason, failure { save(MobileScopedChange.Op.MOVE, item, here) }.reason)
        }
        assertTrue("its copy wasn't stored, so it stays", live(facts.getValue("mem_1")))
        instead = { null }
        assertEquals("not_found", failure { save(MobileScopedChange.Op.MOVE, item.copy(id = "mem_9"), here) }.reason)
    }

    // Vaults

    @Test fun vaultsSayWhatTheyHold() {
        vault("Release notes", inProject, "one", "two")
        vault("Plans", global, "one", writer = "atem-gone", with = old)
        vault("Empty")
        vault("")
        vault("  ", RowsCore.host(genie))
        val at = MobilePortalIntegrations.expiryMillis("2026-12-25T10:00:00.250Z") / 1000
        assertEquals(listOf(
            Triple("Release notes", "2 entries · last written by Genie at $at", projectPlace),
            Triple("Plans", "1 entry · last written at $at", here),
            Triple("Empty", "No entries yet", here),
            Triple("Untitled vault", "No entries yet", here),
            Triple("Untitled vault", "No entries yet", MobileConnectionPlace("host", genie)),
        ), listed().map { Triple(it.name, it.detail, it.scope) })
        assertEquals(listOf("v-1", "v-2", "v-3", "v-4", "v-5"), listed().map { it.id })
    }

    @Test fun aNewVaultGetsItsSummaryOnceItHasAnId() {
        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.VAULT, "Release notes", projectPlace))
        assertEquals(listOf("POST /api/vault", "POST /api/vault/v-1/summary"), changes())
        assertEquals(inProject.fields() + ("summary" to ""), members(JSONObject(String(station.calls[0].body))))
        assertEquals(RowsCore.sealSummary(key, "v-1", "Release notes"), JSONObject(String(station.calls[1].body)).get("text"))
        assertEquals(listOf("Release notes" to projectPlace), listed().map { it.name to it.scope })
    }

    @Test fun aVaultMadeOnlyInPartIsDeletedAgain() {
        instead = { if (it.target.contains("/summary")) 503 to "" else null }
        assertEquals("unavailable", failure { save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.VAULT, "Release notes", here)) }.reason)
        assertEquals(listOf("POST /api/vault", "POST /api/vault/v-1/summary", "DELETE /api/vault/v-1"), changes())
        assertTrue(vaults.isEmpty())

        instead = { if (it.method == "POST") 403 to """{"error":"out of scope"}""" else null }
        assertEquals("out_of_scope", failure { save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.VAULT, "Release notes", projectPlace)) }.reason)
        assertEquals("nothing was made, so nothing is deleted", "POST /api/vault", changes().last())
    }

    @Test fun aMovedVaultKeepsItsIdAndADeletedOneIsGone() {
        vault("Release notes", inProject, "one")
        val item = listed().single()
        save(MobileScopedChange.Op.MOVE, item, here)
        assertEquals("POST /api/vault/v-1/scope", changes().single())
        assertEquals(global.fields(), members(JSONObject(String(station.calls.last().body))))
        assertEquals(listOf("v-1" to here), listed().map { it.id to it.scope })
        save(MobileScopedChange.Op.DELETE, item)
        assertEquals("DELETE /api/vault/v-1", changes().last())
        assertEquals("not_found", failure { save(MobileScopedChange.Op.DELETE, item) }.reason)
    }

    @Test fun aCopiedVaultHoldsTheSameEntriesSealedForItself() {
        vault("Release notes", inProject, "one", "", "three", with = old)
        save(MobileScopedChange.Op.COPY, listed().single(), here)
        assertEquals(listOf("Release notes" to projectPlace, "Release notes" to here), listed().map { it.name to it.scope })
        assertEquals("in order", listOf("one", "", "three").map { RowsCore.sealEntry(key, "v-2", it) }, vaults.last().entries)
        assertEquals(3, vaults.first().entries.size)
    }

    @Test fun aVaultCopiedOnlyInPartIsDeletedAgain() {
        vault("Release notes", inProject, "one", "two")
        val item = listed().single()
        instead = { if (it.method == "POST" && vaults.last().let { copy -> copy.id == "v-2" && copy.entries.size == 1 }) 503 to "" else null }
        assertEquals("unavailable", failure { save(MobileScopedChange.Op.COPY, item, here) }.reason)
        assertEquals("DELETE /api/vault/v-2", changes().last())
        assertEquals(listOf("v-1"), vaults.map { it.id })

        // An entry that doesn't open: no copy is started.
        vaults.single().entries += RowsCore.sealEntry(lost, "v-1", "three")
        instead = { null }
        val before = changes()
        assertEquals("missing_key", failure { save(MobileScopedChange.Op.COPY, item, here) }.reason)
        assertEquals(before, changes())
    }

    // Repo names

    @Test fun rowsInARepoAreNamedByEveryDirectoryUnderEveryKey() {
        fact("mem_1", "In atem", RowsCore.repo(old, atem), with = old)
        fact("mem_2", "In astation", RowsCore.repo(key, astation))
        vault("atem.repos", global, atem, with = old)
        vault("Notes", RowsCore.repo(key, astation))
        vault("atem.repos", global, astation)
        vault("atem.repos", inProject, atem)
        assertEquals(listOf(repoPlace(atem), repoPlace(astation)), facts().map { it.scope })
        assertEquals("a directory isn't listed; only Global holds one", listOf("Notes" to repoPlace(astation), "atem.repos" to projectPlace),
            listed().map { it.name to it.scope })
    }

    @Test fun aReposFirstRowPutsItsNameInTheDirectory() {
        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.FACT, "Use Rust", repoPlace(atem)))
        assertEquals("the name first", listOf("POST /api/vault", "POST /api/vault/v-1/summary", "POST /api/vault/v-1", "POST /api/memory/batch"), changes())
        assertEquals(global, vaults.single().scope)
        assertEquals(RowsCore.sealSummary(key, "v-1", "atem.repos"), vaults.single().summary)
        assertEquals(listOf(repoPlace(atem)), facts().map { it.scope })

        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.FACT, "Use tokio", repoPlace(atem)))
        assertEquals("it is named already", 1, vaults.single().entries.size)
        vault("atem.repos")
        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.VAULT, "Swift notes", repoPlace(astation)))
        assertEquals("the first directory gets the next", listOf(2, 0, 0), vaults.map { it.entries.size })
        assertEquals(listOf("Swift notes" to repoPlace(astation)), listed().map { it.name to it.scope })
        assertTrue(logged.isEmpty())
    }

    @Test fun aRepoNamedUnderAnOlderKeyGetsItsNameUnderTheNewOne() {
        fact("mem_1", "In atem", RowsCore.repo(old, atem), with = old)
        vault("atem.repos", global, atem, with = old)
        save(MobileScopedChange.Op.ADD, item(MobileScopedItem.Kind.FACT, "Use Rust", repoPlace(atem)))
        assertEquals("a hash is named only under its own key", RowsCore.sealRepo(key, "v-1", atem), vaults.single().entries.last())
        assertEquals(listOf(repoPlace(atem), repoPlace(atem)), facts().map { it.scope })
    }

    // A project's memory to Global

    private fun moveToGlobal() = runBlocking { store().moveToGlobal(project) }

    private fun opened(skill: JSONObject): Map<String, String> = skill.getJSONObject("files").let { files ->
        RowsCore.openSkill(key, scope(skill), skill.getString("name"), skill.getLong("version"),
            members(files).mapValues { it.value as String }).associate { it.path to String(it.bytes) }
    }

    @Test fun everyRowOfAProjectMovesToGlobal() {
        for (number in 1..40) fact("mem_$number", "Fact $number", inProject)
        fact("mem_x", "Elsewhere", RowsCore.project(other))
        vault("Release notes", inProject, "one")
        vault("Elsewhere", RowsCore.project(other))
        skills += skill(inProject, "deploy", 1, mapOf("SKILL.md" to "old"))
        skills += skill(inProject, "deploy", 2, mapOf("SKILL.md" to "Run the checks", "run.sh" to ""), with = old)
        skills += skill(inProject, "review", 1, mapOf("SKILL.md" to "Read it"))
        skills += skill(global, "review", 1, mapOf("SKILL.md" to "Global's own"))
        skills += skill(global, "review", 2, emptyMap(), deleted = true)
        skills += skill(inProject, "gone", 1, mapOf("SKILL.md" to "x"))
        skills += skill(inProject, "gone", 2, emptyMap(), deleted = true)
        skills += skill(RowsCore.project(other), "deploy", 7, mapOf("SKILL.md" to "x"))
        val before = skills.size

        moveToGlobal()
        val valid = facts.values.filter(::live)
        assertEquals(40, valid.count { scope(it) == global })
        assertEquals(listOf("mem_x"), valid.filter { scope(it) != global }.map { it.get("id") })
        assertEquals("batches of 32, each stored before the old ones end", listOf("add 32", "invalidate 32", "add 8", "invalidate 8"),
            station.calls.filter { it.target.startsWith("/api/memory/batch") }.map { call -> ops(call).let { "${it.first().get("op")} ${it.size}" } })
        assertEquals(listOf(global, RowsCore.project(other)), vaults.map { it.scope })

        val written = skills.drop(before)
        assertEquals(listOf("push deploy", "delete deploy", "push review", "delete review"),
            station.calls.filter { it.target.startsWith("/api/skills/batch") }.map { call ->
                ops(call).single().let { "${it.get("op")} ${(it.optJSONObject("skill") ?: it).get("name")}" }
            })
        val (deploy, review) = written.filter { !it.getBoolean("deleted") }
        assertEquals(listOf(global, 1L), listOf(scope(deploy), deploy.getLong("version")))
        assertEquals(mapOf("SKILL.md" to "Run the checks", "run.sh" to ""), opened(deploy))
        assertEquals("after Global's deleted one", listOf(global, 3L), listOf(scope(review), review.getLong("version")))
        assertEquals(listOf("claude", truck, "e1-text"), listOf(review.get("source_agent"), review.get("source_machine"), review.get("files_encoding")))
        assertEquals(listOf(inProject, inProject), written.filter { it.getBoolean("deleted") }.map(::scope))
    }

    @Test fun aRowThatCantMoveEndsItAndAnotherTryMovesTheRest() {
        fact("mem_1", "Opens", inProject)
        fact("mem_2", "Sealed under a lost key", inProject, with = lost)
        assertEquals("missing_key", failure { moveToGlobal() }.reason)
        assertTrue(changes().isEmpty())

        facts -= "mem_2"
        vault("Release notes", inProject)
        skills += skill(inProject, "deploy", 1, mapOf("SKILL.md" to "x"))
        instead = { if (it.target.startsWith("/api/skills/batch")) 503 to "" else null }
        assertEquals("unavailable", failure { moveToGlobal() }.reason)
        assertEquals(listOf(global), vaults.map { it.scope })
        instead = { null }
        val before = changes().size
        moveToGlobal()
        assertEquals("only the skill is left", listOf("POST /api/skills/batch", "POST /api/skills/batch"), changes().drop(before))
        assertEquals(listOf(global), facts.values.filter(::live).map(::scope))
    }

    // What the page is told

    @Test fun failuresReadAsThePagesCodesAndSentences() {
        val fact = MobileScopedItem.Kind.FACT
        val vault = MobileScopedItem.Kind.VAULT
        val shown = MobileRowsStore.UNAVAILABLE
        val stale = MobileCredentialStore.STALE
        fun saving(error: Throwable, kind: MobileScopedItem.Kind = fact) = MobileRowsStore.failure(error, kind, saving = true)
        assertEquals(shown to "Sign in to Agora.Build again.", saving(MobileRowsFailure("unauthorized")))
        assertEquals(shown to "The Station is unavailable. Retry later.", saving(MobileRowsFailure("unavailable")))
        assertEquals(shown to "This phone doesn’t hold the account key that memory is sealed with.", saving(MobileRowsFailure("missing_key")))
        assertEquals(shown to "This phone doesn’t hold the account key that a vault is sealed with.", saving(MobileRowsFailure("missing_key"), vault))
        assertEquals(stale to "That host or project isn’t on the account any more.", saving(MobileRowsFailure("out_of_scope")))
        assertEquals(stale to "That fact isn’t there any more.", saving(MobileRowsFailure("not_found")))
        assertEquals(stale to "That vault isn’t there any more.", saving(MobileRowsFailure("not_found"), vault))
        assertEquals(shown to "The Station didn’t save the memory. Try again.", saving(MobileRowsFailure("refused", 403)))
        assertEquals(shown to "The Station didn’t save the vault. Try again.", saving(MobileRowsFailure("invalid_response"), vault))
        assertEquals(shown to "The Station didn’t give the memory.", MobileRowsStore.failure(MobileRowsFailure("refused", 403), fact, false))
        assertEquals(shown to "The Station didn’t give the vaults.", MobileRowsStore.failure(MobileRowsFailure("refused", 403), vault, false))
        for (gone in listOf(CancellationException(), MobileDeviceIdentityFailure("context_changed"), MobileLoginFailure("changed")))
            assertEquals(MobileCredentialStore.CONTEXT_CHANGED to "Open the page again.", saving(gone))
        assertEquals(shown to "The change wasn’t saved. Try again.", saving(IllegalArgumentException()))
        assertEquals(shown to "The list didn’t load.", MobileRowsStore.failure(IllegalArgumentException(), fact, false))
    }
}
