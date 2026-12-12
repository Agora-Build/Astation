package build.agora.astation_mobile

import org.json.JSONObject
import uniffi.atem_client_ffi.HostClock
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.canonicalJson

/** The QR or Recovery Kit supplies the trust anchor. Station supplies bounded pages of signed entries. */
internal object MobileMembershipPages {
    fun more(page: JSONObject) = if (page.has("more")) page.get("more") as Boolean else false

    fun head(page: JSONObject): LogHead = page.getJSONObject("head").let {
        LogHead(MobileDeviceEnrollment.number(it, "seq").toULong(), it.getString("hash"))
    }

    fun entries(page: JSONObject): List<String> = page.getJSONArray("entries").let { records ->
        require(records.length() <= 64)
        (0 until records.length()).map { canonicalJson(records.getJSONObject(it).toString()) }
    }

    suspend fun fetch(account: String, genesis: String, read: suspend (String, ULong) -> JSONObject,
        now: () -> HostClock, check: () -> Unit): MembershipLog {
        val signed = mutableListOf<String>()
        var bytes = 0
        repeat(128) {
            check()
            val page = read(genesis, signed.size.toULong())
            check()
            val batch = entries(page)
            bytes += batch.sumOf { it.toByteArray(Charsets.UTF_8).size }
            require(batch.isNotEmpty() && bytes <= 8_388_608 && batch.size + signed.size <= 8192)
            signed.addAll(batch)
            if (!more(page)) {
                val expected = head(page)
                val log = MembershipLog.verify(account, genesis, signed, now())
                if (log.frozen() == null && log.head() == expected) return log
                log.close()
                throw MobileDeviceIdentityFailure("unverified_list")
            }
        }
        throw MobileDeviceIdentityFailure("unverified_list")
    }
}
