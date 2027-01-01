package build.agora.astation_mobile

import build.agora.astation_mobile.MobileRoomHTTP.Entry
import build.agora.astation_mobile.MobileRoomHTTP.Person
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** A voice that can also go into a room with other people. */
internal interface MobileRoomVoice : MobileTalkVoice {
    /** Somebody came into the channel, or left it. */
    var passed: (uid: Long, isIn: Boolean) -> Unit
    /** Of the others, those who speak now. */
    var spoke: (Set<Long>) -> Unit
    /** This person speaks, or not any more. */
    var ownSpoke: (Boolean) -> Unit
    /** Leaves the channel it is in for the room's. The microphone stays as muted as it is. */
    fun move(place: MobileTalkReply.Started, hearing: Set<Long>)
    /** Only these, never everybody who is in the channel. */
    fun hear(uids: Set<Long>)
    fun renew(token: String)
}

/** Where the canvas of a session is: a channel of Agora's Signaling, and this phone's login there. */
internal data class MobileRoomLive(val appId: String, val uid: Long, val channel: String,
    /** The messages are encrypted with it. */
    val key: String, val token: String,
    /** The owner's device that keeps the canvas. Null while none is in. */
    val keeper: Long?,
    /** Everybody else is a guest. */
    val owners: Set<Long>) {
    val presentation get() = mapOf("appId" to appId, "uid" to uid, "channel" to channel, "key" to key, "token" to token,
        "owners" to owners.sorted()) + (keeper?.let { mapOf("keeper" to it) } ?: emptyMap())
}

/** A room at the Portal, for a device in it: who is there, the link, and whom the one voice AI hears. What must happen
 * again and again hangs on [tick]. The twin of `RemoteRoom`. All runs on [scope]'s one thread. */
internal class MobileRoom(private var portal: MobileRoomHTTP, private val voice: MobileRoomVoice, private val scope: CoroutineScope,
    private val now: () -> Long,
    /** Tells the Station whom the voice AI hears. */
    private val tell: (MobileTalkRequest.Room) -> Unit) {
    sealed interface Event {
        data class Joined(val names: List<String>) : Event
        data class Left(val names: List<String>) : Event
        /** In the room's channel from now on, or in its next one. Turns are counted anew there. */
        data object Moved : Event
        /** The voice AI came into the channel, and counts its turns anew. */
        data object VoiceCame : Event
        /** The owner's voice AI hears somebody else, or is changing to them. */
        data object Hears : Event
        /** The owner's answer to this guest. */
        data object NotNow : Event
        data class Over(val why: MobileRoomFailure) : Event
        data class Trouble(val text: String) : Event
        /** Others are there than before, or want something else. */
        data object People : Event
        /** Everybody has the canvas from now on, or nobody else any more, or [live] is a new one. */
        data object Canvas : Event
    }

    /** What the Station knows, and until when the voice AI's token is good. */
    private data class Told(val room: MobileTalkRequest.Room, val until: Long)

    var heard: (Event) -> Unit = {}
    var entry: Entry? = null
        private set(value) {
            field = value
            val me = value?.me ?: return
            val ends = me.expiresAt ?: return
            if (me.token == null) return
            // For a token that has just come it can't be that late: this device's clock is wrong.
            renewAt = (ends - TOKEN_LOST).takeIf { it > now() }
        }
    private var renewAt: Long? = null
    /** Null while nobody new can join. The Portal can't give the same one again. */
    var link: String? = null
        private set
    /** While everybody draws on the canvas. */
    var live: MobileRoomLive? = null
        private set
    /** The owner wants the canvas for themselves, whatever the Portal still says. */
    private var isAlone = false
    /** The Portal doesn't know that yet. */
    private var nextAlone: Long? = null
    /** The app's voice is in the room. */
    private var isIn = false
    private var id: String? = null
    private var isOver = false
    private var isEnded = false
    /** One request at a time, so that no late answer undoes what a newer one said. */
    private val turn = Mutex()
    private var nextBeat = 0L
    private var lastBeat = 0L
    private var isBeating = false

    /** The owner's voice AI is in the room. A guest's app never says so. */
    var isHere = false
        private set
    /** Whom it shall hear. */
    var hears = 0L
        private set
    /** Whom it hears, as the Station says. */
    private var listensTo: Long? = null
    /** Whom the Portal named last. */
    private var named: Long? = null
    private var told: Told? = null
    /** The Station hasn't answered that yet. */
    private var isWaiting = false
    private var nextVoice = 0L
    private var isNaming = false
    private var wasRefused = false
    private var answer: CompletableDeferred<Unit>? = null
    /** Those whom "Not Now" is on its way to. */
    private val refusing = mutableSetOf<Long>()
    /** Whose words the voice AI writes down: the person it heard as it came. A late one is still theirs. */
    var wordsOf: Person? = null
        private set
    /** It came since the last beat, and the Portal may know better. */
    private var isNew = false

    val me get() = entry?.let { entry -> entry.people.find { it.uid == entry.me.uid } }
    val guests get() = entry?.people?.filterNot { it.isOwner }.orEmpty()
    fun isVoice(uid: Long) = uid == entry?.voice
    private fun person(uid: Long?) = entry?.people?.find { it.uid == uid }

    // In and out

    /** Makes the room and takes the voice AI and the app's voice there. When something fails, there is no room. */
    suspend fun open() {
        try {
            make(voiceAI = true)
            val room = voiceComes()
            still()
            // The voice AI goes first, and what is said meanwhile is still heard in the old channel.
            val answer = CompletableDeferred<Unit>()
            this.answer = answer
            tell(room)
            answer.await()
            still()
            begin()
        } catch (error: Exception) {
            entry = null
            link = null
            isHere = false
            end()
            throw error
        }
    }

    /** A new one. The app's voice goes there with [begin]. */
    suspend fun make(voiceAI: Boolean) {
        val made = portal.create(voiceAI)
        id = made.id
        still()
        enter(made.id)
        link = made.link
    }

    /** One that is there already. */
    suspend fun enter(id: String) {
        this.id = id
        isIn(portal.enter(id))
    }

    /** Somebody else's, as a guest. */
    suspend fun join(token: String, name: String) {
        val (portal, entry) = portal.join(token, name)
        this.portal = portal
        id = entry.id
        isIn(entry)
    }

    private fun isIn(entry: Entry) {
        this.entry = entry
        lastBeat = now()
        nextBeat = lastBeat + BEAT_EVERY
        still()
    }

    fun begin() {
        isIn = true
        move()
        follow(entry?.live)
        voice.passed = ::passed
    }

    private fun still() { if (isOver) throw CancellationException("The discussion ended") }

    /** For everybody. */
    suspend fun end() {
        isOver = true
        answered(CancellationException("The discussion ended"))
        // It may still be in the making, which ends it then.
        val id = id
        if (id == null || isEnded) return
        isEnded = true
        // Until the Portal knows, the others go on.
        for (pause in END_AGAIN) {
            try { return portal.end(id) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) { delay(pause) }
        }
    }

    /** Without this device the others go on. */
    suspend fun leave() {
        isOver = true
        isEnded = true
        val entry = entry ?: return
        try { portal.leave(entry.id, entry.lease) } catch (cancelled: CancellationException) { throw cancelled } catch (_: Exception) {}
    }

    private fun move() {
        val entry = entry ?: return
        voice.move(MobileTalkReply.Started("", entry.appId, entry.channel, entry.me.uid, entry.me.token ?: return), others)
        wordsOf = person(entry.hears)
        heard(Event.Moved)
    }

    /** Everybody else's voice, and the voice AI's. */
    private val others get() = entry?.let { entry -> (entry.people.map { it.uid } + listOfNotNull(entry.voice)).toSet() - entry.me.uid }.orEmpty()

    /** The Portal knows who that is, that they have left, or whom the voice AI hears now. */
    private fun passed(uid: Long, came: Boolean) {
        nextBeat = 0
        if (!came || !isVoice(uid)) return
        wordsOf = person(entry?.hears)
        isNew = true
        heard(Event.VoiceCame)
    }

    // Once a second

    fun tick() {
        if (!isIn || isOver) return
        if (!isBeating && now() >= nextBeat) beat()
        nextAlone?.let { if (now() >= it) sayAlone() }
        nameVoice()
    }

    /** Somebody's question for the voice AI waits for an answer, or may come. */
    private val isWatching get() = me?.let { it.asks || it.isOwner && entry?.voiceAI == true && guests.isNotEmpty() } == true

    private fun beat() {
        val isFirst = isNew
        isBeating = true
        isNew = false
        nextBeat = now() + BEAT_EVERY
        scope.launch {
            try {
                follow(turn.withLock {
                    val entry = entry ?: throw CancellationException("The discussion ended")
                    portal.beat(entry.id, entry.lease, entry.epoch, renew = missesLive || renewAt?.let { it <= now() } == true)
                })
                lastBeat = now()
                if (isFirst) wordsOf = person(entry?.hears)
                beatSoon(isWatching)
            } catch (error: Exception) {
                failed(error)
                if (now() - lastBeat >= LEASE) failed(MobileRoomFailure(MobileRoomFailure.Kind.OVER, "lost"))
                isNew = isNew || isFirst
                beatSoon()
            }
            isBeating = false
            nameVoice()
        }
    }

    private fun beatSoon(needed: Boolean = true) { if (needed) nextBeat = minOf(nextBeat, now() + BEAT_AGAIN) }

    private fun follow(new: Entry) {
        val old = entry
        if (old == null || isOver) return
        // Its new token comes with it, else the next beat asks again.
        if (new.epoch != old.epoch && new.me.token == null) return
        val before = guests
        val heardBefore = others
        val asked = me?.asks == true
        entry = new
        if (new.epoch != old.epoch) {
            nextVoice = 0
            move()
        } else {
            new.me.token?.let(voice::renew)
            if (others != heardBefore) voice.hear(others)
        }
        follow(new.live)
        returnToOwner()
        if (asked && me?.asks != true && new.hears != null && new.hears != new.me.uid) heard(Event.NotNow)
        // Turned off on another device.
        if (!new.linkOn) link = null
        if (new.people != old.people || new.hears != old.hears || new.linkOn != old.linkOn) heard(Event.People)
        fun new(guests: List<Person>, than: List<Person>) = guests.filter { guest -> than.none { it.uid == guest.uid } }.map { it.name }
        new(before, guests).let { if (it.isNotEmpty()) heard(Event.Left(it)) }
        new(guests, before).let { if (it.isNotEmpty()) heard(Event.Joined(it)) }
    }

    /** Everybody draws, and this phone's login is on its way or was lost. */
    private val missesLive get() = !isAlone && entry?.canvas == true && live == null

    private fun follow(new: MobileRoomHTTP.Live?) {
        val entry = entry ?: return
        val old = live
        val shared = !isAlone && entry.canvas
        if (!shared) live = null
        else if (new != null) (new.token ?: old?.takeIf { it.channel == new.channel }?.token)?.let { token ->
            live = MobileRoomLive(entry.appId, entry.me.uid, new.channel, new.key, token, new.keeper,
                entry.people.filter { it.isOwner }.map { it.uid }.toSet())
        }
        // The Portal gives a token as soon as it can.
        beatSoon(missesLive)
        if (live != old) heard(Event.Canvas)
    }

    private fun failed(error: Exception) {
        if (!isOver && error is MobileRoomFailure && error.kind == MobileRoomFailure.Kind.OVER) heard(Event.Over(error))
    }

    // Whom the voice AI hears

    /** This device first, as the owner, and the guests. */
    private val people get() = (listOfNotNull(me) + guests).map { MobileTalkRequest.Room.Person(it.uid, it.name, it.uid == entry?.me?.uid) }

    /** The Station hasn't said yet that it hears this person. */
    val isChanging get() = isHere && listensTo != hears

    /** Guests who want it to hear them. */
    val wishes get() = if (isHere) guests.filter { it.asks && it.uid != hears && it.uid !in refusing } else emptyList()

    /** It begins with the owner, also when it comes back. */
    suspend fun voiceComes(): MobileTalkRequest.Room {
        val me = me ?: throw CancellationException("The discussion ended")
        hears = me.uid
        listensTo = null
        val first = name(me.uid)
        told = first
        isHere = true
        isWaiting = true
        return first.room
    }

    fun voiceLeft() {
        val me = me ?: return
        if (!isHere) return
        isHere = false
        hears = me.uid
        listensTo = null
        named = null
        told = null
        entry = entry?.copy(hears = null)
        heard(Event.Hears)
        scope.launch { try { asking { portal.voiceLeft(it) } } catch (_: Exception) {} }
    }

    /** Null is the owner. */
    fun letHear(guest: Long?) {
        val uid = guest ?: me?.uid ?: return
        if (uid == hears) return
        hears = uid
        nextVoice = 0
        heard(Event.Hears)
        nameVoice()
    }

    /** They are done, have left or were taken out. */
    private fun returnToOwner() {
        val entry = entry ?: return
        if (!isHere) return
        val isDone = entry.hears == null && named == hears
        if (isDone) { named = null; told = null }
        if (!isDone && person(hears) != null) return
        hears = entry.me.uid
        nextVoice = 0
        heard(Event.Hears)
    }

    /** The Portal first, then the Station. Other people or names alone are only for the Station. */
    private fun nameVoice() {
        // A beat may bring another channel, and with it another token.
        if (!isHere || !isIn || isOver || isBeating || isNaming) return
        val told = told?.takeIf {
            it.room.channel == entry?.channel && it.room.hears == hears && entry?.hears == hears && it.until > now() + TOKENS_END
        }
        if (told != null) {
            if (told.room.people == people) return
            return say(told.copy(room = told.room.copy(people = people)))
        }
        // Also with a wrong clock, for which each new token ends at once.
        if (now() < nextVoice) return
        isNaming = true
        nextVoice = now() + BEAT_AGAIN
        val uid = hears
        scope.launch {
            try {
                val new = name(uid)
                // Nobody has chosen somebody else meanwhile.
                if (isHere && !isOver && uid == hears) say(new)
            } catch (error: Exception) {
                failed(error)
                if ((error as? MobileRoomFailure)?.code == "not_there" && uid == hears) { nextBeat = 0; letHear(null) }
            }
            isNaming = false
            nameVoice()
        }
    }

    private fun say(new: Told) {
        told = new
        isWaiting = true
        tell(new.room)
    }

    private suspend fun name(uid: Long): Told {
        val new = turn.withLock {
            portal.voice(requireNotNull(id), uid).also {
                // A new channel, of which the next beat tells.
                if (it.epoch != entry?.epoch) { nextBeat = 0; throw MobileRoomFailure(MobileRoomFailure.Kind.UNAVAILABLE) }
                named = uid
                entry = entry?.copy(hears = uid)?.with(uid, asks = false)
            }
        }
        return Told(MobileTalkRequest.Room(new.appId, new.channel, MobileTalkRequest.Room.Voice(new.uid, new.token), uid, people), new.expiresAt)
    }

    /** The Station's answer, and later when the voice AI has left by itself. */
    fun listens(channel: String, uid: Long?) {
        if (channel != entry?.channel) return
        listensTo = uid
        if (uid == null || uid == told?.room?.hears) isWaiting = false
        // The same room again brings it back.
        if (uid == null) { told = null; nextVoice = now() + BEAT_AGAIN } else wasRefused = false
        answered()
        heard(Event.Hears)
    }

    fun refused(code: String) {
        if (answer != null) return answered(MobileRoomFailure(MobileRoomFailure.Kind.REFUSED, "agora_refused"))
        // Else it was only news that didn't reach the voice AI.
        if (code != "agora_refused" || !isHere || !isWaiting) return
        told = null
        listensTo = null
        isWaiting = false
        nextVoice = now() + BEAT_EVERY
        if (!wasRefused) heard(Event.Trouble("The voice AI can’t hear ${if (hears == me?.uid) "you" else person(hears)?.name ?: "them"} yet."))
        wasRefused = true
        heard(Event.Hears)
    }

    /** A guest's own question, which is also "Done" once it hears them. */
    suspend fun ask(uid: Long, asks: Boolean) {
        asking {
            portal.setAsks(it, uid, asks)
            entry = entry?.with(uid, asks)?.let { entry -> if (!asks && entry.hears == uid) entry.copy(hears = null) else entry }
        }
        beatSoon(isWatching)
    }

    /** The owner's "Not Now". */
    suspend fun refuse(uid: Long) {
        refusing += uid
        heard(Event.People)
        try { ask(uid, false) } finally {
            refusing -= uid
            heard(Event.People)
        }
    }

    private fun Entry.with(uid: Long, asks: Boolean) = copy(people = people.map { if (it.uid == uid) it.copy(asks = asks) else it })

    private fun answered(error: Exception? = null) {
        val answer = answer ?: return
        this.answer = null
        if (error == null) answer.complete(Unit) else answer.completeExceptionally(error)
    }

    // The owner's hand

    suspend fun turnLinkOff() {
        asking { portal.setLink(it, on = false) }
        link = null
    }

    /** The old one, if there is one, stops working. */
    suspend fun makeLink() {
        link = asking { portal.setLink(it, on = true) } ?: throw MobileRoomFailure(MobileRoomFailure.Kind.INVALID_RESPONSE)
    }

    /** Everybody else gets a new channel, and the link is a new one. */
    suspend fun takeOut(person: Person) {
        val new = asking { portal.takeOut(it, person.uid) }
        if (link != null) link = new
        // The owner's hand, not somebody who left.
        entry = entry?.let { entry -> entry.copy(hears = entry.hears?.takeIf { it != person.uid }, people = entry.people.filter { it.uid != person.uid }) }
        returnToOwner()
        voice.hear(others)
        nextBeat = 0
    }

    /** Everybody draws on the canvas, as soon as the Portal has given this phone its login. */
    suspend fun drawTogether() {
        isAlone = false
        nextAlone = null
        asking { portal.setCanvas(it, on = true) }
        nextBeat = 0
    }

    /** Takes effect at once here, and at the Portal as soon as it can be reached. */
    fun drawAlone() {
        isAlone = true
        live = null
        heard(Event.Canvas)
        sayAlone()
    }

    private fun sayAlone() {
        if (isOver) return
        nextAlone = null
        scope.launch {
            try { asking { if (isAlone) portal.setCanvas(it, on = false) } } catch (_: Exception) { if (isAlone) nextAlone = now() + BEAT_AGAIN }
        }
    }

    private suspend fun <T> asking(request: suspend (String) -> T): T =
        try { turn.withLock { request(requireNotNull(id)) } } catch (error: Exception) { failed(error); throw error }

    companion object {
        private const val BEAT_EVERY = 20_000L
        /** After that long without a beat the Portal has given this phone up. */
        private const val LEASE = 60_000L
        private const val BEAT_AGAIN = 5_000L
        /** New tokens are there this long before the old ones end. */
        private const val TOKENS_END = 180_000L
        private val END_AGAIN = listOf(1_000L, 3_000L, 0L)
        /** This long before the end, the answer with the new one was lost. */
        private const val TOKEN_LOST = 120_000L
    }
}
