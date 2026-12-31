package build.agora.astation_mobile

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Keeps the links for half a minute after nothing needs them, as iOS lets it: a quick look at another app interrupts
 * nothing. The owner's confirmation counts for longer. [now] is elapsed milliseconds. */
internal class MobileLinger(private val scope: CoroutineScope, private val now: () -> Long, private val needed: () -> Boolean,
    private val close: () -> Unit, private val time: Long = 30_000) {
    private var job: Job? = null
    private var since = 0L
    val runs get() = job != null

    /** The app left the front, or a discussion ended. */
    fun begin() {
        job?.cancel()
        job = null
        if (needed()) return
        since = now()
        job = scope.launch { delay(time); end() }
    }

    /** The app came back. Android stops a background app's timers too, so the links may be older than they were meant to get. */
    fun stop() {
        if (runs && now() - since >= time) return end()
        job?.cancel()
        job = null
    }

    fun end() {
        job?.cancel()
        job = null
        close()
    }
}
