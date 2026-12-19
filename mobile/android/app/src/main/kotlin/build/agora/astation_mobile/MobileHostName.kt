package build.agora.astation_mobile

import android.content.Context
import uniffi.atem_client_ffi.displayNameCheck

/** A host's display name: read with the core's rule, shown in a bidi isolate beside its `atem_id`. */
internal object MobileHostName {
    /** The name when `raw` is a string in its canonical form, else null. */
    fun read(raw: Any?, check: (String) -> String? = { displayNameCheck(it).displayName }): String? =
        (raw as? String)?.takeIf { check(it) == it }

    fun isolate(name: String) = "\u2068$name\u2069"

    fun label(name: String?, id: String) = if (name == null) id else "${isolate(name)} ($id)"
}

/** Names from each host's last welcome, so an offline host keeps its name. */
internal class MobileHostNames(context: Context) {
    private val preferences = context.getSharedPreferences("mobile.host-names.v1", Context.MODE_PRIVATE)

    fun get(host: String): String? = MobileHostName.read(preferences.getString(host, null))

    fun put(host: String, name: String) {
        if (MobileHostName.read(name) == name && get(host) != name) preferences.edit().putString(host, name).apply()
    }
}
