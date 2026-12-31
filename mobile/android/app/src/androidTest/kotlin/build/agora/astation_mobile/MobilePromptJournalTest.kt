package build.agora.astation_mobile

import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.File
import java.util.UUID
import javax.crypto.spec.SecretKeySpec
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class MobilePromptJournalTest {
    private val directory = File(ApplicationProvider.getApplicationContext<android.content.Context>().noBackupFilesDir, "journal-test")
    private val key = SecretKeySpec(ByteArray(32) { it.toByte() }, "AES")
    private var locked = false

    @After fun remove() { directory.deleteRecursively() }

    private fun open() = MobilePromptJournal.open(directory, "a".repeat(64), key) { locked }

    @Test fun whatALockedPhoneCantSaveIsSavedLater() {
        val process = UUID.randomUUID().toString()
        val digest = MobilePromptJournal.digest("Test a restore.")
        open().use { journal ->
            val first = journal.newRecord("ses-aaaaaaaaaaaa", process, digest)
            locked = true
            journal.save(first)
            assertEquals(first, journal[first.id])
            assertFalse(File(directory, "${"a".repeat(64)}.bin").exists())
            locked = false
            journal.save(journal.newRecord("ses-aaaaaaaaaaaa", process, digest))
        }
        open().use { assertEquals(2, it.unresolved().size) }
    }

    @Test fun aCommandThatNeverArrivedCanBeConfirmedAgain() {
        val process = UUID.randomUUID().toString()
        val command = open().use { journal ->
            journal.newRecord("ses-aaaaaaaaaaaa", process, MobilePromptJournal.digest("!ls")).copy(once = true).also(journal::save)
        }
        open().use { journal ->
            assertEquals("after the app was closed too", command, journal[command.id])
            assertEquals(false, journal[command.id]?.goesAgain(false))
            journal.neverArrived(listOf(command.id))
            assertEquals("refused", journal[command.id]?.status)
        }
    }

    @Test fun anAnswerThatNeverArrivedCanBeGivenAgain() {
        val process = UUID.randomUUID().toString()
        val digest = MobilePromptJournal.digest("answer")
        open().use { journal ->
            val answer = journal.newRecord("ses-aaaaaaaaaaaa", process, digest).copy(kind = "approval", subject = process)
            val taken = journal.newRecord("ses-aaaaaaaaaaaa", process, digest).copy(kind = "approval", subject = process, status = "accepted", updatedAt = 1)
            val message = journal.newRecord("ses-aaaaaaaaaaaa", process, digest)
            listOf(answer, taken, message).forEach(journal::save)
            journal.neverArrived(listOf(answer.id, taken.id, message.id, "unknown"))
            assertEquals(listOf("refused", "accepted", "pending"), listOf(answer, taken, message).map { journal[it.id]?.status })
        }
    }
}
