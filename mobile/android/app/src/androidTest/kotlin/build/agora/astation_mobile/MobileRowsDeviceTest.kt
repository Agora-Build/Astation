package build.agora.astation_mobile

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.RowScopeData

/** The core behind [MobileRowsCore] opens one text of each kind from Atem's published `rows-v1.json`. */
@RunWith(AndroidJUnit4::class)
class MobileRowsDeviceTest {
    private val vectors = InstrumentationRegistry.getInstrumentation().context.assets.open("rows-v1.json").bufferedReader()
        .use { JSONObject(it.readText()) }
    private val core = MobileRowsCore()
    private val key = vectors.getJSONObject("inputs").let {
        val kid = it.getString("kid")
        AccountKey(kid, CustodyVectors.hex(it.getJSONObject("k").getJSONObject(kid).getString("secret")))
    }

    private fun objects(rows: JSONArray): List<JSONObject> = (0 until rows.length()).map(rows::getJSONObject)
    private fun sealed(row: JSONObject, name: String = "sealed"): String = row.getJSONObject(name).getString("text")
    private fun scope(row: JSONObject) = row.getJSONObject("scope").let {
        RowScopeData(it.getString("scope"), it.getString("host"), it.getString("project"), it.getString("repo"))
    }

    @Test fun aFactOpens() {
        val fact = vectors.getJSONObject("fact")
        assertEquals(key.kid, core.kid(sealed(fact)))
        assertEquals(fact.getString("content"), core.openFact(key, fact.getString("id"), sealed(fact)))
    }

    @Test fun aSkillOpens() {
        val skill = vectors.getJSONObject("skill")
        val files = objects(skill.getJSONArray("files"))
        val opened = core.openSkill(key, scope(skill), skill.getString("skill"), skill.getLong("version"),
            files.associate { sealed(it, "sealed_path") to sealed(it, "sealed_file") }).associateBy { it.path }
        assertEquals(files.map { it.getString("path") }.toSet(), opened.keys)
        for (file in files) assertArrayEquals(CustodyVectors.hex(file.getString("bytes_hex")), opened.getValue(file.getString("path")).bytes)
    }

    @Test fun aVaultOpens() {
        val vault = vectors.getJSONObject("vault")
        val id = vault.getString("id")
        val summary = vault.getJSONObject("summary")
        assertEquals(summary.getString("plain"), core.openSummary(key, id, sealed(summary)))
        for (entry in objects(vault.getJSONArray("entries"))) assertEquals(entry.getString("plain"), core.openEntry(key, id, sealed(entry)))
    }

    @Test fun theDirectoryNamesRepos() {
        val directory = vectors.getJSONObject("directory")
        val id = directory.getString("id")
        assertEquals(core.directorySummary(), core.openSummary(key, id, sealed(directory.getJSONObject("summary"))))
        val read = directory.getJSONObject("read")
        val names = objects(read.getJSONArray("names")).associate { it.getString("repo") to it.getString("name") }
        assertEquals(names, core.readRepos(key, id, read.getJSONArray("entries").let { all -> (0 until all.length()).map(all::getString) }))
        for ((repo, name) in names) assertEquals(repo, core.repo(key, core.repoKey(name)).repo)
    }
}
