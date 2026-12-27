package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredDirectory
import uniffi.atem_client_ffi.CredDirectoryPin
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NoHandle

/**
 * Every manager holds the credential keys (native-remote's RemoteCredentialManagerKeysTests): mgr-1 and mgr-2 are
 * current P-256 managers of one list, each with its own keystore, against one in-memory Station and the stand-in core.
 */
class MobileCredentialManagerKeysTest {
    private val account = "acct-1"
    private val genesis = "12".repeat(32)
    private val core = CredentialStandIn(account).also { it.members["mgr-2"] = CredentialStandIn.member("mgr-2") }
    /** The stand-in never reads the list: it is only handed through. */
    private val log = MembershipLog(NoHandle)
    private val now = HostClock(1_800_000_060_000uL, 1000uL, "boot-1")
    private val global = MobileCredentialScope.global
    private val repo = MobileCredentialScope.repo("github.com/agora-build/dialf")

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    /** What an app gives one manager's custodian: the key sets handed to that device, and a count of the times its own set changed. */
    private class Handed {
        var sets = listOf<MobileCredentialKeySet>()
        var asked = 0
        var changed = 0
    }

    private class Manager(val custodian: MobileCredentialCustodian, val storage: CredentialMemoryStorage, val handed: Handed)

    /** [device]'s custodian with its own keystore. Without [hook] the app supplies no handed keys. */
    private fun manager(device: String, station: CredentialMemoryStation, hook: Boolean = true): Manager {
        val signer = CredentialTestSigner("$device-key")
        val storage = CredentialMemoryStorage()
        val handed = Handed()
        val asked: (suspend (MembershipLog) -> List<MobileCredentialKeySet>)? = if (hook) ({ handed.asked++; handed.sets }) else null
        return Manager(MobileCredentialCustodian(account, genesis, device, signer.keyId, station, storage, { log }, signer, { now }, core,
            handedKeys = asked, keysChanged = { handed.changed++ }), storage, handed)
    }

    /** A Station that holds dev-1's certificate. */
    private fun certified(): CredentialMemoryStation = CredentialMemoryStation(core).also { station ->
        run { manager("mgr-1", station).custodian.uploadCertificate("dev-1", CredentialStandIn.certificate()) }
    }

    private fun value(text: String) = CredContent.Value(text, emptyList())

    /** A named value in one scope, the list naming it there (what an app composes for the custodian). */
    private suspend fun MobileCredentialCustodian.save(name: String, text: String, scope: CredScope = global) {
        val list = names()
        val put = MobileCredentialChange.Put(scope, name, value(text))
        if (list.entries.any { it.reference == name && scope in it.scopes }) return apply(listOf(put))
        apply(listOf(put, MobileCredentialChange.Names(list.copy(entries = list.entries + CredListEntry(name, null, "", listOf(scope))))))
    }

    private suspend fun keys(manager: Manager): MobileCredentialKeySet = checkNotNull(manager.custodian.handing()).keys

    private fun failure(reason: String, block: suspend () -> Unit): MobileCredentialFailure {
        val failure = assertThrows(MobileCredentialFailure::class.java) { run(block) }
        assertEquals(reason, failure.reason)
        return failure
    }

    private fun text(key: MobileCredentialKey?) = key?.let { it.kid + ":" + MobileManagerCoding.hex(it.key) }

    private fun held(scopes: Map<String, MobileCredentialScopeRecord>) =
        scopes.mapValues { (_, record) -> listOf(record.kind, record.id, text(record.key)) }

    // Two managers

    @Test fun aSecondManagerWithTheFirstsKeysReadsAndWritesAndTheFirstBuildsOnIt() = run {
        val station = certified()
        val first = manager("mgr-1", station)
        val second = manager("mgr-2", station)
        assertNull("no index key yet", first.custodian.handing())
        first.custodian.save("TOKEN", "one")
        second.handed.sets = listOf(keys(first))

        assertEquals(value("one"), second.custodian.content(global, "TOKEN"))
        val overview = second.custodian.overview()
        assertEquals(MobileCredentialOverview.Status.Ready, overview.status)
        assertFalse(overview.waitingForKeys)
        assertEquals(listOf(listOf("TOKEN")), overview.scopes.map { scope -> scope.rows.map { it.reference } })
        assertEquals("asked once: the keys it took are kept", 1, second.handed.asked)

        // Directory 2 on mgr-1's directory 1, and the host reads it.
        second.custodian.save("TOKEN", "two")
        assertEquals(listOf("mgr-2", "2"), station.directoryStatement?.let { listOf(it.signer, it.counter.toString()) })
        assertEquals("two", station.hostValue("TOKEN"))
        assertEquals("the one that signed the directory hands its keys to everyone", listOf(false, true),
            listOf(first.custodian.handing()?.own, second.custodian.handing()?.own))

        // mgr-1 holds every key mgr-2's directory names: it reads and builds on it with no one asked.
        assertEquals(value("two"), first.custodian.content(global, "TOKEN"))
        first.custodian.save("TOKEN", "three")
        assertEquals(listOf("mgr-1", "3"), station.directoryStatement?.let { listOf(it.signer, it.counter.toString()) })
        assertEquals("three", station.hostValue("TOKEN"))
        assertEquals(listOf(true, false), listOf(first.custodian.handing()?.own, second.custodian.handing()?.own))
        assertEquals(0, first.handed.asked)
        assertEquals(value("three"), second.custodian.content(global, "TOKEN"))
        assertEquals(1, second.handed.asked)
    }

    @Test fun aScopeTheSecondManagerMakesReachesTheFirstOnlyThroughANewKeySet() = run {
        val station = certified()
        val first = manager("mgr-1", station)
        val second = manager("mgr-2", station)
        first.custodian.save("TOKEN", "one")
        assertEquals("its first commit made the index key and Global's", 1, first.handed.changed)
        val old = keys(first)
        second.handed.sets = listOf(old)
        second.custodian.overview()
        assertEquals("it took the handed keys", 1, second.handed.changed)
        assertEquals(old.digest, keys(second).digest)

        second.custodian.save("TOKEN", "two")
        assertEquals("a new value makes no key", 1, second.handed.changed)
        second.custodian.save("GITHUB_TOKEN", "ghp", repo)
        assertEquals("the commit that made the repo's key landed", 2, second.handed.changed)
        val new = keys(second)
        assertNotEquals(old.digest, new.digest)

        // mgr-1 holds no key for the repo, and the set it had before doesn't bring one: it waits.
        val before = held(first.storage.keystore().scopes)
        first.handed.sets = listOf(old)
        val waiting = first.custodian.overview()
        assertTrue(waiting.waitingForKeys)
        assertEquals(MobileCredentialOverview.Status.TakeoverRequired("mgr-2"), waiting.status)
        assertTrue(waiting.scopes.isEmpty())
        assertEquals("mgr-2", failure(MobileCredentialFailure.WAITING_FOR_KEYS) { first.custodian.content(global, "TOKEN") }.signer)
        val sent = station.commitBodies.size
        failure(MobileCredentialFailure.WAITING_FOR_KEYS) { first.custodian.save("TOKEN", "three") }
        assertEquals(sent, station.commitBodies.size)
        assertEquals(1, first.handed.changed)
        assertEquals(before, held(first.storage.keystore().scopes))

        // The new set arrives: mgr-1 takes the repo's key, reports it, and reads and writes there.
        first.handed.sets = listOf(new)
        assertEquals(value("ghp"), first.custodian.content(repo, "GITHUB_TOKEN"))
        assertEquals(2, first.handed.changed)
        val ready = first.custodian.overview()
        assertEquals(MobileCredentialOverview.Status.Ready, ready.status)
        assertFalse(ready.waitingForKeys)
        assertEquals(listOf(global, repo), ready.scopes.map { it.scope })
        assertEquals(new.digest, keys(first).digest)
        first.custodian.save("GITHUB_TOKEN", "ghp-2", repo)
        assertEquals(2, first.handed.changed)
        assertEquals(value("ghp-2"), second.custodian.content(repo, "GITHUB_TOKEN"))
    }

    @Test fun aKeyTheSecondManagerReplacedOrDeletedIsFollowed() = run {
        val station = certified()
        val first = manager("mgr-1", station)
        val second = manager("mgr-2", station)
        first.custodian.save("TOKEN", "one")
        first.custodian.save("GITHUB_TOKEN", "ghp", repo)
        assertEquals(2, first.handed.changed)
        val old = keys(first)
        second.handed.sets = listOf(old)

        // A new key for Global: the commit that replaced it is reported, and dev-1 still reads.
        second.custodian.apply(listOf(MobileCredentialChange.NewKey(global)))
        assertEquals("the keys it took, then the key it replaced", 2, second.handed.changed)
        assertEquals("one", station.hostValue("TOKEN"))
        val records = checkNotNull(old.records(core)).second
        val pin = checkNotNull(station.directoryStatement).entries.first { records[it.scopeHmac]?.scope == global }
        assertNotEquals(records.getValue(pin.scopeHmac).key.kid, pin.kid)

        // mgr-1 holds Global's key at the old kid only: it waits, then takes the new one in the old one's place.
        first.handed.sets = listOf(old)
        assertTrue(first.custodian.overview().waitingForKeys)
        first.handed.sets = listOf(keys(second))
        assertEquals(value("one"), first.custodian.content(global, "TOKEN"))
        assertEquals(pin.kid, first.storage.keystore().scopes[pin.scopeHmac]?.key?.kid)
        assertEquals(3, first.handed.changed)

        // A scope mgr-2 deletes leaves no key missing: mgr-1 drops its key with no one asked.
        val list = second.custodian.names()
        second.custodian.apply(listOf(MobileCredentialChange.DeleteScope(repo),
            MobileCredentialChange.Names(list.copy(entries = list.entries.filterNot { it.scopes == listOf(repo) }))))
        assertEquals("a deleted scope changes the set", 3, second.handed.changed)
        val asked = first.handed.asked
        val after = first.custodian.overview()
        assertEquals(MobileCredentialOverview.Status.Ready, after.status)
        assertEquals(listOf(global), after.scopes.map { it.scope })
        assertEquals(asked, first.handed.asked)
        assertEquals(keys(second).digest, keys(first).digest)
    }

    // Waiting, or a takeover

    @Test fun withoutAHandedKeySetAManagerWaitsWhileAnotherManagerIsCurrent() = run {
        val station = certified()
        manager("mgr-1", station).custodian.save("TOKEN", "one")
        val held = station.directory

        // A set of another account history (its own index kid) is no more use than none.
        val stranger = manager("mgr-1", CredentialMemoryStation(core))
        stranger.custodian.save("TOKEN", "other")
        val handsStranger = manager("mgr-2", station)
        handsStranger.handed.sets = listOf(keys(stranger))

        for (second in listOf(manager("mgr-2", station, hook = false), manager("mgr-2", station), handsStranger)) {
            val overview = second.custodian.overview()
            assertTrue(overview.waitingForKeys)
            assertEquals(MobileCredentialOverview.Status.TakeoverRequired("mgr-1"), overview.status)
            assertEquals(1uL, overview.directoryCounter)
            assertTrue(overview.scopes.isEmpty())
            assertEquals(0, overview.grantsDue)
            assertEquals("mgr-1", failure(MobileCredentialFailure.WAITING_FOR_KEYS) { second.custodian.save("TOKEN", "two") }.signer)
            failure(MobileCredentialFailure.WAITING_FOR_KEYS) { second.custodian.content(global, "TOKEN") }
            failure(MobileCredentialFailure.WAITING_FOR_KEYS) { second.custodian.names() }
            assertEquals(0, second.custodian.grant())
            assertNull(second.storage.keystore().index)
            assertEquals(0, second.handed.changed)
            assertNull(second.custodian.handing())
        }
        assertSame(held, station.directory)
        assertEquals("one", station.hostValue("TOKEN"))
    }

    @Test fun withNoOtherP256ManagerALostKeystoreNeedsATakeover() = run {
        // mgr-ed manages with an Ed25519 key and viewer-1 doesn't manage.
        core.members.remove("mgr-2")
        core.members += mapOf("mgr-ed" to CredentialStandIn.member("mgr-ed", alg = KeyAlg.ED25519),
            "viewer-1" to CredentialStandIn.member("viewer-1", roles = listOf("view")))
        val station = certified()
        manager("mgr-1", station).custodian.save("TOKEN", "one")
        val fresh = manager("mgr-1", station)
        val overview = fresh.custodian.overview()
        assertEquals(MobileCredentialOverview.Status.TakeoverRequired("mgr-1"), overview.status)
        assertFalse(overview.waitingForKeys)
        assertEquals("asked, and nothing was handed", 1, fresh.handed.asked)
        failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { fresh.custodian.save("TOKEN", "two") }
        assertEquals(CredNamesList(emptyList(), emptyList()), fresh.custodian.names())
    }

    @Test fun aRemovedManagersDirectoryNeedsATakeoverWhateverIsHanded() = run {
        core.members["mgr-3"] = CredentialStandIn.member("mgr-3")
        val station = certified()
        val first = manager("mgr-1", station)
        val second = manager("mgr-2", station)
        first.custodian.save("TOKEN", "one")
        second.handed.sets = listOf(keys(first))
        second.custodian.save("TOKEN", "two")
        assertEquals("mgr-2", station.directoryStatement?.signer)
        val every = keys(second)
        core.members["mgr-2"] = CredentialStandIn.member("mgr-2", status = MemberStatusKind.REMOVED)

        // mgr-3 is current and is handed every key, but nothing mgr-2 signed verifies now.
        val third = manager("mgr-3", station)
        third.handed.sets = listOf(every)
        val overview = third.custodian.overview()
        assertEquals(MobileCredentialOverview.Status.TakeoverRequired("mgr-2"), overview.status)
        assertFalse(overview.waitingForKeys)
        assertEquals(2uL, overview.directoryCounter)
        assertEquals(0, third.handed.asked)
        assertNull(third.storage.keystore().index)
        assertEquals("mgr-2", failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { third.custodian.save("TOKEN", "three") }.signer)
    }

    @Test fun whatAManagerSignedIsSignedAgainBeforeItGoes() = run {
        val station = certified()
        val first = manager("mgr-1", station)
        val second = manager("mgr-2", station)
        first.custodian.save("TOKEN", "one")
        first.custodian.signAgain("mgr-2")
        assertEquals("mgr-2 signed nothing", 1, station.commitBodies.size)
        second.handed.sets = listOf(keys(first))
        second.custodian.save("TOKEN", "two")

        first.custodian.signAgain("mgr-2")
        assertEquals(listOf("mgr-1", "3"), station.directoryStatement?.let { listOf(it.signer, it.counter.toString()) })
        core.members["mgr-2"] = CredentialStandIn.member("mgr-2", status = MemberStatusKind.REMOVED)
        assertEquals(value("two"), first.custodian.content(global, "TOKEN"))
        assertEquals("two", station.hostValue("TOKEN"))
    }

    // The Credentials page on a phone that keeps a handoff

    /**
     * Another manager wrote the credentials: the phone waits for its keys, reads the newer handoff that carries them
     * when the page asks again, and then reads and writes (native-remote's
     * testAPhoneWaitingForCredentialKeysReadsItsNewerHandoffFirst).
     */
    @Test fun aPhoneWaitingForCredentialKeysReadsItsNewerHandoffFirst() = run {
        val station = certified()
        val first = manager("mgr-1", station)
        val second = manager("mgr-2", station)
        first.custodian.save("TOKEN", "one")
        // What the Station's handoff for mgr-2 carries; reading it saves it, so mgr-2's custodian is handed it.
        var carried = listOf<MobileCredentialKeySet>()
        var reads = 0
        suspend fun <T> page(work: suspend () -> T) = MobileHomeManager.withNewerHandoff({ reads++; second.handed.sets = carried }, work)

        val sent = station.commitBodies.size
        failure(MobileCredentialFailure.WAITING_FOR_KEYS) { page { second.custodian.save("OTHER", "two") } }
        assertEquals("the handoff was read before it answered", 1, reads)
        assertEquals("nothing was taken or sent", listOf(0, sent), listOf(second.handed.changed, station.commitBodies.size))

        // mgr-1's next handoff carries its keys.
        carried = listOf(keys(first))
        page { second.custodian.save("OTHER", "two") }
        assertEquals(2, reads)
        assertEquals(listOf("mgr-2", "2"), station.directoryStatement?.let { listOf(it.signer, it.counter.toString()) })
        assertEquals(listOf("OTHER", "TOKEN"), page { second.custodian.names() }.entries.map { it.reference }.sorted())
        assertEquals("with the keys held, no handoff is read", 2, reads)
    }

    /** The page takes no first handoff by itself (the owner confirms its signer elsewhere), so the phone goes on waiting. */
    @Test fun aHandoffThePageCantTakeLeavesThePhoneWaitingAndOtherFailuresReadNone() = run {
        val station = certified()
        val first = manager("mgr-1", station)
        val second = manager("mgr-2", station)
        first.custodian.save("TOKEN", "one")
        var reads = 0
        val refused = suspend { reads++; throw MobileDeviceIdentityFailure("confirmation_required") }
        assertEquals("mgr-1", failure(MobileCredentialFailure.WAITING_FOR_KEYS) {
            MobileHomeManager.withNewerHandoff(refused) { second.custodian.names() }
        }.signer)
        assertEquals(1, reads)
        assertEquals(2, second.handed.asked)

        failure(MobileCredentialFailure.NOT_FOUND) { MobileHomeManager.withNewerHandoff(refused) { first.custodian.content(global, "MISSING") } }
        assertEquals(1, reads)

        val cancelled = kotlinx.coroutines.CancellationException("gone")
        assertSame(cancelled, try {
            MobileHomeManager.withNewerHandoff({ throw cancelled }) { second.custodian.names() }
            null
        } catch (stopped: kotlinx.coroutines.CancellationException) { stopped })
    }

    // Taking a handed set

    private fun key(kid: String, byte: Int) = CredentialKeySets.key(kid, byte)

    private val hash = "ab".repeat(32)
    private val heldIndex = key("0a0a0a0a", 1)
    private val globalHmac = core.scopeHmac(heldIndex.key, global)
    private val repoHmac = core.scopeHmac(heldIndex.key, repo)

    /** A keystore that holds the index key and Global's, with floors, a grant and a pending commit. */
    private fun heldKeystore(): MobileCredentialKeystore {
        val scopes = mapOf(globalHmac to MobileCredentialScopeRecord(global, key("0b0b0b0b", 2)))
        return MobileCredentialKeystore(account, genesis, "mgr-1", index = heldIndex, scopes = scopes,
            usedKids = listOf("0a0a0a0a", "0b0b0b0b"), directory = MobileCredentialFloorRecord(5uL, hash),
            manifests = mapOf(globalHmac to MobileCredentialFloorRecord(4uL, hash)),
            grants = listOf(MobileCredentialIssuedGrant("dev-1", ByteArray(32) { 7 }, "index", null, "0a0a0a0a", 1uL)),
            pending = MobileCredentialPendingCommit(hash, "{}".toByteArray(), MobileCredentialFloorRecord(6uL, hash), emptyMap(), heldIndex,
                scopes, emptyList()))
    }

    /** The directory another manager signed over Global and the repo. */
    private val directory = CredDirectory(account, "mgr-2", 5uL, "0a0a0a0a", listOf(
        CredDirectoryPin(globalHmac, 4uL, hash, "0b0b0b0b"), CredDirectoryPin(repoHmac, 5uL, hash, "0c0c0c0c")))

    private fun set(index: MobileCredentialKey, global: MobileCredentialKey, repo: MobileCredentialKey, used: List<String> = emptyList()) =
        MobileCredentialKeySet.of(index, listOf(MobileCredentialScopeRecord(this.global, global), MobileCredentialScopeRecord(this.repo, repo)), used)

    @Test fun takingASetAddsTheMissingKeyAndNeverReplacesAHeldOneOrTouchesFloorsOrAPendingCommit() {
        val held = heldKeystore()
        // Global under the kid this device holds, with other bytes; the repo's key, which it lacks.
        val handed = set(key("0a0a0a0a", 1), key("0b0b0b0b", 9), key("0c0c0c0c", 3), listOf("0d0d0d0d", "0b0b0b0b"))
        val (taken, added) = held.adopt(handed, directory, core)
        assertTrue(added)
        assertSame(held.index, taken.index)
        assertSame("the held key stays", held.scopes.getValue(globalHmac), taken.scopes.getValue(globalHmac))
        assertEquals(listOf("repo", "github.com/agora-build/dialf", text(key("0c0c0c0c", 3))), held(taken.scopes).getValue(repoHmac))
        assertEquals(2, taken.scopes.size)
        assertEquals("merged, each once", listOf("0a0a0a0a", "0b0b0b0b", "0d0d0d0d", "0c0c0c0c"), taken.usedKids)
        assertEquals(held.directory, taken.directory)
        assertEquals(held.manifests, taken.manifests)
        assertEquals(held.grants, taken.grants)
        assertSame(held.pending, taken.pending)
        // Nothing more to take from it.
        val (again, more) = taken.adopt(handed, directory, core)
        assertFalse(more)
        assertArrayEquals(taken.encode(), again.encode())

        // An index key under the held kid with other bytes: the held one stays, and its scopes aren't this directory's.
        val (kept, other) = held.adopt(set(key("0a0a0a0a", 8), key("0b0b0b0b", 2), key("0c0c0c0c", 3)), directory, core)
        assertFalse(other)
        assertArrayEquals(held.encode(), kept.encode())

        // A device that holds nothing takes the index key and every key the directory names.
        val (filled, took) = MobileCredentialKeystore(account, genesis, "mgr-1").adopt(handed, directory, core)
        assertTrue(took)
        assertEquals(text(key("0a0a0a0a", 1)), text(filled.index))
        assertEquals(text(key("0b0b0b0b", 9)), text(filled.scopes[globalHmac]?.key))
        assertEquals(text(key("0c0c0c0c", 3)), text(filled.scopes[repoHmac]?.key))
        assertEquals(listOf("0d0d0d0d", "0b0b0b0b", "0a0a0a0a", "0c0c0c0c"), filled.usedKids)
        assertNull(filled.directory)
        assertSame(filled, filled.checked(account, genesis, "mgr-1"))
    }

    @Test fun aSetWhoseKidsArentTheDirectorysOrOfAnotherShapeIsIgnored() {
        val held = heldKeystore()
        val index = key("0a0a0a0a", 1)
        val globalKey = key("0b0b0b0b", 2)
        val repoKey = key("0c0c0c0c", 3)
        fun untouched(why: String, handed: MobileCredentialKeySet) {
            val (kept, added) = held.adopt(handed, directory, core)
            assertFalse(why, added)
            assertSame(why, held, kept)
        }
        untouched("another index kid", set(key("0f0f0f0f", 1), globalKey, repoKey, listOf("0d0d0d0d")))
        untouched("a key of 31 bytes", set(index, globalKey, MobileCredentialKey("0c0c0c0c", ByteArray(31) { 3 })))
        untouched("a kid that isn't lowercase hex", set(index, globalKey, key("0C0C0C0C", 3)))
        untouched("a used kid that isn't one", set(index, globalKey, repoKey, listOf("not-a-kid")))
        val repoRecord = MobileCredentialScopeRecord(repo, repoKey)
        untouched("a scope twice", MobileCredentialKeySet.of(index, listOf(repoRecord, repoRecord), emptyList()))
        core.refusedRepo = "github.com/agora-build/refused"
        for (outside in listOf(MobileCredentialScopeRecord("repo", core.refusedRepo, repoKey), MobileCredentialScopeRecord("host", null, repoKey),
            MobileCredentialScopeRecord("global", "dev-1", repoKey), MobileCredentialScopeRecord("account", null, repoKey))) {
            untouched("a scope outside the core's rule", MobileCredentialKeySet.of(index, listOf(outside), emptyList()))
        }
        untouched("more than 1,024 scopes", CredentialKeySets.sample(repos = 1_024).let {
            MobileCredentialKeySet(MobileCredentialKeySet.Key("0a0a0a0a", it.index.key), it.scopes, emptyList())
        })

        // The repo's key under a kid the directory doesn't pin isn't taken; the set's used kids still merge.
        val (merged, added) = held.adopt(set(index, globalKey, key("0e0e0e0e", 3), listOf("0e0e0e0e")), directory, core)
        assertFalse(added)
        assertEquals(held(held.scopes), held(merged.scopes))
        assertEquals(listOf("0a0a0a0a", "0b0b0b0b", "0e0e0e0e"), merged.usedKids)
    }

    @Test fun aKeySetsDigestCoversItsKidsAndScopesAndNeverKeyBytes() {
        val index = key("0a0a0a0a", 1)
        val globalKey = key("0b0b0b0b", 2)
        val repoKey = key("0c0c0c0c", 3)
        val one = set(index, globalKey, repoKey, listOf("0a0a0a0a"))
        // What native-remote's RemoteCredentialKeySet.digest gives the same set.
        assertEquals("58705b3f96be140978c957032bd0208666b46c0bdaae132c63cf755f6c9899e4", one.digest)
        // The same kids and scopes: other key bytes, another order, other used kids.
        assertEquals(one.digest, set(key("0a0a0a0a", 7), key("0b0b0b0b", 8), key("0c0c0c0c", 9)).digest)
        assertEquals(one.digest, MobileCredentialKeySet.of(index, listOf(MobileCredentialScopeRecord(repo, repoKey),
            MobileCredentialScopeRecord(global, globalKey)), listOf("0d0d0d0d")).digest)
        // Another index kid, a replaced key, a scope more or less, another scope under the same kid.
        val others = listOf(set(key("0f0f0f0f", 1), globalKey, repoKey), set(index, key("0e0e0e0e", 2), repoKey),
            MobileCredentialKeySet.of(index, listOf(MobileCredentialScopeRecord(global, globalKey)), emptyList()),
            MobileCredentialKeySet.of(index, listOf(MobileCredentialScopeRecord(global, globalKey),
                MobileCredentialScopeRecord(MobileCredentialScope.host("dev-1"), repoKey)), emptyList()))
        assertEquals(5, (others.map { it.digest } + one.digest).toSet().size)
    }

    @Test fun aKeystoresSetIsItsCommittedKeysAndNoneWithoutAnIndexKey() {
        assertNull(MobileCredentialKeystore(account, genesis, "mgr-1").keySet())
        val set = checkNotNull(heldKeystore().keySet())
        assertEquals(MobileCredentialKeySet.of(heldIndex, listOf(MobileCredentialScopeRecord(global, key("0b0b0b0b", 2))),
            listOf("0a0a0a0a", "0b0b0b0b")), set)
        // As a handoff's sealed part carries it: 32 bytes in unpadded base64url, and no id for Global.
        assertEquals("""{"index":{"key":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE","kid":"0a0a0a0a"},"scopes":[{"key":""" +
            """"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI","kid":"0b0b0b0b","kind":"global"}],"used_kids":["0a0a0a0a","0b0b0b0b"]}""",
            MobileManagerCoding.jcs(set.json()))
    }
}
