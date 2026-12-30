package build.agora.astation_mobile

import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.AtemException
import uniffi.atem_client_ffi.CredAgentTools
import uniffi.atem_client_ffi.CredBuiltInTool
import uniffi.atem_client_ffi.CredChange
import uniffi.atem_client_ffi.CredCheckedDirectory
import uniffi.atem_client_ffi.CredCommitInput
import uniffi.atem_client_ffi.CredCommitInterface
import uniffi.atem_client_ffi.CredCommitRow
import uniffi.atem_client_ffi.CredConfirmation
import uniffi.atem_client_ffi.CredContent
import uniffi.atem_client_ffi.CredDeletedRow
import uniffi.atem_client_ffi.CredDevice
import uniffi.atem_client_ffi.CredDirectory
import uniffi.atem_client_ffi.CredDirectoryPin
import uniffi.atem_client_ffi.CredField
import uniffi.atem_client_ffi.CredFloor
import uniffi.atem_client_ffi.CredGrant
import uniffi.atem_client_ffi.CredGrantToSign
import uniffi.atem_client_ffi.CredGrantType
import uniffi.atem_client_ffi.CredHostKeys
import uniffi.atem_client_ffi.CredKey
import uniffi.atem_client_ffi.CredKeyChanges
import uniffi.atem_client_ffi.CredKeyToGrant
import uniffi.atem_client_ffi.CredListView
import uniffi.atem_client_ffi.CredManifest
import uniffi.atem_client_ffi.CredManifestEntry
import uniffi.atem_client_ffi.CredManifestPin
import uniffi.atem_client_ffi.CredMcpAddress
import uniffi.atem_client_ffi.CredMcpCode
import uniffi.atem_client_ffi.CredMcpRefusal
import uniffi.atem_client_ffi.CredPasted
import uniffi.atem_client_ffi.CredRefKind
import uniffi.atem_client_ffi.CredReference
import uniffi.atem_client_ffi.CredRow
import uniffi.atem_client_ffi.CredScope
import uniffi.atem_client_ffi.CredScopeKind
import uniffi.atem_client_ffi.CredSealedGrant
import uniffi.atem_client_ffi.CredShownTool
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.CredStatement
import uniffi.atem_client_ffi.CredStatementKind
import uniffi.atem_client_ffi.CredStatementRequestInterface
import uniffi.atem_client_ffi.CredStoredRow
import uniffi.atem_client_ffi.CredTextBinding
import uniffi.atem_client_ffi.CredToolsCode
import uniffi.atem_client_ffi.CredToolsEntry
import uniffi.atem_client_ffi.CredToolsKind
import uniffi.atem_client_ffi.CredToolsRefusal
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose

/**
 * Stands in for the shared core, which a JVM test can't call. A statement is a numbered token it remembers the
 * fields of, a sealed text one it remembers the key and content of, and a signature the statement's digest twice. Its
 * commit builder follows the core's shape only as far as the custodian depends on it: versions and counters rise, a
 * touched scope gets a manifest at the directory's counter, a row to delete or take sessions from must be listed, a
 * commit is routine when it only puts a connection's new secret or an MCP server's tick over its committed row, saves
 * agent tools with no new words, or removes sessions, and a new index key asks for every scope with every row, and
 * writes them under new names.
 */
internal class CredentialStandIn(private val account: String = "acct-1") : MobileCredentialCore() {
    var frozen = false
    val members = mutableMapOf("mgr-1" to member("mgr-1"))
    var hostIds = listOf("dev-1")
    /** What the core makes of each remote [MobileRepoKey] asks it. */
    val repoKeys = mutableMapOf<String, String>()
    /** A repo key the core takes for no scope. */
    var refusedRepo: String? = null
    /** The device list as a follow meets it: who signed each entry, who holds which key once it is there, and whether it
     * took `manage` from a member. */
    class Entry(val view: CredListView, val signer: String = "mgr-1", val takesManage: Boolean = false)
    val entries = mutableListOf<Entry>()
    /** While [listAt] reads the list as it was, how many entries it had. */
    private var reading: Int? = null

    /** What a custodian's `listView` answers for the list it was given. */
    fun view(): CredListView = entries[(reading ?: entries.size) - 1].view

    /** A newer app wrote the agent tools: this core can't read their row. */
    var newerTools = false
    /** What the core reads of each pasted text. */
    val pasted = mutableMapOf<String, CredPasted>()

    /** A commit whose new index key has more rows than this is refused `too_large`. */
    var mostRows = Int.MAX_VALUE

    private class Sealed(val key: String, val content: CredContent)
    private val statements = HashMap<String, CredStatement>()
    private val sealed = HashMap<String, Sealed>()
    private var serial = 0

    companion object {
        const val NAMES = MobileCredentialCustodian.NAMES_REFERENCE
        const val TOOLS = MobileCredentialCustodian.TOOLS_REFERENCE

        val builtIn = listOf(CredBuiltInTool("review", CredToolsKind.RULE, "Review on a web page", null, "Make an HTML page.", true),
            CredBuiltInTool("files", CredToolsKind.TOOL, "Show files", null, "Show files with atem.", true),
            CredBuiltInTool("memory", CredToolsKind.TOOL, "Memory", null, null, true),
            CredBuiltInTool("dialf", CredToolsKind.TOOL, "dialf", "dialf", "Make calls with dialf.", false))

        fun member(device: String, kind: String = "native", roles: List<String> = listOf("manage"),
            status: MemberStatusKind = MemberStatusKind.ACTIVE, alg: KeyAlg = KeyAlg.P256) =
            MemberInfo(device, kind, roles, status, null, PublicKeyData(alg, ByteArray(65)), null, null, null, "{}")

        fun sign(input: ByteArray): ByteArray = MobileManagerCoding.sha256(input).let { it + it }

        /** A host's certificate: its statement is the device key, and it verifies when [signed]. */
        fun certificate(devicePub: ByteArray = ByteArray(32) { 7 }, signed: Boolean = true) = MobileCredentialCertificate(1uL,
            MobileCredentialSigned(devicePub, if (signed) sign(devicePub) else ByteArray(64)), ByteArray(32) { 1 }, ByteArray(32) { 2 },
            ByteArray(32) { 3 })
    }

    private fun refuse(code: String, detail: String = code): Nothing = throw AtemException.Credential(code, detail)

    private fun digest(text: String) = MobileManagerCoding.hex(MobileManagerCoding.sha256(text.toByteArray()))

    fun statement(statement: CredStatement): ByteArray {
        val bytes = "statement ${++serial}".toByteArray()
        statements[statementHash(bytes)] = statement
        return bytes
    }

    fun directoryOf(statement: ByteArray) = (statementParse(CredStatementKind.DIRECTORY, statement) as CredStatement.Directory).directory
    fun manifestOf(statement: ByteArray) = (statementParse(CredStatementKind.MANIFEST, statement) as CredStatement.Manifest).manifest
    fun rowOf(statement: ByteArray) = (statementParse(CredStatementKind.ROW, statement) as CredStatement.Row).row
    fun grantOf(statement: ByteArray) = (statementParse(CredStatementKind.GRANT, statement) as CredStatement.Grant).grant

    private fun seal(key: CredKey, content: CredContent): String {
        val text = "c1.${key.kid}.${++serial}." + (content as? CredContent.Value)?.value.orEmpty()
        sealed[text] = Sealed(MobileManagerCoding.hex(key.key), content)
        return text
    }

    private fun open(key: ByteArray, kid: String, text: String): CredContent {
        val held = sealed[text] ?: refuse("mismatch")
        if (held.key != MobileManagerCoding.hex(key) || !text.startsWith("c1.$kid.")) refuse("auth_failed")
        return held.content
    }

    override fun repoKey(remote: String): String? = repoKeys[remote]

    /** The core's rule as far as a key set meets it: only `global` has no id. */
    override fun scopeHmac(indexKey: ByteArray, scope: CredScope): String {
        if ((scope.kind == CredScopeKind.GLOBAL) != (scope.id == null)) refuse("malformed")
        if (scope.kind == CredScopeKind.REPO && scope.id == refusedRepo) refuse("malformed")
        return digest("scope ${MobileManagerCoding.hex(indexKey)} ${scope.kind} ${scope.id}")
    }

    /** Two spellings of one reference share a row. */
    override fun nameHmac(indexKey: ByteArray, scopeHmac: String, reference: String) = digest("name $scopeHmac ${reference.lowercase()}")

    override fun reference(reference: String) = CredReference(when {
        reference == NAMES -> CredRefKind.NAMES
        reference == TOOLS -> CredRefKind.TOOLS
        ':' in reference -> CredRefKind.CONNECTION
        else -> CredRefKind.VALUE
    }, null, reference.lowercase())

    override fun openName(scopeKey: ByteArray, binding: CredTextBinding, text: String) = text

    override fun openValue(scopeKey: ByteArray, binding: CredTextBinding, reference: String, scope: CredScope, text: String): CredContent {
        if (reference == TOOLS && newerTools) refuse("malformed")
        return open(scopeKey, binding.kid, text)
    }

    override fun toolsBuiltIn() = builtIn

    /** The rules, then the tools, each with the built-in ones that [tools] leaves out at its end. */
    override fun toolsEffective(tools: CredAgentTools): List<CredShownTool> {
        fun shown(kind: CredToolsKind, entries: List<CredToolsEntry>) = entries.map { entry ->
            val known = builtIn.firstOrNull { it.id == entry.id }
            CredShownTool(entry.id, kind, known != null, known != null && entry.text != null, entry.on, entry.scopes,
                known?.name ?: entry.name.orEmpty(), known?.command ?: entry.command, entry.text ?: known?.text)
        } + builtIn.filter { known -> known.kind == kind && entries.none { it.id == known.id } }.map {
            CredShownTool(it.id, kind, true, false, it.on, listOf(MobileCredentialScope.global), it.name, it.command, it.text)
        }
        return shown(CredToolsKind.RULE, tools.rules) + shown(CredToolsKind.TOOL, tools.tools)
    }

    /** The core's rules as far as the store's cases go. */
    override fun toolsCheck(tools: CredAgentTools): CredToolsRefusal? =
        listOf(CredToolsKind.TOOL to tools.tools, CredToolsKind.RULE to tools.rules).firstNotNullOfOrNull { (kind, entries) ->
            entries.withIndex().firstNotNullOfOrNull { (index, entry) ->
                val code = if (entry.scopes.isEmpty()) CredToolsCode.SCOPES else if (entry.command?.contains('/') == true) CredToolsCode.COMMAND
                    else if (entries.count { it.id == entry.id } > 1) CredToolsCode.ID_TWICE else null
                code?.let { CredToolsRefusal(it, kind, index.toUInt()) }
            }
        }

    /** The core's rules as far as the store's cases go. */
    override fun mcpCheck(name: String, publicFields: List<CredField>, secretFields: List<CredField>): CredMcpRefusal? {
        val members = (publicFields + secretFields).associate { it.name to it.value }
        return when {
            !Regex("[A-Za-z0-9]([A-Za-z0-9 _-]*[A-Za-z0-9])?").matches(name) -> CredMcpRefusal(CredMcpCode.NAME, null, null)
            "command" in members && "headers" in members -> CredMcpRefusal(CredMcpCode.MEMBER, "headers", null)
            members["headers"]?.contains(" a header") == true -> CredMcpRefusal(CredMcpCode.HEADERS, "headers", "not a header")
            else -> null
        }
    }

    override fun mcpAgentName(name: String) = name.lowercase().replace(Regex("[ _-]"), "_")

    override fun mcpSplitAddress(address: String): CredMcpAddress {
        if (!address.startsWith("https://")) return CredMcpAddress(null, null, CredMcpRefusal(CredMcpCode.URL, "url", null))
        return CredMcpAddress(address.substringBefore('?'), address.substringAfter('?', "").ifEmpty { null }, null)
    }

    override fun mcpReadPasted(text: String) = pasted.getValue(text)

    override fun statementParse(kind: CredStatementKind, statement: ByteArray): CredStatement {
        val parsed = statements[statementHash(statement)] ?: refuse("malformed")
        val held = when (parsed) {
            is CredStatement.Row -> CredStatementKind.ROW
            is CredStatement.Manifest -> CredStatementKind.MANIFEST
            is CredStatement.Directory -> CredStatementKind.DIRECTORY
            is CredStatement.Grant -> CredStatementKind.GRANT
        }
        if (held != kind) refuse("malformed")
        return parsed
    }

    override fun statementEncode(statement: CredStatement) = statement(statement)

    override fun takeoverCounter(highestRead: ULong) = highestRead + (1uL shl 32)

    override fun length(log: MembershipLog) = entries.size

    override fun statementHash(statement: ByteArray) = MobileManagerCoding.hex(MobileManagerCoding.sha256(statement))

    override fun checkDirectory(log: MembershipLog, floor: CredFloor, directory: CredSigned): CredCheckedDirectory {
        val parsed = directoryOf(directory.statement)
        val signer = members[parsed.signer] ?: refuse("signer_unknown")
        if (signer.status != MemberStatusKind.ACTIVE || "manage" !in signer.roles) refuse("signer_not_manager")
        val hash = statementHash(directory.statement)
        if (parsed.counter < floor.counter || (parsed.counter == floor.counter && floor.hash != hash))
            refuse("mismatch", "directory ${parsed.counter} isn't at or above the floor ${floor.counter}")
        return CredCheckedDirectory(parsed, CredFloor(parsed.counter, hash))
    }

    override fun checkManifest(log: MembershipLog, floor: CredFloor, directory: CredSigned, scopeHmac: String, manifest: CredSigned): CredManifestPin {
        val pin = directoryOf(directory.statement).entries.firstOrNull { it.scopeHmac == scopeHmac } ?: refuse("mismatch")
        val parsed = manifestOf(manifest.statement)
        return when {
            parsed.scopeHmac != scopeHmac -> refuse("mismatch")
            statementHash(manifest.statement) == pin.manifestHash -> CredManifestPin.Pinned(parsed)
            parsed.counter > pin.manifestCounter -> CredManifestPin.AbovePin(parsed)
            else -> refuse("mismatch", "a manifest below its pin")
        }
    }

    override fun checkRow(log: MembershipLog, floor: CredFloor, directory: CredSigned, scopeHmac: String, manifest: CredSigned,
        nameHmac: String, row: CredSigned, valueC1: String, nameC1: String): CredRow {
        val parsed = rowOf(row.statement)
        val entry = manifestOf(manifest.statement).entries.firstOrNull { it.nameHmac == nameHmac } ?: refuse("not_listed")
        if (parsed.nameHmac != nameHmac || parsed.version != entry.version || parsed.ctHash != entry.ctHash ||
            parsed.ctHash != digest(valueC1) || parsed.nameCtHash != digest(nameC1)) refuse("mismatch", "a row that isn't its manifest's entry")
        return parsed
    }

    override fun commit(log: MembershipLog, input: CredCommitInput, changes: List<CredChange>, keyId: String): CredCommitInterface =
        Commit(input, changes, keyId)

    /** Global's key to every host, a host's to that host, a group's and its repos' to the group's hosts. */
    override fun keysCalledFor(view: CredListView, scopes: List<CredScope>) = view.hosts.map { host ->
        CredHostKeys(host, scopes.filter { scope ->
            when (scope.kind) {
                CredScopeKind.GLOBAL -> true
                CredScopeKind.HOST -> scope.id == host
                CredScopeKind.GROUP -> view.groups.any { it.groupId == scope.id && host in it.hosts }
                CredScopeKind.REPO -> view.groups.any { scope.id in it.repos && host in it.hosts }
            }
        })
    }

    override suspend fun <T> listAt(log: MembershipLog, count: Int, now: HostClock, use: suspend (MembershipLog) -> T): T {
        check(count in 1..entries.size)
        reading = count
        try { return use(log) } finally { reading = null }
    }

    override fun changes(log: MembershipLog, signer: String, from: Int, until: Int?, now: HostClock) =
        (from until (until ?: entries.size)).filter { entries[it].signer == signer }

    override fun takesManage(log: MembershipLog, place: Int, now: HostClock) = entries[place].takesManage

    /** The core's rule: a host that lost a scope asks for its new key, and a removed host's or group's own scope goes. */
    override fun changeCallsFor(before: CredListView, after: CredListView, scopes: List<CredScope>): CredKeyChanges {
        val deleted = scopes.filter { scope ->
            when (scope.kind) {
                CredScopeKind.HOST -> scope.id in before.hosts && scope.id !in after.hosts
                CredScopeKind.GROUP -> before.groups.any { it.groupId == scope.id } && after.groups.none { it.groupId == scope.id }
                else -> false
            }
        }
        val still = keysCalledFor(after, scopes).associate { it.hostId to it.scopes }
        val lost = keysCalledFor(before, scopes).flatMap { it.scopes - still[it.hostId].orEmpty().toSet() }.toSet()
        return CredKeyChanges(before.hosts.any { it !in after.hosts }, scopes.filter { it in lost && it !in deleted }, deleted)
    }

    /** The core's rules as far as the store's cases go: `https://`, a host, and no user info, query or fragment. */
    override fun baseUrlValid(value: String) = value.length in 9..2048 && value.startsWith("https://") &&
        value.all { it.code in 0x21..0x7e } && value.none { it in "@?#" }

    override fun keyValid(value: String) = value.length in 1..4096 && value.all { it.code in 0x21..0x7e }

    /** The core's rule as far as the store's cases go: 1 to 64 characters, none of them a control. */
    override fun displayName(input: String) = input.takeIf { it.length in 1..64 && it.none(Char::isISOControl) }

    override fun keyToGrantIndex(log: MembershipLog, floor: CredFloor, directory: CredSigned): CredKeyToGrant {
        val held = directoryOf(directory.statement)
        return CredKeyToGrant(CredGrantType.INDEX, null, null, held.indexKid, held.counter)
    }

    override fun keyToGrantScope(log: MembershipLog, floor: CredFloor, directory: CredSigned, index: CredKey, scope: CredScope): CredKeyToGrant {
        val held = directoryOf(directory.statement)
        val scopeHmac = scopeHmac(index.key, scope)
        val pin = held.entries.firstOrNull { it.scopeHmac == scopeHmac } ?: refuse("mismatch")
        return CredKeyToGrant(CredGrantType.SCOPE, scope, scopeHmac, pin.kid, held.counter)
    }

    /** The "sealed" key is the key itself: the stand-in host opens a grant by reading it. */
    override fun grantRequest(log: MembershipLog, signer: String, grant: CredKeyToGrant, key: CredKey, device: CredDevice): CredGrantToSign {
        if (grant.scope?.kind == CredScopeKind.HOST && grant.scope?.id != device.deviceId)
            refuse("mismatch", "a host scope's key is granted only to that host")
        if (key.kid != grant.kid) refuse("mismatch", "a key that isn't the grant's")
        val sealedHash = digest("grant ${MobileManagerCoding.hex(key.key)} ${MobileManagerCoding.hex(device.devicePub)}")
        return CredGrantToSign(CredSealedGrant(device.devicePub, key.key, sealedHash), statement(CredStatement.Grant(CredGrant(account,
            signer, grant.grantType, device.deviceId, device.devicePub, grant.kid, grant.scopeHmac, grant.dirCounter, sealedHash))))
    }

    override fun statementRequest(log: MembershipLog, kind: CredStatementKind, statement: ByteArray, signer: String, keyId: String) =
        object : CredStatementRequestInterface {
            override fun finish(signature: ByteArray): ByteArray {
                if (!signature.contentEquals(sign(statement))) refuse("bad_signature")
                return signature
            }
            override fun signRequest() = SignRequest(keyId, SigningPurpose.CREDENTIALS, true, "stand-in-grant", statement, null)
            override fun statement() = statementParse(kind, statement)
            override fun statementBytes() = statement
        }

    override fun frozen(log: MembershipLog) = frozen

    override fun member(log: MembershipLog, device: String) = members[device]

    override fun members(log: MembershipLog) = members.values.toList()

    override fun hosts(log: MembershipLog) = hostIds

    override fun hostState(log: MembershipLog, host: String, certificate: MobileCredentialCertificate?, now: HostClock) = when {
        host !in hostIds -> MobileCredentialHostState.Removed
        certificate == null -> MobileCredentialHostState.Missing
        !certificate.certificate.signature.contentEquals(sign(certificate.certificate.statement)) ->
            MobileCredentialHostState.Refused("the certificate isn't signed by the manager that added this host")
        else -> MobileCredentialHostState.Bound(certificate.certificate.statement)
    }

    private inner class Commit(input: CredCommitInput, changes: List<CredChange>, private val keyId: String) : CredCommitInterface {
        private val rows = mutableListOf<CredCommitRow>()
        private val manifests = mutableListOf<ByteArray>()
        private val keys = mutableListOf<CredKeyToGrant>()
        private var routine = true
        private val gone = mutableListOf<String>()
        private val directory: ByteArray =
            changes.firstNotNullOfOrNull { (it as? CredChange.NewIndexKey)?.key }?.let { rename(input, changes, it) } ?: write(input, changes)

        private inner class Scope(val scope: CredScope, var key: CredKey, manifest: CredManifest?, stored: List<CredStoredRow>) {
            val entries = manifest?.entries.orEmpty().associateByTo(LinkedHashMap()) { it.nameHmac }
            val stored = stored.associateBy { rowOf(it.row.statement).nameHmac }
            var touched = manifest == null
        }

        /** The next directory, for a new index key: every scope and row again under its new name. */
        private fun rename(input: CredCommitInput, changes: List<CredChange>, next: CredKey): ByteArray {
            routine = false
            if (changes.any { it !is CredChange.NewIndexKey && it !is CredChange.NewKey && it !is CredChange.DeleteScope })
                refuse("malformed", "beside a new index key a commit only deletes scopes and gives scopes new keys")
            val held = directoryOf((input.directory ?: refuse("mismatch")).statement)
            if (input.floor != CredFloor(held.counter, statementHash(input.directory!!.statement))) refuse("mismatch")
            val given = input.scopes.associateBy { scopeHmac(input.index.key, it.scope) }
            if (given.keys != held.entries.map { it.scopeHmac }.toSet()) refuse("mismatch", "a new index key renames every scope")
            val deleted = changes.mapNotNull { (it as? CredChange.DeleteScope)?.scope }
            val renewed = changes.mapNotNull { change -> (change as? CredChange.NewKey)?.let { it.scope to it.key } }.toMap()
            if (!input.scopes.map { it.scope }.containsAll(deleted + renewed.keys)) refuse("mismatch")
            val counter = held.counter + 1uL
            gone += given.keys
            keys += CredKeyToGrant(CredGrantType.INDEX, null, null, next.kid, counter)
            val pins = mutableListOf<CredDirectoryPin>()
            for (state in input.scopes.filter { it.scope !in deleted }) {
                val scopeHmac = scopeHmac(next.key, state.scope)
                val key = renewed[state.scope] ?: state.key
                val stored = state.rows.associateBy { rowOf(it.row.statement).nameHmac }
                val entries = manifestOf(state.manifest.statement).entries.map { entry ->
                    val row = stored[entry.nameHmac] ?: refuse("mismatch", "a new index key renames every row")
                    val name = nameHmac(next.key, scopeHmac, row.nameC1)
                    val value = seal(key, open(state.key.key, state.key.kid, row.valueC1))
                    val sealed = CredRow(account, input.signer, scopeHmac, key.kid, name, entry.version, digest(value), digest(row.nameC1))
                    rows += CredCommitRow(state.scope, scopeHmac, name, value, row.nameC1, statement(CredStatement.Row(sealed)))
                    CredManifestEntry(name, entry.version, sealed.ctHash)
                }
                val manifest = statement(CredStatement.Manifest(CredManifest(account, input.signer, scopeHmac, key.kid, counter, entries)))
                manifests += manifest
                pins += CredDirectoryPin(scopeHmac, counter, statementHash(manifest), key.kid)
                keys += CredKeyToGrant(CredGrantType.SCOPE, state.scope, scopeHmac, key.kid, counter)
            }
            if (rows.size > mostRows) refuse("too_large")
            return statement(CredStatement.Directory(CredDirectory(account, input.signer, counter, next.kid, pins.sortedBy { it.scopeHmac })))
        }

        private fun write(input: CredCommitInput, changes: List<CredChange>): ByteArray {
            val held = input.directory?.let { directoryOf(it.statement) }
            if (held == null && input.floor.counter != 0uL) refuse("counter_refused")
            if (held != null && input.floor != CredFloor(held.counter, statementHash(input.directory!!.statement)))
                refuse("mismatch", "a floor that isn't the directory's")
            val counter = (held?.counter ?: 0uL) + 1uL
            val pins = held?.entries.orEmpty().associateByTo(LinkedHashMap()) { it.scopeHmac }
            val scopes = LinkedHashMap<String, Scope>()
            for (state in input.scopes) {
                scopes[scopeHmac(input.index.key, state.scope)] = Scope(state.scope, state.key, manifestOf(state.manifest.statement), state.rows)
            }
            if (held == null) keys += CredKeyToGrant(CredGrantType.INDEX, null, null, input.index.kid, counter)
            fun given(scope: CredScope): Pair<String, Scope> {
                val scopeHmac = scopeHmac(input.index.key, scope)
                return scopeHmac to (scopes[scopeHmac] ?: refuse("malformed", "a scope the commit wasn't given"))
            }
            fun put(scopeHmac: String, into: Scope, reference: String, content: CredContent, version: ULong) {
                val name = nameHmac(input.index.key, scopeHmac, reference)
                val value = seal(into.key, content)
                val row = CredRow(account, input.signer, scopeHmac, into.key.kid, name, version, digest(value), digest(reference))
                rows += CredCommitRow(into.scope, scopeHmac, name, value, reference, statement(CredStatement.Row(row)))
                into.entries[name] = CredManifestEntry(name, version, row.ctHash)
                into.touched = true
            }
            for (change in changes) {
                when (change) {
                    is CredChange.AddScope -> {
                        val scopeHmac = scopeHmac(input.index.key, change.scope)
                        if (scopeHmac in pins || scopeHmac in scopes) refuse("malformed", "a scope the directory holds")
                        scopes[scopeHmac] = Scope(change.scope, change.key, null, emptyList())
                        keys += CredKeyToGrant(CredGrantType.SCOPE, change.scope, scopeHmac, change.key.kid, counter)
                        routine = false
                    }
                    is CredChange.Put -> {
                        val (scopeHmac, into) = given(change.scope)
                        val name = nameHmac(input.index.key, scopeHmac, change.reference)
                        val old = into.entries[name]
                        val was = into.stored[name]?.let { open(into.key.key, into.key.kid, it.valueC1) as? CredContent.Connection }
                        val now = change.content as? CredContent.Connection
                        fun known(row: CredContent.Connection?) = if (MobileMcpServer.name(change.reference) == null) row?.publicFields
                            else row?.let { (it.publicFields + it.secretFields).filter { field -> field.name != "off" }.toSet() }
                        if (old == null || was == null || known(was) != known(now)) routine = false
                        put(scopeHmac, into, change.reference, change.content, (old?.version ?: 0uL) + 1uL)
                    }
                    is CredChange.Delete -> {
                        val (scopeHmac, from) = given(change.scope)
                        from.entries.remove(nameHmac(input.index.key, scopeHmac, change.reference)) ?: refuse("not_listed")
                        from.touched = true
                        routine = false
                    }
                    is CredChange.DeleteScope -> {
                        val scopeHmac = scopeHmac(input.index.key, change.scope)
                        pins.remove(scopeHmac) ?: refuse("malformed", "a scope the directory doesn't hold")
                        scopes.remove(scopeHmac)
                        routine = false
                    }
                    is CredChange.NewKey -> {
                        val (scopeHmac, into) = given(change.scope)
                        val old = into.key
                        into.key = change.key
                        for (entry in into.entries.values.toList()) {
                            val stored = into.stored[entry.nameHmac] ?: refuse("malformed", "a row the new key seals again wasn't given")
                            put(scopeHmac, into, stored.nameC1, open(old.key, old.kid, stored.valueC1), entry.version)
                        }
                        into.touched = true
                        keys += CredKeyToGrant(CredGrantType.SCOPE, change.scope, scopeHmac, change.key.kid, counter)
                        routine = false
                    }
                    is CredChange.NewIndexKey -> error("rename")
                    is CredChange.Names -> {
                        val (scopeHmac, into) = given(CredScope(CredScopeKind.GLOBAL, null))
                        val old = into.entries[nameHmac(input.index.key, scopeHmac, NAMES)]
                        put(scopeHmac, into, NAMES, CredContent.Names(change.list), (old?.version ?: 0uL) + 1uL)
                        routine = false
                    }
                    is CredChange.Tools -> {
                        val (scopeHmac, into) = given(CredScope(CredScopeKind.GLOBAL, null))
                        val name = nameHmac(input.index.key, scopeHmac, TOOLS)
                        val old = into.entries[name]
                        val stored = into.stored[name]?.let { open(into.key.key, into.key.kid, it.valueC1) as CredContent.Tools }?.tools
                        if (old != null && stored == null) refuse("malformed", "the committed agent tools weren't given")
                        fun words(tools: CredAgentTools?) = (tools?.tools.orEmpty() + tools?.rules.orEmpty())
                            .filter { it.name != null || it.text != null }.map { listOf(it.id, it.name, it.command, it.text) }
                        if (!words(stored).containsAll(words(change.tools))) routine = false
                        put(scopeHmac, into, TOOLS, CredContent.Tools(change.tools), (old?.version ?: 0uL) + 1uL)
                    }
                    is CredChange.RemoveSessions -> {
                        val (scopeHmac, from) = given(change.scope)
                        val name = nameHmac(input.index.key, scopeHmac, change.reference)
                        val entry = from.entries[name] ?: refuse("not_listed")
                        val stored = from.stored[name] ?: refuse("malformed", "a row whose sessions change wasn't given")
                        val content = open(from.key.key, from.key.kid, stored.valueC1)
                        fun kept(sessions: List<String>) = sessions - change.sessions.toSet()
                        val (left, next) = when (content) {
                            is CredContent.Value -> kept(content.sessions).let { it to content.copy(sessions = it) }
                            is CredContent.Connection -> kept(content.sessions).let { it to content.copy(sessions = it) }
                            is CredContent.Names, is CredContent.Tools -> refuse("malformed")
                        }
                        if (left.isEmpty()) {
                            from.entries.remove(name)
                            from.touched = true
                        } else {
                            put(scopeHmac, from, stored.nameC1, next, entry.version + 1uL)
                        }
                    }
                }
            }
            for ((scopeHmac, scope) in scopes) {
                if (!scope.touched) continue
                val manifest = statement(CredStatement.Manifest(CredManifest(account, input.signer, scopeHmac, scope.key.kid, counter,
                    scope.entries.values.toList())))
                manifests += manifest
                pins[scopeHmac] = CredDirectoryPin(scopeHmac, counter, statementHash(manifest), scope.key.kid)
            }
            return statement(CredStatement.Directory(CredDirectory(account, input.signer, counter, input.index.kid,
                pins.values.sortedBy { it.scopeHmac })))
        }

        override fun confirmation() = if (routine) CredConfirmation.ROUTINE else CredConfirmation.FRESH
        override fun deletedRows() = emptyList<CredDeletedRow>()
        override fun deletedScopes() = gone
        override fun directory() = directory
        override fun size() = 0u
        override fun grants() = keys
        override fun manifests() = manifests
        override fun rows() = rows
        override fun statements() = rows.map { it.statement } + manifests + listOf(directory)

        override fun signRequests() = statements().map {
            SignRequest(keyId, if (routine) SigningPurpose.CREDENTIALS_ROUTINE else SigningPurpose.CREDENTIALS, !routine, "stand-in", it, null)
        }

        override fun finish(signatures: List<ByteArray>): List<CredSigned> {
            val statements = statements()
            if (signatures.size != statements.size) refuse("malformed")
            return statements.zip(signatures).map { (statement, signature) ->
                if (!signature.contentEquals(sign(statement))) refuse("bad_signature")
                CredSigned(statement, signature)
            }
        }
    }
}

/** Key sets as a custodian exports them. */
internal object CredentialKeySets {
    fun key(kid: String, byte: Int) = MobileCredentialKey(kid, ByteArray(32) { byte.toByte() })

    /** Global's key and [repos] repo scopes whose ids are [idBytes] bytes, every kid distinct. */
    fun sample(repos: Int = 0, idBytes: Int = 32, used: List<String>? = null): MobileCredentialKeySet {
        fun key(number: Int) = key("%08x".format(number), number % 251)
        val scopes = listOf(MobileCredentialScopeRecord("global", null, key(1))) + (0 until repos).map { number ->
            val name = "github.com/agora-build/" + "%04d".format(number)
            MobileCredentialScopeRecord("repo", name + "x".repeat(idBytes - name.length), key(number + 2))
        }
        return MobileCredentialKeySet.of(key(0), scopes, used ?: (listOf(key(0).kid) + scopes.map { it.key.kid }))
    }
}

/**
 * Signs as the stand-in core checks. [summaries] are the owner's confirmations, which [cancel] refuses; [routine] counts
 * the statements signed with none.
 */
internal class CredentialTestSigner(val keyId: String = "mgr-1-key") : MobileCredentialSigning {
    val summaries = mutableListOf<MobileCredentialSummary>()
    var signed = 0
    var routine = 0
    var cancel = false

    override suspend fun sign(requests: List<SignRequest>, summary: MobileCredentialSummary): List<ByteArray> {
        summaries += summary
        if (cancel) throw MobileCredentialFailure(MobileCredentialFailure.CANCELLED)
        return requests.map { ask ->
            check(ask.purpose == SigningPurpose.CREDENTIALS && ask.freshConfirmation && ask.keyId == keyId && ask.bodyJson == null)
            signed += 1
            CredentialStandIn.sign(ask.input)
        }
    }

    override suspend fun signRoutine(requests: List<SignRequest>): List<ByteArray> = requests.map { ask ->
        check(ask.purpose == SigningPurpose.CREDENTIALS_ROUTINE && !ask.freshConfirmation && ask.keyId == keyId && ask.bodyJson == null)
        routine += 1
        CredentialStandIn.sign(ask.input)
    }
}

internal class CredentialMemoryStorage : MobileCredentialKeystoreStorage {
    var data: ByteArray? = null

    override fun read() = data
    override fun write(data: ByteArray) { this.data = data }

    fun keystore(): MobileCredentialKeystore = checkNotNull(MobileCredentialKeystore.decode(checkNotNull(data)))
}

internal class CredentialHostReadFailure(val code: String) : Exception(code)

/**
 * The Station's manager routes in memory, with the relay's commit rules as far as the custodian meets them: a
 * compare-and-swap on the directory, a rising counter, each manifest its pin, each listed name a row, grants only to
 * certified devices.
 */
internal class CredentialMemoryStation(private val core: CredentialStandIn) : MobileCredentialStation {
    /** `CONFLICT` and `TOO_LARGE` refuse a commit with nothing applied; `SLOW` holds one before it is weighed. */
    enum class Fault { CONFLICT, APPLY_THEN_LOSE, LOSE_BEFORE_APPLY, APPLY_THEN_CONFLICT, TOO_LARGE, SLOW }

    class Grant(val grant: CredGrant, val key: ByteArray)

    class Held(val directory: MobileCredentialSigned?, val manifests: Map<String, MobileCredentialSigned>,
        val rows: Map<String, Map<String, MobileCredentialRowWire>>)

    var directory: MobileCredentialSigned? = null
    var manifests = mapOf<String, MobileCredentialSigned>()
    var rows = mapOf<String, Map<String, MobileCredentialRowWire>>()
    val grants = mutableListOf<Grant>()
    val certificates = mutableMapOf<String, MobileCredentialCertificate>()
    val fetchLog = mutableListOf<MobileCredentialFetch>()
    val faults = ArrayDeque<Fault>()
    val commitBodies = mutableListOf<ByteArray>()
    /** How often grants were sent by themselves, outside a commit. */
    var grantUploads = 0
    /** Runs as a commit arrives, before it is weighed (another write landing first, say). */
    var beforeCommit: (() -> Unit)? = null
    /** Runs as a host's certificate arrives. */
    var beforeDevice: (() -> Unit)? = null

    var held: Held
        get() = Held(directory, manifests, rows)
        set(value) {
            directory = value.directory
            manifests = value.manifests
            rows = value.rows
        }

    val directoryStatement: CredDirectory? get() = directory?.let { core.directoryOf(it.statement) }

    fun manifest(scope: String): CredManifest? = manifests[scope]?.let { core.manifestOf(it.statement) }

    private fun failure(reason: String, status: Int? = null, detail: String = "") = MobileCredentialStationFailure(reason, status, detail)

    private fun conflict(detail: String) = failure(MobileCredentialStationFailure.CONFLICT, detail = detail)

    private fun invalid(detail: String) = failure(MobileCredentialStationFailure.REFUSED, 400, detail)

    private fun hash(signed: MobileCredentialSigned) = core.statementHash(signed.statement)

    override suspend fun state(genesis: String) = MobileCredentialState(directory, manifests)

    override suspend fun rows(genesis: String, scope: String, names: List<String>) = rows[scope].orEmpty().filterKeys { it in names }

    override suspend fun commit(genesis: String, body: ByteArray): MobileCredentialFloorRecord {
        commitBodies += body
        val fault = faults.removeFirstOrNull()
        if (fault == Fault.SLOW) delay(50)
        beforeCommit?.invoke()
        when (fault) {
            Fault.CONFLICT -> throw conflict("refused by a test")
            Fault.LOSE_BEFORE_APPLY -> throw failure(MobileCredentialStationFailure.UNAVAILABLE)
            Fault.TOO_LARGE -> throw failure(MobileCredentialStationFailure.TOO_LARGE)
            else -> {}
        }
        val answer = apply(JSONObject(String(body)))
        if (fault == Fault.APPLY_THEN_LOSE) throw failure(MobileCredentialStationFailure.UNAVAILABLE)
        if (fault == Fault.APPLY_THEN_CONFLICT) throw conflict("the directory moved on; read it again")
        return answer
    }

    private fun apply(body: JSONObject): MobileCredentialFloorRecord {
        if (MobileCredentialWire.names(body) != setOf("v", "base", "directory", "manifests", "rows", "grants")) throw invalid("invalid")
        val signed = MobileCredentialSigned.parse(body.get("directory"))
        val next = core.directoryOf(signed.statement)
        val held = directoryStatement
        if ((if (body.isNull("base")) null else body.getString("base")) != directory?.let(::hash))
            throw conflict("the directory moved on; read it again")
        if (next.counter <= (held?.counter ?: 0uL)) throw conflict("the directory counter must rise")
        val newManifests = LinkedHashMap<String, MobileCredentialSigned>()
        val list = body.getJSONArray("manifests")
        for (index in 0 until list.length()) {
            val manifest = MobileCredentialSigned.parse(list.get(index))
            val scope = core.manifestOf(manifest.statement).scopeHmac
            if (next.entries.none { it.scopeHmac == scope && it.manifestHash == hash(manifest) }) throw invalid("a manifest that isn't its directory's pin")
            newManifests[scope] = manifest
        }
        for (pin in next.entries) {
            if (pin.scopeHmac !in newManifests && manifests[pin.scopeHmac]?.let(::hash) != pin.manifestHash)
                throw conflict("a pin names a manifest this Station doesn't hold")
        }
        val sent = HashMap<String, MutableMap<String, MobileCredentialRowWire>>()
        val wires = body.getJSONArray("rows")
        for (index in 0 until wires.length()) {
            val wire = wires.getJSONObject(index)
            val row = MobileCredentialSigned.parse(wire.get("row"))
            val parsed = core.rowOf(row.statement)
            if (parsed.scopeHmac !in newManifests) throw invalid("a row that isn't its manifest entry")
            sent.getOrPut(parsed.scopeHmac) { mutableMapOf() }[parsed.nameHmac] = MobileCredentialRowWire(row, wire.getString("value"), wire.getString("name"))
        }
        val newRows = rows.toMutableMap()
        for ((scope, manifest) in newManifests) {
            newRows[scope] = core.manifestOf(manifest.statement).entries.associate { entry ->
                entry.nameHmac to (sent[scope]?.get(entry.nameHmac) ?: rows[scope]?.get(entry.nameHmac)
                    ?: throw invalid("a manifest lists a name with no row"))
            }
        }
        val checked = checkGrants(body.getJSONArray("grants"), next.counter)
        directory = signed
        manifests = manifests + newManifests
        rows = newRows.filterKeys { scope -> next.entries.any { it.scopeHmac == scope } }
        if (held != null) grants.removeAll { grant ->
            if (grant.grant.grantType == CredGrantType.INDEX) return@removeAll grant.grant.kid == held.indexKid && held.indexKid != next.indexKid
            val old = held.entries.firstOrNull { it.scopeHmac == grant.grant.scopeHmac }
            val now = next.entries.firstOrNull { it.scopeHmac == grant.grant.scopeHmac }
            old != null && now != null && grant.grant.kid == old.kid && old.kid != now.kid
        }
        upsert(checked)
        return MobileCredentialFloorRecord(next.counter, hash(signed))
    }

    private fun checkGrants(wires: JSONArray, newest: ULong): List<Grant> = (0 until wires.length()).map { index ->
        val wire = wires.getJSONObject(index)
        val grant = core.grantOf(MobileCredentialSigned.parse(wire.get("signed")).statement)
        val certificate = certificates[grant.deviceId] ?: throw conflict("grant: no certificate")
        if (!certificate.certificate.statement.contentEquals(grant.devicePub)) throw conflict("grant: device_pub")
        if (!checkNotNull(MobileCredentialWire.base64(wire.get("encapped_key"))).contentEquals(grant.devicePub)) throw invalid("grant: encapped_key")
        if (grant.dirCounter > newest) throw conflict("grant: dir_counter")
        Grant(grant, checkNotNull(MobileCredentialWire.base64(wire.get("ciphertext"))))
    }

    private fun upsert(checked: List<Grant>) {
        for (grant in checked) {
            grants.removeAll {
                it.grant.deviceId == grant.grant.deviceId && it.grant.grantType == grant.grant.grantType &&
                    it.grant.scopeHmac == grant.grant.scopeHmac && it.grant.kid == grant.grant.kid
            }
            grants += grant
        }
    }

    override suspend fun grants(genesis: String, body: ByteArray) {
        grantUploads += 1
        val held = directoryStatement ?: throw invalid("invalid")
        upsert(checkGrants(JSONObject(String(body)).getJSONArray("grants"), held.counter))
    }

    override suspend fun devices(genesis: String) = certificates.toMap()

    override suspend fun putDevice(genesis: String, device: String, body: ByteArray) {
        beforeDevice?.invoke()
        val stored = JSONObject(String(body)).put("host_trust_gen", 1).put("uploaded_at", 1)
        stored.remove("v")
        val certificate = MobileCredentialCertificate.parse(stored)
        if (certificates[device]?.certificate?.statement?.contentEquals(certificate.certificate.statement) == false)
            grants.removeAll { it.grant.deviceId == device }
        certificates[device] = certificate
    }

    override suspend fun fetches(genesis: String, after: ULong?) = MobileCredentialFetchPage(fetchLog.filter { it.seq > (after ?: 0uL) }, null)

    /** A named value as [device] reads it. */
    fun hostValue(name: String, scope: CredScope = MobileCredentialScope.global, device: String = "dev-1"): String =
        (hostRead(scope, name, device) as? CredContent.Value)?.value ?: throw CredentialHostReadFailure("not_a_value")

    /** What a host does: the keys of its grants at the directory's kids, then the row opened with its scope's. */
    fun hostRead(scope: CredScope, reference: String, device: String = "dev-1"): CredContent {
        val held = directoryStatement ?: throw CredentialHostReadFailure("no_directory")
        val current = grants.filter { grant ->
            grant.grant.deviceId == device && if (grant.grant.grantType == CredGrantType.INDEX) grant.grant.kid == held.indexKid
                else held.entries.any { it.scopeHmac == grant.grant.scopeHmac && it.kid == grant.grant.kid }
        }
        val index = current.firstOrNull { it.grant.grantType == CredGrantType.INDEX }?.key ?: throw CredentialHostReadFailure("no_index_grant")
        val scopeHmac = core.scopeHmac(index, scope)
        val nameHmac = core.nameHmac(index, scopeHmac, reference)
        val row = rows[scopeHmac]?.get(nameHmac) ?: throw CredentialHostReadFailure("not_found")
        val parsed = core.rowOf(row.row.statement)
        val key = current.firstOrNull { it.grant.scopeHmac == scopeHmac && it.grant.kid == parsed.kid }?.key
            ?: throw CredentialHostReadFailure("no_scope_grant")
        val content = core.openValue(key, CredTextBinding(parsed.account, scopeHmac, parsed.kid, nameHmac, parsed.version), reference,
            scope, checkNotNull(row.value))
        fetchLog += MobileCredentialFetch((fetchLog.size + 1).toULong(), device, scopeHmac, nameHmac, parsed.version,
            1_800_000_000_000uL, 1_800_000_000_000uL + fetchLog.size.toULong(), 1uL)
        return content
    }
}
