package build.agora.astation_mobile

import org.junit.Assert.assertEquals
import org.junit.Test

class MobileLaunchRefusalTest {
    @Test
    fun aRefusalAboutTheGroupHasItsOwnCode() {
        assertEquals("several_groups", launchRefusal("forbidden", "the workspace is in several projects; name one"))
        assertEquals("other_group", launchRefusal("forbidden", "the workspace isn't in that project"))
        assertEquals("forbidden", launchRefusal("forbidden", "not allowed"))
        assertEquals("busy", launchRefusal("busy", "the workspace isn't in that project"))
    }
}
