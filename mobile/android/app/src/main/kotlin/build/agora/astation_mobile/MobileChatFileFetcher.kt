package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.security.MessageDigest

/**
 * Gets a message's file from its agent's host when this phone doesn't have it, one at a time. Losing the host doesn't stop
 * it. The twin of the Mac's and the iPhone's `ChatFileFetcher`. All operations run on the UI thread.
 */
internal class MobileChatFileFetcher(private val pictures: MobileChatPictures, private val pieceBytes: Int, private val now: () -> Long,
    /** More of the file is here. */
    private val progressed: (id: String, percent: Int) -> Unit) {

    enum class Outcome(val wire: String) {
        /** [MobileChatPictures] has it. */
        HERE("here"),
        STOPPED("stopped"),
        /** The host doesn't have it any more, as it was sent. */
        NOT_FOUND("notFound"),
        /** The host isn't connected. */
        AWAY("away"),
        /** Twice it wasn't the file that was sent. */
        DAMAGED("damaged")
    }

    /** The host's answer. [data] is Base64. */
    class Piece(val file: String, val offset: Long, val data: String)

    private class Fetch(val file: MobileSentFile, val target: MobileChatTarget, val done: (Outcome) -> Unit) {
        val digest = file.digest.orEmpty()
        /** The connection the pieces were asked for on. */
        var attachment: String? = null
        /** Where the pieces start that the host hasn't sent yet, by the message's ID. */
        val waiting = mutableMapOf<String, Long>()
        /** The next piece. Null after one that has to be asked for again: first the others come. */
        var next: Long? = null
        var heardAt = 0L
        var notBefore = 0L
        var isSecondTry = false
    }

    /** What has come of a file, in [MobileChatPictures.parts]. It stays until the app closes, and the next try goes on from
     * there. */
    private class Part {
        var received = 0L
        val hash: MessageDigest = MessageDigest.getInstance("SHA-256")
    }

    private companion object {
        const val WINDOW = 2
        const val PATIENCE = 20_000L
    }

    private var fetch: Fetch? = null
    /** By the file's digest. */
    private val parts = mutableMapOf<String, Part>()
    private var shown: Pair<String, Int>? = null

    /** Takes the place of the file that is on its way. [through] is the host's connection, if there is one now. */
    fun get(file: MobileSentFile, target: MobileChatTarget, through: MobileChatFileHost?, done: (Outcome) -> Unit) {
        stop()
        val next = Fetch(file, target, done)
        fetch = next
        if (pictures.keep(file)) end(Outcome.HERE)
        else if (file.digest == null) end(Outcome.NOT_FOUND)
        else if (file.size == 0L) {
            // There is nothing to ask for, and another try wouldn't change it.
            next.isSecondTry = true
            take(next, ByteArray(0), 0)
        } else if (through?.attachment == null) end(Outcome.AWAY)
        else {
            show(next)
            advance(through)
        }
    }

    /** What has come stays for the next try. */
    fun stop() = end(Outcome.STOPPED)

    /** Another account is on this phone, or none. */
    fun clear() {
        stop()
        parts.clear()
        pictures.parts.deleteRecursively()
    }

    /** Asks for the next pieces, if the file is on this host. */
    fun advance(through: MobileChatFileHost) {
        val fetch = fetch?.takeIf { it.target.host == through.host } ?: return
        val attachment = through.attachment ?: return
        if (!through.runs(fetch.target)) { end(Outcome.NOT_FOUND); return }
        if (fetch.attachment != attachment || now() - fetch.heardAt >= PATIENCE) {
            fetch.attachment = attachment
            fetch.waiting.clear()
        }
        if (fetch.waiting.isEmpty()) {
            fetch.next = parts[fetch.digest]?.received ?: 0
            fetch.heardAt = now()
        }
        while (now() >= fetch.notBefore && fetch.waiting.size < WINDOW) {
            val offset = fetch.next?.takeIf { it < fetch.file.size } ?: return
            val id = through.getFile(fetch.target, fetch.file.id, offset)
            if (id == null) { fetch.notBefore = now() + 1_000; return }
            fetch.waiting[id] = offset
            fetch.next = offset + pieceBytes
        }
    }

    /** The host's answer to [MobileChatFileHost.getFile]: a piece, or the code of its refusal. */
    fun answered(asked: String, reply: Piece?, code: String?, through: MobileChatFileHost) {
        val fetch = fetch ?: return
        val offset = fetch.waiting.remove(asked) ?: return
        fetch.heardAt = now()
        if (reply != null) {
            val piece = try { Base64.decode(reply.data, Base64.NO_WRAP) } catch (_: IllegalArgumentException) { null }
            val isDue = reply.file == fetch.file.id && reply.offset == offset &&
                piece?.size?.toLong() == minOf(pieceBytes.toLong(), fetch.file.size - offset)
            if (isDue && piece != null) take(fetch, piece, offset) else again(fetch)
        } else if (code == "busy") {
            fetch.next = null
            if (fetch.waiting.isEmpty()) fetch.notBefore = now() + 1_000
        } else end(Outcome.NOT_FOUND)
        advance(through)
    }

    private fun take(fetch: Fetch, piece: ByteArray, offset: Long) {
        val part = parts.getOrPut(fetch.digest, ::Part)
        // The one before it is still to come, and then this one again.
        if (offset != part.received) { fetch.next = null; return }
        val file = File(pictures.parts, fetch.digest)
        try { write(piece, file, offset) } catch (_: IOException) { again(fetch); return }
        part.hash.update(piece)
        part.received += piece.size
        if (part.received < fetch.file.size) { show(fetch); return }
        val digest = part.hash.digest().joinToString("") { "%02x".format(it) }
        if (digest != fetch.digest || !pictures.keep(fetch.file, file)) { again(fetch); return }
        drop(fetch.digest)
        end(Outcome.HERE)
    }

    private fun write(piece: ByteArray, file: File, offset: Long) {
        if (offset == 0L) {
            pictures.parts.mkdirs()
            file.writeBytes(piece)
        } else {
            // It would make a new one.
            if (!file.isFile) throw IOException()
            RandomAccessFile(file, "rw").use {
                it.seek(offset)
                it.write(piece)
            }
        }
    }

    /** What came isn't the file that was sent. It goes, and the file comes once more. */
    private fun again(fetch: Fetch) {
        if (fetch.isSecondTry) { end(Outcome.DAMAGED); return }
        drop(fetch.digest)
        fetch.isSecondTry = true
        fetch.waiting.clear()
        show(fetch)
    }

    private fun drop(digest: String) {
        parts.remove(digest)
        File(pictures.parts, digest).delete()
    }

    private fun show(fetch: Fetch) {
        val come = fetch.file.id to ((parts[fetch.digest]?.received ?: 0) * 100 / fetch.file.size).toInt()
        if (shown == come) return
        shown = come
        progressed(come.first, come.second)
    }

    private fun end(outcome: Outcome) {
        val ended = fetch ?: return
        fetch = null
        shown = null
        if ((outcome == Outcome.NOT_FOUND || outcome == Outcome.DAMAGED) && ended.file.digest != null) drop(ended.digest)
        ended.done(outcome)
    }
}
