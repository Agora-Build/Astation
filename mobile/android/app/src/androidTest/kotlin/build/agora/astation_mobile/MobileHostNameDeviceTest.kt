package build.agora.astation_mobile

import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.atemIdOk

class MobileHostNameDeviceTest {
    @Test fun readsNamesWithTheCoreRule() {
        for (name in listOf("Genie", "私のパソコン端末", "我的电脑 🚀", "جهاز العمل")) assertEquals(name, MobileHostName.read(name))
        for (bad in listOf("", "  Genie", "Genie‮", "a\u0000b", "x".repeat(65), "Genie​")) assertNull(bad, MobileHostName.read(bad))
    }

    @Test fun atemIdRuleMatchesTheCore() {
        for (id in listOf("Genie-dc1649f-956631ec", "", "a.b", "a_b", "团队-mac", "a".repeat(128), "a".repeat(129)))
            assertEquals(id, atemIdOk(id), MobileDeviceEnrollment.atemId(id))
    }
}
