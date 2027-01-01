package build.agora.astation_mobile

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** The connection of the owner's voice, which can carry one picture too. */
internal interface MobileTalkPictures {
    /** The picture ended by itself. */
    var ended: () -> Unit
    /** Asks the owner with the system's own question. False: they said no. */
    suspend fun share(): Boolean
    fun stopSharing()
}

/** "Share your screen", the whole one, for the other people in the room. */
internal class MobileTalkScreen(private val pictures: MobileTalkPictures, private val scope: CoroutineScope, private val changed: () -> Unit) {
    var isShared = false
        private set
    /** Why it isn't any more. */
    var trouble: String? = null
        private set
    private var asking: Job? = null

    init {
        pictures.ended = {
            if (isShared) {
                isShared = false
                trouble = "The others don’t see your screen any more."
                changed()
            }
        }
    }

    fun share() {
        if (isShared || asking?.isActive == true) return
        trouble = null
        changed()
        asking = scope.launch {
            try { isShared = pictures.share() }
            catch (error: CancellationException) { throw error }
            catch (_: Exception) { trouble = "Astation couldn’t share your screen. Try again." }
            changed()
        }
    }

    fun stop() {
        asking?.cancel()
        if (!isShared) return
        isShared = false
        pictures.stopSharing()
        changed()
    }
}
