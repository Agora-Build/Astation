package build.agora.astation_mobile

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.AccountKey

class MobileCustodyBridgeTest {
    /** Stands in for the core's strict read of a copy's host. */
    private val host: (String) -> String = { JSONObject(it).getString("host_id") }

    private fun copy(host: String, pad: Int = 0) = JSONObject().put("host_id", host).put("pad", "x".repeat(pad)).toString()
    private fun bridge(host: String, byte: Int = 5, pad: Int = 0) = MobileCustodyBridge.of(copy(host, pad), ByteArray(32) { byte.toByte() })

    @Test fun aBridgeIsCarriedOnlyWhenItsKeyAndHostReadAndItFits() {
        assertNull(bridge("h1").problem(host))
        assertEquals("malformed", MobileCustodyBridge(copy("h1"), MobileManagerCoding.text(ByteArray(31))).problem(host))
        assertEquals("malformed", MobileCustodyBridge(copy("h1"), MobileManagerCoding.text(ByteArray(32)) + "=").problem(host))
        assertEquals("malformed", MobileCustodyBridge("not a copy", MobileManagerCoding.text(ByteArray(32))).problem(host))
        assertEquals("too_large", bridge("h1", pad = 2048).problem(host))
        // Escapes count: a quote in the copy is two bytes as the sealed part encodes it.
        val quoted = MobileCustodyBridge(JSONObject().put("host_id", "h1").put("pad", "\"".repeat(1000)).toString(),
            MobileManagerCoding.text(ByteArray(32)))
        assertTrue(quoted.custody.length < 2048)
        assertEquals("too_large", quoted.problem(host))
    }

    @Test fun aSavedBridgeKeepsItsExactShape() {
        val saved = bridge("h1", byte = 9)
        assertEquals(saved, MobileCustodyBridge.parse(JSONObject(saved.json())))
        assertArrayEquals(ByteArray(32) { 9 }, saved.key())
        fun refused(value: JSONObject) = assertThrows(MobileManagerRequestFailure::class.java) { MobileCustodyBridge.parse(value) }
        refused(JSONObject(saved.json()).put("extra", 1))
        refused(JSONObject().put("custody", copy("h1")))
        refused(JSONObject(saved.json()).put("storage_key", MobileManagerCoding.text(ByteArray(16))))
        refused(JSONObject(saved.json()).put("custody", 7))
        refused(JSONObject(bridge("h1", pad = 2048).json()))
    }

    @Test fun fitLeavesOutWhatAHandoffCantCarry() {
        val keys = listOf(AccountKey("k1", ByteArray(32) { 1 }))
        val broken = MobileCustodyBridge(copy("h2"), "short")
        val fitted = MobileManagerHandoff.fit(listOf(bridge("h1"), broken, bridge("h1", byte = 6), bridge("h3")), keys, null, host = host)
        assertEquals(listOf("h1", "h3"), fitted.bridges.map { host(it.custody) })
        assertEquals(listOf(MobileCustodyRefusal("h2", "malformed"), MobileCustodyRefusal("h1", "duplicate")), fitted.leftOut)

        val many = MobileManagerHandoff.fit((0..64).map { bridge("h$it") }, keys, null, host = host)
        assertEquals(MobileManagerHandoff.MAXIMUM_HOSTS, many.bridges.size)
        assertEquals(listOf(MobileCustodyRefusal("h64", "too_many")), many.leftOut)

        // The sealed part stays within the limit: the second bridge and its comma don't fit.
        val first = bridge("h1")
        val base = MobileManagerHandoff.fit(emptyList(), keys, null, host = host)
        assertTrue(base.bridges.isEmpty() && base.leftOut.isEmpty())
        val limit = """{"custody":[],"keys":[{"k":"${MobileManagerCoding.text(ByteArray(32) { 1 })}","kid":"k1"}]}""".length +
            first.encodedBytes() + first.encodedBytes()
        val tight = MobileManagerHandoff.fit(listOf(first, bridge("h2")), keys, null, maximum = limit, host = host)
        assertEquals(listOf(first), tight.bridges)
        assertEquals(listOf(MobileCustodyRefusal("h2", "too_large")), tight.leftOut)
        assertEquals(2, MobileManagerHandoff.fit(listOf(first, bridge("h2")), keys, null, maximum = limit + 1, host = host).bridges.size)
    }

    @Test fun bridgedKeysStayOnlyWhileTheirCopyIsTheFloor() {
        val state = JSONObject().put("account", "a")
        val one = bridge("h1", byte = 1)
        val two = bridge("h2", byte = 2)
        assertTrue(MobileCustodyBridgeKeys.update(state, mapOf("h1" to one, "h2" to two), mapOf("h1" to one.custody, "h2" to two.custody)))
        assertArrayEquals(ByteArray(32) { 1 }, MobileCustodyBridgeKeys.key(state, "h1", one.custody))
        assertNull("another copy of the host", MobileCustodyBridgeKeys.key(state, "h1", copy("h1", 3)))
        assertNull(MobileCustodyBridgeKeys.key(state, "h3", one.custody))
        // Nothing new and both still floors: unchanged.
        assertFalse(MobileCustodyBridgeKeys.update(state, emptyMap(), mapOf("h1" to one.custody, "h2" to two.custody)))
        // h1's own copy replaced the bridged one.
        assertTrue(MobileCustodyBridgeKeys.update(state, emptyMap(), mapOf("h2" to two.custody)))
        assertNull(MobileCustodyBridgeKeys.key(state, "h1", one.custody))
        assertNotNull(MobileCustodyBridgeKeys.key(state, "h2", two.custody))
        // A kept bridge whose copy isn't the floor isn't saved.
        assertTrue(MobileCustodyBridgeKeys.update(state, mapOf("h1" to one), emptyMap()))
        assertFalse(state.has(MobileCustodyBridgeKeys.KEY))
        assertFalse(MobileCustodyBridgeKeys.update(state, emptyMap(), emptyMap()))
    }

    @Test fun aListBehindACopyTakesTheBridgeAgain() {
        fun receipt(vararg codes: String) = MobileCustodyReceipt(codes.map { MobileCustodyRefusal("h", it) }, emptyList(), emptyMap(), emptyMap())
        assertTrue(receipt("stale", "list_behind").retake)
        assertFalse(receipt("stale", "key_check_mismatch").retake)
        assertTrue("overtaken copies aren't shown", "stale" in MobileCustody.OVERTAKEN && "not_a_custodian" in MobileCustody.OVERTAKEN)
        assertFalse("key_check_mismatch" in MobileCustody.OVERTAKEN)
    }
}
