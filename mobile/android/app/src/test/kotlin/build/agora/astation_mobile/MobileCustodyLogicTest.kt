package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.CredAnswer
import uniffi.atem_client_ffi.CredCause
import uniffi.atem_client_ffi.CredSigned
import uniffi.atem_client_ffi.CredState
import uniffi.atem_client_ffi.KeyGrantWire
import uniffi.atem_client_ffi.KeySignedState
import uniffi.atem_client_ffi.LockState
import uniffi.atem_client_ffi.SignRequest
import uniffi.atem_client_ffi.SigningPurpose
import uniffi.atem_client_ffi.UnlockAnswerBody
import uniffi.atem_client_ffi.UnlockDenied
import uniffi.atem_client_ffi.UnlockDeniedCode
import uniffi.atem_client_ffi.UnlockPlain

class MobileCustodyLogicTest {
    @Test fun aFailingCheckRetriesBackingOffToThirtySeconds() {
        assertEquals(listOf(2_000L, 4_000L, 8_000L, 16_000L, 30_000L, 30_000L), (1..6).map(MobileUnlockCustodian::retryDelayMs))
    }

    @Test fun pollingBacksOffToAMinuteWhileTheStationFails() {
        assertEquals(listOf(10_000L, 20_000L, 40_000L, 60_000L, 60_000L, 60_000L), (1..6).map(MobileCustody::pollDelay))
        assertEquals(60_000L, MobileCustody.pollDelay(100))
    }

    /** Every operation of a channel of this phone's own. */
    private class Everything : MobileUnlockChannel, MobileKeyChannel {
        val sent = mutableListOf<String>()
        private fun send(op: String): String { sent += op; return op }
        override val items get() = throw AssertionError("lent")
        override fun sendUnlockGet(unlockId: String, hinted: UnlockPlain) = send("unlock_get")
        override fun sendUnlockAnswer(unlockId: String, body: UnlockAnswerBody) = sent.add("unlock_answer")
        override fun sendUnlockBegin() = send("unlock_begin")
        override fun sendCredRequests() = send("cred_requests")
        override fun sendCredAnswer(requestId: String, answer: CredAnswer) = send("cred_answer")
        override fun sendHostLock(lock: CredSigned) = sent.add("host_lock")
        override fun sendKeyGet() = send("key_get")
        override fun sendKeyPut(state: KeySignedState?, grants: List<KeyGrantWire>) = send("key_put")
        override suspend fun reply(need: String, session: String, text: String) { send("message_publish") }
        override fun close() { sent += "close" }
    }

    @Test fun theChannelAWaitingUnlockOpensSendsNothingButItsRequestAndItsAnswer() = runBlocking<Unit> {
        val channel = Everything()
        val limited: MobileUnlockChannel = MobileUnlockOnlyChannel(channel)
        assertFalse(limited is MobileKeyChannel)
        assertNull(limited.sendUnlockBegin())
        assertNull(limited.sendCredRequests())
        assertNull(limited.sendCredAnswer("request", CredAnswer.GLOBAL))
        assertFalse(limited.sendHostLock(CredSigned(ByteArray(1), ByteArray(64))))
        assertEquals("disconnected", assertThrows(HostWorkRefused::class.java) { limited.items }.reason)
        assertEquals("disconnected", assertThrows(HostWorkRefused::class.java) { runBlocking { limited.reply("need", "ses", "Yes") } }.reason)
        assertTrue(channel.sent.isEmpty())

        val plain = UnlockPlain("ab".repeat(32))
        assertEquals("unlock_get", limited.sendUnlockGet("unlock", plain))
        assertTrue(limited.sendUnlockAnswer("unlock", UnlockAnswerBody.Denied(UnlockDenied(UnlockDeniedCode.TIME, "late", null, null))))
        limited.close()
        assertEquals(listOf("unlock_get", "unlock_answer", "close"), channel.sent)
    }

    @Test fun theChannelAWaitingUnlockOpensHearsNothingElse() {
        fun heard(event: MobileCustody.ChannelEvent) = MobileUnlockOnlyChannel.heard(event)
        val cred = CredState(LockState.Locked, 1uL, CredCause.MANAGER, "dev-phone", 1uL, emptyList(), null)
        val ready = heard(MobileCustody.ChannelEvent.Ready("Studio", listOf("host.unlock", "host.keys", "host.creds"), cred))
            as MobileCustody.ChannelEvent.Ready
        assertEquals(Triple("Studio", listOf("host.unlock"), null), Triple(ready.name, ready.features, ready.cred))
        assertNull(heard(MobileCustody.ChannelEvent.Cred(cred)))
        for (op in listOf("unlock_pending", "unlock_result")) MobileCustody.ChannelEvent.Update(op, "{}").let { assertEquals(it, heard(it)) }
        for (op in listOf("cred_requests_result", "cred_answer_result", "host_lock_result", "key_info", "key_put_result", "host_work_result"))
            assertNull(op, heard(MobileCustody.ChannelEvent.Update(op, "{}")))
    }

    @Test fun unlockIdsAreLowercaseUuidVersionFour() {
        assertTrue(MobileUnlockCustodian.uuid("3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b"))
        for (bad in listOf("3F2A9C4E-8B1D-4E6F-9A7B-2C5D8E1F4A6B", "3f2a9c4e-8b1d-1e6f-9a7b-2c5d8e1f4a6b", "", "u"))
            assertFalse(bad, MobileUnlockCustodian.uuid(bad))
    }

    @Test fun shownTextDropsControlAndFormatCharacters() {
        assertEquals("boot-1", MobileCustody.display("boot\u0000-\u202e1\n"))
        assertEquals("ab", MobileCustody.display("a\u2068b\u2069"))
        assertEquals(200, MobileCustody.display("x".repeat(500)).length)
        assertEquals("\ud83d\ude42".repeat(3), MobileCustody.display("\ud83d\ude42".repeat(5), limit = 3))
    }

    @Test fun removalFailuresReadAsTheOwnersNextStep() {
        assertEquals("The removal wasn't confirmed.", MobileCustody.removalReason(MobileDeviceIdentityFailure("confirmation_required")))
        assertEquals("Another account change is in progress.", MobileCustody.removalReason(MobileDeviceIdentityFailure("busy")))
        for (waiting in listOf("approval_pending", "decision_pending"))
            assertEquals("Another account change is waiting, or the account's list needs review.",
                MobileCustody.removalReason(MobileDeviceIdentityFailure(waiting)))
        assertEquals("Removing the host didn't finish. Check the connection and retry.",
            MobileCustody.removalReason(java.io.IOException("x")))
    }

    private fun grant(input: Byte, body: String = """{"unlock":1}""") = SignRequest("dev-phone", SigningPurpose.UNLOCK_GRANT, true,
        "atem-unlock-grant-v2", ByteArray(48) { input }, body)

    @Test fun aGrantApprovalIsSpentOnceOnTheExactGrantWithinThirtySeconds() {
        var now = 1_000L
        val approval = MobileUnlockGrantApproval { now }
        assertThrows(MobileDeviceIdentityFailure::class.java) { approval.consume(grant(7)) }
        approval.approve(grant(7))
        assertThrows("another grant", MobileDeviceIdentityFailure::class.java) { approval.consume(grant(8)) }
        approval.approve(grant(7))
        approval.consume(grant(7))
        assertThrows("spent", MobileDeviceIdentityFailure::class.java) { approval.consume(grant(7)) }
        approval.approve(grant(7))
        now += 30_000
        assertThrows("expired", MobileDeviceIdentityFailure::class.java) { approval.consume(grant(7)) }
        approval.approve(grant(7))
        approval.withdraw()
        assertThrows("withdrawn", MobileDeviceIdentityFailure::class.java) { approval.consume(grant(7)) }

        for (bad in listOf(grant(7, ""), grant(7).copy(purpose = SigningPurpose.CHANNEL), grant(7).copy(freshConfirmation = false),
            grant(7).copy(label = "atem-unlock-grant-v1"), grant(7).copy(bodyJson = null))) {
            assertThrows(IllegalArgumentException::class.java) { approval.approve(bad) }
        }

        // The core's own request for an automatic unlock, and only as it makes it.
        val routine = grant(7).copy(purpose = SigningPurpose.UNLOCK_GRANT_ROUTINE, freshConfirmation = false)
        approval.approve(routine)
        assertThrows("not the owner's", MobileDeviceIdentityFailure::class.java) { approval.consume(grant(7)) }
        approval.approve(routine)
        approval.consume(routine)
        assertThrows(IllegalArgumentException::class.java) { approval.approve(routine.copy(freshConfirmation = true)) }
    }
}
