package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class MobileAccountProfileTest {
    private fun read(vararg claims: Pair<String, Any?>) = MobileAccountProfile.read(JSONObject(mapOf(*claims)))

    @Test fun readsTheNameAndThePicture() {
        assertEquals(MobileAccountProfile("Test Owner", "https://pictures.example/owner.png"),
            read("sub" to "owner", "name" to " Test Owner ", "picture" to "https://pictures.example/owner.png"))
        assertEquals(MobileAccountProfile("Test Owner", null), read("name" to "Test Owner"))
        assertEquals(MobileAccountProfile(null, "https://pictures.example/owner.png"),
            read("name" to " ", "picture" to "https://pictures.example/owner.png"))
    }

    @Test fun leavesOutWhatItCantShow() {
        assertNull(read("sub" to "owner"))
        assertNull(read("name" to 7, "picture" to true))
        assertNull(read("name" to "a".repeat(201)))
        for (link in listOf("http://pictures.example/owner.png", "https:///owner.png", "owner.png", "https://pictures.example/a b",
            "https://pictures.example/" + "a".repeat(2048))) assertNull(link, read("picture" to link))
    }
}
