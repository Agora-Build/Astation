package build.agora.astation_mobile

import androidx.test.ext.junit.runners.AndroidJUnit4
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.RowScopeData
import uniffi.atem_client_ffi.SkillFileData

/** [MobileRowsStore.reseal] with the core's own seals: what goes to the Station opens under the new key alone. */
@RunWith(AndroidJUnit4::class)
class MobileRowResealDeviceTest {
    private val core = MobileRowsCore()
    private fun key(byte: Int) = ByteArray(32) { byte.toByte() }.let { AccountKey(MobileManagerHandoff.kid(it), it) }
    private val key = key(1)
    private val old = key(2)
    private val older = key(3)
    private val atem = "github.com/agora-build/atem"

    private class Vault(val id: String, var scope: RowScopeData, var summary: String, val entries: MutableList<String>)

    private fun objects(rows: JSONArray): List<JSONObject> = (0 until rows.length()).map(rows::getJSONObject)
    private fun scope(row: JSONObject) =
        RowScopeData(row.getString("scope"), row.getString("host"), row.getString("project"), row.getString("repo"))
    private fun JSONObject.at(scope: RowScopeData) = apply { scope.fields().forEach { (name, value) -> put(name, value) } }

    /** Keeps rows as the Station does, and every body it gets. */
    private inner class Station : MobileRowsHTTP("https://station.invalid", "dev-phone", "12".repeat(32), { ByteArray(64) { 1 } },
        token = { "synthetic-test-token" }) {
        val facts = mutableListOf<JSONObject>()
        val skills = mutableListOf<JSONObject>()
        val vaults = mutableListOf<Vault>()
        val sent = mutableListOf<JSONObject>()
        var seq = 0L

        override fun send(method: String, target: String, access: String, headers: Map<String, String>, body: ByteArray?, maximum: Int):
            Pair<Int, ByteArray> {
            val path = target.substringBefore('?')
            val given = body?.let { JSONObject(String(it)).also(sent::add) }
            val since = target.substringAfter("&since=", "0").substringBefore('&').toLong()
            fun page(name: String, rows: List<JSONObject>) =
                JSONObject().put(name, JSONArray(rows.filter { it.getLong("seq") > since }.sortedBy { it.getLong("seq") }))
            val vault = vaults.find { path.startsWith("/api/vault/${it.id}") }
            val answer: Any = when {
                path == "/api/memory" -> page("memories", facts)
                path == "/api/skills" -> page("skills", skills)
                path.endsWith("/batch") -> JSONObject().put("results", JSONArray(objects(given!!.getJSONArray("ops")).map(::rewrite)))
                vault == null -> JSONArray(vaults.map { JSONObject().put("vault_id", it.id).put("summary", it.summary)
                    .put("entries", it.entries.size).put("last_writer", JSONObject.NULL).put("last_written_at", JSONObject.NULL).at(it.scope) })
                given == null -> JSONArray(vault.entries.mapIndexed { index, text ->
                    JSONObject().put("seq", index + 1).put("entry_no", index + 1).put("version", 1).put("content", text)
                })
                else -> JSONObject().also {
                    vault.summary = given.getString("summary")
                    if (given.has("repo")) vault.scope = vault.scope.copy(repo = given.getString("repo"))
                    for (row in objects(given.getJSONArray("entries"))) vault.entries[row.getInt("entry_no") - 1] = row.getString("content")
                }
            }
            return 200 to answer.toString().toByteArray()
        }

        private fun rewrite(op: JSONObject): JSONObject {
            assertEquals("rewrite", op.getString("op"))
            val row = if (op.has("id")) facts.find { it.get("id") == op.get("id") } else skills.find {
                it.get("name") == op.get("name") && it.get("version") == op.get("version") && it.get("repo") == op.get("old_repo")
            }
            for (name in listOf("repo", "content", "files", "content_hash")) if (op.has(name)) row!!.put(name, op.get(name))
            row!!.put("seq", ++seq)
            return JSONObject().put("ok", true)
        }

        fun fact(id: String, text: String, scope: RowScopeData, with: AccountKey) {
            val sealed = core.sealFact(with, id, scope, text)
            facts += JSONObject().put("id", id).put("content", sealed.content).put("content_hash", sealed.contentHash)
                .put("confidence", "high").put("source_agent", "claude").put("source_machine", "dev-mac").put("created_at", 1L)
                .put("seq", ++seq).at(scope)
        }

        fun skill(name: String, text: String, scope: RowScopeData, with: AccountKey) {
            val sealed = core.sealSkill(with, scope, name, 1, listOf(SkillFileData("SKILL.md", text.toByteArray())))
            skills += JSONObject().put("name", name).put("version", 1).put("files", JSONObject(sealed.files)).put("files_encoding", "e1-text")
                .put("content_hash", sealed.contentHash).put("source_agent", "claude").put("source_machine", "dev-mac")
                .put("seq", ++seq).at(scope)
        }

        fun vault(id: String, summary: String, scope: RowScopeData, with: AccountKey, vararg entries: String) {
            vaults += Vault(id, scope, core.sealSummary(with, id, summary), entries.mapTo(mutableListOf()) { core.sealEntry(with, id, it) })
        }
    }

    /** The reseal of a phone that holds all three keys. */
    private fun reseal(station: Station, vararg kids: AccountKey): Int = runBlocking {
        MobileRowsStore(station, "dev-phone", key, listOf(older, old, key), { null }, core).reseal(kids.map { it.kid }, delete = 0)
    }

    @Test fun aRowOfEachKindOpensUnderTheNewKeyAlone() {
        val station = Station()
        val there = core.repo(old, atem)
        station.vault("v-1", core.directorySummary(), core.global(), old)
        station.vaults.single().entries += core.sealRepo(old, "v-1", atem)
        station.vault("v-2", "Notes", there, older, "one")
        station.vaults.last().let { it.scope = core.repo(older, atem) }
        station.fact("mem_1", "Run tests before committing", there, old)
        station.skill("deploy", "Deploy it", there, old)

        assertEquals(0, reseal(station, key, old, older))
        val now = core.repo(key, atem)
        val fact = station.facts.single()
        assertEquals(now, scope(fact))
        assertEquals("Run tests before committing", core.openFact(key, "mem_1", fact.getString("content")))
        val skill = station.skills.single()
        assertEquals(now, scope(skill))
        val files = skill.getJSONObject("files").let { files -> files.keys().asSequence().associateWith(files::getString) }
        assertEquals("Deploy it", String(core.openSkill(key, now, "deploy", 1, files).single().bytes))
        val (directory, notes) = station.vaults
        assertEquals(mapOf(now.repo to atem), core.readRepos(key, "v-1", directory.entries))
        assertEquals(now, notes.scope)
        assertEquals(listOf("Notes", "one"),
            listOf(core.openSummary(key, "v-2", notes.summary), core.openEntry(key, "v-2", notes.entries.single())))

        station.sent.clear()
        assertEquals(0, reseal(station, key, old, older))
        assertTrue("nothing is left to send", station.sent.isEmpty())
    }

    @Test fun aRowUnderARetiredKeyIsNotSealedAgain() {
        val station = Station()
        station.fact("mem_1", "Forged by a removed device", core.global(), older)
        station.fact("mem_2", "Opens", core.global(), old)
        val forged = station.facts.first().toString()
        assertEquals("this phone still holds that key", 1, reseal(station, key, old))
        assertEquals(forged, station.facts.first().toString())
        assertEquals(key.kid, core.kid(station.facts.last().getString("content")))
    }

    @Test fun aDeletedRowOfARepoWithoutANameLeavesTheOlderKey() {
        val station = Station()
        val there = core.repo(old, atem)
        station.fact("mem_1", "Gone", there, old)
        station.facts.single().put("deleted", true).put("content", "").put("content_hash", "")
        station.skill("deploy", "Gone", there, old)
        station.skills.single().put("deleted", true).put("files", JSONObject()).put("files_encoding", "").put("content_hash", "")
        assertEquals(0, reseal(station, key, old))
        val moved = scope(station.facts.single())
        assertEquals(moved, scope(station.skills.single()))
        assertTrue(moved.repo.startsWith("h1.${key.kid}."))
        station.sent.clear()
        assertEquals(0, reseal(station, key, old))
        assertTrue(station.sent.isEmpty())
    }

    @Test fun aLargeVaultGoesInParts() {
        val station = Station()
        val texts = (0 until 5).map { "$it".repeat(250 shl 10) }
        station.vault("v-1", "Notes", core.global(), old, *texts.toTypedArray())
        assertEquals(0, reseal(station, key, old))
        assertEquals(listOf(listOf(1, 2), listOf(3, 4), listOf(5)),
            station.sent.map { part -> objects(part.getJSONArray("entries")).map { it.getInt("entry_no") } })
        val vault = station.vaults.single()
        assertEquals("Notes", core.openSummary(key, "v-1", vault.summary))
        assertEquals(texts, vault.entries.map { core.openEntry(key, "v-1", it) })
    }
}
