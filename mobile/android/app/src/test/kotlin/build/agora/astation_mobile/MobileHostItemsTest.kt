package build.agora.astation_mobile

import kotlinx.coroutines.async
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import build.agora.astation_mobile.MobileHostItems.Request
import uniffi.atem_client_ffi.ActivityEntry
import uniffi.atem_client_ffi.ActivityFrom
import uniffi.atem_client_ffi.ActivityPage
import uniffi.atem_client_ffi.ActivityTo
import uniffi.atem_client_ffi.ItemInfo
import uniffi.atem_client_ffi.ItemKind
import uniffi.atem_client_ffi.ItemReason
import uniffi.atem_client_ffi.ItemReasonKind
import uniffi.atem_client_ffi.ItemResult
import uniffi.atem_client_ffi.ItemResultMessage
import uniffi.atem_client_ffi.ItemStatus
import uniffi.atem_client_ffi.Outgoing

/**
 * A host's activity list and the owner's decisions on the JVM, from host-work-items-v1.json read without the core:
 * the core's own sends and readers need a device. `seal` and `read` stand for them as the vectors show them.
 */
class MobileHostItemsTest {
    private val root = JSONObject(javaClass.classLoader!!.getResourceAsStream("host-work-items-v1.json")!!.bufferedReader().use { it.readText() })
    private val task = "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a"
    private val message = "2c3d4e5f-6a7b-4c8d-a9e0-f1a2b3c4d5e6"
    private val project = "4e5f6a7b-8c9d-4e0f-a1b2-c3d4e5f6a7b8"
    private val exchange = "11111111-1111-4111-8111-111111111111"
    private val created = 1793264005000L
    /** The eight wire names, in the order of the core's statuses. */
    private val statuses = list(root.getJSONArray("statuses")).map { it.getString("status") }
    private val sealed = mutableListOf<JSONObject>()
    private val frames = mutableListOf<ByteArray>()

    private fun list(array: JSONArray) = (0 until array.length()).map(array::getJSONObject)
    private fun named(section: String, name: String) = list(root.getJSONArray(section)).single { it.getString("name") == name }
    private fun text(row: JSONObject, key: String) = if (row.has(key)) row.getString(key) else null
    private fun plain(value: Any): Any = when (value) {
        is JSONObject -> value.keys().asSequence().associateWith { plain(value.get(it)) }
        is JSONArray -> (0 until value.length()).map { plain(value.get(it)) }
        is Number -> value.toLong()
        else -> value
    }
    private fun kind(row: JSONObject) = if (row.getString("kind") == "task") ItemKind.TASK else ItemKind.MESSAGE
    private fun status(row: JSONObject) = ItemStatus.entries[statuses.indexOf(row.getString("status"))]
    // The gateway's map takes only a reason's text.
    private fun reason(row: JSONObject) = text(row, "reason")?.let { ItemReason(it, ItemReasonKind.UNKNOWN, null, null, null, emptyList(), null) }

    private fun entry(row: JSONObject): ActivityEntry {
        val from = row.getJSONObject("from")
        val to = row.getJSONObject("to")
        val sessions = to.optJSONArray("sessions")?.let { ids -> (0 until ids.length()).map(ids::getString) }.orEmpty()
        return ActivityEntry(row.getLong("seq").toULong(), row.getString("id"), kind(row), text(row, "project_id"),
            ActivityFrom(from.getString("sender"), text(from, "session")),
            if (to.has("astation")) ActivityTo.Astation else ActivityTo.Host(to.getString("host_id"), sessions),
            status(row), reason(row), row.getLong("n").toULong(), row.getLong("created_at").toULong(),
            row.getLong("changed_at").toULong())
    }

    private fun read(json: String): ItemResultMessage {
        val data = JSONObject(json).getJSONObject("data")
        val result = data.getJSONObject("result")
        return ItemResultMessage(data.getString("id"), data.getString("re"), if (result.getString("kind") == "item") {
            val item = result.getJSONObject("item")
            ItemResult.Item(ItemInfo(item.getString("id"), kind(item), status(item), reason(item), item.getLong("n").toULong(),
                item.getLong("at").toULong(), null))
        } else {
            ItemResult.Activity(ActivityPage(list(result.getJSONArray("entries")).map(::entry), result.getLong("next").toULong(),
                result.getBoolean("more")))
        })
    }

    private fun seal(request: Request): Outgoing {
        val host = JSONObject().put("account_id", "acct-test-1").put("atem_device_id", "host-a").put("host_trust_gen", 1)
        val data = JSONObject().put("v", 1).put("id", exchange).put("host", host)
        when (request) {
            is Request.Activity -> data.put("op", "activity_list").put("project_id", request.project).put("after", request.after)
            is Request.Resume -> data.put("op", "work_resume").put("task_id", request.task).put("request_id", request.request)
            is Request.Done -> data.put("op", "work_done").put("task_id", request.task).put("request_id", request.request)
            is Request.Cancel -> data.put("op", "work_cancel").put("task_id", request.item)
        }
        val message = JSONObject().put("type", "session").put("data", data)
        sealed += message
        return Outgoing(exchange, message.toString().toByteArray())
    }

    private fun items() = MobileHostItems(::seal, { frames += it }, ::read, { statuses[it.ordinal] }) { "22222222-2222-4222-8222-222222222222" }

    /** A `host_work_result` as the channel hands it over. */
    private fun result(data: JSONObject) = JSONObject().put("type", "session").put("data", data).toString()
    private fun result(name: String) = result(named("results", name).getJSONObject("result"))
    /** One of the vectors' item statuses, as the answer to this channel's request. */
    private fun itemResult(name: String) = result(JSONObject(named("results", "a task done as it stands").getJSONObject("result").toString())
        .put("result", named("items", name).getJSONObject("result")))

    /** What `call` is refused with once `answer` ran against its sealed request. */
    private fun refused(call: suspend () -> Unit, answer: () -> Unit): String? = runBlocking {
        val outcome = async { runCatching { call() } }
        yield()
        answer()
        (outcome.await().exceptionOrNull() as? HostWorkRefused)?.reason
    }

    @Test fun aDisconnectFailsEveryWaitingRequest() = runBlocking {
        var sent = 0
        val items = MobileHostItems({ Outgoing("request-${sent++}", seal(it).frame) }, { }, ::read, { statuses[it.ordinal] })
        // Unconfined: each request resumes in place when it is failed, as on the main thread.
        val waiting = List(3) { async(Dispatchers.Unconfined) { runCatching { items.decide(task, "done") }.exceptionOrNull() } }
        items.disconnect()
        assertEquals(List(3) { "disconnected" }, waiting.map { (it.await() as? HostWorkRefused)?.reason })
    }

    @Test fun theStandInNamesAreTheStatusesOnTheWire() {
        assertEquals(ItemStatus.entries.map { it.name.lowercase() }, statuses)
    }

    @Test fun aPageReadsAsTheGatewaysMap() = runBlocking {
        val items = items()
        val page = async { items.activity(project, 41) }
        yield()
        assertEquals(plain(named("requests", "one project's activity after a cursor").getJSONObject("message")), plain(sealed.single()))
        assertArrayEquals(sealed.single().toString().toByteArray(), frames.single())
        assertTrue(items.receive(result("the first page, more to come")))
        assertEquals(mapOf("entries" to listOf(
            mapOf("id" to task, "kind" to "task", "from" to "member:dev-phone", "host" to "host-a", "project" to project,
                "status" to "working", "n" to 4L, "createdAt" to created),
            mapOf("id" to message, "kind" to "message", "from" to "host:host-b", "host" to "host-a", "project" to project,
                "status" to "delivered", "reason" to "taken by 1 of 3 agents", "n" to 2L, "createdAt" to created),
            mapOf("id" to "aaaaaaaa-0000-4000-8000-000000000003", "kind" to "message", "from" to "host:host-a", "host" to "host-b",
                "project" to project, "status" to "sent", "n" to 0L, "createdAt" to created),
            mapOf("id" to "aaaaaaaa-0000-4000-8000-000000000004", "kind" to "task", "from" to "host:host-a", "host" to "host-b",
                "project" to project, "status" to "relayed", "reason" to "host-b is offline", "n" to 0L, "createdAt" to created),
        ), "next" to 4L, "more" to true), page.await())

        val last = async { items.activity(project, 4) }
        yield()
        assertTrue(items.receive(result("nothing new")))
        assertEquals(mapOf("entries" to emptyList<Any>(), "next" to 9L, "more" to false), last.await())
    }

    @Test fun anEntryReadsAsTheGatewaysMap() {
        fun row(name: String) = items().presentation(entry(named("entries", name).getJSONObject("entry")))
        assertEquals("no host: it is for the people in Astation", mapOf("id" to "aaaaaaaa-0000-4000-8000-000000000005",
            "kind" to "message", "from" to "host:host-a", "project" to project, "status" to "consumed", "n" to 1L,
            "createdAt" to created), row("a message to the people in Astation, read"))
        assertEquals(mapOf("id" to "aaaaaaaa-0000-4000-8000-000000000006", "kind" to "task", "from" to "member:dev-mac",
            "host" to "host-a", "status" to "delivered", "reason" to "agent working", "n" to 2L, "createdAt" to created),
            row("an item with no project"))
        assertEquals("a reason the table doesn't hold is shown as it is", "queued behind a backup",
            row("a reason the table doesn't hold")["reason"])
        assertEquals("cancelled", row("a task this host sent, expired before any receipt")["status"])
        assertEquals("expired", row("a task this host sent, expired before any receipt")["reason"])
    }

    /** What the Dart side's `ActivityEntry.fromJson` takes. */
    @Test fun everyEntryOfTheVectorsIsOneTheDartSideReads() {
        val rows = list(root.getJSONArray("entries"))
        assertEquals(11, rows.size)
        for (row in rows) {
            val map = items().presentation(entry(row.getJSONObject("entry")))
            val name = row.getString("name")
            assertTrue(name, setOf("id", "kind", "from", "status", "n", "createdAt").all { it in map })
            assertTrue(name, (map.keys - setOf("id", "kind", "from", "status", "n", "createdAt", "host", "project", "reason")).isEmpty())
            assertTrue(name, map.filterKeys { it != "n" && it != "createdAt" }.values.all { it is String && it.isNotEmpty() })
            assertTrue(name, map["kind"] in setOf("message", "task") && map["status"] in statuses)
            assertTrue(name, (map["n"] as Long) >= 0 && map["createdAt"] is Long)
        }
    }

    @Test fun resumeAndDoneAskForTheVectorsRequests() = runBlocking {
        for ((request, sent, answer) in listOf(
            Triple("resume", "resume a task paused with its turn over", "a resumed task, delivered to its agent again"),
            Triple("done", "a task paused with its turn over is done as it stands", "a task done as it stands"))) {
            val items = items()
            val decision = async { items.decide(task, request) }
            yield()
            assertEquals(plain(named("requests", sent).getJSONObject("message")), plain(sealed.last()))
            assertArrayEquals(sealed.last().toString().toByteArray(), frames.last())
            assertTrue(items.receive(result(answer)))
            decision.await()
        }
    }

    @Test fun eachDecisionHasItsOwnRequestId() = runBlocking {
        val items = MobileHostItems(::seal, { frames += it }, ::read)
        for (request in listOf("resume", "done")) {
            val decision = async { items.decide(task, request) }
            yield()
            assertTrue(items.receive(result("a task done as it stands")))
            decision.await()
        }
        val ids = sealed.map { it.getJSONObject("data").getString("request_id") }
        assertEquals(2, ids.toSet().size)
        for (id in ids) assertTrue(id, Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}").matches(id))
    }

    @Test fun cancelNamesATaskOrAMessageAndIsAnsweredByItsStatus() = runBlocking {
        for ((id, answer) in listOf(task to "a task cancelled", message to "a message cancelled")) {
            val items = items()
            val decision = async { items.decide(id, "cancel") }
            yield()
            val data = sealed.last().getJSONObject("data")
            assertEquals(listOf("work_cancel", id, false), listOf(data.getString("op"), data.getString("task_id"), data.has("request_id")))
            assertTrue(items.receive(itemResult(answer)))
            decision.await()
        }
    }

    @Test fun aStaleCursorFailsAsStaleTarget() {
        val items = items()
        assertEquals("stale_target", refused({ items.activity(project, 41) }) { items.refused(exchange, "stale_target") })
        assertEquals("stale_target" to "Atem refused the request (stale_target).", MobileHostItems.failure(HostWorkRefused("stale_target")))
    }

    @Test fun anAnswerThatIsNotTheRequestsIsRefused() {
        fun answered(name: String) = result(named("answers", name).getJSONObject("result"))
        val items = items()
        assertEquals("changed", refused({ items.decide(task, "resume") }) {
            assertFalse("another request's answer is left alone", items.receive(answered("another request's answer")))
            assertTrue(items.receive(answered("another task's status")))
        })
        assertEquals("changed", refused({ items.decide(task, "resume") }) { assertTrue(items.receive(answered("a page for a decision"))) })
        assertEquals("changed", refused({ items.activity(project, 0) }) { assertTrue(items.receive(answered("a status for the list"))) })
        assertEquals("one the core's reader refuses", "changed", refused({ items.activity(project, 0) }) {
            assertTrue(items.receive(result(JSONObject().put("re", exchange))))
        })
        assertFalse("nothing waits any more", items.receive(result("nothing new")))
    }

    @Test fun aRefusalKeepsTheHostsCodeAndTheRestSaysWhatHappened() {
        val items = items()
        assertEquals("disconnected", refused({ items.decide(task, "done") }) { items.disconnect() })
        assertEquals("busy" to "Atem refused the request (busy).", MobileHostItems.failure(HostWorkRefused("busy")))
        assertEquals("request_unavailable" to "The host didn’t answer. Try again.", MobileHostItems.failure(HostWorkRefused("disconnected")))
        for (unsent in listOf(HostWorkRefused("changed"), IllegalArgumentException(), IllegalStateException())) {
            assertEquals("request_unavailable" to "The request wasn’t sent. Try again.", MobileHostItems.failure(unsent))
        }
        assertThrows(IllegalArgumentException::class.java) { runBlocking { items.decide(task, "complete") } }
        assertEquals("an unknown decision seals nothing", 1, sealed.size)
    }
}
