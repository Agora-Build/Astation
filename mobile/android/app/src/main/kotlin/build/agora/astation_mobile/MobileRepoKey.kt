package build.agora.astation_mobile

import uniffi.atem_client_ffi.projectKeyOfRemote

/** A project repo's key, as the shared core makes it of a Git remote: `<host>/<path>`. */
internal object MobileRepoKey {
    /** Null for an input the core gives no key for, and for a `local:` key, which names a folder with no remote. */
    fun read(input: String, key: (String) -> String? = { projectKeyOfRemote(it) }): String? {
        val text = input.trim()
        if (text.startsWith("local:", ignoreCase = true)) return null
        // The core keeps what it can't place: `user:token@host/path` with no scheme reads as an scp remote and
        // keeps the token, a query or fragment stays, and `file:` reads as a host.
        return (key(text) ?: key("https://$text"))?.takeIf { made -> made.none { it in "@:?#" } }
    }
}
