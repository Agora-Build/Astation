package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredListDefault
import uniffi.atem_client_ffi.CredListEntry
import uniffi.atem_client_ffi.CredListView
import uniffi.atem_client_ffi.CredLiveProject
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NoHandle

/**
 * The Credentials page's store on the JVM, as native-remote's RemoteCredentialStoreTests: the real custodian writes to
 * an in-memory Station, and [CredentialStandIn] stands in for the core, which needs a device.
 */
class MobileCredentialStoreTest {
    private val genesis = "12".repeat(32)
    /** The stand-in never reads the list: it is only handed through. */
    private val log = MembershipLog(NoHandle)
    private val now = HostClock(1_800_000_060_000uL, 1000uL, "boot-1")
    private val dialf = "github.com/agora-build/dialf"
    private val projectId = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private val global = MobileCredentialScope.global
    private val project = MobileCredentialScope.project(projectId)
    private val repo = MobileCredentialScope.repo(dialf)
    private val host = MobileCredentialScope.host("dev-1")

    private fun run(block: suspend () -> Unit) = runBlocking { block() }

    /** acct-1: mgr-1 manages it, and dev-1 is its host, in the project, which holds the repo. */
    private inner class Account {
        val core = CredentialStandIn("acct-1")
        val station = CredentialMemoryStation(core)
        val signer = CredentialTestSigner()
        val custodian = client()
        val store get() = MobileCredentialStore(custodian, core)

        init {
            runBlocking { custodian.uploadCertificate("dev-1", CredentialStandIn.certificate()) }
        }

        /** The device's client for the account, with a keystore of its own: a second one is another setup of the device. */
        fun client() = MobileCredentialCustodian("acct-1", genesis, "mgr-1", signer.keyId, station, CredentialMemoryStorage(), { log },
            signer, { now }, core, { CredListView(listOf("dev-1"), listOf(CredLiveProject(projectId, listOf("dev-1"), listOf(dialf)))) })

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

    private fun item(name: String, scope: CredScope, description: String = "", service: String? = null, isDefault: Boolean = false) =
        MobileScopedItem(kind = MobileScopedItem.Kind.CREDENTIAL, name = name, description = description, scope = place(scope),
            service = service, isDefault = isDefault)

    private fun add(item: MobileScopedItem, value: String?) = MobileScopedChange(MobileScopedChange.Op.ADD, item, value = value)
    private fun changeValue(item: MobileScopedItem, value: String?) = MobileScopedChange(MobileScopedChange.Op.CHANGE_VALUE, item, value = value)
    private fun move(item: MobileScopedItem, to: CredScope) = MobileScopedChange(MobileScopedChange.Op.MOVE, item, place(to))
    private fun copy(item: MobileScopedItem, to: CredScope) = MobileScopedChange(MobileScopedChange.Op.COPY, item, place(to))
    private fun makeDefault(item: MobileScopedItem) = MobileScopedChange(MobileScopedChange.Op.MAKE_DEFAULT, item)
    private fun delete(item: MobileScopedItem) = MobileScopedChange(MobileScopedChange.Op.DELETE, item)

    private suspend fun credentials(store: MobileCredentialStore) = store.items(MobileScopedItem.Kind.CREDENTIAL) { "at ${it / 1000}" }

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

    @Test fun factsAndVaultsHaveNothingYet() = run {
        val account = Account()
        val store = account.store
        store.save(add(item("NPM_TOKEN", global), "npm-1"))
        for (kind in listOf(MobileScopedItem.Kind.FACT, MobileScopedItem.Kind.VAULT)) {
            assertEquals(emptyList<MobileScopedItem>(), store.items(kind) { "" })
            val item = MobileScopedItem(kind = kind, name = "Run tests before committing", scope = place(global))
            for (change in listOf(add(item, null), move(item, host), copy(item, host), delete(item)))
                assertThrows(MobileCredentialNotYet::class.java) { run { store.save(change) } }
        }
        assertEquals(1, account.commits)
        assertEquals(1, account.asked)
    }

    @Test fun credentialsAnotherSetupWroteCantBeRead() = run {
        val account = Account()
        account.store.save(add(item("NPM_TOKEN", global), "npm-1"))
        // The same manager with none of the keys.
        val other = MobileCredentialStore(account.client(), account.core)
        failure(MobileCredentialFailure.TAKEOVER_REQUIRED) { credentials(other) }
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
        assertEquals(shown to "Memory and vaults can’t be saved from this phone yet.", failure(MobileCredentialNotYet()))
        assertEquals(shown to "The Station's credentials store is unavailable. Retry later.",
            failure(MobileCredentialStationFailure(MobileCredentialStationFailure.UNAVAILABLE)))
        assertEquals(shown to "Sign in to your Agora.Build account for this Station, then retry.",
            failure(MobileCredentialStationFailure(MobileCredentialStationFailure.UNAUTHORIZED)))
        assertEquals(shown to "The Station refused the request (500: down).",
            failure(MobileCredentialStationFailure(MobileCredentialStationFailure.REFUSED, 500, "down")))

        // What the change was based on is gone or moved: nothing was written.
        val stale = MobileCredentialStore.STALE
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
