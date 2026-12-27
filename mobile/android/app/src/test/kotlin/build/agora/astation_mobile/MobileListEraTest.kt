package build.agora.astation_mobile

import android.content.SharedPreferences
import java.io.File
import java.nio.file.Files
import java.security.KeyStoreException
import org.junit.After
import org.junit.Assert.*
import org.junit.Test

class MobileListEraTest {
    private val storage: File = Files.createTempDirectory("list-era").toFile()
    private val receipts = File(storage, MobileDeviceIdentity.RECEIPTS)
    private val identity = File(storage, "device-identities-v1/scope.bin")
    private val stores = mutableMapOf<String, Preferences>()
    private val settings = Preferences()
    private val identityKeys = setOf("build.agora.astation.mobile.oidc.v1",
        "build.agora.astation.device.auth.scope", "build.agora.astation.device.wrap.scope")
    private val keys = (identityKeys + MobileCustodyStore.ALIAS).toMutableSet()
    private var keysFail = false
    private val era = MobileListEra(settings, receipts, ::store) {
        if (keysFail) throw KeyStoreException("unavailable")
        keys.remove(it)
    }

    private fun store(name: String) = stores.getOrPut(name) { Preferences() }
    private val lists get() = store(MobileDeviceIdentity.PREFERENCES)
    private val hostNames = MobileHostNames({ store(MobileHostNames.PREFERENCES).getString(it, null) }, { _, _ -> }, { it })
    private val shownKey = MobileRecoveryKeyShown({ settings.getString(it, null) }, { _, _ -> })

    private val kept = mapOf("mobile.oidc.v1" to mapOf("development" to "sealed sign-in"),
        "mobile.device-name.v1" to mapOf("name" to "Test phone"))
    private val servers = mapOf("environment" to "development", "station.development" to "https://station.example")

    /** What a phone that managed an earlier list holds, for two accounts. */
    private fun earlierList() {
        lists.values += mapOf("a".repeat(64) to "sealed checkpoint", "b".repeat(64) to "sealed credential keys")
        store(MobileCustodyStore.PREFERENCES).values += mapOf("c".repeat(64) to "sealed custody", "d".repeat(64) to "sealed key book")
        store(MobileHostNames.PREFERENCES).values["host-1"] = "Test host"
        settings.values += servers + mapOf("encryptionRecoveryShownKid.owner-1" to "0a0b0c0d", "encryptionRecoveryShownKid.owner-2" to "01020304")
        receipts.mkdirs()
        for (name in listOf("e.bin", "e.lock", "e.bin.bak")) File(receipts, name).writeBytes(byteArrayOf(1))
        kept.forEach { (name, values) -> store(name).values += values }
        identity.parentFile!!.mkdirs()
        identity.writeBytes(byteArrayOf(1, 2, 3))
    }

    private fun assertKept() {
        kept.forEach { (name, values) -> assertEquals(name, values, store(name).values) }
        servers.forEach { (name, value) -> assertEquals(value, settings.values[name]) }
        assertArrayEquals(byteArrayOf(1, 2, 3), identity.readBytes())
        assertTrue(keys.containsAll(identityKeys))
    }

    @After fun removeFiles() { storage.deleteRecursively() }

    @Test
    fun theFirstLaunchLeavesAPhoneThatNeverSetUpAList() {
        earlierList()
        era.begin()
        assertEquals(mapOf<String, Any?>(MobileListEra.MARKER to MobileListEra.ERA), lists.values)
        assertTrue(store(MobileCustodyStore.PREFERENCES).values.isEmpty())
        assertNull(hostNames.get("host-1"))
        assertFalse("a new list's key is not an out-of-date one", shownKey.stale("owner-1", "ffffffff"))
        assertEquals(servers, settings.values)
        assertFalse(receipts.exists())
        assertEquals(identityKeys, keys)
        assertKept()
    }

    @Test
    fun aLaterLaunchDeletesNothing() {
        era.begin()
        earlierList()
        val before = stores.mapValues { it.value.values.toMap() }
        era.begin()
        assertEquals(before, stores.mapValues { it.value.values.toMap() })
        assertEquals("Test host", hostNames.get("host-1"))
        assertTrue(shownKey.stale("owner-1", "ffffffff"))
        assertEquals(3, receipts.listFiles()!!.size)
        assertKept()
    }

    @Test
    fun anOlderMarkerStartsOver() {
        earlierList()
        lists.values[MobileListEra.MARKER] = MobileListEra.ERA - 1
        era.begin()
        assertEquals(mapOf<String, Any?>(MobileListEra.MARKER to MobileListEra.ERA), lists.values)
        assertKept()
    }

    @Test
    fun aFailedDeleteWritesNoMarkerAndTheNextLaunchFinishes() {
        earlierList()
        keysFail = true
        assertThrows(KeyStoreException::class.java) { era.begin() }
        assertFalse(lists.contains(MobileListEra.MARKER))
        keysFail = false
        for (failing in listOf(store(MobileCustodyStore.PREFERENCES), store(MobileHostNames.PREFERENCES), settings, lists)) {
            failing.writable = false
            assertEquals("storage", assertThrows(MobileDeviceIdentityFailure::class.java) { era.begin() }.reason)
            assertFalse(lists.contains(MobileListEra.MARKER))
            failing.writable = true
        }
        era.begin()
        assertEquals(mapOf<String, Any?>(MobileListEra.MARKER to MobileListEra.ERA), lists.values)
        assertFalse(receipts.exists())
        assertKept()
    }

    private class Preferences : SharedPreferences {
        val values = mutableMapOf<String, Any?>()
        var writable = true

        override fun getAll(): MutableMap<String, *> = values.toMutableMap()
        override fun contains(key: String) = key in values
        override fun getString(key: String, default: String?) = values[key] as String? ?: default
        override fun getInt(key: String, default: Int) = values[key] as Int? ?: default
        override fun getLong(key: String, default: Long) = error("unused")
        override fun getFloat(key: String, default: Float) = error("unused")
        override fun getBoolean(key: String, default: Boolean) = error("unused")
        override fun getStringSet(key: String, default: MutableSet<String>?) = error("unused")
        override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener) = error("unused")
        override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener) = error("unused")

        /** As Android's: a clear applies before the edit's own values. */
        override fun edit() = object : SharedPreferences.Editor {
            private var cleared = false
            private val removed = mutableSetOf<String>()
            private val put = mutableMapOf<String, Any?>()
            private fun set(key: String, value: Any?) = apply { put[key] = value }

            override fun clear() = apply { cleared = true }
            override fun remove(key: String) = apply { removed += key }
            override fun putString(key: String, value: String?) = set(key, value)
            override fun putInt(key: String, value: Int) = set(key, value)
            override fun putLong(key: String, value: Long) = error("unused")
            override fun putFloat(key: String, value: Float) = error("unused")
            override fun putBoolean(key: String, value: Boolean) = error("unused")
            override fun putStringSet(key: String, value: MutableSet<String>?) = error("unused")
            override fun apply() { commit() }
            override fun commit(): Boolean {
                if (!writable) return false
                if (cleared) values.clear()
                values -= removed
                values += put
                return true
            }
        }
    }
}
