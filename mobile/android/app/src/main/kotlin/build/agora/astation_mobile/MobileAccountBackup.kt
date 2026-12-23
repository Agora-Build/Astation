package build.agora.astation_mobile

import java.security.MessageDigest
import java.security.SecureRandom
import org.json.JSONObject
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.AppKeyProvider
import uniffi.atem_client_ffi.BackupStep
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KBackupInfo
import uniffi.atem_client_ffi.KBackupWriter
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.PublicKeyData
import uniffi.atem_client_ffi.RecoveryKitHandle
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.openKBackup
import uniffi.atem_client_ffi.parseKBackup
import uniffi.atem_client_ffi.sealKBackup

internal object MobileAccountBackup {
    /** The writer gave up: its checkpoint can't finish, so a rotation settles its saved key ([MobileKeyRing.settle]). */
    const val BACKUP_FAILED = "backup_failed"

    private fun keyId(key: ByteArray) = MessageDigest.getInstance("SHA-256").digest(key)
        .take(4).joinToString("") { "%02x".format(it) }

    fun sameCommit(left: KBackupInfo?, right: KBackupInfo?): Boolean {
        if (left == null || right == null) return left == null && right == null
        return left.blobVersion == right.blobVersion && left.backupHash == right.backupHash && left.kids == right.kids &&
            left.recoveryKey.alg == right.recoveryKey.alg && left.recoveryKey.raw.contentEquals(right.recoveryKey.raw)
    }

    fun matchesKey(state: JSONObject, log: MembershipLog): Boolean {
        if (state.has("restore_kit") || state.optBoolean("joined")) return false // Membership keys alone do not establish this host's encryption policy.
        val backup = log.kBackup()
        // Earlier phone-created lists had no backup or locally retained data key.
        if (!state.has("off_backup")) return backup == null
        val saved = state.getJSONObject("off_backup")
        if (backup == null || saved.opt("verified_hash") != backup.backupHash) return false
        val key = MobileDeviceEnrollment.bytes(saved.getString("key"), 32)
        return try { backup.kids == listOf(keyId(key)) && backup.recoveryKey.raw.contentEquals(log.recoveryKey().raw) }
        finally { key.fill(0) }
    }

    // The caller owns the returned key buffers and clears them after export checks or handoff.
    fun currentKeys(state: JSONObject, log: MembershipLog, kit: RecoveryKitHandle, envelope: String?): List<AccountKey> {
        require(kit.accountId() == log.accountId() && kit.genesisHash() == log.genesisHash() &&
            kit.recoveryKey().raw.contentEquals(log.recoveryKey().raw))
        val backup = log.kBackup()
        if (backup == null) {
            require(envelope == null && !state.has("restore_kit") && !state.has("off_backup") && log.head().seq == 1uL)
            return emptyList()
        }
        val info = parseKBackup(requireNotNull(envelope))
        require(sameCommit(info, backup) && backup.recoveryKey.raw.contentEquals(kit.recoveryKey().raw))
        val opened = openKBackup(envelope, kit)
        try {
            val kept = mutableListOf<AccountKey>()
            try {
                if (state.has("restore_kit")) {
                    val rows = state.getJSONArray("restore_keys")
                    for (i in 0 until rows.length()) {
                        val row = rows.getJSONObject(i)
                        kept += AccountKey(row.getString("kid"), MobileDeviceEnrollment.bytes(row.getString("key"), 32))
                    }
                } else {
                    val bytes = MobileDeviceEnrollment.bytes(state.getJSONObject("off_backup").getString("key"), 32)
                    kept += AccountKey(keyId(bytes), bytes)
                }
                checkOpened(backup.kids, opened, kept)
            } finally { kept.forEach { it.k.fill(0) } }
            return opened
        } catch (failure: Throwable) {
            opened.forEach { it.k.fill(0) }
            throw failure
        }
    }

    /**
     * What a `k_backup` listing [kids] opened to: its current key must be the one its kid names, whatever this phone
     * kept. [kept] (the restore's keys, or the setup's first key) must be well formed and match the opened keys while
     * still listed; a rotation drops old ones.
     */
    fun checkOpened(kids: List<String>, opened: List<AccountKey>, kept: List<AccountKey>) {
        require(opened.isNotEmpty() && opened.map { it.kid }.sorted() == kids.sorted())
        val byId = opened.associateBy { it.kid }
        require(keyId(requireNotNull(byId[kids.first()]).k) == kids.first())
        require(kept.isNotEmpty() && kept.map { it.kid }.toSet().size == kept.size)
        for (key in kept) {
            require(keyId(key.k) == key.kid)
            byId[key.kid]?.let { require(key.k.contentEquals(it.k)) }
        }
    }

    suspend fun prepare(state: JSONObject, log: MembershipLog, kit: RecoveryKitHandle, identity: MobileDeviceIdentity,
        auth: MobileAccountAuth, owner: String, now: () -> HostClock, check: () -> Unit, confirm: suspend () -> Boolean) {
        check()
        require(log.frozen() == null && kit.accountId() == log.accountId() && kit.genesisHash() == log.genesisHash() &&
            log.recoveryKey().raw.contentEquals(kit.recoveryKey().raw))
        val saved = if (state.has("off_backup")) state.getJSONObject("off_backup") else {
            require(log.kBackup() == null)
            val key = ByteArray(32).also(SecureRandom()::nextBytes)
            try { JSONObject().put("key", MobileDeviceEnrollment.text(key)) }
            finally { key.fill(0) }
        }
        fun persist() { identity.homeCheckpoint(auth.config.station, state.put("off_backup", saved)) }
        if (!state.has("off_backup")) persist()
        val raw = MobileDeviceEnrollment.bytes(saved.getString("key"), 32)
        try {
            val key = AccountKey(keyId(raw), raw)
            if (log.kBackup() == null) {
                require(!saved.has("verified_hash"))
                write(saved, log, listOf(key), emptyList(), kit.recoveryKey(), identity.deviceId, auth, owner, now, check, { body, list ->
                    if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
                    check()
                    identity.initialBackupSigner(body, list, key.kid, kit)
                }, ::persist)
                state.put("membership", log.storedJson())
                persist()
            }
            val backup = requireNotNull(log.kBackup())
            require(backup.kids == listOf(key.kid) && backup.recoveryKey.raw.contentEquals(kit.recoveryKey().raw) &&
                (!saved.has("verified_hash") || saved.get("verified_hash") == backup.backupHash))
            val envelope = canonicalJson(auth.accountBackup(owner, log.genesisHash(), backup.blobVersion).second.toString())
            check()
            val info = parseKBackup(envelope)
            require(info.backupHash == backup.backupHash && info.blobVersion == backup.blobVersion &&
                info.kids == backup.kids && info.recoveryKey.raw.contentEquals(kit.recoveryKey().raw))
            val opened = openKBackup(envelope, kit)
            try { require(opened.size == 1 && opened[0].kid == key.kid && opened[0].k.contentEquals(raw)) }
            finally { opened.forEach { it.k.fill(0) } }
            saved.remove("writer")
            saved.remove("writer_list")
            saved.put("verified_hash", backup.backupHash)
            persist()
        } finally { raw.fill(0) }
    }

    /** The setup's first key once its `k_backup` verified. The caller clears it. */
    fun firstKey(state: JSONObject): AccountKey? {
        val saved = state.optJSONObject("off_backup")?.takeIf { it.has("verified_hash") } ?: return null
        val raw = MobileDeviceEnrollment.bytes(saved.getString("key"), 32)
        return AccountKey(keyId(raw), raw)
    }

    /**
     * Publishes a `k_backup` sealing [keys] (the first is current) to [recoveryKey] through a [KBackupWriter] whose
     * checkpoint lives in [saved] (`writer`, `writer_list`), persisted before each step, so a restart resumes it. [sign]
     * gets the body and the writer's list at signing. [pruned]: kids of the newest `k_backup` left out on purpose (trailing
     * ones an `on` retired). On return [log] has the committed entry.
     */
    suspend fun write(saved: JSONObject, log: MembershipLog, keys: List<AccountKey>, pruned: List<String>,
        recoveryKey: PublicKeyData, device: String, auth: MobileAccountAuth, owner: String, now: () -> HostClock, check: () -> Unit,
        sign: suspend (String, MembershipLog) -> AppKeyProvider, persist: () -> Unit) {
        val genesis = log.genesisHash()
        val resumed = saved.has("writer")
        val original = if (resumed) MembershipLog.fromStored(log.accountId(), genesis, saved.getString("writer_list"), now())
            else log.snapshot()
        original.use { list ->
            require(log.entries().take(list.entries().size) == list.entries())
            // An earlier build's state, which resume refuses, is never resent: it fails, so the caller settles it.
            val writer = if (resumed) runCatching { KBackupWriter.resume(saved.getString("writer")) }
                .getOrElse { throw MobileDeviceIdentityFailure(BACKUP_FAILED) }
                else KBackupWriter.start(list, keys.map { it.kid }, pruned, emptyList(), recoveryKey, device)
            writer.use {
                var step = if (resumed) writer.restart() else writer.step()
                var steps = 0
                while (step !is BackupStep.Done) {
                    check()
                    if (step is BackupStep.Failed) {
                        // The writer re-bases on another manager's newer k_backup and stops when it lacks that one's key.
                        if (list.kBackup()?.backupHash != log.kBackup()?.backupHash) throw MobileKeyRotationError.Superseded()
                        throw MobileDeviceIdentityFailure(BACKUP_FAILED)
                    }
                    require(++steps <= 128)
                    saved.put("writer_list", list.storedJson()).put("writer", requireNotNull(writer.preparedJson()))
                    persist()
                    step = when (val next = step) {
                        // Exactly the writer's kids, in its order: it re-bases them on the newest committed k_backup.
                        is BackupStep.Seal -> writer.sealed(list, sealKBackup(log.accountId(), genesis, next.blobVersion, recoveryKey,
                            next.kids.map { kid -> keys.firstOrNull { it.kid == kid } ?: throw MobileKeyRotationError.KeysMissing() }),
                            now().wallMs)
                        is BackupStep.Sign -> {
                            val provider = sign(next.bodyJson, list)
                            check()
                            writer.sign(provider, device)
                        }
                        is BackupStep.Put -> {
                            val entry = JSONObject(saved.getString("writer")).getJSONObject("writer")
                                .getJSONObject("prepared").getJSONObject("signed")
                            val (status, reply) = auth.accountBackup(owner, genesis, next.blobVersion, next.bytes, canonicalJson(entry.toString()))
                            check()
                            val occupied = if (status == 409) MobileDeviceEnrollment.number(reply, "max_occupied").toULong() else null
                            require(occupied == null || occupied >= next.blobVersion)
                            writer.putReply(list, occupied)
                        }
                        is BackupStep.Append -> {
                            val conflict = auth.appendManagerEntry(owner, genesis, next.request)
                            check()
                            if (conflict == null) writer.appendStored(list, now(), now().wallMs) else {
                                val head = conflict.getJSONObject("head")
                                writer.appendConflict(list, LogHead(MobileDeviceEnrollment.number(head, "seq").toULong(),
                                    head.getString("hash")), entries(conflict), conflict.get("more") as Boolean, now(), now().wallMs)
                            }
                        }
                        is BackupStep.Fetch -> {
                            val page = auth.managerEntries(owner, genesis, next.after)
                            check()
                            writer.fetched(list, entries(page), page.get("more") as Boolean, now(), now().wallMs)
                        }
                        else -> throw MobileDeviceIdentityFailure("backup_incomplete")
                    }
                }
                val records = list.entries()
                val pinned = log.entries()
                require(records.take(pinned.size) == pinned && log.extend(records.drop(pinned.size), now()).stop == null)
            }
        }
    }

    private fun entries(page: JSONObject): List<String> {
        val array = page.getJSONArray("entries")
        require(array.length() <= 64)
        return (0 until array.length()).map { canonicalJson(array.getJSONObject(it).toString()) }
    }
}

/**
 * K rotation v2's keys in the home checkpoint: `key_ring`, every key the last rotation this phone committed left
 * listed, and `key_rotation`, a rotation's new key from before anything is signed until its `k_backup` commits or is
 * dropped, with the writer's checkpoint. Neither holds anything a host reported.
 */
internal object MobileKeyRing {
    const val KEY = "key_ring"
    const val PENDING = "key_rotation"

    /** Copies of the ring's keys for [genesis]. The caller clears them. */
    fun keys(state: JSONObject, genesis: String): List<AccountKey> {
        val rows = state.optJSONObject(KEY)?.takeIf { it.opt("genesis") == genesis }?.optJSONObject("keys") ?: return emptyList()
        return rows.keys().asSequence().mapNotNull { kid ->
            MobileManagerCoding.bytes(rows.getString(kid), 32)?.let { AccountKey(kid, it) }
        }.toList()
    }

    fun install(state: JSONObject, genesis: String, keys: List<AccountKey>) {
        val rows = JSONObject()
        keys.forEach { rows.put(it.kid, MobileManagerCoding.text(it.k)) }
        state.put(KEY, JSONObject().put("genesis", genesis).put("keys", rows))
    }

    /** A rotation's saved new key: [kids] are the `k_backup`'s, new first; [replaces] the newest one's when it began. */
    class Pending(val value: JSONObject) {
        val key: ByteArray get() = requireNotNull(MobileManagerCoding.bytes(value.getString("key"), 32))
        val kids: List<String> get() = strings("kids")
        val replaces: List<String> get() = strings("replaces")

        /** The rotation goes on while the newest `k_backup` lists [listed]: the one it replaces, or its own. */
        fun goesOn(listed: List<String>): Boolean = listed == replaces || listed == kids

        private fun strings(name: String) = value.getJSONArray(name).let { array -> (0 until array.length()).map(array::getString) }
    }

    fun pending(state: JSONObject, genesis: String): Pending? =
        state.optJSONObject(PENDING)?.takeIf { it.opt("genesis") == genesis }?.let(::Pending)

    /**
     * Ends the saved rotation, with its writer's checkpoint, when it can't commit any more (a newer `k_backup`, or the
     * writer failed). A new key the newest `k_backup` ([listed]) names committed here first and joins the ring with
     * [held], this phone's listed keys; any other was never used and is dropped. True when the kept key is current, so
     * the caller marks it committed.
     */
    fun settle(state: JSONObject, genesis: String, listed: List<String>, held: List<AccountKey>): Boolean {
        val saved = pending(state, genesis) ?: return false
        state.remove(PENDING)
        val key = saved.key
        try {
            val kid = MobileKeyRotation.kid(key)
            if (kid !in listed) return false
            install(state, genesis, listOf(AccountKey(kid, key)) + held.filter { it.kid != kid && it.kid in listed })
            return listed.first() == kid
        } finally { key.fill(0) }
    }

    fun begin(state: JSONObject, genesis: String, key: ByteArray, kids: List<String>, replaces: List<String>): Pending {
        val value = JSONObject().put("genesis", genesis).put("key", MobileManagerCoding.text(key))
            .put("kids", org.json.JSONArray(kids)).put("replaces", org.json.JSONArray(replaces))
        state.put(PENDING, value)
        return Pending(value)
    }
}
