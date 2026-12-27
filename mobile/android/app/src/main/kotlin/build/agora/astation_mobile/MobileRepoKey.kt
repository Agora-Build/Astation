package build.agora.astation_mobile

import uniffi.atem_client_ffi.repoKeyOfRemote

/** A project repo's key, as the shared core makes it of a Git remote: `<host>/<path>`. */
internal object MobileRepoKey {
    /** Null for an input the core gives no key for, and for a `local:` key, which names a folder with no remote. */
    fun read(input: String, key: (String) -> String? = { repoKeyOfRemote(it) }): String? {
        val text = input.trim()
        if (text.startsWith("local:", ignoreCase = true)) return null
        // `github.com/owner/repo`, typed with no scheme, is read as an https remote. A text with a `:` is a remote as
        // it stands: the core gives none for `user:token@host/path`, and it isn't read again without its token.
        return key(if (':' in text) text else "https://$text")
    }
}
