package build.agora.astation_mobile

import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.ClientConnection
import uniffi.atem_client_ffi.LogHead
import uniffi.atem_client_ffi.Outgoing
import uniffi.atem_client_ffi.SessionInfo
import uniffi.atem_client_ffi.WelcomeInfo

class MobileQuestionsTest {
    private companion object {
        const val SESSION = "ses-aaaaaaaaaaaa"
        const val PROCESS = "22222222-2222-4222-8222-222222222222"
        const val CARD = "88888888-8888-4888-8888-888888888888"
        const val PLAN = "## Move the sign-in code\n\n1. Take the token check out of `src/auth.ts`.\n\t- Keep its tests.\n2. Run all tests."
        val merge = question("Pull requests", "Should I merge both pull requests?", false,
            "Merge and deploy dev" to "Squash-merge both and remove the branches.", "Not yet" to "Leave both open.")
        val tests = question("", "Which tests should I run before that?", true, "Android" to "About 4 minutes.", "iPhone" to "", "Station" to "")

        fun question(header: String, text: String, several: Boolean, vararg options: Pair<String, String>): JSONObject =
            JSONObject().put("header", header).put("question", text).put("multi_select", several)
                .put("options", JSONArray(options.map { JSONObject().put("label", it.first).put("description", it.second) }))

        fun one(header: String = "", text: String = "Q", labels: List<String> = listOf("A"), description: String = "") =
            question(header, text, false, *labels.map { it to description }.toTypedArray())

        fun card(vararg questions: JSONObject, plan: String? = null, rules: JSONArray = JSONArray()): JSONObject =
            JSONObject().put("approval_id", CARD).put("session_id", SESSION).put("process_gen", PROCESS).put("tool", "AskUserQuestion")
                .put("summary", "One line of it").put("created_at", 1).put("always_rules", rules)
                .put("questions", if (questions.isEmpty()) null else JSONArray(questions.toList())).put("plan", plan)

        fun chosen(vararg options: Int, text: String? = null) = MobileAsk.Answer(options.toList(), text)
        fun long(count: Int) = "a".repeat(count)
    }

    private fun refused(what: String = "", block: () -> Unit) {
        assertTrue(what, runCatching(block).isFailure)
    }

    @Test fun aCardHasOneToFourQuestionsOrAPlanAndNoRule() {
        assertEquals(1, MobileAsk.read(card(merge))?.questions?.size)
        assertEquals(4, MobileAsk.read(card(merge, tests, merge, tests))?.questions?.size)
        assertEquals(PLAN, MobileAsk.read(card(plan = PLAN))?.plan)
        assertNull("an ordinary approval", MobileAsk.read(card()))
        refused { MobileAsk.read(card().put("questions", JSONArray())) }
        refused { MobileAsk.read(card(merge, tests, merge, tests, merge)) }
        refused("never both") { MobileAsk.read(card(merge, plan = PLAN)) }
        val rules = JSONArray().put(JSONObject().put("rule_id", "r").put("label", "l").put("scope", "session"))
        refused { MobileAsk.read(card(merge, rules = rules)) }
        refused { MobileAsk.read(card(plan = PLAN, rules = rules)) }
    }

    @Test fun theTextsOfACardHaveTheirBounds() {
        for (good in listOf(one(header = long(64)), one(text = long(2048)), one(text = "two\nlines", description = "two\nlines"),
            one(labels = List(8) { long(256) }), one(description = long(1024)), one(description = ""))) MobileAsk.read(card(good))
        for (bad in listOf(one(header = long(65)), one(header = "a\nb"), one(text = ""), one(text = long(2049)), one(text = "a\tb"),
            one(text = "a\u001bb"), one(text = "é".repeat(1025)), one(labels = emptyList()), one(labels = List(9) { "A" }),
            one(labels = listOf("")), one(labels = listOf(long(257))), one(labels = listOf("a\nb")), one(description = long(1025)),
            one(description = "a\u0085b"))) refused("$bad") { MobileAsk.read(card(bad)) }
        MobileAsk.read(card(plan = long(32_768)))
        for (bad in listOf("", long(32_769), "a\rb")) refused { MobileAsk.read(card(plan = bad)) }
        for (field in listOf("header", "question", "multi_select", "options")) refused(field) { MobileAsk.read(card(one().apply { remove(field) })) }
        refused { MobileAsk.read(card(one().apply { getJSONArray("options").getJSONObject(0).remove("description") })) }
    }

    @Test fun anAnswerIsCheckedAgainstItsQuestion() {
        val ask = requireNotNull(MobileAsk.read(card(merge, tests)))
        val (merge, tests) = ask.questions
        for (good in listOf(chosen(1), chosen(text = "Only the first one.\n\tThe second needs a test."))) assertTrue(good.fits(merge))
        for (bad in listOf(chosen(), chosen(0, 1), chosen(0, text = "and more"), chosen(2), chosen(-1), chosen(text = ""),
            chosen(text = long(2049)), chosen(text = "a\rb"))) assertFalse("$bad", bad.fits(merge))
        for (good in listOf(chosen(0), chosen(0, 2), chosen(0, 1, 2, text = long(2048)), chosen(text = "none"))) assertTrue(good.fits(tests))
        for (bad in listOf(chosen(), chosen(2, 0), chosen(1, 1), chosen(0, 3))) assertFalse("$bad", bad.fits(tests))
        assertTrue(ask.takes(listOf(chosen(0), chosen(0, 2))))
        assertFalse("one for each question", ask.takes(listOf(chosen(0))))
        assertFalse(ask.takes(listOf(chosen(0, 2), chosen(0))))
        assertFalse("a plan has no questions", MobileAsk(emptyList(), PLAN).takes(emptyList()))
    }

    private fun part(state: String, card: JSONObject = card(merge, tests), answers: List<MobileAsk.Answer>? = null) =
        card.put("id", "p").put("kind", "approval").put("state", state).put("reason", "answered_remote".takeIf { state == "answered" })
            .put("answers", answers?.let { rows -> JSONArray(rows.map { it.json() }) })

    @Test fun theChatsPartCarriesTheAnswersOnceItIsAnswered() {
        val answers = listOf(chosen(0), chosen(1, text = "and the Mac"))
        assertEquals("pending", MobileAsk.record(part("pending"))?.get("state"))
        val answered = requireNotNull(MobileAsk.record(part("answered", answers = answers)))
        assertEquals(CARD, answered["id"])
        assertEquals(listOf(mapOf("options" to listOf(0), "text" to null), mapOf("options" to listOf(1), "text" to "and the Mac")),
            answered["answers"])
        refused { MobileAsk.record(part("answered")) }
        for (state in listOf("answered", "answered_terminal")) {
            // The terminal also takes both, and nothing.
            val given = MobileAsk.record(part(state, answers = listOf(chosen(0, text = "and the Mac"), chosen())))
            assertEquals(listOf(mapOf("options" to listOf(0), "text" to "and the Mac"), mapOf("options" to emptyList<Int>(), "text" to null)),
                given?.get("answers"))
            for (bad in listOf(answers.take(1), listOf(chosen(2), answers[1]), listOf(answers[0], chosen(1, 0)), listOf(answers[0], chosen(text = "a\rb"))))
                refused("$bad") { MobileAsk.record(part(state, answers = bad)) }
            refused { MobileAsk.record(part(state, card(), emptyList())) }
            refused { MobileAsk.record(part(state, card(plan = PLAN), emptyList())) }
        }
        refused { MobileAsk.record(part("pending", answers = answers)) }
        refused { MobileAsk.record(part("answered", card(plan = PLAN), answers)) }
        refused("an ordinary approval is allowed or denied") { MobileAsk.record(part("answered", card())) }
        refused("never both") { MobileAsk.record(part("pending", card(merge, plan = PLAN))) }
        refused("an unknown state") { MobileAsk.record(part("someday")) }
        for (state in listOf("pending", "allowed", "denied", "answered_terminal", "expired", "closed")) {
            assertEquals(state, MobileAsk.record(part(state, card(plan = PLAN)))?.get("state"))
            assertNull("an ordinary approval", MobileAsk.record(part(state, card())))
        }
        val wish = "Leave it.\n\t" + long(2037)
        assertEquals(wish, MobileAsk.record(part("denied", card(plan = PLAN)).put("note", wish))?.get("note"))
        refused { MobileAsk.record(part("denied", card(plan = PLAN)).put("note", long(2049))) }
    }

    @Test fun everyTextCountsTowardTheMessage() {
        val plain = MobileAsk.textBytes(part("pending", card()))
        val texts = listOf("Pull requests", "Should I merge both pull requests?", "Merge and deploy dev",
            "Squash-merge both and remove the branches.", "Not yet", "Leave both open.", "Which tests should I run before that?",
            "Android", "About 4 minutes.", "iPhone", "Station").sumOf { it.length }
        assertEquals(plain + texts, MobileAsk.textBytes(part("pending")))
        assertEquals(plain + texts + 3, MobileAsk.textBytes(part("answered", answers = listOf(chosen(0), chosen(1, text = "né")))))
        assertEquals(plain + 32_768, MobileAsk.textBytes(part("pending", card(plan = long(32_768)))))
    }

    /** The chat after its host sent one message with [parts]. */
    private fun chat(vararg parts: JSONObject): Map<String, Any?> {
        val sent = mutableListOf<JSONObject>()
        val chat = MobileAgentChat(SESSION, PROCESS, JSONObject(), { sent += JSONObject(it).getJSONObject("data") }, { 0 },
            MobileChatFileRows { null }, {})
        chat.open()
        fun receive(op: String, sequence: Int, fields: JSONObject = JSONObject()) = chat.receive(JSONObject().put("data", fields.put("v", 1)
            .put("op", op).put("conversationId", sent.last().getString("conversationId")).put("agentId", SESSION)
            .put("generation", PROCESS).put("sequence", sequence)).toString())
        receive("opened", 0)
        receive("message", 1, JSONObject().put("messageId", "m").put("role", "assistant").put("turnId", "t").put("createdAt", 1)
            .put("parts", JSONArray(parts.toList())))
        return chat.snapshot(mapOf("host" to "genie"), history = false) { false }
    }

    @Suppress("UNCHECKED_CAST")
    private fun messages(chat: Map<String, Any?>) = chat["messages"] as List<Map<String, Any?>>

    @Test fun aChatShowsAQuestionApartFromItsTools() {
        val message = messages(chat(part("pending", card()), part("answered_terminal"))).single()
        assertEquals(listOf(mapOf("title" to "AskUserQuestion", "detail" to "One line of it")), message["tools"])
        val ask = (message["asks"] as List<*>).single() as Map<*, *>
        assertEquals("answered_terminal", ask["state"])
        assertEquals(mapOf("header" to "", "text" to "Which tests should I run before that?", "several" to true,
            "options" to listOf(mapOf("label" to "Android", "description" to "About 4 minutes."),
                mapOf("label" to "iPhone", "description" to ""), mapOf("label" to "Station", "description" to ""))),
            (ask["questions"] as List<*>).last())
    }

    @Test fun aMessageHoldsNoMoreThanItsBytesOfPlans() {
        fun plans(count: Int) = chat(*Array(count) { part("closed", card(plan = long(32_768))).put("id", "p$it") })
        val fits = plans(3)
        assertNull(fits["notice"])
        assertEquals(3, (messages(fits).single()["asks"] as List<*>).size)
        val over = plans(4)
        assertNotNull(over["notice"])
        assertTrue(messages(over).isEmpty())
    }

    /** Keeps what is decided instead of sending it. */
    private class Decisions : MobileDecisions {
        val payloads = mutableListOf<JSONObject>()
        var last: MobilePromptJournal.Record? = null
        override fun lastDecision(session: String, process: String, kind: String, subject: String) = last
        override suspend fun decide(session: String, process: String, kind: String, subject: String, payload: JSONObject,
            submit: ClientConnection.(request: String, at: ULong) -> Outgoing): Map<String, Any?> {
            payloads += payload
            became("pending")
            return requireNotNull(last).result()
        }
        fun became(status: String) {
            last = MobilePromptJournal.Record(UUID.randomUUID().toString(), SESSION, PROCESS, "digest", status, kind = "approval", subject = CARD)
        }
    }

    private class Host {
        val sent = Decisions()
        val session = SessionInfo(SESSION, PROCESS, "claude", "portal", "running", "waiting", null, null, listOf("chat-v1"), null, emptyList(),
            null, null, null, "{}")
        private val welcome = WelcomeInfo("member", "atem", listOf("view", "control"), 1u, listOf("approval.lease_free"), "account", "atem",
            1u, "attachment", "controller", "runtime", 1u, 1u, LogHead(1u, ""), emptyList(), "channel", null, null, null, null, "{}")
        val approvals = MobileAgentApprovals(welcome, sent)

        fun receive(card: JSONObject) = approvals.receive("approval_request", JSONObject().put("data", card).toString(), mapOf(SESSION to session))
        fun row() = approvals.approvals { mapOf("session" to it) }.single()
        fun decide(decision: String, vararg more: Pair<String, Any?>, by: SessionInfo = session) = runBlocking {
            approvals.decide(by, mapOf("approvalId" to CARD, "reviewId" to row()["reviewId"], "decision" to decision, *more), revoke = false)
        }
        val payload get() = sent.payloads.last()
    }

    private fun options(vararg options: Int, text: String? = null) =
        mapOf("options" to options.toList()) + (if (text == null) emptyMap() else mapOf("text" to text))

    @Test fun aQuestionTakesAnAnswerForEachPartOrNone() {
        val host = Host()
        assertTrue(host.receive(card(merge, tests)))
        assertEquals("AskUserQuestion", host.row()["summary"])
        assertEquals(2, (host.row()["questions"] as List<*>).size)
        val answers = listOf(options(0), options(0, 2, text = "and the Mac"))
        for (bad in listOf<Pair<String, Array<Pair<String, Any?>>>>("allowOnce" to emptyArray(), "allowAlways" to arrayOf("ruleId" to "r"),
            "answer" to emptyArray(), "answer" to arrayOf("answers" to answers.take(1)), "answer" to arrayOf("answers" to answers.reversed()),
            "answer" to arrayOf("answers" to answers, "message" to "a"), "deny" to arrayOf("answers" to answers)))
            refused("${bad.first} ${bad.second.toList()}") { host.decide(bad.first, *bad.second) }
        assertTrue(host.sent.payloads.isEmpty())
        host.decide("answer", "answers" to answers)
        assertEquals("""{"approval_id":"$CARD","decision":"answer","answers":[{"options":[0]},{"options":[0,2],"text":"and the Mac"}]}""".let(::JSONObject).toString(),
            host.payload.toString())
        refused("once") { host.decide("deny") }

        val other = Host()
        other.receive(card(merge))
        other.decide("deny")
        assertFalse(other.payload.has("message") || other.payload.has("answers"))
    }

    @Test fun aPlanTakesAYesOrWhatToChange() {
        for (change in listOf(null, "Leave src/legacy as it is.\n\t" + long(2020))) {
            val host = Host()
            host.receive(card(plan = PLAN))
            assertEquals(PLAN, host.row()["plan"])
            refused { host.decide("answer", "answers" to listOf(options(0))) }
            refused { host.decide("deny", "message" to long(2049)) }
            if (change == null) host.decide("allowOnce") else host.decide("deny", "message" to change)
            assertEquals(change, host.payload.opt("message"))
        }
    }

    @Test fun ownWordsNeedWhatAMessageNeeds() {
        val host = Host()
        host.receive(card(merge))
        val terminal = host.session.copy(capabilities = listOf("terminal-v1"))
        refused { host.decide("answer", "answers" to listOf(options(text = "Only the first one")), by = terminal) }
        host.decide("answer", "answers" to listOf(options(1)), by = terminal)
        assertEquals(1, host.sent.payloads.size)
    }

    @Test fun aRefusedAnswerCanBeGivenAgainButAnOrdinaryApprovalStaysAsItWas() {
        for ((asked, again) in listOf(card(merge) to true, card(plan = PLAN) to true, card() to false)) {
            val host = Host()
            host.receive(asked)
            assertEquals(true, host.row()["canAnswer"])
            host.sent.became("pending")
            assertEquals(false, host.row()["canAnswer"])
            host.sent.became("refused")
            assertEquals(again, host.row()["canAnswer"])
            host.sent.became("rejected")
            assertEquals(true, host.row()["canAnswer"])
            host.sent.became("completed")
            assertEquals(false, host.row()["canAnswer"])
        }
    }

    @Test fun theSameCardKeepsItsReviewAndAMalformedOneMakesNone() {
        val host = Host()
        host.receive(card(merge))
        val review = host.row()["reviewId"]
        host.receive(card(merge))
        assertEquals(review, host.row()["reviewId"])
        host.receive(card(tests))
        assertNotEquals(review, host.row()["reviewId"])
        val other = Host()
        refused { other.receive(card(merge, plan = PLAN)) }
        assertTrue(other.approvals.approvals { mapOf("session" to it) }.isEmpty())
    }
}
