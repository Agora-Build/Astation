package build.agora.astation_mobile

import kotlinx.coroutines.async
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import build.agora.astation_mobile.MobileHostItems.Request
import uniffi.atem_client_ffi.ActivityEntry
import uniffi.atem_client_ffi.ActivityFrom
import uniffi.atem_client_ffi.ActivityPage
import uniffi.atem_client_ffi.ActivityTo
import uniffi.atem_client_ffi.ItemContent
import uniffi.atem_client_ffi.ItemInfo
import uniffi.atem_client_ffi.ItemKind
import uniffi.atem_client_ffi.ItemReason
import uniffi.atem_client_ffi.ItemReasonKind
import uniffi.atem_client_ffi.ItemResult
import uniffi.atem_client_ffi.ItemResultMessage
import uniffi.atem_client_ffi.ItemStatus
import uniffi.atem_client_ffi.Outgoing

/**
 * A host's activity list, the owner's decisions and an agent's tasks on the JVM, from host-work-items-v1.json read without the core:
 * the core's own sends and readers need a device. `seal` and `read` stand for them as the vectors show them.
 */
class MobileHostItemsTest {
    private val root = JSONObject(javaClass.classLoader!!.getResourceAsStream("host-work-items-v1.json")!!.bufferedReader().use { it.readText() })
    private val task = "7d1c2b3a-4f5e-4d6c-8b7a-9f8e7d6c5b4a"
    private val message = "2c3d4e5f-6a7b-4c8d-a9e0-f1a2b3c4d5e6"
    private val group = "4e5f6a7b-8c9d-4e0f-a1b2-c3d4e5f6a7b8"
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
        return ActivityEntry(row.getLong("seq").toULong(), row.getString("id"), kind(row), text(row, "group_id"),
            text(row, "schedule_id"), ActivityFrom(from.getString("sender"), text(from, "session")),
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
                item.getLong("at").toULong(), text(item, "text")?.let { ItemContent(it, emptyList(), text(item, "from_session")) }))
        } else {
            ItemResult.Activity(ActivityPage(list(result.getJSONArray("entries")).map(::entry), result.getLong("next").toULong(),
                result.getBoolean("more")))
        })
    }

    private fun seal(request: Request): Outgoing {
        val host = JSONObject().put("account_id", "acct-test-1").put("atem_device_id", "host-a").put("host_trust_gen", 1)
        val data = JSONObject().put("v", 1).put("id", exchange).put("host", host)
        when (request) {
            // JSONObject leaves a null out, as the core does.
            is Request.Activity -> data.put("op", "activity_list").put("group_id", request.group).put("after", request.after)
            is Request.Resume -> data.put("op", "work_resume").put("task_id", request.task).put("request_id", request.request)
            is Request.Done -> data.put("op", "work_done").put("task_id", request.task).put("request_id", request.request)
            is Request.Cancel -> data.put("op", "work_cancel").put("task_id", request.item)
            is Request.Query -> data.put("op", "work_query").put("task_id", request.task)
            is Request.Enqueue -> data.put("op", "work_enqueue").put("task", request.task)
            is Request.Read -> data.put("op", "message_query").put("message_id", request.message)
            is Request.Publish -> data.put("op", "message_publish").put("message", request.message)
            else -> throw IllegalArgumentException("$request")
        }
        val message = JSONObject().put("type", "session").put("data", data)
        sealed += message
        return Outgoing(exchange, message.toString().toByteArray())
    }

    private val session = "ses-aaaaaaaaaaaa"
    private val other = "ses-bbbbbbbbbbbb"
    private var hidden = emptySet<String>()
    private var published = 0
    private var needed = 0

    private fun tasks(host: String = "host-a") = MobileHostTasks(host, { hidden }, { hidden = it }).apply { opened("dev-phone") }

    private fun items(tasks: MobileHostTasks = tasks(), lists: Boolean = true, needs: MobileAgentNeeds = MobileAgentNeeds { created },
        makeId: () -> String = { "22222222-2222-4222-8222-222222222222" }, seal: (Request) -> Outgoing = ::seal) =
        MobileHostItems(seal, { frames += it }, tasks, lists, { published++ }, { needed++ }, ::read,
            { entry(JSONObject(it).getJSONObject("data").getJSONObject("entry")) }, { statuses[it.ordinal] }, { created }, makeId, needs)

    private fun op() = sealed.last().getJSONObject("data").getString("op")
    private fun change(name: String) = named("activity_changed", name).getJSONObject("message").toString()

    /** The text rows show of a task: its status, `n` and what this phone adds. */
    private fun rows(items: MobileHostItems, session: String = this.session) =
        items.rows(session).map { listOf(it["id"], it["status"], it["n"], it["prompt"], it["mine"]) }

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
        val items = items { Outgoing("request-${sent++}", seal(it).frame) }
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
        val page = async { items.activity(group, 41) }
        yield()
        assertEquals(plain(named("requests", "one group's activity after a cursor").getJSONObject("message")), plain(sealed.single()))
        assertArrayEquals(sealed.single().toString().toByteArray(), frames.single())
        assertTrue(items.receive(result("the first page, more to come")))
        assertEquals(mapOf("entries" to listOf(
            mapOf("id" to task, "kind" to "task", "from" to "member:dev-phone", "host" to "host-a", "group" to group,
                "status" to "working", "n" to 4L, "createdAt" to created),
            mapOf("id" to message, "kind" to "message", "from" to "host:host-b", "host" to "host-a", "group" to group,
                "status" to "delivered", "reason" to "taken by 1 of 3 agents", "n" to 2L, "createdAt" to created),
            mapOf("id" to "aaaaaaaa-0000-4000-8000-000000000003", "kind" to "message", "from" to "host:host-a", "host" to "host-b",
                "group" to group, "status" to "sent", "n" to 0L, "createdAt" to created),
            mapOf("id" to "aaaaaaaa-0000-4000-8000-000000000004", "kind" to "task", "from" to "host:host-a", "host" to "host-b",
                "group" to group, "status" to "relayed", "reason" to "host-b is offline", "n" to 0L, "createdAt" to created),
        ), "next" to 4L, "more" to true), page.await())

        val last = async { items.activity(group, 4) }
        yield()
        assertTrue(items.receive(result("nothing new")))
        assertEquals(mapOf("entries" to emptyList<Any>(), "next" to 9L, "more" to false), last.await())
    }

    @Test fun anEntryReadsAsTheGatewaysMap() {
        fun row(name: String) = items().presentation(entry(named("entries", name).getJSONObject("entry")))
        assertEquals("no host: it is for the people in Astation", mapOf("id" to "aaaaaaaa-0000-4000-8000-000000000005",
            "kind" to "message", "from" to "host:host-a", "group" to group, "status" to "consumed", "n" to 1L,
            "createdAt" to created), row("a message to the people in Astation, read"))
        assertEquals(mapOf("id" to "aaaaaaaa-0000-4000-8000-000000000006", "kind" to "task", "from" to "member:dev-mac",
            "host" to "host-a", "status" to "delivered", "reason" to "agent working", "n" to 2L, "createdAt" to created),
            row("an item with no group"))
        assertEquals("a reason the table doesn't hold is shown as it is", "queued behind a backup",
            row("a reason the table doesn't hold")["reason"])
        assertEquals("cancelled", row("a task this host sent, expired before any receipt")["status"])
        assertEquals("expired", row("a task this host sent, expired before any receipt")["reason"])
    }

    @Test fun aSchedulesRunIsInsideIt() {
        val run = entry(named("entries", "a run of a schedule").getJSONObject("entry"))
        assertEquals("66666666-6666-4666-8666-666666666666", items().presentation(run)["schedule"])
        val tasks = tasks()
        tasks.take(run)
        assertEquals("not among the agent's tasks", emptyList<Any>(), rows(items(tasks)))
    }

    /** What the Dart side's `ActivityEntry.fromJson` takes. */
    @Test fun everyEntryOfTheVectorsIsOneTheDartSideReads() {
        val rows = list(root.getJSONArray("entries"))
        assertEquals(12, rows.size)
        for (row in rows) {
            val map = items().presentation(entry(row.getJSONObject("entry")))
            val name = row.getString("name")
            assertTrue(name, setOf("id", "kind", "from", "status", "n", "createdAt").all { it in map })
            assertTrue(name, (map.keys - setOf("id", "kind", "from", "status", "n", "createdAt", "host", "group", "reason", "schedule")).isEmpty())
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
        val items = items(makeId = { UUID.randomUUID().toString() })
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
        assertEquals("stale_target", refused({ items.activity(group, 41) }) { items.refused(exchange, "stale_target") })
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
        assertEquals("changed", refused({ items.activity(group, 0) }) { assertTrue(items.receive(answered("a status for the list"))) })
        assertEquals("one the core's reader refuses", "changed", refused({ items.activity(group, 0) }) {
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

    @Test fun aManagersTasksAreTheListsAndItsChanges() = runBlocking {
        val items = items()
        val following = launch { items.follow() }
        yield()
        assertEquals(plain(named("requests", "the activity list from its start").getJSONObject("message")), plain(sealed.single()))
        assertTrue(items.receive(result("the first page, more to come")))
        yield()
        assertEquals("on from the page's cursor", 4L, sealed.last().getJSONObject("data").getLong("after"))
        assertTrue(items.receive(result("the last page")))
        yield()
        assertEquals("a message and another host's task aren't an agent's", listOf(
            listOf("aaaaaaaa-0000-4000-8000-000000000007", "paused", 5L, null, null), listOf(task, "working", 4L, null, true)),
            rows(items).sortedByDescending { it[0].toString() })
        assertTrue("aaaaaaaa-0000-4000-8000-000000000006" in items.rows(other).map { it["id"] })
        assertEquals("each page is shown, and what an agent needs is read", 2 to "message_query", published to op())
        assertTrue(items.receive(itemResult("a message cancelled")))
        yield()
        items.ask(task)
        yield()
        assertEquals("a hint brings nothing the list doesn't", 3, sealed.size)
        following.cancelAndJoin()
    }

    @Test fun aChangeReplacesOnlyAnOlderState() {
        val items = items()
        assertTrue(items.receiveChange(change("a task's change")))
        assertEquals(listOf(listOf(task, "working", 4L, null, true)), rows(items))
        val older = JSONObject(change("a task's change")).apply {
            getJSONObject("data").getJSONObject("entry").put("n", 2).put("status", "delivered")
        }
        items.receiveChange(older.toString())
        assertEquals("working", items.rows(session).single()["status"])
        assertTrue(items.receiveChange(change("a message to the people in Astation, read")))
        assertEquals("another agent's", listOf(task), items.rows(session).map { it["id"] })
        assertFalse("one that doesn't read changes nothing", items.receiveChange("{}"))
    }

    @Test fun aGroupsPageIsFollowedByAReadWithoutAGroup() = runBlocking {
        val items = items()
        val following = launch { items.follow() }
        yield()
        assertTrue(items.receive(result("nothing new")))
        yield()
        val page = async { items.activity(group, 0) }
        yield()
        assertEquals(group, sealed.last().getJSONObject("data").getString("group_id"))
        assertTrue(items.receive(result("the first page, more to come")))
        page.await()
        yield()
        val again = sealed.last().getJSONObject("data")
        assertEquals("from the last entry read without one", listOf(false, 9L), listOf(again.has("group_id"), again.getLong("after")))
        assertEquals(3, sealed.size)
        following.cancelAndJoin()
    }

    @Test fun aFailedReadLeavesTheChannelAndTheNextOneGoesOn() = runBlocking {
        val items = items()
        val following = launch { items.follow() }
        yield()
        items.refused(exchange, "busy")
        yield()
        assertTrue(following.isActive)
        val page = async { items.activity(group, 0) }
        yield()
        assertTrue(items.receive(result("nothing new")))
        page.await()
        yield()
        assertEquals(0L, sealed.last().getJSONObject("data").getLong("after"))
        following.cancelAndJoin()
    }

    private val need = "aaaaaaaa-0000-4000-8000-000000000005"
    private val asksFor = "I need a Docker Hub token that can push images."

    private fun changed(id: String, from: JSONObject, to: JSONObject, at: Long = created, status: String = "consumed") = result(JSONObject()
        .put("op", "activity_changed").put("entry", JSONObject().put("seq", 9).put("id", id).put("kind", "message").put("from", from)
            .put("to", to).put("status", status).put("n", 1).put("created_at", at).put("changed_at", at)))
    private fun toAstation(id: String, at: Long = created, status: String = "consumed") =
        changed(id, JSONObject().put("sender", "host:host-a").put("session", other), JSONObject().put("astation", true), at, status)
    private fun toSession(sender: String, at: Long, to: String = other) = changed("bbbbbbbb-0000-4000-8000-000000000001",
        JSONObject().put("sender", sender), JSONObject().put("host_id", "host-a").put("sessions", JSONArray(listOf(to))), at)
    private fun content(id: String, text: String) = result(JSONObject(named("results", "a message to astation, read with its content")
        .getJSONObject("result").toString()).apply { getJSONObject("result").getJSONObject("item").put("id", id).put("text", text) })

    @Test fun anAgentsMessageToAstationIsANeedWithItsText() = runBlocking {
        val items = items()
        val following = launch { items.follow() }
        yield()
        assertTrue(items.receive(result("nothing new")))
        yield()
        assertTrue(items.receiveChange(toAstation(need, status = "sent")))
        assertTrue("nothing to show before its text", items.needs.isEmpty())
        yield()
        assertTrue(items.receive(result("nothing new")))
        yield()
        assertEquals(listOf("message_query", need), sealed.last().getJSONObject("data").let { listOf(it.getString("op"), it.getString("message_id")) })
        assertTrue(items.receive(content(need, asksFor)))
        yield()
        assertEquals(listOf(MobileAgentNeeds.Need(need, other, null, created, asksFor)), items.needs)
        assertEquals(1, needed)

        // The read consumed it, which the host tells: nothing is read or shown again.
        val asked = sealed.size
        assertTrue(items.receiveChange(toAstation(need)))
        yield()
        assertEquals(asked to 1, sealed.size to needed)
        following.cancelAndJoin()
    }

    /** A need with its text, on a channel that lists. */
    private suspend fun withNeed(items: MobileHostItems, id: String = need, at: Long = created) = kotlinx.coroutines.coroutineScope {
        val following = launch { items.follow() }
        yield()
        items.receive(result("nothing new"))
        yield()
        items.receiveChange(toAstation(id, at))
        yield()
        items.receive(result("nothing new"))
        yield()
        items.receive(content(id, asksFor))
        yield()
        following.cancelAndJoin()
        assertEquals(listOf(id), items.needs.map { it.id })
    }

    @Test fun aNeedIsOverOnceAPersonWroteToItsSessionOrItsMessageWasCancelled() = runBlocking {
        val items = items()
        withNeed(items)
        items.receiveChange(toSession("host:host-b", created + 1))
        items.receiveChange(toSession("member:dev-mac", created + 1, to = session))
        items.receiveChange(toSession("member:dev-mac", created - 1))
        assertEquals("another agent's message, another session's and an earlier one", 1, items.needs.size)
        items.receiveChange(toSession("member:dev-mac", created + 1))
        assertTrue(items.needs.isEmpty())

        val cancelled = items()
        withNeed(cancelled)
        cancelled.receiveChange(toAstation(need, status = "cancelled"))
        assertTrue(cancelled.needs.isEmpty())
    }

    private fun hint(text: String = "I need a Docker", session: String? = other, at: Long = created) =
        MobileAstationMessage("acct-test-1", "host-a", 1uL, need, session, text, at.toULong())

    @Test fun aMessagesHintIsANeedWithNoChannelOpenAndOneWithTheListsEntry() = runBlocking {
        val needs = MobileAgentNeeds { created }
        needs.hinted(hint(session = null))
        needs.hinted(hint(text = " "))
        assertTrue("one from a terminal, and one that says nothing", needs.open().isEmpty())
        needs.hinted(hint())
        needs.hinted(hint())
        assertEquals(listOf(MobileAgentNeeds.Need(need, other, null, created, "I need a Docker")), needs.open())

        // A channel's list has it too, and gives the rest of its text.
        val items = items(needs = needs)
        val following = launch { items.follow() }
        yield()
        items.receiveChange(toAstation(need, status = "sent"))
        items.receive(result("nothing new"))
        yield()
        items.receive(content(need, asksFor))
        yield()
        following.cancelAndJoin()
        assertEquals(listOf(MobileAgentNeeds.Need(need, other, null, created, asksFor)), needs.open())
        needs.hinted(hint())
        assertEquals(asksFor, needs.open().single().text)
    }

    @Test fun aHintedNeedIsOverAfterAReplyADayOrItsSession() = runBlocking {
        var now = created
        val needs = MobileAgentNeeds { now }
        val items = items(lists = false, needs = needs, makeId = { message })
        needs.hinted(hint())
        val sent = async { items.reply(need, "member:dev-phone", target, "Use the GitHub registry instead") }
        yield()
        assertEquals("until the host took it", 1, needs.open().size)
        assertTrue(items.receive(itemResult("a message cancelled")))
        sent.await()
        needs.hinted(hint())
        assertTrue("its hint again changes nothing", needs.open().isEmpty())
        needs.hinted(MobileAstationMessage("acct-test-1", "host-a", 1uL, "later", other, "And now?", (created + 5).toULong()))
        assertEquals("a later one is new", listOf("later"), needs.open().map { it.id })

        needs.keep(setOf(other))
        assertEquals(1, needs.open().size)
        now += MobileAgentNeeds.DAY_MS + 5
        assertTrue(needs.open().isEmpty())
        now = created
        needs.keep(setOf(session))
        assertTrue(needs.open().isEmpty())
    }

    @Test fun aNeedOfYesterdayIsNeitherReadNorShown() = runBlocking {
        val items = items()
        val following = launch { items.follow() }
        yield()
        items.receive(result("nothing new"))
        yield()
        items.receiveChange(toAstation(need, created - MobileAgentNeeds.DAY_MS))
        yield()
        assertEquals("activity_list", op())
        following.cancelAndJoin()
    }

    @Test fun aReplyIsAMessageToTheSessionThatAsked() = runBlocking {
        val ids = ArrayDeque(listOf(message, "77777777-7777-4777-8777-777777777777"))
        val items = items(makeId = { ids.removeFirst() })
        withNeed(items)
        val sent = async { items.reply(need, "member:dev-phone", target, "Use the GitHub registry instead") }
        yield()
        val vector = named("requests", "a member device's message to one session").getJSONObject("message").getJSONObject("data")
        val data = sealed.last().getJSONObject("data")
        assertEquals(vector.keys().asSequence().toSet(), data.keys().asSequence().toSet())
        assertEquals(vector.getJSONObject("message").keys().asSequence().toSet(), data.getJSONObject("message").keys().asSequence().toSet())
        assertEquals(mapOf("message_id" to message, "workflow_id" to "77777777-7777-4777-8777-777777777777", "sender" to "member:dev-phone",
            "created_at" to created, "expires_at" to created + 86_340_000, "target" to plain(target),
            "text" to "Use the GitHub registry instead", "context" to emptyList<Any>()), plain(data.getJSONObject("message")))
        assertEquals("until the host took it", 1, items.needs.size)
        assertTrue(items.receive(itemResult("a message cancelled")))
        sent.await()
        assertTrue(items.needs.isEmpty())
    }

    @Test fun aReplyTheHostDidntAnswerIsSentAgainAsItWas() = runBlocking {
        val items = items(makeId = { UUID.randomUUID().toString() })
        withNeed(items)
        fun sent() = plain(sealed.last().getJSONObject("data").getJSONObject("message")) as Map<*, *>
        suspend fun reply(words: String) = refused({ items.reply(need, "member:dev-phone", target, words) }) { items.disconnect() }
        assertEquals("disconnected", reply("Use the GitHub registry"))
        val first = sent()
        reply("Something else")
        assertNotEquals(first["message_id"], sent()["message_id"])
        reply("Use the GitHub registry")
        assertEquals(first, sent())
        assertEquals("busy", refused({ items.reply(need, "member:dev-phone", target, "Use the GitHub registry") }) { items.refused(exchange, "busy") })
        reply("Use the GitHub registry")
        assertNotEquals("the host refused that one", first["message_id"], sent()["message_id"])
        assertEquals("the card stays", 1, items.needs.size)

        val before = sealed.size
        assertThrows(AgentRequestRefused::class.java) {
            runBlocking { items.reply(need, "member:dev-phone", target, "é".repeat(MobileHostItems.LONGEST_MESSAGE / 2 + 1)) }
        }
        assertEquals(before, sealed.size)
    }

    private val target = JSONObject().put("account_id", "acct-test-1").put("atem_device_id", "host-a").put("host_trust_gen", 1)
        .put("session_id", session).put("process_gen", "66666666-6666-4666-8666-666666666666")

    private fun accepted(id: String = task) = itemResult("an accepted request: delivered, n 1").replace(task, id)

    @Test fun aTaskIsListedAsItsHostAnswered() = runBlocking {
        val ids = ArrayDeque(listOf(task, "77777777-7777-4777-8777-777777777777"))
        val items = items(makeId = { ids.removeFirst() })
        val sent = async { items.send(target, "Check the build", 3_600_000) }
        yield()
        assertEquals(mapOf("task_id" to task, "workflow_id" to "77777777-7777-4777-8777-777777777777", "target" to plain(target),
            "expires_at" to created + 3_600_000, "prompt" to "Check the build", "context" to emptyList<Any>()),
            plain(sealed.single().getJSONObject("data").getJSONObject("task")))
        assertTrue("nothing before the answer", items.rows(session).isEmpty())
        assertTrue(items.receive(accepted()))
        assertEquals(task, sent.await())
        assertEquals(mapOf("id" to task, "kind" to "task", "from" to "member:dev-phone", "host" to "host-a", "status" to "delivered",
            "n" to 1L, "createdAt" to created, "prompt" to "Check the build", "mine" to true), items.rows(session).single())
        assertTrue(items.rows(other).isEmpty())
        assertTrue(items.receiveChange(change("a task's change")))
        assertEquals("the host's entry keeps the words", listOf(listOf(task, "working", 4L, "Check the build", true)), rows(items))
    }

    @Test fun aHostsEntryThatCameFirstStays() = runBlocking {
        val items = items(makeId = { task })
        val sent = async { items.send(target, "Check the build", 3_600_000) }
        yield()
        assertTrue(items.receiveChange(change("a task's change")))
        assertTrue(items.receive(accepted()))
        sent.await()
        assertEquals(listOf(listOf(task, "working", 4L, "Check the build", true)), rows(items))
    }

    @Test fun aRefusedOrUnansweredTaskIsNotListed() {
        val items = items(makeId = { task })
        for ((reason, answer) in listOf<Pair<String, () -> Unit>>("expired" to { items.refused(exchange, "expired") },
            "disconnected" to items::disconnect)) {
            assertEquals(reason, refused({ items.send(target, "Check the build", 3_600_000) }, answer))
            assertTrue(items.rows(session).isEmpty())
        }
    }

    @Test fun aTaskTheHostDidntAnswerIsSentAgainAsItWas() = runBlocking {
        val tasks = tasks()
        var at = created
        fun channel() = MobileHostItems(::seal, { frames += it }, tasks, true, { published++ }, {}, ::read,
            { throw UnsupportedOperationException() }, { statuses[it.ordinal] }, { at })
        fun sent() = plain(sealed.last().getJSONObject("data").getJSONObject("task")) as Map<*, *>
        suspend fun send(words: String = "Check the build", to: String = session, answer: (MobileHostItems) -> Unit) {
            val items = channel()
            val target = JSONObject(target.toString()).put("session_id", to)
            val sending = async { runCatching { items.send(target, words, 3_600_000) } }
            yield()
            answer(items)
            sending.await()
        }
        val lost: (MobileHostItems) -> Unit = { it.disconnect() }
        send(answer = lost)
        val first = sent()
        send("Something else", answer = lost)
        assertNotEquals("other words", first["task_id"], sent()["task_id"])
        send(to = other, answer = lost)
        assertNotEquals("another session", first["task_id"], sent()["task_id"])
        at += 60_000
        send { it.receive(accepted(sent()["task_id"] as String)) }
        assertEquals("on a later channel, the very same request", first, sent())
        assertEquals(first["task_id"], channel().rows(session).single()["id"])

        send { it.refused(exchange, "busy") }
        val second = sent()
        assertNotEquals("the host answered that one", first["task_id"], second["task_id"])
        send(answer = lost)
        val third = sent()
        assertNotEquals("the host refused that one", second["task_id"], third["task_id"])
        at += 3_600_000
        send(answer = lost)
        assertNotEquals("that one ended", third["task_id"], sent()["task_id"])
    }

    @Test fun aTaskStaysWithinAtemsLimits() = runBlocking {
        val items = items(makeId = { task })
        val failure = runCatching { items.send(target, "a".repeat(MobileHostItems.LONGEST_TASK + 1), 3_600_000) }.exceptionOrNull()
        assertEquals("too_large" to "This task is too large. Shorten it and try again.", MobileHostItems.failure(requireNotNull(failure)))
        assertTrue(sealed.isEmpty())
        val sent = async { items.send(target, "a".repeat(MobileHostItems.LONGEST_TASK), 86_400_000) }
        yield()
        assertEquals("a minute less than 24 h", created + 86_340_000,
            sealed.single().getJSONObject("data").getJSONObject("task").getLong("expires_at"))
        assertTrue(items.receive(accepted()))
        assertEquals(task, sent.await())
    }

    @Test fun aDeviceThatCantReadTheListAsksAboutItsOwnTasks() = runBlocking {
        val tasks = tasks()
        val items = items(tasks, lists = false, makeId = { task })
        val following = launch { items.follow() }
        yield()
        assertTrue("it never asks for the list", sealed.isEmpty())
        val sent = async { items.send(target, "Check the build", 3_600_000) }
        yield()
        assertTrue(items.receive(accepted()))
        sent.await()
        yield()
        assertEquals("the answer was the status", 1, sealed.size)
        assertEquals(listOf(listOf(task, "delivered", 1L, "Check the build", true)), rows(items))

        items.ask(message)
        yield()
        assertEquals("a hint about another task asks nothing", 1, sealed.size)
        items.ask(task)
        yield()
        assertEquals(2, sealed.size)
        assertEquals(plain(named("requests", "a task's status").getJSONObject("message")), plain(sealed.last()))
        assertTrue(items.receive(itemResult("a task paused, its turn over")))
        yield()
        assertEquals(listOf(listOf(task, "paused", 6L, "Check the build", true)), rows(items))
        assertEquals("interrupted", items.rows(session).single()["reason"])

        val decision = async { items.decide(task, "resume") }
        yield()
        assertEquals("work_resume", op())
        assertTrue(items.receive(result("a resumed task, delivered to its agent again")))
        decision.await()
        assertEquals("the answer is the row's status", "delivered", items.rows(session).single()["status"])
        yield()
        assertEquals("work_query", op())
        following.cancelAndJoin()

        tasks.opened("dev-phone")
        val again = launch { items(tasks, lists = false).follow() }
        yield()
        assertEquals("a new channel asks about the unfinished ones", 5 to "work_query", sealed.size to op())
        again.cancelAndJoin()
    }

    @Test fun deletingHidesAFinishedTaskByItsIdAlone() = runBlocking {
        val tasks = tasks()
        val items = items(tasks)
        assertTrue(items.receiveChange(change("a task's change")))
        assertThrows(IllegalArgumentException::class.java) { tasks.remove(task) }
        assertThrows(IllegalArgumentException::class.java) { tasks.remove(message) }
        val done = async { items.decide(task, "done") }
        yield()
        assertTrue(items.receive(result("a task done as it stands")))
        done.await()
        tasks.remove(task)
        assertTrue(items.rows(session).isEmpty())
        assertEquals(setOf(task), hidden)

        hidden = hidden + message
        tasks.opened("dev-phone")
        val channel = items(tasks)
        val following = launch { channel.follow() }
        yield()
        assertTrue(channel.receive(result("the first page, more to come")))
        yield()
        assertEquals("not before the whole list was read", setOf(task, message), hidden)
        assertTrue(channel.receive(result("the last page")))
        yield()
        assertEquals("one the host no longer lists is dropped", setOf(task), hidden)
        assertFalse(channel.rows(session).any { it["id"] == task })
        following.cancelAndJoin()
    }

    @Test fun anAgentShowsItsNewestTasks() {
        val items = items()
        for (number in 0 until 40) items.receiveChange(JSONObject(change("a task's change")).apply {
            getJSONObject("data").getJSONObject("entry").put("id", "task-$number").put("created_at", created + number)
        }.toString())
        assertEquals((39 downTo 8).map { "task-$it" }, items.rows(session).map { it["id"] })
    }
}
