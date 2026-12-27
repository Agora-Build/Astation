package build.agora.astation_mobile

import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MobileAgoraPortalTest {
    private val connections = "/api/v1/connections"
    private val projects = "/api/v1/connections/agora/projects"
    private val certificate = "/api/v1/connections/agora/certificate"
    private val replies = mutableMapOf(
        connections to (200 to """{"agora":{"ready":true,"connect":true,"connected":true,"name":"Agora Lab"}}"""),
        projects to (200 to """{"projects":[{"projectId":"p1","appId":"app1","name":"Voice Lab","status":"active"}]}"""),
        certificate to (200 to """{"projectId":"p1","appId":"app1","certificate":"test-certificate"}"""))
    private val calls = mutableListOf<Pair<String, String?>>()
    private val portal = MobileAgoraPortal { path, body, status ->
        calls += path to body?.toString()
        val (code, text) = replies.getValue(path)
        status(code)
        // The app's HTTP helper fails this way on a body that is not a JSON object.
        try { JSONObject(text) } catch (_: Exception) { throw MobileLoginFailure("unavailable") }
    }

    private fun refused(reason: String, call: suspend () -> Any?) {
        try { runBlocking { call() }; fail("accepted a reply that should read $reason") }
        catch (failure: MobileAgoraPortalFailure) { assertEquals(reason, failure.reason) }
    }

    @Test fun theThreeRoutesReadTheConnectionProjectsAndCertificate() = runBlocking {
        assertEquals(MobileAgoraPortal.Connection(true, true, true, "Agora Lab", null), portal.connection())
        val listed = portal.projects()
        assertEquals(listOf(MobileAgoraPortal.Project("p1", "app1", "Voice Lab", "active")), listed)
        assertEquals("test-certificate", portal.certificate(listed[0].projectId, listed[0].appId))
        assertEquals(listOf(connections to null, projects to null, certificate to """{"projectId":"p1"}"""), calls)

        replies[connections] = 200 to """{"agora":{"ready":true,"connect":true,"connected":false,"name":null,"reconnect":true}}"""
        assertEquals(MobileAgoraPortal.Connection(true, true, false, null, true), portal.connection())
        replies[certificate] = 200 to """{"projectId":"p1","appId":"app1","certificate":null}"""
        assertNull(portal.certificate("p1", "app1"))
        replies[certificate] = 200 to """{"projectId":"p1","appId":"app1"}"""
        assertNull(portal.certificate("p1", "app1"))
    }

    @Test fun aCertificateForAnotherProjectOrAppIsRefused() {
        for (reply in listOf("""{"projectId":"another","appId":"app1","certificate":"wrong"}""",
            """{"projectId":"p1","appId":"another","certificate":"wrong"}""",
            """{"projectId":"p1","certificate":"wrong"}""", """{"projectId":"p1","appId":"app1","certificate":7}""")) {
            replies[certificate] = 200 to reply
            refused(MobileAgoraPortalFailure.INVALID_RESPONSE) { portal.certificate("p1", "app1") }
        }
    }

    @Test fun statusesMapAsOnTheMac() {
        for ((status, body, reason) in listOf(
            Triple(401, """{"error":"invalid_token"}""", MobileAgoraPortalFailure.SIGN_IN_REQUIRED),
            Triple(401, "", MobileAgoraPortalFailure.SIGN_IN_REQUIRED),
            Triple(401, """{"reconnect":true}""", MobileAgoraPortalFailure.CONNECT_AGORA),
            Triple(401, """{"reconnect":1}""", MobileAgoraPortalFailure.SIGN_IN_REQUIRED),
            Triple(401, """{"reconnect":"true"}""", MobileAgoraPortalFailure.SIGN_IN_REQUIRED),
            Triple(401, """{"reconnect":false}""", MobileAgoraPortalFailure.SIGN_IN_REQUIRED),
            Triple(403, """{"reconnect":true}""", MobileAgoraPortalFailure.PERMISSION),
            Triple(403, "<html>", MobileAgoraPortalFailure.PERMISSION),
            Triple(503, "<html>", MobileAgoraPortalFailure.UNAVAILABLE),
            Triple(302, "{}", MobileAgoraPortalFailure.UNAVAILABLE),
            Triple(404, "{}", MobileAgoraPortalFailure.UNAVAILABLE),
            Triple(201, """{"agora":{"ready":true,"connect":true,"connected":true}}""", MobileAgoraPortalFailure.UNAVAILABLE),
        )) {
            for (path in listOf(connections, projects, certificate)) replies[path] = status to body
            refused(reason) { portal.connection() }
            refused(reason) { portal.projects() }
            refused(reason) { portal.certificate("p1", "app1") }
        }
    }

    @Test fun projectIdsMustBeUniqueAndNotEmpty() {
        fun row(project: String, app: String) = """{"projectId":"$project","appId":"$app","name":"n","status":"active"}"""
        for (rows in listOf(row("p1", "app1") + "," + row("p2", "app1"), row("p1", "app1") + "," + row("p1", "app2"),
            row("", "app1"), row("p1", ""), """{"projectId":"p1","appId":"app1","name":"n"}""",
            """{"projectId":1,"appId":"app1","name":"n","status":"active"}""", "\"p1\"")) {
            replies[projects] = 200 to """{"projects":[$rows]}"""
            refused(MobileAgoraPortalFailure.INVALID_RESPONSE) { portal.projects() }
        }
        replies[projects] = 200 to """{"projects":{}}"""
        refused(MobileAgoraPortalFailure.INVALID_RESPONSE) { portal.projects() }
        replies[projects] = 200 to """{"projects":[]}"""
        assertEquals(emptyList<MobileAgoraPortal.Project>(), runBlocking { portal.projects() })
    }

    @Test fun aConnectionWithMissingOrMistypedFieldsIsRefused() {
        for (reply in listOf("{}", """{"agora":null}""", """{"agora":{"ready":true,"connect":true}}""",
            """{"agora":{"ready":1,"connect":true,"connected":true}}""",
            """{"agora":{"ready":true,"connect":true,"connected":"yes"}}""",
            """{"agora":{"ready":true,"connect":true,"connected":true,"name":7}}""",
            """{"agora":{"ready":true,"connect":true,"connected":true,"reconnect":"no"}}""")) {
            replies[connections] = 200 to reply
            refused(MobileAgoraPortalFailure.INVALID_RESPONSE) { portal.connection() }
        }
    }

    @Test fun theTransportsOwnFailuresPassThrough() {
        fun passes(code: String, call: suspend () -> Any?) {
            try { runBlocking { call() }; fail("hid the transport's failure") }
            catch (failure: MobileLoginFailure) { assertEquals(code, failure.code) }
        }
        val signedOut = MobileAgoraPortal { _, _, _ -> throw MobileLoginFailure("sign_in_required") }
        passes("sign_in_required") { signedOut.connection() }
        passes("sign_in_required") { signedOut.projects() }
        passes("sign_in_required") { signedOut.certificate("p1", "app1") }
        assertTrue(calls.isEmpty())
        // An answer that could not be read is not a refusal, and a refusal does not hide an account change.
        replies[projects] = 200 to "<html>"
        passes("unavailable") { portal.projects() }
        val changed = MobileAgoraPortal { _, _, status -> status(401); throw MobileLoginFailure("changed") }
        passes("changed") { changed.connection() }
    }
}
