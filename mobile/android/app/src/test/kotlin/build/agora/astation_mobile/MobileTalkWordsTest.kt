package build.agora.astation_mobile

import build.agora.astation_mobile.MobileTalkWords.Speaking
import build.agora.astation_mobile.MobileTalkWords.Words
import java.util.Base64
import java.util.UUID
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** The twin of `RemoteTalkWordsTests`. */
class MobileTalkWordsTest {
    private val words = MobileTalkWords()

    @Test fun aMessageInOnePart() {
        assertEquals(Words(true, 1, "哪"), words.add(said("user", 1, "哪")[0]))
        assertEquals(Words(false, 1, "Two tests fail."), words.add(said("assistant", 1, "Two tests fail.")[0]))
    }

    @Test fun partsOutOfOrder() {
        val parts = said("assistant", 2, "屏幕旋转测试主要检查应用在设备从纵向切换到横向时", parts = 4)
        assertNull(words.add(parts[2]))
        assertNull(words.add(parts[0]))
        assertNull("the same part again doesn't make it whole", words.add(parts[0]))
        assertNull(words.add(parts[3]))
        assertEquals(Words(false, 2, "屏幕旋转测试主要检查应用在设备从纵向切换到横向时"), words.add(parts[1]))
    }

    @Test fun aMissingPartLosesOnlyItsOwnMessage() {
        val broken = said("user", 1, "The first words, never whole", parts = 3)
        assertNull(words.add(broken[0]))
        assertNull(words.add(broken[1]))
        assertEquals(Words(true, 1, "The first words, whole now"), words.add(said("user", 1, "The first words, whole now")[0]))
        // Nor do such messages pile up: by the time its last part comes, it is gone.
        for (turn in 2..9) assertNull(words.add(said("user", turn, "Another broken one", parts = 2)[0]))
        assertNull(words.add(broken[2]))
    }

    @Test fun twoTurnsAtOnce() {
        val first = said("user", 1, "Is it tested?", parts = 2)
        val second = said("user", 2, "And on the phones?", parts = 2)
        assertNull(words.add(first[0]))
        assertNull(words.add(second[0]))
        assertEquals(Words(true, 2, "And on the phones?"), words.add(second[1]))
        assertEquals(Words(true, 1, "Is it tested?"), words.add(first[1]))
    }

    @Test fun anEarlierTextThatComesLateDoesNotReplaceTheNewer() {
        assertEquals(Words(true, 3, "那个，让 Claude 先"), words.add(said("user", 3, "那个，让 Claude 先", at = 200)[0]))
        assertNull(words.add(said("user", 3, "那个", at = 100)[0]))
        assertEquals(Words(true, 3, "那个。让 Claude 先 transcribe 一下"),
            words.add(said("user", 3, "那个。让 Claude 先 transcribe 一下", at = 300)[0]))
        assertEquals(Words(false, 3, "好的，"), words.add(said("assistant", 3, "好的，", at = 100)[0]))
    }

    @Test fun whetherTheVoiceSpeaks() {
        assertEquals(Speaking(true), words.add(chunks(mapOf("object" to "message.state", "state" to "speaking", "turn_id" to 1))[0]))
        assertEquals(Speaking(false), words.add(chunks(mapOf("object" to "message.state", "state" to "silent", "turn_id" to 1))[0]))
    }

    @Test fun whatIsLeftOut() {
        assertNull(words.add(said("user", 1, " ")[0]))
        assertNull("the app's own news isn't the user's words", words.add(said("user", 1, "[Claude answered] yes, send it")[0]))
        assertNull(words.add(chunks(mapOf("object" to "message.metrics", "latency_ms" to 12))[0]))
        for (broken in listOf("", "a|1|1", "a|0|1|e30=", "a|2|1|e30=", "a|1|???|e30=", "a|1|999999|e30=", "a|1|1|no base64", "a|1|1|e30="))
            assertNull(broken, words.add(broken.toByteArray()))
        assertNull(words.add(byteArrayOf(0xff.toByte(), 0xfe.toByte(), 0x7c)))
    }
}

/** A message as Agora sends it. */
internal fun said(who: String, turn: Int, text: String, at: Long = 0, parts: Int = 1) = chunks(
    mapOf("object" to "$who.transcription", "turn_id" to turn, "text" to text, "send_ts" to at, "final" to false), parts)

internal fun chunks(message: Map<String, Any>, parts: Int = 1): List<ByteArray> {
    val text = Base64.getEncoder().encodeToString(JSONObject(message).toString().toByteArray())
    val id = UUID.randomUUID().toString().take(8)
    val size = (text.length + parts - 1) / parts
    return (0 until parts).map { "$id|${it + 1}|$parts|${text.drop(it * size).take(size)}".toByteArray() }
}
