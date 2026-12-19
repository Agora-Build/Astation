package build.agora.astation_mobile

import android.content.Intent
import org.junit.Assert.*
import org.junit.Test

class MobileOpenTargetTest {
    private fun fresh(extra: String?) = MobileOpenTarget.requested(true, false, Intent.FLAG_ACTIVITY_NEW_TASK, extra)

    @Test fun aDevelopmentLaunchPassesAWellFormedName() {
        assertEquals("account", fresh("account"))
        assertEquals("trusted-devices", fresh("trusted-devices"))
    }

    @Test fun aReleaseBuildIgnoresTheExtra() {
        assertNull(MobileOpenTarget.requested(false, false, 0, "account"))
    }

    @Test fun aRecreatedOrRecentsLaunchIgnoresTheExtra() {
        assertNull(MobileOpenTarget.requested(true, true, 0, "account"))
        assertNull(MobileOpenTarget.requested(true, false,
            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY, "account"))
    }

    @Test fun anythingElseIsDropped() {
        for (bad in listOf(null, "", "Account", "paired_hosts", "a b", "../x", "é", "a".repeat(41))) {
            assertNull(bad, fresh(bad))
        }
    }
}
