package build.agora.astation_mobile

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/** Hands the link of a session to the Astation that runs, so that another app never gets a second one in its own task. */
class MobileLinkActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        startActivity(Intent(Intent.ACTION_VIEW, intent?.data, this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP))
        finish()
    }
}
