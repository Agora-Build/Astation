package build.agora.astation_mobile

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import net.openid.appauth.AuthorizationRequest
import net.openid.appauth.AuthorizationException
import net.openid.appauth.AuthorizationResponse
import net.openid.appauth.AuthorizationService
import net.openid.appauth.AuthorizationServiceConfiguration
import net.openid.appauth.ResponseTypeValues
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import uniffi.atem_client_ffi.AuthClaims
import uniffi.atem_client_ffi.canonicalJson
import uniffi.atem_client_ffi.signedObjectInfo
import java.net.HttpURLConnection
import java.net.URI
import java.net.URLEncoder
import java.io.ByteArrayOutputStream
import java.security.KeyStore
import java.security.SecureRandom
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal open class MobileLoginFailure(val code: String) : Exception(when (code) {
    "cancelled" -> "Account sign-in was cancelled."
    "cancelled_after_switch" -> "Your previous account was signed out. Sign in to continue."
    "switch_unconfirmed" -> "The account switch could not be confirmed. Sign in to continue."
    "sign_in_required" -> "Sign in to Agora.Build again."
    "changed" -> "The account session changed. Try again."
    "storage" -> "Unlock this device to access your saved sign-in."
    "busy" -> "Finish the current sign-in first."
    "station_unavailable" -> "Station could not verify this sign-in. Try again."
    "integration_changed" -> "The integration or device list changed. Reopen integrations."
    "host_work_not_verified" -> "Agent launch and messaging are not enabled on this Station yet."
    "invalid_target" -> "This account cannot access the selected Station. Check its registered address in Portal."
    "ownership_unavailable" -> "Station couldn’t record this account as your hosts’ owner. Try again later."
    "ownership_refused" -> "Station didn’t record this account as your hosts’ owner. Try again."
    "ownership_expired" -> "Station didn’t record this in time. Try again."
    "ownership_waiting" -> "Station hasn’t confirmed this yet. Astation checks again by itself."
    "ownership_other_owner" -> "One of your hosts still belongs to another Agora.Build account at this Station."
    "unavailable" -> "The account service is unavailable. Try again."
    else -> "The account service returned an invalid sign-in."
})

/** A Station's non-2xx reply. Still `unavailable` to callers that only read the code. */
internal class MobileStationRefusal(val status: Int, val reason: String) : MobileLoginFailure("unavailable")

/** Runs [restore] again every few seconds until the account service answers: the saved sign-in may still hold. False when it isn't [wanted] any more. */
internal suspend fun onceReached(wanted: () -> Boolean, free: () -> Boolean, restore: suspend () -> Unit, pause: Long = 3_000): Boolean {
    while (true) {
        delay(pause)
        if (!wanted()) return false
        if (!free()) continue
        try { restore(); return true } catch (error: MobileLoginFailure) { if (error.code != "unavailable") throw error }
    }
}

internal data class MobileOAuthConfig(val development: Boolean, val station: String = builtInStation(development)) {
    companion object {
        fun builtInStation(development: Boolean) =
            if (development) "https://station-dev.agora.build" else "https://station.agora.build"

        fun validOrigin(value: String): Boolean {
            if (value.length > 2048) return false
            val uri = runCatching { URI(value) }.getOrNull() ?: return false
            val host = uri.host ?: return false
            if (uri.scheme != "https" || !host.contains('.') || host != host.lowercase(java.util.Locale.ROOT) ||
                host.endsWith('.') || host.contains(':') || host.all { it.isDigit() || it == '.' }) return false
            val port = uri.port
            if (port != -1 && (port !in 1..65535 || port == 443)) return false
            return value == "https://" + host + if (port == -1) "" else ":$port"
        }

        /** The Portal's part of the one sign-in: its integrations, Agora projects and certificates as the Mac reads them, and the rooms
         * of a discussion. */
        const val PORTAL_SCOPES = "integrations:read integrations:approve agora:projects agora:certificates stoa:rooms"
    }

    val issuer = if (development) "https://auth.dev.agora.build" else "https://auth.agora.build"
    val portal = if (development) "https://dev.agora.build" else "https://agora.build"
    init { require(validOrigin(station) && portal != station) }
    val clientId = "astation-android"
    val redirect = "build.agora.astation.android:/oauth/callback"

    fun authorizationRequest(endpoints: AuthorizationServiceConfiguration, selectAccount: Boolean = false): AuthorizationRequest {
        // AppAuth's additional parameters are a map. Preserve the first RFC 8707
        // resource on the discovery URL so the selected Station can be the second.
        val endpoint = AuthorizationServiceConfiguration(
            endpoints.authorizationEndpoint.buildUpon().appendQueryParameter("resource", portal).build(),
            endpoints.tokenEndpoint)
        return AuthorizationRequest.Builder(endpoint, clientId, ResponseTypeValues.CODE, Uri.parse(redirect))
            .setScope("openid profile offline_access $PORTAL_SCOPES astation.remote")
            // OIDC requires explicit consent before issuing an offline refresh token.
            .setPrompt(if (selectAccount) "select_account consent" else "consent")
            .setState(random()).setNonce(random()).setCodeVerifier(random())
            .setAdditionalParameters(mapOf("resource" to station)).build()
    }

    private fun random(): String = Base64.encodeToString(ByteArray(32).also { SecureRandom().nextBytes(it) },
        Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)

    fun selectionCode(callback: Uri?, state: String?): String {
        if (callback == null || state == null || callback.toString().length > 8192 ||
            callback.toString().substringBefore('?') != redirect || callback.fragment != null ||
            callback.getQueryParameters("state") != listOf(state) ||
            (callback.getQueryParameters("iss").let { it.isNotEmpty() && it != listOf(issuer) }))
            throw MobileLoginFailure("switch_unconfirmed")
        val codes = callback.getQueryParameters("code")
        val errors = callback.getQueryParameters("error")
        if (errors.isEmpty()) return codes.singleOrNull()?.takeIf { it.length in 1..4096 }
            ?: throw MobileLoginFailure("switch_unconfirmed")
        if (errors != listOf("access_denied") || codes.isNotEmpty()) throw MobileLoginFailure("switch_unconfirmed")
        val descriptions = callback.getQueryParameters("error_description")
        throw MobileLoginFailure(when (descriptions) {
            emptyList<String>(), listOf("End-User aborted interaction") -> "cancelled"
            listOf("The account was switched, then this sign-in was cancelled.") -> "cancelled_after_switch"
            else -> "switch_unconfirmed"
        })
    }
}

/** The connection never opened, so the request carrying a one-use credential never reached the server. */
internal class MobileRequestNotSent : Exception()

/** The credential travels in the form body, written only after connect(), so a failed connect sent nothing. */
internal fun connectBeforeSpending(connection: HttpURLConnection) {
    try { connection.connect() } catch (_: java.io.IOException) { throw MobileRequestNotSent() }
}

/** The account's name and picture as the sign-in's ID token gives them, which the saved sign-in keeps. */
internal data class MobileAccountProfile(val name: String?, val picture: String?) {
    companion object {
        fun read(claims: JSONObject): MobileAccountProfile? {
            val name = (claims.opt("name") as? String)?.trim()?.takeIf { it.length in 1..200 }
            val picture = (claims.opt("picture") as? String)?.takeIf { link ->
                link.length <= 2048 && runCatching { URI(link) }.getOrNull()
                    ?.let { it.scheme == "https" && !it.host.isNullOrEmpty() } == true
            }
            return if (name == null && picture == null) null else MobileAccountProfile(name, picture)
        }
    }
}

private data class MobileLoginSession(
    val subject: String, val refresh: String, val authTime: Long,
    val access: String = "", val expires: Long = 0,
    val portalAccess: String = "", val portalExpires: Long = 0,
    val profile: MobileAccountProfile? = null,
)

/** Refresh credentials are device-bound and encrypted; no token is passed to Flutter. */
private class MobileTokenStorage(context: Context, private val config: MobileOAuthConfig) {
    private val preferences = context.getSharedPreferences("mobile.oidc.v1", Context.MODE_PRIVATE)
    private val slot = (if (config.development) "development" else "production").let { environment ->
        if (config.station == MobileOAuthConfig.builtInStation(config.development)) environment else environment + "|" + config.station
    }
    private fun key(): SecretKey {
        val alias = "build.agora.astation.mobile.oidc.v1"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM).setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setRandomizedEncryptionRequired(true).build())
        }.generateKey()
    }
    fun read(): Pair<MobileLoginSession, Boolean>? {
        val encrypted = preferences.getString(slot, null) ?: return null
        try {
            val data = Base64.decode(encrypted, Base64.NO_WRAP)
            require(data.size > 28)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, data.copyOfRange(0, 12)))
            cipher.updateAAD((slot + "|" + config.issuer + "|" + config.station).toByteArray())
            val value = JSONObject(String(cipher.doFinal(data.copyOfRange(12, data.size)), Charsets.UTF_8))
            // Saved for other permissions: no sign-in here.
            if (value.opt("portal") != MobileOAuthConfig.PORTAL_SCOPES) return null
            return MobileLoginSession(value.getString("sub"), value.getString("refresh"), value.getLong("auth_time"),
                profile = MobileAccountProfile.read(value)) to value.getBoolean("pending")
        } catch (_: Exception) { throw MobileLoginFailure("storage") }
    }
    fun write(session: MobileLoginSession?, pending: Boolean = false) {
        try {
            val edit = preferences.edit()
            if (session == null) edit.remove(slot)
            else {
                val value = JSONObject().put("sub", session.subject).put("refresh", session.refresh)
                    .put("auth_time", session.authTime).put("pending", pending)
                    .put("portal", MobileOAuthConfig.PORTAL_SCOPES)
                    .put("name", session.profile?.name).put("picture", session.profile?.picture)
                val cipher = Cipher.getInstance("AES/GCM/NoPadding")
                cipher.init(Cipher.ENCRYPT_MODE, key())
                cipher.updateAAD((slot + "|" + config.issuer + "|" + config.station).toByteArray())
                val data = cipher.iv + cipher.doFinal(value.toString().toByteArray(Charsets.UTF_8))
                edit.putString(slot, Base64.encodeToString(data, Base64.NO_WRAP))
            }
            if (!edit.commit()) throw MobileLoginFailure("storage")
        } catch (_: Exception) { throw MobileLoginFailure("storage") }
    }
}

internal class MobileAccountAuth(private val context: Context, val config: MobileOAuthConfig) {
    private val service = AuthorizationService(context)
    private val storage = MobileTokenStorage(context, config)
    private val rotation = Mutex()
    private var generation = UUID.randomUUID()
    private var request: AuthorizationRequest? = null
    private var preparing = false
    var selectingAccount = false
        private set
    private var heldLogin: MobileLoginSession? = null
    val authorizing get() = preparing || request != null
    private var session: MobileLoginSession? = null
    private var uncertain = false
    private var accountConfirmed = false
    val subject: String? get() = session?.subject?.takeIf { accountConfirmed }
    val profile: MobileAccountProfile? get() = session?.profile
    private var keys: JSONObject? = null
    private var keysAt = 0L
    private var metadata: JSONObject? = null
    private var metadataAt = 0L

    private fun checked(epoch: UUID) { if (generation != epoch) throw MobileLoginFailure("changed") }
    private fun endpoint(value: String): String {
        val uri = URI(value)
        val issuer = URI(config.issuer)
        if (uri.scheme != "https" || uri.host != issuer.host || uri.port != issuer.port ||
            uri.userInfo != null || uri.fragment != null || uri.query != null) throw MobileLoginFailure("invalid_response")
        return value
    }
    private suspend fun http(url: String, fields: Map<String, String>? = null, token: String? = null,
        jsonBody: JSONObject? = null, method: String? = null, maximumBytes: Int = 65_536,
        backupEntry: String? = null, guest: String? = null, spending: Boolean = false, readTimeout: Int = 20_000,
        checkResponse: (Int) -> Unit = {}): Pair<Int, JSONObject> = withContext(Dispatchers.IO) {
        try {
            val connection = URI(url).toURL().openConnection() as HttpURLConnection
            try {
                connection.instanceFollowRedirects = false
                connection.connectTimeout = 10_000
                connection.readTimeout = readTimeout
                connection.useCaches = false
                token?.let { connection.setRequestProperty("Authorization", "Bearer $it") }
                backupEntry?.let { connection.setRequestProperty("X-Astation-Backup-Entry", it) }
                guest?.let { connection.setRequestProperty("X-Stoa-Guest", it) }
                method?.let { connection.requestMethod = it }
                if (jsonBody != null) {
                    connection.doOutput = true
                    connection.setRequestProperty("Content-Type", "application/json")
                    connection.outputStream.use { it.write(canonicalJson(jsonBody.toString()).toByteArray(Charsets.UTF_8)) }
                }
                if (fields != null) {
                    connection.requestMethod = "POST"
                    connection.doOutput = true
                    connection.setRequestProperty("Content-Type", "application/x-www-form-urlencoded")
                    val body = fields.entries.joinToString("&") { (key, value) ->
                        URLEncoder.encode(key, "UTF-8") + "=" + URLEncoder.encode(value, "UTF-8") }.toByteArray(Charsets.UTF_8)
                    // Streamed rather than buffered, so the HTTP stack can't replay it on another connection.
                    connection.setFixedLengthStreamingMode(body.size)
                    if (spending) connectBeforeSpending(connection)
                    connection.outputStream.use { it.write(body) }
                }
                val status = connection.responseCode
                checkResponse(status)
                val bytes = (if (status in 200..299) connection.inputStream else connection.errorStream)
                    ?.use { stream ->
                        val output = ByteArrayOutputStream()
                        val buffer = ByteArray(4096)
                        while (true) {
                            val count = stream.read(buffer)
                            if (count < 0) break
                            if (output.size() + count > maximumBytes) throw MobileLoginFailure("invalid_response")
                            output.write(buffer, 0, count)
                        }
                        output.toByteArray()
                    } ?: throw MobileLoginFailure("unavailable")
                status to JSONObject(canonicalJson(MobileTokenValidator.utf8(bytes)))
            } finally { connection.disconnect() }
        } catch (e: MobileLoginFailure) { throw e }
        catch (e: MobileRequestNotSent) { throw e }
        catch (_: Exception) { throw MobileLoginFailure("unavailable") }
    }
    private suspend fun discovery(maximumAgeMillis: Long = 60_000): JSONObject {
        val now = System.currentTimeMillis()
        metadata?.let { if (now - metadataAt in 0 until maximumAgeMillis) return it }
        val (status, value) = http(config.issuer + "/.well-known/openid-configuration")
        if (status != 200 || value.optString("issuer") != config.issuer) throw MobileLoginFailure("unavailable")
        for (field in listOf("authorization_endpoint", "token_endpoint", "jwks_uri")) endpoint(value.getString(field))
        metadata = value; metadataAt = now
        return value
    }
    /** One sign-in for the Station and the Portal. */
    suspend fun signInIntent(selectAccount: Boolean = false): Intent {
        if (authorizing) throw MobileLoginFailure("busy")
        preparing = true
        selectingAccount = selectAccount
        var epoch = generation
        try {
            // An in-flight rotation may already have consumed the previous refresh token.
            rotation.withLock {
                checked(epoch)
                epoch = UUID.randomUUID()
                generation = epoch
            }
            val metadata = discovery()
            checked(epoch)
            val endpoints = AuthorizationServiceConfiguration(Uri.parse(metadata.getString("authorization_endpoint")), Uri.parse(metadata.getString("token_endpoint")))
            val attempt = config.authorizationRequest(endpoints, selectAccount)
            val intent = service.getAuthorizationRequestIntent(attempt)
            if (selectAccount) rotation.withLock {
                checked(epoch)
                // Auth may revoke the old grant while the app is stopped in the browser.
                val saved = storage.read()
                val previous = session?.takeIf { accountConfirmed && !uncertain &&
                    saved?.second == false && saved.first.refresh == it.refresh && saved.first.subject == it.subject }
                storage.write(null)
                heldLogin = previous
            }
            request = attempt
            return intent
        } finally { if (generation == epoch) preparing = false }
    }
    suspend fun finishSignIn(data: Intent?) {
        val epoch = generation
        val attempt = request ?: throw MobileLoginFailure("changed")
        var cleanCancel = false
        try {
            val selectedCode = if (selectingAccount) {
                try { config.selectionCode(data?.data, attempt.state) }
                catch (error: MobileLoginFailure) { cleanCancel = error.code == "cancelled"; throw error }
            } else null
            val response = data?.let(AuthorizationResponse::fromIntent) ?: run {
                if (data?.let(AuthorizationException::fromIntent)?.error == "invalid_target") throw MobileLoginFailure("invalid_target")
                throw MobileLoginFailure("cancelled")
            }
            if (response.state != attempt.state || response.request.redirectUri.toString() != config.redirect ||
                response.request.clientId != config.clientId || response.authorizationCode.isNullOrEmpty() ||
                (selectedCode != null && response.authorizationCode != selectedCode)) throw MobileLoginFailure("invalid_response")
            val value = token(mapOf("grant_type" to "authorization_code", "code" to response.authorizationCode!!,
                "redirect_uri" to config.redirect, "code_verifier" to (attempt.codeVerifier ?: throw MobileLoginFailure("invalid_response"))), portal = true)
            val id = verified(value.getString("id_token"), id = true)
            if (id.optString("nonce") != attempt.nonce) throw MobileLoginFailure("invalid_response")
            val first = loginSession(value, id.getString("sub"), portal = true).copy(profile = MobileAccountProfile.read(id))
            if (MobileTokenValidator.integer(id, "auth_time") != first.authTime) throw MobileLoginFailure("invalid_response")
            checked(epoch)
            val fields = mapOf("grant_type" to "refresh_token", "refresh_token" to first.refresh)
            val second = try { token(fields) } catch (failure: MobileLoginFailure) {
                if (failure.code != "invalid_target") throw failure
                checked(epoch)
                token(fields)
            }
            val next = rotated(second, first, portal = false).copy(portalAccess = first.access, portalExpires = first.expires)
            checked(epoch)
            storage.write(next)
            session = next; uncertain = false; accountConfirmed = true
        } catch (error: Exception) {
            if (selectingAccount && generation == epoch) {
                finishSelectionFailure(cleanCancel)
                if (!cleanCancel && (error as? MobileLoginFailure)?.code != "cancelled_after_switch")
                    throw MobileLoginFailure("switch_unconfirmed")
            }
            throw error
        } finally { if (generation == epoch) { request = null; selectingAccount = false; heldLogin = null } }
    }
    private fun finishSelectionFailure(restore: Boolean) {
        val previous = heldLogin?.takeIf { restore }
        session = null
        accountConfirmed = false
        if (previous != null) {
            storage.write(previous)
            session = previous
            accountConfirmed = true
            uncertain = false
        }
    }
    fun cancelSignIn() {
        try {
            // The intent was never launched. A prepared switch can safely return its grant.
            if (selectingAccount && request != null) finishSelectionFailure(true)
        } finally {
            request = null; preparing = false; selectingAccount = false; heldLogin = null
        }
    }
    fun signOut() {
        selectingAccount = false; heldLogin = null
        generation = UUID.randomUUID(); request = null; preparing = false; session = null; accountConfirmed = false; uncertain = true
        storage.write(null)
        uncertain = false
    }
    fun dispose() {
        generation = UUID.randomUUID(); request = null; preparing = false; selectingAccount = false
        heldLogin = null; session = null; accountConfirmed = false; service.dispose()
    }

    suspend fun restore() {
        val epoch = generation
        val record = storage.read() ?: return
        if (record.second) throw MobileLoginFailure("sign_in_required")
        accountConfirmed = false
        session = record.first
        try { accessToken(); checked(epoch) }
        catch (e: Exception) { if (epoch == generation) session = null; throw e }
    }
    suspend fun refresh() { accessToken() }

    suspend fun stationOwnership(owner: String, current: () -> Boolean): MobileStationOwnership {
        val epoch = generation
        if (subject != owner || !current()) throw MobileLoginFailure("changed")
        val token = accessToken()
        val login = session ?: throw MobileLoginFailure("sign_in_required")
        fun check() {
            checked(epoch)
            val seconds = System.currentTimeMillis() / 1000
            if (!current() || subject != owner || session?.authTime != login.authTime || login.access != token ||
                login.authTime !in 0..seconds || login.expires <= seconds) throw MobileLoginFailure("changed")
        }
        check()
        return MobileStationOwnership(config.station, AuthClaims(config.issuer, owner, login.authTime.toULong()),
            { System.currentTimeMillis().toULong() }, ::check) { path, body ->
            http(config.station + path, token = token, jsonBody = body, method = "POST", maximumBytes = 4096)
        }
    }

    suspend fun memberRelay(owner: String, genesis: String, host: String): MobileMemberRelay {
        val epoch = generation
        require(subject == owner)
        val token = accessToken()
        checked(epoch)
        require(subject == owner)
        return MobileMemberRelay(config.station, genesis, host, token)
    }

    /** A Station access token for [owner]'s custodian routes. */
    suspend fun custodyToken(owner: String): String {
        val epoch = generation
        require(subject == owner)
        val token = accessToken()
        checked(epoch)
        require(subject == owner)
        return token
    }

    suspend fun registerManager(identity: MobileDeviceIdentity, owner: String, label: String, current: () -> Boolean,
        room: MobileStationRoom? = null, requireInitialEncryptionOff: Boolean = false,
        devices: (Map<String, MobileStationDevice>) -> Unit = {}): String {
        val epoch = generation
        fun active() = generation == epoch && subject == owner && current()
        if (!active()) throw MobileLoginFailure("changed")
        val token: suspend () -> String = {
            accessToken().also { if (!active()) throw MobileLoginFailure("changed") }
        }
        return if (room != null) MobileManagerStation.authenticate(room, identity, label, ::active, token, devices = devices)
        else MobileManagerStation.register(config.station, identity, label, ::active, token, requireInitialEncryptionOff)
    }

    suspend fun managerEntries(owner: String, genesis: String, after: ULong, entry: String? = null): JSONObject {
        val epoch = generation
        require(MobileDeviceEnrollment.hash(genesis))
        require(entry == null || (after == 0uL && signedObjectInfo(entry).entryHash == genesis))
        if (subject != owner) throw MobileLoginFailure("changed")
        val token = accessToken()
        checked(epoch)
        if (subject != owner) throw MobileLoginFailure("changed")
        val path = config.station + "/api/remote/v1/logs/$genesis/entries"
        val (status, reply) = if (entry == null) http("$path?after=$after", token = token, maximumBytes = 262_144)
        else http(path, token = token, method = "POST", jsonBody = JSONObject().put("entry", JSONObject(entry))
            .put("expected", JSONObject().put("seq", 0).put("hash", "0".repeat(64))))
        checked(epoch)
        if (status !in 200..299) throw MobileEnrollmentTransportFailure.entries(status, reply.optJSONObject("error")?.optString("code"))
        return reply
    }

    suspend fun appendManagerEntry(owner: String, genesis: String, request: uniffi.atem_client_ffi.AppendRequest): JSONObject? {
        val epoch = generation
        require(subject == owner && MobileDeviceEnrollment.hash(genesis))
        val token = accessToken()
        checked(epoch)
        require(subject == owner)
        val expected = JSONObject().put("seq", request.expected.seq.toLong()).put("hash", request.expected.hash)
        val (status, reply) = http(config.station + "/api/remote/v1/logs/$genesis/entries", token = token,
            method = "POST", jsonBody = JSONObject().put("expected", expected).put("entry", JSONObject(request.entryJson)),
            maximumBytes = 262_144)
        checked(epoch)
        if (status == 409) return reply
        if (status !in 200..299 || canonicalJson(reply.getJSONObject("entry").toString()) != request.entryJson)
            throw MobileEnrollmentTransportFailure("unavailable")
        return null
    }

    suspend fun recoveryHostAccept(owner: String, genesis: String, host: String, init: String): String? {
        val epoch = generation
        require(subject == owner && MobileDeviceEnrollment.hash(genesis) && MobileDeviceEnrollment.id(host) &&
            host != "." && host != ".." && init.toByteArray(Charsets.UTF_8).size <= 65_536)
        val token = accessToken()
        checked(epoch)
        require(subject == owner)
        val (status, body) = http(config.station + "/api/remote/v1/logs/$genesis/probes/" + android.net.Uri.encode(host),
            token = token, method = "POST", jsonBody = JSONObject(init), maximumBytes = 65_536)
        checked(epoch)
        if (status == 200) return canonicalJson(body.toString())
        if (status == 503 || status == 429) return null
        throw MobileEnrollmentTransportFailure("recovery_probe_refused")
    }

    suspend fun accountBackup(owner: String, genesis: String, version: ULong, upload: String? = null,
        signedEntry: String? = null): Pair<Int, JSONObject> {
        val epoch = generation
        require(subject == owner && MobileDeviceEnrollment.hash(genesis) && version in 1uL..9_007_199_254_740_991uL &&
            ((upload == null) == (signedEntry == null)))
        val intent = signedEntry?.let { MobileDeviceEnrollment.text(it.toByteArray(Charsets.UTF_8)) }
        require(intent == null || intent.length <= 16_384)
        val access = accessToken()
        checked(epoch)
        require(subject == owner)
        val reply = http(config.station + "/api/remote/v1/logs/$genesis/backups/$version", token = access,
            method = if (upload == null) "GET" else "PUT", jsonBody = upload?.let(::JSONObject),
            maximumBytes = 262_144, backupEntry = intent)
        checked(epoch)
        if (reply.first != 200 && !(upload != null && reply.first == 409)) throw MobileEnrollmentTransportFailure("unavailable")
        return reply
    }

    suspend fun verifierRequest(owner: String, genesis: String, endpoint: String, body: JSONObject?, current: () -> Boolean): JSONObject {
        require(MobileDeviceEnrollment.hash(genesis))
        val report = Regex("verifier-reports/[A-Za-z0-9_-]{43}").matches(endpoint)
        if (body == null) require(endpoint == "verifiers" || report)
        else require(endpoint in setOf("verifier-requests", "verifier-reports") || report)
        return stationJSON(owner, "/api/remote/v1/logs/$genesis/$endpoint", body, current) { status, reply ->
            if (status == 401) throw MobileLoginFailure("sign_in_required")
            if (status !in 200..299) throw MobileStationRefusal(status, reply.optJSONObject("error")?.optString("code").orEmpty())
        }
    }

    /** The atem_device_ids on [owner]'s list [genesis] that a channel opened now would reach, and those with a second
     * copy. Any other reply throws. */
    suspend fun hostPresence(owner: String, genesis: String, current: () -> Boolean): MobileHostPresence.Answer {
        require(MobileDeviceEnrollment.hash(genesis))
        val reply = stationJSON(owner, "/api/remote/v1/hosts/presence?genesis=$genesis", null, current) { status, _ ->
            if (status != 200) throw MobileLoginFailure("unavailable")
        }
        return MobileHostPresence.parse(reply)
    }

    /** "Reply with AI" and "Explain with AI": what the Station's AI writes about the chat message in [ask], the one [owner] tapped. */
    suspend fun askAI(owner: String, ask: JSONObject, current: () -> Boolean): String =
        MobileMessageAI.read(stationJSON(owner, "/api/remote/v1/message-ai", ask, current, readTimeout = 30_000,
            checkStatus = MobileMessageAI::check))

    /** What it says about a task [owner] is about to send, or to repeat every [everyHours]. */
    suspend fun checkTask(owner: String, task: String, language: String, everyHours: Int?, current: () -> Boolean): Map<String, Any> =
        MobileMessageAI.checkTask(task, language, everyHours) { ask, timeout ->
            stationJSON(owner, "/api/remote/v1/message-ai", ask, current, readTimeout = timeout, checkStatus = MobileMessageAI::check)
        }

    /** Whether the Station has the voice AI of a real-time discussion. */
    suspend fun offersTalk(owner: String, current: () -> Boolean): Boolean {
        val reply = stationJSON(owner, "/api/remote/v1/capabilities", null, current) { status, _ ->
            if (status !in 200..299) throw MobileLoginFailure(if (status == 401) "sign_in_required" else "unavailable")
        }
        return MobileTalkSocket.offered(reply)
    }

    suspend fun talkLine(owner: String, listener: WebSocketListener): WebSocket {
        val epoch = generation
        fun check() { checked(epoch); if (subject != owner) throw MobileLoginFailure("changed") }
        check()
        val token = accessToken()
        check()
        return MobileTalkSocket.open(config.station, token, listener)
    }

    suspend fun requireHostMessagingEnrollment(owner: String, current: () -> Boolean) {
        val reply = stationJSON(owner, "/api/remote/v1/capabilities", null, current)
        if (reply.opt("api") != "atem-remote" || reply.opt("host_messaging_enrollment") != true)
            throw MobileDeviceIdentityFailure("enrollment_unavailable")
    }

    private suspend fun stationJSON(owner: String, path: String, body: JSONObject?, current: () -> Boolean,
        maximumBytes: Int = 262_144, readTimeout: Int = 20_000, checkStatus: (Int, JSONObject) -> Unit = { code, _ ->
            if (code !in 200..299) throw MobileLoginFailure("unavailable")
        }): JSONObject {
        val epoch = generation
        fun checkContext() {
            checked(epoch)
            if (!current() || subject != owner) throw MobileDeviceIdentityFailure("context_changed")
        }
        checkContext()
        val access = accessToken()
        checkContext()
        val (code, reply) = http(config.station + path, token = access,
            method = if (body == null) "GET" else "POST", jsonBody = body, maximumBytes = maximumBytes, readTimeout = readTimeout)
        checkContext()
        checkStatus(code, reply)
        return reply
    }

    fun enrollmentTransport(owner: String, current: () -> Boolean): MobileDeviceEnrollmentHTTP = MobileDeviceEnrollmentHTTP(config.station) { method, path, body ->
        val epoch = generation
        require(current() && subject == owner)
        require(Regex("/api/remote/v1/logs/[0-9a-f]{64}/device-enrollments/[A-Za-z0-9_-]{43}").matches(path))
        val token = accessToken()
        checked(epoch)
        require(current() && subject == owner)
        val response = http(config.station + path, token = token, jsonBody = body, method = method)
        checked(epoch)
        require(current() && subject == owner)
        response
    }
    fun managerRequests(owner: String, current: () -> Boolean) = MobileManagerRequestStation(config.station) { method, path, body ->
        val epoch = generation
        require(current() && subject == owner)
        require(Regex("/api/remote/v1/logs/[0-9a-f]{64}/manager-requests(/[A-Za-z0-9_-]{43}(/seen)?)?").matches(path))
        val token = accessToken()
        checked(epoch)
        require(current() && subject == owner)
        val response = http(config.station + path, token = token, jsonBody = body, method = method, maximumBytes = 131_072)
        checked(epoch)
        require(current() && subject == owner)
        response
    }

    fun managerHandoffs(owner: String, current: () -> Boolean) = MobileManagerHandoffStation { method, path, body ->
        val epoch = generation
        require(current() && subject == owner)
        require(Regex("/api/remote/v1/logs/[0-9a-f]{64}/manager-handoffs/[A-Za-z0-9._:-]{1,128}").matches(path))
        val token = accessToken()
        checked(epoch)
        require(current() && subject == owner)
        val response = http(config.station + path, token = token, jsonBody = body, method = method,
            maximumBytes = MobileManagerHandoff.MAXIMUM_BYTES)
        checked(epoch)
        require(current() && subject == owner)
        response
    }

    fun managerOffers(owner: String, current: () -> Boolean) = MobileManagerOfferStation(config.station) { method, path, body ->
        val epoch = generation
        require(current() && subject == owner)
        require(Regex("/api/remote/v1/logs/[0-9a-f]{64}/manager-offers(/[A-Za-z0-9_-]{43})?").matches(path))
        val token = accessToken()
        checked(epoch)
        require(current() && subject == owner)
        val response = http(config.station + path, token = token, jsonBody = body, method = method, maximumBytes = 131_072)
        checked(epoch)
        require(current() && subject == owner)
        response
    }

    suspend fun ownedIntegrations(owner: String, current: () -> Boolean, station: String = config.station) =
        MobilePortalIntegrations.owned(integrationList(owner, current), station)

    suspend fun integrationOverview(owner: String, current: () -> Boolean) =
        MobilePortalIntegrations.overview(integrationList(owner, current), config.station, includeOtherStations = true)

    private suspend fun integrationList(owner: String, current: () -> Boolean): JSONObject {
        val epoch = generation
        fun check() {
            checked(epoch)
            if (!current() || subject != owner) throw MobileLoginFailure("changed")
        }
        check()
        val access = accessToken(portal = true)
        check()
        val (_, reply) = http(config.portal + "/api/v1/integrations", token = access, maximumBytes = 262_144) { status ->
            when (status) {
                200 -> Unit
                401 -> throw MobileLoginFailure("sign_in_required")
                408, 429, in 500..599 -> throw MobileLoginFailure("unavailable")
                else -> throw MobileLoginFailure("integration_changed")
            }
        }
        check()
        return reply
    }

    /** Agora Console through the Portal for [owner], read with this sign-in's Portal grant. */
    fun agoraPortal(owner: String, current: () -> Boolean) = MobileAgoraPortal { path, body, status ->
        portalJSON(owner, current, if (body == null) "GET" else "POST", path, body, status)
    }

    /** The Portal's rooms, for a discussion with other people. */
    fun talkRooms(owner: String, voice: MobileRoomVoice, current: () -> Boolean) =
        MobileTalk.Rooms(voice, sessions(owner, current))

    /** The same for the account's sessions. */
    fun sessions(owner: String, current: () -> Boolean) =
        MobileRoomHTTP { method, path, body, _, status -> portalJSON(owner, current, method, path, body, status) }

    /** For somebody else's sessions, without an account. */
    fun guestSessions() = MobileRoomHTTP(MobileRoomHTTP.Pass.Nobody) { method, path, body, pass, status ->
        http(config.portal + path, guest = (pass as? MobileRoomHTTP.Pass.Guest)?.token, jsonBody = body, method = method, checkResponse = status).second
    }

    private suspend fun portalJSON(owner: String, current: () -> Boolean, method: String, path: String, body: JSONObject?,
        status: (Int) -> Unit): JSONObject {
        val epoch = generation
        fun check() {
            checked(epoch)
            if (!current() || subject != owner) throw MobileLoginFailure("changed")
        }
        check()
        val access = accessToken(portal = true)
        check()
        val reply = http(config.portal + path, token = access, jsonBody = body, method = method, checkResponse = status).second
        check()
        return reply
    }

    suspend fun provisionIntegration(owner: String, choice: MobileServiceAccess, body: JSONObject,
        current: () -> Boolean): JSONObject =
        stationJSON(owner, "/agora-build/v1/integrations/" + choice.integration + "/provision", body, current, 65_536) { code, reply ->
            if (code != 200) throw MobileLoginFailure(when {
                code == 503 && reply.optJSONObject("error")?.opt("code") == "host_work_not_verified" -> "host_work_not_verified"
                code == 401 -> "sign_in_required"
                code in listOf(403, 404, 409) -> "integration_changed"
                else -> "unavailable"
            })
        }

    suspend fun acknowledgeIntegration(approval: MobileIntegrationApproval, current: () -> Boolean) {
        val epoch = generation
        fun check() {
            checked(epoch)
            require(current() && subject == approval.owner && config.station == approval.station && config.issuer == approval.issuer)
        }
        check()
        val token = accessToken(portal = true)
        check()
        val (code, value) = http(config.portal + "/api/v1/integrations/" + approval.choice.integration + "/approval",
            token = token, jsonBody = JSONObject().put("r9Svc", approval.fingerprint), method = "POST")
        check()
        if (code != 200) throw MobileLoginFailure(if (code in listOf(403, 404, 409)) "integration_changed" else "unavailable")
        val row = MobilePortalIntegrations.owned(JSONObject().put("stale", false)
            .put("integrations", org.json.JSONArray().put(value)), config.station).single()
        require(row["id"] == approval.choice.integration && row["r9Svc"] == approval.fingerprint &&
            row["state"] == "provisioning" && MobilePortalIntegrations.expiryMillis(row.getValue("expiresAt") as String) > System.currentTimeMillis())
    }

    /** A spending request posts to the endpoint prepared before the spend, so nothing between them needs the network. */
    private suspend fun token(fields: Map<String, String>, portal: Boolean = false, spendingAt: String? = null): JSONObject {
        val (status, value) = http(spendingAt ?: endpoint(discovery().getString("token_endpoint")),
            fields + mapOf("client_id" to config.clientId, "resource" to if (portal) config.portal else config.station),
            spending = spendingAt != null)
        if (status != 200) throw MobileLoginFailure(when {
            status >= 500 -> "unavailable"
            status == 400 && value.optString("error") == "invalid_target" -> "invalid_target"
            value.optString("error") == "invalid_grant" -> "sign_in_required"
            else -> "invalid_response"
        })
        return value
    }
    private suspend fun accessToken(force: Boolean = false, portal: Boolean = false): String {
        val epoch = generation
        val seen = if (portal) session?.portalAccess else session?.access
        return rotation.withLock {
            checked(epoch)
            if (uncertain || request != null || preparing) throw MobileLoginFailure("sign_in_required")
            val current = session ?: throw MobileLoginFailure("sign_in_required")
            val cached = if (portal) current.portalAccess else current.access
            val expires = if (portal) current.portalExpires else current.expires
            if (cached.isNotEmpty() && expires > System.currentTimeMillis() / 1000 + 60 && (!force || seen != cached)) return@withLock cached
            // Checking the reply must not need the network once the token is spent, however long the request takes.
            val prepared = prepareToSpend()
            checked(epoch)
            // Persist before sending a one-use refresh token; never replay after a lost reply.
            uncertain = true
            storage.write(current, pending = true)
            try {
                val result = token(mapOf("grant_type" to "refresh_token", "refresh_token" to current.refresh), portal,
                    spendingAt = prepared.tokenEndpoint)
                val next = rotated(result, current, portal, prepared.keys)
                checked(epoch)
                val saved = if (portal) current.copy(refresh = next.refresh, portalAccess = next.access, portalExpires = next.expires,
                        profile = next.profile)
                    else next.copy(portalAccess = current.portalAccess, portalExpires = current.portalExpires)
                storage.write(saved)
                session = saved; uncertain = false; accountConfirmed = true
                next.access
            } catch (_: MobileRequestNotSent) {
                if (generation == epoch) { storage.write(current); uncertain = false }
                throw MobileLoginFailure("unavailable")
            } catch (e: Exception) {
                if (generation == epoch) {
                    // Auth refuses the Portal before spending the credential. The Station remains authorized.
                    if (portal && (e as? MobileLoginFailure)?.code == "invalid_target") { storage.write(current); uncertain = false }
                    else session = null
                }
                throw e
            }
        }
    }
    private suspend fun rotated(result: JSONObject, previous: MobileLoginSession, portal: Boolean,
        prepared: JSONObject? = null): MobileLoginSession {
        var profile = previous.profile
        if (result.has("id_token")) {
            val id = verified(result.getString("id_token"), id = true, prepared = prepared)
            if (id.getString("sub") != previous.subject || MobileTokenValidator.integer(id, "auth_time") != previous.authTime)
                throw MobileLoginFailure("invalid_response")
            profile = MobileAccountProfile.read(id) ?: profile
        }
        val next = loginSession(result, previous.subject, portal, prepared).copy(profile = profile)
        if (next.refresh == previous.refresh || next.authTime != previous.authTime) throw MobileLoginFailure("invalid_response")
        return next
    }
    private suspend fun loginSession(result: JSONObject, subject: String, portal: Boolean = false,
        prepared: JSONObject? = null): MobileLoginSession {
        if (!result.getString("token_type").equals("Bearer", ignoreCase = true)) throw MobileLoginFailure("invalid_response")
        val refresh = result.getString("refresh_token")
        if (refresh.isEmpty() || refresh.length > 16384) throw MobileLoginFailure("invalid_response")
        val access = result.getString("access_token")
        val value = verified(access, portal = portal, prepared = prepared)
        if (value.getString("sub") != subject) throw MobileLoginFailure("invalid_response")
        return MobileLoginSession(subject, refresh, MobileTokenValidator.integer(value, "auth_time"), access, MobileTokenValidator.integer(value, "exp"))
    }
    private suspend fun verified(jwt: String, id: Boolean = false, portal: Boolean = false, prepared: JSONObject? = null): JSONObject {
        val now = System.currentTimeMillis()
        // The cache holds keys a rotation fetched for an earlier token of the same reply.
        val current = listOfNotNull(prepared, keys?.takeIf { now - keysAt in 0..59_999 })
            .firstOrNull { MobileTokenValidator.hasKey(jwt, it) } ?: loadKeys()
        return MobileTokenValidator.verify(jwt, current, config, id, now / 1000, portal) { canonicalJson(it) }
    }
    private suspend fun loadKeys(): JSONObject {
        val now = System.currentTimeMillis()
        val (status, value) = http(endpoint(discovery().getString("jwks_uri")))
        if (status != 200) throw MobileLoginFailure("unavailable")
        keys = value; keysAt = now
        return value
    }
    private class SpendPreparation(val tokenEndpoint: String, val keys: JSONObject)
    private suspend fun prepareToSpend(): SpendPreparation {
        val tokenEndpoint = endpoint(discovery(maximumAgeMillis = 30_000).getString("token_endpoint"))
        val signing = keys?.takeIf { System.currentTimeMillis() - keysAt in 0..29_999 } ?: loadKeys()
        return SpendPreparation(tokenEndpoint, signing)
    }
    suspend fun verifyLogin(): Map<String, Any> {
        val epoch = generation
        val before = session ?: throw MobileLoginFailure("sign_in_required")
        val access = accessToken(force = true)
        checked(epoch)
        val after = session ?: throw MobileLoginFailure("sign_in_required")
        if (before.refresh == after.refresh || before.authTime != after.authTime) throw MobileLoginFailure("invalid_response")
        val (status, body) = http(config.station + "/api/remote/v1/logs/" + "0".repeat(64) + "/entries?after=0", token = access)
        checked(epoch)
        if (status != 404 || body.optJSONObject("error")?.optString("code") != "recovery_record_not_found") throw MobileLoginFailure("station_unavailable")
        return mapOf("clientId" to config.clientId, "station" to config.station, "refreshRotated" to true,
            "authTimeUnchanged" to true, "stationTokenAccepted" to true, "memberChannelVerified" to false)
    }
}
