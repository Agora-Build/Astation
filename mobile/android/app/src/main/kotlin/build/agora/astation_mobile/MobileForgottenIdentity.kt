package build.agora.astation_mobile

import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest

/**
 * Forgetting a removed device's identity: its record goes before its keys, so the keys never go while the record can
 * still load. A marker naming the record (its digest), written first, outlives a failed or rolled-back delete, and the
 * next open finishes the forget. Plain files, apart from AndroidKeyStore and AtomicFile, so JVM tests run it.
 */
internal class MobileForgottenIdentity(
    private val record: File, private val syncDirectory: () -> Unit, private val deleteKeys: () -> Unit,
) {
    private val marker = File(record.path + ".forgotten")
    // AtomicFile's record and its backup; a `.new` file is an unfinished write, never a record.
    private val copies = listOf(record, File(record.path + ".bak"))

    fun forget(saved: ByteArray) {
        FileOutputStream(marker).use { it.write(digest(saved)); it.fd.sync() }
        syncDirectory()
        dropRecord()
        deleteKeys()
    }

    /**
     * Before a record loads. True when no record is left and keys beside it are a forget's leftovers: a record the
     * marker names is dropped first. A record it doesn't name is a newer device's, and the stale marker goes.
     */
    fun settle(): Boolean {
        if (!marker.exists()) return false
        val named = marker.readBytes()
        val present = copies.filter { it.exists() }
        if (present.isNotEmpty() && present.none { digest(it.readBytes()).contentEquals(named) }) {
            clear()
            return false
        }
        if (present.isNotEmpty()) {
            dropRecord()
            deleteKeys()
        }
        return true
    }

    /** A new record is stored: the marker no longer applies. */
    fun clear() {
        if (marker.delete()) syncDirectory()
    }

    private fun dropRecord() {
        (copies + File(record.path + ".new")).forEach { it.delete() }
        syncDirectory()
        if (copies.any { it.exists() }) throw MobileDeviceIdentityFailure("storage")
    }

    private fun digest(bytes: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(bytes)
}
