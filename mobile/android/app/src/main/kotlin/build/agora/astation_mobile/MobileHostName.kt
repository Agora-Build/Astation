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
internal class MobileHostNames(
    private val load: (String) -> String?,
    private val store: (String, String?) -> Unit,
    private val check: (String) -> String? = { displayNameCheck(it).displayName },
) {
    constructor(context: Context) : this(
        { context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).getString(it, null) },
        { host, name ->
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).edit()
                .apply { if (name == null) remove(host) else putString(host, name) }.apply()
        },
    )

    fun get(host: String): String? = MobileHostName.read(load(host), check)

    /** A welcome without a valid name clears the cached one. */
    fun put(host: String, name: String?) {
        val valid = MobileHostName.read(name, check)
        if (get(host) != valid) store(host, valid)
    }

    companion object { const val PREFERENCES = "mobile.host-names.v1" }
}
