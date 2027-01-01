package build.agora.astation_mobile

import build.agora.astation_mobile.MobileRoomHTTP.Entry
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** A voice that also shows the screen that somebody shares. */
internal interface MobileSessionVoice : MobileRoomVoice {
    /** This person's screen can be seen, or not any more. */
    var showed: (Long, Boolean) -> Unit
    /** The microphone can't go on, and why. It is muted from now on. Without this, the voice has failed. */
    var lostMicrophone: ((String) -> Unit)?
    /** Set before it goes in: one can be tuned for an AI's voice. */
    var hearsVoiceAI: Boolean
    /** Screens only from these. */
    fun watch(uids: Set<Long>)
}

/** A session with other people: voices, a screen and a canvas. It is the user's own without an agent, or somebody
 * else's, who may have a voice AI in it. The twin of `RemoteSession`. All runs on [scope]'s one thread. */
internal class MobileSession(portal: MobileRoomHTTP, private val voice: MobileSessionVoice, private val scope: CoroutineScope,
    now: () -> Long = System::currentTimeMillis, private val changed: () -> Unit = {}) {
    sealed interface State {
        data object Starting : State
        data object On : State
        data class Over(val why: String) : State
    }

    sealed interface Door {
        data object New : Door
        /** The account's open one. */
        data class Open(val id: String) : Door
        /** Somebody else's, with the secret part of its link. */
        data class Link(val token: String, val name: String) : Door

        companion object {
            /** As Flutter has it. */
            fun of(fields: Map<*, *>): Door? {
                val open = fields["open"] as? String
                val link = fields["link"] as? String
                val name = fields["name"] as? String
                return if ("new" in fields) New else if (open != null) Open(open) else if (link != null && name != null) Link(link, name) else null
            }
        }
    }

    /** [place] is a guest's, for a colour of their own: no two who are there have the same. */
    data class Person(val id: Long, val name: String, val isOwner: Boolean, val place: Int)

    /** What was said, as the voice AI wrote it down. */
    data class Words(val id: Int, val by: By, val text: String)
    sealed interface By {
        data object Me : By
        data class Person(val name: String) : By
        data object VoiceAI : By
    }

    var state: State = State.Starting
        private set
    /** Everybody but this phone. */
    var others = emptyList<Person>()
        private set
    /** Their uids, and this phone's. */
    var speaking = emptySet<Long>()
        private set
    var isMuted = false
        private set
    /** Null while nobody new can join, or while nobody asked for one here. */
    var link: String? = null
        private set
    /** Where the canvas is. */
    var live: MobileRoomLive? = null
        private set
    /** Whose screen can be seen. */
    var screen: Long? = null
        private set
    /** The newest ones, when there is a voice AI. */
    var words = emptyList<Words>()
        private set
    /** The voice AI speaks. */
    var hearsAnswer = false
        private set
    /** Whom the voice AI hears. Null while it isn't there. */
    var hears: Long? = null
        private set
    /** This guest asked that it hears them, and the owner hasn't answered. */
    var asks = false
        private set
    /** "Not now", until they ask again or it hears somebody else. */
    var wasRefused = false
        private set
    /** What went wrong last, while it goes on. */
    var trouble: String? = null
        private set
    /** This phone's uid. */
    var me = 0L
        private set
    var id = ""
        private set
    /** The one it belongs to, also while none of their devices is in. Null for themselves. */
    var owner: String? = null
        private set
    /** Only this phone is out: the others may go on. */
    var isLost = false
        private set
    /** It is somebody else's. */
    var isGuest = false
        private set
    var hasVoiceAI = false
        private set
    /** This phone's own, as a guest. */
    val place get() = places[me]
    val isOver get() = state is State.Over

    private data class Turn(val byUser: Boolean, val id: Int)

    private val room = MobileRoom(portal, voice, scope, now) {}
    /** Made here. */
    private var isNew = false
    private var starting: Job? = null
    private var ending: Job? = null
    private var clock: Job? = null
    private var places = emptyMap<Long, Int>()
    private var reading = MobileTalkWords()
    private val turns = mutableMapOf<Turn, Int>()
    private var next = 0
    /** The question is on its way to the Portal. */
    private var asking: Boolean? = null

    init { room.heard = ::heard }

    // In and out

    fun start(door: Door, muted: Boolean = false) {
        if (starting != null) return
        isNew = door is Door.New
        isGuest = door is Door.Link
        if (muted) {
            isMuted = true
            voice.setMuted(true)
        }
        voice.received = ::received
        voice.failed = ::stop
        voice.lostMicrophone = ::lostMicrophone
        voice.spoke = ::spoke
        voice.ownSpoke = ::ownSpoke
        voice.showed = { uid, isOn ->
            if (isOn) screen = uid else if (screen == uid) screen = null
            changed()
        }
        starting = scope.launch {
            try {
                when (door) {
                    Door.New -> room.make(voiceAI = false)
                    is Door.Open -> room.enter(door.id)
                    is Door.Link -> room.join(door.token, door.name)
                }
                go()
            } catch (error: Exception) {
                giveUp()
                if (!isOver) {
                    state = State.Over(MobileRoomFailure.inSession(error))
                    changed()
                }
            }
        }
    }

    private fun go() {
        val entry = room.entry ?: return
        id = entry.id
        me = entry.me.uid
        link = room.link
        hasVoiceAI = entry.voiceAI
        voice.hearsVoiceAI = hasVoiceAI
        take(entry)
        state = State.On
        clock = scope.launch { while (true) { delay(1_000); tick() } }
        look()
        // It may fail at once, which ends this and the clock.
        room.begin()
        changed()
    }

    fun tick() { if (state == State.On) room.tick() }

    /** For everybody, or for a guest alone. [why] is for an end the user didn't ask for. */
    fun end(why: String = "") {
        if (isOver) return
        val isMine = state == State.On && !isGuest
        close(why)
        ending = scope.launch { if (isMine) room.end() else giveUp() }
    }

    /** Only this phone. The others go on. */
    fun leave(why: String = "") {
        if (state != State.On) return end(why)
        close(why)
        ending = scope.launch { room.leave() }
    }

    /** Before it was in. One that was there already goes on. */
    private suspend fun giveUp() = if (isNew) room.end() else room.leave()

    private fun close(why: String) {
        state = State.Over(why)
        speaking = emptySet()
        hearsAnswer = false
        hears = null
        asks = false
        wasRefused = false
        live = null
        screen = null
        trouble = null
        clock?.cancel()
        voice.leave()
        changed()
    }

    /** Nobody chose to end it. With another device of the user's in it, it goes on there. */
    fun stop(why: String = "") = if (others.any { it.isOwner }) leave(why) else end(why)

    /** Stops it, and waits until the Portal knows. */
    suspend fun finish() {
        stop()
        starting?.join()
        ending?.join()
    }

    private fun heard(event: MobileRoom.Event) {
        if (isOver) return
        when (event) {
            is MobileRoom.Event.Over -> {
                isLost = event.why.code == "lost"
                close(MobileRoomFailure.inSession(event.why))
            }
            MobileRoom.Event.People, MobileRoom.Event.Canvas -> look()
            MobileRoom.Event.Moved -> {
                speaking = emptySet()
                hearsAnswer = false
                screen = null
                forgetTurns()
                changed()
            }
            MobileRoom.Event.VoiceCame -> forgetTurns()
            MobileRoom.Event.NotNow -> { wasRefused = true; changed() }
            is MobileRoom.Event.Joined, is MobileRoom.Event.Left, MobileRoom.Event.Hears, is MobileRoom.Event.Trouble -> Unit
        }
    }

    private fun forgetTurns() {
        reading = MobileTalkWords()
        turns.clear()
    }

    private fun look() {
        room.entry?.let(::take)
        val there = room.entry?.people.orEmpty().filter { it.uid != me }.map { Person(it.uid, it.name, it.isOwner, places[it.uid] ?: 0) }
        if (there != others) {
            others = there
            val uids = there.map { it.id }.toSet()
            speaking = speaking.intersect(uids + me)
            if (screen !in uids) screen = null
        }
        if (isGuest) there.find { it.isOwner }?.let { owner = it.name }
        link = room.link
        if (room.entry?.hears != hears) {
            hears = room.entry?.hears
            wasRefused = false
        }
        asks = asking ?: (room.me?.asks == true)
        voice.watch(there.filter { it.isOwner }.map { it.id }.toSet())
        live = room.live
        changed()
    }

    /** Guests keep their places while they are there, and a new one gets the first that is free. */
    private fun take(entry: Entry) {
        val guests = entry.people.filterNot { it.isOwner }.map { it.uid }
        places = places.filterKeys { it in guests }
        for (uid in guests) if (uid !in places) places += uid to (0..guests.size).first { it !in places.values }
    }

    // The written words

    /** Only from the voice AI. Anybody could send something. */
    private fun received(uid: Long, data: ByteArray) {
        if (state != State.On || !room.isVoice(uid)) return
        val said = reading.add(data) as? MobileTalkWords.Words ?: return
        val by = if (!said.byUser) By.VoiceAI else room.wordsOf?.let { if (it.uid == me) By.Me else By.Person(it.name) } ?: return
        val turn = Turn(said.byUser, said.turn)
        val old = turns[turn]
        words = if (old != null && words.any { it.id == old }) words.map { if (it.id == old) Words(old, by, said.text) else it } else {
            turns[turn] = ++next
            words.takeLast(MOST_WORDS - 1) + Words(next, by, said.text)
        }
        changed()
    }

    // Voices

    fun setMuted(muted: Boolean) {
        if (state != State.On) return
        isMuted = muted
        trouble = null
        voice.setMuted(muted)
        if (muted) ownSpoke(false)
        changed()
    }

    private fun lostMicrophone(why: String) {
        if (state != State.On) return
        isMuted = true
        trouble = why
        ownSpoke(false)
        changed()
    }

    private fun spoke(uids: Set<Long>) {
        val now = uids.intersect(others.map { it.id }.toSet()) + speaking.intersect(setOf(me))
        val answers = uids.any(room::isVoice)
        if (now == speaking && answers == hearsAnswer) return
        speaking = now
        hearsAnswer = answers
        changed()
    }

    private fun ownSpoke(isSpeaking: Boolean) {
        val now = if (isSpeaking && state == State.On && !isMuted) speaking + me else speaking - me
        if (now == speaking) return
        speaking = now
        changed()
    }

    // A guest's hand

    /** To be heard by the voice AI, which the owner decides. False takes that back, also once it hears them. */
    fun ask(asks: Boolean) {
        if (state != State.On || !isGuest || !hasVoiceAI) return
        asking = asks
        wasRefused = false
        look()
        val uid = me
        change { try { ask(uid, asks) } finally { asking = null } }
    }

    // The owner's hand

    /** "Add people": the link. One that was made elsewhere can't be shown, so that makes a new one. */
    fun addPeople() { if (link == null) change { makeLink() } }
    fun turnLinkOff() = change { turnLinkOff() }

    /** The link that is there now is another one, too. */
    fun takeOut(person: Person) = change { guests.find { it.uid == person.id }?.let { takeOut(it) } }

    private fun change(change: suspend MobileRoom.() -> Unit) {
        if (state != State.On) return
        trouble = null
        changed()
        scope.launch {
            try { room.change() } catch (error: Exception) { if (!isOver) trouble = MobileRoomFailure.inSession(error) }
            if (!isOver) look()
        }
    }

    /** What the page shows of it, as `session-state.json` in the shared tests has it. */
    val presentation: Map<String, Any?> get() = buildMap {
        put("state", when (state) { State.Starting -> "starting"; State.On -> "on"; is State.Over -> "over" })
        (state as? State.Over)?.let { put("why", it.why); put("lost", isLost) }
        put("guest", isGuest)
        put("voiceAI", hasVoiceAI)
        put("muted", isMuted)
        put("answering", hearsAnswer)
        hears?.let { put("hears", it) }
        if (asks) put("asks", true)
        if (wasRefused) put("notNow", true)
        put("people", others.map { mapOf("id" to it.id, "name" to it.name, "owner" to it.isOwner, "place" to it.place) })
        put("speaking", speaking.sorted())
        put("words", words.map {
            val (by, name) = when (val by = it.by) { By.Me -> "me" to null; is By.Person -> "person" to by.name; By.VoiceAI -> "voiceAI" to null }
            mapOf("id" to it.id, "by" to by, "text" to it.text) + (name?.let { mapOf("name" to it) } ?: emptyMap())
        })
        if (id.isNotEmpty()) { put("session", id); put("me", me) }
        owner?.let { put("owner", it) }
        place?.let { put("place", it) }
        link?.let { put("link", it) }
        screen?.let { put("screen", it) }
        trouble?.let { put("trouble", it) }
        live?.let { put("canvas", it.presentation) }
    }

    private companion object { const val MOST_WORDS = 300 }
}
