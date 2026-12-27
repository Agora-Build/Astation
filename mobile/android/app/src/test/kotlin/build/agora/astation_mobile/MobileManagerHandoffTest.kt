package build.agora.astation_mobile

import com.google.crypto.tink.subtle.X25519
import java.math.BigInteger
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.Signature
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import uniffi.atem_client_ffi.AccountKey
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.PublicKeyData

class MobileManagerHandoffTest {
    private fun hex(bytes: ByteArray) = bytes.joinToString("") { "%02x".format(it.toInt() and 255) }
    private fun sha256(bytes: ByteArray) = hex(MessageDigest.getInstance("SHA-256").digest(bytes))
    private val account = "account-test"
    private val genesis = "ab".repeat(32)
    private val station = "https://station.test"
    /** The kid of [key]'s default bytes: the first 4 bytes of their SHA-256, as every real kid is. */
    private val kid = MobileManagerHandoff.kid(ByteArray(32) { 7 })
    private val hashes = (1L..5L).associateWith { "%02x".format(it).repeat(32) }
    /** Judges a credential key set's scopes, which the shared core does on a device. */
    private val core = CredentialStandIn()

    private class Device(val id: String, val roles: List<String>, val status: MemberStatusKind = MemberStatusKind.ACTIVE) {
        val signing: KeyPair = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec("secp256r1")) }.generateKeyPair()
        val x25519: ByteArray = X25519.generatePrivateKey()
        val auth: ByteArray = (signing.public as ECPublicKey).w.let { byteArrayOf(4) + fixed(it.affineX) + fixed(it.affineY) }
        val enc: ByteArray = X25519.publicFromPrivate(x25519)

        fun info(roles: List<String> = this.roles, status: MemberStatusKind = this.status) = MemberInfo(id, "native", roles, status,
            null, PublicKeyData(KeyAlg.P256, auth), PublicKeyData(KeyAlg.X25519, enc), null, null, "{}")

        fun sign(input: ByteArray): ByteArray = MobileP256Signature.fromDER(Signature.getInstance("SHA256withECDSA").run {
            initSign(signing.private); update(input); sign()
        })

        fun shared(peer: ByteArray): ByteArray = X25519.computeSharedSecret(x25519, peer)

        fun self() = MobileManagerSelf(id, auth, enc)

        private companion object {
            fun fixed(value: BigInteger) = value.toByteArray().let {
                if (it.size > 32) it.copyOfRange(it.size - 32, it.size) else ByteArray(32 - it.size) + it
            }
        }
    }

    private val desk = Device("desk", listOf("control", "manage", "view"))
    private val phone = Device("phone", listOf("manage", "view"))
    private val tablet = Device("tablet", listOf("control", "manage", "view"))

    private fun list(vararg members: MemberInfo = arrayOf(desk.info(), phone.info(), tablet.info()), seq: Long = 3,
        kids: List<String>? = listOf(kid), frozen: Boolean = false, hashes: Map<Long, String> = this.hashes) =
        MobileHandoffList(MobileManagerList(account, genesis, hashes.getValue(seq), frozen, members.toList()), seq, kids) { hashes[it] }

    private fun key(kid: String = this.kid, byte: Int = 7) = AccountKey(kid, ByteArray(32) { byte.toByte() })

    private fun seal(list: MobileHandoffList = list(), signer: Device = desk, target: String = "tablet",
        keys: List<AccountKey> = listOf(key()), credentials: MobileCredentialKeySet? = null) =
        MobileManagerHandoff.seal(list, signer.id, target, keys, signer::sign, credentials = credentials, core = core)

    private fun open(handoff: MobileManagerHandoff, list: MobileHandoffList = list(), device: Device = tablet) = handoff.open(list,
        device.self(), { enc, ciphertext, info, aad -> MobileHpke.open(device.x25519, enc, ciphertext, info, aad) }, core = core)

    private fun reason(block: () -> Unit): String = try { block(); "none" } catch (failure: MobileManagerRequestFailure) { failure.reason }

    private fun kids(readiness: MobileManagerReadiness?) = (readiness as MobileManagerReadiness.Ready).keys.map { it.kid }

    /** Bytes computed independently from the design's field encoding. */
    @Test fun theHandoffSigningInputMatchesPinnedBytes() {
        val input = MobileManagerHandoff.signingInput(MobileManagerHandoff.Context(account, genesis, "desk", "tablet", 3, "cd".repeat(32)),
            MobileManagerCoding.text(ByteArray(32) { 0x11 }), MobileManagerCoding.text(ByteArray(48) { 0x22 }))
        assertEquals("dfeff57b6848a01d995dd700e7879cb0980a2048787d285bb52296e1eacc552d", sha256(input))
    }

    @Test fun theHandoffSignerSignsOnlyHandoffInputs() {
        val handoff = seal()
        assertTrue(MobileManagerHandoff.isSigningInput(MobileManagerHandoff.signingInput(handoff.context, handoff.enc, handoff.ciphertext)))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.prefix(MobileManagerHandoff.LABEL)))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.input(MobileManagerRequest.DECISION_LABEL, mapOf("a" to 1))))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.input(MobileManagerReports.SEEN_LABEL, mapOf("a" to 1))))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.prefix(MobileManagerHandoff.LABEL + "x") + ByteArray(8)))
        assertFalse(MobileManagerHandoff.isSigningInput(
            MobileManagerCoding.prefix(MobileManagerHandoff.LABEL) + ByteArray(MobileManagerHandoff.MAXIMUM_BYTES)))
    }

    @Test fun aSealedHandoffOpensForItsTargetWithExactlyItsKeys() {
        val handoff = seal(keys = listOf(key(), key("ffffffff", 9)))
        assertEquals(MobileManagerHandoff.Context(account, genesis, "desk", "tablet", 3, hashes.getValue(3)), handoff.context)
        assertEquals(handoff, MobileManagerHandoff.parse(JSONObject(handoff.text)))
        val authority = open(handoff)
        assertEquals(listOf(kid, "ffffffff"), authority.keys.map { it.kid })
        assertArrayEquals(ByteArray(32) { 9 }, authority.keys[1].k)
        val saved = MobileManagerAuthority.parse(authority.json())
        assertEquals(handoff, saved.handoff)
        assertEquals(listOf(kid), kids(saved.readiness(list(), tablet.self())))
        // A saved authority is exactly {handoff, keys, custody}.
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileManagerAuthority.parse(authority.json().put("state", JSONObject.NULL)) })
    }

    @Test fun onlyACurrentManagerSealsToAnotherCurrentManager() {
        val viewer = Device("viewer", listOf("view"))
        val members = arrayOf(desk.info(), tablet.info(), viewer.info())
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { seal(target = "desk") })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { seal(list(*members), signer = viewer) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { seal(list(*members), target = "viewer") })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { seal(list(desk.info(), tablet.info(status = MemberStatusKind.REMOVED))) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { seal(list(frozen = true)) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { seal(keys = listOf(key(), key())) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { seal(keys = listOf(AccountKey(kid, ByteArray(16)))) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { seal(keys = (0 until 33).map { key("k$it") }) })
    }

    @Test fun tamperedOrMisaddressedHandoffsNeverOpen() {
        val handoff = seal()
        assertEquals("another manager", MobileManagerRequestFailure.REVIEW, reason { open(handoff, device = phone) })
        val moved = hashes + (3L to "ee".repeat(32))
        assertEquals("another head at its seq", MobileManagerRequestFailure.REVIEW, reason { open(handoff, list(hashes = moved)) })
        assertEquals("a seq past the list", MobileManagerRequestFailure.REVIEW, reason { open(handoff, list(seq = 2)) })
        assertEquals("signer demoted", MobileManagerRequestFailure.REVIEW,
            reason { open(handoff, list(desk.info(listOf("view")), phone.info(), tablet.info())) })
        assertEquals("target demoted", MobileManagerRequestFailure.REVIEW,
            reason { open(handoff, list(desk.info(), phone.info(), tablet.info(listOf("view")))) })
        val rekeyed = Device("tablet", tablet.roles)
        assertThrows("target re-enrolled", Exception::class.java) { open(handoff, list(desk.info(), phone.info(), rekeyed.info()), rekeyed) }
        // Later heads still verify the same handoff while both stay managers.
        assertEquals(1, open(handoff, list(seq = 5)).keys.size)

        fun edited(change: (JSONObject) -> Unit) = MobileManagerHandoff.parse(JSONObject(handoff.text).also(change))
        val flipped = handoff.ciphertext.let { (if (it[0] == 'A') "B" else "A") + it.substring(1) }
        assertThrows(Exception::class.java) { open(edited { it.put("ciphertext", flipped) }) }
        assertThrows(Exception::class.java) { open(edited { it.getJSONObject("context").put("account", "other") }) }
        assertThrows(Exception::class.java) { open(edited { it.getJSONObject("context").put("signer", "phone") }) }
        val forged = MobileManagerCoding.text(phone.sign(MobileManagerHandoff.signingInput(handoff.context, handoff.enc, handoff.ciphertext)))
        assertThrows(Exception::class.java) { open(edited { it.put("sig", forged) }) }
        // Resealed to the right context by a manager, but with another AAD, the AEAD fails.
        val wrongAad = MobileManagerHandoff.seal(list(), "desk", "tablet", listOf(key()), desk::sign) { recipient, plaintext, info, _ ->
            com.google.crypto.tink.hybrid.internal.sealManagerHandoff(recipient, plaintext, info, "other".toByteArray())
        }
        assertThrows(Exception::class.java) { open(wrongAad) }

        assertEquals(MobileManagerRequestFailure.INVALID, reason { edited { it.put("extra", 1) } })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { edited { it.getJSONObject("context").put("version", 1) } })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { edited { it.getJSONObject("context").put("seq", 0) } })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { edited { it.put("enc", handoff.enc + "A") } })
    }

    private val newer = MobileManagerHandoff.kid(ByteArray(32) { 9 })

    /** Only the keys decide: every kid of the newest `k_backup`, from the handoff or the keys held beside it. */
    @Test fun readinessFollowsTheNewestBackupAndTheKeysHeld() {
        fun readiness(list: MobileHandoffList = list(), device: Device = tablet, held: List<AccountKey> = emptyList()) =
            open(seal()).readiness(list, device.self(), held)
        val none = open(seal(keys = emptyList())).readiness(list(kids = null), tablet.self())
        assertTrue("no k_backup: ready with no key", none is MobileManagerReadiness.Ready && none.keys.isEmpty())
        assertEquals(listOf(kid), kids(readiness()))
        val rotated = list(kids = listOf(newer, kid))
        assertSame("a rotated backup", MobileManagerReadiness.Stale, readiness(rotated))
        assertEquals("a held key covers the rotation, current first", listOf(newer, kid),
            kids(readiness(rotated, held = listOf(key(newer, 9)))))
        assertSame("a held key under the wrong kid doesn't", MobileManagerReadiness.Stale,
            readiness(rotated, held = listOf(AccountKey(newer, ByteArray(32) { 8 }))))
        assertEquals("signer demoted after opening", listOf(kid), kids(readiness(list(desk.info(listOf("view")), phone.info(), tablet.info()))))
        assertSame("target demoted", MobileManagerReadiness.Stale, readiness(list(desk.info(), phone.info(), tablet.info(listOf("view")))))
        assertSame("another identity", MobileManagerReadiness.Stale, readiness(device = Device("tablet", tablet.roles)))
        assertEquals(MobileManagerActivation.READY, MobileManagerActivation.of(readiness()))
        assertEquals("staleHandoff", MobileManagerActivation.of(MobileManagerReadiness.Stale).wire)
        assertNull(MobileManagerActivation.NOT_MANAGER.wire)
        assertEquals(listOf(null, "waitingForHandoff", "staleHandoff", "ready"), MobileManagerActivation.entries.map { it.wire })
    }

    /** A list after [seq] 3 with [members]; entries up to 3 are the ones the handoffs were sealed at. */
    private fun later(vararg members: MemberInfo, kids: List<String>? = listOf(kid)) = list(*members, seq = 5, kids = kids)

    /** A desk promotes the tablet and is lost: the tablet removes it. The keys it opened stay usable, across a relaunch. */
    @Test fun aRemovedSignerLeavesTheOpenedKeysUsable() {
        val opened = open(seal())
        val relaunched = MobileManagerAuthority.parse(opened.json())
        val gone = later(desk.info(status = MemberStatusKind.REMOVED), phone.info(), tablet.info())
        assertEquals("opening it again would need a current signer", MobileManagerRequestFailure.REVIEW, reason { open(seal(), gone) })
        for (authority in listOf(opened, relaunched)) {
            val ready = authority.readiness(gone, tablet.self()) as MobileManagerReadiness.Ready
            assertArrayEquals(ByteArray(32) { 7 }, ready.keys.single().k)
            ready.clear()
            assertArrayEquals("readiness hands out copies", ByteArray(32) { 7 }, authority.keys.single().k)
        }
    }

    /** Past the signer, the keys stand for the list's kids by their hashes alone. */
    @Test fun aBackupKidTheOpenedKeysDontCoverIsStaleWithOrWithoutTheSigner() {
        val opened = open(seal())
        val mislabeled = open(seal(keys = listOf(AccountKey(kid, ByteArray(32) { 8 }))))
        assertSame(MobileManagerReadiness.Stale, mislabeled.readiness(list(), tablet.self()))
        val gone = desk.info(status = MemberStatusKind.REMOVED)
        assertTrue(opened.readiness(later(gone, phone.info(), tablet.info()), tablet.self()) is MobileManagerReadiness.Ready)
        val rotated = later(gone, phone.info(), tablet.info(), kids = listOf(newer, kid))
        assertSame(MobileManagerReadiness.Stale, opened.readiness(rotated, tablet.self()))
    }

    @Test fun thisPhoneRemovedOrDemotedIsStale() {
        val opened = open(seal())
        val gone = desk.info(status = MemberStatusKind.REMOVED)
        for (self in listOf(tablet.info(listOf("control", "view")), tablet.info(status = MemberStatusKind.REMOVED))) {
            assertSame(MobileManagerReadiness.Stale, opened.readiness(later(gone, phone.info(), self), tablet.self(), listOf(key())))
        }
    }

    @Test fun markersAreKeptPerListAndTarget() {
        assertEquals("none", MobileHandoffMarkers.of(null))
        assertEquals("h1", MobileHandoffMarkers.of("h1"))
        val credentials = CredentialKeySets.sample()
        assertEquals("h1+" + credentials.digest, MobileHandoffMarkers.of("h1", credentials))
        assertEquals("none+" + credentials.digest, MobileHandoffMarkers.of(null, credentials))
        val state = JSONObject()
        MobileHandoffMarkers.record(state, genesis, "tablet", "h1")
        MobileHandoffMarkers.record(state, genesis, "phone", "h2")
        assertEquals("h1", MobileHandoffMarkers.sealed(state, genesis, "tablet"))
        assertNull(MobileHandoffMarkers.sealed(state, "cd".repeat(32), "tablet"))
        MobileHandoffMarkers.record(state, "cd".repeat(32), "tablet", "h2")
        assertNull("another list starts over", MobileHandoffMarkers.sealed(state, genesis, "phone"))
    }

    // A phone restored from the Recovery Kit.

    @Test fun aKitRestoredPhoneIsReadyFromItsKitsKeys() {
        val kit = MobileKitAuthority(listOf(key()))
        assertEquals(listOf(kid), kids(kit.readiness(list(), tablet.self())))
        assertEquals(listOf(kid), kids(MobileKitAuthority.parse(kit.json()).readiness(list(), tablet.self())))
        val none = MobileKitAuthority(emptyList()).readiness(list(kids = null), tablet.self())
        assertTrue("no k_backup: ready with no key", none is MobileManagerReadiness.Ready && none.keys.isEmpty())
        assertEquals("its own ring covers a later rotation", listOf(newer, kid),
            kids(kit.readiness(list(kids = listOf(newer, kid)), tablet.self(), listOf(key(newer, 9)))))
    }

    @Test fun kitKeysWithoutEveryCurrentKidOrForAnotherIdentityAreStale() {
        val kit = MobileKitAuthority(listOf(key()))
        assertSame(MobileManagerReadiness.Stale, kit.readiness(list(), Device("tablet", tablet.roles).self()))
        assertSame(MobileManagerReadiness.Stale, kit.readiness(list(frozen = true), tablet.self()))
        assertSame(MobileManagerReadiness.Stale, kit.readiness(list(desk.info(), phone.info(), tablet.info(listOf("view"))), tablet.self()))
        assertSame(MobileManagerReadiness.Stale, MobileKitAuthority(listOf(AccountKey(kid, ByteArray(32) { 8 }))).readiness(list(), tablet.self()))
        assertSame(MobileManagerReadiness.Stale, kit.readiness(list(kids = listOf(newer, kid)), tablet.self()))
        // A saved authority is read strictly.
        val json = kit.json()
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileKitAuthority.parse(JSONObject(json.toString()).put("extra", 1)) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileKitAuthority.parse(JSONObject(json.toString()).put("state", JSONObject.NULL)) })
        kit.clear()
        assertArrayEquals(ByteArray(32), kit.keys.single().k)
    }

    @Test fun readyFromAnySourceWins() {
        val ready = MobileManagerReadiness.Ready(emptyList())
        assertNull(MobileManagerReadiness.best(listOf(null, null)))
        assertSame(MobileManagerReadiness.Stale, MobileManagerReadiness.best(listOf(MobileManagerReadiness.Stale, null)))
        assertSame(ready, MobileManagerReadiness.best(listOf(MobileManagerReadiness.Stale, ready)))
        assertSame(ready, MobileManagerReadiness.best(listOf(null, ready)))
        assertTrue(MobileManagerAuthority.restored(JSONObject().put("restore_kit", "kit").put("recovery_active", true)))
        assertFalse("joined", MobileManagerAuthority.restored(JSONObject().put("joined", true)))
        assertFalse("restore pending", MobileManagerAuthority.restored(JSONObject().put("restore_kit", "kit")))
    }

    /** As activation runs for a restored phone: its Kit read failed, but its handoff makes it ready, so the failure is dropped. */
    @Test fun aRestoredPhoneFinishesFromItsHandoffWhenTheKitCantBeRead() = runBlocking {
        val offline = java.io.IOException("offline")
        val (kit, failure) = MobileKitAuthority.readKept<MobileKitAuthority> { throw offline }
        assertNull(kit)
        assertSame(offline, failure)
        val ready = MobileKitAuthority.settle(MobileManagerReadiness.best(listOf(open(seal()).readiness(list(), tablet.self()), null)), failure)
        assertEquals(listOf(kid), kids(ready))
        for (found in listOf(null, MobileManagerReadiness.Stale)) {
            assertSame("$found", offline, try { MobileKitAuthority.settle(found, failure); null } catch (e: java.io.IOException) { e })
            assertSame("without a failure it is what was found", found, MobileKitAuthority.settle(found, null))
        }
    }

    @Test fun aRestoredPhoneIsReadyFromItsKitWhenTheHandoffCantBeRead() = runBlocking {
        val down = MobileManagerHandoffStation { _, _, _ -> 500 to JSONObject() }
        val (handoff, handoffFailure) = MobileKitAuthority.readKept { down.read(genesis, "tablet") }
        assertNull(handoff)
        assertEquals(MobileManagerRequestFailure.UNAVAILABLE, (handoffFailure as MobileManagerRequestFailure).reason)
        val found = MobileManagerReadiness.best(listOf(null, MobileKitAuthority(listOf(key())).readiness(list(), tablet.self())))
        assertEquals(listOf(kid), kids(MobileKitAuthority.settle(found, handoffFailure)))
        for (none in listOf(null, MobileManagerReadiness.Stale)) {
            assertSame("$none", handoffFailure,
                try { MobileKitAuthority.settle(none, handoffFailure); null } catch (e: MobileManagerRequestFailure) { e })
        }
    }

    @Test fun aRestoredPhoneIsReadyFromItsKitWhenTheHandoffDoesntOpen() = runBlocking {
        val handoff = seal()
        handoff.verify(list())
        val (opened, unopened) = MobileKitAuthority.readKept {
            handoff.open(list(), tablet.self(), { enc, ciphertext, info, aad -> MobileHpke.open(phone.x25519, enc, ciphertext, info, aad) })
        }
        assertNull(opened)
        assertNotNull(unopened)
        val kit = MobileKitAuthority(listOf(key()))
        assertEquals(listOf(kid), kids(MobileKitAuthority.settle(MobileManagerReadiness.best(listOf(null, kit.readiness(list(), tablet.self()))), unopened)))
        assertSame(unopened, try { MobileKitAuthority.settle(null, unopened); null } catch (e: Exception) { e })
    }

    @Test fun aChangedContextOrCancellationEndsTheKitReadAtOnce() = runBlocking {
        val kit = MobileKitAuthority(listOf(key()))
        assertSame(kit, MobileKitAuthority.readKept { kit }.first)
        val refused = MobileDeviceIdentityFailure("not_manager")
        assertSame(refused, MobileKitAuthority.readKept { throw refused }.second)
        val changed = MobileDeviceIdentityFailure("context_changed")
        assertSame(changed, try { MobileKitAuthority.readKept { throw changed }; null } catch (e: MobileDeviceIdentityFailure) { e })
        val cancelled = CancellationException("gone")
        assertSame(cancelled, try { MobileKitAuthority.readKept { throw cancelled }; null } catch (e: CancellationException) { e })
    }

    /** Station's latest handoff per target, as relay-server's manager_handoffs keeps it. */
    private class FakeStation {
        val stored = mutableMapOf<String, String>()
        val calls = mutableListOf<String>()
        var conflict: (() -> Unit)? = null

        private fun error(code: String) = JSONObject().put("error", JSONObject().put("code", code))

        val station = MobileManagerHandoffStation { method, path, body ->
            val target = path.substringAfterLast('/')
            calls += "$method $target"
            when (method) {
                "GET" -> stored[target]?.let { 200 to JSONObject(it) } ?: (404 to error("manager_handoff_not_found"))
                else -> conflict?.let { it(); 409 to error("manager_handoff_superseded") }
                    ?: run { stored[target] = body.toString(); 200 to JSONObject(body.toString()) }
            }
        }
    }

    private inner class Handoffs(val station: FakeStation = FakeStation(), val list: MobileHandoffList = list(),
        val keys: List<AccountKey>? = listOf(key())) {
        val markers = JSONObject()
        var reads = 0

        suspend fun run(marker: String, vararg targets: String, credentials: MobileCredentialHanding? = null) =
            MobileManagerHandoffs(station.station, list, "desk", marker,
                contents = { reads++; keys?.map { AccountKey(it.kid, it.k.copyOf()) } }, sign = desk::sign,
                sealed = { MobileHandoffMarkers.sealed(markers, genesis, it) },
                record = { target, value -> MobileHandoffMarkers.record(markers, genesis, target, value) },
                credentials = credentials, core = core
            ).handOff(if (targets.isEmpty()) list.otherManagers("desk") else targets.toList()) {}
    }

    @Test fun aManagerWithoutAHandoffGetsOneAndAnotherManagersIsLeftAlone() = runBlocking {
        val handoffs = Handoffs()
        handoffs.station.stored["phone"] = seal(signer = tablet, target = "phone").text
        val outcomes = handoffs.run("h1")
        assertEquals(mapOf("phone" to MobileHandoffOutcome.PRESENT, "tablet" to MobileHandoffOutcome.SENT), outcomes)
        assertEquals(listOf("GET phone", "GET tablet", "PUT tablet"), handoffs.station.calls)
        assertEquals(1, handoffs.reads)
        val sent = MobileManagerHandoff.parse(JSONObject(handoffs.station.stored.getValue("tablet")))
        assertEquals(1, open(sent).keys.size)
        assertEquals("h1", MobileHandoffMarkers.sealed(handoffs.markers, genesis, "tablet"))
        assertNull(MobileHandoffMarkers.sealed(handoffs.markers, genesis, "phone"))
        // Non-managers and this phone itself are never handed off to.
        assertEquals(emptyMap<String, MobileHandoffOutcome>(), handoffs.run("h1", "desk", "nobody"))
    }

    @Test fun thisPhonesOwnHandoffIsResealedOnlyWhenItsMarkerChanges() = runBlocking {
        val handoffs = Handoffs()
        assertEquals(MobileHandoffOutcome.SENT, handoffs.run("h1", "tablet")["tablet"])
        val first = handoffs.station.stored.getValue("tablet")
        assertEquals(MobileHandoffOutcome.PRESENT, handoffs.run("h1", "tablet")["tablet"])
        assertEquals(first, handoffs.station.stored.getValue("tablet"))
        // A rotation's k_backup: the new keys go now.
        assertEquals(MobileHandoffOutcome.SENT, handoffs.run("h2", "tablet")["tablet"])
        assertNotEquals(first, handoffs.station.stored.getValue("tablet"))
        // A missing record (as after reinstalling) reseals once.
        handoffs.markers.remove(MobileHandoffMarkers.KEY)
        assertEquals(MobileHandoffOutcome.SENT, handoffs.run("h2", "tablet")["tablet"])
        assertEquals(MobileHandoffOutcome.PRESENT, handoffs.run("h2", "tablet")["tablet"])
    }

    @Test fun aPhoneMissingACurrentKeySendsNothing() = runBlocking {
        val handoffs = Handoffs(keys = null)
        assertEquals(mapOf("phone" to MobileHandoffOutcome.NO_KEYS), handoffs.run("h1"))
        assertEquals(listOf("GET phone"), handoffs.station.calls)
        assertFalse(handoffs.markers.has(MobileHandoffMarkers.KEY))
    }

    @Test fun keysAreClearedAfterSealing() = runBlocking {
        val held = listOf(key())
        MobileManagerHandoffs(FakeStation().station, list(), "desk", "h1", contents = { held }, sign = desk::sign,
            sealed = { null }, record = { _, _ -> }).handOff(listOf("tablet")) {}
        assertArrayEquals(ByteArray(32), held.single().k)
    }

    @Test fun aConflictKeepsTheNewerHandoffAndAMissingOneMeansTheListMoved() = runBlocking {
        val handoffs = Handoffs()
        handoffs.station.conflict = { handoffs.station.stored["tablet"] = seal(signer = phone).text }
        assertEquals(MobileHandoffOutcome.PRESENT, handoffs.run("h1", "tablet")["tablet"])
        assertEquals(listOf("GET tablet", "PUT tablet", "GET tablet"), handoffs.station.calls)
        assertNull("not recorded as this phone's", MobileHandoffMarkers.sealed(handoffs.markers, genesis, "tablet"))
        val moved = Handoffs()
        moved.station.conflict = {}
        assertEquals(MobileManagerRequestFailure.CHANGED, try { moved.run("h1", "tablet"); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
    }

    @Test fun stationRepliesAreCheckedAgainstWhatWasAsked() = runBlocking {
        val handoff = seal()
        fun station(status: Int, reply: JSONObject) = MobileManagerHandoffStation { _, _, _ -> status to reply }
        assertEquals(handoff, station(200, JSONObject(handoff.text)).read(genesis, "tablet"))
        assertEquals(MobileManagerRequestFailure.INVALID, try { station(200, JSONObject(handoff.text)).read(genesis, "phone"); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
        assertEquals(MobileManagerRequestFailure.UNAVAILABLE, try { station(404, JSONObject()).read(genesis, "tablet"); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
        assertEquals(MobileManagerRequestFailure.CHANGED, try {
            station(409, JSONObject().put("error", JSONObject().put("code", "manager_handoff_changed"))).publish(handoff); "none"
        } catch (failure: MobileManagerRequestFailure) { failure.reason })
        assertEquals(MobileManagerRequestFailure.INVALID, try { station(200, JSONObject(seal().text)).publish(handoff); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
        assertEquals(MobileManagerRequestFailure.REVIEW, try { station(200, JSONObject()).read(genesis, ".."); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
    }

    // The bridge.

    private val bridgeHost: (String) -> String = { JSONObject(it).getString("host_id") }
    private fun bridge(host: String, byte: Int = 5) =
        MobileCustodyBridge.of(JSONObject().put("host_id", host).toString(), ByteArray(32) { byte.toByte() })

    private fun openBridged(handoff: MobileManagerHandoff, device: Device = tablet) = handoff.open(list(), device.self(),
        { enc, ciphertext, info, aad -> MobileHpke.open(device.x25519, enc, ciphertext, info, aad) }, bridgeHost, core)

    @Test fun aHandoffCarriesItsBridgeUntilTheCustodianTakesIt() {
        val bridges = listOf(bridge("h1"), bridge("h2", 6))
        val authority = openBridged(MobileManagerHandoff.seal(list(), "desk", "tablet", listOf(key()), desk::sign, bridges))
        assertEquals(bridges, authority.custody)
        val saved = MobileManagerAuthority.parse(authority.json())
        assertEquals(bridges, saved.custody)
        assertEquals(1, saved.keys.size)
        val taken = MobileManagerAuthority.parse(saved.withoutCustody().json())
        assertTrue(taken.custody.isEmpty())
        assertEquals(saved.handoff, taken.handoff)
        assertTrue(open(seal()).custody.isEmpty())
    }

    @Test fun aBridgeTheTargetCantCarryNeverOpens() {
        fun sealed(vararg bridges: MobileCustodyBridge) =
            MobileManagerHandoff.seal(list(), "desk", "tablet", listOf(key()), desk::sign, bridges.toList())
        assertThrows(MobileManagerRequestFailure::class.java) { openBridged(sealed(bridge("h1"), bridge("h1", 6))) }
        assertThrows(MobileManagerRequestFailure::class.java) { openBridged(sealed(MobileCustodyBridge("not a copy", bridge("h1").storageKey))) }
        assertThrows(MobileManagerRequestFailure::class.java) {
            openBridged(sealed(MobileCustodyBridge(bridge("h1").custody, MobileManagerCoding.text(ByteArray(16)))))
        }
        assertThrows(MobileManagerRequestFailure::class.java) { sealed(*(0..64).map { bridge("h$it") }.toTypedArray()) }
    }

    private class Handing(val perTarget: Map<String, List<MobileCustodyBridge>>) : MobileCustodyHanding {
        val asked = mutableListOf<String>()
        var wiped = 0
        override fun bridges(receiver: String): MobileCustodyBridging {
            asked += receiver
            return MobileCustodyBridging(perTarget[receiver].orEmpty(), emptyList())
        }
        override fun wipe() { wiped++ }
    }

    @Test fun eachTargetGetsTheCopiesCheckedForItReadOnceAndWiped() = runBlocking {
        val station = FakeStation()
        val handing = Handing(mapOf("phone" to listOf(bridge("h1")), "tablet" to listOf(bridge("h1"), bridge("h1", 6), bridge("h2"))))
        var reads = 0
        MobileManagerHandoffs(station.station, list(), "desk", "h1", contents = { listOf(key()) }, sign = desk::sign,
            sealed = { null }, record = { _, _ -> }, handover = { reads++; handing }, host = bridgeHost).handOff(listOf("phone", "tablet")) {}
        assertEquals(1, reads)
        assertEquals(listOf("phone", "tablet"), handing.asked)
        assertEquals(1, handing.wiped)
        fun carried(target: Device) = MobileManagerHandoff.parse(JSONObject(station.stored.getValue(target.id))).open(list(), target.self(),
            { enc, ciphertext, info, aad -> MobileHpke.open(target.x25519, enc, ciphertext, info, aad) }, bridgeHost).custody
        assertEquals(listOf(bridge("h1")), carried(phone))
        // A second copy of one host is left out by the fit.
        assertEquals(listOf(bridge("h1"), bridge("h2")), carried(tablet))

        // Without the keys nothing is read.
        var unread = 0
        MobileManagerHandoffs(FakeStation().station, list(), "desk", "h1", contents = { null }, sign = desk::sign,
            sealed = { null }, record = { _, _ -> }, handover = { unread++; handing }, host = bridgeHost).handOff(listOf("tablet")) {}
        assertEquals(0, unread)
    }

    // Credential keys.

    private fun credentialKey(kid: String, byte: Int) = CredentialKeySets.key(kid, byte)

    /** A set as native-remote's tests seal one, beside the account key 0x55 x 32. */
    private val swiftSet = MobileCredentialKeySet.of(credentialKey("0a0b0c0d", 1), listOf(
        MobileCredentialScopeRecord("global", null, credentialKey("1a1b1c1d", 2)),
        MobileCredentialScopeRecord("host", "dev-1", credentialKey("2a2b2c2d", 3)),
        MobileCredentialScopeRecord("repo", "github.com/agora-build/dialf", credentialKey("3a3b3c3d", 4))),
        listOf("0a0b0c0d", "1a1b1c1d", "2a2b2c2d", "3a3b3c3d", "4a4b4c4d"))
    private fun swiftKey() = AccountKey("84126d0d", ByteArray(32) { 0x55 })
    private val swiftKeys = """"keys":[{"k":"VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVU","kid":"84126d0d"}]"""
    /** The sealed part RemoteManagerHandoff writes for that set and key, byte for byte, and the one it writes with no set. */
    private val swiftSealedPart = """{"credentials":{"index":{"key":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE","kid":"0a0b0c0d"},""" +
        """"scopes":[{"key":"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI","kid":"1a1b1c1d","kind":"global"},""" +
        """{"id":"dev-1","key":"AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM","kid":"2a2b2c2d","kind":"host"},""" +
        """{"id":"github.com/agora-build/dialf","key":"BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ","kid":"3a3b3c3d","kind":"repo"}],""" +
        """"used_kids":["0a0b0c0d","1a1b1c1d","2a2b2c2d","3a3b3c3d","4a4b4c4d"]},"custody":[],$swiftKeys}"""
    private val swiftSealedPartWithoutCredentials = """{"custody":[],$swiftKeys}"""

    /** A handoff opened as its target would open [part]: verified first, then read as the sealed part. */
    private fun opened(handoff: MobileManagerHandoff, part: String, list: MobileHandoffList = list()) =
        handoff.open(list, tablet.self(), { _, _, _, _ -> part.toByteArray() }, core = core)

    /** The signer's credential keys travel in the sealed part, written as native-remote writes it, and stay with the opened handoff. */
    @Test fun aCredentialKeySetTravelsInTheSealedPartAndIsKept() {
        assertEquals(swiftKey().kid, MobileManagerHandoff.kid(swiftKey().k))
        val list = list(kids = listOf(swiftKey().kid))
        var plaintext = ""
        val handoff = MobileManagerHandoff.seal(list, "desk", "tablet", listOf(swiftKey()), desk::sign, credentials = swiftSet, core = core) {
                recipient, part, info, aad ->
            plaintext = String(part)
            com.google.crypto.tink.hybrid.internal.sealManagerHandoff(recipient, part, info, aad)
        }
        assertEquals(swiftSealedPart, plaintext)
        assertEquals("the digest native-remote gives it", "a5cd714bb63c6136d23058b1ec886895bdc32a19606c81f6a78ff466970719ec", swiftSet.digest)
        assertEquals(handoff, MobileManagerHandoff.parse(JSONObject(handoff.text)))
        val authority = open(handoff, list)
        assertEquals(swiftSet, authority.credentials)
        assertEquals(listOf(swiftKey().kid), kids(authority.readiness(list, tablet.self())))

        // What native-remote sealed opens to the same set, and a sealed part with no credential keys to none.
        val fromSwift = opened(handoff, swiftSealedPart, list)
        assertEquals(swiftSet, fromSwift.credentials)
        assertArrayEquals(swiftKey().k, fromSwift.keys.single().k)
        assertNull(opened(handoff, swiftSealedPartWithoutCredentials, list).credentials)
        assertNull(open(seal()).credentials)

        // Kept with the saved handoff, across a relaunch and once the custodian takes the bridge.
        val saved = MobileManagerAuthority.parse(JSONObject(authority.json().toString()))
        assertEquals(swiftSet, saved.credentials)
        assertEquals(handoff, saved.handoff)
        assertEquals(swiftSet, MobileManagerAuthority.parse(saved.withoutCustody().json()).credentials)
        // One saved before handoffs carried credential keys.
        val earlier = MobileManagerAuthority.parse(authority.json().apply { remove("credentials") })
        assertNull(earlier.credentials)
        assertEquals(handoff, earlier.handoff)
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileManagerAuthority.parse(authority.json().put("state", JSONObject.NULL)) })
    }

    @Test fun aCredentialKeySetOfMoreThan1024ScopesOrAnotherShapeIsRefused() {
        val most = CredentialKeySets.sample(repos = 1_023)
        val tooMany = CredentialKeySets.sample(repos = 1_024)
        assertEquals(MobileCredentialKeySet.MAXIMUM_SCOPES, most.scopes.size)
        seal(keys = emptyList(), credentials = most)
        assertEquals(MobileManagerRequestFailure.INVALID, reason { seal(keys = emptyList(), credentials = tooMany) })
        val index = credentialKey("0a0b0c0d", 1)
        val global = MobileCredentialScopeRecord("global", null, credentialKey("1a1b1c1d", 2))
        seal(keys = emptyList(), credentials = MobileCredentialKeySet.of(index, listOf(global), emptyList()))
        val bad = mapOf(
            "a scope twice" to MobileCredentialKeySet.of(index, listOf(global, global), emptyList()),
            "a key of 31 bytes" to MobileCredentialKeySet.of(MobileCredentialKey("0a0b0c0d", ByteArray(31) { 1 }), listOf(global), emptyList()),
            "a kid that isn't 8 hex digits" to MobileCredentialKeySet.of(index, listOf(global), listOf("0a0b0c")),
            "a host scope with no id" to MobileCredentialKeySet.of(index, listOf(MobileCredentialScopeRecord("host", null, global.key)), emptyList()),
            "a kind that is no scope" to MobileCredentialKeySet.of(index, listOf(MobileCredentialScopeRecord("account", null, global.key)), emptyList()))
        for ((why, set) in bad) assertEquals(why, MobileManagerRequestFailure.INVALID, reason { seal(keys = emptyList(), credentials = set) })

        // The target refuses what a signer shouldn't have sealed.
        val handoff = seal(keys = emptyList())
        fun credentials(set: Any?) = opened(handoff, MobileManagerCoding.jcs(mapOf("keys" to emptyList<Any>(),
            "custody" to emptyList<Any>(), "credentials" to set))).credentials
        assertEquals(most, credentials(most.json()))
        assertEquals(MobileManagerRequestFailure.INVALID, reason { credentials(tooMany.json()) })
        for ((why, set) in bad) assertEquals(why, MobileManagerRequestFailure.INVALID, reason { credentials(set.json()) })
        // Its fields exactly, with nothing null in place of a field left out.
        val one = MobileCredentialKeySet.of(index, listOf(global), emptyList())
        assertEquals(one, credentials(one.json()))
        assertEquals(MobileManagerRequestFailure.INVALID, reason { credentials(null) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { credentials(one.json() + ("extra" to 1)) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { credentials(one.json() - "used_kids") })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { credentials(one.json() + ("index" to one.index.json() + ("extra" to 1))) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { credentials(one.json() + ("scopes" to listOf(one.scopes[0].json() + ("id" to null)))) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { credentials(one.json() + ("used_kids" to listOf(7))) })
    }

    /** 64 bridges at the encoded limit and 32 keys with 128-byte kids: the most a handoff carried before credential keys. */
    private fun largest(): Pair<List<MobileCustodyBridge>, List<AccountKey>> {
        val bridges = (1..64).map { number ->
            val honest = bridge("h%02d-".format(number) + "x".repeat(124))
            val room = MobileCustodyBridge.MAXIMUM_ENCODED_BYTES - honest.encodedBytes()
            MobileCustodyBridge("{" + " ".repeat(room) + honest.custody.drop(1), honest.storageKey).also {
                assertEquals(MobileCustodyBridge.MAXIMUM_ENCODED_BYTES, it.encodedBytes())
            }
        }
        return bridges to (1..32).map { number -> AccountKey("%02d".format(number) + "k".repeat(126), ByteArray(32) { number.toByte() }) }
    }

    /**
     * Beside all of that, 1,024 credential scope keys with 256-byte ids: it still seals, travels and opens within the
     * limits. When the room is short the custody copies give way, never the credential keys.
     */
    @Test fun theLargestSealedPartWithCredentialKeysFits() {
        assertEquals(524_288, MobileManagerHandoff.MAXIMUM_PAYLOAD_BYTES)
        assertEquals(720_896, MobileManagerHandoff.MAXIMUM_BYTES)
        val (bridges, keys) = largest()
        val credentials = CredentialKeySets.sample(repos = 1_023, idBytes = 256)
        assertEquals(MobileCredentialKeySet.MAXIMUM_SCOPES, credentials.scopes.size)
        val fitted = MobileManagerHandoff.fit(bridges, keys, credentials, host = bridgeHost)
        assertEquals(bridges, fitted.bridges)
        assertTrue(fitted.leftOut.isEmpty())

        fun sealed(custody: List<MobileCustodyBridge>, set: MobileCredentialKeySet = credentials) =
            MobileManagerHandoff.seal(list(), "desk", "tablet", keys, desk::sign, custody, set, core)
        val handoff = sealed(bridges)
        val ciphertext = MobileManagerHandoff.bytes(handoff.ciphertext, MobileManagerHandoff.MAXIMUM_PAYLOAD_BYTES + 16)
        assertTrue(ciphertext.size > 500_000)
        assertTrue(handoff.text.toByteArray().size <= MobileManagerHandoff.MAXIMUM_BYTES)
        // Past the limits a handoff had before: what this phone signs, and what it opens with its own key.
        val input = MobileManagerHandoff.signingInput(handoff.context, handoff.enc, handoff.ciphertext)
        assertTrue(input.size > 262_144 && MobileManagerHandoff.isSigningInput(input))
        val authority = openBridged(MobileManagerHandoff.parse(JSONObject(handoff.text)))
        assertEquals(credentials, authority.credentials)
        assertEquals(bridges, authority.custody)
        assertEquals(32, authority.keys.size)
        assertEquals(credentials, MobileManagerAuthority.parse(authority.json()).credentials)

        // Room for the keys, the credential keys and three bridges: the other 61 are left out.
        val small = MobileManagerHandoff.fit(bridges, keys, credentials,
            ciphertext.size - 16 - 61 * (MobileCustodyBridge.MAXIMUM_ENCODED_BYTES + 1), bridgeHost)
        assertEquals(bridges.take(3), small.bridges)
        assertEquals(List(61) { "too_large" }, small.leftOut.map { it.code })
        assertEquals(credentials, openBridged(sealed(small.bridges)).credentials)
        // The room the handoff had before credential keys holds them with no bridge at all.
        val none = MobileManagerHandoff.fit(bridges, keys, credentials, 163_840, bridgeHost)
        assertTrue(none.bridges.isEmpty())
        assertEquals(64, none.leftOut.size)

        // Past the sealed part's limit nothing is sealed, and a sealed part past it isn't read.
        val over = CredentialKeySets.sample(repos = 1_023, idBytes = 256, used = (0 until 6_000).map { "%08x".format(0x1000_0000 + it) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { sealed(bridges, over) })
        val tooLong = MobileManagerCoding.text(ByteArray(MobileManagerHandoff.MAXIMUM_PAYLOAD_BYTES + 17))
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileManagerHandoff.parse(JSONObject(handoff.text).put("ciphertext", tooLong)) })
    }

    /** The marker covers the credential keys' digest: this phone's handoff is sealed again when those keys change, and only then. */
    @Test fun thisPhonesHandoffIsSealedAgainWhenItsCredentialKeysChangeAndNotOtherwise() = runBlocking {
        val handoffs = Handoffs()
        suspend fun round(credentials: MobileCredentialKeySet?) = handoffs.run(MobileHandoffMarkers.of("h1", credentials), "tablet",
            credentials = credentials?.let { MobileCredentialHanding(it, false) })["tablet"]
        fun carried() = open(MobileManagerHandoff.parse(JSONObject(handoffs.station.stored.getValue("tablet")))).credentials
        fun puts() = handoffs.station.calls.count { it == "PUT tablet" }
        // No credential keys: the marker is the k_backup's hash alone, and the sealed part carries none.
        assertEquals(MobileHandoffOutcome.SENT, round(null))
        assertEquals("h1", MobileHandoffMarkers.sealed(handoffs.markers, genesis, "tablet"))
        assertNull(carried())

        // This phone's first credential keys: sealed again, with them.
        val one = CredentialKeySets.sample()
        assertEquals(MobileHandoffOutcome.SENT, round(one))
        assertEquals("h1+" + one.digest, MobileHandoffMarkers.sealed(handoffs.markers, genesis, "tablet"))
        assertEquals(one, carried())

        // The same keys, also with other used kids: nothing is sealed.
        assertEquals(MobileHandoffOutcome.PRESENT, round(one))
        val sameKeys = CredentialKeySets.sample(used = listOf("0f0f0f0f"))
        assertEquals(one.digest, sameKeys.digest)
        assertEquals(MobileHandoffOutcome.PRESENT, round(sameKeys))
        assertEquals(2, puts())

        // A scope's key more: sealed again, with the new set.
        val two = CredentialKeySets.sample(repos = 1)
        assertEquals(MobileHandoffOutcome.SENT, round(two))
        assertEquals(two, carried())
        assertEquals(3, puts())
    }

    @Test fun aPhoneThatSignedTheCredentialsSealsOverAnotherManagersHandoffOnce() = runBlocking {
        val handoffs = Handoffs()
        val other = seal(signer = phone).text
        handoffs.station.stored["tablet"] = other
        val held = CredentialKeySets.sample()
        val marker = MobileHandoffMarkers.of("h1", held)

        // Keys another manager made are that manager's to hand on.
        assertEquals(MobileHandoffOutcome.PRESENT, handoffs.run(marker, "tablet", credentials = MobileCredentialHanding(held, false))["tablet"])
        assertEquals(other, handoffs.station.stored["tablet"])
        assertEquals("keys are read only to seal", 0, handoffs.reads)

        // This phone's own may be ones the tablet can get from no one else.
        val own = MobileCredentialHanding(held, true)
        assertEquals(MobileHandoffOutcome.SENT, handoffs.run(marker, "tablet", credentials = own)["tablet"])
        val sent = MobileManagerHandoff.parse(JSONObject(handoffs.station.stored.getValue("tablet")))
        assertEquals("desk", sent.signer)
        assertEquals(held, open(sent).credentials)

        // The other manager seals its own again; this phone has handed these keys, so it leaves that one alone.
        handoffs.station.stored["tablet"] = other
        assertEquals(MobileHandoffOutcome.PRESENT, handoffs.run(marker, "tablet", credentials = own)["tablet"])
        assertEquals(other, handoffs.station.stored["tablet"])
    }

    /**
     * A phone that set up the account keeps no handoff: it opens the credential keys of the one the Station holds for
     * it, and one it can't use leaves it waiting (native-remote's testAPhoneThatKeepsNoHandoffOpensTheCredentialKeysOfTheStations).
     */
    @Test fun aPhoneThatKeepsNoHandoffOpensTheCredentialKeysOfTheStations() = runBlocking {
        val keys = CredentialKeySets.sample()
        val held = FakeStation()
        suspend fun handed(list: MobileHandoffList = list(), device: Device = tablet, station: MobileManagerHandoffStation = held.station) =
            MobileHomeManager.stationCredentialKeys(list, device.self(), { station.read(genesis, "tablet") },
                { enc, ciphertext, info, aad -> MobileHpke.open(device.x25519, enc, ciphertext, info, aad) }, core)
        val none = emptyList<MobileCredentialKeySet>()
        assertEquals("the Station holds no handoff", none, handed())

        held.stored["tablet"] = seal(credentials = keys).text
        assertEquals(listOf(keys), handed())
        assertEquals("at a later head, while both still manage", listOf(keys), handed(list(seq = 5)))
        assertEquals("one that doesn't verify on the list as it is now", none, handed(list(desk.info(listOf("view")), phone.info(), tablet.info())))
        val rekeyed = Device("tablet", tablet.roles)
        assertEquals("one that doesn't open", none, handed(list(desk.info(), phone.info(), rekeyed.info()), rekeyed))

        held.stored["tablet"] = seal().text
        assertEquals("a handoff with no credential keys", none, handed())

        // A Station that can't be read is the page's failure, not a wait.
        val down = MobileManagerHandoffStation { _, _, _ -> 500 to JSONObject() }
        assertEquals(MobileManagerRequestFailure.UNAVAILABLE, reason { runBlocking { handed(station = down) } })
    }

    // The requester.

    private val requester = Device("hai", listOf("control", "view"))
    private val members = MobileManagerList(account, genesis, hashes.getValue(3), false, listOf(desk.info(), phone.info(), requester.info()))
    private val created = 1_700_000_000_000L

    private fun request(list: MobileManagerList = members, self: Device = requester, name: String = "Hai's Pixel", now: Long = created) =
        MobileManagerAccessRequest.create(list, self.self(), station, name, now, self::shared,
            sign = { MobileManagerCoding.text(self.sign(it.signingInput)) }, random = SecureRandom())

    @Test fun aRequestCommitsItsCodeToEveryCurrentManager() {
        val request = request()
        val body = request.request.body
        assertEquals(setOf("desk", "phone"), body.commitments.keys)
        assertEquals(created + 300_000, body.expires)
        assertEquals(43, body.id.length)
        assertTrue(request.code.matches(Regex("[0-9]{6}")))
        for (manager in listOf(desk, phone)) {
            val review = MobileManagerReview.verify(request.request, body.id, station, manager.id, members, created + 1)
            assertEquals("approve", review.prepare(request.code, members, created + 1, manager::shared).action)
            val wrong = ((request.code.toInt() + 1) % 1_000_000).toString().padStart(6, '0')
            assertEquals(MobileManagerRequestFailure.WRONG_CODE, reason { review.prepare(wrong, members, created + 1, manager::shared) })
        }
        assertEquals(request.request, MobileManagerAccessRequest.parse(JSONObject(MobileManagerCoding.jcs(request.json()))).request)
        assertEquals("a manager doesn't request", MobileManagerRequestFailure.REVIEW, reason { request(self = desk) })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { request(name = " Pixel") })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { request(name = "Pixel‏") })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { request(list = members.copy(frozen = true)) })
        assertEquals("another identity", MobileManagerRequestFailure.REVIEW, reason { request(self = Device("hai", requester.roles)) })
        val rogue = Device("hai", requester.roles)
        assertThrows("signed by another key", Exception::class.java) {
            MobileManagerAccessRequest.create(members, requester.self(), station, "Hai's Pixel", created, requester::shared,
                sign = { MobileManagerCoding.text(rogue.sign(it.signingInput)) })
        }
    }

    /** Station's requester routes, recording when each call saw the journal. */
    private inner class Requests : MobileManagerAccessTransport {
        val events = mutableListOf<String>()
        val records = mutableMapOf<String, MobileManagerRecord>()
        var saved: JSONObject? = null
        var failSubmit: MobileManagerRequestFailure? = null
        var failRead: MobileManagerRequestFailure? = null
        var cancelled: (MobileManagerEnvelope) -> MobileManagerRecord? = { null }
        var now = created + 1_000
        var confirmed = true

        override suspend fun read(request: MobileManagerEnvelope): MobileManagerRecord {
            events += "GET"
            failRead?.let { throw it }
            return records[request.body.id] ?: throw MobileManagerRequestFailure(MobileManagerRequestFailure.NOT_FOUND)
        }

        override suspend fun submit(request: MobileManagerEnvelope): MobileManagerRecord {
            events += "PUT " + if (saved?.has("pending") == true) "after save" else "before save"
            failSubmit?.let { failSubmit = null; throw it }
            return MobileManagerRecord(request, null).also { records[request.body.id] = it }
        }

        override suspend fun cancel(request: MobileManagerEnvelope, decision: MobileManagerSignedDecision): MobileManagerRecord {
            events += "POST ${decision.action}"
            cancelled(request)?.let { records[request.body.id] = it; throw MobileManagerRequestFailure(MobileManagerRequestFailure.CHANGED) }
            return MobileManagerRecord(request, decision).also { records[request.body.id] = it }
        }

        suspend fun update(action: MobileManagerAccessAction, list: MobileManagerList = members, device: String = "hai") =
            MobileManagerAccessJournal.update(action, list, requester.self().let { MobileManagerSelf(device, it.auth, it.encryption) },
                station, this, load = { saved }, save = { saved = it }, now = { now }, check = {},
                confirm = { events += "confirm"; confirmed }, create = { request(list = list, now = now) },
                cancel = { request ->
                    val unsigned = MobileManagerSignedDecision(request.request.digest, "hai", "cancel", null, "")
                    unsigned.copy(sig = MobileManagerCoding.text(requester.sign(
                        MobileManagerCoding.input(MobileManagerRequest.DECISION_LABEL, unsigned.body()))))
                })

        fun approve(request: MobileManagerEnvelope, manager: Device = desk, code: String): MobileManagerRecord {
            val decision = MobileManagerReview.verify(request, request.body.id, station, manager.id, members, now)
                .prepare(code, members, now, manager::shared)
            return MobileManagerRecord(request, decision.signed(manager.sign(decision.signingInput), members))
        }

        fun pending() = (MobileManagerAccessJournal.read(saved, genesis, "hai") as MobileManagerAccessJournal.Entry.Pending).request
    }

    @Test fun nothingIsSentUntilTheOwnerConfirmsARequest() = runBlocking {
        val requests = Requests()
        assertSame(MobileManagerAccessState.Available, requests.update(MobileManagerAccessAction.Refresh))
        requests.confirmed = false
        assertThrows(MobileDeviceIdentityFailure::class.java) { runBlocking { requests.update(MobileManagerAccessAction.Request) } }
        assertEquals(listOf("confirm"), requests.events)
        assertNull(requests.saved)
    }

    @Test fun aRequestIsSavedBeforeItIsSentAndALostReplyResendsTheSameOne() = runBlocking {
        val requests = Requests()
        requests.failSubmit = MobileManagerRequestFailure(MobileManagerRequestFailure.UNAVAILABLE)
        assertThrows(MobileManagerRequestFailure::class.java) { runBlocking { requests.update(MobileManagerAccessAction.Request) } }
        assertEquals(listOf("confirm", "GET", "PUT after save"), requests.events)
        val saved = requests.pending()
        val waiting = requests.update(MobileManagerAccessAction.Refresh) as MobileManagerAccessState.Waiting
        assertEquals(MobileManagerAccessState.Waiting(saved.request.body.id, saved.code, saved.request.body.expires), waiting)
        assertEquals(saved.request, requests.records.getValue(waiting.id).request)
        // Another tap shows the same request; no second confirmation.
        requests.events.clear()
        assertEquals(waiting, requests.update(MobileManagerAccessAction.Request))
        assertEquals(listOf("GET"), requests.events)
    }

    @Test fun anApprovalIsShownOnlyAtItsHeadAndAnotherHeadEndsTheCode() = runBlocking {
        val requests = Requests()
        val waiting = requests.update(MobileManagerAccessAction.Request) as MobileManagerAccessState.Waiting
        val pending = requests.pending()
        requests.records[waiting.id] = requests.approve(pending.request, code = pending.code)
        assertSame(MobileManagerAccessState.Approved, requests.update(MobileManagerAccessAction.Refresh))
        assertFalse("the code is gone", requests.saved.toString().contains(pending.code))
        assertTrue(MobileManagerAccessJournal.approved(requests.saved, genesis, "hai", members.head))
        assertFalse(MobileManagerAccessJournal.approved(requests.saved, genesis, "hai", hashes.getValue(4)))
        assertSame(MobileManagerAccessState.Changed, requests.update(MobileManagerAccessAction.Refresh, members.copy(head = hashes.getValue(4))))

        val moved = Requests()
        moved.update(MobileManagerAccessAction.Request)
        moved.events.clear()
        assertSame(MobileManagerAccessState.Changed, moved.update(MobileManagerAccessAction.Refresh, members.copy(head = hashes.getValue(4))))
        assertEquals("decided without Station", emptyList<String>(), moved.events)
        assertEquals(MobileManagerAccessJournal.Outcome.CHANGED,
            (MobileManagerAccessJournal.read(moved.saved, genesis, "hai") as MobileManagerAccessJournal.Entry.Resolved).outcome)
    }

    @Test fun aDecisionNotSignedForThisRequestIsRefused() = runBlocking {
        val requests = Requests()
        val waiting = requests.update(MobileManagerAccessAction.Request) as MobileManagerAccessState.Waiting
        val pending = requests.pending()
        val other = request()
        requests.records[waiting.id] = MobileManagerRecord(pending.request, requests.approve(other.request, code = other.code).decision)
        assertThrows(MobileManagerRequestFailure::class.java) { runBlocking { requests.update(MobileManagerAccessAction.Refresh) } }
        requests.records[waiting.id] = requests.approve(other.request, code = other.code)
        assertEquals(MobileManagerRequestFailure.REVIEW, try { requests.update(MobileManagerAccessAction.Refresh); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
    }

    @Test fun anExpiredCodeIsShownAsExpired() = runBlocking {
        val requests = Requests()
        val waiting = requests.update(MobileManagerAccessAction.Request) as MobileManagerAccessState.Waiting
        requests.now = waiting.expires
        assertSame(MobileManagerAccessState.Expired, requests.update(MobileManagerAccessAction.Refresh))
        assertSame(MobileManagerAccessState.Expired, requests.update(MobileManagerAccessAction.Refresh))

        val gone = Requests()
        gone.update(MobileManagerAccessAction.Request)
        gone.failRead = MobileManagerRequestFailure(MobileManagerRequestFailure.EXPIRED)
        assertSame(MobileManagerAccessState.Expired, gone.update(MobileManagerAccessAction.Refresh))
        // A new request replaces it after its own confirmation.
        gone.failRead = null
        gone.events.clear()
        assertTrue(gone.update(MobileManagerAccessAction.Request) is MobileManagerAccessState.Waiting)
        assertEquals("confirm", gone.events.first())
    }

    @Test fun cancellingSignsItsOwnCancelAndAWinningDecisionIsReadBack() = runBlocking {
        val requests = Requests()
        val waiting = requests.update(MobileManagerAccessAction.Request) as MobileManagerAccessState.Waiting
        assertThrows(MobileManagerRequestFailure::class.java) {
            runBlocking { requests.update(MobileManagerAccessAction.Cancel(MobileManagerCoding.text(ByteArray(32)))) }
        }
        assertSame(MobileManagerAccessState.Cancelled, requests.update(MobileManagerAccessAction.Cancel(waiting.id)))
        assertTrue(requests.events.contains("POST cancel"))

        val raced = Requests()
        val open = raced.update(MobileManagerAccessAction.Request) as MobileManagerAccessState.Waiting
        val pending = raced.pending()
        raced.cancelled = { raced.approve(it, code = pending.code) }
        assertSame(MobileManagerAccessState.Approved, raced.update(MobileManagerAccessAction.Cancel(open.id)))
    }

    @Test fun aJournalForAnotherListOrDeviceIsRefused() = runBlocking {
        val requests = Requests()
        requests.update(MobileManagerAccessAction.Request)
        assertEquals(MobileManagerRequestFailure.REVIEW, try { requests.update(MobileManagerAccessAction.Refresh, device = "other"); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
        assertEquals(MobileManagerRequestFailure.REVIEW, reason { MobileManagerAccessJournal.read(requests.saved, "cd".repeat(32), "hai") })
        assertFalse(MobileManagerAccessJournal.approved(requests.saved, "cd".repeat(32), "hai", members.head))
    }

    @Test fun theAccessScreenShowsEachStateInPlainWords() {
        val waiting = MobileManagerAccessText.of(MobileManagerAccessState.Waiting("id", "012345", 1L)) { "10:05:00" }
        assertEquals("Enter this code on your existing manager. It expires at 10:05:00.", waiting.detail)
        assertEquals("012345", waiting.code)
        assertEquals("Check status", waiting.primary)
        assertTrue(waiting.cancel)
        assertEquals("Request Manager Access", MobileManagerAccessText.of(MobileManagerAccessState.Available) { "" }.primary)
        assertNull(MobileManagerAccessText.of(MobileManagerAccessState.Approved) { "" }.code)
        val waitingForRole = MobileManagerAccessText.of(MobileManagerActivation.NOT_MANAGER)
        assertTrue(waitingForRole.again)
        assertEquals("Check again", waitingForRole.primary)
        assertEquals("This phone is now a manager.", MobileManagerAccessText.of(MobileManagerActivation.READY).detail)
        assertNull(MobileManagerAccessText.of(MobileManagerActivation.READY).primary)
        assertEquals("Manager access wasn't confirmed.",
            MobileManagerAccessText.failure(MobileDeviceIdentityFailure("confirmation_required")).detail)
    }

    /** The same words as iOS's PhoneManagerAccessViewController. */
    @Test fun aPhoneRestoredFromTheKitIsToldWhatItWaitsFor() {
        assertEquals("This phone was restored from your Recovery Kit. Finishing manager setup...",
            MobileManagerAccessText.of(MobileManagerAccessState.Approved, restored = true) { "" }.detail)
        assertEquals("This phone was restored from your Recovery Kit. Tap Check again to finish manager setup.",
            MobileManagerAccessText.of(MobileManagerActivation.WAITING_FOR_HANDOFF, restored = true).detail)
        assertEquals("The account keys changed. Check again here.",
            MobileManagerAccessText.of(MobileManagerActivation.STALE_HANDOFF, restored = true).detail)
        assertEquals("Your manager approved this phone. Finishing manager setup...",
            MobileManagerAccessText.of(MobileManagerAccessState.Approved) { "" }.detail)
    }
}
