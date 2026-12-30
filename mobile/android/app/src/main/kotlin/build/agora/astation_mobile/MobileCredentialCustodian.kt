package build.agora.astation_mobile

import java.security.SecureRandom
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredAgentTools
import uniffi.atem_client_ffi.CredBuiltInTool
import uniffi.atem_client_ffi.CredChange
import uniffi.atem_client_ffi.CredCheckedDirectory
import uniffi.atem_client_ffi.CredCommit
import uniffi.atem_client_ffi.CredCommitInput
import uniffi.atem_client_ffi.CredCommitInterface
import uniffi.atem_client_ffi.CredConfirmation
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredDevice
import uniffi.atem_client_ffi.CredDirectory
import uniffi.atem_client_ffi.CredField
import uniffi.atem_client_ffi.CredFloor
import uniffi.atem_client_ffi.CredGrantToSign
import uniffi.atem_client_ffi.CredGrantType
import uniffi.atem_client_ffi.CredHostKeys
import uniffi.atem_client_ffi.CredKey
import uniffi.atem_client_ffi.CredKeyChanges
import uniffi.atem_client_ffi.CredKeyToGrant
import uniffi.atem_client_ffi.CredListView
import uniffi.atem_client_ffi.CredManifest
import uniffi.atem_client_ffi.CredManifestPin
import uniffi.atem_client_ffi.CredMcpAddress
import uniffi.atem_client_ffi.CredMcpRefusal
import uniffi.atem_client_ffi.CredNamesList
import uniffi.atem_client_ffi.CredPasted
import uniffi.atem_client_ffi.CredRefKind
import uniffi.atem_client_ffi.CredReference
import uniffi.atem_client_ffi.CredRow
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.CredScopeKind
import uniffi.atem_client_ffi.CredScopeState
import uniffi.atem_client_ffi.CredSealedGrant
import uniffi.atem_client_ffi.CredShownTool
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.CredStatement
import uniffi.atem_client_ffi.CredStatementKind
import uniffi.atem_client_ffi.CredStatementRequest
import uniffi.atem_client_ffi.CredStatementRequestInterface
import uniffi.atem_client_ffi.CredStoredRow
import uniffi.atem_client_ffi.CredTextBinding
import uniffi.atem_client_ffi.CredToolsRefusal
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.credBaseUrlValid
import uniffi.atem_client_ffi.credChangeCallsFor
import uniffi.atem_client_ffi.credCheckDirectory
import uniffi.atem_client_ffi.credCheckManifest
import uniffi.atem_client_ffi.credCheckRow
import uniffi.atem_client_ffi.credGrantRequest
import uniffi.atem_client_ffi.credKeyToGrantIndex
import uniffi.atem_client_ffi.credKeyToGrantScope
import uniffi.atem_client_ffi.credKeyValid
import uniffi.atem_client_ffi.credKeysCalledFor
import uniffi.atem_client_ffi.credMcpAgentName
import uniffi.atem_client_ffi.credMcpCheck
import uniffi.atem_client_ffi.credMcpReadPasted
import uniffi.atem_client_ffi.credMcpSplitAddress
import uniffi.atem_client_ffi.credNameHmac
import uniffi.atem_client_ffi.credOpenName
import uniffi.atem_client_ffi.credOpenValue
import uniffi.atem_client_ffi.credReference
import uniffi.atem_client_ffi.credScopeHmac
import uniffi.atem_client_ffi.credStatementEncode
import uniffi.atem_client_ffi.credStatementHash
import uniffi.atem_client_ffi.credStatementParse
import uniffi.atem_client_ffi.credTakeoverCounter
import uniffi.atem_client_ffi.credToolsBuiltIn
import uniffi.atem_client_ffi.credToolsCheck
import uniffi.atem_client_ffi.credToolsEffective
import uniffi.atem_client_ffi.displayNameCheck
import uniffi.atem_client_ffi.repoKeyOfRemote
import uniffi.atem_client_ffi.signedObjectInfo

/** Signs a write's statements. The shared core says which confirmation a write asks. */
internal interface MobileCredentialSigning {
    /** The raw P-256 `r ‖ s` of each request, in order, after one fresh owner confirmation that shows [summary]. */
    suspend fun sign(requests: List<SignRequest>, summary: MobileCredentialSummary): List<ByteArray>
    /** The same for a routine commit (purpose `CredentialsRoutine`): no prompt. */
    suspend fun signRoutine(requests: List<SignRequest>): List<ByteArray>
}

internal data class MobileCredentialSummary(val title: String, val details: List<String>) {
    val text: String get() = (listOf(title) + details).joinToString(" ")
}

/**
 * The shared core's part of a manager's credentials: every format, seal, version, counter and check. Open because a
 * JVM test can't call the core and stands in for it.
 */
internal open class MobileCredentialCore {
    open fun repoKey(remote: String): String? = repoKeyOfRemote(remote)
    open fun scopeHmac(indexKey: ByteArray, scope: CredScope): String = credScopeHmac(indexKey, scope)
    open fun nameHmac(indexKey: ByteArray, scopeHmac: String, reference: String): String = credNameHmac(indexKey, scopeHmac, reference)
    open fun reference(reference: String): CredReference = credReference(reference)
    open fun openName(scopeKey: ByteArray, binding: CredTextBinding, text: String): String = credOpenName(scopeKey, binding, text)
    open fun openValue(scopeKey: ByteArray, binding: CredTextBinding, reference: String, scope: CredScope, text: String): CredContent =
        credOpenValue(scopeKey, binding, reference, scope, text)
    open fun statementParse(kind: CredStatementKind, statement: ByteArray): CredStatement = credStatementParse(kind, statement)
    open fun statementHash(statement: ByteArray): String = credStatementHash(statement)
    open fun statementEncode(statement: CredStatement): ByteArray = credStatementEncode(statement)
    open fun takeoverCounter(highestRead: ULong): ULong = credTakeoverCounter(highestRead)
    open fun checkDirectory(log: MembershipLog, floor: CredFloor, directory: CredSigned): CredCheckedDirectory =
        credCheckDirectory(log, floor, directory)
    open fun checkManifest(log: MembershipLog, floor: CredFloor, directory: CredSigned, scopeHmac: String, manifest: CredSigned): CredManifestPin =
        credCheckManifest(log, floor, directory, scopeHmac, manifest)
    open fun checkRow(log: MembershipLog, floor: CredFloor, directory: CredSigned, scopeHmac: String, manifest: CredSigned,
        nameHmac: String, row: CredSigned, valueC1: String, nameC1: String): CredRow =
        credCheckRow(log, floor, directory, scopeHmac, manifest, nameHmac, row, valueC1, nameC1)
    open fun commit(log: MembershipLog, input: CredCommitInput, changes: List<CredChange>, keyId: String): CredCommitInterface =
        CredCommit(log, input, changes, keyId)
    open fun keysCalledFor(view: CredListView, scopes: List<CredScope>): List<CredHostKeys> = credKeysCalledFor(view, scopes)
    open fun changeCallsFor(before: CredListView, after: CredListView, scopes: List<CredScope>): CredKeyChanges =
        credChangeCallsFor(before, after, scopes)
    open fun keyToGrantIndex(log: MembershipLog, floor: CredFloor, directory: CredSigned): CredKeyToGrant =
        credKeyToGrantIndex(log, floor, directory)
    open fun keyToGrantScope(log: MembershipLog, floor: CredFloor, directory: CredSigned, index: CredKey, scope: CredScope): CredKeyToGrant =
        credKeyToGrantScope(log, floor, directory, index, scope)
    open fun grantRequest(log: MembershipLog, signer: String, grant: CredKeyToGrant, key: CredKey, device: CredDevice): CredGrantToSign =
        credGrantRequest(log, signer, grant, key, device)
    open fun statementRequest(log: MembershipLog, kind: CredStatementKind, statement: ByteArray, signer: String,
        keyId: String): CredStatementRequestInterface = CredStatementRequest(log, kind, statement, signer, keyId)
    /** What a host's `credentials` launch mode takes for `ANTHROPIC_BASE_URL`, and for an Anthropic key. */
    open fun baseUrlValid(value: String): Boolean = credBaseUrlValid(value)
    open fun keyValid(value: String): Boolean = credKeyValid(value)
    /** [input] in the core's canonical display form. Null when it can't be a display name. */
    open fun displayName(input: String): String? = displayNameCheck(input).displayName

    // Agent tools and MCP servers.
    open fun toolsBuiltIn(): List<CredBuiltInTool> = credToolsBuiltIn()
    /** What the owner sees of [tools]: each built-in one and their own, in order. */
    open fun toolsEffective(tools: CredAgentTools): List<CredShownTool> = credToolsEffective(tools)
    open fun toolsCheck(tools: CredAgentTools): CredToolsRefusal? = credToolsCheck(tools)
    open fun mcpCheck(name: String, publicFields: List<CredField>, secretFields: List<CredField>): CredMcpRefusal? =
        credMcpCheck(name, publicFields, secretFields)
    /** What agents see a server's [name] as: two that are one there can't both be saved. */
    open fun mcpAgentName(name: String): String = credMcpAgentName(name)
    open fun mcpSplitAddress(address: String): CredMcpAddress = credMcpSplitAddress(address)
    open fun mcpReadPasted(text: String): CredPasted = credMcpReadPasted(text)

    // The device list.
    open fun length(log: MembershipLog): Int = log.entries().size
    /** Runs [use] on the list's first [count] entries. */
    open suspend fun <T> listAt(log: MembershipLog, count: Int, now: HostClock, use: suspend (MembershipLog) -> T): T =
        MembershipLog.verify(log.accountId(), log.genesisHash(), log.entries().take(count), now).use { list ->
            require(list.head().seq == count.toULong())
            use(list)
        }
    private fun body(log: MembershipLog, place: Int) = JSONObject(signedObjectInfo(log.entries()[place]).bodyJcs)
    /** Which of the list's entries from [from] to [until] [signer] signed that change who holds a key: how many come before each. */
    open fun changes(log: MembershipLog, signer: String, from: Int, until: Int?, now: HostClock): List<Int> =
        (from until (until ?: log.entries().size)).filter { place ->
            val body = body(log, place)
            body.opt("signer") == signer && MobileCredentialFollow.follows(body) { MobileKeyRotation.managedBefore(log, place, it, now) }
        }
    /** Whether the entry after the list's first [place] ones takes `manage` from a member. */
    open fun takesManage(log: MembershipLog, place: Int, now: HostClock): Boolean =
        MobileKeyRotation.takesManage(body(log, place)) { MobileKeyRotation.managedBefore(log, place, it, now) }
    open fun frozen(log: MembershipLog): Boolean = log.frozen() != null
    open fun member(log: MembershipLog, device: String): MemberInfo? = log.member(device)
    open fun members(log: MembershipLog): List<MemberInfo> = log.members()
    open fun hosts(log: MembershipLog): List<String> = MobileCredentialHostCheck.hosts(log)
    open fun hostState(log: MembershipLog, host: String, certificate: MobileCredentialCertificate?, now: HostClock): MobileCredentialHostState =
        MobileCredentialHostCheck.check(log, host, certificate, now)
}

internal object MobileCredentialScope {
    val global: CredScope get() = CredScope(CredScopeKind.GLOBAL, null)
    fun host(id: String) = CredScope(CredScopeKind.HOST, id)
    fun group(id: String) = CredScope(CredScopeKind.GROUP, id)
    fun repo(key: String) = CredScope(CredScopeKind.REPO, key)

    /** A repo's scope from a picked or typed Git remote, by [MobileRepoKey]. A `local:` key is never a scope. */
    fun ofRemote(remote: String, core: MobileCredentialCore = MobileCredentialCore()): CredScope {
        val text = remote.trim()
        if (text.startsWith("local:", ignoreCase = true)) throw MobileCredentialFailure(MobileCredentialFailure.LOCAL_REPO)
        val scope = MobileRepoKey.read(text, core::repoKey)?.let(::repo)
        val accepted = scope != null && try { core.scopeHmac(ByteArray(32), scope); true } catch (_: AtemException) { false }
        if (scope == null || !accepted) throw MobileCredentialFailure(MobileCredentialFailure.INVALID_REPO)
        return scope
    }

    /** `Global`, or a host, a group or a repo by the [name] of its id, or by the id when it has none. */
    fun plainName(scope: CredScope, name: (String) -> String?): String {
        val id = scope.id.orEmpty()
        return when (scope.kind) {
            CredScopeKind.GLOBAL -> "Global"
            CredScopeKind.HOST -> "host ${name(id) ?: id}"
            CredScopeKind.GROUP -> "group ${name(id) ?: id}"
            CredScopeKind.REPO -> name(id) ?: id
        }
    }

    fun kindName(scope: CredScope): String = when (scope.kind) {
        CredScopeKind.GLOBAL -> "global"
        CredScopeKind.HOST -> "host"
        CredScopeKind.GROUP -> "group"
        CredScopeKind.REPO -> "repo"
    }

    fun of(kindName: String, id: String?): CredScope? = when (kindName) {
        "global" -> CredScope(CredScopeKind.GLOBAL, id)
        "host" -> CredScope(CredScopeKind.HOST, id)
        "group" -> CredScope(CredScopeKind.GROUP, id)
        "repo" -> CredScope(CredScopeKind.REPO, id)
        else -> null
    }
}

/**
 * One change of a write, as the shared core's `CredChange` without the key material: the custodian adds a scope the
 * directory doesn't hold (with a new key) before a row or the list of names is put in it, and makes the keys of [NewKey]
 * and [NewIndexKey].
 */
internal sealed class MobileCredentialChange {
    /** A row: a new one, or its next version. */
    data class Put(val scope: CredScope, val reference: String, val content: CredContent) : MobileCredentialChange()
    data class Delete(val scope: CredScope, val reference: String) : MobileCredentialChange()
    /** A scope deleted with its rows. */
    data class DeleteScope(val scope: CredScope) : MobileCredentialChange()
    /** A scope's new key: each row sealed again at its version. */
    data class NewKey(val scope: CredScope) : MobileCredentialChange()
    /** The account's new index key: every scope and row written again under its new name. Beside it only [NewKey] and [DeleteScope]. */
    data object NewIndexKey : MobileCredentialChange()
    /** The list of names, written in the same commit as the rows it describes. */
    data class Names(val list: CredNamesList) : MobileCredentialChange()
    data class Tools(val tools: CredAgentTools) : MobileCredentialChange()
    /** Session ids taken from a `sessions` row; the row goes when none is left. */
    data class RemoveSessions(val scope: CredScope, val reference: String, val sessions: List<String>) : MobileCredentialChange()
}

internal class MobileCredentialOverview(val status: Status, val directoryCounter: ULong?, val names: CredNamesList,
    val scopes: List<Scope>, val hosts: List<Host>,
    /** The fetch log couldn't be read; the rest is current. */
    val fetchLogUnavailable: Boolean,
    /**
     * Waiting for keys from another manager: the Station's credentials verify, this phone doesn't hold their keys yet,
     * and another current manager can hand them over. [status] is then `TakeoverRequired`, though no takeover is
     * called for.
     */
    val waitingForKeys: Boolean = false) {
    sealed class Status {
        data object Empty : Status()
        data object Ready : Status()
        data class TakeoverRequired(val signer: String?) : Status()
    }

    /** [at] is milliseconds since the Unix epoch. */
    data class LastFetch(val host: String, val version: ULong, val at: Long)

    /** [reference] is a named value's name or a connection's `Service:name`, as it was written. */
    data class Row(val reference: String, val version: ULong, val nameHmac: String, val lastFetch: LastFetch?)

    /** [rows] is every row but the list of names and the agent tools. A host scope's row the list doesn't name is a `sessions` row. */
    data class Scope(val scope: CredScope, val scopeHmac: String, val kid: String, val rows: List<Row>)

    /**
     * [grantedScopes] are the `scope_hmac`s granted at their current kid; [calledFor] those of the scopes whose key
     * the device list gives this host.
     */
    class Host(val id: String, val state: MobileCredentialHostState, val indexGranted: Boolean, val grantedScopes: Set<String>,
        val calledFor: Set<String>)

    /** Grants the device list calls for that a host with a certificate doesn't hold yet. */
    val grantsDue: Int
        get() = if (status != Status.Ready) 0 else hosts.sumOf { host ->
            if (host.state.devicePub == null) 0 else (host.calledFor - host.grantedScopes).size + if (host.indexGranted) 0 else 1
        }
}

/**
 * A manager's credentials by Atem's `designs/credentials.md`, as native-remote's RemoteCredentialCustodian: it reads
 * the list of names, the scopes and their rows, writes through the shared core's commit builder, and grants keys to
 * the hosts the device list gives them to. Every format, seal, version, counter and check is the core's; this keeps
 * the keystore and talks to the Station.
 *
 * [listView] is the device list's part that decides who holds which key: its current hosts and its live groups with
 * their repos (by default the current hosts and no group); it throws when it can't tell. [handedKeys] gives the key
 * sets other managers handed to this phone, asked when a key of the Station's directory isn't here. [keysChanged] runs
 * after this phone's key set changed and was saved (a commit that made, replaced or deleted a key landed, or handed
 * keys were taken), so the app can hand the set on; it runs inside an operation, so it only starts that work.
 * [certificates] are the hosts' that this phone keeps from their pairings, and [name] a host's or group's name by its
 * id, for what the owner confirms.
 */
internal class MobileCredentialCustodian(
    val account: String, val genesis: String, val signer: String, private val keyId: String,
    private val station: MobileCredentialStation, private val storage: MobileCredentialKeystoreStorage,
    private val membership: suspend () -> MembershipLog, private val signing: MobileCredentialSigning,
    private val clock: () -> HostClock,
    private val core: MobileCredentialCore = MobileCredentialCore(),
    private val listView: suspend (MembershipLog) -> CredListView = { CredListView(core.hosts(it), emptyList()) },
    private val random: (Int) -> ByteArray = ::secureRandom,
    private val handedKeys: (suspend (MembershipLog) -> List<MobileCredentialKeySet>)? = null,
    private val keysChanged: (() -> Unit)? = null,
    private val certificates: () -> Map<String, MobileCredentialCertificate> = { emptyMap() },
    private val name: (String) -> String? = { null },
) {
    /** The operations that use the keystore run one at a time. */
    private val turn = Mutex()

    // Reading

    /**
     * The list of names, the scopes with their rows and versions, and each host's grants. Without [holders] no host
     * says which keys the list calls for: that asks [listView].
     */
    suspend fun overview(holders: Boolean = true): MobileCredentialOverview = turn.withLock {
        val loaded = load()
        val hosts = hostStates(loaded.log)
        var names = CredNamesList(emptyList(), emptyList())
        val scopes = mutableListOf<MobileCredentialOverview.Scope>()
        var fetchLogUnavailable = false
        val mine = loaded.base as? Base.Mine
        if (mine != null) {
            val fetches = try {
                fetchLog()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                fetchLogUnavailable = true
                emptyList()
            }
            for (pin in mine.directory.entries) {
                val record = loaded.keystore.scopes[pin.scopeHmac] ?: continue
                val scope = record.scope ?: continue
                val manifest = mine.manifests[pin.scopeHmac] ?: continue
                val rows = mutableListOf<MobileCredentialOverview.Row>()
                for (row in storedRows(loaded, mine, pin.scopeHmac, manifest.manifest.entries.map { it.nameHmac })) {
                    val reference = ask { openName(record.key.key, binding(row.row), row.name) }
                    val kind = try { core.reference(reference).kind } catch (_: AtemException) { null }
                    if (scope.kind == CredScopeKind.GLOBAL && (kind == CredRefKind.NAMES || kind == CredRefKind.TOOLS)) {
                        if (kind == CredRefKind.NAMES) names = namesList(row, record.key)
                        continue
                    }
                    val last = fetches.filter { it.scopeHmac == pin.scopeHmac && it.nameHmac == row.row.nameHmac }.maxByOrNull { it.lastAt }
                    rows += MobileCredentialOverview.Row(reference, row.row.version, row.row.nameHmac,
                        last?.let { MobileCredentialOverview.LastFetch(it.deviceId, it.version, it.lastAt.toLong()) })
                }
                rows.sortBy { it.reference.lowercase() }
                scopes += MobileCredentialOverview.Scope(scope, pin.scopeHmac, pin.kid, rows)
            }
        }
        // Global first, then groups, hosts and repos by id.
        scopes.sortBy { (if (it.scope.kind == CredScopeKind.GLOBAL) "" else MobileCredentialScope.kindName(it.scope)) + "/" + it.scope.id.orEmpty() }
        val keystore = loaded.keystore
        val called = if (holders) calledFor(loaded.log, keystore.scopes.values.mapNotNull { it.scope }) else emptyMap()
        val overviewHosts = hosts.keys.sorted().map { id ->
            val state = hosts.getValue(id)
            val index = keystore.index
            if (mine == null || index == null) return@map MobileCredentialOverview.Host(id, state, false, emptySet(), emptySet())
            val wanted = called[id].orEmpty().mapNotNull { try { core.scopeHmac(index.key, it) } catch (_: AtemException) { null } }.toSet()
            val pub = state.devicePub ?: return@map MobileCredentialOverview.Host(id, state, false, emptySet(), wanted)
            val granted = scopes.filter { keystore.granted(id, pub, it.scopeHmac, it.kid) }.map { it.scopeHmac }.toSet()
            MobileCredentialOverview.Host(id, state, keystore.granted(id, pub, null, index.kid), granted, wanted)
        }
        val status = when (val base = loaded.base) {
            Base.Empty -> MobileCredentialOverview.Status.Empty
            is Base.Mine -> MobileCredentialOverview.Status.Ready
            is Base.Waiting -> MobileCredentialOverview.Status.TakeoverRequired(base.signer)
            is Base.Foreign -> MobileCredentialOverview.Status.TakeoverRequired(base.signer)
        }
        MobileCredentialOverview(status, loaded.base.directoryCounter, names, scopes, overviewHosts, fetchLogUnavailable,
            loaded.base is Base.Waiting)
    }

    /** The list of names: global's `atem.names` row, empty when it has none yet. */
    suspend fun names(): CredNamesList = turn.withLock {
        val loaded = load()
        loaded.base.waiting?.let { throw it }
        names(loaded)
    }

    /** Global's `atem.tools` row as it was read. */
    class ToolsRead(
        /** With no entries while there is no row. Null for a row that this app's core can't read. */
        val tools: CredAgentTools?,
        /** The row's version, 0 while there is none. */
        val version: ULong,
        /** The directory's counter, null while there is none, for the save made from this read. */
        val counter: ULong?)

    suspend fun toolsRead(): ToolsRead = turn.withLock {
        val loaded = load()
        loaded.base.waiting?.let { throw it }
        val (row, key) = globalRow(TOOLS_REFERENCE, loaded)
            ?: return@withLock ToolsRead(CredAgentTools(emptyList(), emptyList()), 0uL, loaded.base.directoryCounter)
        val tools = ask {
            try {
                openValue(key.key, binding(row.row), TOOLS_REFERENCE, MobileCredentialScope.global, row.value) as? CredContent.Tools
            } catch (refusal: AtemException.Credential) {
                // A newer app wrote it.
                if (refusal.code != "malformed") throw refusal
                null
            }
        }
        ToolsRead(tools?.tools, row.row.version, loaded.base.directoryCounter)
    }

    /** One credential's content, opened with this manager's scope key after the core checks its row. */
    suspend fun content(scope: CredScope, reference: String): CredContent = contents(listOf(scope to reference)).single()

    /** The contents of several rows, in one read of the Station's state. */
    suspend fun contents(rows: List<Pair<CredScope, String>>): List<CredContent> {
        if (rows.isEmpty()) return emptyList()
        return turn.withLock {
            val loaded = load()
            rows.map { (scope, reference) -> content(scope, reference, loaded) }
        }
    }

    private suspend fun content(scope: CredScope, reference: String, loaded: Loaded): CredContent {
        val mine = loaded.base as? Base.Mine
        val index = loaded.keystore.index
        if (mine == null || index == null) throw loaded.base.waiting ?: MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
        val scopeHmac = ask { scopeHmac(index.key, scope) }
        val record = loaded.keystore.scopes[scopeHmac]
        val manifest = mine.manifests[scopeHmac]
        if (record == null || manifest == null) throw MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)
        val nameHmac = ask { nameHmac(index.key, scopeHmac, reference) }
        val row = if (manifest.manifest.entries.none { it.nameHmac == nameHmac }) null
            else storedRows(loaded, mine, scopeHmac, listOf(nameHmac)).firstOrNull()
        if (row == null) throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
        return ask { openValue(record.key.key, binding(row.row), reference, scope, row.value) }
    }

    /**
     * This phone's credential keys, for the handoff it seals to another manager, and whether it signed the Station's
     * directory: its keys may then be ones no other manager holds yet. Null while it holds no index key. A state that
     * can't be read hands the saved keys as another's.
     */
    suspend fun handing(): MobileCredentialHanding? = turn.withLock {
        val own = try {
            (load().base as? Base.Mine)?.directory?.signer == signer
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
        val keys = try { keystore().keySet() } catch (_: Exception) { null }
        keys?.let { MobileCredentialHanding(it, own) }
    }

    /** Every fetch-log entry (a few pages at most). */
    suspend fun fetchLog(): List<MobileCredentialFetch> {
        val all = mutableListOf<MobileCredentialFetch>()
        var after: ULong? = null
        repeat(20) {
            val page = station.fetches(genesis, after)
            all += page.entries
            val next = page.next
            if (next == null || next <= (after ?: 0uL)) return all
            after = next
        }
        return all
    }

    /** Uploads a host's certificate with its ceremony values, as the verifying manager. */
    suspend fun uploadCertificate(device: String, certificate: MobileCredentialCertificate) =
        station.putDevice(genesis, device, certificate.uploadBody())

    /**
     * Uploads each certificate of [kept] that the Station lacks, or holds one of that doesn't bind the host: the Mac's
     * rule (AtemCredentialService.offer). All are tried; the first that didn't go up is thrown.
     */
    suspend fun offer(kept: Map<String, MobileCredentialCertificate>) {
        if (kept.isNotEmpty()) turn.withLock { offer(kept, load().log) }
    }

    private suspend fun offer(kept: Map<String, MobileCredentialCertificate>, log: MembershipLog) {
        if (kept.isEmpty()) return
        var failure: Exception? = null
        for ((host, state) in hostStates(log)) {
            val certificate = kept[host] ?: continue
            if (state.devicePub != null || core.hostState(log, host, certificate, clock()).devicePub == null) continue
            try {
                uploadCertificate(host, certificate)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                failure = failure ?: error
            }
        }
        failure?.let { throw it }
    }

    // Writing

    /**
     * The changes as one commit, built by the core from the verified state. The core says which confirmation it
     * asks: a routine one is signed with no prompt, a fresh one asks the owner. [read] is what the changes were made
     * from: when another manager's change came between, [MobileCredentialStaleRevision] is thrown and nothing is
     * written, as they would undo it. [routineOnly] is for a change made with nobody there to confirm it: a commit that
     * asks the owner throws instead, with nothing signed or written.
     */
    suspend fun apply(changes: List<MobileCredentialChange>, read: MobileCredentialOverview? = null, routineOnly: Boolean = false) =
        turn.withLock {
            val loaded = load()
            if (read != null && read.directoryCounter != loaded.base.directoryCounter) throw MobileCredentialStaleRevision()
            write(changes, loaded, routineOnly)
        }

    /** The agent tools as one commit. [counter] is the directory's that the change was made from. */
    suspend fun apply(tools: CredAgentTools, counter: ULong?) = turn.withLock {
        val loaded = load()
        if (counter != loaded.base.directoryCounter) throw MobileCredentialStaleRevision()
        write(listOf(MobileCredentialChange.Tools(tools)), loaded)
    }

    /** [followed]: how many of the device list's entries the credentials have followed once this commit is on the Station. */
    private suspend fun write(changes: List<MobileCredentialChange>, loaded: Loaded, routineOnly: Boolean = false, followed: Int? = null) {
        val draft = build(changes, loaded)
        val requests = draft.commit.signRequests()
        var grants = emptyList<GrantDraft>()
        val signatures = when (draft.commit.confirmation()) {
            // Only a secret, ended sessions or a tick: no key is made, so no grant.
            CredConfirmation.ROUTINE -> signing.signRoutine(requests)
            CredConfirmation.FRESH -> {
                if (routineOnly) throw MobileCredentialFailure(MobileCredentialFailure.REFUSED,
                    "This change needs the owner's confirmation. Nothing was changed.")
                grants = draft.grants
                signing.sign(requests + grants.map { it.request.signRequest() }, draft.summary)
            }
        }
        if (signatures.size != requests.size + grants.size) throw MobileCredentialFailure(MobileCredentialFailure.CANCELLED)
        val signed = ask { draft.commit.finish(signatures.take(requests.size)) }
        val body = draft.body(signed, grants.zip(signatures.drop(requests.size)).map { (grant, signature) -> grant.wire(signature) })
        // Bytes the Station can never take are never kept to resend.
        if (body.size > MobileCredentialWire.MAX_COMMIT) throw MobileCredentialStationFailure(MobileCredentialStationFailure.TOO_LARGE)
        commit(loaded.keystore.copy(usedKids = draft.usedKids, pending = draft.pending(body, grants.map { it.issued }, followed)))
    }

    /** Saves [keystore], then sends its pending commit. */
    private suspend fun commit(keystore: MobileCredentialKeystore) {
        save(keystore)
        val pending = checkNotNull(keystore.pending)
        when (val sent = send(pending, keystore).first) {
            Sent.Landed -> {}
            is Sent.Refused -> throw sent.failure
            is Sent.Conflict -> throw if (sent.state.directory?.let(::hashOf) != pending.base) MobileCredentialStaleRevision()
                else MobileCredentialFailure(MobileCredentialFailure.REFUSED,
                    "The Station refused this change${if (sent.detail.isEmpty()) "" else " (${sent.detail})"}. " +
                        "Its credentials are as they were; nothing was saved.")
        }
    }

    private sealed class Sent {
        data object Landed : Sent()
        /** A 409, and the Station's state read again doesn't hold the commit. */
        class Conflict(val state: MobileCredentialState, val detail: String) : Sent()
        /** Bytes the Station can never take. */
        class Refused(val failure: MobileCredentialStationFailure) : Sent()
    }

    /**
     * Sends the pending commit's exact bytes and settles it in [keystore], which it saves and returns: applied once
     * the Station holds it, dropped only when those bytes can never land. Any other failure throws and keeps it.
     */
    private suspend fun send(pending: MobileCredentialPendingCommit, keystore: MobileCredentialKeystore): Pair<Sent, MobileCredentialKeystore> {
        val sent = try {
            val answer = station.commit(genesis, pending.body)
            if (answer != pending.directory) throw MobileCredentialStationFailure(MobileCredentialStationFailure.INVALID_RESPONSE)
            Sent.Landed
        } catch (failure: MobileCredentialStationFailure) {
            when {
                failure.reason == MobileCredentialStationFailure.CONFLICT -> {
                    // A 409 also answers bytes that landed before (a lost answer, sent again): read before deciding.
                    val state = station.state(genesis)
                    if (state.directory?.let(::hashOf) == pending.directory.hash) Sent.Landed else Sent.Conflict(state, failure.detail)
                }
                failure.reason == MobileCredentialStationFailure.REJECTED || failure.reason == MobileCredentialStationFailure.TOO_LARGE ||
                    (failure.reason == MobileCredentialStationFailure.REFUSED && failure.status == 400) -> Sent.Refused(failure)
                else -> throw failure
            }
        }
        val settled = if (sent == Sent.Landed) land(keystore) else keystore.copy(pending = null).also(::save)
        return sent to settled
    }

    /**
     * The pending commit is on the Station: its keys and floors become this phone's, and once they are saved a key
     * set it changed is reported.
     */
    private fun land(keystore: MobileCredentialKeystore): MobileCredentialKeystore {
        val held = keystore.keySet()?.digest
        val landed = keystore.applyPending()
        save(landed)
        if (landed.keySet()?.digest != held) keysChanged?.invoke()
        return landed
    }

    /**
     * Seals and uploads every grant the device list calls for that a host with a certificate lacks: the index key,
     * and the key of each scope the list gives that host. Answers how many it sent.
     */
    suspend fun grant(): Int = turn.withLock { sendGrants() }

    private suspend fun sendGrants(): Int {
        val loaded = load()
        val mine = loaded.base as? Base.Mine ?: return 0
        val keystore = loaded.keystore
        val index = keystore.index ?: return 0
        val hosts = hostStates(loaded.log)
        val called = calledFor(loaded.log, keystore.scopes.values.mapNotNull { it.scope })
        val grants = mutableListOf<GrantDraft>()
        for (host in called.keys.sorted()) {
            val pub = hosts[host]?.devicePub ?: continue
            val device = CredDevice(host, pub)
            if (!keystore.granted(host, pub, null, index.kid)) {
                val key = ask { keyToGrantIndex(loaded.log, mine.floor, mine.signed.cred) }
                grants += grantDraft(key, index, device, loaded.log)
            }
            for (scope in called[host].orEmpty()) {
                val scopeHmac = ask { scopeHmac(index.key, scope) }
                val record = keystore.scopes[scopeHmac] ?: continue
                if (keystore.granted(host, pub, scopeHmac, record.key.kid)) continue
                val key = ask { keyToGrantScope(loaded.log, mine.floor, mine.signed.cred, index.cred, scope) }
                grants += grantDraft(key, record.key, device, loaded.log)
            }
        }
        if (grants.isEmpty()) return 0
        val summary = MobileCredentialSummary("Grant access to Atem credentials.", grantDetails(grants))
        val signatures = signing.sign(grants.map { it.request.signRequest() }, summary)
        if (signatures.size != grants.size) throw MobileCredentialFailure(MobileCredentialFailure.CANCELLED)
        val wires = grants.zip(signatures).map { (grant, signature) -> grant.wire(signature) }
        station.grants(genesis, MobileCredentialWire.encode(mapOf("v" to 1, "grants" to wires)))
        save(keystore().record(grants.map { it.issued }))
        return grants.size
    }

    /**
     * What a manager signed no longer verifies once it isn't one, and no key change can start from that. So before the
     * entry that takes `manage` from [device], this phone signs everything again, as one commit of new keys with their
     * grants. Nothing when no current statement is [device]'s, or when only [startOver] replaces the credentials.
     */
    suspend fun signAgain(device: String) = turn.withLock {
        repeat(MAX_COMMIT_ATTEMPTS) {
            try {
                val loaded = load()
                loaded.base.waiting?.let { throw it }
                val mine = loaded.base as? Base.Mine
                if (mine == null || !signed(device, loaded, mine)) return@withLock
                val scopes = loaded.keystore.scopes.values.mapNotNull { it.scope }
                return@withLock write(listOf(MobileCredentialChange.NewIndexKey) + scopes.map { MobileCredentialChange.NewKey(it) }, loaded)
            } catch (_: MobileCredentialStaleRevision) {
            } catch (failure: MobileCredentialFailure) {
                // A write that lands between reading the directory and its rows looks like this too.
                if (failure.reason != MobileCredentialFailure.INVALID_STATION) throw failure
            }
        }
        throw MobileCredentialFailure(MobileCredentialFailure.STATION_KEPT_CHANGING)
    }

    /** Whether [device] signed the directory, a manifest or a row. */
    private suspend fun signed(device: String, loaded: Loaded, mine: Base.Mine) = mine.directory.signer == device ||
        mine.manifests.values.any { it.manifest.signer == device } || rows(loaded, mine).any { it.row.signer == device }

    private suspend fun rows(loaded: Loaded, mine: Base.Mine) = mine.manifests.flatMap { (scopeHmac, pinned) ->
        storedRows(loaded, mine, scopeHmac, pinned.manifest.entries.map { it.nameHmac })
    }

    /**
     * Starts the credentials over, for ones that no manager can open or sign again: a directory with no scope and a new
     * index key, above every counter read here by the core's margin. Once it is on the Station the hosts get that key;
     * until they have it, it is owed like a follow ([finish]). The next save makes its scope.
     */
    suspend fun startOver() = turn.withLock {
        val loaded = load()
        loaded.base.waiting?.let { throw it }
        val read = lost(loaded) ?: throw MobileCredentialStaleRevision()
        val keystore = loaded.keystore
        val index = newKey(keystore.usedKids.toSet())
        val counter = ask { takeoverCounter(maxOf(read, keystore.directory?.counter ?: 0uL)) }
        val statement = ask { statementEncode(CredStatement.Directory(CredDirectory(account, signer, counter, index.kid, emptyList()))) }
        val request = ask { statementRequest(loaded.log, CredStatementKind.DIRECTORY, statement, signer, keyId) }
        val signature = signing.sign(listOf(request.signRequest()),
            MobileCredentialSummary("Delete the saved credentials and start over with new keys.", emptyList())).singleOrNull()
            ?: throw MobileCredentialFailure(MobileCredentialFailure.CANCELLED)
        val directory = MobileCredentialSigned(statement, ask { request.finish(signature) })
        val base = loaded.state.directory?.let(::hashOf)
        val body = MobileCredentialWire.encode(mapOf("v" to 1, "base" to base, "directory" to directory.wire,
            "manifests" to emptyList<Any>(), "rows" to emptyList<Any>(), "grants" to emptyList<Any>()))
        // There is nothing left of what they missed before: only the hosts' grants are owed.
        val followed = core.length(loaded.log)
        commit(keystore.owing(followed).copy(usedKids = keystore.usedKids + index.kid, pending = MobileCredentialPendingCommit(base, body,
            MobileCredentialFloorRecord(counter, hashOf(directory)), emptyMap(), index, emptyMap(), emptyList(), followed)))
        catchUp(null)
    }

    /**
     * The counter of a directory that only [startOver] replaces: its keys are gone, or it or a row under it was signed
     * by a manager that is. Null for any other.
     */
    private suspend fun lost(loaded: Loaded): ULong? = when (val base = loaded.base) {
        is Base.Foreign -> base.readCounter
        is Base.Mine -> try {
            rows(loaded, base)
            null
        } catch (failure: MobileCredentialFailure) {
            if (failure.reason != MobileCredentialFailure.TAKEOVER_REQUIRED) throw failure
            base.directory.counter
        }
        else -> null
    }

    /**
     * Makes the credentials follow the device-list entry this phone signed after the list's first [place] ones, and any
     * they missed before it. It is owed until this succeeds ([MobileCredentialKeystore.behind]).
     */
    suspend fun follow(place: Int) = turn.withLock {
        save(keystore().owing(place))
        catchUp(place + 1)
    }

    /** Whether the credentials haven't followed an entry this phone signed: [finish] makes up for it. */
    suspend fun unfinished(): Boolean = turn.withLock { keystore().behind != null }

    /** Makes up for what the credentials missed, up to the list now. The scopes that went with it; null when nothing was owed. */
    suspend fun finish(): List<CredScope>? = turn.withLock { if (keystore().behind == null) null else catchUp(null) }

    /**
     * What this phone's entries call for from where the credentials stopped following to the list's first [until] ones
     * (null: all). The core is asked about each entry alone: over a range, a host removed and paired again would be in
     * both lists and keep its keys. Another device's entries are its own to follow. A scope that lost a holder gets a new
     * key, a removed group's or host's scope is deleted, and a removed host's leaving replaces the index key. A manager
     * held them all: one that leaves, or is a manager no more, calls for every key. All of it is one
     * commit that carries the new keys' grants; then every grant still due is sent, once the Station has the certificates
     * they are sealed to. A change by another manager meanwhile starts it over. Nothing is called for while the account has
     * no credentials; ones whose keys this phone doesn't hold can't follow, so it throws.
     */
    private suspend fun catchUp(until: Int?): List<CredScope> {
        repeat(MAX_COMMIT_ATTEMPTS) {
            val loaded = load()
            offer(certificates(), loaded.log)
            loaded.base.waiting?.let { throw it }
            (loaded.base as? Base.Foreign)?.let { throw MobileCredentialFailure(MobileCredentialFailure.TAKEOVER_REQUIRED, signer = it.signer) }
            val behind = loaded.keystore.behind ?: return emptyList()
            val scopes = loaded.keystore.scopes.values.mapNotNull { it.scope }
            val views = HashMap<Int, CredListView>()
            suspend fun view(count: Int) = views.getOrPut(count) { core.listAt(loaded.log, count, clock()) { listView(it) } }
            val places = core.changes(loaded.log, signer, behind, until, clock())
            // Such an entry changes nothing of which hosts hold which keys.
            val (managers, others) = places.partition { core.takesManage(loaded.log, it, clock()) }
            val calls = others.map { place ->
                val (before, after) = view(place) to view(place + 1)
                ask { changeCallsFor(before, after, scopes) }
            }
            val deleted = calls.flatMap { it.deleted }.distinct()
            val rotates = managers.isNotEmpty() || calls.any { it.indexKey }
            val newKeys = if (managers.isNotEmpty()) scopes else calls.flatMap { it.newKeys }.distinct()
            val changes = mutableListOf<MobileCredentialChange>()
            if (rotates) changes += MobileCredentialChange.NewIndexKey
            (newKeys - deleted.toSet()).mapTo(changes) { MobileCredentialChange.NewKey(it) }
            val deletions = deleted.map { MobileCredentialChange.DeleteScope(it) }
            changes += deletions
            try {
                if (deleted.isNotEmpty()) {
                    val list = names(loaded)
                    val without = removing(deleted, list)
                    if (without != list && rotates) {
                        // A commit with a new index key changes no list of names, so one of its own comes first. The rest
                        // goes on as after a stop: the entry still calls for its keys.
                        write(deletions + MobileCredentialChange.Names(without), loaded)
                        return deleted + catchUp(until)
                    }
                    if (without != list) changes += MobileCredentialChange.Names(without)
                }
                if (changes.isNotEmpty()) write(changes, loaded, followed = places.last() + 1)
            } catch (_: MobileCredentialStaleRevision) {
                return@repeat
            } catch (failure: MobileCredentialStationFailure) {
                throw if (rotates && failure.reason == MobileCredentialStationFailure.TOO_LARGE)
                    MobileCredentialFailure(MobileCredentialFailure.KEYS_TOO_LARGE) else failure
            }
            sendGrants()
            save(keystore().copy(behind = null))
            return deleted
        }
        throw MobileCredentialFailure(MobileCredentialFailure.STATION_KEPT_CHANGING)
    }

    /**
     * The list without the deleted scopes: a named value or an MCP server left with no scope goes, a service's connection
     * stays with none, and a default goes with its credential or group.
     */
    fun removing(deleted: List<CredScope>, list: CredNamesList): CredNamesList {
        fun key(reference: String) = try { core.reference(reference).key } catch (_: AtemException) { reference }
        val entries = list.entries.mapNotNull { entry ->
            val scopes = entry.scopes.filter { it !in deleted }
            if (scopes.size == entry.scopes.size || scopes.isNotEmpty() || MobileCredentialStore.isServiceConnection(entry.reference))
                entry.copy(scopes = scopes) else null
        }
        val kept = entries.map { key(it.reference) }.toSet()
        val groups = deleted.filter { it.kind == CredScopeKind.GROUP }.mapNotNull { it.id }.toSet()
        return CredNamesList(entries, list.defaults.filter { key(it.reference) in kept && it.groupId !in groups })
    }

    // The Station's state against the floor

    private sealed class Base {
        data object Empty : Base()
        class Mine(val signed: MobileCredentialSigned, val directory: CredDirectory, val floor: CredFloor,
            val manifests: Map<String, Pinned>) : Base()
        /** A verified directory whose keys another current manager can hand to this phone. */
        class Waiting(val readCounter: ULong, val signer: String?) : Base()
        /** Credentials that only [startOver] replaces: their keys, or the manager that signed them, are gone. */
        class Foreign(val readCounter: ULong, val signer: String?) : Base()

        val directoryCounter: ULong?
            get() = when (this) {
                Empty -> null
                is Mine -> directory.counter
                is Waiting -> readCounter
                is Foreign -> readCounter
            }

        /** What a read or a write throws while the keys are awaited. */
        val waiting: MobileCredentialFailure?
            get() = (this as? Waiting)?.let { MobileCredentialFailure(MobileCredentialFailure.WAITING_FOR_KEYS, signer = it.signer) }
    }

    private class Pinned(val signed: MobileCredentialSigned, val manifest: CredManifest)

    private class Loaded(val log: MembershipLog, val keystore: MobileCredentialKeystore, val state: MobileCredentialState, val base: Base)

    private fun hashOf(signed: MobileCredentialSigned): String = core.statementHash(signed.statement)

    private suspend fun load(): Loaded {
        val log = membership()
        requireSigner(log)
        var keystore = keystore()
        var state = station.state(genesis)
        keystore.pending?.let { pending ->
            val hash = state.directory?.let(::hashOf)
            if (hash == pending.directory.hash) {
                keystore = land(keystore)
            } else if (hash == pending.base) {
                // The answer to our last commit was lost before the Station applied it: the same bytes again.
                keystore = send(pending, keystore).second
                state = station.state(genesis)
            }
        }
        var classified = classify(state, log, keystore)
        keystore = classified.keystore
        var adopted = false
        val lacking = classified.lacking
        if (lacking != null && handedKeys != null) {
            // The keys another manager handed over, then the same state once more.
            for (set in handedKeys.invoke(log)) {
                val (taken, added) = keystore.adopt(set, lacking, core)
                keystore = taken
                if (added) adopted = true
            }
            if (adopted) {
                classified = classify(state, log, keystore)
                keystore = classified.keystore
            }
        }
        // Still pending: the state is neither its directory nor its base. A refused state (thrown above) keeps it; a
        // verified directory means its base is gone, so it can never land.
        val hash = state.directory?.let(::hashOf)
        if (keystore.pending != null && hash != null && keystore.directory?.hash == hash) keystore = keystore.copy(pending = null)
        // No credentials: nothing follows the list.
        if (classified.base == Base.Empty) keystore = keystore.copy(behind = null)
        save(keystore)
        if (adopted) keysChanged?.invoke()
        return Loaded(log, keystore, state, classified.base)
    }

    /** [keystore] is the one given with the floor it moved to; [lacking] a verified directory it doesn't hold every key of. */
    private class Classified(val base: Base, val keystore: MobileCredentialKeystore, val lacking: CredDirectory? = null)

    /** What the Station's state is to this manager. */
    private fun classify(state: MobileCredentialState, log: MembershipLog, held: MobileCredentialKeystore): Classified {
        val signed = state.directory
        if (signed == null) {
            held.directory?.let { throw MobileCredentialFailure(MobileCredentialFailure.WITHHELD, floor = it.counter) }
            return Classified(Base.Empty, held)
        }
        val floor = CredFloor(held.directory?.counter ?: 0uL, held.directory?.hash)
        val checked = try {
            core.checkDirectory(log, floor, signed.cred)
        } catch (refusal: AtemException.Credential) {
            when (refusal.code) {
                "mismatch" -> throw MobileCredentialFailure(MobileCredentialFailure.STALE, refusal.detail)
                "signer_unknown", "signer_not_manager", "signer_not_p256", "bad_signature" -> {
                    // A lost or removed manager's directory: unverifiable now, and none of its keys are here.
                    val parsed = try {
                        (core.statementParse(CredStatementKind.DIRECTORY, signed.statement) as? CredStatement.Directory)?.directory
                    } catch (_: AtemException) { null }
                    if (parsed == null || parsed.account != account)
                        throw MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION, refusal.detail)
                    val mine = held.directory
                    // This phone may have read it while its signer was a manager.
                    if (mine != null && parsed.counter <= mine.counter && hashOf(signed) != mine.hash)
                        throw MobileCredentialFailure(MobileCredentialFailure.STALE,
                            "directory ${parsed.counter} isn't above this phone's ${mine.counter}")
                    return Classified(Base.Foreign(parsed.counter, parsed.signer), held)
                }
                else -> throw MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION, refusal.detail)
            }
        }
        val directory = checked.directory
        val floorHash = checked.floor.hash ?: throw MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION, "no floor hash")
        val keystore = held.copy(directory = MobileCredentialFloorRecord(checked.floor.counter, floorHash))
        // Any current manager's directory, verified above: this phone goes on when it holds its keys.
        if (keystore.index?.kid != directory.indexKid || !directory.entries.all { keystore.scopes[it.scopeHmac]?.key?.kid == it.kid }) {
            val other = core.members(log).any { it.deviceId != signer && isManager(it) }
            return Classified(if (other) Base.Waiting(directory.counter, directory.signer)
                else Base.Foreign(directory.counter, directory.signer), keystore, directory)
        }
        val manifests = LinkedHashMap<String, Pinned>()
        val floors = keystore.manifests.toMutableMap()
        for (pin in directory.entries) {
            val manifest = state.manifests[pin.scopeHmac]
                ?: throw MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION, "a pinned manifest is missing")
            val pinned = try {
                core.checkManifest(log, checked.floor, signed.cred, pin.scopeHmac, manifest.cred)
            } catch (refusal: AtemException.Credential) {
                if (signerGone(refusal)) return Classified(Base.Foreign(directory.counter, directory.signer), keystore)
                throw MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION, refusal.detail)
            }
            val verified = (pinned as? CredManifestPin.Pinned)?.manifest
                ?: throw MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION, "a manifest isn't its directory's pin")
            val manifestHash = hashOf(manifest)
            val own = floors[pin.scopeHmac]
            if (own != null && (verified.counter < own.counter || (verified.counter == own.counter && manifestHash != own.hash)))
                throw MobileCredentialFailure(MobileCredentialFailure.STALE, "manifest ${verified.counter} isn't this phone's ${own.counter}")
            floors[pin.scopeHmac] = MobileCredentialFloorRecord(verified.counter, manifestHash)
            manifests[pin.scopeHmac] = Pinned(manifest, verified)
        }
        return Classified(Base.Mine(signed, directory, checked.floor, manifests),
            keystore.copy(manifests = floors, scopes = keystore.scopes.filterKeys { it in manifests }))
    }

    /** Its signer was removed, or lost `manage`. */
    private fun signerGone(refusal: AtemException.Credential) = refusal.code in setOf("signer_unknown", "signer_not_manager")

    /** A current native manager with a P-256 device-list key: the kind that signs credentials. */
    private fun isManager(member: MemberInfo) = member.status == MemberStatusKind.ACTIVE && member.kind == "native" &&
        "manage" in member.roles && member.authKey.alg == KeyAlg.P256

    private fun requireSigner(log: MembershipLog) {
        if (core.frozen(log)) throw MobileCredentialFailure(MobileCredentialFailure.NOT_MANAGER, "the device list is frozen")
        val member = core.member(log, signer)
        if (member == null || member.status != MemberStatusKind.ACTIVE || member.kind != "native" || "manage" !in member.roles)
            throw MobileCredentialFailure(MobileCredentialFailure.NOT_MANAGER, "this device isn't a current manager of the account")
        if (member.authKey.alg != KeyAlg.P256)
            throw MobileCredentialFailure(MobileCredentialFailure.NOT_MANAGER, "its device-list key isn't P-256")
    }

    private suspend fun hostStates(log: MembershipLog): Map<String, MobileCredentialHostState> {
        val certificates = station.devices(genesis)
        return core.hosts(log).associateWith { core.hostState(log, it, certificates[it], clock()) }
    }

    /** The scopes among [scopes] whose key the device list gives each current host, by the core. */
    private suspend fun calledFor(log: MembershipLog, scopes: List<CredScope>): Map<String, List<CredScope>> {
        val view = listView(log)
        val called = LinkedHashMap<String, List<CredScope>>()
        for (keys in ask { keysCalledFor(view, scopes) }) called.putIfAbsent(keys.hostId, keys.scopes)
        return called
    }

    private class StoredRow(val row: CredRow, val signed: MobileCredentialSigned, val value: String, val name: String) {
        val cred: CredStoredRow get() = CredStoredRow(signed.cred, value, name)
    }

    /** Rows of a pinned scope as the Station stores them, each checked by the core. */
    private suspend fun storedRows(loaded: Loaded, mine: Base.Mine, scopeHmac: String, names: List<String>): List<StoredRow> {
        val manifest = mine.manifests[scopeHmac] ?: throw MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)
        val rows = mutableListOf<StoredRow>()
        for (chunk in names.chunked(MobileCredentialWire.MAX_ROWS_PER_READ)) {
            val served = station.rows(genesis, scopeHmac, chunk)
            for (name in chunk) {
                val wire = served[name]
                val value = wire?.value
                if (wire == null || value == null)
                    throw MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION, "a listed credential's row is missing")
                val row = try {
                    core.checkRow(loaded.log, mine.floor, mine.signed.cred, scopeHmac, manifest.signed.cred, name, wire.row.cred, value, wire.name)
                } catch (refusal: AtemException.Credential) {
                    throw MobileCredentialFailure(if (signerGone(refusal)) MobileCredentialFailure.TAKEOVER_REQUIRED
                        else MobileCredentialFailure.INVALID_STATION, refusal.detail)
                }
                rows += StoredRow(row, wire.row, value, wire.name)
            }
        }
        return rows
    }

    private suspend fun names(loaded: Loaded): CredNamesList =
        globalRow(NAMES_REFERENCE, loaded)?.let { (row, key) -> namesList(row, key) } ?: CredNamesList(emptyList(), emptyList())

    /** Global's row of one of Atem's own lists, with global's key. Null when there is none yet. */
    private suspend fun globalRow(reference: String, loaded: Loaded): Pair<StoredRow, MobileCredentialKey>? {
        val mine = loaded.base as? Base.Mine ?: return null
        val index = loaded.keystore.index ?: return null
        val scopeHmac = ask { scopeHmac(index.key, MobileCredentialScope.global) }
        val nameHmac = ask { nameHmac(index.key, scopeHmac, reference) }
        val record = loaded.keystore.scopes[scopeHmac] ?: return null
        if (mine.manifests[scopeHmac]?.manifest?.entries?.any { it.nameHmac == nameHmac } != true) return null
        return storedRows(loaded, mine, scopeHmac, listOf(nameHmac)).firstOrNull()?.let { it to record.key }
    }

    private fun namesList(row: StoredRow, key: MobileCredentialKey): CredNamesList {
        val content = ask { openValue(key.key, binding(row.row), NAMES_REFERENCE, MobileCredentialScope.global, row.value) }
        return (content as? CredContent.Names)?.list
            ?: throw MobileCredentialFailure(MobileCredentialFailure.INVALID_STATION, "the list of names isn't one")
    }

    private fun binding(row: CredRow) = CredTextBinding(row.account, row.scopeHmac, row.kid, row.nameHmac, row.version)

    /** A core call, its refusals in this client's words. */
    private inline fun <T> ask(call: MobileCredentialCore.() -> T): T = try {
        core.call()
    } catch (refusal: AtemException.Credential) {
        throw when {
            refusal.code.startsWith("signer_") -> MobileCredentialFailure(MobileCredentialFailure.NOT_MANAGER, refusal.detail)
            refusal.code == "not_listed" -> MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
            refusal.code == "too_large" -> MobileCredentialStationFailure(MobileCredentialStationFailure.TOO_LARGE)
            else -> MobileCredentialFailure(MobileCredentialFailure.REFUSED, refusal.detail)
        }
    }

    private fun newKey(used: Set<String>): MobileCredentialKey {
        repeat(16) {
            val kid = MobileManagerCoding.hex(random(4))
            if (kid !in used) return MobileCredentialKey(kid, random(32))
        }
        throw MobileCredentialFailure(MobileCredentialFailure.REFUSED, "No unused key id could be drawn.")
    }

    // A commit

    private inner class GrantDraft(val sealed: CredSealedGrant, val request: CredStatementRequestInterface,
        val issued: MobileCredentialIssuedGrant, val scope: CredScope?) {
        fun wire(signature: ByteArray): Map<String, Any?> {
            val signed = MobileCredentialSigned(request.statementBytes(), ask { request.finish(signature) })
            return mapOf("signed" to signed.wire, "encapped_key" to MobileCredentialWire.text(sealed.encappedKey),
                "ciphertext" to MobileCredentialWire.text(sealed.ciphertext))
        }
    }

    /** [index] and [scopes] are the index key, and the scopes with their keys, once the commit lands. */
    private inner class Draft(val commit: CredCommitInterface, val base: String?, val index: MobileCredentialKey,
        val scopes: Map<String, MobileCredentialScopeRecord>, val usedKids: List<String>, val grants: List<GrantDraft>,
        val summary: MobileCredentialSummary) {
        /** The commit's exact bytes; [signed] follow the commit's statements: rows, manifests, the directory. */
        fun body(signed: List<CredSigned>, grants: List<Map<String, Any?>>): ByteArray {
            val rows = commit.rows()
            if (signed.size != rows.size + commit.manifests().size + 1)
                throw MobileCredentialFailure(MobileCredentialFailure.REFUSED, "The commit's statements don't match its signatures.")
            fun wire(statement: CredSigned) = MobileCredentialSigned(statement.statement, statement.signature).wire
            val rowWires = rows.zip(signed).map { (row, statement) -> mapOf("row" to wire(statement), "value" to row.valueC1, "name" to row.nameC1) }
            return MobileCredentialWire.encode(mapOf("v" to 1, "base" to base, "directory" to wire(signed.last()),
                "manifests" to signed.subList(rows.size, signed.size - 1).map(::wire), "rows" to rowWires, "grants" to grants))
        }

        fun pending(body: ByteArray, grants: List<MobileCredentialIssuedGrant>, followed: Int?): MobileCredentialPendingCommit {
            val statement = commit.directory()
            val directory = (ask { statementParse(CredStatementKind.DIRECTORY, statement) } as? CredStatement.Directory)?.directory
                ?: throw MobileCredentialFailure(MobileCredentialFailure.REFUSED, "The commit has no directory.")
            val floors = LinkedHashMap<String, MobileCredentialFloorRecord>()
            for (manifest in commit.manifests()) {
                val parsed = try {
                    (core.statementParse(CredStatementKind.MANIFEST, manifest) as? CredStatement.Manifest)?.manifest
                } catch (_: AtemException) { null } ?: continue
                floors[parsed.scopeHmac] = MobileCredentialFloorRecord(parsed.counter, core.statementHash(manifest))
            }
            return MobileCredentialPendingCommit(base, body, MobileCredentialFloorRecord(directory.counter, core.statementHash(statement)),
                floors, index, scopes, grants, followed)
        }
    }

    /**
     * The core's commit for [changes] on the verified state: the scopes it touches with the stored rows the core
     * asks for, a new key for each scope added or given one, a new index key when one is asked, and the grants of the
     * keys it makes to the hosts the device list gives them to.
     */
    private suspend fun build(changes: List<MobileCredentialChange>, loaded: Loaded): Draft {
        val used = loaded.keystore.usedKids.toMutableSet()
        val drawn = mutableListOf<String>()
        fun fresh(): MobileCredentialKey {
            val key = newKey(used)
            used += key.kid
            drawn += key.kid
            return key
        }
        val mine = loaded.base as? Base.Mine
        val index = when (val base = loaded.base) {
            Base.Empty -> fresh()
            is Base.Mine -> loaded.keystore.index ?: throw MobileCredentialFailure(MobileCredentialFailure.KEYSTORE_UNREADABLE)
            is Base.Waiting -> throw MobileCredentialFailure(MobileCredentialFailure.WAITING_FOR_KEYS, signer = base.signer)
            is Base.Foreign -> throw MobileCredentialFailure(MobileCredentialFailure.TAKEOVER_REQUIRED, signer = base.signer)
        }
        val scopes = LinkedHashMap<String, MobileCredentialScopeRecord>()
        if (mine != null) scopes.putAll(loaded.keystore.scopes)
        fun hmac(scope: CredScope) = ask { scopeHmac(index.key, scope) }
        /** The `name_hmac` of [reference] when the scope's committed manifest lists it. */
        fun listed(scopeHmac: String, reference: String): String? {
            val name = ask { nameHmac(index.key, scopeHmac, reference) }
            return name.takeIf { mine?.manifests?.get(scopeHmac)?.manifest?.entries?.any { it.nameHmac == name } == true }
        }

        val added = mutableListOf<CredChange>()
        val asked = mutableListOf<CredChange>()
        val lines = mutableListOf<String>()
        /** Committed scopes whose state the commit needs, each with the stored rows it needs. */
        val states = LinkedHashMap<String, MutableSet<String>>()
        var needsList = false
        var newIndex: MobileCredentialKey? = null
        /** A scope a row or the list goes in: added with a new key when the directory doesn't hold it. */
        fun target(scope: CredScope): String {
            val scopeHmac = hmac(scope)
            if (scopes[scopeHmac] == null) {
                val key = fresh()
                scopes[scopeHmac] = MobileCredentialScopeRecord(scope, key)
                added += CredChange.AddScope(scope, key.cred)
            } else if (mine?.manifests?.get(scopeHmac) != null && states[scopeHmac] == null) {
                states[scopeHmac] = mutableSetOf()
            }
            return scopeHmac
        }
        fun held(scope: CredScope): String {
            val scopeHmac = hmac(scope)
            if (mine?.manifests?.get(scopeHmac) == null || scopes[scopeHmac] == null)
                throw MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)
            return scopeHmac
        }
        for (change in changes) {
            when (change) {
                is MobileCredentialChange.Put -> {
                    val scopeHmac = target(change.scope)
                    // The committed row lets the core see that only a connection's secret changed.
                    listed(scopeHmac, change.reference)?.let { states[scopeHmac]?.add(it) }
                    asked += CredChange.Put(change.scope, change.reference, change.content)
                    lines += if (MobileMcpServer.name(change.reference) == null) "Save ${change.reference} in ${plainName(change.scope)}."
                        else "Save ${MobileMcpServer.label(change.reference)} for ${placeName(change.scope)}."
                    needsList = true
                }
                is MobileCredentialChange.Delete -> {
                    val scopeHmac = held(change.scope)
                    states.getOrPut(scopeHmac) { mutableSetOf() }
                    asked += CredChange.Delete(change.scope, change.reference)
                    lines += if (MobileMcpServer.name(change.reference) == null) "Delete ${change.reference} from ${plainName(change.scope)}."
                        else "Delete ${MobileMcpServer.label(change.reference)} from ${placeName(change.scope)}."
                    needsList = true
                }
                is MobileCredentialChange.DeleteScope -> {
                    val scopeHmac = held(change.scope)
                    scopes.remove(scopeHmac)
                    states.remove(scopeHmac)
                    asked += CredChange.DeleteScope(change.scope)
                    lines += "Delete ${plainName(change.scope)} and its credentials."
                    needsList = true
                }
                is MobileCredentialChange.NewKey -> {
                    val scopeHmac = held(change.scope)
                    val key = fresh()
                    scopes[scopeHmac] = MobileCredentialScopeRecord(change.scope, key)
                    states[scopeHmac] = mine?.manifests?.get(scopeHmac)?.manifest?.entries.orEmpty().map { it.nameHmac }.toMutableSet()
                    asked += CredChange.NewKey(change.scope, key.cred)
                    lines += "Give ${plainName(change.scope)} a new key and seal its credentials again."
                }
                is MobileCredentialChange.NewIndexKey -> {
                    val key = fresh()
                    newIndex = key
                    asked += CredChange.NewIndexKey(key.cred)
                    lines += "Replace the account's credential keys."
                }
                is MobileCredentialChange.Names -> {
                    target(MobileCredentialScope.global)
                    asked += CredChange.Names(change.list)
                    lines += "Update the list of names."
                    needsList = true
                }
                is MobileCredentialChange.Tools -> {
                    val scopeHmac = target(MobileCredentialScope.global)
                    // The core compares them with the committed ones.
                    listed(scopeHmac, TOOLS_REFERENCE)?.let { states[scopeHmac]?.add(it) }
                    asked += CredChange.Tools(change.tools)
                    lines += "Save the agent tools."
                }
                is MobileCredentialChange.RemoveSessions -> {
                    val scopeHmac = held(change.scope)
                    val name = listed(scopeHmac, change.reference) ?: throw MobileCredentialFailure(MobileCredentialFailure.NOT_FOUND)
                    states.getOrPut(scopeHmac) { mutableSetOf() } += name
                    asked += CredChange.RemoveSessions(change.scope, change.reference, change.sessions)
                    lines += "End ${change.sessions.size} session(s) of ${change.reference} on ${plainName(change.scope)}."
                }
            }
        }
        if (needsList) {
            // A commit that changes a row, a scope or the list is built on the stored list of names.
            val global = hmac(MobileCredentialScope.global)
            if (mine?.manifests?.get(global) != null && scopes[global] != null) {
                val rows = states.getOrPut(global) { mutableSetOf() }
                listed(global, NAMES_REFERENCE)?.let { rows += it }
            }
        }
        val renamed = newIndex
        if (renamed != null) {
            // Every scope the directory holds with every row, a deleted one's too.
            for ((scopeHmac, pinned) in mine?.manifests.orEmpty())
                states[scopeHmac] = pinned.manifest.entries.map { it.nameHmac }.toMutableSet()
        }

        val inputScopes = mutableListOf<CredScopeState>()
        if (mine != null) {
            for (scopeHmac in states.keys.sorted()) {
                // The key the committed manifest names: a new key replaces it only once the commit lands.
                val record = loaded.keystore.scopes[scopeHmac]
                val scope = record?.scope
                val manifest = mine.manifests[scopeHmac]
                if (record == null || scope == null || manifest == null) throw MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)
                val rows = storedRows(loaded, mine, scopeHmac, states.getValue(scopeHmac).sorted())
                inputScopes += CredScopeState(scope, record.key.cred, manifest.signed.cred, rows.map { it.cred })
            }
        }
        val input = CredCommitInput(signer, index.cred, mine?.floor ?: CredFloor(0uL, null), mine?.signed?.cred, inputScopes)
        val log = loaded.log
        val commit = ask { commit(log, input, added + asked, keyId) }

        val nextIndex = renamed ?: index
        val nextScopes = if (renamed == null) scopes else scopes.values.associateBy { record ->
            ask { scopeHmac(renamed.key, record.scope ?: throw MobileCredentialFailure(MobileCredentialFailure.NO_SCOPE)) }
        }
        val grants = mutableListOf<GrantDraft>()
        val keys = commit.grants()
        if (keys.isNotEmpty()) {
            val hosts = hostStates(log)
            val called = calledFor(log, nextScopes.values.mapNotNull { it.scope })
            for (key in keys) {
                val material = key.scopeHmac?.let { nextScopes[it]?.key } ?: nextIndex
                for (host in called.keys.sorted()) {
                    val pub = hosts[host]?.devicePub ?: continue
                    if (key.scope != null && called[host]?.contains(key.scope) != true) continue
                    grants += grantDraft(key, material, CredDevice(host, pub), log)
                }
            }
        }
        return Draft(commit, loaded.state.directory?.let(::hashOf), nextIndex, nextScopes, loaded.keystore.usedKids + drawn, grants,
            MobileCredentialSummary(lines.firstOrNull() ?: "Change Atem credentials.", lines.drop(1) + grantDetails(grants)))
    }

    /** One key sealed to one host by the core, with its statement to sign. */
    private fun grantDraft(grant: CredKeyToGrant, key: MobileCredentialKey, device: CredDevice, log: MembershipLog): GrantDraft {
        val toSign = ask { grantRequest(log, signer, grant, key.cred, device) }
        val request = ask { statementRequest(log, CredStatementKind.GRANT, toSign.statement, signer, keyId) }
        return GrantDraft(toSign.sealed, request, MobileCredentialIssuedGrant(device.deviceId, device.devicePub,
            if (grant.grantType == CredGrantType.INDEX) "index" else "scope", grant.scopeHmac, grant.kid, grant.dirCounter), grant.scope)
    }

    private fun grantDetails(grants: List<GrantDraft>): List<String> {
        val byHost = sortedMapOf<String, MutableList<String>>()
        for (grant in grants) {
            byHost.getOrPut(grant.issued.device) { mutableListOf() } += grant.scope?.let(::plainName) ?: "the credential index"
        }
        return byHost.map { (host, keys) -> "Grants ${name(host) ?: host}: ${keys.joinToString(", ")}." }
    }

    private fun plainName(scope: CredScope) = MobileCredentialScope.plainName(scope, name)

    /** The same where a page says who can use something: "every host" for Global. */
    private fun placeName(scope: CredScope) = if (scope.kind == CredScopeKind.GLOBAL) "every host" else plainName(scope)

    // The keystore

    private fun keystore() = storage.keystore(account, genesis, signer)

    private fun save(keystore: MobileCredentialKeystore) = storage.write(keystore.encode())

    companion object {
        const val NAMES_REFERENCE = "atem.names"
        const val TOOLS_REFERENCE = "atem.tools"
        const val MAX_COMMIT_ATTEMPTS = 3

        fun secureRandom(count: Int): ByteArray = ByteArray(count).also(SecureRandom()::nextBytes)
    }
}
