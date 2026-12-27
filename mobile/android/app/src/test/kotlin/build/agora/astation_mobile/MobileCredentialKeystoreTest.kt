package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** The custodian's keystore: what it keeps, what it refuses to read, and what a landed commit moves. */
class MobileCredentialKeystoreTest {
    private val account = "acct-1"
    private val genesis = "12".repeat(32)
    private val global = "aa".repeat(32)
    private val repo = "bb".repeat(32)
    private val hash = "cd".repeat(32)
    private val index = MobileCredentialKey("0a0a0a0a", ByteArray(32) { 1 })
    private val globalKey = MobileCredentialKey("0b0b0b0b", ByteArray(32) { 2 })
    private val repoKey = MobileCredentialKey("0c0c0c0c", ByteArray(32) { 3 })
    private val newKey = MobileCredentialKey("0d0d0d0d", ByteArray(32) { 4 })
    private val devicePub = ByteArray(32) { 7 }
    private val otherPub = ByteArray(32) { 8 }

    private fun grant(device: String, scope: String?, kid: String, pub: ByteArray = devicePub, counter: ULong = 1uL) =
        MobileCredentialIssuedGrant(device, pub, if (scope == null) "index" else "scope", scope, kid, counter)

    private fun held() = MobileCredentialKeystore(account, genesis, "mgr-1", index = index,
        scopes = mapOf(global to MobileCredentialScopeRecord("global", null, globalKey),
            repo to MobileCredentialScopeRecord("repo", "github.com/agora-build/dialf", repoKey)),
        usedKids = listOf(index.kid, globalKey.kid, repoKey.kid), directory = MobileCredentialFloorRecord(4uL, hash),
        manifests = mapOf(global to MobileCredentialFloorRecord(4uL, "01".repeat(32)), repo to MobileCredentialFloorRecord(2uL, "02".repeat(32))),
        grants = listOf(grant("dev-1", null, index.kid), grant("dev-1", global, globalKey.kid), grant("dev-1", repo, repoKey.kid),
            grant("dev-2", global, globalKey.kid, otherPub)))

    /** Global gets a new key and the repo scope is deleted. */
    private fun pending() = MobileCredentialPendingCommit(hash, "the commit's bytes".toByteArray(), MobileCredentialFloorRecord(5uL, "05".repeat(32)),
        mapOf(global to MobileCredentialFloorRecord(5uL, "06".repeat(32))), index,
        mapOf(global to MobileCredentialScopeRecord("global", null, newKey)), listOf(grant("dev-1", global, newKey.kid, counter = 5uL)))

    private fun slots(grants: List<MobileCredentialIssuedGrant>) =
        grants.map { listOf(it.device, MobileManagerCoding.hex(it.devicePub), it.type, it.scope, it.kid, it.dirCounter.toString()) }

    private fun keys(scopes: Map<String, MobileCredentialScopeRecord>) =
        scopes.mapValues { (_, record) -> listOf(record.kind, record.id, record.key.kid, MobileManagerCoding.hex(record.key.key)) }

    @Test fun aKeystoreReadsBackWhatItWrote() {
        val written = held().copy(pending = pending())
        val read = checkNotNull(MobileCredentialKeystore.decode(written.encode())).checked(account, genesis, "mgr-1")
        assertEquals(MobileCredentialKeystore.FORMAT, read.format)
        assertEquals(index.kid, read.index?.kid)
        assertArrayEquals(index.key, read.index?.key)
        assertEquals(keys(written.scopes), keys(read.scopes))
        assertEquals(written.usedKids, read.usedKids)
        assertEquals(written.directory, read.directory)
        assertEquals(written.manifests, read.manifests)
        assertEquals(slots(written.grants), slots(read.grants))
        val pending = checkNotNull(read.pending)
        assertEquals(hash, pending.base)
        assertEquals("the commit's bytes", String(pending.body))
        assertEquals(MobileCredentialFloorRecord(5uL, "05".repeat(32)), pending.directory)
        assertEquals(mapOf(global to MobileCredentialFloorRecord(5uL, "06".repeat(32))), pending.manifests)
        assertEquals(index.kid, pending.index.kid)
        assertEquals(keys(pending().scopes), keys(pending.scopes))
        assertEquals(slots(pending().grants), slots(pending.grants))

        // The first commit has no base, and an empty keystore no keys.
        val first = MobileCredentialKeystore(account, genesis, "mgr-1", pending = MobileCredentialPendingCommit(null, ByteArray(1),
            MobileCredentialFloorRecord(1uL, hash), emptyMap(), index, emptyMap(), emptyList()))
        val again = checkNotNull(MobileCredentialKeystore.decode(first.encode())).checked(account, genesis, "mgr-1")
        assertNull(again.index)
        assertNull(again.directory)
        assertNull(checkNotNull(again.pending).base)
    }

    @Test fun theFirstEntryNotFollowedIsKeptUntilItIs() {
        assertFalse("\"behind\"" in String(held().encode()))
        val owing = held().owing(7).owing(9).owing(5)
        assertEquals(5, owing.behind)
        assertEquals(5, checkNotNull(MobileCredentialKeystore.decode(owing.encode())).behind)
    }

    @Test fun bytesOfAnotherShapeAreNoKeystore() {
        val good = JSONObject(String(held().copy(pending = pending()).encode()))
        fun edited(change: (JSONObject) -> Unit) = JSONObject(good.toString()).also(change).toString().toByteArray()
        assertNotNull(MobileCredentialKeystore.decode(edited {}))
        for ((what, bytes) in listOf(
            "no JSON" to "not a keystore".toByteArray(),
            "bytes that aren't UTF-8" to byteArrayOf(0x7b, 0xff.toByte(), 0x7d),
            "no fields" to "{}".toByteArray(),
            "no kids" to edited { it.remove("usedKids") },
            "a format that isn't a number" to edited { it.put("format", "2") },
            "a counter below zero" to edited { it.getJSONObject("directory").put("counter", -1) },
            "a counter that isn't a number" to edited { it.getJSONObject("directory").put("counter", "4") },
            "a key that isn't base64" to edited { it.getJSONObject("index").put("key", "not base64!") },
            "a pending commit with no bytes" to edited { it.getJSONObject("pending").remove("body") },
        )) assertNull(what, MobileCredentialKeystore.decode(bytes))
    }

    @Test fun aKeystoreForAnotherAccountOrWithABadKeyIsRefused() {
        val good = held()
        assertSame(good, good.checked(account, genesis, "mgr-1"))
        fun refused(what: String, keystore: MobileCredentialKeystore, account: String = this.account, genesis: String = this.genesis,
            signer: String = "mgr-1") = assertEquals(what, MobileCredentialFailure.KEYSTORE_UNREADABLE,
            assertThrows(what, MobileCredentialFailure::class.java) { keystore.checked(account, genesis, signer) }.reason)
        refused("another account", good, account = "acct-2")
        refused("another genesis", good, genesis = "34".repeat(32))
        refused("another signer", good, signer = "mgr-2")
        refused("another format", good.copy(format = 1))
        refused("a floor that isn't a hash", good.copy(directory = MobileCredentialFloorRecord(4uL, "CD".repeat(32))))
        refused("a short index key", good.copy(index = MobileCredentialKey(index.kid, ByteArray(31))))
        refused("a kid in capitals", good.copy(index = MobileCredentialKey("0A0A0A0A", index.key)))
        refused("a scope of no kind", good.copy(scopes = mapOf(global to MobileCredentialScopeRecord("account", null, globalKey))))
        refused("a short scope key", good.copy(scopes = mapOf(global to MobileCredentialScopeRecord("global", null, MobileCredentialKey(globalKey.kid, ByteArray(16))))))
        refused("a scope that isn't a hash", good.copy(scopes = mapOf("global" to MobileCredentialScopeRecord("global", null, globalKey))))
    }

    @Test fun aLandedCommitMovesTheKeysTheFloorAndTheGrants() {
        val held = held()
        assertSame("nothing pending", held, held.applyPending())

        val landed = held.copy(pending = pending()).applyPending()
        assertNull(landed.pending)
        assertEquals(keys(pending().scopes), keys(landed.scopes))
        assertEquals(MobileCredentialFloorRecord(5uL, "05".repeat(32)), landed.directory)
        // The deleted scope's floor stays.
        assertEquals(mapOf(global to MobileCredentialFloorRecord(5uL, "06".repeat(32)), repo to MobileCredentialFloorRecord(2uL, "02".repeat(32))),
            landed.manifests)
        // Grants at a kid the commit replaced, or of a scope it deleted, are gone; the index key's stays.
        assertEquals(slots(listOf(grant("dev-1", null, index.kid), grant("dev-1", global, newKey.kid, counter = 5uL))), slots(landed.grants))
        assertTrue(landed.granted("dev-1", devicePub, global, newKey.kid))
        assertFalse(landed.granted("dev-2", otherPub, global, newKey.kid))
        assertFalse(landed.granted("dev-1", devicePub, repo, repoKey.kid))
    }

    @Test fun aGrantIsHeldByItsDeviceItsKeyItsScopeAndItsKid() {
        val held = held()
        assertTrue(held.granted("dev-1", devicePub, null, index.kid))
        assertTrue(held.granted("dev-1", devicePub, global, globalKey.kid))
        assertFalse("another device", held.granted("dev-2", devicePub, global, globalKey.kid))
        assertFalse("another device key", held.granted("dev-1", otherPub, global, globalKey.kid))
        assertFalse("another scope", held.granted("dev-2", otherPub, repo, globalKey.kid))
        assertFalse("another kid", held.granted("dev-1", devicePub, global, newKey.kid))
        assertFalse("the index key isn't a scope's", held.granted("dev-2", otherPub, null, globalKey.kid))

        // A grant sent again takes the place of the one it repeats.
        val recorded = held.record(listOf(grant("dev-1", global, globalKey.kid, counter = 9uL), grant("dev-2", null, index.kid, otherPub, 9uL)))
        assertEquals(5, recorded.grants.size)
        assertEquals(listOf(9uL), recorded.grants.filter { it.device == "dev-1" && it.scope == global }.map { it.dirCounter })
        assertTrue(recorded.granted("dev-2", otherPub, null, index.kid))
    }
}
