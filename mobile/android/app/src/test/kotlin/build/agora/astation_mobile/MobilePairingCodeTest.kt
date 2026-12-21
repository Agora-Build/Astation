package build.agora.astation_mobile

import org.junit.Assert.assertEquals
import org.junit.Test

class MobilePairingCodeTest {
    @Test
    fun theDashIsAddedOnceAFifthCharacterIsTyped() {
        val typed = listOf("v", "vx", "vxm", "vxm6", "vxm6e", "vxm6ee", "vxm6eeb", "vxm6eebc")
        assertEquals(listOf("V", "VX", "VXM", "VXM6", "VXM6-E", "VXM6-EE", "VXM6-EEB", "VXM6-EEBC"),
            typed.map(MobilePairingCode::formatted))
    }

    @Test
    fun backspacePastTheDashRemovesIt() {
        assertEquals("VXM6", MobilePairingCode.formatted("VXM6-"))
    }

    @Test
    fun aTypedOrPastedCodeKeepsOneDash() {
        for (raw in listOf("VXM6-EEBC", " vxm6 - eebc\n", "VXM6--EEBC", "VXM-6EEBC")) {
            assertEquals(raw, "VXM6-EEBC", MobilePairingCode.formatted(raw))
        }
    }

    @Test
    fun onlyAsciiLettersAndDigitsAreKeptAndNoneAreCut() {
        assertEquals("VXM6-EEBC9", MobilePairingCode.formatted("VXM6EEBC9"))
        assertEquals("VX6E-BC", MobilePairingCode.formatted("VXМ6ÉEBC"))
        assertEquals("VXM6", MobilePairingCode.formatted("ßvxm6"))
        assertEquals("", MobilePairingCode.formatted(""))
    }
}
