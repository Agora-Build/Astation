package build.agora.astation_mobile

import org.junit.Assert.*
import org.junit.Test

class MobileHostNameTest {
    private val trimmed: (String) -> String? = { it.trim().takeIf(String::isNotEmpty) }

    @Test fun readsOnlyAStringThatIsItsOwnCanonicalForm() {
        assertEquals("جهاز", MobileHostName.read("جهاز", trimmed))
        assertNull(MobileHostName.read(" Genie", trimmed))
        assertNull(MobileHostName.read("", trimmed))
        assertNull(MobileHostName.read(7, trimmed))
        assertNull(MobileHostName.read(null, trimmed))
    }

    @Test fun labelsIsolateTheNameBesideTheId() {
        assertEquals("⁨جهاز⁩ (mbp-1234-abcd)", MobileHostName.label("جهاز", "mbp-1234-abcd"))
        assertEquals("mbp-1234-abcd", MobileHostName.label(null, "mbp-1234-abcd"))
    }

    @Test fun atemIdsAreAsciiLettersDigitsAndDashes() {
        assertTrue(MobileDeviceEnrollment.atemId("Genie-dc1649f-956631ec"))
        for (bad in listOf("", "a.b", "a_b", "a:b", "团队-mac", "a".repeat(129))) assertFalse(bad, MobileDeviceEnrollment.atemId(bad))
    }
}
