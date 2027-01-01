package build.agora.astation_mobile

import build.agora.astation_mobile.MobileRoomFailure.Kind
import build.agora.astation_mobile.MobileRoomHTTP.*
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

private const val ENTRY = """{"id":"d1","lease":"l1","epoch":3,"appId":"app","channel":"c3","linkOn":true,"me":{"uid":1201,"token":"007a","expiresAt":1798680000000},"people":[{"uid":1201,"name":"Lee","role":"owner"},{"uid":1301,"name":"Tom","role":"guest","asks":true}],"voice":1203,"hears":1201}"""

/** The room contract's requests and answers. The twin of `RemoteRoomHTTPTests`. */
class MobileRoomHTTPTest {
    private val calls = mutableListOf<Triple<String, String, JSONObject?>>()
    private val answers = mutableListOf<Pair<String, Int>>()
    private fun say(body: String, status: Int = 200) { answers += body to status }
    private val passes = mutableListOf<String>()
    private val api = MobileRoomHTTP(send = ::answer)
    private val nobody = MobileRoomHTTP(Pass.Nobody, ::answer)

    private suspend fun answer(method: String, path: String, body: JSONObject?, pass: Pass, status: (Int) -> Unit): JSONObject {
        calls += Triple(method, path, body)
        passes += when (pass) { Pass.Owner -> "owner"; Pass.Nobody -> "nobody"; is Pass.Guest -> pass.token }
        val (text, code) = answers.removeAt(0)
        status(code)
        // The app's HTTP helper fails this way on a body that is not a JSON object.
        return try { JSONObject(text) } catch (_: Exception) { throw MobileLoginFailure("unavailable") }
    }

    private fun refused(call: suspend () -> Any?): MobileRoomFailure =
        try { runBlocking { call() }; throw AssertionError("not refused") } catch (failure: MobileRoomFailure) { failure }

    @Test fun theOwnersRequests() = runBlocking {
        say("""{"id":"d1","link":"https://portal.example/stoa/j/a","linkOn":true}""", 201)
        assertEquals(Made("d1", "https://portal.example/stoa/j/a"), api.create(voiceAI = true))
        say(ENTRY)
        val entry = api.enter("d1")
        assertEquals(3 to Me(1201, "007a", 1_798_680_000_000), entry.epoch to entry.me)
        assertEquals(listOf(Person(1201, "Lee", isOwner = true), Person(1301, "Tom", isOwner = false, asks = true)), entry.people)
        assertEquals(1203L to 1201L, entry.voice to entry.hears)
        say("""{"epoch":3,"appId":"app","channel":"c3","voice":{"uid":1203,"hears":1301,"token":"007v","expiresAt":1798680000000}}""")
        assertEquals(Voice(3, "app", "c3", 1203, "007v", 1_798_680_000_000), api.voice("d1", 1301))
        say("""{"epoch":3,"appId":"app","channel":"c3","voice":{"uid":1203,"hears":null}}""")
        api.voiceLeft("d1")
        say("", 204)
        api.setAsks("d1", 1301, false)
        say("""{"link":"https://portal.example/stoa/j/b","linkOn":true}""")
        assertEquals("https://portal.example/stoa/j/b", api.setLink("d1", on = true))
        say("""{"link":null,"linkOn":false}""")
        assertNull(api.setLink("d1", on = false))
        say("""{"epoch":4,"link":"https://portal.example/stoa/j/c"}""")
        assertEquals("https://portal.example/stoa/j/c", api.takeOut("d1", 1301))
        say(ENTRY.replace(""""token":"007a","expiresAt":1798680000000""", """"x":1"""))
        assertNull("the old one is still good", api.beat("d1", "l1", 3).me.token)
        say("", 204)
        api.setCanvas("d1", on = true)
        say(ENTRY.dropLast(1) + ""","canvas":true,"live":{"channel":"k3","key":"AAEC","token":"007b","expiresAt":1,"keeper":null}}""")
        val shared = api.beat("d1", "l1", 3)
        assertEquals(true to Live("k3", "AAEC", "007b", keeper = null), shared.canvas to shared.live)
        assertEquals(false to null, entry.canvas to entry.live)
        say("", 204)
        api.end("d1")
        say("""{"room":{"id":"d1","voiceAI":false,"linkOn":true,"canvas":true,"createdAt":1,"people":3}}""")
        assertEquals(Open("d1", voiceAI = false, people = 3), api.open())
        say("""{"room":null}""")
        assertNull(api.open())
        say("", 204)
        api.leave("d1", "l1")

        val path = "/api/v1/stoa/discussions"
        assertEquals(listOf("POST ", "POST /d1/enter", "POST /d1/voice", "POST /d1/voice", "PUT /d1/people/1301", "PUT /d1/link", "PUT /d1/link", "DELETE /d1/people/1301", "POST /d1/beat",
            "PUT /d1/canvas", "POST /d1/beat", "POST /d1/end", "GET ", "GET ", "POST /d1/leave"), calls.map { "${it.first} ${it.second.removePrefix(path)}" })
        assertEquals(mapOf("voiceAI" to true), plain(calls[0].third))
        assertEquals(listOf("{}", """{"hears":1301}""", """{"hears":null}""", """{"asks":false}""", """{"on":true}""", """{"on":false}""", "null"),
            calls.subList(1, 8).map { it.third.toString() })
        assertEquals(mapOf("lease" to "l1", "epoch" to 3L), plain(calls[8].third))
        assertEquals("""{"on":true}""", calls[9].third.toString())
        assertEquals("""{"lease":"l1"}""", calls.last().third.toString())
        assertEquals(setOf("owner"), passes.toSet())
    }

    @Test fun aGuestsRequests() = runBlocking {
        say(ENTRY.dropLast(1) + ""","voiceAI":false,"guestToken":"g1"}""")
        val (guest, entry) = nobody.join("q8ZtV4mKx7bN2", "Mina")
        assertEquals(listOf("/api/v1/stoa/discussions/join", """{"name":"Mina","token":"q8ZtV4mKx7bN2"}"""),
            listOf(calls[0].second, calls[0].third!!.let { """{"name":"${it.get("name")}","token":"${it.get("token")}"}""" }))
        assertFalse(entry.voiceAI)
        say(ENTRY)
        assertTrue("without it, there is one", guest.beat("d1", "l1", 3).voiceAI)
        say("", 204)
        guest.setAsks("d1", 1201, true)
        assertEquals("without the lease", """{"asks":true}""", calls.last().third.toString())
        say("", 204)
        guest.leave("d1", "l1")
        assertEquals(listOf("nobody", "g1", "g1", "g1"), passes)
        for (status in listOf(401, 403)) {
            say("""{"code":"invalid_token"}""", status)
            assertEquals(Kind.OVER to "lost", refused { guest.beat("d1", "l1", 3) }.let { it.kind to it.code })
            say("{}", status)
            assertEquals(Kind.UNAVAILABLE, refused { nobody.join("q8ZtV4mKx7bN2", "Mina") }.kind)
        }
        say(ENTRY)
        assertEquals("without the guest's token", Kind.INVALID_RESPONSE, refused { nobody.join("q8ZtV4mKx7bN2", "Mina") }.kind)
    }

    @Test fun refusalsInPlainWords() {
        for ((answer, refusal, words) in listOf(
            Triple("""{"error":"A sentence.","code":"room_open","id":"d0"}""" to 409, Kind.REFUSED to "room_open", "You already have a discussion with other people. End it there, or try again in 5 minutes."),
            Triple("""{"error":"A sentence.","code":"daily_limit"}""" to 429, Kind.REFUSED to "daily_limit", "You’ve used today’s discussions with other people. Try again tomorrow."),
            Triple("""{"error":"A sentence.","code":"too_many_tries"}""" to 429, Kind.REFUSED to "too_many_tries", "Too many tries. Wait a minute, then try again."),
            Triple("""{"error":"A sentence.","code":"agora_unavailable"}""" to 503, Kind.REFUSED to "agora_unavailable", "Agora can’t be reached. Try again."),
            Triple("""{"error":"A sentence.","code":"unauthorized"}""" to 401, Kind.SIGN_IN_REQUIRED to "", "Sign in to Agora.Build again."),
            Triple("""{"error":"A sentence.","code":"insufficient_scope"}""" to 403, Kind.PERMISSION to "", "Sign in to Agora.Build again. Adding people needs one more permission."),
            Triple("""{"error":"A sentence.","code":"ended"}""" to 410, Kind.OVER to "ended", "The discussion ended."),
            Triple("""{"error":"A sentence.","code":"ended","reason":"owner_left"}""" to 410, Kind.OVER to "ended", "The discussion ended."),
            Triple("""{"error":"A sentence.","code":"ended","reason":"ended_by_owner"}""" to 410, Kind.OVER to "ended", "The discussion ended."),
            Triple("""{"error":"A sentence.","code":"ended","reason":"time_limit"}""" to 410, Kind.OVER to "time_limit", "The discussion ended after 60 minutes."),
            Triple("""{"error":"A sentence.","code":"taken_out"}""" to 410, Kind.OVER to "taken_out", "You were taken out of the discussion."),
            Triple("""{"error":"A sentence.","code":"lost"}""" to 410, Kind.OVER to "lost", "The connection to the discussion was lost."),
            Triple("{}" to 422, Kind.REFUSED to "not_there", "Agora.Build couldn’t do it. Try again."),
            Triple("""{"error":"A sentence.","code":"agora_unavailable"}""" to 422, Kind.REFUSED to "agora_unavailable", "Agora can’t be reached. Try again."),
            Triple("<html>" to 502, Kind.UNAVAILABLE to "", "Agora.Build can’t be reached. Try again."),
            Triple("""{"id":"d1"}""" to 200, Kind.INVALID_RESPONSE to "", "Agora.Build couldn’t do it. Try again."))) {
            say(answer.first, answer.second)
            val failure = refused { api.create(voiceAI = true) }
            assertEquals(refusal, failure.kind to failure.code)
            assertEquals(words, MobileRoomFailure.words(failure))
        }
        // One that is over already has ended.
        say("""{"error":"A sentence.","code":"ended"}""", 410)
        runBlocking { api.end("d1") }
        for ((error, words) in listOf(MobileLoginFailure("unavailable") to "Agora.Build can’t be reached. Try again.",
            MobileLoginFailure("sign_in_required") to "Sign in to Agora.Build again."))
            assertEquals(words, MobileRoomFailure.words(error))
    }

    @Test fun anEntryWithoutMeOrWithoutAUidIsRefused() {
        for (body in listOf(ENTRY.replace(""""me":{"uid":1201""", """"me":{"uid":1202"""), ENTRY.replace(""""voice":1203""", """"voice":0"""),
            ENTRY.replace("c3", ""))) {
            say(body)
            assertEquals(body, Kind.INVALID_RESPONSE, refused { api.enter("d1") }.kind)
        }
    }

    @Test fun aSessionWithoutAVoiceAI() = runBlocking {
        say(ENTRY.replace(""","voice":1203,"hears":1201""", ""))
        val entry = api.enter("d1")
        assertEquals(null to null, entry.voice to entry.hears)
    }

    @Test fun aRequestThatNeverArrivedIsNotAnAnswer() {
        val away = MobileRoomHTTP { _, _, _, _, _ -> throw MobileLoginFailure("unavailable") }
        assertThrows(MobileLoginFailure::class.java) { runBlocking { away.end("d1") } }
    }
}
