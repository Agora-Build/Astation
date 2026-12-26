package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredField
import uniffi.atem_client_ffi.CredListDefault
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredListView
import uniffi.atem_client_ffi.CredLiveProject
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.CredRequest
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.DefaultScope
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.HostDefault
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NoHandle

private val genesis = "12".repeat(32)
/** The stand-in never reads the list: it is only handed through. */
private val log = MembershipLog(NoHandle)
private val now = HostClock(1_800_000_060_000uL, 1000uL, "boot-1")
private const val dialf = "github.com/agora-build/dialf"
private const val projectId = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
private val global = MobileCredentialScope.global
private val project = MobileCredentialScope.project(projectId)
private val repo = MobileCredentialScope.repo(dialf)
private val host = MobileCredentialScope.host("dev-1")

/** acct-1: mgr-1 manages it, and dev-1 is its host, in the project, which holds the repo. */
private class Account {
    val core = CredentialStandIn("acct-1")
    val station = CredentialMemoryStation(core)
    val signer = CredentialTestSigner()
    val custodian = client()
    val store get() = MobileCredentialStore(custodian, core)

    init {
        core.entries += CredentialStandIn.Entry(CredListView(listOf("dev-1"), listOf(CredLiveProject(projectId, listOf("dev-1"), listOf(dialf)))))
        runBlocking { custodian.uploadCertificate("dev-1", CredentialStandIn.certificate()) }
    }

    /** The list's next entry, signed on this phone, whose change of the credentials the owner declines. */
    suspend fun miss(vararg projects: CredLiveProject) {
        core.entries += CredentialStandIn.Entry(CredListView(listOf("dev-1"), projects.toList()))
        signer.cancel = true
        assertThrows(MobileCredentialFailure::class.java) { runBlocking { custodian.follow(core.entries.size - 1) } }
        signer.cancel = false
    }

    /** The device's client for the account, with a keystore of its own: a second one is another setup of the device. */
    fun client() = MobileCredentialCustodian("acct-1", genesis, "mgr-1", signer.keyId, station, CredentialMemoryStorage(), { log },
        signer, { now }, core, { core.view() })

    /** How many commits the Station was sent. */
    val commits get() = station.commitBodies.size

    /** How many times the owner was asked to confirm. */
    val asked get() = signer.summaries.size

    suspend fun names() = custodian.names()

    /** The rows the Station holds in a scope, by reference and version. Null when it has no such scope. */
    suspend fun rows(scope: CredScope): List<String>? =
        custodian.overview().scopes.firstOrNull { it.scope == scope }?.rows?.map { "${it.reference} v${it.version}" }

    /** What `atem cred get` reads on dev-1. Null when the Station has no such row. */
    fun hostRead(scope: CredScope, reference: String): CredContent? = try {
        station.hostRead(scope, reference)
    } catch (failure: CredentialHostReadFailure) {
        if (failure.code != "not_found") throw failure
        null
    }
}

private fun namedValue(value: String) = CredContent.Value(value, emptyList())

private fun entry(reference: String, scopes: List<CredScope>, service: String? = null, description: String = "") =
    CredListEntry(reference, service, description, scopes)

private fun place(scope: CredScope) = checkNotNull(MobileConnectionPlace.of(scope))

/**
 * The Credentials page's store on the JVM, as native-remote's RemoteCredentialStoreTests: the real custodian writes to
 * an in-memory Station, and [CredentialStandIn] stands in for the core, which needs a device.
 */
class MobileCredentialStoreTest {
    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    private fun item(name: String, scope: CredScope, description: String = "", service: String? = null, isDefault: Boolean = false) =
        MobileScopedItem(kind = MobileScopedItem.Kind.CREDENTIAL, name = name, description = description, scope = place(scope),
            service = service, isDefault = isDefault)

    private fun add(item: MobileScopedItem, value: String?) = MobileScopedChange(MobileScopedChange.Op.ADD, item, value = value)
    private fun changeValue(item: MobileScopedItem, value: String?) = MobileScopedChange(MobileScopedChange.Op.CHANGE_VALUE, item, value = value)
    private fun move(item: MobileScopedItem, to: CredScope) = MobileScopedChange(MobileScopedChange.Op.MOVE, item, place(to))
    private fun copy(item: MobileScopedItem, to: CredScope) = MobileScopedChange(MobileScopedChange.Op.COPY, item, place(to))
    private fun makeDefault(item: MobileScopedItem) = MobileScopedChange(MobileScopedChange.Op.MAKE_DEFAULT, item)
    private fun delete(item: MobileScopedItem) = MobileScopedChange(MobileScopedChange.Op.DELETE, item)

    private suspend fun credentials(store: MobileCredentialStore) = store.items { "at ${it / 1000}" }

    private fun failure(reason: String, block: suspend () -> Unit): MobileCredentialFailure {
        val failure = assertThrows(MobileCredentialFailure::class.java) { run(block) }
        assertEquals(reason, failure.reason)
        return failure
    }

    @Test fun anAddedValueIsOnTheStationAndReadBack() = run {
        val account = Account()
        val store = account.store
        assertEquals(emptyList<MobileScopedItem>(), credentials(store))

        store.save(add(item("NPM_TOKEN", project, description = "Publishes the npm packages"), "npm-1"))
        assertEquals("the row and the list of names in one commit", 1, account.commits)
        assertEquals("one confirmation", 1, account.asked)
        assertEquals(CredNamesList(listOf(entry("NPM_TOKEN", listOf(project), description = "Publishes the npm packages")), emptyList()),
            account.names())

        assertEquals(listOf(MobileScopedItem("project $projectId npm_token", MobileScopedItem.Kind.CREDENTIAL, "NPM_TOKEN",
            "Publishes the npm packages", "Version 1 · never fetched", place(project))), credentials(store))

        assertEquals(namedValue("npm-1"), account.hostRead(project, "NPM_TOKEN"))
        assertNull("it is in one scope", account.hostRead(global, "NPM_TOKEN"))
        assertEquals(listOf("Version 1 · last used by dev-1 at 1800000000"), credentials(store).map { it.detail })
    }

    @Test fun theFirstKeyOfAServiceIsAddedAsItsDefault() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("FISH_AUDIO_API_KEY", global, service = "Fish Audio", isDefault = true), "fa-1"))
        store.save(add(item("FISH_AUDIO_DEMO_KEY", host, description = "Customer demos", service = "Fish Audio"), "fa-2"))
        val names = account.names()
        assertEquals(listOf(entry("FISH_AUDIO_API_KEY", listOf(global), service = "Fish Audio"),
            entry("FISH_AUDIO_DEMO_KEY", listOf(host), service = "Fish Audio", description = "Customer demos")), names.entries)
        assertEquals(listOf(CredListDefault("Fish Audio", "FISH_AUDIO_API_KEY", null)), names.defaults)
        val read = credentials(store)
        assertEquals(listOf("Fish Audio", "Fish Audio"), read.map { it.service })
        assertEquals(listOf(true, false), read.map { it.isDefault })
        assertEquals(listOf(place(global), place(host)), read.map { it.scope })
        assertEquals(listOf("global  fish_audio_api_key", "host dev-1 fish_audio_demo_key"), read.map { it.id })
        assertEquals(namedValue("fa-2"), account.hostRead(host, "FISH_AUDIO_DEMO_KEY"))
    }

    @Test fun aDefaultSetMeanwhileIsNotReplacedByAnAddedKey() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("FISH_AUDIO_API_KEY", global, service = "Fish Audio", isDefault = true), "fa-1"))
        // The page's list was older, so it took this one for the service's first.
        store.save(add(item("FISH_AUDIO_DEMO_KEY", host, service = "fish audio", isDefault = true), "fa-2"))
        assertEquals(listOf(CredListDefault("Fish Audio", "FISH_AUDIO_API_KEY", null)), account.names().defaults)
        assertEquals(namedValue("fa-2"), account.hostRead(host, "FISH_AUDIO_DEMO_KEY"))
    }

    @Test fun aSaveFirstMakesUpForWhatTheCredentialsMissed() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("NPM_TOKEN", project), "npm-1"))
        assertEquals(setOf("items"), store.read { "" }.keys)

        // dev-1 leaves the project, and the credentials don't follow.
        account.miss(CredLiveProject(projectId, emptyList(), listOf(dialf)))
        assertEquals(true, store.read { "" }["unfinished"])
        assertEquals("the host still reads", namedValue("npm-1"), account.hostRead(project, "NPM_TOKEN"))

        // When that can't be made up for, the save fails with it and nothing is saved.
        account.signer.cancel = true
        assertThrows(MobileCredentialFailure::class.java) { runBlocking { store.save(changeValue(item("NPM_TOKEN", project), "npm-2")) } }
        account.signer.cancel = false
        assertEquals(namedValue("npm-1"), account.custodian.content(project, "NPM_TOKEN"))

        store.save(changeValue(item("NPM_TOKEN", project), "npm-2"))
        assertEquals(namedValue("npm-2"), account.custodian.content(project, "NPM_TOKEN"))
        assertEquals("sealed under a key the host that left never gets", "no_scope_grant",
            assertThrows(CredentialHostReadFailure::class.java) { account.hostRead(project, "NPM_TOKEN") }.code)
        assertEquals(setOf("items"), store.read { "" }.keys)
    }

    @Test fun changeValueReplacesTheValueWhereTheCredentialIs() = run {
        val account = Account()
        val store = account.store
        val token = item("NPM_TOKEN", project, description = "Publishes the npm packages")
        store.save(add(token, "npm-1"))
        val names = account.names()

        store.save(changeValue(token, "npm-2\nsecond line"))
        assertEquals(2, account.commits)
        assertEquals("a new value is confirmed", 2, account.asked)
        assertEquals(namedValue("npm-2\nsecond line"), account.hostRead(project, "NPM_TOKEN"))
        assertEquals("its scope, description, service and default stay", names, account.names())
        assertEquals(listOf("Version 2 · last used by dev-1 at 1800000000"), credentials(store).map { it.detail })

        // No value, or a credential that isn't there, writes nothing.
        failure(MobileCredentialFailure.INVALID_VALUE) { store.save(changeValue(token, null)) }
        failure(MobileCredentialFailure.NOT_FOUND) { store.save(changeValue(item("NPM_TOKEN", global), "npm-3")) }
        failure(MobileCredentialFailure.NOT_FOUND) { store.save(changeValue(item("OTHER", project), "npm-3")) }
        assertEquals(2, account.commits)
        assertEquals(namedValue("npm-2\nsecond line"), account.hostRead(project, "NPM_TOKEN"))
    }

    @Test fun changeScopeLeavesNoRowInTheOldScope() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("NPM_TOKEN", project, description = "Publishes the npm packages"), "npm-1"))
        assertEquals(namedValue("npm-1"), account.hostRead(project, "NPM_TOKEN"))
        val added = credentials(store)

        store.save(move(added.first(), repo))
        assertEquals("the new row, the old one's delete and the list in one commit", 2, account.commits)
        assertEquals(2, account.asked)
        assertEquals(namedValue("npm-1"), account.hostRead(repo, "NPM_TOKEN"))
        assertNull(account.hostRead(project, "NPM_TOKEN"))
        assertEquals(emptyList<String>(), account.rows(project))
        assertEquals(listOf("NPM_TOKEN v1"), account.rows(repo))
        assertEquals(listOf(entry("NPM_TOKEN", listOf(repo), description = "Publishes the npm packages")), account.names().entries)
        assertEquals(listOf(place(repo)), credentials(store).map { it.scope })
    }

    @Test fun copyToMakesASeparateCredentialThatIsNoDefault() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("FISH_AUDIO_API_KEY", global, service = "Fish Audio", isDefault = true), "fa-1"))
        store.save(add(item("FISH_AUDIO_DEMO_KEY", project, description = "Customer demos", service = "Fish Audio"), "fa-2"))
        var read = credentials(store)
        val before = account.commits

        store.save(copy(read[1], host))
        assertEquals(before + 1, account.commits)
        assertEquals("it stays where it was", namedValue("fa-2"), account.hostRead(project, "FISH_AUDIO_DEMO_KEY"))
        assertEquals(namedValue("fa-2"), account.hostRead(host, "FISH_AUDIO_DEMO_KEY"))
        var names = account.names()
        assertEquals("its own entry, in its one scope", listOf(
            entry("FISH_AUDIO_DEMO_KEY", listOf(project), service = "Fish Audio", description = "Customer demos"),
            entry("FISH_AUDIO_DEMO_KEY", listOf(host), service = "Fish Audio", description = "Customer demos")), names.entries.takeLast(2))
        assertEquals(listOf(CredListDefault("Fish Audio", "FISH_AUDIO_API_KEY", null)), names.defaults)
        read = credentials(store)
        assertEquals(listOf(true, false, false), read.map { it.isDefault })
        assertEquals(3, read.map { it.id }.toSet().size)

        // Each goes alone.
        store.save(delete(read[1]))
        assertNull(account.hostRead(project, "FISH_AUDIO_DEMO_KEY"))
        assertEquals(namedValue("fa-2"), account.hostRead(host, "FISH_AUDIO_DEMO_KEY"))

        // The list's default names a reference, not a scope: a copy of the default one adds no default, and its name is
        // that default in its own scope too.
        store.save(copy(read[0], project))
        names = account.names()
        assertEquals(listOf(CredListDefault("Fish Audio", "FISH_AUDIO_API_KEY", null)), names.defaults)
        assertEquals(listOf("FISH_AUDIO_API_KEY global true", "FISH_AUDIO_DEMO_KEY host false", "FISH_AUDIO_API_KEY project true"),
            credentials(store).map { "${it.name} ${it.scope.scope} ${it.isDefault}" })
    }

    @Test fun makeDefaultChangesOnlyTheListsDefaults() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("FISH_AUDIO_API_KEY", global, service = "Fish Audio", isDefault = true), "fa-1"))
        store.save(add(item("FISH_AUDIO_DEMO_KEY", project, service = "Fish Audio"), "fa-2"))
        store.save(add(item("OPENAI_API_KEY", global, service = "OpenAI", isDefault = true), "sk-1"))
        val read = credentials(store)
        val entries = account.names().entries
        val rows = account.custodian.overview().scopes
        val commits = account.commits
        val asked = account.asked

        store.save(makeDefault(read[1]))
        assertEquals(commits + 1, account.commits)
        assertEquals(asked + 1, account.asked)
        val names = account.names()
        assertEquals("in place of the other", listOf(CredListDefault("OpenAI", "OPENAI_API_KEY", null),
            CredListDefault("Fish Audio", "FISH_AUDIO_DEMO_KEY", null)), names.defaults)
        assertEquals(entries, names.entries)
        assertEquals("no row has a new version", rows, account.custodian.overview().scopes)
        assertEquals(namedValue("fa-2"), account.hostRead(project, "FISH_AUDIO_DEMO_KEY"))
        assertEquals(listOf(false, true, true), credentials(store).map { it.isDefault })

        // One with no service has no default to be.
        store.save(add(item("NPM_TOKEN", global), "npm-1"))
        failure(MobileCredentialFailure.NOT_FOUND) { store.save(makeDefault(item("NPM_TOKEN", global))) }
    }

    @Test fun deleteRemovesTheRowItsEntryAndItsDefault() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("FISH_AUDIO_API_KEY", project, service = "Fish Audio", isDefault = true), "fa-1"))
        store.save(add(item("NPM_TOKEN", project), "npm-1"))
        assertEquals(namedValue("fa-1"), account.hostRead(project, "FISH_AUDIO_API_KEY"))
        val read = credentials(store)

        store.save(delete(read[0]))
        assertEquals(3, account.commits)
        assertNull(account.hostRead(project, "FISH_AUDIO_API_KEY"))
        assertEquals(namedValue("npm-1"), account.hostRead(project, "NPM_TOKEN"))
        assertEquals(listOf("NPM_TOKEN v1"), account.rows(project))
        assertEquals(CredNamesList(listOf(entry("NPM_TOKEN", listOf(project))), emptyList()), account.names())
        assertEquals(listOf("NPM_TOKEN"), credentials(store).map { it.name })

        // One that is already gone is refused, and nothing is written.
        failure(MobileCredentialFailure.NOT_FOUND) { store.save(delete(item("FISH_AUDIO_API_KEY", project))) }
        assertEquals(3, account.commits)
    }

    @Test fun aDefaultStaysWhileAnotherScopeHasItsName() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("FISH_AUDIO_API_KEY", global, service = "Fish Audio", isDefault = true), "fa-1"))
        var read = credentials(store)
        store.save(copy(read[0], project))
        store.save(delete(read[0]))
        assertEquals(CredNamesList(listOf(entry("FISH_AUDIO_API_KEY", listOf(project), service = "Fish Audio")),
            listOf(CredListDefault("Fish Audio", "FISH_AUDIO_API_KEY", null))), account.names())
        assertNull(account.hostRead(global, "FISH_AUDIO_API_KEY"))
        assertEquals(namedValue("fa-1"), account.hostRead(project, "FISH_AUDIO_API_KEY"))

        read = credentials(store)
        store.save(delete(read[0]))
        assertEquals(CredNamesList(emptyList(), emptyList()), account.names())
    }

    @Test fun aRefusedConfirmationIsCancelledAndWritesNothing() = run {
        val account = Account()
        val store = account.store
        account.signer.cancel = true
        failure(MobileCredentialFailure.CANCELLED) { store.save(add(item("NPM_TOKEN", project), "npm-1")) }
        assertEquals(1, account.asked)
        assertEquals(0, account.commits)

        account.signer.cancel = false
        store.save(add(item("NPM_TOKEN", project), "npm-1"))
        val read = credentials(store)
        account.signer.cancel = true
        for (change in listOf(delete(read[0]), move(read[0], global), copy(read[0], global), changeValue(read[0], "npm-2")))
            failure(MobileCredentialFailure.CANCELLED) { store.save(change) }
        assertEquals(1, account.commits)
        assertEquals(listOf(entry("NPM_TOKEN", listOf(project))), account.names().entries)
        assertEquals(namedValue("npm-1"), account.hostRead(project, "NPM_TOKEN"))
        assertNull(account.hostRead(global, "NPM_TOKEN"))
    }

    @Test fun whatAHostsCredentialsModeRefusesIsNotWritten() = run {
        val account = Account()
        val store = account.store
        fun refused(change: MobileScopedChange): String? = try {
            run { store.save(change) }
            null
        } catch (error: Exception) { MobileCredentialStore.failure(error, saving = true).second }
        assertEquals("ANTHROPIC_BASE_URL must be an https:// URL with a DNS host name, and no user info, query or fragment.",
            refused(add(item("ANTHROPIC_BASE_URL", global), "http://api.example.com")))
        assertEquals("ANTHROPIC_API_KEY must be 1 to 4,096 bytes of visible ASCII.", refused(add(item("ANTHROPIC_API_KEY", global), "sk ant")))
        assertEquals(0, account.commits)
        assertEquals("refused before the owner is asked", 0, account.asked)

        store.save(add(item("ANTHROPIC_BASE_URL", global), "https://api.example.com"))
        store.save(add(item("ANTHROPIC_API_KEY", global), "sk-ant-1"))
        val both = "This scope already holds ANTHROPIC_API_KEY. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN."
        assertEquals(both, refused(add(item("ANTHROPIC_AUTH_TOKEN", global), "token")))
        store.save(add(item("ANTHROPIC_AUTH_TOKEN", project), "token"))
        assertEquals("another scope may hold it", namedValue("token"), account.hostRead(project, "ANTHROPIC_AUTH_TOKEN"))

        // A move and a copy write the value in another scope, which holds one of the two as well.
        val token = credentials(store).first { it.name == "ANTHROPIC_AUTH_TOKEN" }
        val commits = account.commits
        val asked = account.asked
        assertEquals(both, refused(move(token, global)))
        assertEquals(both, refused(copy(token, global)))
        assertEquals(commits, account.commits)
        assertEquals(asked, account.asked)
        assertNull(account.hostRead(global, "ANTHROPIC_AUTH_TOKEN"))
        store.save(move(token, host))
        assertEquals(namedValue("token"), account.hostRead(host, "ANTHROPIC_AUTH_TOKEN"))
    }

    /** Which names the launch mode's check covers, and its two-keys rule; what a URL or a key must be is the core's. */
    @Test fun theLaunchModesCheckIsOneForASheetAndTheStore() {
        val store = Account().store
        fun refusal(name: String, value: String, holds: String? = null) =
            store.refusal(name, value) { it == holds }?.let { it.reason to it.detail }
        val invalidUrl = MobileCredentialFailure.INVALID_URL to ""
        assertEquals(invalidUrl, refusal("ANTHROPIC_BASE_URL", "ftp://api.example.com"))
        assertEquals(invalidUrl, refusal("ANTHROPIC_BASE_URL", "https://user@api.example.com"))
        assertNull(refusal("ANTHROPIC_BASE_URL", "https://api.example.com"))
        assertNull("only the names that the launch mode reads", refusal("OPENAI_BASE_URL", "http://localhost:8080/v1"))
        assertEquals(MobileCredentialFailure.REFUSED to "ANTHROPIC_API_KEY must be 1 to 4,096 bytes of visible ASCII.",
            refusal("ANTHROPIC_API_KEY", ""))
        assertEquals(MobileCredentialFailure.REFUSED to "ANTHROPIC_AUTH_TOKEN must be 1 to 4,096 bytes of visible ASCII.",
            refusal("ANTHROPIC_AUTH_TOKEN", "a".repeat(4097)))
        assertNull(refusal("ANTHROPIC_AUTH_TOKEN", "a".repeat(4096)))
        assertEquals(MobileCredentialFailure.REFUSED to
            "This scope already holds ANTHROPIC_AUTH_TOKEN. Keep one of ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN.",
            refusal("ANTHROPIC_API_KEY", "sk-ant", holds = "ANTHROPIC_AUTH_TOKEN"))
        assertNull(refusal("ANTHROPIC_API_KEY", "sk-ant", holds = "ANTHROPIC_API_KEY"))
        assertNull("any other value is saved as typed", refusal("NPM_TOKEN", "two words", holds = "ANTHROPIC_API_KEY"))
    }

    @Test fun credentialsAnotherSetupWroteCantBeRead() = run {
        val account = Account()
        account.store.save(add(item("NPM_TOKEN", global), "npm-1"))
        // The same manager with none of the keys.
        val other = MobileCredentialStore(account.client(), account.core)
        failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { credentials(other) }
        failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { other.read(MobileAccountConnection.agora(emptyList())) }
        failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { other.save(add(item("GH_TOKEN", global), "gh-1")) }
        assertEquals(1, account.commits)
    }

    @Test fun credentialsWhoseKeysAnotherManagerCanHandOverAreWaitedFor() = run {
        val account = Account()
        account.store.save(add(item("NPM_TOKEN", global), "npm-1"))
        account.core.members["mgr-2"] = CredentialStandIn.member("mgr-2")
        // This manager with none of the keys, while another current manager could hand them over: no takeover.
        val other = MobileCredentialStore(account.client(), account.core)
        assertEquals("mgr-1", failure(MobileCredentialFailure.WAITING_FOR_KEYS) { credentials(other) }.signer)
        failure(MobileCredentialFailure.WAITING_FOR_KEYS) { other.read(MobileAccountConnection.agora(emptyList())) }
        failure(MobileCredentialFailure.WAITING_FOR_KEYS) { other.save(add(item("GH_TOKEN", global), "gh-1")) }
        assertEquals(1, account.commits)
    }

    @Test fun aPlaceThatNamesNoScopeIsRefused() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("NPM_TOKEN", global), "npm-1"))
        val saved = credentials(store)[0]
        val stray = saved.copy(scope = MobileConnectionPlace("team", "t1"))
        for (change in listOf(MobileScopedChange(MobileScopedChange.Op.MOVE, saved), MobileScopedChange(MobileScopedChange.Op.COPY, saved),
            MobileScopedChange(MobileScopedChange.Op.MOVE, saved, stray.scope), add(stray, "npm-2"), delete(stray)))
            failure(MobileCredentialFailure.NO_SCOPE) { store.save(change) }
        assertEquals(1, account.commits)
        assertEquals(1, account.asked)
    }

    /** The page writes and reads these (`toJson` and `fromJson` in `mobile/lib/src/scoped_item.dart`). */
    @Test fun theValuesAreThePagesJSON() {
        val token = MobileScopedItem("global  npm_token", MobileScopedItem.Kind.CREDENTIAL, "NPM_TOKEN", "Publishes",
            "Version 1 · never fetched", place(global))
        val json = mapOf("id" to "global  npm_token", "kind" to "credential", "name" to "NPM_TOKEN", "description" to "Publishes",
            "detail" to "Version 1 · never fetched", "scope" to mapOf("scope" to "global"), "service" to null, "isDefault" to false)
        assertEquals(MobileScopedChange(MobileScopedChange.Op.MOVE, token, MobileConnectionPlace("project", "p1")),
            MobileScopedChange.parse(mapOf("op" to "move", "item" to json, "to" to mapOf("scope" to "project", "id" to "p1"))))
        assertEquals(add(item("FISH_AUDIO_API_KEY", host, service = "Fish Audio", isDefault = true), "fa-1"),
            MobileScopedChange.parse(mapOf("op" to "add", "value" to "fa-1", "item" to mapOf("id" to "", "kind" to "credential",
                "name" to "FISH_AUDIO_API_KEY", "description" to "", "detail" to "", "scope" to mapOf("scope" to "host", "id" to "dev-1"),
                "service" to "Fish Audio", "isDefault" to true))))
        assertEquals(listOf("add", "changeValue", "move", "copy", "makeDefault", "delete"), MobileScopedChange.Op.entries.map { it.wire })
        for (op in MobileScopedChange.Op.entries)
            assertEquals(op, MobileScopedChange.parse(mapOf("op" to op.wire, "item" to json, "to" to null, "value" to null))?.op)
        assertEquals(json - "service", token.json())
        assertEquals(mapOf("scope" to "repo", "id" to dialf), place(repo).json())

        // Another shape is no change.
        for (wrong in listOf<Any?>(null, "move", mapOf("op" to "rename", "item" to json), mapOf("op" to "move"),
            mapOf("op" to "add", "item" to json, "value" to 7), mapOf("op" to "move", "item" to json, "to" to mapOf("id" to "p1")),
            mapOf("op" to "add", "item" to json - "isDefault"), mapOf("op" to "add", "item" to json + ("kind" to "secret")),
            mapOf("op" to "add", "item" to json + ("scope" to mapOf("scope" to "host", "id" to 1)))))
            assertNull(MobileScopedChange.parse(wrong))
    }

    @Test fun aChangeIsNeverShownWithItsValue() {
        val change = add(item("NPM_TOKEN", global), "npm-secret-1")
        assertFalse("npm-secret-1" in change.toString())
        assertEquals("MobileScopedChange(add NPM_TOKEN)", change.toString())
    }

    /** The gateway's codes (`GatewayFailure` in `mobile/lib/src/gateway.dart`) and the sentence the page shows. */
    @Test fun aFailureIsTheGatewaysCodeAndASentence() {
        fun failure(error: Throwable, saving: Boolean = true) = MobileCredentialStore.failure(error, saving)
        val shown = MobileCredentialStore.UNAVAILABLE
        assertEquals(shown to "Authentication was cancelled. Nothing was changed.",
            failure(MobileCredentialFailure(MobileCredentialFailure.CANCELLED)))
        assertEquals(shown to "This device is waiting for the credential keys from another manager of this account. Nothing was changed.",
            failure(MobileCredentialFailure(MobileCredentialFailure.WAITING_FOR_KEYS, signer = "mgr-1"), saving = false))
        assertEquals(shown to "Another manager, or an earlier setup of this phone, wrote this account's credentials. " +
            "This phone doesn't hold their keys.", failure(MobileCredentialFailure(MobileCredentialFailure.TAKEOVER_REQUIRED)))
        assertEquals(shown to "This phone can't sign Atem credentials: this device isn't a current manager of the account",
            failure(MobileCredentialFailure(MobileCredentialFailure.NOT_MANAGER, "this device isn't a current manager of the account")))
        assertEquals(shown to "The Station holds no credentials, but this phone already saw directory 7. The Station may be " +
            "withholding them; nothing was changed.", failure(MobileCredentialFailure(MobileCredentialFailure.WITHHELD, floor = 7uL)))
        assertEquals(shown to "Enter a value of 1 to 65,536 bytes with no NUL character.",
            failure(MobileCredentialFailure(MobileCredentialFailure.INVALID_VALUE)))
        assertEquals(shown to "The Station refused this change.", failure(MobileCredentialFailure(MobileCredentialFailure.REFUSED,
            "The Station refused this change.")))
        assertEquals(shown to "The Station's credentials store is unavailable. Retry later.",
            failure(MobileCredentialStationFailure(MobileCredentialStationFailure.UNAVAILABLE)))
        assertEquals(shown to "Sign in to Agora.Build again.",
            failure(MobileCredentialStationFailure(MobileCredentialStationFailure.UNAUTHORIZED)))
        assertEquals(shown to "The Station refused the request (500: down).",
            failure(MobileCredentialStationFailure(MobileCredentialStationFailure.REFUSED, 500, "down")))

        // What the change was based on is gone or moved: nothing was written.
        val stale = MobileCredentialStore.STALE
        assertEquals(stale to "This changed on another device. Check it and try again.", failure(MobileCredentialStaleRevision()))
        assertEquals(stale to "That credential no longer exists. Refresh and try again.",
            failure(MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)))
        assertEquals(stale to "That scope no longer exists. Refresh and try again.", failure(MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)))
        assertEquals(stale to "The Station's credentials kept changing while saving. Refresh and try again.",
            failure(MobileCredentialFailure(MobileCredentialFailure.STATION_KEPT_CHANGING)))
        assertEquals(stale to "The Station's credentials changed (the directory moved on; read it again).",
            failure(MobileCredentialStationFailure(MobileCredentialStationFailure.CONFLICT, detail = "the directory moved on; read it again")))

        val changed = MobileCredentialStore.CONTEXT_CHANGED to "Open the page again."
        assertEquals(changed, failure(MobileDeviceIdentityFailure("context_changed")))
        assertEquals(changed, failure(CancellationException("stopped")))

        // Anything else says only that it didn't happen.
        assertEquals(shown to "The change wasn’t saved. Try again.", failure(MobileDeviceIdentityFailure("locked")))
        assertEquals(shown to "The list didn’t load.", failure(IllegalStateException("npm-secret-1"), saving = false))
    }
}

private typealias Item = MobileAccountConnection.Item

private fun MobileAccountConnection.update(id: String, change: (Item) -> Item) =
    copy(items = items.map { if (it.id == id) change(it) else it })

/** What a page makes of a connection for hosts to read: an entry for each item Atem sees, and the defaults. */
private fun MobileCredentialStore.names(connection: MobileAccountConnection): MobileConnectionNames {
    val entries = mutableListOf<MobileConnectionNames.Entry>()
    val defaults = mutableListOf<MobileConnectionNames.Default>()
    for (item in shown(connection)) {
        val ref = reference(connection.service, item.name) ?: continue
        entries += MobileConnectionNames.Entry(ref, item.description, item.places)
        if (item.isDefault) defaults += MobileConnectionNames.Default(connection.service, ref, null)
        item.defaultIn.mapTo(defaults) { MobileConnectionNames.Default(connection.service, ref, it) }
    }
    return MobileConnectionNames(entries, defaults)
}

private fun agoraContent(appId: String, certificate: String, sessions: List<String> = emptyList()): CredContent =
    CredContent.Connection(listOf(CredField("app_id", appId)),
        if (certificate.isEmpty()) emptyList() else listOf(CredField("certificate", certificate)), sessions)

/** The Connections page's half of the store, as native-remote's RemoteCredentialStoreConnectionTests. */
class MobileCredentialStoreConnectionTest {
    private val dev = Item("0123456789abcdef0123456789abcdef", "Astation dev")
    /** An Agora project with no certificate. */
    private val playground = Item("fedcba9876543210fedcba9876543210", "Playground")
    private val inProject = place(project)
    private val onHost = place(host)
    private val everywhere = place(global)
    private val devRef = "Agora:Astation dev"
    private val playgroundRef = "Agora:Playground"

    private val account = Account()
    private val store = account.store
    /** What the store read last, as a page keeps it. */
    private var saved: MobileAccountConnection? = null
    private var revision: String? = null
    /** The projects whose certificate was fetched. */
    private val fetched = mutableListOf<String>()
    /** A project's key once Agora Console gives another than its first. */
    private val changed = mutableMapOf<String, MobileAgoraKey>()

    /** Agora Console's connection as the service gives it now: every Agora project. */
    private val agora = MobileAccountConnection("agora", "Agora Console", "Agora", items = listOf(dev, playground))

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    private fun failure(reason: String, block: suspend () -> Unit): MobileCredentialFailure {
        val failure = assertThrows(MobileCredentialFailure::class.java) { run(block) }
        assertEquals(reason, failure.reason)
        return failure
    }

    private fun agoraKey(id: String) = changed[id] ?: MobileAgoraKey(id, if (id == dev.id) "00112233445566778899aabbccddeeff" else "")

    private fun certificate(id: String, certificate: String) = MobileAgoraKey(id, certificate)

    private fun key(item: Item, sessions: List<String> = emptyList()) =
        agoraKey(item.id).let { agoraContent(it.appId, it.certificate, sessions) }

    private suspend fun refresh() {
        val read = store.read(agora)
        saved = read.first
        revision = read.second
    }

    /**
     * A change as a Connections page saves it: the whole connection and what hosts read of it, based on its last read.
     * Then it reads again.
     */
    private suspend fun save(change: (MobileAccountConnection) -> MobileAccountConnection) {
        val next = change(saved ?: agora)
        store.save(listOf(next), store.names(next), revision) { id ->
            fetched += id
            agoraKey(id)
        }
        refresh()
    }

    private suspend fun add(name: String, value: String, service: String? = null, isDefault: Boolean = false) =
        store.save(MobileScopedChange(MobileScopedChange.Op.ADD, MobileScopedItem(kind = MobileScopedItem.Kind.CREDENTIAL, name = name,
            scope = everywhere, service = service, isDefault = isDefault), value = value))

    /** The keys brought up to date, as an app does by itself. Agora Console can't give the [failing] projects' now. */
    private suspend fun update(connection: MobileAccountConnection = agora, failing: Set<String> = emptySet()): Int =
        store.update(listOf(connection)) { id ->
            fetched += id
            if (id in failing) throw java.io.IOException("offline")
            agoraKey(id)
        }

    @Test fun anItemTickedInTwoPlacesHasTwoRowsWithOneContent() = run {
        save { it.copy(only = setOf(dev.id)).update(dev.id) { item -> item.copy(places = listOf(inProject, onHost)) } }
        assertEquals("both rows and the list of names in one commit", 1, account.commits)
        assertEquals("one confirmation", 1, account.asked)
        assertEquals("its certificate is fetched once", listOf(dev.id), fetched)
        assertEquals(key(dev), account.hostRead(project, devRef))
        assertEquals(key(dev), account.hostRead(host, devRef))
        assertNull(account.hostRead(global, devRef))
        assertEquals(CredNamesList(listOf(entry(devRef, listOf(project, host))), emptyList()), account.names())

        assertEquals(setOf(dev.id), saved?.only)
        assertEquals(listOf(listOf(inProject, onHost), emptyList()), saved?.items?.map { it.places })
        assertEquals(listOf(devRef, playgroundRef), saved?.items?.map { it.ref })
        assertEquals("1", revision)
    }

    @Test fun untickingOnePlaceDeletesThatRowOnly() = run {
        save { it.copy(only = setOf(dev.id)).update(dev.id) { item -> item.copy(places = listOf(inProject, onHost)) } }
        assertEquals(key(dev), account.hostRead(host, devRef))

        save { it.update(dev.id) { item -> item.copy(places = listOf(inProject)) } }
        assertEquals(2, account.commits)
        assertNull(account.hostRead(host, devRef))
        assertEquals(key(dev), account.hostRead(project, devRef))
        assertEquals(emptyList<String>(), account.rows(host))
        assertEquals("the row that stays isn't written again", listOf("$devRef v1"), account.rows(project))
        assertEquals("taking access away fetches no certificate", listOf(dev.id), fetched)
        assertEquals(listOf(entry(devRef, listOf(project))), account.names().entries)
    }

    @Test fun anItemThatGainsAPlaceIsWrittenInAllOfThem() = run {
        save { it.copy(only = setOf(dev.id)).update(dev.id) { item -> item.copy(places = listOf(inProject)) } }
        save { it.update(dev.id) { item -> item.copy(places = listOf(inProject, everywhere)) } }
        assertEquals(key(dev), account.hostRead(global, devRef))
        assertEquals(key(dev), account.hostRead(project, devRef))
        assertEquals(listOf("$devRef v2"), account.rows(project))
        assertEquals(listOf("$devRef v1"), account.rows(global))
        assertEquals(listOf(dev.id, dev.id), fetched)
    }

    @Test fun anItemTickedWithNoPlaceHasAnEntryAndNoRow() = run {
        save { it.copy(only = setOf(dev.id, playground.id)).update(playground.id) { item -> item.copy(description = "Demos and experiments") } }
        assertEquals(1, account.commits)
        assertEquals("no certificate is fetched until it has access", emptyList<String>(), fetched)
        assertEquals(listOf(entry(devRef, emptyList()), entry(playgroundRef, emptyList(), description = "Demos and experiments")),
            account.names().entries)
        assertEquals("global holds only the list", listOf(emptyList<MobileCredentialOverview.Row>()),
            account.custodian.overview().scopes.map { it.rows })
        assertEquals(setOf(dev.id, playground.id), saved?.only)
        assertEquals(listOf("", "Demos and experiments"), saved?.items?.map { it.description })
        assertEquals(listOf(emptyList<MobileConnectionPlace>(), emptyList()), saved?.items?.map { it.places })
    }

    @Test fun aProjectWithNoCertificateHasNoSecret() = run {
        save { it.copy(only = setOf(playground.id)).update(playground.id) { item -> item.copy(places = listOf(everywhere)) } }
        assertEquals(CredContent.Connection(listOf(CredField("app_id", "fedcba9876543210fedcba9876543210")), emptyList(), emptyList()),
            account.hostRead(global, playgroundRef))
    }

    @Test fun hidingAnItemDeletesItsRowsItsEntryAndItsDefaults() = run {
        save {
            it.copy(only = setOf(dev.id, playground.id))
                .update(dev.id) { item -> item.copy(places = listOf(inProject, onHost), isDefault = true) }
                .update(playground.id) { item -> item.copy(places = listOf(everywhere)) }
        }
        assertEquals(key(dev), account.hostRead(project, devRef))
        assertEquals(listOf(CredListDefault("Agora", devRef, null)), account.names().defaults)

        save { it.copy(only = setOf(playground.id)) }
        assertNull(account.hostRead(project, devRef))
        assertNull(account.hostRead(host, devRef))
        assertEquals(key(playground), account.hostRead(global, playgroundRef))
        assertEquals(CredNamesList(listOf(entry(playgroundRef, listOf(global))), emptyList()), account.names())
        assertEquals(setOf(playground.id), saved?.only)
        assertEquals("nothing is saved for it", Item(dev.id, "Astation dev", devRef), saved?.items?.first())
    }

    @Test fun anItemAtemDoesNotSeeGetsNoKey() = run {
        val next = agora.copy(only = setOf(dev.id)).update(playground.id) { it.copy(places = listOf(everywhere)) }
        val names = store.names(next).let {
            it.copy(entries = it.entries + MobileConnectionNames.Entry(playgroundRef, "", listOf(everywhere)))
        }
        failure(MobileCredentialFailure.NOT_FOUND) { store.save(listOf(next), names, null) { agoraKey(it) } }
        assertEquals(0, account.commits)
        assertEquals(0, account.asked)
    }

    @Test fun theListOfNamesKeepsTheNamedValuesAndTakesTheConnectionsDefaults() = run {
        add("FISH_AUDIO_API_KEY", "fa-1", service = "Fish Audio", isDefault = true)
        add("AGORA_TEST_KEY", "ag-1", service = "agora", isDefault = true)
        refresh()

        save {
            it.copy(only = setOf(dev.id, playground.id)).update(dev.id) { item ->
                item.copy(places = listOf(inProject), description = "Test calls for Astation", defaultIn = listOf(projectId))
            }
        }
        var names = account.names()
        assertEquals(listOf(entry(devRef, listOf(project), description = "Test calls for Astation"), entry(playgroundRef, emptyList()),
            entry("FISH_AUDIO_API_KEY", listOf(global), service = "Fish Audio"), entry("AGORA_TEST_KEY", listOf(global), service = "agora")),
            names.entries)
        assertEquals(listOf(CredListDefault("Agora", devRef, projectId), CredListDefault("Fish Audio", "FISH_AUDIO_API_KEY", null),
            CredListDefault("agora", "AGORA_TEST_KEY", null)), names.defaults)
        assertEquals(namedValue("fa-1"), account.hostRead(global, "FISH_AUDIO_API_KEY"))
        assertEquals(listOf(false, false), saved?.items?.map { it.isDefault })
        assertEquals(listOf(listOf(projectId), emptyList()), saved?.items?.map { it.defaultIn })
        assertEquals("Test calls for Astation", saved?.items?.first()?.description)

        // A service has one default with no project, whether a named value or a connection has it.
        save { it.update(playground.id) { item -> item.copy(isDefault = true) } }
        names = account.names()
        assertEquals(listOf(CredListDefault("Agora", devRef, projectId), CredListDefault("Agora", playgroundRef, null),
            CredListDefault("Fish Audio", "FISH_AUDIO_API_KEY", null)), names.defaults)
        assertEquals(listOf(false, true), saved?.items?.map { it.isDefault })
        assertEquals(listOf(true, false), store.items { "" }.map { it.isDefault })
    }

    @Test fun aReadGivesWhatTheStationHolds() = run {
        refresh()
        assertEquals(MobileAccountConnection("agora", "Agora Console", "Agora", items = listOf(
            Item(dev.id, "Astation dev", devRef), Item(playground.id, "Playground", playgroundRef))), saved)
        assertNull("nothing is saved yet", revision)

        save {
            it.copy(only = setOf(dev.id, playground.id))
                .update(dev.id) { item ->
                    item.copy(places = listOf(inProject, place(repo)), description = "Test calls for Astation", isDefault = true)
                }
                .update(playground.id) { item -> item.copy(defaultIn = listOf(projectId)) }
        }
        // Another page of this device reads the same, whatever it showed before.
        val stale = agora.copy(only = setOf(dev.id, playground.id)).update(playground.id) { it.copy(places = listOf(everywhere)) }
        val read = MobileCredentialStore(account.custodian, account.core).read(stale)
        assertEquals(listOf(
            Item(dev.id, "Astation dev", devRef, "Test calls for Astation", listOf(inProject, place(repo)), isDefault = true),
            Item(playground.id, "Playground", playgroundRef, defaultIn = listOf(projectId))), read.first.items)
        assertEquals(setOf(dev.id, playground.id), read.first.only)
        assertEquals("1", read.second)
        assertEquals(saved, read.first)
    }

    @Test fun onlyAnItemAtemCanReferToReadsAsTicked() = run {
        save { it.copy(only = setOf(dev.id, playground.id)).update(dev.id) { item -> item.copy(places = listOf(everywhere)) } }
        // A project of the same name but for its case, and one whose name can't be part of a reference.
        val now = agora.copy(items = agora.items + Item("twin", "astation DEV") + Item("blank", "  "))
        val read = store.read(now).first
        assertEquals("the first keeps the reference", setOf(dev.id, playground.id), read.only)
        assertEquals(listOf(devRef, playgroundRef, "Agora:astation DEV", null), read.items.map { it.ref })
        assertEquals(listOf(listOf(everywhere), emptyList(), emptyList(), emptyList()), read.items.map { it.places })
    }

    @Test fun aSaveOnAStaleRevisionThrowsAndWritesNothing() = run {
        save { it.copy(only = setOf(dev.id)).update(dev.id) { item -> item.copy(places = listOf(inProject)) } }
        assertEquals("1", revision)
        // The account's credentials change elsewhere.
        add("NPM_TOKEN", "npm-1")
        val names = account.names()
        val asked = account.asked

        assertThrows(MobileCredentialStaleRevision::class.java) {
            run { save { it.update(dev.id) { item -> item.copy(places = listOf(everywhere)) } } }
        }
        assertEquals(2, account.commits)
        assertEquals("the owner isn't asked", asked, account.asked)
        assertEquals(names, account.names())
        assertNull(account.hostRead(global, devRef))
        assertEquals(key(dev), account.hostRead(project, devRef))

        // Read again, the same change goes through.
        refresh()
        assertEquals("2", revision)
        save { it.update(dev.id) { item -> item.copy(places = listOf(everywhere)) } }
        assertEquals(key(dev), account.hostRead(global, devRef))
        assertNull(account.hostRead(project, devRef))
        assertEquals("3", revision)
    }

    @Test fun aSaveDoesNotBringBackAPlaceThatWentWithWhatWasMissed() = run {
        save { it.copy(only = setOf(dev.id)).update(dev.id) { item -> item.copy(places = listOf(inProject), isDefault = true,
            defaultIn = listOf(projectId)) } }
        // The project is removed, the credentials don't follow, and the page still shows the project's place.
        account.miss()
        refresh()
        assertEquals(listOf(inProject), saved?.items?.first()?.places)
        save { it.update(dev.id) { item -> item.copy(places = listOf(inProject, onHost), description = "Test calls") } }

        assertNull(account.rows(project))
        assertEquals(key(dev), account.hostRead(host, devRef))
        assertEquals(listOf(entry(devRef, listOf(host), description = "Test calls")), account.names().entries)
        assertEquals(listOf(CredListDefault("Agora", devRef, null)), account.names().defaults)
        assertEquals(listOf(onHost), saved?.items?.first()?.places)
    }

    @Test fun aRefusedConfirmationIsCancelledAndWritesNothing() = run {
        account.signer.cancel = true
        failure(MobileCredentialFailure.CANCELLED) {
            save { it.copy(only = setOf(dev.id)).update(dev.id) { item -> item.copy(places = listOf(inProject)) } }
        }
        assertEquals(1, account.asked)
        assertEquals(0, account.commits)
        assertNull(saved)
        assertEquals(CredNamesList(emptyList(), emptyList()), account.names())
    }

    // Keeping the keys up to date

    @Test fun aChangedCertificateReachesEveryRowAndTheOwnerIsNotAsked() = run {
        save {
            it.copy(only = setOf(dev.id, playground.id))
                .update(dev.id) { item ->
                    item.copy(places = listOf(inProject, onHost), description = "Test calls for Astation", isDefault = true)
                }
                .update(playground.id) { item -> item.copy(places = listOf(everywhere)) }
        }
        val names = account.names()
        val commits = account.commits
        val asked = account.asked
        fetched.clear()

        // Agora Console has a new certificate for one project, and the other has its first.
        changed[dev.id] = certificate(dev.id, "ffeeddccbbaa99887766554433221100")
        changed[playground.id] = certificate(playground.id, "89abcdef0123456789abcdef01234567")
        assertEquals(2, update())
        assertEquals(listOf(dev.id, playground.id), fetched)
        assertEquals("every changed row in one commit", commits + 1, account.commits)
        assertEquals("the owner isn't asked", asked, account.asked)
        assertEquals("three rows, their three manifests and the directory, each signed as routine", 7, account.signer.routine)
        assertEquals(key(dev), account.hostRead(project, devRef))
        assertEquals(key(dev), account.hostRead(host, devRef))
        assertEquals(key(playground), account.hostRead(global, playgroundRef))
        assertEquals(agoraContent(dev.id, "ffeeddccbbaa99887766554433221100"), account.hostRead(project, devRef))
        assertEquals(listOf("$devRef v2"), account.rows(project))
        assertEquals(listOf("$devRef v2"), account.rows(host))
        assertEquals("who can use them, their descriptions and the defaults stay", names, account.names())

        // A certificate that Agora Console no longer has leaves the hosts as well.
        changed[playground.id] = certificate(playground.id, "")
        assertEquals(1, update())
        assertEquals(asked, account.asked)
        assertEquals(agoraContent(playground.id, ""), account.hostRead(global, playgroundRef))
    }

    @Test fun anUpdateWithNothingChangedMakesNoCommit() = run {
        save { it.copy(only = setOf(dev.id)).update(dev.id) { item -> item.copy(places = listOf(inProject, onHost)) } }
        val commits = account.commits
        val asked = account.asked
        fetched.clear()
        assertEquals(0, update())
        assertEquals("its certificate is fetched once, whatever the number of its rows", listOf(dev.id), fetched)
        assertEquals(commits, account.commits)
        assertEquals(asked, account.asked)
        assertEquals("nothing is signed", 0, account.signer.routine)
        assertEquals(listOf("$devRef v1"), account.rows(project))
        refresh()
        assertEquals("1", revision)
    }

    @Test fun anUpdateWithNothingSavedReadsNoKey() = run {
        assertEquals(0, update())
        assertEquals(emptyList<String>(), fetched)
        assertEquals(0, account.commits)
    }

    @Test fun aFetchThatFailsSkipsOnlyItsProject() = run {
        save {
            it.copy(only = setOf(dev.id, playground.id))
                .update(dev.id) { item -> item.copy(places = listOf(inProject)) }
                .update(playground.id) { item -> item.copy(places = listOf(everywhere)) }
        }
        val first = key(dev)
        val commits = account.commits
        val asked = account.asked
        changed[dev.id] = certificate(dev.id, "ffeeddccbbaa99887766554433221100")
        changed[playground.id] = certificate(playground.id, "89abcdef0123456789abcdef01234567")

        assertEquals(1, update(failing = setOf(dev.id)))
        assertEquals(commits + 1, account.commits)
        assertEquals(key(playground), account.hostRead(global, playgroundRef))
        assertEquals("the host goes on with the last one", first, account.hostRead(project, devRef))
        assertEquals(listOf("$devRef v1"), account.rows(project))

        // Nothing can be fetched: nothing is written.
        assertEquals(0, update(failing = setOf(dev.id, playground.id)))
        assertEquals(commits + 1, account.commits)

        // Once it can be fetched again, it is saved.
        assertEquals(1, update())
        assertEquals(key(dev), account.hostRead(project, devRef))
        assertEquals(listOf("$devRef v2"), account.rows(project))
        assertEquals(asked, account.asked)
    }

    @Test fun anEntryWithNoPlaceOrNoItemIsNeverFetched() = run {
        save { it.copy(only = setOf(dev.id, playground.id)).update(playground.id) { item -> item.copy(places = listOf(everywhere)) } }
        val commits = account.commits
        fetched.clear()
        changed[dev.id] = certificate(dev.id, "ffeeddccbbaa99887766554433221100")
        changed[playground.id] = certificate(playground.id, "89abcdef0123456789abcdef01234567")

        // Agora Console no longer has the project that hosts can use.
        assertEquals(0, update(agora.copy(items = listOf(dev))))
        assertEquals("the one that is left has no place", emptyList<String>(), fetched)
        assertEquals(commits, account.commits)

        assertEquals(1, update())
        assertEquals(listOf(playground.id), fetched)
        assertEquals(key(playground), account.hostRead(global, playgroundRef))
        assertEquals(listOf(entry(devRef, emptyList()), entry(playgroundRef, listOf(global))), account.names().entries)
    }

    @Test fun aSessionsRowGetsTheNewCertificateAndKeepsItsSessions() = run {
        save { it.copy(only = setOf(dev.id)).update(dev.id) { item -> item.copy(places = listOf(inProject)) } }
        // Approved for two sessions on the host: a row there that the list doesn't name.
        val sessions = listOf("ses-abcdefghij23", "ses-zyxwvutsrq76")
        account.custodian.apply(listOf(MobileCredentialChange.Put(host, devRef, key(dev, sessions))))
        assertEquals(key(dev, sessions), account.hostRead(host, devRef))
        val names = account.names()
        assertEquals(listOf(entry(devRef, listOf(project))), names.entries)
        val commits = account.commits
        val asked = account.asked

        changed[dev.id] = certificate(dev.id, "ffeeddccbbaa99887766554433221100")
        assertEquals("one entry, with both of its rows", 1, update())
        assertEquals(commits + 1, account.commits)
        assertEquals("the owner isn't asked", asked, account.asked)
        assertEquals(key(dev), account.hostRead(project, devRef))
        assertEquals(key(dev, sessions), account.hostRead(host, devRef))
        assertEquals(names, account.names())
    }

    @Test fun anUpdateTheOwnerWouldConfirmThrowsAndWritesNothing() = run {
        save {
            it.copy(only = setOf(dev.id, playground.id))
                .update(dev.id) { item -> item.copy(places = listOf(inProject, onHost)) }
                .update(playground.id) { item -> item.copy(places = listOf(everywhere)) }
        }
        val first = key(dev)
        val commits = account.commits
        val asked = account.asked
        val signed = account.signer.signed

        // Another App ID is no new key from the service, so the core asks the owner, and nobody is there.
        changed[dev.id] = MobileAgoraKey("0123456789abcdef0123456789abcdee", "ffeeddccbbaa99887766554433221100")
        changed[playground.id] = certificate(playground.id, "89abcdef0123456789abcdef01234567")
        assertEquals("This change needs the owner's confirmation. Nothing was changed.",
            failure(MobileCredentialFailure.REFUSED) { update() }.detail)
        assertEquals("the owner isn't asked", asked, account.asked)
        assertEquals("nothing is signed", listOf(signed, 0), listOf(account.signer.signed, account.signer.routine))
        assertEquals(commits, account.commits)
        assertEquals(first, account.hostRead(project, devRef))
        assertEquals(first, account.hostRead(host, devRef))
        assertEquals("nothing of the commit is written", agoraContent(playground.id, ""), account.hostRead(global, playgroundRef))
    }

    @Test fun aReferenceIsTheServiceThenTheName() {
        fun reference(name: String, service: String = "Agora") = store.reference(service, name)
        assertEquals(devRef, reference("Astation dev"))
        assertEquals("the first colon ends the service", "Agora:Voice: demo", reference(" Voice: demo "))
        assertNull(reference("  "))
        assertNull("a name has at most 64 characters", reference("a".repeat(65)))
        assertNotNull(reference("a".repeat(64)))
        assertEquals("Open Router.v2_x-1:Astation dev", reference("Astation dev", "Open Router.v2_x-1"))
        assertNotNull(reference("Astation dev", "a".repeat(32)))
        for (bad in listOf("", "-Agora", "Agora.", "Ag:ora", "Agorá", "a".repeat(33))) {
            assertNull(bad, reference("Astation dev", bad))
            assertFalse(bad, MobileAccountConnection.isService(bad))
        }

        // Names that differ only in ASCII case are one, and the first keeps it. A tick counts only on one of those.
        val connection = MobileAccountConnection("agora", "Agora Console", "Agora", only = setOf("a1", "a5", "a6", "a4"), items = listOf(
            Item("a1", "Astation dev"), Item("a5", "astation DEV"), Item("a6", "a".repeat(65)), Item("a4", "Billing")))
        assertEquals(setOf("a1", "a4"), store.nameable(connection))
        assertEquals(listOf("a1", "a4"), store.shown(connection).map { it.id })
        assertEquals(listOf("a4"), store.shown(connection.copy(only = setOf("a5", "a4"))).map { it.id })
    }

    /** The page writes and reads these (`toJson` and `fromJson` in `mobile/lib/src/account_connection.dart`). */
    @Test fun theValuesAreThePagesJSON() {
        val first = mapOf("id" to "a1", "name" to "Astation dev", "ref" to devRef, "description" to "Test calls",
            "places" to listOf(mapOf("scope" to "repo", "id" to dialf), mapOf("scope" to "global")), "isDefault" to true,
            "defaultIn" to listOf("p1"))
        val second = mapOf("id" to "a2", "name" to "  ", "ref" to null, "description" to "", "places" to emptyList<Any>(),
            "isDefault" to false, "defaultIn" to emptyList<String>())
        val json = mapOf("id" to "agora", "source" to "Agora Console", "service" to "Agora", "does" to "Get RTC and RTM tokens",
            "only" to listOf("a1"), "items" to listOf(first, second))
        val connection = MobileAccountConnection("agora", "Agora Console", "Agora", "Get RTC and RTM tokens", setOf("a1"), listOf(
            Item("a1", "Astation dev", devRef, "Test calls", listOf(place(repo), everywhere), isDefault = true, defaultIn = listOf("p1")),
            Item("a2", "  ")))
        assertEquals(connection, MobileAccountConnection.parse(json))
        assertEquals("an item with no reference has none written", json + ("items" to listOf(first, second - "ref")), connection.json())
        assertEquals(listOf("a1", "a2"), connection.copy(only = setOf("a2", "a1")).json()["only"])
        assertEquals(MobileAccountConnection("agora", "Agora Console", "Agora", items = listOf(Item("app1", "Voice Lab"))),
            MobileAccountConnection.agora(listOf(MobileAgoraPortal.Project("p1", "app1", "Voice Lab", "active"))))

        assertEquals(MobileConnectionNames(listOf(MobileConnectionNames.Entry(devRef, "Test calls", listOf(onHost))),
            listOf(MobileConnectionNames.Default("Agora", devRef, null), MobileConnectionNames.Default("Agora", devRef, "p1"))),
            MobileConnectionNames.parse(mapOf(
                "entries" to listOf(mapOf("ref" to devRef, "description" to "Test calls", "scopes" to listOf(mapOf("scope" to "host", "id" to "dev-1")))),
                "defaults" to listOf(mapOf("service" to "Agora", "ref" to devRef), mapOf("service" to "Agora", "ref" to devRef, "project_id" to "p1")))))

        // Another shape is no connection, and no list of names.
        for (wrong in listOf<Any?>(null, "agora", json - "does", json + ("only" to listOf(1)), json + ("items" to listOf("a1")),
            json + ("items" to listOf(first - "defaultIn")), json + ("items" to listOf(first + ("ref" to 7))),
            json + ("items" to listOf(first + ("places" to listOf(mapOf("id" to "p1")))))))
            assertNull(MobileAccountConnection.parse(wrong))
        for (wrong in listOf<Any?>(null, mapOf("entries" to emptyList<Any>()), mapOf("entries" to listOf(mapOf("ref" to devRef)), "defaults" to emptyList<Any>()),
            mapOf("entries" to emptyList<Any>(), "defaults" to listOf(mapOf("service" to "Agora", "ref" to devRef, "project_id" to 1)))))
            assertNull(MobileConnectionNames.parse(wrong))
    }
}

/** An agent's request approved in each scope, and what single sessions have, against the same in-memory Station. */
class MobileCredentialStoreRequestTest {
    private val account = Account()
    private val store = account.store
    private val session = "ses-abcdefghij23"
    private val other = "ses-zyxwvutsrq76"
    private val devRef = "Agora:Astation dev"
    private val devApp = "0123456789abcdef0123456789abcdef"
    private val fetched = mutableListOf<String>()

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    private fun request(reference: String, session: String? = this.session, projectId: String? = build.agora.astation_mobile.projectId,
        repo: String? = dialf) = CredRequest("6f0c2a9e-3b1d-4c8e-9a7f-2d5e1b3c4a6f", reference, "Publish the test package", session, projectId,
        repo, 1_800_000_000_000uL, 1_800_086_400_000uL)

    private suspend fun approve(request: CredRequest, answer: CredAnswer, defaults: List<HostDefault> = emptyList()) =
        store.approve(request, "dev-1", answer, defaults, { appId -> "Astation dev".takeIf { appId == devApp } }) { reference ->
            fetched += reference
            MobileAgoraKey(devApp, "00112233445566778899aabbccddeeff")
        }

    private suspend fun value(name: String, scope: CredScope, value: String, service: String? = null, isDefault: Boolean = false) =
        store.save(MobileScopedChange(MobileScopedChange.Op.ADD, MobileScopedItem(kind = MobileScopedItem.Kind.CREDENTIAL, name = name,
            description = "Publishes", scope = place(scope), service = service, isDefault = isDefault), value = value))

    /** The connection as a page ticked it, in [places]. */
    private suspend fun connection(vararg places: CredScope) = account.custodian.apply(
        places.map { MobileCredentialChange.Put(it, devRef, key) } +
            MobileCredentialChange.Names(CredNamesList(account.names().entries + entry(devRef, places.toList()), emptyList())))

    private val key = agoraContent(devApp, "00112233445566778899aabbccddeeff")

    private fun failure(reason: String, block: suspend () -> Unit): MobileCredentialFailure {
        val failure = assertThrows(MobileCredentialFailure::class.java) { run(block) }
        assertEquals(reason, failure.reason)
        return failure
    }

    @Test fun thisSessionIsARowOnTheAskingHostForItAlone() = run {
        value("NPM_TOKEN", project, "npm-1")
        val names = account.names()
        approve(request("npm_token"), CredAnswer.SESSION)
        assertEquals("one confirmation for the approval", 2, account.asked)
        assertEquals("under the name's own spelling", CredContent.Value("npm-1", listOf(session)), account.hostRead(host, "NPM_TOKEN"))
        assertEquals("the project's stays", namedValue("npm-1"), account.hostRead(project, "NPM_TOKEN"))
        assertEquals("the list of names doesn't show it", names, account.names())

        approve(request("NPM_TOKEN", session = other), CredAnswer.SESSION)
        assertEquals("a second session joins that row", CredContent.Value("npm-1", listOf(session, other)), account.hostRead(host, "NPM_TOKEN"))
        val commits = account.commits
        approve(request("NPM_TOKEN"), CredAnswer.SESSION)
        assertEquals("one that has it already writes nothing", commits, account.commits)
    }

    @Test fun aWiderScopeIsARowOfItsOwnInTheListOfNames() = run {
        value("NPM_TOKEN", host, "npm-1")
        for ((answer, scope) in listOf(CredAnswer.REPO to repo, CredAnswer.PROJECT to project, CredAnswer.GLOBAL to global)) {
            approve(request("NPM_TOKEN"), answer)
            assertEquals(namedValue("npm-1"), account.hostRead(scope, "NPM_TOKEN"))
        }
        assertEquals(listOf(host, repo, project, global).map { entry("NPM_TOKEN", listOf(it), description = "Publishes") }, account.names().entries)
        val commits = account.commits
        approve(request("NPM_TOKEN"), CredAnswer.HOST)
        approve(request("NPM_TOKEN"), CredAnswer.SESSION)
        assertEquals("the host has it for everyone", commits, account.commits)
    }

    @Test fun anApprovalForTheHostTakesTheSessionsOffItsRow() = run {
        value("NPM_TOKEN", project, "npm-1")
        approve(request("NPM_TOKEN"), CredAnswer.SESSION)
        approve(request("NPM_TOKEN", session = other), CredAnswer.HOST)
        assertEquals(namedValue("npm-1"), account.hostRead(host, "NPM_TOKEN"))
        assertEquals(emptyList<Any>(), store.sessionAccesses())
    }

    @Test fun aConnectionsRowsStayOneContent() = run {
        connection(project)
        approve(request(devRef), CredAnswer.SESSION)
        assertEquals(agoraContent(devApp, "00112233445566778899aabbccddeeff", listOf(session)), account.hostRead(host, devRef))
        approve(request(devApp), CredAnswer.GLOBAL)
        assertEquals("an App ID means its project", key, account.hostRead(global, devRef))
        assertEquals(key, account.hostRead(project, devRef))
        assertEquals(listOf(entry(devRef, listOf(project, global))), account.names().entries)
        assertEquals("the saved key was enough", emptyList<String>(), fetched)
    }

    @Test fun aConnectionTickedNowhereGetsItsKeyFromTheService() = run {
        connection()
        approve(request(devRef), CredAnswer.PROJECT)
        assertEquals(listOf(devRef), fetched)
        assertEquals(key, account.hostRead(project, devRef))
    }

    @Test fun aServiceMeansItsClosestDefault() = run {
        connection(global)
        value("AGORA_TEST_KEY", project, "test-1", service = "Agora")
        val list = account.names()
        fun host(reference: String, scope: DefaultScope) = HostDefault("Agora", reference, scope)
        suspend fun meant(vararg defaults: HostDefault): Set<String> {
            approve(request("agora"), CredAnswer.SESSION, defaults.toList())
            return store.sessionAccesses().map { it.reference }.toSet().also { store.endSessionAccesses { true } }
        }
        val refusal = failure(MobileCredentialFailure.REFUSED) { meant() }
        assertEquals("agora has several credentials here and no default. Set its default first, then approve the request.", refusal.detail)

        account.custodian.apply(listOf(MobileCredentialChange.Names(list.copy(defaults = listOf(CredListDefault("Agora", devRef, projectId))))))
        assertEquals("the list's for the project", setOf(devRef), meant())
        val project = host("AGORA_TEST_KEY", DefaultScope.Project(projectId))
        assertEquals("the host's own for the project comes first", setOf("AGORA_TEST_KEY"), meant(project))
        assertEquals("then the session's", setOf(devRef), meant(project, host(devRef, DefaultScope.Session(session))))
        assertEquals("another session's isn't", setOf("AGORA_TEST_KEY"), meant(project, host(devRef, DefaultScope.Session(other))))
    }

    @Test fun whatNobodyCanGiveIsRefusedAndWritesNothing() = run {
        value("NPM_TOKEN", project, "npm-1")
        value("NPM_TOKEN", global, "npm-2")
        val commits = account.commits
        val refusal = failure(MobileCredentialFailure.REFUSED) { approve(request("NPM_TOKEN"), CredAnswer.SESSION) }
        assertEquals("NPM_TOKEN has different values in different scopes. In Credentials, copy the one the agent needs.", refusal.detail)
        failure(MobileCredentialFailure.NOT_FOUND) { approve(request("Agora:Gone"), CredAnswer.HOST) }
        failure(MobileCredentialFailure.NO_SCOPE) { approve(request("NPM_TOKEN", session = null), CredAnswer.SESSION) }
        failure(MobileCredentialFailure.NO_SCOPE) { approve(request("NPM_TOKEN", projectId = null), CredAnswer.PROJECT) }
        failure(MobileCredentialFailure.NO_SCOPE) { approve(request("NPM_TOKEN", repo = null), CredAnswer.REPO) }

        assertEquals(commits, account.commits)

        value("GITHUB_TOKEN", project, "gh-1")
        account.signer.cancel = true
        failure(MobileCredentialFailure.CANCELLED) { approve(request("GITHUB_TOKEN"), CredAnswer.HOST) }
        assertEquals("the owner declined", commits + 1, account.commits)
    }

    @Test fun aRequestIsShownForWhatItsReferenceIs() = run {
        connection(global)
        value("NPM_TOKEN", project, "npm-1")
        value("FISH_AUDIO_API_KEY", global, "fa-1", service = "Fish Audio")
        assertEquals(mapOf("npm_token" to "credential", "Fish audio" to "credential", devRef to "connection", devApp to "connection",
            "Agora" to "connection"), store.kinds(setOf("npm_token", "Fish audio", devRef, devApp, "Agora")))
    }

    @Test fun forOneSessionIsEveryRowWithSessionsAndEndsWithNobodyAsked() = run {
        connection(project)
        value("NPM_TOKEN", project, "npm-1")
        value("GITHUB_TOKEN", host, "gh-1")
        approve(request("NPM_TOKEN"), CredAnswer.SESSION)
        approve(request("NPM_TOKEN", session = other), CredAnswer.SESSION)
        approve(request(devRef), CredAnswer.SESSION)
        val npm = MobileCredentialStore.SessionAccess("dev-1", session, "NPM_TOKEN")
        val agora = MobileCredentialStore.SessionAccess("dev-1", session, devRef)
        assertEquals("not the host's own", setOf(npm, npm.copy(session = other), agora), store.sessionAccesses().toSet())
        for (access in store.sessionAccesses()) assertEquals(access, MobileCredentialStore.SessionAccess.parse(access.id))
        assertNull(MobileCredentialStore.SessionAccess.parse("dev-1 $session"))

        val asked = account.asked
        store.endSessionAccesses { it == npm }
        assertEquals("the id is taken off", CredContent.Value("npm-1", listOf(other)), account.hostRead(host, "NPM_TOKEN"))
        val commits = account.commits
        store.endSessionAccesses { it == npm }
        assertEquals("gone already", commits, account.commits)
        store.endSessionAccesses { true }
        assertEquals("both rows in one commit", commits + 1, account.commits)
        assertEquals(emptyList<Any>(), store.sessionAccesses())
        assertEquals("nobody is asked", asked, account.asked)
        assertEquals("what others have stays", listOf(namedValue("npm-1"), key, namedValue("gh-1")),
            listOf(account.hostRead(project, "NPM_TOKEN"), account.hostRead(project, devRef), account.hostRead(host, "GITHUB_TOKEN")))
    }
}

/**
 * The Connections page's calls on the JVM: the store on the stand-in core, and Agora Console's Portal answered here.
 * No request leaves the test.
 */
class MobileConnectionsPageTest {
    private val devApp = "0123456789abcdef0123456789abcdef"
    private val playgroundApp = "fedcba9876543210fedcba9876543210"
    private val devRef = "Agora:Astation dev"
    private val playgroundRef = "Agora:Playground"
    private val connections = "/api/v1/connections"
    private val projects = "/api/v1/connections/agora/projects"

    private val account = Account()
    /** The Portal's answers: Agora Console is connected, with two projects. */
    private val replies = mutableMapOf(
        connections to (200 to """{"agora":{"ready":true,"connect":true,"connected":true,"name":"Agora Lab"}}"""),
        projects to (200 to """{"projects":[{"projectId":"p1","appId":"$devApp","name":"Astation dev","status":"active"},""" +
            """{"projectId":"p2","appId":"$playgroundApp","name":"Playground","status":"active"}]}"""))
    /** Each project's certificate by its project ID. One with none has no certificate; `null` here refuses the call. */
    private val certificates = mutableMapOf<String, String?>("p1" to "00112233445566778899aabbccddeeff")
    private var certificateStatus = 200
    private val calls = mutableListOf<String>()
    private val portal = MobileAgoraPortal { path, body, status ->
        val asked = body?.getString("projectId")
        calls += listOfNotNull(path.substringAfterLast('/'), asked).joinToString(" ")
        val (code, text) = if (asked == null) replies.getValue(path) else certificateStatus to JSONObject()
            .put("projectId", asked).put("appId", if (asked == "p1") devApp else playgroundApp)
            .put("certificate", certificates[asked] ?: JSONObject.NULL).toString()
        status(code)
        JSONObject(text)
    }
    private val page = MobileConnectionsPage(account.store, portal)

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    private fun item(id: String, name: String, ref: String, vararg more: Pair<String, Any?>) = mapOf("id" to id, "name" to name,
        "description" to "", "places" to emptyList<Any>(), "isDefault" to false, "defaultIn" to emptyList<String>(), "ref" to ref) + more

    private fun agora(only: List<String>, vararg items: Map<String, Any?>) = mapOf("id" to "agora", "source" to "Agora Console",
        "service" to "Agora", "does" to "", "only" to only, "items" to items.toList())

    private val everyHost = mapOf("scope" to "global")

    /** A save as the Dart page sends it: both projects ticked for every host, based on [revision]. */
    private suspend fun tickBoth(revision: String) = page.save(
        listOf(checkNotNull(MobileAccountConnection.parse(agora(listOf(devApp, playgroundApp),
            item(devApp, "Astation dev", devRef, "places" to listOf(everyHost)),
            item(playgroundApp, "Playground", playgroundRef, "places" to listOf(everyHost)))))),
        checkNotNull(MobileConnectionNames.parse(mapOf("entries" to listOf(
            mapOf("ref" to devRef, "description" to "", "scopes" to listOf(everyHost)),
            mapOf("ref" to playgroundRef, "description" to "", "scopes" to listOf(everyHost))), "defaults" to emptyList<Any>()))),
        revision)

    @Test fun aReadIsAgoraConsolesConnectionAsTheMacNamesIt() = run {
        assertEquals(mapOf("connections" to listOf(agora(emptyList(), item(devApp, "Astation dev", devRef),
            item(playgroundApp, "Playground", playgroundRef))), "revision" to ""), page.read())
        assertEquals("nothing is saved, so no certificate is read", listOf("connections", "projects"), calls)
        assertEquals(0, account.commits)
    }

    @Test fun aSaveWritesTheKeysThePortalGives() = run {
        tickBoth(page.read()["revision"] as String)
        assertEquals("one confirmation", 1, account.asked)
        assertEquals(agoraContent(devApp, "00112233445566778899aabbccddeeff"), account.hostRead(global, devRef))
        assertEquals("a project with no certificate has an empty one", agoraContent(playgroundApp, ""), account.hostRead(global, playgroundRef))
        assertEquals("the projects are listed once", listOf("connections", "projects", "projects", "certificate p1", "certificate p2"), calls)

        assertEquals(mapOf("connections" to listOf(agora(listOf(devApp, playgroundApp),
            item(devApp, "Astation dev", devRef, "places" to listOf(everyHost)),
            item(playgroundApp, "Playground", playgroundRef, "places" to listOf(everyHost)))), "revision" to "1"), page.read())

        // What the save was based on changed since.
        assertThrows(MobileCredentialStaleRevision::class.java) { run { tickBoth("") } }
        assertEquals(1, account.commits)
        assertEquals(1, account.asked)
    }

    @Test fun aProjectThePortalNoLongerListsHasNoKeyToSave() = run {
        replies[projects] = 200 to """{"projects":[{"projectId":"p2","appId":"$playgroundApp","name":"Playground","status":"active"}]}"""
        val failure = assertThrows(MobileAgoraPortalFailure::class.java) { run { tickBoth("") } }
        assertEquals(MobileAgoraPortalFailure.INVALID_RESPONSE, failure.reason)
        assertEquals(0, account.commits)
        assertEquals(0, account.asked)
    }

    @Test fun aProjectIsFoundByItsReferenceOrItsAppID() = run {
        assertEquals("Playground", page.projectName(playgroundApp))
        assertNull(page.projectName("0".repeat(32)))
        val key = page.key("agora:ASTATION dev")
        assertEquals(devApp to "00112233445566778899aabbccddeeff", key.appId to key.certificate)
        assertEquals(MobileCredentialFailure.NOT_FOUND,
            assertThrows(MobileCredentialFailure::class.java) { run { page.key("Agora:Gone") } }.reason)
        replies[connections] = 200 to """{"agora":{"ready":true,"connect":true,"connected":false}}"""
        assertEquals(MobileAgoraPortalFailure.CONNECT_AGORA,
            assertThrows(MobileAgoraPortalFailure::class.java) { run { page.key(devRef) } }.reason)
    }

    @Test fun aReadBringsTheSavedCertificatesUpToDateWithNobodyAsked() = run {
        tickBoth("")
        assertEquals("1", page.read()["revision"])
        assertEquals("nothing changed: no commit", 1, account.commits)

        // Agora Console has a new certificate for one project, and the other has its first.
        certificates["p1"] = "ffeeddccbbaa99887766554433221100"
        certificates["p2"] = "89abcdef0123456789abcdef01234567"
        assertEquals("the page reads again after the certificates were saved", "2", page.read()["revision"])
        assertEquals(2, account.commits)
        assertEquals("the owner isn't asked", 1, account.asked)
        assertEquals(agoraContent(devApp, "ffeeddccbbaa99887766554433221100"), account.hostRead(global, devRef))
        assertEquals(agoraContent(playgroundApp, "89abcdef0123456789abcdef01234567"), account.hostRead(global, playgroundRef))

        // The Portal can't give a certificate now: the page still reads, and the hosts go on with the last ones.
        certificates["p1"] = "0f1e2d3c4b5a69788796a5b4c3d2e1f0"
        certificateStatus = 503
        val read = page.read()
        assertEquals("2", read["revision"])
        assertEquals(listOf(devApp, playgroundApp), (read["connections"] as List<*>).map { (it as Map<*, *>)["only"] }.single())
        assertEquals(2, account.commits)
        assertEquals(agoraContent(devApp, "ffeeddccbbaa99887766554433221100"), account.hostRead(global, devRef))
    }

    @Test fun thereIsNoConnectionWhileAgoraConsoleIsNotConnected() = run {
        tickBoth("")
        calls.clear()
        val none = mapOf("connections" to emptyList<Any>(), "revision" to "1")
        for (state in listOf("""{"ready":true,"connect":true,"connected":false,"name":null}""",
            """{"ready":false,"connect":false,"connected":true,"name":"Agora Lab"}""",
            """{"ready":true,"connect":true,"connected":true,"name":"Agora Lab","reconnect":true}""")) {
            replies[connections] = 200 to """{"agora":$state}"""
            assertEquals(state, none, page.read())
        }
        assertEquals("its projects aren't asked for", listOf("connections", "connections", "connections"), calls)

        // Agora Console must be connected again: either call says so.
        replies[connections] = 401 to """{"reconnect":true}"""
        assertEquals(none, page.read())
        replies[connections] = 200 to """{"agora":{"ready":true,"connect":true,"connected":true,"name":"Agora Lab"}}"""
        replies[projects] = 401 to """{"reconnect":true}"""
        assertEquals(none, page.read())
        assertEquals("nothing is written", 1, account.commits)
        assertEquals(agoraContent(devApp, "00112233445566778899aabbccddeeff"), account.hostRead(global, devRef))
    }

    @Test fun anyOtherPortalFailureFailsTheRead() {
        fun refused(reason: String) = assertEquals(reason, assertThrows(MobileAgoraPortalFailure::class.java) { run { page.read() } }.reason)
        replies[connections] = 401 to """{"error":"invalid_token"}"""
        refused(MobileAgoraPortalFailure.SIGN_IN_REQUIRED)
        replies[connections] = 403 to "{}"
        refused(MobileAgoraPortalFailure.PERMISSION)
        replies[connections] = 200 to """{"agora":{"ready":true,"connect":true,"connected":true,"name":"Agora Lab"}}"""
        replies[projects] = 503 to "{}"
        refused(MobileAgoraPortalFailure.UNAVAILABLE)
        replies[projects] = 200 to """{"projects":[{"projectId":"p1"}]}"""
        refused(MobileAgoraPortalFailure.INVALID_RESPONSE)
    }

    @Test fun aPhoneWaitingForKeysReadsAndSavesNothing() = run {
        tickBoth("")
        account.core.members["mgr-2"] = CredentialStandIn.member("mgr-2")
        // This manager with none of the keys, while another current manager could hand them over.
        val other = MobileConnectionsPage(MobileCredentialStore(account.client(), account.core), portal)
        for (call in listOf<suspend () -> Unit>({ other.read() }, { other.save(emptyList(), MobileConnectionNames(emptyList(), emptyList()), "1") })) {
            val failure = assertThrows(MobileCredentialFailure::class.java) { run(call) }
            assertEquals(MobileCredentialFailure.WAITING_FOR_KEYS, failure.reason)
            assertEquals(MobileCredentialStore.UNAVAILABLE to "This device is waiting for the credential keys from another manager of " +
                "this account. Nothing was changed.", MobileConnectionsPage.failure(failure, saving = false))
        }
        assertEquals(1, account.commits)
    }

    /** The gateway's codes (`GatewayFailure` in `mobile/lib/src/gateway.dart`) and the sentence the page shows. */
    @Test fun aFailureIsTheGatewaysCodeAndASentence() {
        fun failure(error: Throwable, saving: Boolean = false) = MobileConnectionsPage.failure(error, saving)
        val shown = MobileCredentialStore.UNAVAILABLE
        assertEquals("needs_consent", MobileConnectionsPage.NEEDS_CONSENT)
        assertEquals(shown to "Sign in to Agora.Build again.", failure(MobileAgoraPortalFailure(MobileAgoraPortalFailure.SIGN_IN_REQUIRED)))
        assertEquals(shown to "Connect or reconnect Agora Console through Agora.Build, then try again.",
            failure(MobileAgoraPortalFailure(MobileAgoraPortalFailure.CONNECT_AGORA), saving = true))
        assertEquals(shown to "Agora.Build has not granted the requested project or certificate access. Sign in again with the " +
            "required permissions.", failure(MobileAgoraPortalFailure(MobileAgoraPortalFailure.PERMISSION)))
        assertEquals(shown to "Agora projects are unavailable. Check your Agora.Build connection and try again.",
            failure(MobileAgoraPortalFailure(MobileAgoraPortalFailure.UNAVAILABLE)))
        assertEquals(shown to "The Agora.Build service returned an invalid project response.",
            failure(MobileAgoraPortalFailure(MobileAgoraPortalFailure.INVALID_RESPONSE)))
        assertEquals(shown to "Sign in to Agora.Build again.", failure(MobileLoginFailure("sign_in_required")))
        assertEquals(shown to "The account service is unavailable. Try again.", failure(MobileLoginFailure("unavailable")))
        assertEquals(MobileCredentialStore.CONTEXT_CHANGED to "Open the page again.", failure(MobileLoginFailure("changed")))

        // The rest is the Credentials page's.
        assertEquals(MobileCredentialStore.STALE to "This changed on another device. Check it and try again.",
            failure(MobileCredentialStaleRevision(), saving = true))
        assertEquals(shown to "Authentication was cancelled. Nothing was changed.",
            failure(MobileCredentialFailure(MobileCredentialFailure.CANCELLED), saving = true))
        assertEquals(shown to "The change wasn’t saved. Try again.", failure(IllegalStateException("test-certificate"), saving = true))
        assertEquals(shown to "The list didn’t load.", failure(IllegalStateException("test-certificate")))
    }
}
