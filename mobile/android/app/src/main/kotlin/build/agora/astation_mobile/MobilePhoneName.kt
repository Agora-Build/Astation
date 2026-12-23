package build.agora.astation_mobile

import android.content.Context
import android.os.Build
import android.provider.Settings
import uniffi.atem_client_ffi.displayNameCheck

/** The name this phone gives itself on Station and in new device-list entries. */
internal object MobilePhoneName {
    private const val PREFS = "mobile.device-name.v1"
    private const val KEY = "name"

    /** `input`, trimmed, in the core's canonical display form and within a manager request's 80 bytes; null when refused. */
    fun checked(input: String, check: (String) -> String? = { displayNameCheck(it).displayName }): String? =
        check(input.trim())?.takeIf(MobileManagerReview::validName)

    /** The owner's name, else the one set in Android's settings, else the model. */
    fun resolve(custom: String?, system: String?, model: String,
        check: (String) -> String? = { displayNameCheck(it).displayName }): String =
        listOfNotNull(custom, system, model).firstNotNullOfOrNull { checked(it, check) } ?: "Android phone"

    fun current(context: Context): String = resolve(prefs(context).getString(KEY, null),
        if (Build.VERSION.SDK_INT >= 25) Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME) else null,
        Build.MODEL)

    /** Saves the owner's name; blank restores the phone's own. False when the name is refused. */
    fun save(context: Context, input: String): Boolean {
        if (input.isBlank()) { prefs(context).edit().remove(KEY).apply(); return true }
        val name = checked(input) ?: return false
        prefs(context).edit().putString(KEY, name).apply()
        return true
    }

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
}
