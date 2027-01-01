package build.agora.astation_mobile

import build.agora.astation_mobile.MobileChatFileFetcher.Outcome
import com.google.crypto.tink.subtle.Base64
import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import uniffi.atem_client_ffi.CredSigned

class MobileChatFilesTest {
    @get:Rule val folder = TemporaryFolder()

    private companion object {
        const val PIECE = 98_304
        const val LIMIT = 52_428_800L
        val target = MobileChatTarget("genie", 3, "ses-aaaaaaaaaaaa", "11111111-1111-4111-8111-111111111111")
    }

    /** A host that takes files and gives them back: it answers the file operations and keeps the bytes. */
    private class Host(val pictures: MobileChatPictures) : MobileChatFileHost {
        class Asked(val id: String, val op: String, val file: String, val size: Long = 0, val offset: Long = 0, val piece: ByteArray? = null)
        class Prompt(val request: String, val text: String, val files: List<String>, val takeover: Boolean)
        class Run(val request: String, val text: String, val command: CredSigned, val takeover: MobileController?)

        var time = 0L
        val renamed = mutableListOf<Pair<String, String>>()
        val progress = mutableListOf<Int>()
        var changes = 0
        val gotten = mutableListOf<Int>()
        val fetcher = MobileChatFileFetcher(pictures, PIECE, { time }) { _, percent -> gotten += percent }
        val sender = MobileChatFileSender(PIECE, { time }, fetcher, { old, new ->
            renamed += old to new
            pictures.rename(old, new)
        }, { changes++ }, { progress += it.percent })
        val message get() = sender.messages.first()

        override val host = target.host
        override var attachment: String? = "attachment-1"
        var running = true
        var working = false
        /** The pieces the connection still takes. */
        var room = Int.MAX_VALUE
        val asked = mutableListOf<Asked>()
        val prompts = mutableListOf<Prompt>()
        val records = mutableMapOf<String, MobilePromptJournal.Record>()
        val stored = mutableMapOf<String, ByteArray>()
        private val sizes = mutableMapOf<String, Long>()
        private var read = 0
        var mostWaiting = 0

        private fun ask(op: String, file: String, size: Long = 0, offset: Long = 0, piece: ByteArray? = null) =
            Asked(UUID.randomUUID().toString(), op, file, size, offset, piece).also(asked::add).id

        override fun runs(target: MobileChatTarget) = running && target == Companion.target
        override fun works(target: MobileChatTarget) = working
        override fun openFile(target: MobileChatTarget, file: MobileChatFile): String? = ask("open", file.id, file.size)
        override fun putFile(target: MobileChatTarget, id: String, offset: Long, piece: ByteArray): String? =
            if (room-- > 0) ask("put", id, offset = offset, piece = piece) else null
        override fun dropFile(target: MobileChatTarget, id: String) { ask("drop", id) }
        override fun getFile(target: MobileChatTarget, id: String, offset: Long): String? =
            if (room-- > 0) ask("get", id, offset = offset) else null
        override fun submit(target: MobileChatTarget, request: String, text: String, files: List<String>, takeover: Boolean): Boolean {
            prompts += Prompt(request, text, files, takeover)
            became(request, "pending")
            return true
        }
        val runs = mutableListOf<Run>()
        var takesRuns = true
        override fun run(target: MobileChatTarget, request: String, text: String, command: CredSigned, takeover: MobileController?): Boolean {
            if (!takesRuns) return false
            runs += Run(request, text, command, takeover)
            became(request, "pending")
            return true
        }
        override fun request(id: String) = records[id]
        var menu = false
        var control: Boolean? = null
        /** What the menu's closing asked, with whether it took over. */
        val closing = mutableListOf<String>()
        override fun menuOpen(target: MobileChatTarget) = menu
        override fun controls(target: MobileChatTarget) = control
        var controller: MobileController? = null
        override fun controller(target: MobileChatTarget) = controller
        override fun takeControl(target: MobileChatTarget, takeover: Boolean) { closing += if (takeover) "take over" else "control" }
        override fun closeMenu(target: MobileChatTarget): String { closing += "close"; return "close-${closing.size}" }

        /** The open chat, with what the host sent and what was asked in it. */
        val packets = mutableListOf<JSONObject>()
        var anyway: String? = null
        /** The journal knows these. */
        val own = mutableSetOf<String>()
        lateinit var chat: MobileAgentChat
        private var sequence = 0
        fun opens(vararg waiting: String) {
            sequence = 0
            chat = MobileAgentChat(target.session, target.process, JSONObject(), { packets += JSONObject(it).getJSONObject("data") }, { time },
                MobileChatFileRows { null }, sender::arrived, object : MobileAgentChat.Waits {
                    override fun keeps(message: MobileAgentChat.Kept) = sender.keeps(message, target, message.request in own)
                    override fun keepsOnly(requests: List<String>, unsent: Boolean) = sender.keepsOnly(requests, target)
                    override fun answered(request: String, cancelled: Boolean) = sender.answeredBack(request, cancelled)
                    override fun sentAnyway(outcome: String) { anyway = outcome }
                })
            says("opened", "status" to JSONObject().put("state", "ready"), *(if (waiting.isEmpty()) emptyArray() else arrayOf("waiting" to JSONArray(waiting.toList()))))
        }
        fun says(op: String, vararg more: Pair<String, Any>) {
            val data = JSONObject(mapOf("v" to 1, "op" to op, "agentId" to target.session, "conversationId" to chat.conversation,
                "generation" to target.process, "sequence" to sequence++) + more)
            assertTrue(op, chat.receive(JSONObject().put("type", "agentChat").put("data", data).toString()))
            assertTrue("$op is known", chat.isOpen)
        }
        fun status(reason: String?, anyway: Boolean = false) = says("status", "state" to "ready",
            *(if (reason == null) emptyArray() else arrayOf("waiting" to JSONObject().put("n", 1).put("reason", reason).also { if (anyway) it.put("anyway", true) })))
        fun waits(request: String, text: String, vararg files: String) {
            says("waiting", "requestId" to request, "text" to text, "at" to 1, "files" to JSONArray(files.map {
                JSONObject().put("file_id", UUID.randomUUID().toString()).put("name", it).put("size", 10).put("media_type", "text/plain") }))
        }
        /** Sends a message that the host accepts and then keeps. */
        fun keep(text: String, files: List<MobileChatFile> = emptyList()): String {
            sender.send(text, files, target, this)
            answer()
            val request = prompts.last().request
            own += request
            became(request, "accepted")
            sender.advance(this)
            waits(request, text, *files.map { it.name }.toTypedArray())
            return request
        }
        fun rows(controls: Boolean = true, asked: Boolean = false) =
            MobileChatFileRows { null }.sending(sender.messages.filter { it.target == target }, chat, controls, asked)
        val cancels get() = packets.filter { it.getString("op") == "cancel" }.map { it.getString("requestId") }

        override fun kept(request: String) = chat.waiting.find { it.request == request }?.let { target to it }
        override fun openChat(target: MobileChatTarget) = if (this::chat.isInitialized && chat.isOpen) chat.conversation else null
        override fun askBack(target: MobileChatTarget, request: String): Boolean { chat.cancel(request); return true }

        fun became(request: String, status: String, detail: String? = null) {
            records[request] = MobilePromptJournal.Record(request, target.session, target.process, "digest", status, detail)
        }

        /** Answers what was asked since the last call, one message at a time, up to [limit]. */
        fun answer(limit: Int = Int.MAX_VALUE, refusing: String? = null) {
            var left = limit
            while (left-- > 0 && read < asked.size) {
                mostWaiting = maxOf(mostWaiting, asked.drop(read).count { it.op == "put" || it.op == "get" })
                val message = asked[read++]
                if (refusing != null) { refuse(message, refusing); continue }
                if (message.op == "get") { give(message); continue }
                when (message.op) {
                    "open" -> { sizes[message.file] = message.size; stored.putIfAbsent(message.file, ByteArray(0)) }
                    "put" -> {
                        val piece = requireNotNull(message.piece)
                        assertEquals(message.offset, stored.getValue(message.file).size.toLong())
                        assertTrue(piece.size <= PIECE)
                        stored[message.file] = stored.getValue(message.file) + piece
                    }
                    "drop" -> stored.remove(message.file)
                }
                val bytes = stored[message.file]?.size?.toLong()
                sender.answered(message.id, MobileChatFileSender.Received(message.file, bytes ?: 0, bytes == sizes[message.file]), null, this)
            }
        }

        fun refuse(message: Asked, code: String) {
            sender.answered(message.id, null, code, this)
            fetcher.answered(message.id, null, code, this)
        }

        fun give(message: Asked, file: String = message.file, offset: Long = message.offset, data: String = piece(message)) =
            fetcher.answered(message.id, MobileChatFileFetcher.Piece(file, offset, data), null, this)

        private fun piece(message: Asked) = stored.getValue(message.file).let { bytes ->
            Base64.encodeToString(bytes.copyOfRange(message.offset.toInt(), minOf(message.offset.toInt() + PIECE, bytes.size)), Base64.NO_WRAP)
        }

        fun reconnect() {
            read = asked.size
            attachment = "attachment-2"
            sender.advance(this)
        }

        fun count(op: String) = asked.count { it.op == op }
    }

    private val copies by lazy {
        MobileChatFileCopies(folder.root, LIMIT, { it.trim() },
            mapOf("txt" to "text/plain", "png" to "image/png", "jpg" to "image/jpeg")::get) { from, to ->
            val isApples = MobilePictureFiles.isApples(from.inputStream().use { it.readNBytes(12) })
            if (isApples) to.writeText("a jpeg")
            isApples
        }
    }

    private fun bytes(size: Int) = ByteArray(size) { (it * 31 + (it shr 8)).toByte() }
    private fun file(name: String, size: Int) = copies.copy(name, size.toLong(), null) { ByteArrayInputStream(bytes(size)) }
    private fun failed(reason: String) = MobileChatFileSender.State.Failed(reason)
    private fun refusal(action: () -> Unit) = assertThrows(MobileChatFileRefusal::class.java) { action() }.message

    @Test fun aFileIsReadWithItsNameTypeAndDigest() {
        val text = file("notes.txt", 0)
        assertEquals("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", text.digest)
        assertEquals("text/plain", text.mediaType)
        assertTrue(file("shot.PNG", 3).isPicture)
        assertEquals("application/octet-stream", file("core.unknownkind", 3).mediaType)
        assertEquals("what the other app says", "video/x-own", copies.copy("a.own", 3, "video/x-own") { ByteArrayInputStream(bytes(3)) }.mediaType)
        assertEquals("application/octet-stream", copies.copy("a.own", 3, "*/*") { ByteArrayInputStream(bytes(3)) }.mediaType)
    }

    @Test fun aFileThatIsTooBigIsNotCopied() {
        var read = 0L
        fun zeros(size: Long) = object : InputStream() {
            var left = size
            override fun read() = error("in parts only")
            override fun read(part: ByteArray, from: Int, count: Int): Int {
                if (left == 0L) return -1
                return minOf(left, count.toLong()).toInt().also { left -= it; read += it }
            }
        }
        val reason = "big.tar is too big. A file can have up to 50 MB."
        assertEquals(reason, refusal { copies.copy("big.tar", LIMIT + 1, null) { error("not opened") } })
        // The other app doesn't always say the size, or says a wrong one.
        assertEquals(reason, refusal { copies.copy("big.tar", null, null) { zeros(LIMIT * 4) } })
        assertTrue(read <= LIMIT + 65_536)
        assertEquals("nothing stays", 0, folder.root.list()?.size)
        assertEquals(LIMIT, copies.copy("big.tar", 1, null) { zeros(LIMIT) }.size)
    }

    @Test fun aFileThatCannotBeReadSaysSo() {
        assertEquals("a.bin can’t be read.", refusal { copies.copy("a.bin", null, null) { null } })
        assertEquals("a.bin can’t be read.", refusal { copies.copy("a.bin", null, null) { throw SecurityException() } })
        assertEquals(0, folder.root.list()?.size)
    }

    @Test fun anApplePictureGoesAsAJpeg() {
        val heic = byteArrayOf(0, 0, 0, 24) + "ftypheic".toByteArray() + bytes(40)
        for ((name, shown) in listOf("IMG_1.HEIC" to "IMG_1.jpg", "IMG_1" to "IMG_1.jpg", "wrong.jpg" to "wrong.jpg")) {
            val picture = copies.copy(name, null, "image/heic") { ByteArrayInputStream(heic) }
            assertEquals(shown, picture.name)
            assertEquals("image/jpeg", picture.mediaType)
            assertEquals("a jpeg", picture.file.readText())
        }
        assertEquals("the originals are gone", 3, folder.root.list()?.size)
        assertFalse(MobilePictureFiles.isApples("....ftypisom".toByteArray()))
        assertFalse(MobilePictureFiles.isApples("ftyp".toByteArray()))
    }

    @Test fun leftoversGo() {
        file("a.bin", 3)
        file("b.bin", 3)
        copies.removeLeftovers()
        assertEquals(0, folder.root.list()?.size)
    }

    @Test fun aSentPictureKeepsASmallCopy() {
        val pictures = kept()
        val picture = pictures.keep(file("shot.png", 10))
        val text = pictures.keep(file("notes.txt", 10))
        assertEquals("small", File(requireNotNull(pictures.path(picture.id))).readText())
        assertNull(pictures.path(text.id))
        pictures.rename(picture.id, "new")
        assertNull(pictures.path(picture.id))
        val now = System.currentTimeMillis()
        pictures.removeOld(now + 6 * 86_400_000L)
        assertNotNull(pictures.path("new"))
        pictures.removeOld(now + 8 * 86_400_000L)
        assertNull(pictures.path("new"))
        val unread = kept { null }.keep(file("odd.png", 10))
        assertNull("one this phone can't read", pictures.path(unread.id))
        assertEquals(760 to 380, MobilePictureFiles.fitted(1600, 800))
        assertEquals("never bigger", 100 to 50, MobilePictureFiles.fitted(100, 50))
        assertEquals(1 to 760, MobilePictureFiles.fitted(1, 9000))
    }

    private fun host() = Host(kept())

    private fun kept(small: (File) -> ByteArray? = { "small".toByteArray() }) =
        MobileChatPictures(folder.root, small)

    private val originals by lazy { File(folder.root, "chat-originals") }

    /** What another app is given, or the picture that Astation shows itself. */
    private fun MobileChatPictures.opened(id: String): Pair<Given?, String?> {
        var given: Given? = null
        val picture = open(id) { file, name, type -> given = Given(file, name, type) }
        return given to picture
    }
    private data class Given(val file: File, val name: String, val type: String)

    private val gone = "Original file not found"

    @Test fun aSentFileStaysToBeOpened() {
        val pictures = kept()
        val host = Host(pictures)
        val text = pictures.keep(file("notes.txt", 300_000))
        val shot = pictures.keep(file("shot.png", 10))
        assertEquals("moved, not copied", listOf("chat-originals", "chat-pictures", "chat-records"), folder.root.list()?.sorted())
        assertEquals("before it is sent", Given(text.file, "notes.txt", "text/plain") to null, pictures.opened(text.id))
        assertEquals(null to shot.file.path, pictures.opened(shot.id))

        host.sender.send("Look at these", listOf(text, shot), target, host)
        host.answer(1, refusing = "request_id_reused")
        host.answer()
        val sent = host.message.files
        assertNotEquals(text.id, sent.first().id)
        assertArrayEquals(bytes(300_000), host.stored[sent.first().id])
        host.sender.arrived(host.prompts.single().request)
        assertTrue(host.sender.messages.isEmpty())
        assertEquals(gone, refusal { pictures.opened(text.id) })
        val (given, _) = pictures.opened(sent.first().id)
        assertEquals("notes.txt", given?.name)
        assertArrayEquals("as it was sent", bytes(300_000), given?.file?.readBytes())

        val now = System.currentTimeMillis()
        pictures.removeOld(now + 6 * 86_400_000L)
        assertEquals(given, pictures.opened(sent.first().id).first)
        pictures.removeOld(now + 8 * 86_400_000L)
        for (file in sent) assertEquals(gone, refusal { pictures.opened(file.id) })
        for (kept in folder.root.listFiles().orEmpty()) assertEquals("nothing stays", 0, kept.list()?.size)
        for (other in listOf(UUID.randomUUID().toString(), "")) assertEquals("from another phone", gone, refusal { pictures.opened(other) })
    }

    @Test fun aFileThatIsNotSentLeavesNothing() {
        val pictures = kept()
        val shot = pictures.keep(file("shot.png", 10))
        val text = pictures.keep(file("notes.txt", 11))
        pictures.remove(shot.id)
        assertNull(pictures.path(shot.id))
        assertEquals(gone, refusal { pictures.opened(shot.id) })
        assertEquals(text.file, pictures.opened(text.id).first?.file)
        pictures.removeOriginals()
        assertEquals("signed out", gone, refusal { pictures.opened(text.id) })
        assertEquals(listOf("chat-pictures"), folder.root.list()?.toList())
    }

    @Test fun theSameFileIsHereOnce() {
        val pictures = kept()
        val notes = pictures.keep(file("notes.txt", 10))
        val again = pictures.keep(file("notes.txt", 10))
        val other = pictures.keep(file("copy.log", 10))
        assertEquals(listOf(notes.digest), originals.list()?.toList())
        assertEquals("sent from there too", setOf(File(File(originals, notes.digest), "notes.txt")), setOf(notes.file, again.file, other.file))
        assertEquals(listOf("chat-originals", "chat-records"), folder.root.list()?.sorted())
        assertEquals(notes.file, pictures.content(notes.digest))
        assertNull(pictures.content(file("else.txt", 11).digest))

        pictures.remove(notes.id)
        pictures.rename(other.id, "new")
        for (id in listOf(notes.id, other.id)) assertEquals(gone, refusal { pictures.opened(id) })
        assertEquals("notes.txt", pictures.opened(again.id).first?.name)
        pictures.remove(again.id)
        val left = pictures.opened("new").first
        assertEquals("its own name", "copy.log", left?.name)
        assertArrayEquals(bytes(10), left?.file?.readBytes())
        pictures.remove("new")
        assertEquals("with its last message", 0, originals.list()?.size)
        assertNull(pictures.content(notes.digest))
    }

    @Test fun aFileGoes7DaysAfterItsNewestMessage() {
        val pictures = kept()
        val old = pictures.keep(file("notes.txt", 10))
        val now = System.currentTimeMillis()
        val day = 86_400_000L
        for (kept in listOf(File(originals, old.digest), File(folder.root, "chat-records/${old.id}"))) assertTrue(kept.setLastModified(now - 5 * day))
        val new = pictures.keep(file("notes.txt", 10))
        pictures.removeOld(now + 3 * day)
        assertEquals(gone, refusal { pictures.opened(old.id) })
        assertEquals(new.file, pictures.opened(new.id).first?.file)
        pictures.removeOld(now + 8 * day)
        assertEquals(gone, refusal { pictures.opened(new.id) })
        assertEquals(0, originals.list()?.size)
    }

    @Test fun aMessageThatIsGivenUpTakesNoFileFromAnother() {
        val pictures = kept()
        val host = host()
        val sent = pictures.keep(file("notes.txt", 10))
        host.sender.send("text", listOf(pictures.keep(file("notes.txt", 10))), target, host)
        host.sender.clear()
        assertArrayEquals(bytes(10), pictures.opened(sent.id).first?.file?.readBytes())
    }

    @Test fun aFileOpensAsWhatItWasPickedAsWhenItsEndingSaysNothing() {
        val pictures = kept()
        for ((name, type) in listOf("report" to "application/pdf", "report.v2" to "application/pdf", "a.txt" to "text/plain")) {
            val file = pictures.keep(copies.copy(name, null, "application/pdf") { ByteArrayInputStream(bytes(3)) })
            assertEquals(name to type, pictures.opened(file.id).first?.let { it.name to it.type })
        }
    }

    @Test fun aNameIsNeverAPath() {
        val pictures = kept()
        for ((name, shown) in listOf("../../up.txt" to "up.txt", "/etc/hosts" to "hosts", ".." to "File", "." to "File", "" to "File", "a b.txt" to "a b.txt")) {
            val file = pictures.keep(copies.copy(name, null, null) { ByteArrayInputStream(bytes(3)) })
            assertEquals(File(File(originals, file.digest), shown), file.file)
            assertEquals(shown, pictures.opened(file.id).first?.name)
            pictures.remove(file.id)
        }
        assertEquals("nothing beside it", listOf("chat-originals", "chat-records"), folder.root.list()?.sorted())
    }

    @Test fun otherAppsReachOnlyTheseFolders() {
        val shared = Regex("path=\"([^\"]*)\"").findAll(File("src/main/res/xml/chat_file_paths.xml").readText()).map { it.groupValues[1] }
        assertEquals(listOf(MobileChatFilePicker.FOLDER + "/", MobileChatPictures.ORIGINALS + "/"), shared.toList())
    }

    @Test fun onlyFilesArePastedAsFiles() {
        assertTrue(MobileChatFilePicker.isFile(listOf("image/png")))
        assertTrue(MobileChatFilePicker.isFile(listOf("text/uri-list")))
        assertFalse(MobileChatFilePicker.isFile(listOf("text/plain", "text/html")))
        assertFalse(MobileChatFilePicker.isFile(emptyList()))
    }

    @Test fun theMessageGoesOnceTheHostHasEveryFile() {
        val host = host()
        val files = listOf(file("a.bin", 1_000_000), file("empty.txt", 0), file("c.png", PIECE))
        host.sender.send("Look at these", files, target, host)
        assertTrue(host.prompts.isEmpty())
        host.answer()
        assertTrue(host.mostWaiting in 2..4)
        for (file in files) assertArrayEquals(file.file.readBytes(), host.stored[file.id])
        val prompt = host.prompts.single()
        assertEquals("Look at these", prompt.text)
        assertEquals(files.map { it.id }, prompt.files)
        assertEquals(1_098_304, host.message.received)
        assertEquals("each percent once", host.progress.distinct(), host.progress)
        assertEquals(100, host.progress.last())
        assertFalse(host.message.canCancel)
        assertNull(host.sender.cancel(host.message.id, host))

        host.became(prompt.request, "accepted")
        host.sender.advance(host)
        assertEquals(MobileChatFileSender.State.Sent, host.message.state)
        host.sender.arrived(prompt.request)
        assertTrue(host.sender.messages.isEmpty())
        assertTrue("the chat opens them", files.all { it.file.exists() })
    }

    @Test fun aTextThatIsTooLongIsNotTaken() {
        val host = host()
        val file = file("a.bin", 10)
        // Two bytes each.
        assertEquals("This message is too long.", refusal { host.sender.send("é".repeat(16_384) + "a", listOf(file), target, host) })
        assertTrue(host.sender.messages.isEmpty() && host.asked.isEmpty() && file.file.exists())
        host.sender.send("é".repeat(16_384), listOf(file), target, host)
        host.answer()
        assertEquals(1, host.prompts.size)
    }

    @Test fun messagesGoOneAfterTheOther() {
        val host = host()
        val first = file("a.bin", 300_000)
        val second = file("b.bin", 10)
        host.sender.send("one", listOf(first), target, host)
        host.sender.send("two", listOf(second), target, host)
        host.answer(2)
        assertFalse(second.id in host.stored)
        host.answer()
        host.became(host.prompts.single().request, "accepted")
        host.sender.advance(host)
        host.answer()
        assertEquals(listOf("one", "two"), host.prompts.map { it.text })
    }

    @Test fun aLostConnectionGoesOnWhereTheHostIs() {
        val host = host()
        val file = file("a.bin", 1_000_000)
        host.sender.send("", listOf(file), target, host)
        host.answer(4)
        assertEquals(294_912, host.message.received)
        host.attachment = null
        host.sender.advance(host)
        host.reconnect()
        host.answer()
        assertArrayEquals(file.file.readBytes(), host.stored[file.id])
        assertEquals(1, host.prompts.size)
        assertEquals(2, host.count("open"))
    }

    @Test fun aMessageWaitsForItsHost() {
        val host = host()
        host.sender.send("text", listOf(file("a.bin", 10)), target, null)
        assertTrue(host.asked.isEmpty())
        assertEquals(MobileChatFileSender.State.Sending, host.message.state)
        host.sender.advance(host)
        host.answer()
        assertEquals(1, host.prompts.size)
    }

    @Test fun anUnansweredPieceIsAskedAboutAgain() {
        val host = host()
        val file = file("a.bin", 300_000)
        host.sender.send("", listOf(file), target, host)
        host.answer(1)
        host.time = 19_000
        host.sender.advance(host)
        assertEquals(1, host.count("open"))
        host.time = 21_000
        host.sender.advance(host)
        assertEquals(2, host.count("open"))
        host.answer()
        assertArrayEquals(file.file.readBytes(), host.stored[file.id])
        assertEquals(1, host.prompts.size)
    }

    @Test fun aFullConnectionIsTriedAgainShortlyAfter() {
        val host = host()
        val file = file("a.bin", 300_000)
        host.room = 2
        host.sender.send("", listOf(file), target, host)
        host.answer()
        assertEquals(1, host.count("open"))
        host.room = Int.MAX_VALUE
        host.time = 1_000
        host.sender.advance(host)
        host.answer()
        assertEquals(2, host.count("open"))
        assertArrayEquals(file.file.readBytes(), host.stored[file.id])
        assertEquals(1, host.prompts.size)
    }

    @Test fun aHostThatNeverAnswersStopsTheMessage() {
        val host = host()
        val id = host.sender.send("", listOf(file("a.bin", 10)), target, host)
        repeat(6) { host.time += 20_000; host.sender.advance(host) }
        assertEquals(failed("The files couldn’t be sent. Try again."), host.message.state)
        host.sender.retry(id, takeover = false, through = host)
        host.answer()
        assertEquals(1, host.prompts.size)
    }

    @Test fun aChangedFileStopsTheMessage() {
        val host = host()
        val file = file("a.bin", 300_000)
        val id = host.sender.send("text", listOf(file), target, host)
        file.file.writeBytes(ByteArray(10))
        host.answer()
        assertEquals(failed("a.bin changed. Add it again."), host.message.state)
        assertEquals("text", host.sender.cancel(id, host)?.text)
        assertEquals("drop", host.asked.last().op)
        assertTrue("the copy goes back into the box", file.file.exists())
        assertTrue(host.prompts.isEmpty())
    }

    @Test fun refusalsAreShownAndABusyHostIsAskedAgain() {
        val host = host()
        host.sender.send("", listOf(file("a.bin", 10)), target, host)
        host.answer(1, refusing = "busy")
        assertEquals(MobileChatFileSender.State.Sending, host.message.state)
        host.sender.advance(host)
        assertEquals("not at once", 1, host.count("open"))
        host.time = 3_000
        host.sender.advance(host)
        host.answer(1, refusing = "no_space")
        assertEquals(failed("The host has no room for these files."), host.message.state)
    }

    @Test fun anotherFilesIdIsChanged() {
        val host = host()
        val file = file("a.png", 10)
        host.sender.send("", listOf(file), target, host)
        host.answer(1, refusing = "request_id_reused")
        val new = host.message.files.single().id
        assertEquals(listOf(file.id to new), host.renamed)
        host.answer()
        assertEquals(listOf(new), host.prompts.single().files)
    }

    @Test fun anEndedAgentStopsTheMessage() {
        val host = host()
        host.running = false
        host.sender.send("", listOf(file("a.bin", 10)), target, host)
        assertEquals(failed("This agent isn’t running any more."), host.message.state)
        assertTrue(host.asked.isEmpty())
    }

    @Test fun anotherDeviceInControlAsksBeforeTakingOver() {
        val host = host()
        val id = host.sender.send("text", listOf(file("a.bin", 10)), target, host)
        host.answer()
        host.became(host.prompts[0].request, "takeoverRequired")
        host.sender.advance(host)
        assertEquals(MobileChatFileSender.State.Held, host.message.state)
        assertTrue(host.message.canCancel)
        host.sender.retry(id, takeover = true, through = host)
        host.answer()
        assertEquals(2, host.prompts.size)
        assertEquals(host.prompts[0].request, host.prompts[1].request)
        assertEquals(listOf(false, true), host.prompts.map { it.takeover })
    }

    @Test fun filesTheHostLetGoAreSentAgainWithTheSameRequest() {
        val host = host()
        val file = file("a.bin", 10)
        host.sender.send("text", listOf(file), target, host)
        host.answer()
        host.stored.clear()
        host.became(host.prompts[0].request, "refused", "files_not_ready")
        host.sender.advance(host)
        host.answer()
        assertEquals(2, host.prompts.size)
        assertEquals(host.prompts[0].request, host.prompts[1].request)
        assertEquals(10, host.stored[file.id]?.size)
    }

    @Test fun aFileThatNeedsANewIdentityMakesANewRequest() {
        val host = host()
        val file = file("a.bin", 10)
        host.sender.send("text", listOf(file), target, host)
        host.answer()
        host.became(host.prompts[0].request, "refused", "files_not_ready")
        host.sender.advance(host)
        host.answer(1, refusing = "request_id_reused")
        host.answer()
        assertEquals(2, host.prompts.size)
        assertNotEquals(host.prompts[0].request, host.prompts[1].request)
        assertNotEquals(listOf(file.id), host.prompts[1].files)
    }

    @Test fun aRefusedMessageIsANewRequestNextTime() {
        val host = host()
        val id = host.sender.send("text", listOf(file("a.bin", 10)), target, host)
        host.answer()
        host.became(host.prompts[0].request, "rejected", "the agent takes no pictures")
        host.sender.advance(host)
        assertEquals(failed("The agent takes no pictures."), host.message.state)
        host.sender.retry(id, takeover = false, through = host)
        host.answer()
        assertNotEquals(host.prompts[0].request, host.prompts[1].request)
        host.became(host.prompts[1].request, "refused", "busy")
        host.sender.advance(host)
        assertEquals(failed("The host didn’t take this message. Try again."), host.message.state)
        assertTrue(host.message.canCancel)
    }

    @Test fun anUnansweredMessageSaysSoAndAsksWithTheSameRequest() {
        val host = host()
        val id = host.sender.send("text", listOf(file("a.bin", 10)), target, host)
        host.answer()
        host.time = 20_000
        host.sender.advance(host)
        assertEquals(failed("It isn’t clear whether the host has this message. Try again."), host.message.state)
        assertNull("sent as a new message, the agent would get it twice", host.sender.cancel(id, host))
        val asked = host.asked.size
        host.sender.retry(id, takeover = false, through = host)
        assertFalse(host.message.canCancel)
        assertEquals("it goes as it was, and asks about no file first", asked, host.asked.size)
        assertEquals(host.prompts[0].request, host.prompts[1].request)
        host.became(host.prompts[0].request, "completed")
        host.sender.advance(host)
        assertTrue(host.sender.messages.isEmpty())
    }

    @Test fun aMessageWithoutFilesDoesNotWaitForAnothersFiles() {
        val host = host()
        val file = file("a.bin", 1_000_000)
        host.sender.send("Look at this", listOf(file), target, host)
        host.answer(4)
        host.sender.send("And stop the server", emptyList(), target, host)
        assertEquals(listOf("And stop the server"), host.prompts.map { it.text })
        assertTrue(host.prompts.single().files.isEmpty())
        host.answer()
        assertEquals("the upload went on", 1_000_000, host.stored[file.id]?.size)
        assertEquals(1, host.count("open"))
        assertEquals(2, host.prompts.size)
    }

    @Test fun whatAWorkingAgentGotWaitsUntilTheChatShowsIt() {
        val host = host()
        host.working = true
        for (text in listOf("Also the linter", "And the tests")) {
            host.sender.send(text, emptyList(), target, host)
            val request = host.prompts.last().request
            host.became(request, "accepted")
            host.sender.advance(host)
            assertEquals(MobileChatFileSender.State.Sent, host.sender.messages.last().state)
            host.became(request, "completed", "delivered while busy")
            host.sender.advance(host)
        }
        assertEquals(List(2) { MobileChatFileSender.State.Queued }, host.sender.messages.map { it.state })
        assertFalse(host.message.canCancel)
        assertEquals("queued", MobileChatFileRows { null }.row(host.message, reached = true)["state"])
        host.sender.arrived(host.prompts[0].request)
        assertEquals(listOf("And the tests"), host.sender.messages.map { it.text })
        host.working = false // The turn is over, so the agent has read it.
        host.sender.advance(host)
        assertTrue(host.sender.messages.isEmpty())
    }

    private val another = "99999999-9999-4999-8999-999999999999"

    @Test fun onlyAMessageMayWaitOnTheHost() {
        assertEquals(listOf("queue", null, null), listOf("Go on", "!ls", "/compact").map { MobileAgentPrompts.delivery(listOf("chat.queue"), it) })
        assertNull(MobileAgentPrompts.delivery(listOf("chat.send_acquire"), "Go on"))
    }

    @Test fun aMessageThatWaitsOnTheHostSaysWhy() {
        val host = host().apply { opens(); working = true }
        val request = host.keep("Also the linter")
        host.status("task")
        assertEquals(mapOf("requestId" to request, "text" to "Also the linter", "files" to emptyList<Any>(), "sent" to 0L, "total" to 0L,
            "state" to "kept", "reason" to "task", "canCancel" to true, "anyway" to false, "discussed" to false), host.rows().single())
        assertEquals("someone who may only look", false, host.rows(controls = false).single()["canCancel"])
        host.waits(another, "And the tests", "b.txt")
        host.status("typing", anyway = true)
        assertEquals(listOf("Also the linter" to false, "And the tests" to true), host.rows().map { it["text"] to it["anyway"] })
        assertEquals(listOf("b.txt"), (host.rows().last()["files"] as List<*>).map { (it as Map<*, *>)["name"] })
        assertEquals("asked once", listOf(false, false), host.rows(asked = true).map { it["anyway"] })

        host.chat.sendAnyway()
        assertEquals("send_anyway", host.packets.last().getString("op"))
        host.says("send_anyway_result", "outcome" to "not_possible")
        assertEquals("notPossible", host.anyway)
        host.says("send_anyway_result", "outcome" to "done", "draft" to "set_aside")
        assertEquals("setAside", host.anyway)
        host.says("send_anyway_result", "outcome" to "done", "draft" to "back")
        assertEquals("done", host.anyway)

        // The first one goes to the working agent.
        host.says("waiting_gone", "requestId" to request, "outcome" to "given")
        host.became(request, "completed", "delivered while busy")
        host.sender.advance(host)
        assertEquals(listOf("And the tests" to "kept", "Also the linter" to "queued"), host.rows().map { it["text"] to it["state"] })
        host.says("message", "messageId" to "m1", "role" to "user", "createdAt" to 1, "requestId" to request,
            "parts" to JSONArray().put(JSONObject().put("kind", "text").put("markdown", "Also the linter")))
        host.says("waiting_gone", "requestId" to another, "outcome" to "given")
        assertTrue(host.rows().isEmpty())
        assertTrue(host.sender.messages.isEmpty())
    }

    @Test fun aMessageThatWaitsComesBackWhereOneCancels() {
        val host = host().apply { opens() }
        val file = file("a.txt", 10)
        val request = host.keep("Look at this", listOf(file))
        assertNull("the host has it", host.sender.cancel(host.message.id, host))
        host.sender.askBack(request, host)
        host.sender.advance(host)
        assertEquals("asked once", listOf(request), host.cancels)
        assertEquals(false, host.rows().single()["canCancel"])
        host.says("waiting_gone", "requestId" to request, "outcome" to "cancelled")
        host.says("cancel_result", "requestId" to request, "outcome" to "cancelled")
        assertEquals(listOf("back" to null), host.rows().map { it["state"] to it["detail"] })
        val back = requireNotNull(host.sender.cancel(host.message.id, host))
        assertEquals("Look at this" to listOf(file), back.text to back.files)
        assertTrue(file.file.exists())

        // Another device's: its files aren't here.
        host.waits(another, "And this", "b.txt")
        host.sender.askBack(another, host)
        assertEquals("one line for it", listOf("kept"), host.rows().map { it["state"] })
        host.says("waiting_gone", "requestId" to another, "outcome" to "cancelled")
        host.says("cancel_result", "requestId" to another, "outcome" to "cancelled")
        assertEquals(listOf("back" to "This message had files. Add them again."), host.rows().map { it["state"] to it["detail"] })
        assertEquals("And this", host.sender.cancel(host.message.id, host)?.text)

        // The agent has it already.
        host.waits(another, "Too late")
        host.sender.askBack(another, host)
        host.says("waiting_gone", "requestId" to another, "outcome" to "given")
        host.says("cancel_result", "requestId" to another, "outcome" to "given")
        assertTrue(host.sender.messages.isEmpty())
    }

    @Test fun whatTheHostDidNotGive() {
        val host = host().apply { opens() }
        val gone = host.keep("Go on")
        host.says("waiting_gone", "requestId" to gone, "outcome" to "cancelled")
        host.became(gone, "rejected", "cancelled")
        host.sender.advance(host)
        assertTrue("another device took it back", host.sender.messages.isEmpty())

        val request = host.keep("Go on")
        host.says("waiting_gone", "requestId" to request, "outcome" to "not_sent")
        host.became(request, "rejected", "could not write to the terminal")
        host.sender.advance(host)
        assertEquals(MobileChatFileSender.State.Back("Could not write to the terminal."), host.message.state)
        host.sender.cancel(host.message.id, host)

        // A command never waited, so its text isn't put back by itself.
        host.sender.send("/compact", emptyList(), target, host)
        host.became(host.prompts.last().request, "accepted")
        host.sender.advance(host)
        host.became(host.prompts.last().request, "rejected", "could not write to the terminal")
        host.sender.advance(host)
        assertEquals(failed("Could not write to the terminal."), host.message.state)
        host.sender.cancel(host.message.id, host)

        host.keep("Go on")
        host.sender.forgotten(target)
        assertEquals(failed("It isn’t clear whether the agent got this message."), host.message.state)
    }

    @Test fun aLostAnswerIsAskedForAgain() {
        val host = host().apply { opens() }
        val request = host.keep("Go on")
        host.sender.askBack(request, host)
        host.attachment = "attachment-2"
        host.opens(request)
        host.sender.advance(host)
        host.sender.advance(host)
        assertEquals(listOf(request, request), host.cancels)
        host.says("error", "requestId" to request, "code" to "forbidden")
        host.waits(request, "Go on")
        assertEquals("one can ask again", true, host.rows().single()["canCancel"])
        host.sender.askBack(request, host)
        assertEquals(3, host.cancels.size)
        host.says("cancel_result", "requestId" to request, "outcome" to "cancelled")
        assertEquals(MobileChatFileSender.State.Back(null), host.message.state)
    }

    @Test fun aMessageFromBeforeTheAppStartedAgainIsStillThisPhones() {
        val host = host()
        val request = UUID.randomUUID().toString()
        host.own += request
        host.became(request, "accepted")
        host.opens(request, another)
        assertTrue("its text comes later", host.rows().isEmpty())
        host.waits(request, "Go on", "a.txt")
        host.waits(another, "And this")
        assertEquals("the other one is another device's", listOf(request), host.sender.messages.map { it.request })
        assertEquals(listOf("Go on", "And this"), host.rows().map { it["text"] })
        host.says("waiting_gone", "requestId" to request, "outcome" to "not_sent")
        host.became(request, "rejected", "not sent")
        host.sender.advance(host)
        assertEquals(MobileChatFileSender.State.Back("Not sent. This message had files. Add them again."), host.message.state)
    }

    @Test fun aMessageTheHostCannotTakeNowSaysWhy() {
        val host = host()
        val id = host.sender.send("Run it", emptyList(), target, host)
        host.became(host.prompts[0].request, "refused", "an approval is waiting; answer it, then send")
        host.sender.advance(host)
        assertEquals(failed("An approval is waiting; answer it, then send."), host.message.state)
        host.sender.retry(id, takeover = false, through = host)
        assertNotEquals(host.prompts[0].request, host.prompts[1].request)
        host.became(host.prompts[1].request, "refused", "forbidden")
        host.sender.advance(host)
        assertEquals("a code says nothing", failed("The host didn’t take this message. Try again."), host.message.state)
        host.sender.retry(id, takeover = false, through = host)
        host.became(host.prompts[2].request, "outcome_unknown", "write interrupted")
        host.sender.advance(host)
        assertEquals(failed("It isn’t clear whether the agent got this message."), host.message.state)
        assertEquals("Run it", host.sender.cancel(id, host)?.text)
    }

    @Test fun aCommandSaysThatTheChatDoesNotTakeIt() {
        for ((text, reason) in listOf("/model" to "Commands can’t be sent from the chat yet.",
            "Run it" to "The host didn’t take this message. Try again.")) {
            val host = host()
            host.sender.send(text, emptyList(), target, host)
            host.became(host.prompts[0].request, "refused", "invalid_request")
            host.sender.advance(host)
            assertEquals(text, failed(reason), host.message.state)
        }
    }

    /** A message that a menu of the agent stopped. */
    private fun stopped(): Pair<Host, String> {
        val host = host()
        val id = host.sender.send("Go on", emptyList(), target, host)
        host.menu = true
        host.became(host.prompts[0].request, "refused", "a menu is open in the agent; close it, then send")
        host.sender.advance(host)
        assertEquals(MobileChatFileSender.State.Menu, host.message.state)
        assertTrue(host.message.canCancel)
        return host to id
    }

    @Test fun aMenuIsClosedBeforeTheMessageGoes() {
        val (host, id) = stopped()
        assertEquals("menu", MobileChatFileRows { null }.row(host.message, reached = true)["state"])
        host.sender.advance(host)
        assertEquals("only when asked", emptyList<String>(), host.closing)
        host.sender.retry(id, takeover = false, through = host)
        assertEquals(listOf("control"), host.closing)
        host.control = true
        host.sender.advance(host)
        host.sender.advance(host)
        assertEquals("once", listOf("control", "close"), host.closing)
        assertEquals(1, host.prompts.size)
        host.menu = false
        host.sender.advance(host)
        assertEquals("the host says when it is done", 1, host.prompts.size)
        host.became("close-2", "completed", "the menu is closed")
        host.sender.advance(host)
        assertEquals(2, host.prompts.size)
        assertNotEquals(host.prompts[0].request, host.prompts[1].request)
        assertEquals("Go on", host.prompts[1].text)
    }

    @Test fun withoutAMenuNothingIsPressed() {
        val (host, id) = stopped()
        // Somebody closed it in the terminal. The same request would stop the agent's work now.
        host.menu = false
        host.sender.retry(id, takeover = false, through = host)
        assertEquals(emptyList<String>(), host.closing)
        assertEquals(2, host.prompts.size)
    }

    @Test fun aMenuThatAnotherDeviceControlsNeedsTheTakeover() {
        val (host, id) = stopped()
        host.control = false
        host.sender.retry(id, takeover = false, through = host)
        assertEquals(MobileChatFileSender.State.Held, host.message.state)
        host.sender.retry(id, takeover = true, through = host)
        assertEquals(listOf("take over"), host.closing)
        host.control = true
        host.sender.advance(host)
        assertEquals(listOf("take over", "close"), host.closing)
    }

    @Test fun aMenuThatStaysOpenSaysSo() {
        val reason = failed("The menu didn’t close. Close it in the agent’s terminal.")
        for (status in listOf("rejected", "refused", "outcome_unknown", null)) {
            val (host, id) = stopped()
            host.control = true
            host.sender.retry(id, takeover = false, through = host)
            if (status == null) host.time += 20_000 else host.became("close-1", status, "the menu didn't close; use the terminal")
            host.sender.advance(host)
            assertEquals("$status", reason, host.message.state)
            assertEquals(1, host.prompts.size)
        }
    }

    @Test fun aMessageThatWaitedWhenTheMenuOpenedSaysTheSame() {
        val host = host()
        host.sender.send("Go on", emptyList(), target, host)
        host.became(host.prompts[0].request, "rejected", "a menu is open in the agent; close it, then send")
        host.sender.advance(host)
        assertEquals(MobileChatFileSender.State.Menu, host.message.state)
        assertNotEquals(host.prompts[0].request, host.message.request)
    }

    @Test fun aCommandTakesNoFiles() {
        val host = host()
        host.sender.send(" /compact", listOf(file("a.bin", 10)), target, host)
        assertEquals(failed("A command can’t have files."), host.message.state)
        assertTrue(host.asked.isEmpty())
        host.sender.send("/compact", emptyList(), target, host)
        host.became(host.prompts[0].request, "completed", "sent as a command")
        host.sender.advance(host)
        assertEquals("only the first one waits", 1, host.sender.messages.size)
    }

    // `!` commands

    private val signed = CredSigned("statement".toByteArray(), "signature".toByteArray())
    /** Sends one that the owner confirmed. */
    private fun Host.run(request: String, text: String = "!ls", again: String? = null) = sender.run(text, request, signed, target, this, again)

    @Test fun aConfirmedCommandGoesAtOnceAndOnce() {
        val host = host()
        host.run("run-1")
        val run = host.runs.single()
        assertEquals(listOf("run-1", "!ls", signed, null), listOf(run.request, run.text, run.command, run.takeover))
        assertEquals(MobileChatFileSender.State.Sending, host.message.state)
        assertFalse("the host may have it", host.message.canCancel)
        assertTrue(host.sender.hasUnderway(target))
        for (step in 1..3) { host.time += 1_000; host.sender.advance(host) }
        host.reconnect()
        host.time += 1_000
        host.sender.advance(host)
        assertEquals("sending", MobileChatFileRows { null }.row(host.message, reached = false)["state"])
        host.became("run-1", "completed", "sent as a command")
        host.sender.advance(host)
        assertTrue(host.sender.messages.isEmpty())
        assertFalse(host.sender.hasUnderway(target))
        assertEquals("never twice, and never as a plain message", 1 to 0, host.runs.size to host.prompts.size)
    }

    @Test fun aCommandThatNeverArrivedCanBeConfirmedAgain() {
        val host = host()
        host.run("run-1")
        host.reconnect()
        host.sender.advance(host)
        host.became("run-1", "refused") // The journal's word for a request the host doesn't know.
        host.sender.advance(host)
        assertEquals(failed("The connection was lost before this ran."), host.message.state)
        val id = host.message.id
        host.sender.retry(id, takeover = false, through = host)
        host.time += 60_000
        host.sender.advance(host)
        assertEquals("not without the owner", 1, host.runs.size)
        host.run("run-2", again = id)
        assertEquals(listOf("run-1", "run-2"), host.runs.map { it.request })
        assertEquals("the same message", id, host.sender.messages.single().id)
        host.became("run-2", "accepted")
        host.sender.advance(host)
        assertEquals(MobileChatFileSender.State.Sent, host.message.state)
        host.sender.arrived("run-2")
        assertTrue(host.sender.messages.isEmpty())
    }

    @Test fun aRefusedCommandSaysWhyInOurWords() {
        for (status in listOf("refused", "rejected")) {
            val host = host()
            host.run("run-1")
            host.became("run-1", status, "the terminal has unsent input; finish or clear it there")
            host.sender.advance(host)
            assertEquals(failed("Text is typed in the terminal. Send or clear it there, then try again."), host.message.state)
            assertEquals("!ls", host.sender.cancel(host.message.id, host)?.text)
        }
        val host = host()
        host.run("run-1")
        host.became("run-1", "refused", "a menu is open in the agent; close it, then send")
        host.sender.advance(host)
        assertEquals("no Close Menu and Send", failed("The agent has a menu open. Close it, then try again."), host.message.state)
        host.became("run-1", "refused", "files_not_ready")
        host.sender.advance(host)
        assertEquals(1, host.runs.size)
    }

    @Test fun aDiscussionStartsNoCommand() {
        val host = host()
        val id = host.sender.send(" !ls", emptyList(), target, host, discussed = true)
        assertTrue("nothing goes to the host", host.runs.isEmpty() && host.prompts.isEmpty())
        assertEquals(failed("This needs your confirmation. Try again."), host.message.state)
        host.sender.retry(id, takeover = false, through = host)
        assertEquals("only as a command", failed("This needs your confirmation. Try again."), host.message.state)
        // Its owner can.
        host.run("run-1", again = id)
        assertEquals(listOf("run-1") to id, host.runs.map { it.request } to host.sender.messages.single().id)
    }

    @Test fun aCommandWaitsForItsReceipt() {
        val unclear = failed("It isn’t clear whether the agent got this message.")
        val host = host()
        host.run("run-1")
        host.time = 60_000
        host.sender.advance(host)
        assertEquals("the journal asks for it", MobileChatFileSender.State.Sending, host.message.state)
        assertFalse(host.message.canCancel)
        host.became("run-1", "completed", "sent as a command")
        host.sender.advance(host)
        assertTrue("its late answer", host.sender.messages.isEmpty())
        host.run("run-2")
        host.became("run-2", "outcome_unknown", "write interrupted")
        host.sender.advance(host)
        assertEquals(unclear, host.message.state)
        host.run("run-3", again = host.message.id)
        host.sender.forgotten(target)
        assertEquals(unclear, host.message.state)
    }

    @Test fun aCommandForAnAgentAnotherDeviceControlsWaitsForItsOwner() {
        val host = host()
        assertFalse("nobody else controls it", host.sender.hold("!ls", target, host, again = null))
        assertTrue(host.sender.messages.isEmpty())
        val another = MobileController("99999999-9999-4999-8999-999999999999", 7)
        host.controller = another
        assertTrue(host.sender.hold("!ls", target, host, again = null))
        assertEquals("held", MobileChatFileRows { null }.row(host.message, reached = true)["state"])
        host.time += 60_000
        host.sender.advance(host)
        assertTrue("nothing goes to the host", host.runs.isEmpty() && host.prompts.isEmpty())
        val id = host.message.id
        assertFalse("its owner takes over", host.sender.hold("!ls", target, host, again = id))
        host.run("run-1", again = id)
        assertEquals(another, host.runs.single().takeover)
        assertEquals(id, host.sender.messages.single().id)

        // One that failed for another reason waits too, and one that waits goes back into the box.
        host.became("run-1", "refused", "busy")
        host.sender.advance(host)
        assertTrue(host.sender.hold("!ls", target, host, again = id))
        assertEquals(MobileChatFileSender.State.Held, host.message.state)
        assertEquals("!ls", host.sender.cancel(id, host)?.text)
    }

    @Test fun takingOverACommandNamesTheDeviceThatStoppedIt() {
        val host = host()
        val another = MobileController("99999999-9999-4999-8999-999999999999", 7)
        host.run("run-1")
        host.records["run-1"] = MobilePromptJournal.Record("run-1", target.session, target.process, "digest", "takeoverRequired", controller = another.session, epoch = another.epoch)
        host.sender.advance(host)
        assertEquals(MobileChatFileSender.State.Held, host.message.state)
        host.sender.retry(host.message.id, takeover = true, through = host)
        assertEquals("only once it is confirmed again", 1, host.runs.size)
        host.run("run-2", again = host.message.id)
        assertEquals("run-2" to another, host.runs.last().let { it.request to it.takeover })

        // Its yes came to nothing. What stopped it is forgotten then.
        host.became("run-2", "takeoverRequired")
        host.sender.advance(host)
        host.sender.notRun(host.message.id, "Not connected to Genie.")
        assertEquals(failed("Not connected to Genie."), host.message.state)
        host.run("run-3", again = host.message.id)
        assertNull(host.runs.last().takeover)
    }

    @Test fun aCommandThatCannotGoNowLeavesNoMessage() {
        val host = host().apply { takesRuns = false }
        assertFalse(host.run("run-1"))
        assertTrue(host.sender.messages.isEmpty())
    }

    @Test fun aCommandDoesNotHoldUpAnotherMessage() {
        val host = host()
        host.run("run-1")
        host.sender.send("Go on", emptyList(), target, host)
        assertEquals(listOf("Go on"), host.prompts.map { it.text })
    }

    @Test fun whatACommandSendsAndWhatIsSavedOfIt() {
        val sent = MobileAgentPrompts.payload("!ls", signed)
        assertEquals(setOf("text", "command"), sent.keys().asSequence().toSet())
        assertEquals("!ls", sent.getString("text"))
        assertEquals("c3RhdGVtZW50" to "c2lnbmF0dXJl", sent.getJSONObject("command").let { it.getString("statement") to it.getString("signature") })
        val saved = MobilePromptJournal.Record("run-1", "session", "process", "digest", once = true)
        assertEquals(setOf("id", "session", "process", "digest", "status", "kind", "once"), saved.json().keys().asSequence().toSet())
        assertFalse("nothing new for other messages", saved.copy(once = false).json().has("once"))
        assertFalse(saved.goesAgain(true))
        assertFalse(saved.copy(status = "takeoverRequired").goesAgain(true))
        assertEquals(setOf("text"), MobileAgentPrompts.payload("Go on").keys().asSequence().toSet())
        assertEquals(1, MobileAgentPrompts.payload("Look", listOf("file")).getJSONArray("files").length())
    }

    @Test fun anotherAccountStartsWithNothing() {
        val host = host()
        val file = file("a.bin", 300_000)
        host.sender.send("text", listOf(file), target, host)
        host.sender.clear()
        host.answer()
        assertTrue(host.sender.messages.isEmpty())
        assertEquals("nothing goes on", 1, host.asked.size)
    }

    @Test fun aPromptGoesAgainOnlyWhileTheHostHasNothingOfIt() {
        fun record(status: String, detail: String? = null, updated: Long? = null) =
            MobilePromptJournal.Record("id", "session", "process", "digest", status, detail, updated)
        assertTrue(record("pending").goesAgain(false))
        assertTrue(record("refused", "files_not_ready").goesAgain(false))
        assertFalse(record("refused", "busy").goesAgain(false))
        assertFalse(record("takeoverRequired").goesAgain(false))
        assertTrue(record("takeoverRequired").goesAgain(true))
        assertFalse(record("accepted", updated = 1).goesAgain(true))
        assertFalse(record("pending", updated = 1).goesAgain(true))
        assertFalse(record("completed", updated = 1).goesAgain(true))
    }

    @Test fun flutterGetsTheMessagesAndTheirFiles() {
        val host = host()
        val picture = file("shot.png", 10)
        val rows = MobileChatFileRows { if (it == picture.id) "/small" else null }
        host.sender.send("text", listOf(picture, file("a.bin", 10)), target, host)
        val row = rows.row(host.message, reached = true)
        assertEquals(setOf("requestId", "text", "files", "sent", "total", "state", "detail", "canCancel", "discussed"), row.keys)
        assertEquals("the user's own", false, row["discussed"])
        assertEquals(listOf("text", 0L, 20L, "sending", null, true),
            listOf("text", "sent", "total", "state", "detail", "canCancel").map(row::get))
        assertEquals(mapOf("id" to picture.id, "name" to "shot.png", "size" to 10L, "mediaType" to "image/png", "picture" to "/small",
            "removed" to false), (row["files"] as List<*>).first())
        assertEquals("waiting", rows.row(host.message, reached = false)["state"])
        host.answer(1, refusing = "no_space")
        val stopped = rows.row(host.message, reached = false)
        assertEquals("failed" to "The host has no room for these files.", stopped["state"] to stopped["detail"])

        val theirs = MobileSentFile(picture.id, "shot.png", 1, "image/png", "0".repeat(64))
        assertEquals(mapOf("id" to picture.id, "name" to "shot.png", "size" to 1L, "mediaType" to "image/png", "digest" to "0".repeat(64),
            "picture" to "/small", "removed" to false), rows.row(theirs))
        assertEquals(theirs, MobileSentFile.read(rows.row(theirs)))
        val gone = theirs.copy(mediaType = "application/zip", digest = null, removed = true)
        assertNull("only a picture has one", rows.row(gone)["picture"])
        assertEquals(true, rows.row(gone)["removed"])
        assertEquals("this phone still has it", false, MobileChatFileRows({ it == picture.id }) { null }.row(gone)["removed"])
    }

    @Test fun messagesWaitInChatsThatAreNotOpen() {
        val host = host()
        val rows = MobileChatFileRows { null }
        host.sender.send("text", listOf(file("a.bin", 10)), target, null)
        fun chats(followed: Set<MobileChatTarget> = emptySet(), trusts: Map<String, Long> = mapOf("genie" to 3L)) =
            rows.waitingChats(host.sender.messages, followed, trusts, "owner") { false }
        val chat = chats().single()
        assertEquals(target.presentation("owner"), chat["target"])
        assertEquals("waiting", ((chat["sending"] as List<*>).single() as Map<*, *>)["state"])
        assertTrue("its host shows it", chats(followed = setOf(target)).isEmpty())
        assertTrue("a host that isn't listed", chats(trusts = emptyMap()).isEmpty())
        assertTrue("a host with another pairing", chats(trusts = mapOf("genie" to 4L)).isEmpty())
    }

    /** What became of the files that were asked for. */
    private val outcomes = mutableListOf<Outcome>()
    private val parts get() = File(folder.root, "chat-parts").list().orEmpty().toList()

    /** As another device sent it, and the host has it. */
    private fun Host.has(name: String, bytes: ByteArray, digest: String = digest(bytes)) =
        MobileSentFile(UUID.randomUUID().toString(), name, bytes.size.toLong(), if (name.endsWith(".png")) "image/png" else "text/plain", digest)
            .also { stored[it.id] = bytes }
    private fun digest(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    private fun Host.get(file: MobileSentFile) = fetcher.get(file, target, this, outcomes::add)
    private fun Host.passes(milliseconds: Long) { time += milliseconds; sender.advance(this) }
    private val Host.offsets get() = asked.filter { it.op == "get" }.map { it.offset }
    private fun Host.content(file: MobileSentFile) = pictures.original(file.id)?.readBytes()

    @Test fun aFileOfAnotherDeviceComesInPiecesAndStaysHere() {
        val host = host()
        val file = host.has("notes.txt", bytes(300_000))
        host.get(file)
        assertEquals("two at a time", listOf(0L, 98_304L), host.offsets)
        host.answer(1)
        assertEquals(listOf(0, 32), host.gotten)
        assertEquals(emptyList<Outcome>(), outcomes)
        assertNull("half a file isn't one", host.content(file))
        host.answer()
        assertEquals(listOf(0L, 98_304L, 196_608L, 294_912L), host.offsets)
        assertEquals(2, host.mostWaiting)
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertEquals(listOf(0, 32, 65, 98), host.gotten)
        assertArrayEquals(bytes(300_000), host.content(file))
        val given = host.pictures.opened(file.id).first
        assertEquals("notes.txt" to "text/plain", given?.name to given?.type)
        assertEquals(emptyList<String>(), parts)

        host.get(file)
        assertEquals(listOf(Outcome.HERE, Outcome.HERE), outcomes)
        assertEquals("it is here now", 4, host.asked.size)
    }

    @Test fun anEmptyFileNeedsNoRequest() {
        val host = host()
        val file = host.has("empty.txt", ByteArray(0))
        host.attachment = null
        host.get(file)
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertArrayEquals(ByteArray(0), host.content(file))
        host.get(host.has("wrong.txt", ByteArray(0), digest = "0".repeat(64)))
        assertEquals(listOf(Outcome.HERE, Outcome.DAMAGED), outcomes)
        assertEquals(0, host.asked.size)
        assertEquals(emptyList<String>(), parts)
    }

    @Test fun whatIsHereUnderAnotherIDIsNotFetched() {
        val host = host()
        val mine = host.pictures.keep(file("mine.txt", 20))
        val theirs = host.has("theirs.txt", bytes(20))
        host.get(theirs)
        host.get(MobileSentFile(mine.id, "mine.txt", 20, "text/plain"))
        assertEquals("a message of this phone needs no digest", listOf(Outcome.HERE, Outcome.HERE), outcomes)
        assertEquals(0, host.asked.size)
        assertEquals("theirs.txt", host.pictures.opened(theirs.id).first?.name)
        assertArrayEquals(bytes(20), host.content(theirs))
        assertEquals(mine.file, host.pictures.original(mine.id))
        assertEquals(listOf(mine.digest), originals.list()?.toList())
    }

    @Test fun aBusyHostIsAskedAgain() {
        val host = host()
        val file = host.has("notes.txt", bytes(150_000))
        host.get(file)
        host.refuse(host.asked[1], "busy")
        assertEquals("the piece before it is due", 2, host.asked.size)
        host.give(host.asked[0])
        assertEquals(listOf(0L, 98_304L, 98_304L), host.offsets)
        host.refuse(host.asked[2], "busy")
        host.passes(999)
        assertEquals("none is due, so it waits a second", 3, host.asked.size)
        host.passes(1)
        host.give(host.asked[3])
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertArrayEquals(bytes(150_000), host.content(file))
    }

    @Test fun aPieceAheadOfABusyOneComesAgain() {
        val host = host()
        val file = host.has("notes.txt", bytes(150_000))
        host.get(file)
        host.refuse(host.asked[0], "busy")
        host.give(host.asked[1])
        assertEquals(listOf(0L, 98_304L, 0L, 98_304L), host.offsets)
        for (message in host.asked.drop(2)) host.give(message)
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertArrayEquals(bytes(150_000), host.content(file))
    }

    @Test fun aConnectionThatTakesNothingIsTriedAgain() {
        val host = host()
        val file = host.has("notes.txt", bytes(150_000))
        host.room = 1
        host.get(file)
        host.answer()
        assertEquals(listOf(0L), host.offsets)
        host.room = 1
        host.passes(1_000)
        host.answer()
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertArrayEquals(bytes(150_000), host.content(file))
    }

    @Test fun aFileGoesOnWhenItsHostIsBack() {
        val host = host()
        val file = host.has("notes.txt", bytes(300_000))
        host.get(file)
        host.answer(1)
        val before = host.asked.size
        host.attachment = null
        host.passes(300_000)
        assertEquals("its card stands still", emptyList<Outcome>() to listOf(0, 32), outcomes to host.gotten)
        host.reconnect()
        assertEquals("from the bytes that are here", listOf(98_304L, 196_608L), host.offsets.drop(before))
        host.answer()
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertArrayEquals(bytes(300_000), host.content(file))
    }

    @Test fun aHostThatSaysNothingIsAskedAgain() {
        val host = host()
        val file = host.has("notes.txt", bytes(300_000))
        host.get(file)
        host.give(host.asked[0])
        host.passes(19_999)
        assertEquals(listOf(0L, 98_304L, 196_608L), host.offsets)
        host.passes(1)
        assertEquals(listOf(98_304L, 196_608L), host.offsets.drop(3))
        host.give(host.asked[1])
        assertEquals("it was asked for again", 32, host.gotten.last())
        var next = 3
        while (next < host.asked.size) host.give(host.asked[next++])
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertArrayEquals(bytes(300_000), host.content(file))
    }

    @Test fun aFileTheHostHasNoMoreIsNotFound() {
        for (code in listOf("file_gone", "file_changed", "unknown_session", "stale_target", "forbidden")) {
            val host = host()
            val file = host.has("notes.txt", bytes(300_000))
            host.get(file)
            if (code != "file_gone") host.answer(1)
            assertEquals(if (code == "file_gone") 0 else 1, parts.size)
            val asked = host.asked.size
            host.answer(1, refusing = code)
            assertEquals(code, Outcome.NOT_FOUND, outcomes.last())
            assertEquals("nothing of half a file stays", emptyList<String>(), parts)
            host.passes(30_000)
            host.answer(refusing = code)
            assertEquals("no other try", asked, host.asked.size)
        }
        assertEquals(5, outcomes.size)
    }

    @Test fun aFileThatCannotBeAskedForSaysWhy() {
        val host = host()
        val file = host.has("notes.txt", bytes(20))
        for (bare in listOf(file.copy(digest = null), file.copy(digest = null, removed = true))) host.get(bare)
        host.attachment = null
        host.get(file)
        host.fetcher.get(file, target, null, outcomes::add)
        host.reconnect()
        host.running = false
        host.get(file)
        assertEquals("the chat has ended there, at last", listOf(Outcome.NOT_FOUND, Outcome.NOT_FOUND, Outcome.AWAY, Outcome.AWAY, Outcome.NOT_FOUND), outcomes)
        assertEquals(0, host.asked.size)
    }

    @Test fun aChatThatEndsOnTheWayTakesItsFileWithIt() {
        val host = host()
        host.get(host.has("notes.txt", bytes(300_000)))
        host.answer(1)
        host.running = false
        host.sender.advance(host)
        assertEquals(listOf(Outcome.NOT_FOUND), outcomes)
        assertEquals(emptyList<String>(), parts)
    }

    @Test fun aWrongFileComesOnceMore() {
        val host = host()
        val file = host.has("notes.txt", bytes(150_000))
        host.stored[file.id] = bytes(150_000).reversedArray()
        host.get(file)
        host.answer(2)
        assertEquals(emptyList<Outcome>(), outcomes)
        assertEquals(listOf(0L, 98_304L, 0L, 98_304L), host.offsets)
        assertEquals(listOf(0, 65, 0), host.gotten)
        assertNull(host.pictures.content(requireNotNull(file.digest)))
        host.stored[file.id] = bytes(150_000)
        host.answer()
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertArrayEquals(bytes(150_000), host.content(file))

        val other = host.has("other.txt", bytes(150_001))
        host.stored[other.id] = bytes(150_001).reversedArray()
        host.get(other)
        host.answer()
        host.passes(30_000)
        assertEquals("no third try", 8, host.asked.size)
        assertEquals(Outcome.DAMAGED, outcomes.last())
        assertNull(host.content(other))
        assertEquals(emptyList<String>(), parts)
    }

    @Test fun aPieceThatIsNotDueIsAWrongFile() {
        val host = host()
        val file = host.has("notes.txt", bytes(150_000))
        val wrong = listOf<(Host.Asked) -> Unit>({ host.give(it, data = "not base64") }, { host.give(it, data = "") },
            { host.give(it, data = "AAAA") }, { host.give(it, offset = 7) }, { host.give(it, file = UUID.randomUUID().toString()) })
        for (give in wrong) {
            host.get(file)
            give(host.asked.last { it.offset == 0L })
            assertEquals(emptyList<String>(), parts)
            host.fetcher.stop()
        }
        assertEquals(List(wrong.size) { Outcome.STOPPED }, outcomes)
    }

    @Test fun whatHasComeStaysForTheNextTry() {
        val host = host()
        val file = host.has("notes.txt", bytes(300_000))
        val twin = host.has("copy.txt", bytes(300_000))
        host.get(file)
        host.answer(1)
        host.fetcher.stop()
        host.answer()
        host.passes(30_000)
        assertEquals("nothing more is asked for", 3, host.asked.size)
        host.get(twin)
        assertEquals("the same content", listOf(98_304L, 196_608L), host.offsets.drop(3))
        host.answer()
        assertEquals(listOf(Outcome.STOPPED, Outcome.HERE), outcomes)
        assertArrayEquals(bytes(300_000), host.content(twin))
        assertNull("only what was asked for opens", host.content(file))
        host.get(file)
        assertEquals(Outcome.HERE to 6, outcomes.last() to host.asked.size)
    }

    @Test fun anotherFileTakesItsPlace() {
        val host = host()
        val one = host.has("one.txt", bytes(300_000))
        val two = host.has("two.txt", bytes(10))
        host.get(one)
        host.answer(1)
        host.get(two)
        assertEquals(listOf(Outcome.STOPPED), outcomes)
        host.answer()
        assertEquals(listOf(Outcome.STOPPED, Outcome.HERE), outcomes)
        assertArrayEquals(bytes(10), host.content(two))
        assertNull(host.content(one))
    }

    @Test fun nothingOfAFileStaysAfterSigningOut() {
        val host = host()
        val file = host.has("notes.txt", bytes(300_000))
        host.get(file)
        host.answer(1)
        host.pictures.removeOriginals()
        host.sender.clear()
        host.answer()
        assertEquals(listOf(Outcome.STOPPED), outcomes)
        assertFalse(File(folder.root, "chat-parts").exists())
        assertNull(host.content(file))
        val before = host.asked.size
        host.get(file)
        assertEquals("from the start", listOf(0L, 98_304L), host.offsets.drop(before))
        host.answer(1)
        assertEquals(1, parts.size)
        host.pictures.removeOld()
        assertEquals("as the app starts", emptyList<String>(), parts)
        host.answer()
        assertEquals("what it lost comes again", Outcome.HERE, outcomes.last())
        assertArrayEquals(bytes(300_000), host.content(file))
    }

    @Test fun aFileComesWhileOthersGo() {
        val host = host()
        val file = host.has("notes.txt", bytes(300_000))
        val own = file("up.bin", 300_000)
        host.sender.send("Look", listOf(own), target, host)
        host.get(file)
        host.answer()
        assertEquals(listOf(Outcome.HERE), outcomes)
        assertArrayEquals(bytes(300_000), host.stored[own.id])
        assertEquals(1, host.prompts.size)
    }

    @Test fun aFetchedPictureShowsSmall() {
        val host = host()
        val shot = host.has("shot.png", bytes(10))
        host.get(shot)
        host.answer()
        assertNull(host.pictures.path(shot.id))
        host.pictures.keepSmall(shot)
        assertEquals("small", File(requireNotNull(host.pictures.path(shot.id))).readText())
        assertEquals("Astation shows it itself", null to host.pictures.original(shot.id)?.path, host.pictures.opened(shot.id))
        val text = host.has("notes.txt", bytes(11))
        host.get(text)
        host.answer()
        host.pictures.keepSmall(text)
        assertNull(host.pictures.path(text.id))
    }

    /** Atem's own examples of a message's files. */
    @Test fun aMessagesFileIsAsAtemHasIt() {
        val files = JSONObject(javaClass.getResource("/files-v1.json")!!.readText()).getJSONArray("files")
        for (vector in (0 until files.length()).map(files::getJSONObject)) {
            val breaks = vector.opt("breaks").takeIf { it != JSONObject.NULL }
            if (breaks != null && breaks != "digest") continue
            val file = vector.getJSONObject("file")
            fun read() = MobileSentFile(file.getString("file_id"), file.getString("name"), file.getLong("size"), file.getString("media_type"),
                file.getString("digest"))
            if (breaks == null) read() else assertThrows(vector.getString("name"), IllegalArgumentException::class.java) { read() }
        }
    }
}
