package build.agora.astation_mobile

import android.content.Intent

/** Reads a development launch's `astation_open` extra. Flutter knows the target names. */
internal object MobileOpenTarget {
    const val EXTRA = "astation_open"
    private val name = Regex("[a-z-]{1,40}")

    /** A recreated activity or a relaunch from Recents carries the old intent, so it opens nothing. */
    fun requested(developmentBuild: Boolean, restored: Boolean, intentFlags: Int, extra: String?): String? =
        extra?.takeIf {
            developmentBuild && !restored && intentFlags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0 &&
                name.matches(it)
        }
}
