package build.agora.astation_mobile

import android.app.Activity
import android.content.Context
import android.content.SharedPreferences
import java.io.File
import java.security.KeyStore

/**
 * v0.20.0 with groups starts a new device list (designs/groups/README.md, section 8). On its first launch the app
 * deletes, unread, everything bound to an earlier list, and opens as a signed-in phone that never set up or joined one.
 *
 * Kept: the sign-in, this phone's name, the selected servers, and `device-identities-v1` with its Keystore keys. An
 * identity record names no list, and its signing key is also the relay key the Station has for this phone.
 */
internal class MobileListEra(private val settings: SharedPreferences, private val receipts: File,
    private val preferences: (String) -> SharedPreferences, private val deleteKey: (String) -> Unit) {

    constructor(activity: Activity) : this(activity.getPreferences(Context.MODE_PRIVATE),
        File(activity.noBackupFilesDir, MobileDeviceIdentity.RECEIPTS),
        { activity.getSharedPreferences(it, Context.MODE_PRIVATE) },
        { alias ->
            val keys = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (keys.containsAlias(alias)) keys.deleteEntry(alias)
        })

    /**
     * Throws when something wouldn't go. No list may then be set up, as the next launch deletes everything again: the
     * marker replaces the manager checkpoints in one write, after the rest is gone.
     */
    fun begin() {
        val lists = preferences(MobileDeviceIdentity.PREFERENCES)
        if (lists.getInt(MARKER, 0) >= ERA) return
        deleteKey(MobileCustodyStore.ALIAS)
        val shownKeys = settings.all.keys.filter { it.startsWith(MobileRecoveryKeyShown.PREFIX) }
        val begun = preferences(MobileCustodyStore.PREFERENCES).edit().clear().commit() &&
            preferences(MobileHostNames.PREFERENCES).edit().clear().commit() &&
            settings.edit().apply { shownKeys.forEach(::remove) }.commit() &&
            receipts.deleteRecursively() &&
            lists.edit().clear().putInt(MARKER, ERA).commit()
        if (!begun) throw MobileDeviceIdentityFailure("storage")
    }

    companion object {
        const val MARKER = "list_era"
        const val ERA = 3
    }
}
