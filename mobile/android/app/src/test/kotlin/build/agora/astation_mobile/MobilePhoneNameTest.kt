package build.agora.astation_mobile

import org.junit.Assert.*
import org.junit.Test

class MobilePhoneNameTest {
    // Stands in for the core's rule: at most 64 characters, nothing empty.
    private val core: (String) -> String? = { it.takeIf { name -> name.isNotEmpty() && name.length <= 64 } }

    @Test fun theOwnersNameWinsThenAndroidsThenTheModel() {
        assertEquals("Work phone", MobilePhoneName.resolve("Work phone", "Redmi Note 11T Pro", "22041216C", core))
        assertEquals("Redmi Note 11T Pro", MobilePhoneName.resolve(null, "Redmi Note 11T Pro", "22041216C", core))
        assertEquals("22041216C", MobilePhoneName.resolve(null, null, "22041216C", core))
        assertEquals("Android phone", MobilePhoneName.resolve(null, " ", "", core))
    }

    @Test fun anUnusableNameFallsBack() {
        assertEquals("Redmi Note 11T Pro", MobilePhoneName.resolve("bad\u0007name", "Redmi Note 11T Pro", "22041216C", core))
        assertEquals("22041216C", MobilePhoneName.resolve(null, "a".repeat(65), "22041216C", core))
    }

    @Test fun aNameIsTrimmedAndRefusedWhenNotPlainText() {
        assertEquals("Hai's Xiaomi", MobilePhoneName.checked("  Hai's Xiaomi \n", core))
        assertNull(MobilePhoneName.checked("tab\there", core))
        assertNull(MobilePhoneName.checked("bidi‮name", core))
        assertNull(MobilePhoneName.checked("   ", core))
        // The core counts characters; 27 CJK characters are 81 bytes.
        assertEquals("中".repeat(26), MobilePhoneName.checked("中".repeat(26), core))
        assertNull(MobilePhoneName.checked("中".repeat(27), core))
    }
}
