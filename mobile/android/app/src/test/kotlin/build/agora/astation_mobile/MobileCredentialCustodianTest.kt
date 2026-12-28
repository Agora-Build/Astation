package build.agora.astation_mobile

import build.agora.astation_mobile.CredentialMemoryStation.Fault
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredDirectory
import uniffi.atem_client_ffi.CredField
import uniffi.atem_client_ffi.CredKeyChanges
import uniffi.atem_client_ffi.CredListDefault
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredListView
import uniffi.atem_client_ffi.CredLiveProject
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.CredStatement
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NoHandle
import uniffi.atem_client_ffi.SignRequest

/**
 * The credentials custodian on the JVM (the cases of native-remote's RemoteCredentialCustodianTests that are the
 * client's own), against an in-memory Station. The core's work needs a device, so [CredentialStandIn] stands in for
 * it; what the core alone decides is checked on a device, in MobileCredentialCustodianDeviceTest.
 */
class MobileCredentialCustodianTest {
    private val account = "acct-1"
    private val genesis = "12".repeat(32)
    private val core = CredentialStandIn(account)
    /** The stand-in never reads the list: it is only handed through. */
    private val log = MembershipLog(NoHandle)
    private val now = HostClock(1_800_000_060_000uL, 1000uL, "boot-1")

    private val openRouter = "OpenRouter:work"
    private val dialf = "github.com/agora-build/dialf"
    private val projectId = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private val global = MobileCredentialScope.global
    private val repo = MobileCredentialScope.repo(dialf)
    private val project = MobileCredentialScope.project(projectId)
    private val host = MobileCredentialScope.host("dev-1")
    /** dev-1 in the project, which holds the repo. */
    private val projectView = CredListView(listOf("dev-1"), listOf(CredLiveProject(projectId, listOf("dev-1"), listOf(dialf))))

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    private fun custodian(station: CredentialMemoryStation, storage: CredentialMemoryStorage = CredentialMemoryStorage(),
        signer: CredentialTestSigner = CredentialTestSigner(), device: String = "mgr-1",
        kept: Map<String, MobileCredentialCertificate> = emptyMap(), name: (String) -> String? = { null },
        view: ((MembershipLog) -> CredListView)? = null) = MobileCredentialCustodian(account, genesis, device, signer.keyId,
        station, storage, { log }, signer, { now }, core, view ?: { CredListView(core.hosts(it), emptyList()) },
        certificates = { kept }, name = name)

    private fun certified(): CredentialMemoryStation = CredentialMemoryStation(core).also { station ->
        run { custodian(station).uploadCertificate("dev-1", CredentialStandIn.certificate()) }
    }

    private fun value(text: String) = CredContent.Value(text, emptyList())

    private fun connection(key: String, sessions: List<String> = emptyList()) = CredContent.Connection(
        listOf(CredField("base_url", "https://openrouter.example/api/v1")), listOf(CredField("api_key", key)), sessions)

    // What an app composes for the custodian: a credential's rows with the list of names that describes them.

    /** A named value in one scope, the list naming it there. */
    private suspend fun MobileCredentialCustodian.save(name: String, text: String, scope: CredScope = global) {
        val list = names()
        val put = MobileCredentialChange.Put(scope, name, value(text))
        if (list.entries.any { it.reference == name && scope in it.scopes }) return apply(listOf(put))
        apply(listOf(put, MobileCredentialChange.Names(list.copy(entries = list.entries + CredListEntry(name, null, "", listOf(scope))))))
    }

    /** A named value deleted from its scope and from the list. */
    private suspend fun MobileCredentialCustodian.remove(name: String, scope: CredScope = global) {
        val list = names()
        apply(listOf(MobileCredentialChange.Delete(scope, name),
            MobileCredentialChange.Names(list.copy(entries = list.entries.filterNot { it.reference == name && it.scopes == listOf(scope) }))))
    }

    /** A connection in every scope of its one entry, with one content. */
    private suspend fun MobileCredentialCustodian.connect(reference: String, content: CredContent, scopes: List<CredScope>) {
        val list = names()
        val puts = scopes.map { MobileCredentialChange.Put(it, reference, content) }
        if (list.entries.any { it.reference == reference && it.scopes == scopes }) return apply(puts)
        apply(puts + MobileCredentialChange.Names(list.copy(
            entries = list.entries.filterNot { it.reference == reference } + CredListEntry(reference, null, "", scopes))))
    }

    private fun failure(reason: String, block: suspend () -> Unit): MobileCredentialFailure {
        val failure = assertThrows(MobileCredentialFailure::class.java) { run(block) }
        assertEquals(reason, failure.reason)
        return failure
    }

    private fun stationFailure(reason: String, block: suspend () -> Unit) =
        assertEquals(reason, assertThrows(MobileCredentialStationFailure::class.java) { run(block) }.reason)

    private fun unread(block: () -> Unit) = assertThrows(CredentialHostReadFailure::class.java) { block() }.code

    /** A commit's rows: each one's scope, name and version. */
    private fun rows(body: ByteArray): List<List<String>> = JSONObject(String(body)).getJSONArray("rows").let { wires ->
        (0 until wires.length()).map { index ->
            val row = core.rowOf(MobileCredentialSigned.parse(wires.getJSONObject(index).get("row")).statement)
            listOf(row.scopeHmac, row.nameHmac, row.version.toString())
        }
    }

    private fun references(overview: MobileCredentialOverview) = overview.scopes.map { scope -> scope.rows.map { it.reference } }

    private fun versions(overview: MobileCredentialOverview) = overview.scopes.map { scope -> scope.rows.map { it.version } }

    // Writing and reading back

    @Test fun theFirstWriteStartsAtOneAndTheHostTheListGivesItToReadsIt() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val custodian = custodian(station, signer = signer)
        val empty = custodian.overview()
        assertEquals(MobileCredentialOverview.Status.Empty, empty.status)
        assertNull(empty.directoryCounter)
        assertEquals(CredNamesList(emptyList(), emptyList()), empty.names)
        assertEquals(listOf("dev-1"), empty.hosts.map { it.id })
        assertNotNull(empty.hosts.first().state.devicePub)

        custodian.save("API_KEY", "value-global")
        assertEquals(1uL, station.directoryStatement?.counter)
        assertEquals("one confirmation per write", 1, signer.summaries.size)
        assertEquals("Save API_KEY in Global.", signer.summaries[0].title)
        assertEquals(listOf("Update the list of names.", "Grants dev-1: the credential index, Global."), signer.summaries[0].details)
        // The value's row and the list's, global's manifest, the directory, the index and scope grants.
        assertEquals(6, signer.signed)
        assertEquals(0, signer.routine)
        assertEquals("value-global", station.hostValue("API_KEY"))

        // A repo no live project holds: its key goes to no host.
        custodian.save("REPO_TOKEN", "value-repo", repo)
        assertEquals(2uL, station.directoryStatement?.counter)
        assertEquals(listOf("Update the list of names."), signer.summaries[1].details)
        assertEquals("no_scope_grant", unread { station.hostValue("REPO_TOKEN", repo) })
        assertEquals("not_found", unread { station.hostValue("REPO_TOKEN") })

        val overview = custodian.overview()
        assertEquals(MobileCredentialOverview.Status.Ready, overview.status)
        assertEquals(2uL, overview.directoryCounter)
        assertEquals(listOf(global, repo), overview.scopes.map { it.scope })
        assertEquals(listOf(listOf("API_KEY"), listOf("REPO_TOKEN")), references(overview))
        assertEquals(listOf("API_KEY", "REPO_TOKEN"), overview.names.entries.map { it.reference })
        assertEquals(MobileCredentialOverview.LastFetch("dev-1", 1uL, 1_800_000_000_000), overview.scopes[0].rows[0].lastFetch)
        assertNull(overview.scopes[1].rows[0].lastFetch)
        assertFalse(overview.fetchLogUnavailable)
        assertEquals(setOf(overview.scopes[0].scopeHmac), overview.hosts.first().calledFor)
        assertEquals(setOf(overview.scopes[0].scopeHmac), overview.hosts.first().grantedScopes)
        assertTrue(overview.hosts.first().indexGranted)
        assertEquals(0, overview.grantsDue)
        // Two spellings of one reference share a row.
        assertEquals(value("value-repo"), custodian.content(repo, "repo_token"))
        failure(MobileCredentialFailure.NOT_FOUND) { custodian.content(repo, "MISSING") }
        failure(MobileCredentialFailure.NO_SCOPE) { custodian.content(project, "REPO_TOKEN") }
    }

    @Test fun versionsRiseAndADeletedNameGoesFromItsScopeAndTheList() = run {
        val station = certified()
        val custodian = custodian(station)
        custodian.save("TOKEN", "one")
        custodian.save("TOKEN", "two")
        assertEquals(listOf(listOf(2uL)), versions(custodian.overview()))
        assertEquals("two", station.hostValue("TOKEN"))
        custodian.remove("TOKEN")
        assertEquals("not_found", unread { station.hostValue("TOKEN") })
        val emptied = custodian.overview()
        assertEquals(listOf(emptyList<String>()), references(emptied))
        assertEquals(emptyList<CredListEntry>(), emptied.names.entries)
        custodian.save("TOKEN", "three")
        assertEquals(listOf(listOf(1uL)), versions(custodian.overview()))
        assertEquals(4uL, station.directoryStatement?.counter)
        assertEquals("three", station.hostValue("TOKEN"))
        val sent = station.commitBodies.size
        failure(MobileCredentialFailure.NOT_FOUND) { custodian.apply(listOf(MobileCredentialChange.Delete(global, "MISSING"))) }
        failure(MobileCredentialFailure.NO_SCOPE) { custodian.apply(listOf(MobileCredentialChange.Delete(repo, "TOKEN"))) }
        assertEquals(sent, station.commitBodies.size)
    }

    @Test fun aDeletedScopesKeyGoesAndTheScopeComesBackUnderANewOne() = run {
        val station = certified()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage, view = { projectView })
        custodian.save("TOKEN", "one", repo)
        val old = custodian.overview().scopes.last()
        custodian.apply(listOf(MobileCredentialChange.DeleteScope(repo), MobileCredentialChange.Names(CredNamesList(emptyList(), emptyList()))))
        assertEquals("global stays, with the list", 1, station.directoryStatement?.entries?.size)
        assertEquals(setOf(station.directoryStatement?.entries?.first()?.scopeHmac), storage.keystore().scopes.keys)
        assertEquals("not_found", unread { station.hostValue("TOKEN", repo) })
        failure(MobileCredentialFailure.NO_SCOPE) { custodian.apply(listOf(MobileCredentialChange.DeleteScope(repo))) }

        custodian.save("TOKEN", "back", repo)
        val again = custodian.overview().scopes.last()
        assertEquals(old.scopeHmac, again.scopeHmac)
        assertNotEquals(old.kid, again.kid)
        assertEquals(3uL, station.manifest(again.scopeHmac)?.counter)
        assertEquals("back", station.hostValue("TOKEN", repo))
    }

    @Test fun oneWriteOfSeveralRowsIsOneConfirmationAndOneCommit() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val custodian = custodian(station, signer = signer, view = { projectView })
        custodian.save("TOKEN", "old")
        val list = custodian.names()
        val named = list.copy(entries = list.entries + CredListEntry("OTHER", null, "", listOf(global)) +
            CredListEntry("REPO_TOKEN", "GitHub", "Pushes", listOf(repo)))
        custodian.apply(listOf(MobileCredentialChange.Put(global, "TOKEN", value("new")),
            MobileCredentialChange.Put(global, "OTHER", value("first")),
            MobileCredentialChange.Put(repo, "REPO_TOKEN", value("value-repo")), MobileCredentialChange.Names(named)))
        assertEquals(2, signer.summaries.size)
        assertEquals(2, station.commitBodies.size)
        assertEquals("Save TOKEN in Global.", signer.summaries[1].title)
        assertEquals(listOf("Save OTHER in Global.", "Save REPO_TOKEN in github.com/agora-build/dialf.", "Update the list of names.",
            "Grants dev-1: github.com/agora-build/dialf."), signer.summaries[1].details)
        assertEquals("Save TOKEN in Global. Save OTHER in Global. Save REPO_TOKEN in github.com/agora-build/dialf. " +
            "Update the list of names. Grants dev-1: github.com/agora-build/dialf.", signer.summaries[1].text)
        val directory = checkNotNull(station.directoryStatement)
        assertEquals(2uL, directory.counter)
        // Global's next manifest and the new repo scope's first, at the directory's counter.
        assertEquals(listOf(2uL, 2uL), directory.entries.map { it.manifestCounter })
        assertEquals("new", station.hostValue("TOKEN"))
        assertEquals("first", station.hostValue("OTHER"))
        assertEquals("value-repo", station.hostValue("REPO_TOKEN", repo))
        assertEquals(named, custodian.names())
    }

    @Test fun aConnectionInSeveralScopesIsOneCommitWithOneRowPerScope() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val custodian = custodian(station, signer = signer, view = { projectView })
        val content = connection("key-1")
        custodian.connect(openRouter, content, listOf(global, repo))
        assertEquals("one commit", 1, station.commitBodies.size)
        assertEquals(1, signer.summaries.size)
        // The list's row and one row in each scope.
        assertEquals(3, rows(station.commitBodies.last()).size)
        assertEquals(content, station.hostRead(global, openRouter))
        assertEquals(content, station.hostRead(repo, openRouter))
        val overview = custodian.overview()
        assertEquals(listOf(global, repo), overview.scopes.map { it.scope })
        assertEquals(listOf(listOf(openRouter), listOf(openRouter)), references(overview))
        assertEquals(listOf(CredListEntry(openRouter, null, "", listOf(global, repo))), overview.names.entries)
    }

    // The two confirmations

    @Test fun aRoutineCommitIsSignedWithNoPrompt() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val custodian = custodian(station, signer = signer)
        custodian.connect(openRouter, connection("key-1"), listOf(global))
        assertEquals(1, signer.summaries.size)
        assertEquals(0, signer.routine)

        // A new key from the service: the commit is given the committed row, so the core sees only the secret differs.
        custodian.connect(openRouter, connection("key-2"), listOf(global))
        assertEquals("no prompt", 1, signer.summaries.size)
        // The row, its manifest and the directory.
        assertEquals(3, signer.routine)
        assertEquals(connection("key-2"), station.hostRead(global, openRouter))
        assertEquals(listOf(listOf(2uL)), versions(custodian.overview()))
    }

    @Test fun removingEndedSessionsNeedsNoPrompt() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val custodian = custodian(station, signer = signer)
        custodian.save("TOKEN", "one")
        // Approved for two sessions on one host: a row the list doesn't name.
        custodian.apply(listOf(MobileCredentialChange.Put(host, openRouter, connection("key-1", listOf("ses-abcdefghij23", "ses-zyxwvutsrq76")))))
        assertEquals(2, signer.summaries.size)
        assertEquals("Save OpenRouter:work in host dev-1.", signer.summaries[1].title)
        assertEquals(listOf("TOKEN"), custodian.names().entries.map { it.reference })

        custodian.apply(listOf(MobileCredentialChange.RemoveSessions(host, openRouter, listOf("ses-abcdefghij23"))))
        assertEquals("no prompt", 2, signer.summaries.size)
        assertEquals(3, signer.routine)
        assertEquals(connection("key-1", listOf("ses-zyxwvutsrq76")), custodian.content(host, openRouter))

        // The last session ended: the row goes, still with no prompt (its manifest and the directory).
        custodian.apply(listOf(MobileCredentialChange.RemoveSessions(host, openRouter, listOf("ses-zyxwvutsrq76"))))
        assertEquals(2, signer.summaries.size)
        assertEquals(5, signer.routine)
        failure(MobileCredentialFailure.NOT_FOUND) { custodian.content(host, openRouter) }
        failure(MobileCredentialFailure.NOT_FOUND) {
            custodian.apply(listOf(MobileCredentialChange.RemoveSessions(host, openRouter, listOf("ses-zyxwvutsrq76"))))
        }
    }

    @Test fun aConfirmationThatSignsNothingIsCancelledAndNothingIsKept() = run {
        val station = certified()
        val storage = CredentialMemoryStorage()
        val none = object : MobileCredentialSigning {
            override suspend fun sign(requests: List<SignRequest>, summary: MobileCredentialSummary) = emptyList<ByteArray>()
            override suspend fun signRoutine(requests: List<SignRequest>) = emptyList<ByteArray>()
        }
        val custodian = MobileCredentialCustodian(account, genesis, "mgr-1", "mgr-1-key", station, storage, { log }, none, { now }, core)
        failure(MobileCredentialFailure.CANCELLED) { custodian.apply(listOf(MobileCredentialChange.Put(global, "TOKEN", value("one")))) }
        assertTrue(station.commitBodies.isEmpty())
        assertNull(storage.keystore().pending)
    }

    // Conflicts, lost answers and the floor

    @Test fun aConflictWithNothingMovedIsLeftToTheCaller() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage, signer)
        // The Station no longer admits the commit's grant: a 409, and its directory stays as it was.
        val certificates = station.certificates.toMap()
        station.beforeCommit = { station.certificates.clear() }
        val refused = failure(MobileCredentialFailure.REFUSED) { custodian.save("TOKEN", "one") }
        assertEquals("The Station refused this change (grant: no certificate). Its credentials are as they were; nothing was saved.",
            refused.detail)
        assertEquals("one confirmation, no second variant", 1, signer.summaries.size)
        assertEquals(1, station.commitBodies.size)
        assertNull(storage.keystore().pending)
        assertNull(station.directory)
        station.beforeCommit = null
        station.certificates.putAll(certificates)

        // The owner's own retry signs directory 1 again.
        custodian.save("TOKEN", "one")
        assertEquals(1uL, station.directoryStatement?.counter)

        // A routine commit signs its three statements once, not once per attempt.
        custodian.connect(openRouter, connection("key-1"), listOf(global))
        val routine = signer.routine
        val asked = signer.summaries.size
        station.faults += Fault.CONFLICT
        val again = failure(MobileCredentialFailure.REFUSED) { custodian.connect(openRouter, connection("key-2"), listOf(global)) }
        assertEquals("The Station refused this change (refused by a test). Its credentials are as they were; nothing was saved.", again.detail)
        assertEquals(routine + 3, signer.routine)
        assertEquals(asked, signer.summaries.size)
        assertNull(storage.keystore().pending)
        assertEquals(connection("key-1"), station.hostRead(global, openRouter))
    }

    @Test fun aChangeIsNeverBuiltAgainOnAnotherManagersDirectory() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage, signer)
        custodian.save("TOKEN", "one")
        // Directory 2, kept to land as another manager's while this phone, back at directory 1, commits.
        val first = station.held
        val keystore = checkNotNull(storage.data)
        custodian.save("OTHER", "two")
        val second = station.held
        station.held = first
        station.beforeCommit = { station.held = second; station.beforeCommit = null }
        storage.data = keystore

        val asked = signer.summaries.size
        val overview = custodian.overview()
        val put = MobileCredentialChange.Put(global, "TOKEN", value("new"))
        assertThrows(MobileCredentialStaleRevision::class.java) { run { custodian.apply(listOf(put), read = overview) } }
        assertEquals("the owner isn't asked again", asked + 1, signer.summaries.size)
        assertNull(storage.keystore().pending)
        assertEquals(2uL, station.directoryStatement?.counter)

        // It moved before the write already: nobody is asked at all.
        assertThrows(MobileCredentialStaleRevision::class.java) { run { custodian.apply(listOf(put), read = overview) } }
        assertEquals(asked + 1, signer.summaries.size)

        // From what is there now it lands, and the other change stays.
        custodian.save("TOKEN", "new")
        assertEquals(3uL, station.directoryStatement?.counter)
        assertEquals(listOf("new", "two"), listOf("TOKEN", "OTHER").map { station.hostValue(it) })
    }

    @Test fun aConflictAfterTheCommitLandedAppliesItAndKeepsItsNewKey() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage, signer, view = { projectView })
        custodian.save("TOKEN", "one")

        // The Station holds the commit and answers 409, as it does to the same bytes sent twice.
        station.faults += Fault.APPLY_THEN_CONFLICT
        custodian.save("REPO_TOKEN", "value-repo", repo)
        assertEquals("nothing was built again", 2, signer.summaries.size)
        assertNull(storage.keystore().pending)
        assertEquals(2uL, storage.keystore().directory?.counter)
        assertEquals(value("value-repo"), custodian.content(repo, "REPO_TOKEN"))

        // The same on a resend: the first send's answer was lost, and the commit lands before the second is weighed.
        station.faults += listOf(Fault.LOSE_BEFORE_APPLY, Fault.APPLY_THEN_CONFLICT)
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.save("DEPLOY_TOKEN", "deploy", host) }
        assertNotNull(storage.keystore().pending)
        val overview = custodian.overview()
        assertNull(storage.keystore().pending)
        assertEquals(3, signer.summaries.size)
        assertEquals(listOf(global, host, repo), overview.scopes.map { it.scope })
        assertEquals(0, overview.grantsDue)
        assertEquals("deploy", station.hostValue("DEPLOY_TOKEN", host))
    }

    @Test fun anOlderOrWithheldStateKeepsThePendingCommit() = run {
        val station = certified()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage, view = { projectView })
        custodian.save("TOKEN", "one")
        val first = station.held
        custodian.save("TOKEN", "two")
        // Directory 3 lands with a new scope's key, and its answer is lost.
        station.faults += Fault.APPLY_THEN_LOSE
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.save("REPO_TOKEN", "value-repo", repo) }
        val landed = station.held
        val pending = checkNotNull(storage.keystore().pending)

        // A read the floor refuses shows neither the commit nor its base, and proves nothing about it.
        station.held = first
        failure(MobileCredentialFailure.STALE) { custodian.overview() }
        assertArrayEquals(pending.body, storage.keystore().pending?.body)
        station.directory = null
        assertEquals(2uL, failure(MobileCredentialFailure.WITHHELD) { custodian.overview() }.floor)
        assertArrayEquals(pending.body, storage.keystore().pending?.body)

        station.held = landed
        val overview = custodian.overview()
        assertNull(storage.keystore().pending)
        assertEquals(listOf(global, repo), overview.scopes.map { it.scope })
        assertEquals("value-repo", station.hostValue("REPO_TOKEN", repo))
    }

    @Test fun aCommitTooLargeForTheStationIsNeverKeptToResend() = run {
        val station = certified()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage)
        custodian.save("TOKEN", "one")
        // Three values of 6,000,000 bytes are more than the 16 MiB of one commit.
        val list = custodian.names()
        val big = "v".repeat(6_000_000)
        val names = (0 until 3).map { "BIG_$it" }
        val changes = names.map { MobileCredentialChange.Put(global, it, value(big)) } +
            MobileCredentialChange.Names(list.copy(entries = list.entries + names.map { CredListEntry(it, null, "", listOf(global)) }))
        val sent = station.commitBodies.size
        stationFailure(MobileCredentialStationFailure.TOO_LARGE) { custodian.apply(changes) }
        assertEquals(sent, station.commitBodies.size)
        assertNull(storage.keystore().pending)
        assertEquals(listOf(listOf("TOKEN")), references(custodian.overview()))

        // A pending commit the Station answers 413 on its resend is dropped, so the read goes on.
        station.faults += listOf(Fault.LOSE_BEFORE_APPLY, Fault.TOO_LARGE)
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.save("TOKEN", "two") }
        assertNotNull(storage.keystore().pending)
        custodian.overview()
        assertNull(storage.keystore().pending)
        assertEquals("one", station.hostValue("TOKEN"))
    }

    @Test fun overlappingWritesRunOneAtATimeAndBothLand() = runBlocking {
        val station = certified()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage, view = { projectView })
        custodian.save("TOKEN", "one")
        val held = custodian.names()
        val list = held.copy(entries = held.entries + CredListEntry("REPO_TOKEN", null, "", listOf(repo)))
        val sessions = connection("key-1", listOf("ses-abcdefghij23"))
        // Each adds a scope with a new key. The first commit to reach the Station waits there while the other write is called.
        station.faults += Fault.SLOW
        val first = async {
            custodian.apply(listOf(MobileCredentialChange.Put(repo, "REPO_TOKEN", value("value-repo")), MobileCredentialChange.Names(list)))
        }
        val second = async { custodian.apply(listOf(MobileCredentialChange.Put(host, openRouter, sessions))) }
        first.await()
        second.await()

        assertEquals(3uL, station.directoryStatement?.counter)
        assertEquals(3, station.commitBodies.size)
        val keystore = storage.keystore()
        assertNull(keystore.pending)
        assertEquals(3uL, keystore.directory?.counter)
        assertEquals(3, keystore.scopes.size)
        assertEquals(listOf(global, host, repo), custodian.overview().scopes.map { it.scope })
        assertEquals("value-repo", station.hostValue("REPO_TOKEN", repo))
        assertEquals(sessions, station.hostRead(host, openRouter))
    }

    @Test fun aLostAnswerIsRecognizedAndAnUnappliedCommitResendsTheSameBytes() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage, signer)
        custodian.save("TOKEN", "one")

        // Applied, answer lost: the next read sees its own directory and keeps it.
        station.faults += Fault.APPLY_THEN_LOSE
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.save("TOKEN", "two") }
        assertNotNull(storage.keystore().pending)
        var sent = station.commitBodies.size
        custodian.overview()
        assertEquals("nothing is sent again", sent, station.commitBodies.size)
        assertNull(storage.keystore().pending)
        assertEquals(2uL, storage.keystore().directory?.counter)

        // Not applied: exactly the signed bytes again, with no new signature.
        station.faults += Fault.LOSE_BEFORE_APPLY
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.save("TOKEN", "three") }
        val signed = signer.signed
        val first = station.commitBodies.last()
        sent = station.commitBodies.size
        assertEquals(2uL, station.directoryStatement?.counter)
        custodian.overview()
        assertEquals(sent + 1, station.commitBodies.size)
        assertArrayEquals(first, station.commitBodies.last())
        assertEquals(signed, signer.signed)
        assertEquals(3uL, station.directoryStatement?.counter)
        assertEquals("three", station.hostValue("TOKEN"))
        assertNull(storage.keystore().pending)
    }

    @Test fun aPendingCommitOvertakenByAnotherWriteIsDropped() = run {
        val station = certified()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage)
        custodian.save("TOKEN", "one")
        val before = station.held
        val keystore = checkNotNull(storage.data)
        custodian.save("TOKEN", "two")
        val after = station.held
        // As if directory 2 were another write's: rewind to directory 1, then lose an unapplied commit on top of it.
        station.held = before
        station.faults += Fault.LOSE_BEFORE_APPLY
        storage.data = keystore
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.save("TOKEN", "three") }
        assertNotNull(storage.keystore().pending)
        // Directory 2 lands instead (another write's): the pending one is dropped, not sent.
        station.held = after
        val sent = station.commitBodies.size
        custodian.overview()
        assertEquals(sent, station.commitBodies.size)
        assertNull(storage.keystore().pending)
        assertEquals(core.statementHash(checkNotNull(after.directory).statement), storage.keystore().directory?.hash)
        custodian.save("TOKEN", "four")
        assertEquals(3uL, station.directoryStatement?.counter)
        assertEquals("four", station.hostValue("TOKEN"))
    }

    @Test fun aWithheldOrRolledBackDirectoryChangesNothingAndTheFloorStays() = run {
        val station = certified()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage)
        custodian.save("TOKEN", "one")
        val first = station.held
        // Directory 2 adds a host's scope and leaves global's manifest as it was: only the directory's floor shows the rollback.
        custodian.apply(listOf(MobileCredentialChange.Put(host, openRouter, connection("key-1", listOf("ses-abcdefghij23")))))
        val held = station.held
        val floor = checkNotNull(storage.keystore().directory)
        assertEquals(2uL, floor.counter)
        assertEquals(listOf(1uL, 2uL), checkNotNull(station.directoryStatement).entries.map { it.manifestCounter }.sorted())

        station.directory = null
        assertEquals(2uL, failure(MobileCredentialFailure.WITHHELD) { custodian.overview() }.floor)
        station.held = first
        val sent = station.commitBodies.size
        failure(MobileCredentialFailure.STALE) { custodian.save("TOKEN", "two") }
        assertEquals(sent, station.commitBodies.size)
        assertEquals("the floor never moves back", floor, storage.keystore().directory)

        station.held = held
        custodian.save("TOKEN", "two")
        assertEquals("two", station.hostValue("TOKEN"))
    }

    @Test fun aTamperedRowIsNeverOpened() = run {
        val station = certified()
        val custodian = custodian(station)
        custodian.save("TOKEN", "one")
        custodian.save("OTHER", "two")
        assertEquals(value("one"), custodian.content(global, "TOKEN"))
        val scope = checkNotNull(station.directoryStatement).entries.first().scopeHmac
        // Every row gets another row's value.
        val rows = station.rows.getValue(scope)
        val names = rows.keys.sorted()
        station.rows = station.rows + (scope to names.withIndex().associate { (at, name) ->
            name to MobileCredentialRowWire(rows.getValue(name).row, rows.getValue(names[(at + 1) % names.size]).value, rows.getValue(name).name)
        })
        failure(MobileCredentialFailure.INVALID_STATION) { custodian.content(global, "TOKEN") }
        // A listed row the Station doesn't serve.
        station.rows = station.rows + (scope to emptyMap())
        failure(MobileCredentialFailure.INVALID_STATION) { custodian.content(global, "TOKEN") }
    }

    @Test fun theKeystoreOfAnotherShapeIsRefusedAndKept() = run {
        val station = certified()
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage)
        custodian.save("TOKEN", "one")
        val good = checkNotNull(storage.data)
        for (other in listOf(storage.keystore().copy(format = 1).encode(), storage.keystore().copy(account = "acct-2").encode(),
            "not a keystore".toByteArray())) {
            storage.data = other
            failure(MobileCredentialFailure.KEYSTORE_UNREADABLE) { custodian.overview() }
            failure(MobileCredentialFailure.KEYSTORE_UNREADABLE) { custodian.save("TOKEN", "two") }
            assertSame(other, storage.data)
        }
        storage.data = good
        assertEquals("one", station.hostValue("TOKEN"))
        assertEquals(listOf(listOf("TOKEN")), references(custodian.overview()))
    }

    // Another manager's directory

    @Test fun aDirectoryThisManagerHoldsNoKeysOfIsNotWrittenOver() = run {
        val station = certified()
        custodian(station).save("TOKEN", "one")
        val held = station.directory

        // This manager's keystore lost (a reinstall): the Station's directory isn't one it holds keys for.
        val fresh = custodian(station)
        val overview = fresh.overview()
        assertEquals(MobileCredentialOverview.Status.TakeoverRequired("mgr-1"), overview.status)
        assertFalse("no other P-256 manager could hand them over", overview.waitingForKeys)
        assertEquals(1uL, overview.directoryCounter)
        assertTrue(overview.scopes.isEmpty())
        assertEquals(0, overview.grantsDue)
        assertEquals("mgr-1", failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { fresh.save("TOKEN", "two") }.signer)
        assertEquals(0, fresh.grant())
        assertSame(held, station.directory)
        assertEquals("one", station.hostValue("TOKEN"))
    }

    @Test fun aRemovedManagersDirectoryIsNotWrittenOver() = run {
        val station = certified()
        // mgr-old wrote directory 40 while current; it's removed now, so nothing it signed verifies.
        core.members["mgr-old"] = CredentialStandIn.member("mgr-old", status = MemberStatusKind.REMOVED)
        val statement = core.statement(CredStatement.Directory(CredDirectory(account, "mgr-old", 40uL, "0badc0de", emptyList())))
        station.directory = MobileCredentialSigned(statement, CredentialStandIn.sign(statement))
        val custodian = custodian(station)
        val overview = custodian.overview()
        assertEquals(MobileCredentialOverview.Status.TakeoverRequired("mgr-old"), overview.status)
        assertFalse(overview.waitingForKeys)
        assertEquals(40uL, overview.directoryCounter)
        failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { custodian.save("TOKEN", "mine") }
        assertTrue(station.commitBodies.isEmpty())

        custodian.startOver()
        assertEquals("mgr-1" to 40uL + (1uL shl 32), station.directoryStatement?.let { it.signer to it.counter })
        assertFalse(custodian.unfinished())
        custodian.save("TOKEN", "mine")
        assertEquals("mine", station.hostValue("TOKEN"))
        assertThrows(MobileCredentialStaleRevision::class.java) { run { custodian.startOver() } }
    }

    @Test fun onlyACurrentP256ManagerWrites() = run {
        val station = certified()
        core.members += mapOf("viewer-1" to CredentialStandIn.member("viewer-1", roles = listOf("view")),
            "mgr-ed" to CredentialStandIn.member("mgr-ed", alg = KeyAlg.ED25519),
            "mgr-old" to CredentialStandIn.member("mgr-old", status = MemberStatusKind.REMOVED),
            "svc-1" to CredentialStandIn.member("svc-1", kind = "service"))
        for (device in listOf("viewer-1", "mgr-ed", "mgr-old", "svc-1", "nobody")) {
            failure(MobileCredentialFailure.NOT_MANAGER) { custodian(station, device = device).save("TOKEN", "v") }
        }
        core.frozen = true
        failure(MobileCredentialFailure.NOT_MANAGER) { custodian(station).save("TOKEN", "v") }
        assertNull(station.directory)
        core.frozen = false
        custodian(station).save("TOKEN", "v")
        assertEquals(1uL, station.directoryStatement?.counter)
    }

    // Grants

    @Test fun aHostScopesKeyIsGrantedOnlyToThatHost() = run {
        core.hostIds = listOf("dev-1", "dev-2")
        val station = CredentialMemoryStation(core)
        val signer = CredentialTestSigner()
        val custodian = custodian(station, signer = signer)
        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate())
        custodian.uploadCertificate("dev-2", CredentialStandIn.certificate(ByteArray(32) { 0x42 }))
        val second = MobileCredentialScope.host("dev-2")

        custodian.save("TOKEN", "everywhere")
        custodian.save("DEPLOY_TOKEN", "only dev-2", second)
        assertEquals("Grants dev-2: host dev-2.", signer.summaries.last().details.last())
        val overview = custodian.overview()
        val everywhere = overview.scopes.first { it.scope == global }.scopeHmac
        val only = overview.scopes.first { it.scope == second }.scopeHmac
        val holders = station.grants.groupBy { it.grant.scopeHmac ?: "index" }.mapValues { (_, grants) -> grants.map { it.grant.deviceId }.toSet() }
        assertEquals(mapOf("index" to setOf("dev-1", "dev-2"), everywhere to setOf("dev-1", "dev-2"), only to setOf("dev-2")), holders)
        assertEquals(listOf(setOf(everywhere), setOf(everywhere, only)), overview.hosts.map { it.calledFor })
        assertEquals(0, overview.grantsDue)
        // dev-1 holds the index key, so it finds the row, and no key to open it.
        assertEquals("no_scope_grant", unread { station.hostValue("DEPLOY_TOKEN", second) })
        assertEquals("only dev-2", station.hostValue("DEPLOY_TOKEN", second, "dev-2"))
        assertEquals("everywhere", station.hostValue("TOKEN"))
    }

    @Test fun aHostVerifiedAfterTheWriteIsGrantedOnRequest() = run {
        val station = CredentialMemoryStation(core)
        val signer = CredentialTestSigner()
        val custodian = custodian(station, signer = signer)
        custodian.save("TOKEN", "one")
        assertEquals(0, station.grants.size)
        val waiting = custodian.overview()
        assertSame(MobileCredentialHostState.Missing, waiting.hosts.first().state)
        assertEquals(setOf(waiting.scopes[0].scopeHmac), waiting.hosts.first().calledFor)
        assertEquals("nothing to send before the host verifies", 0, waiting.grantsDue)
        assertEquals(0, custodian.grant())

        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate())
        assertEquals(2, custodian.overview().grantsDue)
        assertEquals(2, custodian.grant())
        assertEquals(MobileCredentialSummary("Grant access to Atem credentials.", listOf("Grants dev-1: the credential index, Global.")),
            signer.summaries.last())
        assertEquals("one", station.hostValue("TOKEN"))
        assertEquals(0, custodian.overview().grantsDue)
        assertEquals(0, custodian.grant())
        assertEquals(2, station.grants.size)
    }

    @Test fun aNewCertificateForTheHostGetsFreshGrants() = run {
        val station = certified()
        val custodian = custodian(station)
        custodian.save("TOKEN", "one")
        assertEquals(2, station.grants.size)
        // Re-verified with another device key: the Station drops the old grants.
        val other = ByteArray(32) { 0x42 }
        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate(other))
        assertEquals(0, station.grants.size)
        assertEquals(2, custodian.grant())
        assertEquals(2, station.grants.size)
        assertTrue(station.grants.all { it.grant.devicePub.contentEquals(other) })
    }

    @Test fun aHostWithARefusedCertificateGetsNoGrant() = run {
        val station = CredentialMemoryStation(core)
        station.certificates["dev-1"] = CredentialStandIn.certificate(signed = false)
        val custodian = custodian(station)
        custodian.save("TOKEN", "v")
        assertEquals(0, station.grants.size)
        val overview = custodian.overview()
        assertTrue(overview.hosts.first().state is MobileCredentialHostState.Refused)
        assertEquals(0, overview.grantsDue)
        assertEquals(0, custodian.grant())
    }

    // Following the device list

    private fun views(vararg views: CredListView) { views.mapTo(core.entries) { CredentialStandIn.Entry(it) } }

    @Test fun aHostThatLeavesAProjectLosesItsKeyAndTheOnesThatStayGetTheNewOne() = run {
        core.hostIds = listOf("dev-1", "dev-2")
        val station = CredentialMemoryStation(core)
        val both = CredListView(listOf("dev-1", "dev-2"), listOf(CredLiveProject(projectId, listOf("dev-1", "dev-2"), listOf(dialf))))
        views(both)
        val storage = CredentialMemoryStorage()
        val custodian = custodian(station, storage, view = { core.view() })
        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate())
        custodian.uploadCertificate("dev-2", CredentialStandIn.certificate(ByteArray(32) { 0x42 }))
        custodian.save("TOKEN", "global")
        custodian.save("PROJECT_KEY", "project", project)
        custodian.save("REPO_TOKEN", "repo", repo)
        assertEquals("project", station.hostValue("PROJECT_KEY", project, "dev-2"))
        val before = checkNotNull(station.directoryStatement)

        views(CredListView(both.hosts, listOf(CredLiveProject(projectId, listOf("dev-1"), listOf(dialf)))))
        custodian.follow(1)
        assertNull(storage.keystore().behind)
        assertEquals("one commit", before.counter + 1uL, station.directoryStatement?.counter)
        val overview = custodian.overview()
        val everywhere = overview.scopes.first { it.scope == global }
        for (scope in overview.scopes.filter { it.scope != global }) {
            assertNotEquals(before.entries.first { it.scopeHmac == scope.scopeHmac }.kid, scope.kid)
            assertEquals("sealed again at its version", listOf(1uL), scope.rows.map { it.version })
            assertEquals(setOf("dev-1"), station.grants.filter { it.grant.scopeHmac == scope.scopeHmac }.map { it.grant.deviceId }.toSet())
        }
        assertEquals(before.entries.first { it.scopeHmac == everywhere.scopeHmac }.kid, everywhere.kid)
        assertEquals("project", station.hostValue("PROJECT_KEY", project))
        assertEquals("repo", station.hostValue("REPO_TOKEN", repo))
        assertEquals("no_scope_grant", unread { station.hostValue("PROJECT_KEY", project, "dev-2") })
        assertEquals("global", station.hostValue("TOKEN", device = "dev-2"))
        assertEquals(0, overview.grantsDue)
    }

    @Test fun aRemovedProjectsScopeGoesWithItsNamesAndAJoiningHostIsGranted() = run {
        val station = certified()
        val none = CredListView(listOf("dev-1"), emptyList())
        views(none)
        val custodian = custodian(station, view = { core.view() })
        custodian.save("TOKEN", "global")
        val held = custodian.names()
        val agoraName = "Agora:Astation dev"
        val list = CredNamesList(held.entries + CredListEntry("PROJECT_KEY", null, "", listOf(project)) +
            CredListEntry(agoraName, null, "The dev project", listOf(project)) +
            CredListEntry(openRouter, null, "", listOf(global, project)),
            listOf(CredListDefault("Agora", agoraName, null), CredListDefault("OpenRouter", openRouter, projectId)))
        val agora = CredContent.Connection(listOf(CredField("app_id", "0a".repeat(16))), emptyList(), emptyList())
        custodian.apply(listOf(MobileCredentialChange.Put(project, "PROJECT_KEY", value("project")),
            MobileCredentialChange.Put(project, agoraName, agora),
            MobileCredentialChange.Put(global, openRouter, connection("key-1")),
            MobileCredentialChange.Put(project, openRouter, connection("key-1")), MobileCredentialChange.Names(list)))
        assertEquals("no host is in the project yet", "no_scope_grant", unread { station.hostRead(project, openRouter) })

        // dev-1 joins the project: the project's key, with no new commit.
        views(projectView)
        val commits = station.commitBodies.size
        custodian.follow(1)
        assertEquals(commits, station.commitBodies.size)
        assertEquals(connection("key-1"), station.hostRead(project, openRouter))

        // project_remove: its scope and rows go. A named value only it held goes from the list; a connection stays in it
        // with no places, with its description and its default everywhere.
        views(none)
        custodian.follow(2)
        assertEquals(commits + 1, station.commitBodies.size)
        val overview = custodian.overview()
        assertEquals(listOf(global), overview.scopes.map { it.scope })
        assertEquals(listOf(CredListEntry("TOKEN", null, "", listOf(global)), CredListEntry(agoraName, null, "The dev project", emptyList()),
            CredListEntry(openRouter, null, "", listOf(global))), overview.names.entries)
        assertEquals(listOf(CredListDefault("Agora", agoraName, null)), overview.names.defaults)
        assertEquals(connection("key-1"), station.hostRead(global, openRouter))
        assertEquals("not_found", unread { station.hostRead(project, openRouter) })

        // remove_host: global gets a new key, and the account a new index key.
        val old = checkNotNull(station.directoryStatement)
        views(CredListView(emptyList(), emptyList()))
        custodian.follow(3)
        assertNotEquals(old.entries.first().kid, checkNotNull(station.directoryStatement).entries.first().kid)
        assertNotEquals(old.indexKid, checkNotNull(station.directoryStatement).indexKid)
        assertEquals("dev-1 holds no grant at the new kid", "no_index_grant", unread { station.hostValue("TOKEN") })
        assertEquals(value("global"), custodian.content(global, "TOKEN"))
    }

    @Test fun aMissedChangeIsMadeUpForByTheNextOne() = run {
        val station = certified()
        val none = CredListView(listOf("dev-1"), emptyList())
        views(projectView)
        val storage = CredentialMemoryStorage()
        val signer = CredentialTestSigner()
        val custodian = custodian(station, storage, signer, view = { core.view() })
        custodian.save("PROJECT_KEY", "project", project)
        custodian.save("REPO_TOKEN", "repo", repo)
        val kid = checkNotNull(station.directoryStatement).entries.first { it.scopeHmac == scopeHmac(custodian, repo) }.kid

        // The project is removed, and the owner declines the credentials' change.
        views(none)
        signer.cancel = true
        failure(MobileCredentialFailure.CANCELLED) { custodian.follow(1) }
        assertEquals("one entry came before it", 1, storage.keystore().behind)
        assertTrue(custodian.unfinished())

        // Another change follows from there: both come in one commit, and the first place stays while it fails.
        views(CredListView(listOf("dev-1"), listOf(CredLiveProject("other", listOf("dev-1"), emptyList()))))
        failure(MobileCredentialFailure.CANCELLED) { custodian.follow(2) }
        assertEquals(1, storage.keystore().behind)
        signer.cancel = false
        val counter = checkNotNull(station.directoryStatement).counter
        custodian.follow(2)
        assertEquals(counter + 1uL, station.directoryStatement?.counter)
        assertNull(storage.keystore().behind)
        assertEquals(emptyList<String>(), custodian.overview().scopes.filter { it.scope == project }.map { it.kid })
        assertNotEquals("the repo left the host with the project", kid,
            checkNotNull(station.directoryStatement).entries.first { it.scopeHmac == scopeHmac(custodian, repo) }.kid)

        // Nothing is owed now, so nothing is asked or sent.
        val commits = station.commitBodies.size
        assertNull(custodian.finish())
        assertEquals(commits, station.commitBodies.size)
    }

    private suspend fun scopeHmac(custodian: MobileCredentialCustodian, scope: CredScope) =
        custodian.overview().scopes.first { it.scope == scope }.scopeHmac

    @Test fun aHostRemovedAndPairedAgainGetsNewKeysForItsScopes() = run {
        core.hostIds = listOf("dev-1", "dev-2")
        val station = CredentialMemoryStation(core)
        val storage = CredentialMemoryStorage()
        val with = CredListView(listOf("dev-1", "dev-2"), listOf(CredLiveProject(projectId, listOf("dev-1", "dev-2"), listOf(dialf))))
        val without = CredListView(listOf("dev-2"), listOf(CredLiveProject(projectId, listOf("dev-2"), listOf(dialf))))
        views(with)
        val signer = CredentialTestSigner()
        val custodian = custodian(station, storage, signer, view = { core.view() })
        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate())
        custodian.uploadCertificate("dev-2", CredentialStandIn.certificate(ByteArray(32) { 0x42 }))
        for ((name, scope) in listOf("TOKEN" to global, "PROJECT_KEY" to project, "REPO_TOKEN" to repo, "HOST_KEY" to host))
            custodian.save(name, name, scope)
        val before = custodian.overview().scopes.associate { it.scope to it.kid }

        // Its removal is missed, then it is paired again under the same ID: the lists before and after the two entries are
        // the same, so only the removal alone says which keys it takes.
        views(without)
        signer.cancel = true
        failure(MobileCredentialFailure.CANCELLED) { custodian.follow(1) }
        signer.cancel = false
        views(with)
        val commits = station.commitBodies.size
        custodian.follow(2)

        assertEquals("the list of names first, then the keys", commits + 2, station.commitBodies.size)
        val after = custodian.overview().scopes.associate { it.scope to it.kid }
        assertEquals("the host's own scope went with it", setOf(global, project, repo), after.keys)
        for ((scope, kid) in after) assertNotEquals(MobileCredentialScope.plainName(scope) { null }, before[scope], kid)
        assertEquals(listOf("TOKEN", "PROJECT_KEY", "REPO_TOKEN"), custodian.names().entries.map { it.reference })
        // Paired again, it reads at the new keys.
        assertEquals("TOKEN", station.hostValue("TOKEN"))
        assertEquals("PROJECT_KEY", station.hostValue("PROJECT_KEY", project, "dev-2"))
        assertNull(storage.keystore().behind)
    }

    // A removed host

    private val otherId = "9d2a41e7-5c38-4f06-8b1d-70c4e6a95f12"
    private val other = MobileCredentialScope.project(otherId)
    private val otherHost = MobileCredentialScope.host("dev-2")

    /** dev-1 and dev-2 share a project with a repo; dev-2 alone is in the other project. */
    private fun shared(vararg hosts: String) = CredListView(hosts.toList(), listOf(
        CredLiveProject(projectId, hosts.toList(), listOf(dialf)), CredLiveProject(otherId, listOf("dev-2"), emptyList())))

    /** Five credentials in six scopes, read by both hosts, and then dev-1's removal, which the credentials don't follow yet. */
    private suspend fun removing(station: CredentialMemoryStation, storage: CredentialMemoryStorage, signer: CredentialTestSigner): MobileCredentialCustodian {
        core.hostIds = listOf("dev-1", "dev-2")
        views(shared("dev-1", "dev-2"))
        val custodian = custodian(station, storage, signer, view = { core.view() })
        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate())
        custodian.uploadCertificate("dev-2", CredentialStandIn.certificate(ByteArray(32) { 0x42 }))
        custodian.save("TOKEN", "old")
        for ((name, scope) in listOf("TOKEN" to global, "PROJECT_KEY" to project, "REPO_TOKEN" to repo, "HOST_KEY" to host,
            "OTHER_KEY" to other, "OTHER_HOST" to otherHost)) custodian.save(name, name, scope)
        core.hostIds = listOf("dev-2")
        views(shared("dev-2"))
        return custodian
    }

    private suspend fun assertReplaced(before: MobileCredentialOverview, beforeIndex: String?, custodian: MobileCredentialCustodian,
        station: CredentialMemoryStation, storage: CredentialMemoryStorage) {
        assertNull(storage.keystore().behind)
        assertNull(storage.keystore().pending)
        val after = custodian.overview()
        assertEquals("the host's own scope went with it", setOf(global, project, repo, other, otherHost), after.scopes.map { it.scope }.toSet())
        assertEquals(listOf("TOKEN", "PROJECT_KEY", "REPO_TOKEN", "OTHER_KEY", "OTHER_HOST"), after.names.entries.map { it.reference })
        assertNotEquals(beforeIndex, storage.keystore().index?.kid)
        for (scope in after.scopes) {
            val old = before.scopes.first { it.scope == scope.scope }
            assertNotEquals("every scope is under a new name", old.scopeHmac, scope.scopeHmac)
            assertEquals("a row keeps its version", old.rows.map { it.version }, scope.rows.map { it.version })
            assertEquals("only what dev-1 held gets a new key", scope.scope in setOf(other, otherHost), old.kid == scope.kid)
        }
        assertEquals("no floor under an old name is kept", after.scopes.map { it.scopeHmac }.toSet(), storage.keystore().manifests.keys)
        for ((name, scope) in listOf("TOKEN" to global, "PROJECT_KEY" to project, "REPO_TOKEN" to repo, "OTHER_KEY" to other, "OTHER_HOST" to otherHost))
            assertEquals(name, station.hostValue(name, scope, "dev-2"))
        assertEquals("no_index_grant", unread { station.hostValue("TOKEN") })
        assertEquals(0, after.grantsDue)
    }

    @Test fun aRemovedHostsKeysAreReplacedInOneCommitThatCarriesTheGrants() = run {
        val station = CredentialMemoryStation(core)
        val storage = CredentialMemoryStorage()
        val signer = CredentialTestSigner()
        val custodian = removing(station, storage, signer)
        val before = custodian.overview()
        val index = storage.keystore().index?.kid
        val commits = station.commitBodies.size
        val uploads = station.grantUploads

        // The list of names still names dev-1's own scope, so a commit without it comes first.
        custodian.follow(1)
        assertEquals(commits + 2, station.commitBodies.size)
        val (first, rotation) = station.commitBodies.takeLast(2).map { JSONObject(String(it)) }
        assertEquals("only the list changed", 1, first.getJSONArray("rows").length())
        assertEquals(0, first.getJSONArray("grants").length())
        assertEquals("the index key and dev-2's five scopes", 6, rotation.getJSONArray("grants").length())
        assertEquals("nothing is left to grant after it", uploads, station.grantUploads)
        assertReplaced(before, index, custodian, station, storage)
        assertEquals("Replace the account's credential keys.", signer.summaries.last().title)

        // The next change is written under the new names.
        custodian.save("TOKEN", "next")
        assertEquals("next", station.hostValue("TOKEN", device = "dev-2"))
    }

    @Test fun aStopBetweenTheTwoCommitsGoesOnWithTheKeys() = run {
        val station = CredentialMemoryStation(core)
        val storage = CredentialMemoryStorage()
        val signer = CredentialTestSigner()
        val custodian = removing(station, storage, signer)
        val before = custodian.overview()
        val index = storage.keystore().index?.kid
        val commits = station.commitBodies.size

        station.beforeCommit = { signer.cancel = true }
        failure(MobileCredentialFailure.CANCELLED) { custodian.follow(1) }
        assertEquals("the names went, the keys didn't", commits + 1, station.commitBodies.size)
        assertEquals("dev-1 still reads it by its old keys", "TOKEN", station.hostValue("TOKEN"))
        assertTrue(custodian.unfinished())

        station.beforeCommit = null
        signer.cancel = false
        custodian.finish()
        assertEquals("the keys alone", commits + 2, station.commitBodies.size)
        assertReplaced(before, index, custodian, station, storage)
    }

    @Test fun aRotationWhoseAnswerWasLostIsNotMadeTwice() {
        for (lost in listOf(Fault.APPLY_THEN_LOSE, Fault.LOSE_BEFORE_APPLY)) {
            core.entries.clear()
            run {
                val station = CredentialMemoryStation(core)
                val storage = CredentialMemoryStorage()
                val custodian = removing(station, storage, CredentialTestSigner())
                val before = custodian.overview()
                val index = storage.keystore().index?.kid
                station.beforeCommit = { station.beforeCommit = null; station.faults += lost }
                stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.follow(1) }
                assertEquals("owed until the Station holds it", 1, storage.keystore().behind)
                val rotation = station.commitBodies.last()

                custodian.finish()
                assertArrayEquals("$lost: at most the same bytes again", rotation, station.commitBodies.last())
                assertReplaced(before, index, custodian, station, storage)
            }
        }
    }

    @Test fun anAccountTooLargeForNewKeysStaysOwedAndOnlyADeletionGoesOn() = run {
        val station = CredentialMemoryStation(core)
        val storage = CredentialMemoryStorage()
        val custodian = removing(station, storage, CredentialTestSigner())
        val store = MobileCredentialStore(custodian, core)
        // Five rows and the list of names once dev-1's own scope is gone.
        core.mostRows = 5
        failure(MobileCredentialFailure.KEYS_TOO_LARGE) { custodian.follow(1) }
        assertTrue(custodian.unfinished())
        assertEquals(1, storage.keystore().behind)
        val (_, message) = MobileCredentialStore.failure(MobileCredentialFailure(MobileCredentialFailure.KEYS_TOO_LARGE), saving = true)
        assertTrue(message, message.startsWith("This account holds too much to replace its credential keys."))

        val items = store.items { "" }
        val item = items.first { it.name == "OTHER_KEY" }
        failure(MobileCredentialFailure.KEYS_TOO_LARGE) {
            store.save(MobileScopedChange(MobileScopedChange.Op.CHANGE_VALUE, item, value = "new"))
        }
        store.save(MobileScopedChange(MobileScopedChange.Op.DELETE, item))
        assertTrue("still owed", custodian.unfinished())

        custodian.finish()
        assertFalse(custodian.unfinished())
        assertEquals(listOf("TOKEN", "PROJECT_KEY", "REPO_TOKEN", "OTHER_HOST"), custodian.names().entries.map { it.reference })
        assertEquals("no_index_grant", unread { station.hostValue("TOKEN") })
        assertEquals("TOKEN", station.hostValue("TOKEN", device = "dev-2"))
    }

    @Test fun aManagerThatGoesReplacesEveryKeyInOneCommit() = run {
        core.hostIds = listOf("dev-1", "dev-2")
        val station = CredentialMemoryStation(core)
        val storage = CredentialMemoryStorage()
        val signer = CredentialTestSigner()
        val both = shared("dev-1", "dev-2")
        views(both)
        val custodian = custodian(station, storage, signer, view = { core.view() })
        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate())
        custodian.uploadCertificate("dev-2", CredentialStandIn.certificate(ByteArray(32) { 0x42 }))
        custodian.save("TOKEN", "one")
        custodian.save("PROJECT_KEY", "project", project)
        val before = custodian.overview()
        val index = storage.keystore().index?.kid
        val commits = station.commitBodies.size

        // A device that doesn't manage goes: nothing is called for, and nobody is asked.
        val asked = signer.summaries.size
        core.entries += CredentialStandIn.Entry(both)
        custodian.follow(1)
        assertEquals(commits to asked, station.commitBodies.size to signer.summaries.size)

        // The owner declines the new keys: they stay owed.
        core.entries += CredentialStandIn.Entry(both, takesManage = true)
        signer.cancel = true
        failure(MobileCredentialFailure.CANCELLED) { custodian.follow(2) }
        assertEquals(2, storage.keystore().behind)
        signer.cancel = false
        assertEquals("no scope goes", emptyList<CredScope>(), custodian.finish())

        assertEquals("the names, the rows and the grants in one", commits + 1, station.commitBodies.size)
        assertEquals("Replace the account's credential keys.", signer.summaries.last().title)
        assertNotEquals(index, storage.keystore().index?.kid)
        assertNull(storage.keystore().behind)
        val after = custodian.overview()
        assertEquals(before.scopes.map { it.scope }.toSet(), after.scopes.map { it.scope }.toSet())
        for (scope in after.scopes) {
            val old = before.scopes.first { it.scope == scope.scope }
            assertNotEquals(old.scopeHmac, scope.scopeHmac)
            assertNotEquals("every scope has a new key", old.kid, scope.kid)
        }
        assertEquals(0, after.grantsDue)
        for (host in core.hostIds) assertEquals("one", station.hostValue("TOKEN", device = host))
        assertEquals("project", station.hostValue("PROJECT_KEY", project, "dev-2"))
    }

    @Test fun anotherDevicesEntriesAreItsOwnToFollow() = run {
        core.hostIds = listOf("dev-1", "dev-2")
        val station = CredentialMemoryStation(core)
        val storage = CredentialMemoryStorage()
        fun project(vararg hosts: String) = CredListView(listOf("dev-1", "dev-2"), listOf(CredLiveProject(projectId, hosts.toList(), emptyList())))
        views(project("dev-1", "dev-2"))
        val custodian = custodian(station, storage, view = { core.view() })
        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate())
        custodian.uploadCertificate("dev-2", CredentialStandIn.certificate(ByteArray(32) { 0x42 }))
        custodian.save("PROJECT_KEY", "project", project)
        val counter = station.directoryStatement?.counter

        // The other manager took dev-2 out and makes its new key itself; this phone's own entry only adds a project.
        core.entries += CredentialStandIn.Entry(project("dev-1"), signer = "mgr-2")
        views(CredListView(listOf("dev-1", "dev-2"), project("dev-1").projects + CredLiveProject("other", listOf("dev-1"), emptyList())))
        custodian.follow(1)
        assertEquals(counter, station.directoryStatement?.counter)
        assertNull(storage.keystore().behind)
    }

    @Test fun finishingMakesUpForWhatWasMissedUpToTheListNow() = run {
        val station = certified()
        val none = CredListView(listOf("dev-1"), emptyList())
        views(projectView)
        val storage = CredentialMemoryStorage()
        val signer = CredentialTestSigner()
        val custodian = custodian(station, storage, signer, name = { if (it == projectId) "Astation" else null }, view = { core.view() })
        custodian.save("PROJECT_KEY", "project", project)
        views(none)
        // The app was killed before the follow started: all that is left is where it stopped.
        storage.data = storage.keystore().owing(1).encode()
        assertTrue(custodian.unfinished())

        // The owner declines: still owed.
        signer.cancel = true
        failure(MobileCredentialFailure.CANCELLED) { custodian.finish() }
        assertTrue(custodian.unfinished())
        signer.cancel = false
        assertEquals(listOf(project), custodian.finish())
        assertEquals("Delete project Astation and its credentials.", signer.summaries.last().title)
        assertFalse(custodian.unfinished())
        assertEquals(listOf(global), custodian.overview().scopes.map { it.scope })
        assertNull(custodian.finish())
    }

    @Test fun aFollowStartsOverWhenAnotherManagersChangeLandsFirst() = run {
        val station = certified()
        views(projectView)
        val storage = CredentialMemoryStorage()
        val signer = CredentialTestSigner()
        val custodian = custodian(station, storage, signer, view = { core.view() })
        custodian.save("PROJECT_KEY", "project", project)
        views(CredListView(listOf("dev-1"), emptyList()))
        // Directories 3 to 5, each to land as another manager's while this phone commits.
        val first = station.held
        val keystore = checkNotNull(storage.data)
        val later = ArrayDeque<CredentialMemoryStation.Held>()
        for (text in listOf("two", "three", "four")) {
            custodian.save("OTHER", text)
            later += station.held
        }
        station.held = first
        storage.data = keystore
        station.beforeCommit = { later.removeFirstOrNull()?.let { station.held = it } }

        val asked = signer.summaries.size
        failure(MobileCredentialFailure.STATION_KEPT_CHANGING) { custodian.follow(1) }
        assertEquals(asked + MobileCredentialCustodian.MAX_COMMIT_ATTEMPTS, signer.summaries.size)
        assertEquals(1, storage.keystore().behind)

        // It holds still: the scope goes, and the other manager's change stays.
        assertEquals(listOf(project), custodian.finish())
        assertEquals("four", station.hostValue("OTHER"))
        assertEquals(listOf("OTHER"), custodian.names().entries.map { it.reference })
    }

    @Test fun aPairedHostsCertificateGoesUpBeforeItsKeys() = run {
        core.hostIds = listOf("dev-1", "dev-2")
        val station = CredentialMemoryStation(core)
        val storage = CredentialMemoryStorage()
        val one = CredListView(listOf("dev-1"), emptyList())
        views(one)
        val kept = mapOf("dev-2" to CredentialStandIn.certificate(ByteArray(32) { 0x42 }))
        val custodian = custodian(station, storage, kept = kept, name = { "Genie".takeIf { _ -> it == "dev-2" } }, view = { core.view() })
        custodian.uploadCertificate("dev-1", CredentialStandIn.certificate())
        custodian.save("TOKEN", "global")

        // dev-2 is paired, and its certificate doesn't go up: that is a missed change, not a silent success.
        views(CredListView(listOf("dev-1", "dev-2"), emptyList()))
        station.beforeDevice = { throw MobileCredentialStationFailure(MobileCredentialStationFailure.UNAVAILABLE) }
        stationFailure(MobileCredentialStationFailure.UNAVAILABLE) { custodian.follow(1) }
        assertEquals(1, storage.keystore().behind)
        assertTrue(station.grants.none { it.grant.deviceId == "dev-2" })

        station.beforeDevice = null
        assertEquals(emptyList<CredScope>(), custodian.finish())
        assertEquals("global", station.hostValue("TOKEN", device = "dev-2"))
        assertNull(storage.keystore().behind)
    }

    @Test fun theOwnersSummaryNamesProjectsAndHosts() = run {
        val station = certified()
        val signer = CredentialTestSigner()
        val names = mapOf(projectId to "Astation", "dev-1" to "Truck")
        val custodian = custodian(station, signer = signer, name = names::get, view = { projectView })
        custodian.save("PROJECT_KEY", "project", project)
        assertEquals("Save PROJECT_KEY in project Astation. Update the list of names. " +
            "Grants Truck: the credential index, project Astation, Global.", signer.summaries.last().text)
        custodian.save("HOST_KEY", "host", host)
        assertEquals("Save HOST_KEY in host Truck.", signer.summaries.last().title)
        val label = "github.com/Agora-Build/Dialf"
        assertEquals("a repo as Git spells it", label, MobileCredentialScope.plainName(repo, mapOf(dialf to label)::get))
        // One with no known name stays as it is.
        assertEquals(listOf("Global", "host dev-2", "project other", dialf), listOf(global, MobileCredentialScope.host("dev-2"),
            MobileCredentialScope.project("other"), repo).map { MobileCredentialScope.plainName(it, names::get) })
    }

    @Test fun anEntryTheCredentialsCannotFollowIsRefused() = run {
        val station = certified()
        val held = CredentialMemoryStorage()
        custodian(station, held).save("TOKEN", "one")
        val directory = station.directory
        views(CredListView(listOf("dev-1"), emptyList()), CredListView(emptyList(), emptyList()))

        // This phone's keys are lost, and nobody can hand them over.
        assertEquals("mgr-1", failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { custodian(station).follow(1) }.signer)
        // Another manager can.
        core.members["mgr-2"] = CredentialStandIn.member("mgr-2")
        failure(MobileCredentialFailure.WAITING_FOR_KEYS) { custodian(station).follow(1) }

        // Who holds which key can't be told: no key is made on a guess.
        val unread = custodian(station, held, view = { throw MobileProjectReposFailure("unavailable") })
        assertEquals("unavailable", assertThrows(MobileProjectReposFailure::class.java) { runBlocking { unread.follow(1) } }.reason)
        assertEquals(1, station.commitBodies.size)
        assertSame(directory, station.directory)
        assertEquals(1, held.keystore().behind)
        // A page that only shows names and rows doesn't ask.
        assertEquals(listOf(listOf("TOKEN")), references(unread.overview(holders = false)))

        // Nothing is asked of the list while the account has no credentials, and nothing is owed.
        val none = CredentialMemoryStorage()
        val empty = custodian(CredentialMemoryStation(core), none, view = { throw AssertionError("asked") })
        empty.follow(1)
        assertNull(none.keystore().behind)
    }

    // Scopes

    @Test fun aRepoScopeComesOnlyFromTheRepoKeyRule() {
        core.repoKeys["https://github.com/Agora-Build/dialf.git"] = dialf
        core.repoKeys["https://$dialf"] = dialf
        assertEquals(repo, MobileCredentialScope.ofRemote(" https://github.com/Agora-Build/dialf.git ", core))
        // A label is read as its remote.
        assertEquals(repo, MobileCredentialScope.ofRemote(dialf, core))
        fun refused(remote: String) = assertThrows(remote, MobileCredentialFailure::class.java) { MobileCredentialScope.ofRemote(remote, core) }.reason
        assertEquals(MobileCredentialFailure.LOCAL_PROJECT, refused("local:scratch"))
        assertEquals(MobileCredentialFailure.LOCAL_PROJECT, refused(" Local:scratch"))
        assertEquals(MobileCredentialFailure.INVALID_PROJECT, refused("not a remote"))
        // A remote whose key would keep a user name or token gives no key to write in the list of names.
        for (remote in listOf("user:TOKEN@github.com/org/repo.git", "https://github.com/org/repo.git?token=TOKEN")) {
            assertEquals(remote, MobileCredentialFailure.INVALID_PROJECT, refused(remote))
        }
        // A key the core takes for no scope.
        core.refusedRepo = dialf
        assertEquals(MobileCredentialFailure.INVALID_PROJECT, refused(dialf))

        for (stored in listOf("global", "host", "project", "repo")) {
            assertEquals(stored, MobileCredentialScope.kindName(checkNotNull(MobileCredentialScope.of(stored, "x"))))
        }
        assertNull(MobileCredentialScope.of("account", null))
        assertEquals(listOf("Global", "host dev-1", "project $projectId", dialf), listOf(global, host, project, repo).map { MobileCredentialScope.plainName(it) { null } })
    }

    @Test fun aListLosesTheDeletedScopesAndWhatOnlyTheyHeld() {
        val station = CredentialMemoryStation(core)
        val list = CredNamesList(listOf(CredListEntry("TOKEN", null, "", listOf(global)), CredListEntry("PROJECT_KEY", null, "", listOf(project)),
            CredListEntry("Agora:Astation dev", null, "", listOf(project)), CredListEntry(openRouter, "OpenRouter", "Models", listOf(global, project)),
            CredListEntry("Ticked:whole", null, "", emptyList())),
            listOf(CredListDefault("Agora", "agora:astation dev", null), CredListDefault("OpenRouter", openRouter, projectId),
                CredListDefault("OpenRouter", openRouter, null)))
        val without = custodian(station).removing(listOf(project), list)
        assertEquals("a value left with no place goes, a connection stays with none",
            listOf(CredListEntry("TOKEN", null, "", listOf(global)), CredListEntry("Agora:Astation dev", null, "", emptyList()),
                CredListEntry(openRouter, "OpenRouter", "Models", listOf(global)), CredListEntry("Ticked:whole", null, "", emptyList())),
            without.entries)
        assertEquals(listOf(CredListDefault("Agora", "agora:astation dev", null), CredListDefault("OpenRouter", openRouter, null)),
            without.defaults)
        assertEquals(list, custodian(station).removing(listOf(repo), list))
    }
}
