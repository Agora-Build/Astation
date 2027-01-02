package build.agora.astation_mobile

import build.agora.astation_mobile.MobileHostItems.Request
import build.agora.astation_mobile.MobileHostSchedules.Change
import kotlinx.coroutines.async
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import uniffi.atem_client_ffi.ItemReason
import uniffi.atem_client_ffi.ItemReasonKind
import uniffi.atem_client_ffi.ItemResult
import uniffi.atem_client_ffi.ItemResultMessage
import uniffi.atem_client_ffi.ItemStatus
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.ScheduleAct
import uniffi.atem_client_ffi.ScheduleAgent
import uniffi.atem_client_ffi.ScheduleDetail
import uniffi.atem_client_ffi.ScheduleDueRun
import uniffi.atem_client_ffi.ScheduleEndedBy
import uniffi.atem_client_ffi.ScheduleInfo
import uniffi.atem_client_ffi.SchedulePauseReason
import uniffi.atem_client_ffi.ScheduleRun
import uniffi.atem_client_ffi.ScheduleRunReason
import uniffi.atem_client_ffi.ScheduleSession
import uniffi.atem_client_ffi.ScheduleState
import uniffi.atem_client_ffi.ScheduleTiming

/** A host's schedules on the JVM, without the core: `seal` and `read` stand for its sends and readers. */
class MobileHostSchedulesTest {
    private val id = "9f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c"
    private val task = "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a"
    private val session = ScheduleSession("ses-aaaaaaaaaaaa", "c26b7a8f-9e0d-4c1b-9a2f-4e3d2c1b0a9f")
    private val daily = ScheduleTiming(86_400_000uL, 2_592_000_000uL, null)
    private val sent = mutableListOf<Request>()
    private val schedules = MobileHostSchedules()
    private var made = 0
    private var published = 0
    private var answer: ItemResult? = null
    private var changed: ScheduleInfo? = null

    private val items = items()

    private fun items(patience: Long = 15_000) = MobileHostItems({ sent += it; Outgoing("request-${sent.size}", ByteArray(0)) }, {},
        MobileHostTasks("host-a", { emptySet() }, {}), lists = false, { published++ },
        read = { ItemResultMessage("id", "re", answer!!) }, statusName = { it.name.lowercase() }, now = { 1L },
        makeId = { "made-${++made}" }, schedules = schedules, readSchedule = { changed!! }, patience = patience)

    /** `schedule` of the contract's section 16.6. */
    private fun schedule(id: String = this.id) = ScheduleInfo(scheduleId = id, rev = 1uL, sender = "member:dev-phone",
        agent = ScheduleAgent("claude", "Vox", session), text = "Run the tests.", everyMs = 86_400_000uL, lengthMs = 1_209_600_000uL,
        runMs = 7_200_000uL, startsAt = 1_793_264_400_000uL, endsAt = 1_794_474_000_000uL, state = ScheduleState.Active,
        asksRenewal = false, mayRenew = false, nextAt = 1_793_437_200_000uL, waits = null, done = 2uL, failed = 0uL, missed = 0uL,
        failures = 0uL, last = ScheduleRun(task, 1_793_350_800_000uL, ItemStatus.COMPLETED, null, 1_793_351_220_000uL,
            "All 412 tests pass."), lastMissed = null)

    private fun <T> exchange(result: ItemResult?, refusal: String? = null, work: suspend () -> T): Result<T> = runBlocking {
        val before = sent.size
        val outcome = async { runCatching { work() } }
        while (sent.size == before) yield()
        when {
            result != null -> {
                answer = result
                assertTrue(items.receive(JSONObject().put("data", JSONObject().put("re", "request-${sent.size}")).toString()))
            }
            refusal != null -> items.refused("request-${sent.size}", refusal)
            else -> items.disconnect()
        }
        outcome.await()
    }

    private fun reason(result: Result<*>) = (result.exceptionOrNull() as HostWorkRefused).reason
    private fun presented(schedule: ScheduleInfo) = MobileHostSchedules.presentation(schedule) { it.name.lowercase() }

    @Test fun theListIsReadAndThenFollowed() {
        exchange(ItemResult.Schedules(listOf(schedule()))) { items.readSchedules() }
        assertEquals(listOf<Request>(Request.Schedules), sent)
        assertEquals(listOf("Run the tests."), schedules.rows.map { it.text })

        // A change counts whatever its `rev`, and keeps its place. Another one is new.
        val second = "1f3e4d5c-6b7a-4f8e-ad9c-1b0a9f8e7d6c"
        for (now in listOf(schedule().copy(done = 3uL), schedule(second))) {
            changed = now
            assertTrue(items.receiveSchedule("{}"))
        }
        assertEquals(listOf(id to 3uL, second to 2uL), schedules.rows.map { it.scheduleId to it.done })
        changed = null
        assertFalse("one that doesn't read changes nothing", items.receiveSchedule("{}"))

        // A new list without one: it is gone. Without an answer the last state stays.
        exchange(ItemResult.Schedules(listOf(schedule(second)))) { items.readSchedules() }
        exchange(null) { items.readSchedules() }
        assertEquals(listOf(second), schedules.rows.map { it.scheduleId })
    }

    @Test fun theListIsAskedForAgainWithoutAnAnswer() = runBlocking {
        val items = items(patience = 250)
        val read = launch { items.readSchedules() }
        while (sent.size < 3) yield()
        answer = ItemResult.Schedules(listOf(schedule()))
        assertTrue(items.receive(JSONObject().put("data", JSONObject().put("re", "request-${sent.size}")).toString()))
        read.join()
        assertEquals(1, schedules.rows.size)
        assertEquals(setOf<Request>(Request.Schedules), sent.toSet())

        // Not over a channel that closed.
        val before = sent.size
        val last = launch { items.readSchedules() }
        while (sent.size == before) yield()
        items.disconnect()
        last.join()
        assertEquals(before + 1, sent.size)
    }

    @Test(timeout = 10_000) fun theListIsntAskedForAgainOnceItsConnectionIsOver() = runBlocking {
        withTimeoutOrNull(100) { items.readSchedules() }
        assertEquals(listOf<Request>(Request.Schedules), sent)
    }

    @Test fun oneIsReadWithItsWholeTextAndItsRuns() {
        val run = ScheduleRun(task, 1_793_350_800_000uL, ItemStatus.PAUSED,
            ItemReason("failed", ItemReasonKind.UNKNOWN, null, null, null, emptyList(), null), 1_793_351_220_000uL, null)
        val (read, detail) = exchange(ItemResult.Schedule(schedule().copy(last = run), ScheduleDetail("Run the tests.\nAll of them.", listOf(run)))) {
            items.schedule(id)
        }.getOrThrow()
        assertEquals(listOf<Request>(Request.Schedule(id)), sent)
        assertEquals("what was read is the list's state too", listOf(read), schedules.rows)
        assertEquals(mapOf("text" to "Run the tests.\nAll of them.", "runs" to listOf(mapOf("id" to task, "dueAt" to 1_793_350_800_000L,
            "status" to "paused", "reason" to "failed", "at" to 1_793_351_220_000L))),
            MobileHostSchedules.presentation(detail) { it.name.lowercase() })
        assertEquals("another one's answer", "changed", reason(exchange(ItemResult.Schedule(schedule("other"), null)) { items.schedule(id) }))
    }

    @Test fun aRequestTheHostDidntAnswerGoesAgainUnderItsIDs() {
        val new = Change.Add(session, "Run the tests.", 3_600_000, daily)
        fun put(index: Int) = (sent[index] as Request.PutSchedule).also {
            assertEquals(Request.PutSchedule(it.id, it.request, 0, "Run the tests.", 3_600_000, daily, session), it)
        }
        assertEquals("disconnected", reason(exchange(null) { items.send(new) }))
        assertNotEquals(put(0).id, put(0).request)
        val made = exchange(ItemResult.Schedule(schedule(put(0).id), null)) { items.send(new) }.getOrThrow()
        assertEquals(put(0).id, made.scheduleId)
        assertEquals(put(0), put(1))
        assertEquals(listOf(made), schedules.rows)

        // Once it is there, the same words make another one. A refusal ends it too.
        assertEquals("busy", reason(exchange(null, "busy") { items.send(new) }))
        exchange(null) { items.send(new) }
        assertEquals(3, listOf(0, 2, 3).map { put(it).request }.toSet().size)
        assertEquals(3, listOf(0, 2, 3).map { put(it).id }.toSet().size)
    }

    @Test fun aChangeAndADecisionNameTheRevLastRead() {
        val paused = schedule().copy(rev = 4uL, state = ScheduleState.Paused(SchedulePauseReason.BY_OWNER), nextAt = null)
        exchange(ItemResult.Schedule(paused, null)) { items.send(Change.Edit(id, 3, "New words", 3_600_000, null)) }
        val now = exchange(ItemResult.Schedule(paused, null)) { items.send(Change.Act(id, 3, MobileHostSchedules.act("pause"))) }.getOrThrow()
        assertEquals(listOf(Request.PutSchedule(id, "made-1", 3, "New words", 3_600_000, null, null),
            Request.ActSchedule(id, "made-2", 3, ScheduleAct.PAUSE)), sent)
        assertEquals(listOf(now), schedules.rows)
        assertEquals(ScheduleAct.entries.toList(), listOf("pause", "resume", "renew", "let_end", "end").map(MobileHostSchedules::act))
    }

    @Test fun onlyOneTheHostDoesntKnowIsDropped() {
        schedules.read(listOf(schedule()))
        assertEquals("stale_target", reason(exchange(null, "stale_target") { items.send(Change.Act(id, 1, ScheduleAct.PAUSE)) }))
        assertEquals(1, schedules.rows.size)
        assertEquals("forbidden", reason(exchange(null, "forbidden") { items.schedule(id) }))
        assertEquals(emptyList<ScheduleInfo>(), schedules.rows)
    }

    /** The same keys as the iPhone's (`testAScheduleIsPresentedAsThePhonesReadIt`). */
    @Test fun aScheduleIsPresentedAsThePhonesReadIt() {
        val row = mapOf("id" to id, "rev" to 1L, "sender" to "member:dev-phone", "provider" to "claude", "cwd" to "Vox",
            "session" to session.sessionId, "text" to "Run the tests.", "every" to 86_400_000L, "length" to 1_209_600_000L,
            "run" to 7_200_000L, "startsAt" to 1_793_264_400_000L, "endsAt" to 1_794_474_000_000L, "state" to "active",
            "asksRenewal" to false, "mayRenew" to false, "nextAt" to 1_793_437_200_000L, "done" to 2L, "failed" to 0L, "missed" to 0L,
            "failures" to 0L, "last" to mapOf("id" to task, "dueAt" to 1_793_350_800_000L, "status" to "completed",
                "at" to 1_793_351_220_000L, "answer" to "All 412 tests pass."))
        assertEquals(row, presented(schedule()))
        val waits = presented(schedule().copy(waits = ScheduleDueRun(1_793_350_800_000uL, ScheduleRunReason.NO_AGENT_RUNNING),
            lastMissed = ScheduleDueRun(1_793_264_400_000uL, ScheduleRunReason.RUN_NOT_OVER)))
        assertEquals(mapOf("dueAt" to 1_793_350_800_000L, "reason" to "no_agent_running"), waits["waits"])
        assertEquals(mapOf("dueAt" to 1_793_264_400_000L, "reason" to "run_not_over"), waits["lastMissed"])
        fun state(state: ScheduleState) = presented(schedule().copy(state = state)).let { it["state"] to it["reason"] }
        assertEquals("paused" to "sender_removed", state(ScheduleState.Paused(SchedulePauseReason.SENDER_REMOVED)))
        assertEquals("paused" to null, state(ScheduleState.Paused(SchedulePauseReason.BY_OWNER)))
        for ((by, device) in listOf(ScheduleEndedBy.Time to null, ScheduleEndedBy.Member("dev-mac") to "dev-mac")) {
            val ended = presented(schedule().copy(state = ScheduleState.Ended(1_793_437_200_000uL, by)))
            assertEquals(listOf("ended", 1_793_437_200_000L, device), listOf(ended["state"], ended["endedAt"], ended["endedBy"]))
        }
    }

    @Test fun aRefusalSaysWhatToDo() {
        for ((reason, code, message) in listOf(
            Triple("busy", "busy", "This host has 20 schedules. End one first."),
            Triple("stale_target", "stale_target", "This schedule has changed. Look at it again."),
            Triple("disconnected", "request_unavailable", "The host didn’t answer. Try again.")))
            assertEquals(code to message, MobileHostSchedules.failure(HostWorkRefused(reason)) { 20 })
    }
}
