package build.agora.astation_mobile

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.ProjectInfo
import uniffi.atem_client_ffi.ProjectReposData
import uniffi.atem_client_ffi.fieldKid
import uniffi.atem_client_ffi.projectReposAccept
import uniffi.atem_client_ffi.projectReposBuild
import uniffi.atem_client_ffi.projectReposOpen
import uniffi.atem_client_ffi.projectReposRead
import uniffi.atem_client_ffi.projectReposSeal

/**
 * Why a repos document call failed: `unauthorized`, `invalid_response`, `unavailable`, `missing_key` (the copy is
 * sealed under an account key the caller doesn't hold: its [kid]) or `refused` (the Station's 4xx: its [status]).
 */
internal class MobileProjectReposFailure(val reason: String, val status: Int? = null, val kid: String? = null) :
    Exception("Project repos: $reason")

/**
 * A project's repos document on the Station (Atem's projects.md, section 3; relay-server/README.md, "Project repos
 * documents"): one copy per digest, sealed under the account key. The twin of native-remote's RemoteProjectReposHTTP.
 * The core builds, seals, opens and checks the document, and its refusals are thrown as they are; its functions are
 * parameters so a JVM test can stand in for them.
 */
internal class MobileProjectRepos(
    private val station: String,
    private val token: suspend () -> String,
    private val build: (String, List<String>) -> ProjectReposData = { project, labels -> projectReposBuild(project, labels) },
    private val seal: (String, ByteArray, ByteArray) -> String = { kid, key, document -> projectReposSeal(kid, key, document) },
    private val sealedKid: (String) -> String = { fieldKid(it) },
    private val open: (String, ByteArray, String, String) -> ByteArray =
        { kid, key, project, text -> projectReposOpen(kid, key, project, text) },
    private val accept: (ByteArray, String, String) -> ProjectReposData =
        { document, reposHash, project -> projectReposAccept(document, reposHash, project) },
    private val parse: (ByteArray) -> ProjectReposData = { projectReposRead(it) },
) {
    /**
     * Stores the document of [labels] (1 to 256 repos as Git spells them, any order) sealed under [key], and returns its
     * `repos_hash` for the `project_set` signed after it. The core refuses an empty list (a project with no repos has no
     * document), so nothing is sent for one. Only a manager's device stores a document. [sign] is the routine `auth_key`
     * signature of a rows request, [time] milliseconds since the Unix epoch.
     */
    suspend fun save(project: String, labels: List<String>, key: AccountKey, genesis: String, device: String, time: Long,
        sign: (ByteArray) -> ByteArray): String {
        val built = build(project, labels)
        put(built.document, built.reposHash, key, genesis, device, time, sign)
        return built.reposHash
    }

    /**
     * The repos of the document [reposHash] names, each as Git spells it by its key, opened with the one of [keys] the
     * copy names and accepted against the hash and the project; null when the Station keeps no copy of it.
     */
    suspend fun read(project: String, reposHash: String, keys: List<AccountKey>, genesis: String,
        device: String): Map<String, String>? = accepted(project, reposHash, keys, genesis, device)?.let { names(parse(it).labels) }

    /**
     * Before the `on` of a new account key: the same document stored again, sealed under [under]. Its bytes and so
     * its digest don't change, and no entry is signed. False when the Station keeps no copy of it.
     */
    suspend fun reseal(project: String, reposHash: String, keys: List<AccountKey>, under: AccountKey, genesis: String,
        device: String, time: Long, sign: (ByteArray) -> ByteArray): Boolean {
        val document = accepted(project, reposHash, keys, genesis, device) ?: return false
        put(document, reposHash, under, genesis, device, time, sign)
        return true
    }

    /** [reseal] of every one of [projects] that has a document; throws at the first one the Station doesn't hold or take. */
    suspend fun resealAll(projects: List<ProjectInfo>, keys: List<AccountKey>, under: AccountKey, genesis: String,
        device: String, time: () -> Long, sign: (ByteArray) -> ByteArray) {
        for (project in projects) {
            val reposHash = project.reposHash ?: continue
            if (!reseal(project.id, reposHash, keys, under, genesis, device, time(), sign)) throw MobileProjectReposFailure("refused", 404)
        }
    }

    /** The document's bytes, opened and accepted against the hash and the project; null for a `404`. */
    private suspend fun accepted(project: String, reposHash: String, keys: List<AccountKey>, genesis: String,
        device: String): ByteArray? {
        val bytes = try {
            call("GET", path(reposHash, genesis, device), null, emptyMap(), 200)
        } catch (refused: MobileProjectReposFailure) {
            if (refused.status == 404) return null else throw refused
        }
        val text: String
        val kid: String
        try {
            text = MobileTokenValidator.utf8(bytes)
            kid = sealedKid(text)
        } catch (_: Exception) { throw MobileProjectReposFailure("invalid_response") }
        val key = keys.firstOrNull { it.kid == kid } ?: throw MobileProjectReposFailure("missing_key", kid = kid)
        val document = open(kid, key.k, project, text)
        accept(document, reposHash, project)
        return document
    }

    private suspend fun put(document: ByteArray, reposHash: String, key: AccountKey, genesis: String, device: String,
        time: Long, sign: (ByteArray) -> ByteArray) {
        val sealed = seal(key.kid, key.k, document).toByteArray(Charsets.UTF_8)
        val path = path(reposHash, genesis, device)
        call("PUT", path, sealed, MobileRowsRequest.headers(device, genesis, "PUT", path, sealed, time, sign), 204)
    }

    /** The path with its query string, exactly as sent: the device signs it. */
    private fun path(reposHash: String, genesis: String, device: String): String {
        require(MobileDeviceEnrollment.hash(reposHash) && MobileDeviceEnrollment.hash(genesis) && MobileDeviceEnrollment.id(device))
        return "/api/project-repos/$reposHash?id=$device&genesis=$genesis"
    }

    private suspend fun call(method: String, path: String, body: ByteArray?, headers: Map<String, String>, expected: Int): ByteArray {
        val access = token()
        if (access.isEmpty() || !access.all { it.code in 0x21..0x7e }) throw MobileProjectReposFailure("unauthorized")
        val url = URI(station.trimEnd('/') + path).toURL()
        val (status, bytes) = try {
            withContext(Dispatchers.IO) {
                val connection = url.openConnection() as HttpURLConnection
                try {
                    connection.instanceFollowRedirects = false
                    connection.connectTimeout = 10_000
                    connection.readTimeout = 20_000
                    connection.useCaches = false
                    connection.requestMethod = method
                    connection.setRequestProperty("Authorization", "Bearer $access")
                    headers.forEach(connection::setRequestProperty)
                    if (body != null) {
                        connection.doOutput = true
                        connection.setRequestProperty("Content-Type", "text/plain; charset=utf-8")
                        connection.outputStream.use { it.write(body) }
                    }
                    val status = connection.responseCode
                    val bytes = (if (status in 200..299) connection.inputStream else connection.errorStream)?.use { stream ->
                        val output = ByteArrayOutputStream()
                        val buffer = ByteArray(4096)
                        while (true) {
                            val count = stream.read(buffer)
                            if (count < 0) break
                            if (output.size() + count > MAXIMUM_SEALED) throw MobileProjectReposFailure("invalid_response")
                            output.write(buffer, 0, count)
                        }
                        output.toByteArray()
                    } ?: ByteArray(0)
                    status to bytes
                } finally { connection.disconnect() }
            }
        } catch (_: IOException) { throw MobileProjectReposFailure("unavailable") }
        return when (status) {
            expected -> bytes
            401 -> throw MobileProjectReposFailure("unauthorized")
            in 400..499 -> throw MobileProjectReposFailure("refused", status)
            in 500..599 -> throw MobileProjectReposFailure("unavailable")
            else -> throw MobileProjectReposFailure("invalid_response")
        }
    }

    companion object {
        /** The Station's and the core's limit on the sealed text. */
        const val MAXIMUM_SEALED = 128 shl 10

        /** Repos as Git spells them, by key: the core makes one's key by putting its `A`-`Z` in lowercase. */
        fun names(labels: List<String>): Map<String, String> =
            labels.associateBy { label -> String(CharArray(label.length) { if (label[it] in 'A'..'Z') label[it] + 0x20 else label[it] }) }

        /**
         * The names of [one] and [other]. A repo the two spell differently has the one every device shows: the lesser, as
         * the core picks, since capitals come first.
         */
        fun merged(one: Map<String, String>, other: Map<String, String>): Map<String, String> =
            one + other.mapValues { (key, label) -> minOf(label, one[key] ?: label) }
    }
}
