package build.agora.astation_mobile

import java.security.MessageDigest
import java.security.SecureRandom
import org.json.JSONObject
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.BackupStep
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.KBackupInfo
import uniffi.atem_client_ffi.KBackupWriter
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.RecoveryKitHandle
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.openKBackup
import uniffi.atem_client_ffi.parseKBackup
import uniffi.atem_client_ffi.sealKBackup

internal object MobileAccountBackup {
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
            require(opened.isNotEmpty() && opened.map { it.kid }.sorted() == backup.kids.sorted())
            val byId = opened.associateBy { it.kid }
            if (state.has("restore_kit")) {
                val retained = state.getJSONArray("restore_keys")
                require(retained.length() in 1..opened.size)
                val seen = mutableSetOf<String>()
                for (i in 0 until retained.length()) {
                    val row = retained.getJSONObject(i)
                    val kid = row.getString("kid")
                    require(seen.add(kid))
                    val bytes = MobileDeviceEnrollment.bytes(row.getString("key"), 32)
                    try { require(bytes.contentEquals(byId.getValue(kid).k)) } finally { bytes.fill(0) }
                }
            } else {
                val bytes = MobileDeviceEnrollment.bytes(state.getJSONObject("off_backup").getString("key"), 32)
                try { require(bytes.contentEquals(byId.getValue(keyId(bytes)).k)) }
                finally { bytes.fill(0) }
            }
            return opened
        } catch (failure: Throwable) {
            opened.forEach { it.k.fill(0) }
            throw failure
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
                publish(saved, log, kit, identity, auth, owner, key, now, check, confirm, ::persist)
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

    private suspend fun publish(saved: JSONObject, log: MembershipLog, kit: RecoveryKitHandle,
        identity: MobileDeviceIdentity, auth: MobileAccountAuth, owner: String, key: AccountKey,
        now: () -> HostClock, check: () -> Unit, confirm: suspend () -> Boolean, persist: () -> Unit) {
        val genesis = log.genesisHash()
        val resumed = saved.has("writer")
        val original = if (resumed) MembershipLog.fromStored(log.accountId(), genesis, saved.getString("writer_list"), now())
            else log.snapshot()
        original.use { list ->
            require(log.entries().take(list.entries().size) == list.entries())
            val writer = if (resumed) KBackupWriter.resume(saved.getString("writer"))
                else KBackupWriter.start(list, listOf(key.kid), kit.recoveryKey(), identity.deviceId)
            writer.use {
                var step = if (resumed) writer.restart() else writer.step()
                var steps = 0
                while (step !is BackupStep.Done) {
                    check()
                    require(++steps <= 128 && step !is BackupStep.Failed)
                    saved.put("writer_list", list.storedJson()).put("writer", requireNotNull(writer.preparedJson()))
                    persist()
                    step = when (val next = step) {
                        is BackupStep.Seal -> writer.sealed(list, sealKBackup(log.accountId(), genesis,
                            next.blobVersion, kit.recoveryKey(), listOf(key)), now().wallMs)
                        is BackupStep.Sign -> {
                            if (!confirm()) throw MobileDeviceIdentityFailure("confirmation_required")
                            check()
                            writer.sign(identity.initialBackupSigner(next.bodyJson, list, key.kid, kit), identity.deviceId)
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
