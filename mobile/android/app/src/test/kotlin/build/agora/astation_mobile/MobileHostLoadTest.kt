package build.agora.astation_mobile

import org.junit.Assert.assertEquals
import org.junit.Test
import uniffi.atem_client_ffi.MachineLoad

class MobileHostLoadTest {
    @Test fun thePagesGetPlainNumbersAndNothingForUnknownOnes() {
        assertEquals(mapOf("cpu" to 97, "cpuLong" to true, "memory" to 43, "disks" to mapOf("ses-aaaaaaaaaaaa" to 84)),
            MachineLoad(97u, true, 43u, mapOf("ses-aaaaaaaaaaaa" to 84u.toUByte())).presentation)
        assertEquals(mapOf("cpu" to null, "cpuLong" to false, "memory" to null, "disks" to emptyMap<String, Int>()),
            MachineLoad(null, false, null, emptyMap()).presentation)
    }
}
