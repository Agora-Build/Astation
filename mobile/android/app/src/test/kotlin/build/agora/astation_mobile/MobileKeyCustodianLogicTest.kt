package build.agora.astation_mobile

import java.nio.ByteBuffer
import java.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import build.agora.astation_mobile.MobileKeyCustodian.Reason
import uniffi.atem_client_ffi.KeyCountingState
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeyInfoMessage
import uniffi.atem_client_ffi.KeyItemOutcome
import uniffi.atem_client_ffi.KeyItemResult
import uniffi.atem_client_ffi.KeyMigrationReport
import uniffi.atem_client_ffi.KeyModeKind
import uniffi.atem_client_ffi.KeyNeedKind
import uniffi.atem_client_ffi.KeyPutResultInfo
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose

/**
 * The key custodian's decisions on the JVM, from keys-v1.json's heads, statements and `key_info` texts read without
 * the core; the core's own reads and checks run in MobileKeyCustodianTest. Mirrors native-remote's decision table.
 */
class MobileKeyCustodianLogicTest {
    private val root = JSONObject(javaClass.classLoader!!.getResourceAsStream("keys-v1.json")!!.bufferedReader().use { it.readText() })
    private val inputs = root.getJSONObject("inputs")
    private val account = inputs.getString("account_id")
    private val k1 = "b982533d"
    private val k2 = "7a3c9e10"
    private val k3 = "5d1f0c24"
    private val allKeys = listOf(k1, k2, k3).associateWith { hex(inputs.getJSONObject("k").getJSONObject(it).getString("secret")) }
    private val hostPub = hex(inputs.getJSONObject("host").getString("device_pub"))
    private val proof = info("on_needed").migration!!.keyProof
    private val rowsLeftProof = info("migrating_with_rows_left").migration!!.keyProof
    private val report get() = info("on_needed").migration!!

    private fun hex(text: String) = ByteArray(text.length / 2) { text.substring(it * 2, it * 2 + 2).toInt(16).toByte() }
    private fun list(array: JSONArray) = (0 until array.length()).map(array::getJSONObject)
    private fun strings(array: JSONArray) = (0 until array.length()).map(array::getString)

    private fun record(name: String) = (list(root.getJSONArray("statements")) + list(root.getJSONArray("grants"))).single { it.getString("name") == name }

    /** A state read from its v2 bytes (label, account, signer, mode, kid), as the core's strict reader would. */
    private fun known(name: String): MobileKeyCustodian.KnownState {
        val statement = hex(record(name).getString("statement_hex"))
        val buffer = ByteBuffer.wrap(statement)
        val fields = generateSequence { if (buffer.hasRemaining()) ByteArray(buffer.int).also(buffer::get).toString(Charsets.UTF_8) else null }.toList()
        assertEquals(name, listOf("atem-account-state-v2", account), fields.take(2))
        val mode = mapOf("enabling" to KeyModeKind.ENABLING, "on" to KeyModeKind.ON).getValue(fields[3])
        return MobileKeyCustodian.KnownState(fields[1], fields[2], mode, fields[4], statement, hex(record(name).getString("signature_hex")))
    }

    private fun head(seq: Int): MobileKeyCustodian.Head {
        val row = list(root.getJSONArray("heads")).single { it.getInt("seq") == seq }
        return MobileKeyCustodian.Head(account, seq.toULong(), row.getString("hash"), false, row.optString("current_kid").takeIf { !row.isNull("current_kid") },
            strings(row.getJSONArray("listed")), strings(row.getJSONArray("custodians")).toSet(), if (seq == 15) setOf("host-a", "host-b") else setOf("host-a"))
    }

    /** A valid `key_info` from the vectors' key_ops, read field by field. */
    private fun info(name: String): KeyInfoMessage {
        val text = list(root.getJSONObject("key_ops").getJSONArray("key_info")).single { it.getString("name") == name }.getString("text")
        val data = JSONObject(text).getJSONObject("data")
        fun optional(key: String) = if (data.isNull(key)) null else data.getString(key)
        val state = if (data.isNull("state")) null else data.getJSONObject("state").let {
            KeyCountingState(it.getString("kid"), KeyModeKind.valueOf(it.getString("mode").uppercase()))
        }
        val migration = if (data.isNull("migration")) null else data.getJSONObject("migration").let {
            KeyMigrationReport(it.getString("kid"), it.getString("state_hash"), it.getLong("remaining").toULong(), it.getString("key_proof"))
        }
        val head = data.getJSONObject("head")
        return KeyInfoMessage(data.getString("id"), data.getString("re"), data.getString("device_id"),
            Base64.getDecoder().decode(data.getString("device_pub")), LogHead(head.getLong("seq").toULong(), head.getString("hash")),
            optional("current_kid"), data.getBoolean("locked"), strings(data.getJSONArray("held")), optional("lacking"), state,
            optional("need")?.let { KeyNeedKind.valueOf(it.uppercase()) }, data.getLong("pending").toULong(), migration)
    }

    private fun info(head: MobileKeyCustodian.Head, host: String = "host-a", seq: ULong? = null, hash: String? = null,
        current: String? = head.currentKid, held: List<String>, state: Pair<String, KeyModeKind>? = null, need: KeyNeedKind? = null,
        migration: KeyMigrationReport? = null, locked: Boolean = false) =
        KeyInfoMessage("aaaaaaaa-0000-4000-8000-0000000000f1", "aaaaaaaa-0000-4000-8000-0000000000f2", host, hostPub,
            LogHead(seq ?: head.seq, hash ?: head.hash), current, locked, held, current?.takeIf { it !in held },
            state?.let { KeyCountingState(it.first, it.second) }, need, 0uL, migration)

    /** The core's proof check stood in for: R1's and R3's (rows left) proofs for host-a, K2 and S4. */
    private val check = MobileKeyCustodian.ReportCheck { key, account, host, kid, stateHash, report ->
        key.contentEquals(allKeys[k2]) && account == this.account && host == "host-a" && kid == k2 &&
            stateHash == known("S4").stateHash && report.keyProof in setOf(proof, rowsLeftProof)
    }

    private fun custodian(device: String = "dev-mac", keys: List<String>? = null, states: List<String> = emptyList(),
        retired: Set<String> = emptySet(), committed: String? = null, leaveRowsFor: String? = null) =
        MobileKeyCustodian(device, keys?.let { names -> allKeys.filterKeys { it in names } } ?: allKeys, states.map(::known), retired,
            committed, leaveRowsFor, check)

    private fun put(state: MobileKeyCustodian.StatePlan?, vararg grants: String) = MobileKeyCustodian.Answer.Put(state, grants.toList())
    private fun nothing(reason: MobileKeyCustodian.Reason) = MobileKeyCustodian.Answer.NoPut(reason)
    private fun send(name: String) = MobileKeyCustodian.StatePlan.Send(known(name))
    private fun sign(mode: KeyModeKind, kid: String) = MobileKeyCustodian.StatePlan.Sign(mode, kid)

    @Test fun knownStatesHashTheirStatementBytesAsTheVectorsSay() {
        for ((name, signer, mode, kid) in listOf(listOf("S1", "dev-mac", "enabling", k1), listOf("S2", "dev-mac", "on", k1),
            listOf("S4", "dev-mac", "enabling", k2), listOf("S5", "dev-mac", "on", k2), listOf("S6", "dev-laptop", "enabling", k2),
            listOf("S21", "dev-mac", "enabling", k3), listOf("S22", "dev-mac", "on", k3))) {
            val known = known(name)
            assertEquals(name, record(name).getString("state_hash"), known.stateHash)
            assertEquals(name, listOf(account, signer, mode, kid), listOf(known.account, known.signer, known.mode.name.lowercase(), known.kid))
            assertArrayEquals(name, hex(record(name).getString("statement_hex")), known.wire.statement)
            assertEquals(known, known(name))
        }
        assertNotEquals(known("S4"), known("S5"))
        // A host's report names the enabling it applied.
        assertEquals(known("S4").stateHash, report.stateHash)
        assertEquals(k2, report.kid)
    }

    @Test fun theVectorsInfosAnsweredAtTheirHead() {
        val two = head(11)
        val subject = custodian(states = listOf("S4"))
        assertEquals(put(send("S4"), k2), subject.answer(info("lacking"), "host-a", two))
        assertEquals(put(send("S4")), subject.answer(info("state_needed"), "host-a", two))
        assertEquals(put(sign(KeyModeKind.ON, k2)), subject.answer(info("on_needed"), "host-a", two))
        assertEquals(nothing(MobileKeyCustodian.Reason.Locked), subject.answer(info("locked"), "host-a", two))
        assertEquals(nothing(MobileKeyCustodian.Reason.NoKey), subject.answer(info("no_key_yet"), "host-a", head(7)))
    }

    @Test fun theDecisionTable() {
        val one = head(8)
        val two = head(11)
        val three = head(17)
        val tampered = report.copy(keyProof = report.keyProof.reversed())
        val leftOnOne = KeyMigrationReport(k1, known("S1").stateHash, 5uL, "0".repeat(64))
        val on = KeyModeKind.ON
        val enabling = KeyModeKind.ENABLING
        val rows: List<Triple<String, () -> MobileKeyCustodian.Answer, MobileKeyCustodian.Answer>> = listOf(
            // One listed kid: `on` at once.
            Triple("one kid, grant", { custodian().answer(info(one, held = listOf(), need = KeyNeedKind.GRANT), "host-a", one) }, put(sign(on, k1), k1)),
            Triple("one kid, state", { custodian().answer(info(one, held = listOf(k1), need = KeyNeedKind.STATE), "host-a", one) }, put(sign(on, k1))),
            Triple("one kid, own on kept", { custodian(states = listOf("S1", "S2")).answer(info(one, held = listOf(k1), need = KeyNeedKind.STATE), "host-a", one) },
                put(send("S2"))),
            Triple("one kid, key not held", { custodian(keys = listOf()).answer(info(one, held = listOf(), need = KeyNeedKind.GRANT), "host-a", one) },
                put(sign(on, k1))),
            Triple("one kid, on counts", { custodian().answer(info(one, held = listOf(k1), state = k1 to on), "host-a", one) }, nothing(Reason.Satisfied)),
            Triple("one kid, enabling counts", { custodian().answer(info(one, held = listOf(k1), state = k1 to enabling), "host-a", one) }, put(sign(on, k1))),
            // Several: `enabling` first, older kids while migrating.
            Triple("grant with enabling", { custodian(states = listOf("S4")).answer(info(two, held = listOf(k1), need = KeyNeedKind.GRANT), "host-a", two) },
                put(send("S4"), k2)),
            Triple("grant, older lacking", { custodian(states = listOf("S4")).answer(info(two, held = listOf(), need = KeyNeedKind.GRANT), "host-a", two) },
                put(send("S4"), k2, k1)),
            Triple("grant, no enabling", { custodian().answer(info(two, held = listOf(k1), need = KeyNeedKind.GRANT), "host-a", two) }, put(null, k2)),
            Triple("grant, just committed", { custodian(committed = k2).answer(info(two, held = listOf(k1), need = KeyNeedKind.GRANT), "host-a", two) },
                put(sign(enabling, k2), k2)),
            Triple("state, no enabling", { custodian().answer(info(two, held = listOf(k2, k1), need = KeyNeedKind.STATE), "host-a", two) }, nothing(Reason.NoEnabling)),
            Triple("state, another custodian's enabling", { custodian(states = listOf("S6")).answer(info(two, held = listOf(k2, k1), need = KeyNeedKind.STATE), "host-a", two) },
                put(send("S6"))),
            Triple("state, own enabling first", { custodian(states = listOf("S6", "S4")).answer(info(two, held = listOf(k2, k1), need = KeyNeedKind.STATE), "host-a", two) },
                put(send("S4"))),
            Triple("state, enabling by a removed manager", { custodian(states = listOf("S6")).answer(info(head(12), held = listOf(k2, k1), need = KeyNeedKind.STATE), "host-a", head(12)) },
                nothing(Reason.NoEnabling)),
            Triple("state, older lacking", { custodian(states = listOf("S4")).answer(info(two, held = listOf(k2), need = KeyNeedKind.STATE), "host-a", two) },
                put(send("S4"), k1)),
            Triple("state, older retired", { custodian(states = listOf("S4"), retired = setOf(k1)).answer(info(two, held = listOf(k2), need = KeyNeedKind.STATE), "host-a", two) },
                put(send("S4"))),
            Triple("state, older not held", { custodian(keys = listOf(k2), states = listOf("S4")).answer(info(two, held = listOf(k2), need = KeyNeedKind.STATE), "host-a", two) },
                put(send("S4"))),
            Triple("migrating", { custodian(states = listOf("S4")).answer(info(two, held = listOf(k2, k1), state = k2 to enabling), "host-a", two) }, nothing(Reason.Migrating)),
            Triple("migrating, older lacking", { custodian(states = listOf("S4")).answer(info(two, held = listOf(k2), state = k2 to enabling), "host-a", two) },
                put(null, k1)),
            Triple("on after the report", { custodian(states = listOf("S4")).answer(info(two, held = listOf(k2), state = k2 to enabling, need = KeyNeedKind.ON, migration = report), "host-a", two) },
                put(sign(on, k2))),
            Triple("on, own on kept", { custodian(states = listOf("S4", "S5")).answer(info(two, held = listOf(k2), state = k2 to enabling, need = KeyNeedKind.ON, migration = report), "host-a", two) },
                put(send("S5"))),
            Triple("on, another custodian's enabling", { custodian(states = listOf("S6")).answer(info(two, held = listOf(k2), state = k2 to enabling, need = KeyNeedKind.ON, migration = report), "host-a", two) },
                nothing(Reason.ReportUnknown)),
            Triple("on, another kid's enabling", { custodian(states = listOf("S1")).answer(info(two, held = listOf(k2), state = k2 to enabling, need = KeyNeedKind.ON, migration = report), "host-a", two) },
                nothing(Reason.ReportUnknown)),
            Triple("on, key not held", { custodian(keys = listOf(k1), states = listOf("S4")).answer(info(two, held = listOf(k2), state = k2 to enabling, need = KeyNeedKind.ON, migration = report), "host-a", two) },
                nothing(Reason.KeyNotHeld(k2))),
            Triple("on, proof refused", { custodian(states = listOf("S4")).answer(info(two, held = listOf(k2), state = k2 to enabling, need = KeyNeedKind.ON, migration = tampered), "host-a", two) },
                nothing(Reason.ReportRefused)),
            // A report that left rows gets no `on`, even one this device already signed.
            Triple("rows left", { custodian(states = listOf("S4")).answer(info("migrating_with_rows_left"), "host-a", two) },
                nothing(Reason.RowsLeft(37uL))),
            Triple("rows left, own on kept", { custodian(states = listOf("S4", "S5")).answer(info("migrating_with_rows_left"), "host-a", two) },
                nothing(Reason.RowsLeft(37uL))),
            Triple("the most rows left", { custodian(states = listOf("S4")).answer(info("migrating_with_the_most_rows_left"), "host-a", two) },
                nothing(Reason.RowsLeft(9_007_199_254_740_991uL))),
            Triple("one kid, rows left", { custodian().answer(info(one, held = listOf(k1), state = k1 to enabling, migration = leftOnOne), "host-a", one) },
                nothing(Reason.RowsLeft(5uL))),
            Triple("on counts", { custodian(states = listOf("S4", "S5")).answer(info(two, held = listOf(k2), state = k2 to on), "host-a", two) }, nothing(Reason.Satisfied)),
            Triple("key not held, no enabling", { custodian(keys = listOf(k1)).answer(info(two, held = listOf(k1), need = KeyNeedKind.GRANT), "host-a", two) },
                nothing(Reason.KeyNotHeld(k2))),
            Triple("key not held, older lacking", { custodian(keys = listOf(k1), states = listOf("S4")).answer(info(two, held = listOf(), need = KeyNeedKind.GRANT), "host-a", two) },
                put(send("S4"), k1)),
            Triple("the current kid retired", { custodian(states = listOf("S4"), retired = setOf(k2)).answer(info(two, held = listOf(), need = KeyNeedKind.GRANT), "host-a", two) },
                nothing(Reason.RetiredKid)),
            // Three: the retired kid stays out.
            Triple("rotation after on", { custodian(states = listOf("S21"), retired = setOf(k1)).answer(info(three, held = listOf(), need = KeyNeedKind.GRANT), "host-a", three) },
                put(send("S21"), k3, k2)),
            Triple("rotation, the host holds the old kids", { custodian(states = listOf("S21"), retired = setOf(k1)).answer(info(three, held = listOf(k2, k1), need = KeyNeedKind.GRANT), "host-a", three) },
                put(send("S21"), k3)),
            // A host behind: answered for this head's current kid; its old `on` counts nothing here.
            Triple("host behind", { custodian(states = listOf("S4")).answer(info(two, seq = 8uL, hash = one.hash, current = k1, held = listOf(k1), state = k1 to on), "host-a", two) },
                put(send("S4"), k2)),
            // Gates.
            Triple("frozen", { custodian(states = listOf("S4")).answer(info(two, held = listOf(), need = KeyNeedKind.GRANT), "host-a", two.copy(frozen = true)) }, nothing(Reason.Frozen)),
            Triple("not a custodian", { custodian("dev-phone", states = listOf("S4")).answer(info(two, held = listOf(), need = KeyNeedKind.GRANT), "host-a", two) },
                nothing(Reason.NotCustodian)),
            Triple("another host", { custodian(states = listOf("S4")).answer(info(two, host = "host-c", held = listOf(), need = KeyNeedKind.GRANT), "host-a", two) },
                nothing(Reason.HostNotListed)),
            Triple("removed host", { custodian(states = listOf("S4")).answer(info(two, host = "host-b", held = listOf(), need = KeyNeedKind.GRANT), "host-b", two) },
                nothing(Reason.HostNotListed)),
            Triple("the channel's host", { custodian(states = listOf("S4")).answer(info(two, held = listOf(), need = KeyNeedKind.GRANT), "host-b", two) },
                nothing(Reason.HostNotListed)),
            Triple("host ahead", { custodian(states = listOf("S4")).answer(info(two, seq = 12uL, held = listOf(), need = KeyNeedKind.GRANT), "host-a", two) }, nothing(Reason.ListBehind)),
            Triple("another hash", { custodian(states = listOf("S4")).answer(info(two, hash = one.hash, held = listOf(), need = KeyNeedKind.GRANT), "host-a", two) },
                nothing(Reason.HeadMismatch)),
            Triple("locked", { custodian(states = listOf("S4")).answer(info(two, held = listOf(), locked = true), "host-a", two) }, nothing(Reason.Locked)),
            Triple("no key yet", { custodian().answer(info(head(7), held = listOf()), "host-a", head(7)) }, nothing(Reason.NoKey)),
        )
        for ((name, answer, expected) in rows) assertEquals(name, expected, answer())
    }

    @Test fun theOwnersChoiceLetsAnOnPastAReportThatLeftRows() {
        val two = head(11)
        val left = info("migrating_with_rows_left")
        assertEquals("a choice for another kid changes nothing", nothing(Reason.RowsLeft(37uL)),
            custodian(states = listOf("S4"), leaveRowsFor = k1).answer(left, "host-a", two))
        val subject = custodian(states = listOf("S4"), leaveRowsFor = k2)
        assertEquals(put(sign(KeyModeKind.ON, k2)), subject.answer(left, "host-a", two))
        val tampered = left.copy(migration = left.migration!!.copy(keyProof = "0".repeat(64)))
        assertEquals("the report must still check", nothing(Reason.ReportRefused), subject.answer(tampered, "host-a", two))
    }

    @Test fun atMostEightGrantsGoInOnePut() {
        val kids = (0 until 10).map { "%08x".format(it) }
        val head = MobileKeyCustodian.Head(account, 20uL, "h", false, kids[0], kids, setOf("dev-mac"), setOf("host-a"))
        val subject = MobileKeyCustodian("dev-mac", kids.associateWith { ByteArray(32) }, emptyList(), emptySet(), kids[0], checkReport = check)
        assertEquals(put(sign(KeyModeKind.ENABLING, kids[0]), *kids.take(8).toTypedArray()), subject.answer(info(head, held = listOf()), "host-a", head))
    }

    @Test fun anOnThatCountsRetiresTheOlderKidsForGood() {
        val two = head(11)
        val three = head(17)
        val subject = custodian(states = listOf("S4", "S5"))
        assertEquals(setOf(k1), subject.retiring(info(two, held = listOf(k2), state = k2 to KeyModeKind.ON), two))
        assertEquals(emptySet<String>(), subject.retiring(info(two, held = listOf(k2), state = k2 to KeyModeKind.ENABLING), two))
        assertEquals(setOf(k2, k1), subject.retiring(info(three, held = listOf(k3), state = k3 to KeyModeKind.ON), three))
        assertEquals(setOf(k2), custodian(retired = setOf(k1)).retiring(info(three, held = listOf(k3), state = k3 to KeyModeKind.ON), three))
        assertEquals(emptySet<String>(), subject.retiring(info(two, host = "host-b", held = listOf(k2), state = k2 to KeyModeKind.ON), two))
        assertEquals(emptySet<String>(), subject.retiring(info(two, seq = 12uL, held = listOf(k2), state = k2 to KeyModeKind.ON), two))
        // Even before the record holds it, a host counting `on` gets no older key.
        assertEquals(put(null, k2), subject.answer(info(two, held = listOf(), state = k2 to KeyModeKind.ON, need = KeyNeedKind.GRANT), "host-a", two))
        assertEquals(emptySet<String>(), MobileKeyCustodian.retiredByOn(k1, three.listed))
        assertEquals(emptySet<String>(), MobileKeyCustodian.retiredByOn("00000000", three.listed))
    }

    @Test fun theBooksRotationsAnsweredStepByStep() {
        val one = head(8)
        val two = head(11)
        val three = head(17)
        assertEquals("first key", put(sign(KeyModeKind.ON, k1), k1), custodian().answer(info(one, held = listOf(), need = KeyNeedKind.GRANT), "host-a", one))

        var subject = custodian(states = listOf("S2", "S4"))
        assertEquals("rotation: the grant and enabling", put(send("S4"), k2),
            subject.answer(info(two, held = listOf(k1), need = KeyNeedKind.GRANT), "host-a", two))
        assertEquals("rotation: enabling", put(send("S4")), subject.answer(info(two, held = listOf(k2, k1), need = KeyNeedKind.STATE), "host-a", two))
        assertEquals(nothing(MobileKeyCustodian.Reason.Migrating),
            subject.answer(info(two, held = listOf(k2, k1), state = k2 to KeyModeKind.ENABLING), "host-a", two))
        assertEquals("rotation: on", put(sign(KeyModeKind.ON, k2)), subject.answer(info(two, held = listOf(k2, k1), state = k2 to KeyModeKind.ENABLING,
            need = KeyNeedKind.ON, migration = report), "host-a", two))
        val on = info(two, held = listOf(k2, k1), state = k2 to KeyModeKind.ON)
        assertEquals(setOf(k1), subject.retiring(on, two))
        assertEquals(nothing(MobileKeyCustodian.Reason.Satisfied), subject.answer(on, "host-a", two))

        subject = custodian(states = listOf("S5", "S21"), retired = setOf(k1))
        assertEquals("the next rotation", put(send("S21"), k3), subject.answer(info(three, held = listOf(k2, k1), need = KeyNeedKind.GRANT), "host-a", three))
    }

    private fun result(json: String): KeyPutResultInfo {
        val data = JSONObject(json).getJSONObject("data")
        fun item(value: JSONObject) = KeyItemResult(KeyItemOutcome.valueOf(value.getString("outcome").uppercase()),
            value.optString("code").takeIf { value.has("code") }, value.optString("detail").takeIf { value.has("detail") })
        return KeyPutResultInfo(data.getString("id"), data.getString("re"), data.optJSONObject("state")?.let(::item),
            list(data.getJSONArray("grants")).map(::item))
    }

    @Test fun aResultIsReadItemByItemAndAnAppliedOnRetiresTheOlderKids() {
        val two = head(11)
        val id = "aaaaaaaa-0000-4000-8000-0000000000f1"
        for (row in list(root.getJSONObject("key_ops").getJSONArray("answers"))) {
            assertEquals(row.getBoolean("answers"), MobileKeyCustodian.answers(result(row.getString("result")), id, true, 2))
        }
        val subject = custodian(states = listOf("S4", "S5"))
        val s5 = known("S5")
        val grant = KeyGrantWire(ByteArray(1), ByteArray(64), ByteArray(32), ByteArray(48))
        val put = MobileKeyCustodian.Put(s5.wire, listOf(grant), s5, false, listOf(k2))
        assertEquals(listOf(MobileKeyCustodian.Outcome.Item.State(KeyModeKind.ON, k2), MobileKeyCustodian.Outcome.Item.Grant(k2)), put.items)
        fun answer(state: String, grant: String, re: String = id) =
            result("""{"type":"session","data":{"v":1,"op":"key_put_result","id":"aaaaaaaa-0000-4000-8000-0000000000f2","re":"$re","state":$state,"grants":[$grant]}}""")
        val outcome = subject.outcome(answer("""{"outcome":"applied"}""", """{"outcome":"pending","code":"locked"}"""), put, id, two)!!
        assertEquals(setOf(k1), outcome.retire)
        assertEquals(listOf(MobileKeyCustodian.Outcome.Item.Grant(k2)), outcome.pending.map { it.item })
        assertEquals("locked", outcome.pending.single().code)
        assertTrue(outcome.refused.isEmpty())
        val refused = subject.outcome(answer("""{"outcome":"refused","code":"signer_not_manager"}""", """{"outcome":"duplicate"}"""), put, id, two)!!
        assertEquals(emptySet<String>(), refused.retire)
        assertEquals(listOf(MobileKeyCustodian.Outcome.Item.State(KeyModeKind.ON, k2)), refused.refused.map { it.item })
        assertEquals(setOf(k1), subject.outcome(answer("""{"outcome":"duplicate"}""", """{"outcome":"applied"}"""), put, id, two)!!.retire)
        assertEquals(emptySet<String>(), custodian(retired = setOf(k1)).outcome(answer("""{"outcome":"applied"}""", """{"outcome":"applied"}"""), put, id, two)!!.retire)
        assertNull(subject.outcome(answer("""{"outcome":"applied"}""", """{"outcome":"applied"}""", re = "aaaaaaaa-0000-4000-8000-0000000000f3"), put, id, two))
        // An enabling applied retires nothing.
        val s4 = known("S4")
        assertEquals(emptySet<String>(), subject.outcome(answer("""{"outcome":"applied"}""", """{"outcome":"applied"}"""),
            MobileKeyCustodian.Put(s4.wire, listOf(grant), s4, false, listOf(k2)), id, two)!!.retire)
    }

    @Test fun anExchangePutsAgainOnlyWhatDidntWaitOnTheHost() {
        val exchange = MobileKeyCustodian.Exchange()
        val first = put(send("S4"), k2, k1)
        assertEquals(first, exchange.next(first))
        exchange.record(MobileKeyCustodian.Outcome(listOf(
            MobileKeyCustodian.Outcome.Result(MobileKeyCustodian.Outcome.Item.State(KeyModeKind.ENABLING, k2), KeyItemOutcome.APPLIED),
            MobileKeyCustodian.Outcome.Result(MobileKeyCustodian.Outcome.Item.Grant(k2), KeyItemOutcome.PENDING, "locked"),
            MobileKeyCustodian.Outcome.Result(MobileKeyCustodian.Outcome.Item.Grant(k1), KeyItemOutcome.REFUSED, "open_failed"),
        ), emptySet()))
        assertEquals(nothing(MobileKeyCustodian.Reason.Waiting), exchange.next(put(null, k2, k1)))
        assertEquals(put(send("S4")), exchange.next(put(send("S4"), k2)))
        assertEquals(nothing(MobileKeyCustodian.Reason.Migrating), exchange.next(nothing(MobileKeyCustodian.Reason.Migrating)))
        assertEquals(put(sign(KeyModeKind.ON, k2)), exchange.next(put(sign(KeyModeKind.ON, k2))))
        assertEquals(put(sign(KeyModeKind.ON, k2)), exchange.next(put(sign(KeyModeKind.ON, k2))))
        assertEquals(MobileKeyCustodian.Exchange.MAXIMUM_PUTS, exchange.puts)
        assertEquals(nothing(MobileKeyCustodian.Reason.Waiting), exchange.next(put(sign(KeyModeKind.ON, k2))))
    }

    @Test fun refusalsReadAsTheVectorsName() {
        val errors = list(root.getJSONObject("key_ops").getJSONArray("errors")).map { MobileKeyCustodian.Refusal.of(it.getString("code")) }
        assertEquals(listOf(MobileKeyCustodian.Refusal.NotCustodian, MobileKeyCustodian.Refusal.Unsupported, MobileKeyCustodian.Refusal.Busy,
            MobileKeyCustodian.Refusal.Busy), errors)
        assertEquals(MobileKeyCustodian.Refusal.Other("invalid_request"), MobileKeyCustodian.Refusal.of("invalid_request"))
    }

    @Test fun theSignerTakesOnlyItsOwnV2StatementsRoutinely() {
        val statement = known("S4").statement
        val signers = mapOf(statement.toList() to "dev-mac", known("S6").statement.toList() to "dev-laptop")
        val named = { _: SigningPurpose, input: ByteArray -> signers[input.toList()] }
        fun request(purpose: SigningPurpose = SigningPurpose.KEY_STATE, fresh: Boolean = true, label: String = "atem-account-state-v2",
            input: ByteArray = statement, body: String? = null, key: String = "dev-mac") = SignRequest(key, purpose, fresh, label, input, body)
        MobileKeySigner.validate(request(), "dev-mac", "dev-mac", named)
        MobileKeySigner.validate(request(fresh = false), "dev-mac", "dev-mac", named)
        MobileKeySigner.validate(request(SigningPurpose.KEY_GRANT, false, "atem-grant-v2"), "dev-mac", "dev-mac", named)
        for ((name, bad) in listOf("channel" to request(SigningPurpose.CHANNEL), "unlock" to request(SigningPurpose.UNLOCK_GRANT),
            "grant label on a state" to request(label = "atem-grant-v2"), "v1 label" to request(label = "atem-account-state-v1"),
            "state label on a grant" to request(SigningPurpose.KEY_GRANT), "another device's statement" to request(input = known("S6").statement),
            "body" to request(body = "{}"), "another key" to request(key = "dev-phone"), "empty" to request(input = ByteArray(0)),
            "too long" to request(input = ByteArray(1025)), "not a statement" to request(input = "atem-account-state-v2".toByteArray()))) {
            assertThrows(name, MobileDeviceIdentityFailure::class.java) { MobileKeySigner.validate(bad, "dev-mac", "dev-mac", named) }
        }
    }
}
