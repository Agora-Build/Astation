package build.agora.astation_mobile

import android.system.Os
import android.system.OsConstants
import android.util.AtomicFile
import java.io.Closeable
import java.io.DataInputStream
import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONArray
import org.json.JSONObject
import uniffi.atem_client_ffi.canonicalJson

/** One live writer per phone identity, device list, host and trust generation. */
internal class MobilePromptJournal private constructor(private val file: AtomicFile, private val key: SecretKey,
    private val scope: ByteArray, private val lockFile: RandomAccessFile, private val locked: () -> Boolean) : Closeable {

    data class Record(val id: String, val session: String, val process: String, val digest: String,
        val status: String = "pending", val detail: String? = null, val updatedAt: Long? = null,
        val controller: String? = null, val epoch: Long? = null,
        val kind: String = "prompt", val subject: String? = null,
        /** A `!` command: the owner confirms each try, so it never goes again by itself. */
        val once: Boolean = false) {
        /** The device whose control stopped it. */
        val holder get() = if (status == "takeoverRequired" && controller != null && epoch != null) MobileController(controller, epoch) else null
        val final get() = status in setOf("completed", "outcome_unknown", "rejected", "refused", "takeoverRequired")
        /** A prompt goes again while it has no answer. After a refusal, only once the files are back or its owner
         * takes over: the host has nothing of it then. */
        fun goesAgain(takeover: Boolean) = !once && updatedAt == null && when (status) {
            "pending" -> true
            "takeoverRequired" -> takeover
            "refused" -> detail == "files_not_ready"
            else -> false
        }
        fun result(): Map<String, Any?> = mapOf("requestId" to id,
            "status" to if (status == "refused" || status == "takeoverRequired") "rejected" else status, "detail" to detail)
        fun json() = JSONObject().put("id", id).put("session", session).put("process", process).put("digest", digest)
            .put("status", status).put("detail", detail).put("updated", updatedAt).put("controller", controller).put("epoch", epoch)
            .put("kind", kind).put("subject", subject).put("once", true.takeIf { once })
    }

    private var records = linkedMapOf<String, Record>()
    var lastLaunch: MobileLaunchReceipt? = null
        private set
    private var writable = true
    operator fun get(id: String) = records[id]
    fun forTarget(session: String, process: String) = records.values.filter { it.session == session && it.process == process }
    fun unresolved() = records.values.filterNot { it.final }

    companion object {
        private const val limit = 4_194_304
        /** [key] can't be used while the phone is [locked]. */
        fun open(directory: File, slot: String, key: SecretKey, locked: () -> Boolean): MobilePromptJournal {
            require(MobileDeviceEnrollment.hash(slot))
            check(directory.isDirectory || directory.mkdirs() || directory.isDirectory)
            val lock = RandomAccessFile(File(directory, "$slot.lock"), "rw")
            try {
                check(lock.channel.tryLock() != null)
                val journal = MobilePromptJournal(AtomicFile(File(directory, "$slot.bin")), key, slot.toByteArray(), lock, locked)
                journal.load()
                return journal
            } catch (failure: Exception) { lock.close(); throw failure }
        }
        fun digest(text: String) = digest(JSONObject().put("text", text))
        fun digest(payload: JSONObject): String = MessageDigest.getInstance("SHA-256")
            .digest(canonicalJson(payload.toString()).toByteArray())
            .joinToString("") { "%02x".format(it) }
    }

    private fun load() {
        if (!file.baseFile.exists() && !File(file.baseFile.path + ".bak").exists()) return
        val encrypted = file.openRead().use { input ->
            val size = input.channel.size()
            require(size in 29L..(limit + 28).toLong())
            ByteArray(size.toInt()).also { DataInputStream(input).readFully(it) }
        }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, encrypted, 0, 12))
        cipher.updateAAD(scope)
        val bytes = cipher.doFinal(encrypted, 12, encrypted.size - 12)
        try {
            val saved = JSONObject(MobileTokenValidator.utf8(bytes))
            val rows = saved.getJSONArray("requests")
            require(saved.getInt("version") == 1 && rows.length() <= 4096)
            if (saved.has("launch")) lastLaunch = MobileLaunchReceipt.read(saved.getJSONObject("launch"))
            repeat(rows.length()) { i ->
                val row = rows.getJSONObject(i)
                val record = Record(row.getString("id"), row.getString("session"), row.getString("process"),
                    row.getString("digest"), row.getString("status"), row.opt("detail") as? String,
                    (row.opt("updated") as? Number)?.toLong(), row.opt("controller") as? String, (row.opt("epoch") as? Number)?.toLong(),
                    if (row.has("kind")) row.getString("kind") else "prompt", row.opt("subject") as? String,
                    once = row.optBoolean("once"))
                require(MobileHostPairing.uuid(record.id) && MobileHostPairing.uuid(record.process) && MobileDeviceEnrollment.hash(record.digest)
                    && record.session.isNotEmpty() && (record.final || record.status in listOf("pending","accepted","executing"))
                    && when (record.kind) {
                        "prompt" -> record.subject == null
                        "interrupt", "stop", "model" -> record.subject == null && record.status != "takeoverRequired"
                        "approval", "approval_rule_revoke" -> !record.subject.isNullOrEmpty() && record.status != "takeoverRequired"
                        else -> false
                    }
                    && (record.status != "takeoverRequired" || (record.controller != null && record.epoch != null))
                    && records.put(record.id, record) == null)
            }
        } finally { bytes.fill(0) }
    }

    fun save(record: Record) {
        check(writable)
        if (records[record.id] == record) return
        val next = LinkedHashMap(records)
        next[record.id] = record
        persist(next, lastLaunch, record.id)
    }

    /** The host doesn't know these requests, so an answer or a `!` command among them never arrived. Its owner can give it
     * again then. */
    fun neverArrived(ids: List<String>) = ids.mapNotNull(::get).filter { (it.kind == "approval" || it.once) && it.status == "pending" }
        .forEach { save(it.copy(status = "refused")) }

    fun saveLaunch(receipt: MobileLaunchReceipt) {
        check(writable)
        val before = lastLaunch
        if (before == receipt) return
        if (before == null || before.id != receipt.id) {
            require(before?.pending != true && receipt.status == "pending")
        } else {
            require(before.pending && receipt.status != "pending")
            require(before.session == null || (before.session == receipt.session && before.process == receipt.process))
        }
        persist(LinkedHashMap(records), receipt, null)
    }

    fun retryRefusedLaunch(id: String) {
        check(writable)
        val previous = requireNotNull(lastLaunch)
        require(previous.id == id && previous.status == "refused")
        persist(LinkedHashMap(records), previous.copy(status = "pending", refusalCode = null), null)
    }

    fun saveLaunchReport(report: MobileLaunchReport) {
        check(writable)
        val previous = requireNotNull(lastLaunch)
        require(previous.id == report.requestId)
        if (previous.report != report) persist(LinkedHashMap(records), previous.copy(report = report), null)
    }

    private fun persist(next: LinkedHashMap<String, Record>, launch: MobileLaunchReceipt?, changedPrompt: String?) {
        fun serialize() = JSONObject().put("version", 1)
            .put("launch", launch?.json())
            .put("requests", JSONArray(next.values.map { it.json() })).toString().toByteArray()
        var bytes = serialize()
        while (next.size > 4096 || bytes.size > limit) {
            bytes.fill(0)
            val old = next.values.firstOrNull { it.final && it.id != changedPrompt } ?: error("Unresolved receipt limit reached")
            next.remove(old.id)
            bytes = serialize()
        }
        // Saved with the next change after that.
        if (locked()) {
            bytes.fill(0)
            records = next
            lastLaunch = launch
            return
        }
        try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, key)
            cipher.updateAAD(scope)
            val encrypted = cipher.iv + cipher.doFinal(bytes)
            val output = file.startWrite()
            try {
                output.write(encrypted)
                output.fd.sync()
                file.finishWrite(output)
            } catch (failure: Exception) { file.failWrite(output); throw failure }
            val directory = Os.open(requireNotNull(file.baseFile.parent), OsConstants.O_RDONLY, 0)
            try { Os.fsync(directory) } finally { Os.close(directory) }
            check(file.openRead().use { it.readBytes().contentEquals(encrypted) })
            records = next
            lastLaunch = launch
        } catch (failure: Exception) {
            writable = false
            throw failure
        } finally { bytes.fill(0) }
    }

    fun newRecord(session: String, process: String, digest: String) =
        Record(UUID.randomUUID().toString(), session, process, digest)

    override fun close() { writable = false; lockFile.close() }
}
