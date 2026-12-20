package build.agora.astation_mobile

import java.io.File
import java.nio.file.Files
import org.junit.Assert.*
import org.junit.Test

class MobileForgottenIdentityTest {
    private val directory: File = Files.createTempDirectory("forgotten").toFile().apply { deleteOnExit() }
    private val record = File(directory, "scope.bin")
    private val saved = byteArrayOf(1, 2, 3)
    private var keyDeletes = 0
    private val identity = MobileForgottenIdentity(record, syncDirectory = {}, deleteKeys = {
        assertFalse("keys go only once the record can't load", record.exists() || File(record.path + ".bak").exists())
        keyDeletes++
    })

    @Test
    fun theRecordAndItsBackupGoBeforeTheKeys() {
        record.writeBytes(saved)
        File(record.path + ".bak").writeBytes(saved)
        identity.forget(saved)
        assertFalse(record.exists())
        assertEquals(1, keyDeletes)
        assertTrue("nothing left: setup may replace leftover keys", identity.settle())
    }

    @Test
    fun aRecordThatWontGoKeepsItsKeysAndTheNextOpenFinishes() {
        record.mkdirs()
        File(record, "pinned").writeBytes(saved)
        try { identity.forget(saved); fail("the record is still there") }
        catch (failure: MobileDeviceIdentityFailure) { assertEquals("storage", failure.reason) }
        assertEquals(0, keyDeletes)

        // The same record back after the delete, as a rolled-back unlink leaves it.
        File(record, "pinned").delete()
        record.delete()
        record.writeBytes(saved)
        assertTrue(identity.settle())
        assertFalse(record.exists())
        assertEquals(1, keyDeletes)
    }

    @Test
    fun aNewerRecordClearsTheMarkerAndKeepsItsKeys() {
        record.writeBytes(saved)
        identity.forget(saved)
        record.writeBytes(byteArrayOf(9, 9))
        assertFalse(identity.settle())
        assertTrue(record.exists())
        assertEquals(1, keyDeletes)
        assertFalse(identity.settle())
    }
}
