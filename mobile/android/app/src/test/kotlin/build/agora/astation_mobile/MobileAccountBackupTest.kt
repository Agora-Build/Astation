package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.AccountKey

/** The saved rotation's ring and the restore's checks, on the JVM; the writer itself runs against the core. */
class MobileAccountBackupTest {
    private val genesis = "ab".repeat(32)
    private fun key(byte: Int) = ByteArray(32) { byte.toByte() }.let { AccountKey(MobileKeyRotation.kid(it), it) }
    private val old = key(1)
    private val new = key(2)
    private val theirs = key(3)

    private fun ring(state: JSONObject) = MobileKeyRing.keys(state, genesis).associate { it.kid to it.k.toList() }

    /** A ring holding [old] and a rotation to [new] part way through its writer. */
    private fun rotating(): JSONObject {
        val state = JSONObject()
        MobileKeyRing.install(state, genesis, listOf(old))
        MobileKeyRing.begin(state, genesis, new.k.copyOf(), listOf(new.kid, old.kid), listOf(old.kid))
        state.getJSONObject(MobileKeyRing.PENDING).put("writer", "{}").put("writer_list", "{}")
        return state
    }

    /** Review fix (#396, Codex): a started writer no longer resumes whatever the list shows. */
    @Test fun aSavedRotationGoesOnOnlyAtTheListItReplacesOrItsOwnBackup() {
        val saved = requireNotNull(MobileKeyRing.pending(rotating(), genesis))
        assertTrue(saved.goesOn(listOf(old.kid)))
        assertTrue(saved.goesOn(listOf(new.kid, old.kid)))
        assertFalse("another manager's later k_backup", saved.goesOn(listOf(theirs.kid, new.kid, old.kid)))
        assertFalse(saved.goesOn(listOf(theirs.kid, old.kid)))
    }

    /** Review fix (#396, Codex; #397, Claude #4): a key that committed here stays while listed, the writer goes. */
    @Test fun settlingKeepsACommittedKeyALaterBackupStillListsAndDropsTheWriter() {
        val state = rotating()
        val current = MobileKeyRing.settle(state, genesis, listOf(theirs.kid, new.kid), listOf(old))
        assertFalse("another manager's key is current", current)
        assertFalse("the rotation and its writer's checkpoint are gone", state.has(MobileKeyRing.PENDING))
        assertEquals("the listed keys only", mapOf(new.kid to new.k.toList()), ring(state))
    }

    @Test fun settlingDropsAKeyTheNewestBackupDoesntList() {
        val state = rotating()
        assertFalse(MobileKeyRing.settle(state, genesis, listOf(theirs.kid, old.kid), listOf(old)))
        assertFalse(state.has(MobileKeyRing.PENDING))
        assertEquals("the ring is left as it was", mapOf(old.kid to old.k.toList()), ring(state))
    }

    @Test fun settlingAKeyWhoseOwnBackupIsNewestKeepsItAsCurrent() {
        val state = rotating()
        assertTrue("the caller marks it committed", MobileKeyRing.settle(state, genesis, listOf(new.kid, old.kid), listOf(old)))
        assertEquals(mapOf(new.kid to new.k.toList(), old.kid to old.k.toList()), ring(state))
    }

    /** Review fix (#397, Claude #5): the opened current key must be its kid's, whatever this phone kept. */
    @Test fun anOpenedBackupNeedsItsCurrentKeyAndAWellFormedKeptKey() {
        val opened = listOf(theirs, new)
        val kids = opened.map { it.kid }
        MobileAccountBackup.checkOpened(kids, opened, listOf(old))
        MobileAccountBackup.checkOpened(kids, opened, listOf(new, old))
        val forged = AccountKey(theirs.kid, ByteArray(32) { 9 })
        assertThrows("a current key that isn't its kid's", IllegalArgumentException::class.java) {
            MobileAccountBackup.checkOpened(kids, listOf(forged, new), listOf(old))
        }
        assertThrows("nothing kept", IllegalArgumentException::class.java) {
            MobileAccountBackup.checkOpened(kids, opened, emptyList())
        }
        assertThrows("a kept row that isn't its kid's", IllegalArgumentException::class.java) {
            MobileAccountBackup.checkOpened(kids, opened, listOf(AccountKey("00000000", old.k)))
        }
        assertThrows("a listed kept key that differs", IllegalArgumentException::class.java) {
            MobileAccountBackup.checkOpened(kids, listOf(theirs, AccountKey(new.kid, old.k)), listOf(new))
        }
        assertThrows("a kid kept twice", IllegalArgumentException::class.java) {
            MobileAccountBackup.checkOpened(kids, opened, listOf(old, old))
        }
        assertThrows("kids other than the list's", IllegalArgumentException::class.java) {
            MobileAccountBackup.checkOpened(kids, listOf(theirs), listOf(old))
        }
    }
}
