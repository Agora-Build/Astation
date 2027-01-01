package build.agora.astation_mobile

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.UUID
import org.json.JSONException
import org.json.JSONObject
import uniffi.atem_client_ffi.CredSigned

/** A file picked for a message: this app's own copy, which [MobileChatPictures] keeps. */
internal data class MobileChatFile(val id: String, val file: File, val name: String, val size: Long, val digest: String,
    val mediaType: String) {
    val isPicture get() = mediaType.startsWith("image/")
}

/** A file of a message in a chat, whichever device sent it. */
internal data class MobileSentFile(val id: String, val name: String, val size: Long, val mediaType: String,
    /** Only of a file the host still has. */
    val digest: String? = null,
    /** The host let it go. */
    val removed: Boolean = false) {
    init {
        require(MobileHostPairing.uuid(id) && name.toByteArray().size in 1..255 && size >= 0 && mediaType.length in 1..127)
        // It becomes a folder's name.
        require(digest == null || Regex("[0-9a-f]{64}").matches(digest))
    }
    val isPicture get() = mediaType.startsWith("image/")

    companion object {
        /** As Flutter has it. */
        fun read(row: Map<*, *>) = MobileSentFile(row["id"] as String, row["name"] as String, (row["size"] as Number).toLong(),
            row["mediaType"] as String, row["digest"] as String?)
    }
}

/** Why a file can't be sent, in words for its owner. */
internal class MobileChatFileRefusal(override val message: String) : Exception(message) {
    companion object {
        fun tooBig(name: String) = MobileChatFileRefusal("$name is too big. A file can have up to 50 MB.")
        fun folder(name: String) = MobileChatFileRefusal("$name is a folder. Compress it first, then add the file.")
        fun tooLong() = MobileChatFileRefusal("This message is too long.")
        fun unreadable(name: String) = MobileChatFileRefusal("$name can’t be read.")
    }
}

/** Copies picked files into [folder], from where [MobileChatPictures] takes them. Not for the main thread. [jpeg] makes one
 * of Apple's HEIC, which most agents can't read. */
internal class MobileChatFileCopies(val folder: File, private val limit: Long, private val named: (String) -> String,
    private val typeOf: (extension: String) -> String?, private val jpeg: (from: File, to: File) -> Boolean) {

    /** The copies an earlier run left. */
    fun removeLeftovers() { folder.listFiles()?.forEach { it.delete() } }

    fun newFile(): File {
        folder.mkdirs()
        return File(folder, UUID.randomUUID().toString())
    }

    /** [size] and [type] are what the app that has the file says, if anything. */
    fun copy(name: String, size: Long?, type: String?, open: () -> InputStream?): MobileChatFile {
        val shown = named(name)
        if (size != null && size > limit) throw MobileChatFileRefusal.tooBig(shown)
        val copy = newFile()
        try {
            (open() ?: throw IOException()).use { input ->
                copy.outputStream().use { output ->
                    val part = ByteArray(65_536)
                    var read = 0L
                    while (true) {
                        val count = input.read(part)
                        if (count < 0) break
                        read += count
                        if (read > limit) throw MobileChatFileRefusal.tooBig(shown)
                        output.write(part, 0, count)
                    }
                }
            }
        } catch (failure: Exception) {
            copy.delete()
            throw failure as? MobileChatFileRefusal ?: MobileChatFileRefusal.unreadable(shown)
        }
        return read(copy, name, type)
    }

    /** Takes over [file], which is in [folder] already. */
    fun read(file: File, name: String, type: String?): MobileChatFile {
        val picture = newFile()
        if (!jpeg(file, picture)) { picture.delete(); return describe(file, named(name), type) }
        file.delete()
        val isNamed = name.substringAfterLast('.', "").lowercase() in listOf("jpg", "jpeg")
        return describe(picture, named(if (isNamed) name else name.substringBeforeLast('.') + ".jpg"), "image/jpeg")
    }

    private fun describe(file: File, name: String, type: String?): MobileChatFile {
        try {
            if (file.length() > limit) throw MobileChatFileRefusal.tooBig(name)
            val digest = MessageDigest.getInstance("SHA-256")
            file.inputStream().use { input ->
                val part = ByteArray(65_536)
                while (true) { val count = input.read(part); if (count < 0) break; digest.update(part, 0, count) }
            }
            val mediaType = typeOf(name.substringAfterLast('.', "").lowercase()) ?: type?.takeIf { '*' !in it && '/' in it }
            return MobileChatFile(UUID.randomUUID().toString(), file, name, file.length(),
                digest.digest().joinToString("") { "%02x".format(it) }, mediaType ?: "application/octet-stream")
        } catch (failure: Exception) {
            file.delete()
            throw failure as? MobileChatFileRefusal ?: MobileChatFileRefusal.unreadable(name)
        }
    }
}

/** The files of the chats on this phone, by their ID, in this app's [caches]: a small copy of a picture, which the chat
 * shows, and the whole file, to open it. The same file is here once, however many messages have it. One from another device is
 * here once it was opened ([MobileChatFileFetcher]). [small] makes the small copy, or null of a file that isn't a picture this
 * phone can read. */
internal class MobileChatPictures(caches: File, private val small: (File) -> ByteArray?) {
    private val folder = File(caches, "chat-pictures")
    /** Each whole file has a folder of its digest, and there the name it first came with. */
    private val originals = File(caches, ORIGINALS)
    /** Which of them an ID is, with its own name and media type. */
    private val records = File(caches, "chat-records")
    /** Files that are still on their way from a host. */
    val parts = File(caches, "chat-parts")

    /** Takes the file over. Not for the main thread. */
    fun keep(file: MobileChatFile): MobileChatFile {
        val kept = file.copy(file = keepOriginal(file.id, file.name, file.digest, file.mediaType, file.file))
        if (file.isPicture) keepSmall(file.id, kept.file)
        return kept
    }

    /** Takes the whole file of a message over from [source], or has it from another ID. False when this phone doesn't have it. */
    fun keep(file: MobileSentFile, source: File? = null): Boolean {
        if (original(file.id) != null) return true
        val digest = file.digest ?: return false
        keepOriginal(file.id, file.name, digest, file.mediaType, source ?: content(digest) ?: return false)
        return original(file.id) != null
    }

    /** The small copy of one that came from a host. Not for the main thread. */
    fun keepSmall(file: MobileSentFile) {
        if (file.isPicture && path(file.id) == null) original(file.id)?.let { keepSmall(file.id, it) }
    }

    private fun keepSmall(id: String, picture: File) {
        try {
            val made = small(picture) ?: return
            folder.mkdirs()
            File(folder, id).writeBytes(made)
        } catch (_: IOException) { /* It shows by its name. */ }
    }

    @Synchronized private fun keepOriginal(id: String, sentName: String, digest: String, mediaType: String, source: File): File {
        val place = File(originals, digest).apply { mkdirs() }
        // A name is never a path.
        val name = File(sentName).name.let { if (it in listOf("", ".", "..")) "File" else it }
        val known = content(digest)
        val content = known ?: File(place, name)
        if (known == null) { if (!source.renameTo(content)) return source }
        else if (source != known) source.delete()
        // Its 7 days start again.
        place.setLastModified(System.currentTimeMillis())
        try {
            records.mkdirs()
            val record = JSONObject().put("digest", digest).put("name", name).put("type", mediaType)
            File(records, id).writeText(record.toString())
        } catch (_: IOException) { /* It doesn't open. */ }
        return content
    }

    private fun record(id: String) = try { JSONObject(File(records, id).readText()) }
        catch (_: IOException) { null }
        catch (_: JSONException) { null }

    /** The file with this digest, whatever its name, if this phone has it. */
    fun content(digest: String): File? = File(originals, digest).listFiles()?.firstOrNull()

    /** The whole file, if this phone has it. */
    fun original(id: String) = record(id)?.let { content(it.getString("digest")) }

    fun path(id: String) = File(folder, id).takeIf { it.isFile }?.path

    /** Shows a file: the answer is where a picture is that Astation shows itself. [show] opens any other in another app. */
    fun open(id: String, show: (file: File, name: String, type: String) -> Unit): String? {
        val record = record(id)
        val file = record?.let { content(it.getString("digest")) } ?: throw MobileChatFileRefusal("Original file not found")
        if (path(id) != null) return file.path
        show(file, record.getString("name"), record.getString("type"))
        return null
    }

    @Synchronized fun rename(old: String, new: String) {
        for (kept in listOf(folder, records)) File(kept, old).renameTo(File(kept, new))
    }

    /** The whole file stays as long as another ID has it. */
    @Synchronized fun remove(id: String) {
        File(folder, id).delete()
        val digest = record(id)?.getString("digest") ?: return
        File(records, id).delete()
        if (records.list().orEmpty().none { record(it)?.getString("digest") == digest }) File(originals, digest).deleteRecursively()
    }

    /** Another account is on this phone, or none. */
    @Synchronized fun removeOriginals() { for (kept in listOf(records, originals)) kept.deleteRecursively() }

    /** Hosts let the files go after 7 days, and so does this phone. For the start of the app, when no part goes on. */
    @Synchronized fun removeOld(now: Long = System.currentTimeMillis()) {
        parts.deleteRecursively()
        for (kept in listOf(folder, records, originals))
            kept.listFiles()?.filter { now - it.lastModified() > 7 * 86_400_000L }?.forEach { it.deleteRecursively() }
    }

    companion object {
        /** As in `res/xml/chat_file_paths.xml`: other apps show what is in it. */
        const val ORIGINALS = "chat-originals"
    }
}

/** Another device that controls an agent, until it lets go. */
internal data class MobileController(val session: String, val epoch: Long)

/** What [MobileChatFileSender] needs of a host's connection. */
internal interface MobileChatFileHost {
    val host: String
    /** Another connection has another one. Null while the host's agents aren't listed. */
    val attachment: String?
    fun runs(target: MobileChatTarget): Boolean
    /** Its agent is in a turn. */
    fun works(target: MobileChatTarget): Boolean
    /** These two answer the ID of the message, whose answer [MobileChatFileSender.answered] gets, or null when it can't go now. */
    fun openFile(target: MobileChatTarget, file: MobileChatFile): String?
    fun putFile(target: MobileChatTarget, id: String, offset: Long, piece: ByteArray): String?
    fun dropFile(target: MobileChatTarget, id: String)
    /** Answers as those two, for [MobileChatFileFetcher.answered]. */
    fun getFile(target: MobileChatTarget, id: String, offset: Long): String?
    /** False when it can't go now. The same request again is safe: the host answers it with the first one's receipt. */
    fun submit(target: MobileChatTarget, request: String, text: String, files: List<String>, takeover: Boolean): Boolean
    /** Gives the host a `!` command, once. [takeover]: whose control of the agent it takes over. */
    fun run(target: MobileChatTarget, request: String, text: String, command: CredSigned, takeover: MobileController?): Boolean
    fun request(id: String): MobilePromptJournal.Record?
    /** A menu of the agent takes the keys. */
    fun menuOpen(target: MobileChatTarget): Boolean
    /** Whether this phone controls the agent, or null when nobody does. */
    fun controls(target: MobileChatTarget): Boolean?
    /** The other device that does. */
    fun controller(target: MobileChatTarget): MobileController?
    /** Asks for control, which comes later. */
    fun takeControl(target: MobileChatTarget, takeover: Boolean)
    /** Answers the ID of the [request], or null when it can't go now. */
    fun closeMenu(target: MobileChatTarget): String?
    /** A message that waits on the host, in the chat that is open. */
    fun kept(request: String): Pair<MobileChatTarget, MobileAgentChat.Kept>?
    /** The chat's ID while the host has it open. */
    fun openChat(target: MobileChatTarget): String?
    /** Asks for a message back that waits on the host. False when it can't go now. */
    fun askBack(target: MobileChatTarget, request: String): Boolean
}

/**
 * Sends chat messages, each after its files are on the host. The messages wait here until the chat shows them, not in a
 * page or a connection: closing the chat or losing the host doesn't stop them. The twin of the Mac's and the iPhone's
 * `ChatFileSender`. All operations run on the UI thread.
 */
internal class MobileChatFileSender(private val pieceBytes: Int, private val now: () -> Long,
    /** Files go the other way too, without waiting for these. */
    val fetcher: MobileChatFileFetcher,
    /** The file's ID changed. */
    private val renamed: (old: String, new: String) -> Unit,
    /** The messages or what they are doing changed. */
    private val changed: () -> Unit,
    /** The host has more of a message's files. */
    private val progressed: (Message) -> Unit) {

    sealed interface State {
        /** It is on its way with its files, or waits for the host to come back. */
        data object Sending : State
        /** The host has every file, and the message. */
        data object Sent : State
        /** The agent was working when it got the message. It reads it at its next step. */
        data object Queued : State
        /** Another device controls this agent. Nothing goes on until the owner takes over. */
        data object Held : State
        /** The agent has a menu open, which would take the message's keys. */
        data object Menu : State
        data class Failed(val reason: String) : State
        /** Its text and files belong in the message box again, with why unless the owner asked for it. */
        data class Back(val why: String?) : State
    }

    /** Only the sender changes one. */
    class Message(val id: String, val target: MobileChatTarget, val text: String, var files: List<MobileChatFile>,
        /** A real-time discussion sent it. */
        val discussed: Boolean) {
        var state: State = State.Sending
        /** The bytes the host has of all files. */
        var received = 0L
        val total get() = files.sumOf { it.size }
        /** A `!` command. Its owner confirms each try, so it never goes again by itself. */
        var isCommand = false
        /** Not while the host may have the message: sent again, the agent would get it twice. */
        val canCancel get() = state != State.Sent && state != State.Queued && !given
        var request = id
        var submitted: Submission? = null
        /** The host was given it and hasn't refused it. */
        var given = false
        var tries = 0
        var takeover = false
        /** The device that stopped a `!` command. */
        var controller: MobileController? = null
        /** The agent's menu closes before the message goes. */
        var closing: Closing? = null
        /** The host keeps it until the agent can take it. */
        var isKept = false
        /** The owner takes it back, and the host hasn't answered yet. [askedIn] is the chat in which it was asked. */
        var isAskedBack = false
        var askedIn: String? = null
        /** Another device sent it. It is here only while the owner takes it back. */
        var isAnothers = false
        /** It has files that this phone doesn't have. */
        var lacksFiles = false
        val percent get() = if (total == 0L) 0 else (received * 100 / total).toInt()
    }
    data class Submission(val at: Long, val attachment: String?)

    /** [since]: when the host was first there for it. [request] closes the menu. */
    class Closing(var since: Long? = null, var request: String? = null)

    /** What the host has of a file. */
    data class Received(val file: String, val bytes: Long, val ready: Boolean)

    /** The file on its way to one host. The Station's queue to a host is shared, so there is one at a time. */
    private class Upload(val message: String, var heardAt: Long) {
        var index = 0
        /** The connection the file was opened on. Another one needs it opened again. */
        var attachment: String? = null
        var opened = false
        var next = 0L
        var received = 0L
        /** What the host hasn't answered yet, by the message's ID: the end of a piece, or null for the opening. */
        val waiting = mutableMapOf<String, Long?>()
        var notBefore = 0L
    }

    private companion object {
        const val WINDOW = 4
        const val PATIENCE = 20_000L
        const val MAXIMUM_TRIES = 5
        /** Of UTF-8. The host refuses a longer prompt. */
        const val MAXIMUM_TEXT = 32_768
        val REFUSED = setOf("rejected", "refused", "takeoverRequired")
        /** The host's words when a menu is in the way. */
        const val MENU_OPEN = "a menu is open in the agent; close it, then send"
        const val UNCLEAR = "It isn’t clear whether the agent got this message."
    }

    var messages = emptyList<Message>()
        private set
    /** The requests of a discussion's messages that the agent has, by the message's ID. Only while the app runs. */
    var discussed = emptyMap<String, String>()
        private set
    private val uploads = mutableMapOf<String, Upload>()

    /** Queues a message. [through] is its host's connection, if there is one now. */
    fun send(text: String, files: List<MobileChatFile>, target: MobileChatTarget, through: MobileChatFileHost?,
        discussed: Boolean = false): String {
        if (text.toByteArray().size > MAXIMUM_TEXT) throw MobileChatFileRefusal.tooLong()
        val message = Message(UUID.randomUUID().toString(), target, text, files, discussed)
        messages = messages + message
        changed()
        through?.let(::advance)
        return message.id
    }

    /** Sends a `!` command right after its owner's yes, [again] in the place of the message that didn't get through. If
     * another device's control stopped that one, this takes over. False: it can't go now, and nothing was sent. */
    fun run(text: String, request: String, command: CredSigned, target: MobileChatTarget, through: MobileChatFileHost,
        again: String?): Boolean {
        val old = messages.find { it.id == again }
        if (!through.run(target, request, text, command, takeover = old?.takeIf { it.state == State.Held }?.controller)) return false
        val message = old ?: Message(request, target, text, emptyList(), discussed = false).also { messages = messages + it }
        message.isCommand = true
        message.request = request
        message.state = State.Sending
        message.submitted = Submission(now(), through.attachment)
        message.given = true
        changed()
        return true
    }

    /** Keeps a `!` command in the chat until its owner takes over the agent. False: no other device controls it, or they
     * are doing that. */
    fun hold(text: String, target: MobileChatTarget, through: MobileChatFileHost, again: String?): Boolean {
        val old = messages.find { it.id == again }
        val controller = through.controller(target)?.takeIf { old?.state != State.Held } ?: return false
        val message = old ?: Message(UUID.randomUUID().toString(), target, text, emptyList(), discussed = false).also { messages = messages + it }
        message.isCommand = true
        message.controller = controller
        message.state = State.Held
        changed()
        return true
    }

    /** Why a `!` command couldn't be tried again. */
    fun notRun(id: String, why: String) { messages.find { it.id == id }?.let { change(it, State.Failed(why)) } }

    /** One of an agent's messages is on its way or waits on the host. */
    fun hasUnderway(target: MobileChatTarget) =
        messages.any { it.target == target && (it.state == State.Sending || it.state == State.Sent || it.state == State.Queued) }

    /** Takes back a message the host doesn't have yet. Its text and files go back into the box; the copies stay. */
    fun cancel(id: String, through: MobileChatFileHost?): Message? {
        val message = messages.find { it.id == id }?.takeIf { it.canCancel } ?: return null
        messages = messages - message
        uploads.values.removeAll { it.message == id }
        message.files.forEach { through?.dropFile(message.target, it.id) }
        changed()
        through?.let(::advance)
        return message
    }

    /** Takes back a message that waits on the host, whoever sent it. It is [State.Back] once the host says so: the agent may
     * have it already. */
    fun askBack(request: String, through: MobileChatFileHost?) {
        if (messages.none { it.request == request }) through?.kept(request)?.takeIf { it.second.text != null }
            ?.let { (target, kept) -> adopt(kept, target).isAnothers = true }
        val message = messages.find { it.request == request }?.takeIf { it.isKept && !it.isAskedBack } ?: return
        message.isAskedBack = true
        changed()
        through?.let(::advance)
    }

    /** The host's answer. Without the message it is on its way to the agent, or its sender has it. */
    fun answeredBack(request: String, cancelled: Boolean) {
        val message = messages.find { it.request == request }?.takeIf { it.isAskedBack } ?: return
        if (cancelled) giveBack(message)
        else if (message.isAnothers) remove(message)
        else { message.isAskedBack = false; message.askedIn = null; changed() }
    }

    /** The host has a message that isn't here. */
    private fun adopt(kept: MobileAgentChat.Kept, target: MobileChatTarget): Message {
        val message = Message(kept.request, target, kept.text.orEmpty(), emptyList(), discussed = false)
        message.state = State.Sent
        message.given = true
        message.isKept = true
        message.lacksFiles = kept.files.isNotEmpty()
        messages = messages + message
        return message
    }

    /** One more message waits on the host. One of this phone's that isn't here is from before the app started again. */
    fun keeps(kept: MobileAgentChat.Kept, target: MobileChatTarget, isOwn: Boolean) {
        val message = messages.find { it.request == kept.request }
        if (message != null) message.isKept = true
        else if (isOwn) adopt(kept, target).submitted = Submission(now(), null)
        else return
        changed()
    }

    /** Of an agent's messages only these wait on the host. */
    fun keepsOnly(requests: List<String>, target: MobileChatTarget) {
        val other = messages.filter { it.target == target && it.isKept != (it.request in requests) }
        other.forEach { it.isKept = !it.isKept }
        if (other.isNotEmpty()) changed()
    }

    /** The host knows nothing any more of what an agent that is gone was sent. */
    fun forgotten(target: MobileChatTarget) = messages.filter { it.target == target && it.given }.forEach { refuse(it, UNCLEAR) }

    /** Goes on with a message that stopped; [takeover] moves control of the agent here. A menu that is in the way is closed. */
    fun retry(id: String, takeover: Boolean, through: MobileChatFileHost?) {
        val message = messages.find { it.id == id && !it.isCommand } ?: return
        if (message.state == State.Held) message.takeover = takeover
        else if (message.state != State.Menu && message.state !is State.Failed) return
        message.closing = if (message.state == State.Menu || message.closing != null) Closing() else null
        message.state = State.Sending
        message.tries = 0
        message.submitted = null
        changed()
        through?.let(::advance)
    }

    /** The chat shows the message, so it no longer waits here. */
    fun arrived(request: String) {
        val message = messages.find { it.request == request } ?: return
        if (message.discussed) discussed = discussed + (message.id to request)
        remove(message)
    }

    /** Its files stay for the chat. */
    private fun remove(message: Message) {
        messages = messages - message
        changed()
    }

    /** The chat marks a discussion's messages. */
    fun isDiscussed(request: String?) = discussed.containsValue(request) || messages.any { it.discussed && it.request == request }

    /** Another account is on this phone, or none. */
    fun clear() {
        messages = emptyList()
        discussed = emptyMap()
        uploads.clear()
        fetcher.clear()
    }

    /** Takes the messages to a host one step further. */
    fun advance(through: MobileChatFileHost) {
        val attachment = through.attachment ?: return
        fetcher.advance(through)
        follow(through, attachment)
        for (message in messages.filter { it.isAskedBack && it.target.host == through.host }) {
            // Asked again in another chat: the answer may have been lost with the last one.
            val chat = through.openChat(message.target)?.takeIf { it != message.askedIn } ?: continue
            if (through.askBack(message.target, message.request)) message.askedIn = chat
        }
        // One without files doesn't wait for another one's files.
        for (hasFiles in listOf(false, true))
            messages.find { it.state == State.Sending && !it.isCommand && it.files.isNotEmpty() == hasFiles && it.target.host == through.host }
                ?.let { proceed(it, through, attachment) }
    }

    private fun proceed(message: Message, through: MobileChatFileHost, attachment: String) {
        if (!through.runs(message.target)) {
            message.given = false
            stop(message, "This agent isn’t running any more.")
            return
        }
        if (MobileSessionCommands.isInChat(message.text)) {
            // A discussion may write one. Tried again, it asks its owner.
            message.isCommand = true
            stop(message, MobileSessionCommands.reasonInChat("a ! command needs its confirmation"))
            return
        }
        if (message.files.isNotEmpty() && message.text.trimStart().startsWith('/')) {
            stop(message, "A command can’t have files.")
            return
        }
        if (!closedMenu(message, through)) return
        if (message.files.isEmpty()) { submit(message, through, attachment); return }
        val upload = uploads[through.host]?.takeIf { it.message == message.id }
            ?: Upload(message.id, now()).also { uploads[through.host] = it }
        if (now() < upload.notBefore) return
        if (upload.attachment != attachment) {
            upload.attachment = attachment
            upload.opened = false
            upload.waiting.clear()
        }
        if ((upload.opened || upload.waiting.isNotEmpty()) && now() - upload.heardAt >= PATIENCE) {
            reopen(message, upload, after = 0)
            if (message.state != State.Sending) return
        }
        val file = message.files.getOrNull(upload.index)
        // One the host may have goes again as it was. The host says so if it needs the files again.
        if (file == null || message.given) submit(message, through, attachment)
        else if (upload.opened) put(message, file, upload, through)
        else if (upload.waiting.isEmpty()) {
            upload.waiting[through.openFile(message.target, file) ?: return] = null
            upload.heardAt = now()
        }
    }

    /** The host's answer to one of a file's messages: what it has of the file, or the code of its refusal. */
    fun answered(asked: String, reply: Received?, code: String?, through: MobileChatFileHost) {
        val upload = uploads[through.host]?.takeIf { asked in it.waiting } ?: return
        val end = upload.waiting.remove(asked)
        val message = messages.find { it.id == upload.message && it.state == State.Sending } ?: return
        val file = message.files.getOrNull(upload.index) ?: return
        upload.heardAt = now()
        if (reply == null || reply.file != file.id) {
            refused(code, message, file, upload)
            advance(through)
            return
        }
        if (reply.bytes > upload.received) message.tries = 0
        upload.received = reply.bytes
        val shown = message.percent
        message.received = message.files.take(upload.index).sumOf { it.size } + minOf(reply.bytes, file.size)
        if (reply.ready) {
            upload.index++
            upload.opened = false
            upload.received = 0
            upload.waiting.clear()
        } else if (end == null) {
            upload.opened = true
            upload.next = reply.bytes
        } else if (reply.bytes != end) reopen(message, upload, after = 0)
        if (message.percent != shown) progressed(message)
        advance(through)
    }

    private fun put(message: Message, file: MobileChatFile, upload: Upload, through: MobileChatFileHost) {
        while (upload.opened && upload.waiting.size < WINDOW && upload.next < file.size) {
            val piece = piece(file, upload.next)
            if (piece == null) { stop(message, "${file.name} changed. Add it again."); return }
            val id = through.putFile(message.target, file.id, upload.next, piece)
            if (id == null) {
                // The connection doesn't take it now. What the host has decides where to go on.
                upload.opened = false
                upload.waiting.clear()
                upload.notBefore = now() + 1_000
                return
            }
            upload.next += piece.size
            upload.waiting[id] = upload.next
        }
    }

    private fun piece(file: MobileChatFile, offset: Long): ByteArray? = try {
        RandomAccessFile(file.file, "r").use {
            it.seek(offset)
            ByteArray(minOf(pieceBytes.toLong(), file.size - offset).toInt()).also(it::readFully)
        }
    } catch (_: IOException) { null }

    /** Asks the host again what it has of the current file, and goes on from there. */
    private fun reopen(message: Message, upload: Upload, after: Long) {
        if (++message.tries > MAXIMUM_TRIES) { stop(message, "The files couldn’t be sent. Try again."); return }
        upload.opened = false
        upload.waiting.clear()
        upload.heardAt = now()
        upload.notBefore = now() + after
    }

    private fun refused(code: String?, message: Message, file: MobileChatFile, upload: Upload) {
        when (code) {
            "no_space" -> stop(message, "The host has no room for these files.")
            "digest_mismatch" -> stop(message, "${file.name} changed. Add it again.")
            "session_closed", "stale_target", "unknown_session" -> stop(message, "This agent isn’t running any more.")
            "forbidden", "unauthorized" -> stop(message, "This device may not send files to this agent.")
            "request_id_reused" -> {
                // The host hasn't let the old one go yet.
                val new = file.copy(id = UUID.randomUUID().toString())
                message.files = message.files.map { if (it.id == file.id) new else it }
                // It says something else now than the request the host refused.
                message.request = UUID.randomUUID().toString()
                renamed(file.id, new.id)
                reopen(message, upload, after = 0)
                changed()
            }
            else -> reopen(message, upload, after = (message.tries + 1) * 1_000L)
        }
    }

    /** Closes the agent's menu, which needs control. True once none is open. */
    private fun closedMenu(message: Message, through: MobileChatFileHost): Boolean {
        val closing = message.closing ?: return true
        val since = closing.since ?: now().also { closing.since = it }
        val status = closing.request?.let(through::request)?.status
        // Only an open menu is closed: without one, the same request would stop the agent's work.
        if (status == "completed" || (closing.request == null && !through.menuOpen(message.target))) {
            message.closing = null
            return true
        }
        if (status in REFUSED || status == "outcome_unknown" || now() - since >= PATIENCE)
            stop(message, "The menu didn’t close. Close it in the agent’s terminal.")
        else if (closing.request == null) when (through.controls(message.target)) {
            true -> closing.request = through.closeMenu(message.target)
            false -> if (message.takeover) through.takeControl(message.target, takeover = true) else change(message, State.Held)
            null -> through.takeControl(message.target, takeover = false)
        }
        return false
    }

    private fun submit(message: Message, through: MobileChatFileHost, attachment: String) {
        if (message.submitted != null ||
            !through.submit(message.target, message.request, message.text, message.files.map { it.id }, message.takeover)) return
        message.submitted = Submission(now(), attachment)
        message.given = true
        message.takeover = false
        changed()
    }

    /** Reads what became of the messages the host was given. */
    private fun follow(through: MobileChatFileHost, attachment: String) {
        for (message in messages.filter { it.submitted != null && it.target.host == through.host }) {
            val record = through.request(message.request)
            if (record?.status in REFUSED) message.given = false
            when (record?.status) {
                "rejected" -> when {
                    message.isCommand -> refuse(message, MobileSessionCommands.reasonInChat(record.detail))
                    record.detail == MENU_OPEN -> refuse(message, State.Menu)
                    // Whoever took it back has its text.
                    record.detail == "cancelled" -> if (message.isAskedBack) giveBack(message) else remove(message)
                    message.state == State.Sent && !message.text.trimStart().startsWith('/') ->
                        giveBack(message, record.detail?.let(::sentence) ?: "The host couldn’t give this message to the agent.")
                    else -> refuse(message, record.detail?.let(::sentence) ?: "The host refused this message.")
                }
                "completed" ->
                    if (record.detail == "delivered while busy" && through.works(message.target)) change(message, State.Queued)
                    else arrived(message.request)
                "outcome_unknown" ->
                    if (record.detail == "write interrupted") refuse(message, UNCLEAR)
                    else arrived(message.request)
                "accepted", "executing" -> change(message, State.Sent)
                "takeoverRequired" -> { message.controller = record.holder; change(message, State.Held) }
                "refused" -> if (message.state == State.Sending) {
                    message.submitted = null
                    if (message.isCommand) refuse(message, MobileSessionCommands.reasonInChat(record.detail))
                    else if (record.detail == "files_not_ready" && message.tries < MAXIMUM_TRIES) {
                        message.tries++
                        uploads.remove(through.host)
                    } else if (record.detail == MENU_OPEN) refuse(message, State.Menu)
                    else {
                        // Without words from the host there is only a code.
                        refuse(message, record.detail?.takeIf { ' ' in it }?.let(::sentence)
                            ?: if (record.detail == "invalid_request" && message.text.trimStart().startsWith('/')) "Commands can’t be sent from the chat yet."
                            else "The host didn’t take this message. Try again.")
                    }
                }
                // Only its receipt says what became of a command: it doesn't go again.
                else -> if (!message.isCommand) {
                    val submitted = requireNotNull(message.submitted)
                    if (submitted.attachment != attachment) message.submitted = Submission(now(), attachment)
                    else if (message.state == State.Sending && now() - submitted.at >= PATIENCE)
                        stop(message, "It isn’t clear whether the host has this message. Try again.")
                }
            }
        }
    }

    private fun sentence(detail: String) = detail.replaceFirstChar(Char::uppercase) + "."

    /** Sent again, it is another request. */
    private fun refuse(message: Message, state: State) {
        message.given = false
        message.request = UUID.randomUUID().toString()
        stop(message, state)
    }

    private fun refuse(message: Message, reason: String) = refuse(message, State.Failed(reason))

    private fun giveBack(message: Message, why: String? = null) {
        message.isKept = false
        message.isAskedBack = false
        message.isAnothers = false
        val notes = listOfNotNull(why, "This message had files. Add them again.".takeIf { message.lacksFiles })
        refuse(message, State.Back(notes.joinToString(" ").ifEmpty { null }))
    }

    private fun stop(message: Message, reason: String) = stop(message, State.Failed(reason))

    private fun stop(message: Message, state: State) {
        uploads.values.removeAll { it.message == message.id }
        message.closing = null
        change(message, state)
    }

    private fun change(message: Message, state: State) {
        if (message.state == state) return
        message.state = state
        changed()
    }
}

/** How Flutter gets the files and the messages with them. */
internal class MobileChatFileRows(private val isHere: (id: String) -> Boolean = { false }, private val picture: (id: String) -> String?) {
    fun row(file: MobileChatFile) = row(file.id, file.name, file.size, file.mediaType)

    /** What is still on this phone opens, also after the host let it go. */
    fun row(file: MobileSentFile) = row(file.id, file.name, file.size, file.mediaType) +
        mapOf("digest" to file.digest, "removed" to (file.removed && !isHere(file.id)))

    private fun row(id: String, name: String, size: Long, mediaType: String): Map<String, Any?> = mapOf(
        "id" to id, "name" to name, "size" to size, "mediaType" to mediaType,
        "picture" to if (mediaType.startsWith("image/")) picture(id) else null, "removed" to false)

    /** [reached]: the message's host is connected. */
    fun row(message: MobileChatFileSender.Message, reached: Boolean): Map<String, Any?> = mapOf(
        "requestId" to message.id, "text" to message.text, "files" to message.files.map(::row),
        "sent" to message.received, "total" to message.total,
        "state" to when (message.state) {
            // A command doesn't wait for its host.
            MobileChatFileSender.State.Sending -> if (reached || message.isCommand) "sending" else "waiting"
            MobileChatFileSender.State.Sent -> if (message.isKept) "kept" else "sent"
            MobileChatFileSender.State.Queued -> "queued"
            MobileChatFileSender.State.Held -> "held"
            MobileChatFileSender.State.Menu -> "menu"
            is MobileChatFileSender.State.Failed -> "failed"
            is MobileChatFileSender.State.Back -> "back"
        },
        "detail" to when (val state = message.state) {
            is MobileChatFileSender.State.Failed -> state.reason
            is MobileChatFileSender.State.Back -> state.why
            else -> null
        }, "canCancel" to message.canCancel,
        "discussed" to message.discussed)

    /** The messages the open chat doesn't show yet: those that wait on the host, whichever device sent them, then this
     * phone's own on their way. [controls] agents on this host; [anyway]: the host sets the typed text aside right now. */
    fun sending(own: List<MobileChatFileSender.Message>, chat: MobileAgentChat, controls: Boolean, anyway: Boolean): List<Map<String, Any?>> {
        val shown = chat.said.mapNotNull { it.request }.toSet()
        val kept = chat.waiting.filter { it.text != null && it.request !in shown }.take(32)
        val requests = kept.map { it.request }
        return kept.map { message ->
            val here = own.find { it.request == message.request }
            mapOf("requestId" to (here?.id ?: message.request), "text" to message.text, "files" to message.files.map(::row), "sent" to 0L, "total" to 0L,
                "state" to "kept", "reason" to chat.why?.reason, "canCancel" to (controls && here?.isAskedBack != true), "discussed" to false,
                // It sends all that wait, so it stands under the last.
                "anyway" to (message === kept.last() && controls && chat.why?.anyway == true && !anyway))
        } + own.filter { !it.isAnothers && it.request !in requests }.map { row(it, reached = true) }
    }

    /** Chats that aren't followed now, for the messages that wait in them. [trusts] has the listed hosts. */
    fun waitingChats(messages: List<MobileChatFileSender.Message>, followed: Set<MobileChatTarget>, trusts: Map<String, Long>,
        owner: String, reached: (host: String) -> Boolean): List<Map<String, Any?>> =
        messages.filter { !it.isAnothers && it.target !in followed && trusts[it.target.host] == it.target.trust }.groupBy { it.target }
            .entries.take(32).map { (target, waiting) ->
                mapOf("target" to target.presentation(owner), "messages" to emptyList<Any>(), "loading" to true, "earlier" to "none",
                    "canRetryChat" to false, "sending" to waiting.map { row(it, reached(target.host)) })
            }
}
