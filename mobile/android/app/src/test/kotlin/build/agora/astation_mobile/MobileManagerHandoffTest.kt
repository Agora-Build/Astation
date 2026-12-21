package build.agora.astation_mobile

import com.google.crypto.tink.subtle.Base64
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
import uniffi.atem_client_ffi.KBackupInfo
import uniffi.atem_client_ffi.KeyAlg
import uniffi.atem_client_ffi.MemberInfo
import uniffi.atem_client_ffi.MemberStatusKind
import uniffi.atem_client_ffi.MembershipLog
import uniffi.atem_client_ffi.NoHandle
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

    private fun state(signer: Device = desk, mode: String = "on", kid: String = this.kid, epoch: Long = 4): MobileSignedState {
        val statement = MobileManagerHandoff.stateStatement(account, mode, kid, epoch)
        return MobileSignedState(statement, signer.sign(statement))
    }

    private fun seal(list: MobileHandoffList = list(), signer: Device = desk, target: String = "tablet",
        keys: List<AccountKey> = listOf(key()), state: MobileSignedState? = state()) =
        MobileManagerHandoff.seal(list, signer.id, target, keys, state, signer::sign)

    private fun open(handoff: MobileManagerHandoff, list: MobileHandoffList = list(), device: Device = tablet) =
        handoff.open(list, device.self(), { enc, ciphertext, info, aad -> MobileHpke.open(device.x25519, enc, ciphertext, info, aad) })

    private fun reason(block: () -> Unit): String = try { block(); "none" } catch (failure: MobileManagerRequestFailure) { failure.reason }

    /** Bytes computed independently from the design's field encoding. */
    @Test fun theStateStatementAndHandoffSigningInputMatchPinnedBytes() {
        val pinned = "0a1b2c3d"
        assertEquals("000000156174656d2d6163636f756e742d73746174652d76310000000c6163636f756e742d7465737400000008000000000000" +
            "0001000000026f6e000000083061316232633364000000080000000000000007",
            hex(MobileManagerHandoff.stateStatement(account, "on", pinned, 7)))
        val input = MobileManagerHandoff.signingInput(MobileManagerHandoff.Context(account, genesis, "desk", "tablet", 3, "cd".repeat(32)),
            MobileManagerCoding.text(ByteArray(32) { 0x11 }), MobileManagerCoding.text(ByteArray(48) { 0x22 }))
        assertEquals("dfeff57b6848a01d995dd700e7879cb0980a2048787d285bb52296e1eacc552d", sha256(input))
        assertEquals("on", MobileManagerHandoff.stateMode(MobileManagerHandoff.stateStatement(account, "on", pinned, 7), account, pinned))
        assertEquals("enabling", MobileManagerHandoff.stateMode(MobileManagerHandoff.stateStatement(account, "enabling", pinned, 1), account, pinned))
        assertNull(MobileManagerHandoff.stateMode(MobileManagerHandoff.stateStatement(account, "off", pinned, 7), account, pinned))
        assertNull(MobileManagerHandoff.stateMode(MobileManagerHandoff.stateStatement(account, "on", "ffffffff", 7), account, pinned))
        assertNull(MobileManagerHandoff.stateMode(MobileManagerHandoff.stateStatement("other", "on", pinned, 7), account, pinned))
        assertNull(MobileManagerHandoff.stateMode(MobileManagerHandoff.stateStatement(account, "on", pinned, 7) + ByteArray(4), account, pinned))
    }

    @Test fun theHandoffSignerSignsOnlyHandoffInputs() {
        val handoff = seal()
        assertTrue(MobileManagerHandoff.isSigningInput(MobileManagerHandoff.signingInput(handoff.context, handoff.enc, handoff.ciphertext)))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.prefix(MobileManagerHandoff.LABEL)))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.input(MobileManagerRequest.DECISION_LABEL, mapOf("a" to 1))))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.input(MobileManagerReports.SEEN_LABEL, mapOf("a" to 1))))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.prefix(MobileManagerHandoff.LABEL + "x") + ByteArray(8)))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerCoding.prefix(MobileManagerHandoff.LABEL) + ByteArray(262_144)))
        assertFalse(MobileManagerHandoff.isSigningInput(MobileManagerHandoff.stateStatement(account, "on", kid, 1)))
    }

    @Test fun aSealedHandoffOpensForItsTargetWithItsKeysAndState() {
        val signed = state()
        val handoff = seal(keys = listOf(key(), key("ffffffff", 9)), state = signed)
        assertEquals(MobileManagerHandoff.Context(account, genesis, "desk", "tablet", 3, hashes.getValue(3)), handoff.context)
        assertEquals(handoff, MobileManagerHandoff.parse(JSONObject(handoff.text)))
        val authority = open(handoff)
        assertEquals(listOf(kid, "ffffffff"), authority.keys.map { it.kid })
        assertArrayEquals(ByteArray(32) { 9 }, authority.keys[1].k)
        assertEquals(signed, authority.state)
        val saved = MobileManagerAuthority.parse(authority.json())
        assertEquals(handoff, saved.handoff)
        assertEquals(signed, saved.state)
        val ready = saved.readiness(list(), tablet.self()) as MobileManagerReadiness.Ready
        assertEquals("on", ready.mode)
        assertArrayEquals(ByteArray(32) { 7 }, ready.key!!.k)
        // No state is omitted, never null.
        val bare = open(seal(state = null))
        assertNull(bare.state)
        assertTrue(MobileManagerAuthority.parse(bare.json()).state == null)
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
        val wrongAad = MobileManagerHandoff.seal(list(), "desk", "tablet", listOf(key()), null, desk::sign) { recipient, plaintext, info, _ ->
            com.google.crypto.tink.hybrid.internal.sealManagerHandoff(recipient, plaintext, info, "other".toByteArray())
        }
        assertThrows(Exception::class.java) { open(wrongAad) }

        assertEquals(MobileManagerRequestFailure.INVALID, reason { edited { it.put("extra", 1) } })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { edited { it.getJSONObject("context").put("version", 1) } })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { edited { it.getJSONObject("context").put("seq", 0) } })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { edited { it.put("enc", handoff.enc + "A") } })
    }

    @Test fun readinessFollowsTheNewestBackupAndTheSignersOwnState() {
        fun readiness(handoff: MobileManagerHandoff, list: MobileHandoffList = list(), device: Device = tablet) =
            open(handoff).readiness(list, device.self())
        val off = open(seal(list(kids = null), keys = emptyList(), state = null)).readiness(list(kids = null), tablet.self())
        assertTrue(off is MobileManagerReadiness.Ready && off.mode == "off" && off.key == null)
        assertEquals("enabling", (readiness(seal(state = state(mode = "enabling"))) as MobileManagerReadiness.Ready).mode)
        assertSame(MobileManagerReadiness.WaitingForEncryption, readiness(seal(state = null)))
        assertSame("another manager's state", MobileManagerReadiness.WaitingForEncryption, readiness(seal(state = state(signer = phone))))
        assertSame("another kid", MobileManagerReadiness.WaitingForEncryption, readiness(seal(state = state(kid = "ffffffff"))))
        assertSame("off is not a handed state", MobileManagerReadiness.WaitingForEncryption, readiness(seal(state = state(mode = "off"))))
        assertSame("a rotated backup", MobileManagerReadiness.Stale, readiness(seal(), list(kids = listOf("ffffffff"))))
        assertEquals("signer demoted after opening", "on",
            (readiness(seal(), list(desk.info(listOf("view")), phone.info(), tablet.info())) as MobileManagerReadiness.Ready).mode)
        assertSame("target demoted", MobileManagerReadiness.Stale,
            readiness(seal(), list(desk.info(), phone.info(), tablet.info(listOf("view")))))
        assertSame("another identity", MobileManagerReadiness.Stale, readiness(seal(), device = Device("tablet", tablet.roles)))
        assertEquals(MobileManagerActivation.READY, MobileManagerActivation.of(readiness(seal())))
        assertEquals("waitingForEncryption", MobileManagerActivation.of(readiness(seal(state = null))).wire)
        assertNull(MobileManagerActivation.NOT_MANAGER.wire)
    }

    /** A list after [seq] 3 with [members]; entries up to 3 are the ones the handoffs were sealed at. */
    private fun later(vararg members: MemberInfo, kids: List<String>? = listOf(kid)) = list(*members, seq = 5, kids = kids)

    /**
     * A desk promotes the tablet and is lost: the tablet removes it. What it opened stays usable, across a relaunch: the
     * keys, and the mode verified at opening until it signs its own.
     */
    @Test fun aRemovedSignerLeavesTheOpenedKeysAndModeUsable() {
        val opened = open(seal())
        assertEquals(MobileManagerAuthority.Opened("on", kid), opened.opened)
        val relaunched = MobileManagerAuthority.parse(opened.json())
        assertEquals(opened.opened, relaunched.opened)
        val gone = later(desk.info(status = MemberStatusKind.REMOVED), phone.info(), tablet.info())
        assertEquals("opening it again would need a current signer", MobileManagerRequestFailure.REVIEW, reason { open(seal(), gone) })
        for (authority in listOf(opened, relaunched)) {
            val ready = authority.readiness(gone, tablet.self()) as MobileManagerReadiness.Ready
            assertEquals("on", ready.mode)
            assertArrayEquals(ByteArray(32) { 7 }, ready.key!!.k)
            assertEquals("its own signed state comes first", "enabling",
                (authority.readiness(gone, tablet.self(), own = "enabling") as MobileManagerReadiness.Ready).mode)
        }
    }

    @Test fun aDemotedSignerLeavesTheModeVerifiedAtOpeningAndOnlyThat() {
        val enabling = open(seal(state = state(mode = "enabling")))
        // A state that didn't verify at opening is never used, whoever manages later.
        val foreign = open(seal(state = state(signer = phone)))
        assertNull(foreign.opened)
        // While its signer manages, the handed state must still verify as what was opened.
        val edited = MobileManagerAuthority(enabling.handoff, enabling.keys, enabling.state, opened = MobileManagerAuthority.Opened("on", kid))
        assertSame(MobileManagerReadiness.WaitingForEncryption, edited.readiness(list(), tablet.self()))

        val demoted = later(desk.info(listOf("view")), phone.info(), tablet.info())
        assertEquals("enabling", (enabling.readiness(demoted, tablet.self()) as MobileManagerReadiness.Ready).mode)
        assertSame(MobileManagerReadiness.WaitingForEncryption, foreign.readiness(demoted, tablet.self()))
        assertEquals("on", (foreign.readiness(demoted, tablet.self(), own = "on") as MobileManagerReadiness.Ready).mode)
    }

    /** Past the signer, the keys stand for the list's kids by their hashes alone. */
    @Test fun aBackupKidTheOpenedKeysDontCoverIsStaleWithOrWithoutTheSigner() {
        val opened = open(seal())
        val mislabeled = open(seal(keys = listOf(AccountKey(kid, ByteArray(32) { 8 }))))
        assertSame(MobileManagerReadiness.Stale, mislabeled.readiness(list(), tablet.self(), own = "on"))
        val gone = desk.info(status = MemberStatusKind.REMOVED)
        assertTrue(opened.readiness(later(gone, phone.info(), tablet.info()), tablet.self()) is MobileManagerReadiness.Ready)
        val rotated = later(gone, phone.info(), tablet.info(), kids = listOf(MobileManagerHandoff.kid(ByteArray(32) { 9 }), kid))
        assertSame(MobileManagerReadiness.Stale, opened.readiness(rotated, tablet.self()))
        assertSame(MobileManagerReadiness.Stale, opened.readiness(rotated, tablet.self(), own = "on"))
    }

    @Test fun thisPhoneRemovedOrDemotedIsStaleEvenWithItsOwnState() {
        val opened = open(seal())
        val gone = desk.info(status = MemberStatusKind.REMOVED)
        assertTrue(opened.readiness(later(gone, phone.info(), tablet.info()), tablet.self(), own = "on") is MobileManagerReadiness.Ready)
        for (self in listOf(tablet.info(listOf("control", "view")), tablet.info(status = MemberStatusKind.REMOVED))) {
            val list = later(gone, phone.info(), self)
            assertSame(MobileManagerReadiness.Stale, opened.readiness(list, tablet.self()))
            assertSame(MobileManagerReadiness.Stale, opened.readiness(list, tablet.self(), own = "on"))
        }
    }

    @Test fun aHomePhonesSavedStateIsReadFromStandardBase64() {
        val signed = state()
        val saved = JSONObject().put("statement", java.util.Base64.getEncoder().encodeToString(signed.statement))
            .put("signature", java.util.Base64.getEncoder().encodeToString(signed.signature)).toString()
        assertEquals(signed, MobileSignedState.policy(saved))
        assertEquals(signed, MobileSignedState.parse(JSONObject(MobileManagerCoding.jcs(signed.json()))))
        val short = JSONObject(saved).put("signature", Base64.encodeToString(ByteArray(63), Base64.NO_WRAP)).toString()
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileSignedState.policy(short) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileSignedState.policy(JSONObject(saved).put("x", 1).toString()) })
    }

    @Test fun markersAreKeptPerListAndTarget() {
        assertEquals("none:none", MobileHandoffMarkers.of(null, null))
        assertEquals("h1:on", MobileHandoffMarkers.of("h1", "on"))
        val state = JSONObject()
        MobileHandoffMarkers.record(state, genesis, "tablet", "h1:none")
        MobileHandoffMarkers.record(state, genesis, "phone", "h1:on")
        assertEquals("h1:none", MobileHandoffMarkers.sealed(state, genesis, "tablet"))
        assertNull(MobileHandoffMarkers.sealed(state, "cd".repeat(32), "tablet"))
        MobileHandoffMarkers.record(state, "cd".repeat(32), "tablet", "h2:on")
        assertNull("another list starts over", MobileHandoffMarkers.sealed(state, genesis, "phone"))
    }

    // A phone restored from the Recovery Kit.

    /** [signer]'s key signs a state for any [account]. */
    private fun stateFor(account: String, signer: Device = desk, mode: String = "on", kid: String = this.kid): MobileSignedState {
        val statement = MobileManagerHandoff.stateStatement(account, mode, kid, 4)
        return MobileSignedState(statement, signer.sign(statement))
    }

    /**
     * Its Kit opened the current keys. The lost manager's signed state the Station kept counts while that manager is still
     * a current one, and this phone's own state comes first.
     */
    @Test fun aKitRestoredPhoneIsReadyFromItsKitsKeysAndACurrentManagersStationCopy() {
        for (mode in listOf("enabling", "on")) {
            val copy = state(mode = mode)
            assertEquals("desk" to copy, MobileKitAuthority.choose(mapOf("desk" to copy), list(), tablet.self()))
            val kit = MobileKitAuthority(listOf(key()), "desk", copy)
            val ready = kit.readiness(list(), tablet.self()) as MobileManagerReadiness.Ready
            assertEquals(mode, ready.mode)
            assertArrayEquals(ByteArray(32) { 7 }, ready.key!!.k)
            assertEquals("on", (kit.readiness(list(), tablet.self(), own = "on") as MobileManagerReadiness.Ready).mode)
            val relaunched = MobileKitAuthority.parse(kit.json())
            assertEquals("desk", relaunched.signer)
            assertEquals(copy, relaunched.state)
            assertEquals(mode, (relaunched.readiness(list(), tablet.self()) as MobileManagerReadiness.Ready).mode)
        }
        val off = MobileKitAuthority(emptyList(), null, null).readiness(list(kids = null), tablet.self())
        assertTrue("no k_backup: Off, with no key", off is MobileManagerReadiness.Ready && off.mode == "off" && off.key == null)
        assertEquals(MobileManagerActivation.WAITING_FOR_ENCRYPTION,
            MobileManagerActivation.of(MobileKitAuthority(listOf(key()), null, null).readiness(list(), tablet.self())))
    }

    /**
     * Nothing but a current manager's Enabling or On state for the newest kid, signed with its `auth_key`, counts.
     * Without one the phone waits, even after the manager whose copy it read is removed, unless it signed its own.
     */
    @Test fun aRemovedOrNonManagerSignerAnotherKidAccountOrOffStateNeverCounts() {
        val viewer = Device("viewer", listOf("control", "view"))
        val members = arrayOf(desk.info(), phone.info(), tablet.info(), viewer.info())
        val refused = listOf("desk" to state(mode = "off"), "desk" to state(mode = "disabling"), "desk" to state(kid = "ffffffff"),
            "desk" to stateFor("account-other"), "desk" to state(signer = Device("desk", desk.roles)),
            "viewer" to state(signer = viewer), "tablet" to state(signer = tablet))
        for ((signer, copy) in refused) {
            assertNull(signer, MobileKitAuthority.choose(mapOf(signer to copy), list(*members), tablet.self()))
            assertSame(signer, MobileManagerReadiness.WaitingForEncryption,
                MobileKitAuthority(listOf(key()), signer, copy).readiness(list(*members), tablet.self()))
        }
        assertNull(MobileKitAuthority.choose(emptyMap(), list(), tablet.self()))

        val kept = MobileKitAuthority(listOf(key()), "desk", state())
        val gone = later(desk.info(status = MemberStatusKind.REMOVED), phone.info(), tablet.info())
        assertSame("a removed signer's copy ends", MobileManagerReadiness.WaitingForEncryption, kept.readiness(gone, tablet.self()))
        assertSame("so does a demoted one's", MobileManagerReadiness.WaitingForEncryption,
            kept.readiness(later(desk.info(listOf("view")), phone.info(), tablet.info()), tablet.self()))
        assertEquals("its own signed state outlives the lost manager", "on",
            (kept.readiness(gone, tablet.self(), own = "on") as MobileManagerReadiness.Ready).mode)
    }

    @Test fun kitKeysWithoutEveryCurrentKidOrForAnotherIdentityAreStale() {
        val kit = MobileKitAuthority(listOf(key()), "desk", state())
        assertSame(MobileManagerReadiness.Stale, kit.readiness(list(), Device("tablet", tablet.roles).self()))
        assertSame(MobileManagerReadiness.Stale, kit.readiness(list(frozen = true), tablet.self(), own = "on"))
        assertSame(MobileManagerReadiness.Stale, kit.readiness(list(desk.info(), phone.info(), tablet.info(listOf("view"))),
            tablet.self(), own = "on"))
        assertSame(MobileManagerReadiness.Stale,
            MobileKitAuthority(listOf(AccountKey(kid, ByteArray(32) { 8 })), "desk", state()).readiness(list(), tablet.self(), own = "on"))
        assertSame(MobileManagerReadiness.Stale,
            kit.readiness(list(kids = listOf(MobileManagerHandoff.kid(ByteArray(32) { 9 }), kid)), tablet.self(), own = "on"))
        // A saved authority is read strictly.
        val json = kit.json()
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileKitAuthority.parse(JSONObject(json.toString()).put("extra", 1)) })
        assertEquals(MobileManagerRequestFailure.INVALID, reason { MobileKitAuthority.parse(JSONObject(json.toString()).put("state", JSONObject.NULL)) })
        kit.clear()
        assertArrayEquals(ByteArray(32), kit.keys.single().k)
    }

    /** Two managers' copies: an On state before an Enabling one, whatever their order. */
    @Test fun anOnCopyIsPreferredAndReadyFromAnySourceWins() {
        val copies = mapOf("desk" to state(mode = "enabling"), "phone" to state(signer = phone, mode = "on"))
        assertEquals("phone", MobileKitAuthority.choose(copies, list(), tablet.self())?.first)
        assertEquals("desk", MobileKitAuthority.choose(copies - "phone", list(), tablet.self())?.first)

        val ready = MobileManagerReadiness.Ready("on", null)
        assertNull(MobileManagerReadiness.best(listOf(null, null)))
        assertSame(MobileManagerReadiness.Stale, MobileManagerReadiness.best(listOf(MobileManagerReadiness.Stale, null)))
        assertSame(MobileManagerReadiness.WaitingForEncryption,
            MobileManagerReadiness.best(listOf(MobileManagerReadiness.Stale, MobileManagerReadiness.WaitingForEncryption)))
        assertSame(ready, MobileManagerReadiness.best(listOf(MobileManagerReadiness.WaitingForEncryption, ready)))
        assertSame(ready, MobileManagerReadiness.best(listOf(null, ready)))
        assertTrue(MobileManagerAuthority.restored(JSONObject().put("restore_kit", "kit").put("recovery_active", true)))
        assertFalse("joined", MobileManagerAuthority.restored(JSONObject().put("joined", true)))
        assertFalse("restore pending", MobileManagerAuthority.restored(JSONObject().put("restore_kit", "kit")))
    }

    /** One manager's copy that can't be read doesn't keep another's from counting. With none verified, the failed read is thrown. */
    @Test fun anUnreadableCopyDoesntHideAnotherAndIsThrownWhenNoneVerifies() = runBlocking {
        val copy = state(signer = phone)
        val offline = java.io.IOException("offline")
        val reads = mutableListOf<String>()
        val chosen = MobileKitAuthority.read(list(), tablet.self()) { signer ->
            reads += signer
            if (signer == "desk") throw offline
            copy
        }
        assertEquals("phone" to copy, chosen)
        assertEquals("every other current manager, never this phone", setOf("desk", "phone"), reads.toSet())
        for (other in listOf(null, state(signer = phone, mode = "off"))) {
            assertSame(offline, try {
                MobileKitAuthority.read(list(), tablet.self()) { if (it == "desk") throw offline else other }; null
            } catch (failure: java.io.IOException) { failure })
        }
        assertNull(MobileKitAuthority.read(list(), tablet.self()) { null })
        val cancelled = try {
            MobileKitAuthority.read(list(), tablet.self()) { if (it == "desk") throw CancellationException("gone") else copy }; null
        } catch (failure: CancellationException) { failure }
        assertNotNull("cancellation ends the read", cancelled)
    }

    /**
     * As activation runs for a restored phone: the Station couldn't serve the other managers' copies, but its handoff
     * makes it ready, so the failure is dropped. With nothing ready, the failure is what the phone shows.
     */
    @Test fun aRestoredPhoneFinishesFromItsHandoffWhenTheStationCopiesCantBeRead() = runBlocking {
        val offline = java.io.IOException("offline")
        val (kit, failure) = MobileKitAuthority.readKept {
            val chosen = MobileKitAuthority.read(list(), tablet.self()) { throw offline }
            MobileKitAuthority(listOf(key()), chosen?.first, chosen?.second)
        }
        assertNull(kit)
        assertSame(offline, failure)
        val handed = open(seal()).readiness(list(), tablet.self())
        val ready = MobileKitAuthority.settle(MobileManagerReadiness.best(listOf(handed, null)), failure)
        assertEquals("on", (ready as MobileManagerReadiness.Ready).mode)
        assertArrayEquals(ByteArray(32) { 7 }, ready.key!!.k)

        val keysOnly = open(seal(state = null)).readiness(list(), tablet.self())
        for (found in listOf(null, keysOnly, MobileManagerReadiness.Stale)) {
            assertSame("$found", offline, try { MobileKitAuthority.settle(found, failure); null } catch (e: java.io.IOException) { e })
            assertSame("without a failure it is what was found", found, MobileKitAuthority.settle(found, null))
        }
    }

    /**
     * As activation runs for a restored phone whose handoff can't be read: its Kit's keys and another manager's copy
     * make it ready, so that failure is dropped. With nothing ready, it is what the phone shows.
     */
    @Test fun aRestoredPhoneIsReadyFromItsKitWhenTheHandoffCantBeRead() = runBlocking {
        val down = MobileManagerHandoffStation { _, _, _ -> 500 to JSONObject() }
        val (handoff, handoffFailure) = MobileKitAuthority.readKept { down.read(genesis, "tablet") }
        assertNull(handoff)
        assertEquals(MobileManagerRequestFailure.UNAVAILABLE, (handoffFailure as MobileManagerRequestFailure).reason)
        val (kit, kitFailure) = MobileKitAuthority.readKept {
            val chosen = MobileKitAuthority.read(list(), tablet.self()) { if (it == "desk") state() else null }
            MobileKitAuthority(listOf(key()), chosen?.first, chosen?.second)
        }
        assertNull(kitFailure)
        val found = MobileManagerReadiness.best(listOf(null, kit!!.readiness(list(), tablet.self())))
        val ready = MobileKitAuthority.settle(found, handoffFailure)
        assertEquals("on", (ready as MobileManagerReadiness.Ready).mode)
        assertArrayEquals(ByteArray(32) { 7 }, ready.key!!.k)
        for (none in listOf(null, MobileManagerReadiness.WaitingForEncryption, MobileManagerReadiness.Stale)) {
            assertSame("$none", handoffFailure,
                try { MobileKitAuthority.settle(none, handoffFailure); null } catch (e: MobileManagerRequestFailure) { e })
        }
    }

    /**
     * As activation runs for a restored phone whose handoff verifies but doesn't open: its Kit's keys and another
     * manager's copy make it ready, so that failure is dropped. With nothing ready, it is what the phone shows.
     */
    @Test fun aRestoredPhoneIsReadyFromItsKitWhenTheHandoffDoesntOpen() = runBlocking {
        val handoff = seal()
        handoff.verify(list())
        val (opened, unopened) = MobileKitAuthority.readKept {
            handoff.open(list(), tablet.self(), { enc, ciphertext, info, aad -> MobileHpke.open(phone.x25519, enc, ciphertext, info, aad) })
        }
        assertNull(opened)
        assertNotNull(unopened)
        val kit = MobileKitAuthority(listOf(key()), "desk", state())
        val ready = MobileKitAuthority.settle(MobileManagerReadiness.best(listOf(null, kit.readiness(list(), tablet.self()))), unopened)
        assertEquals("on", (ready as MobileManagerReadiness.Ready).mode)
        assertSame(unopened, try { MobileKitAuthority.settle(null, unopened); null } catch (e: Exception) { e })
    }

    @Test fun aChangedContextOrCancellationEndsTheKitReadAtOnce() = runBlocking {
        val kit = MobileKitAuthority(listOf(key()), "desk", state())
        assertSame(kit, MobileKitAuthority.readKept { kit }.first)
        val refused = MobileDeviceIdentityFailure("not_manager")
        assertSame(refused, MobileKitAuthority.readKept { throw refused }.second)
        val changed = MobileDeviceIdentityFailure("context_changed")
        assertSame(changed, try { MobileKitAuthority.readKept { throw changed }; null } catch (e: MobileDeviceIdentityFailure) { e })
        val cancelled = CancellationException("gone")
        assertSame(cancelled, try { MobileKitAuthority.readKept { throw cancelled }; null } catch (e: CancellationException) { e })
    }

    /** The list facts [MobileAccountEncryption] reads; any other use fails, as there is no Rust object behind it. */
    private class KidsLog(private val account: String, private val kids: List<String>) : MembershipLog(NoHandle) {
        override fun accountId() = account
        override fun kBackup() = KBackupInfo(1uL, kids, PublicKeyData(KeyAlg.ED25519, ByteArray(32)), "ab".repeat(32))
    }

    /**
     * After a K rotation the phone's own state for the older kid no longer counts. Activation from another manager's
     * Station copy replaces it with the phone's own for the newest kid, which outlives the copy's signer. A failed save
     * leaves the state as it was.
     */
    @Test fun activationAfterARotationReplacesTheOlderKidsStateAndOutlivesTheCopysSigner() {
        val older = MobileManagerHandoff.kid(ByteArray(32) { 6 })
        val rotated = listOf(kid, older)
        val saved = JSONObject().put("account", account)
        fun encryption(kids: List<String>, inherited: String?) = MobileAccountEncryption(saved, KidsLog(account, kids),
            tablet.auth, MobileAccountEncryption.Source(kids.first(), inherited) { error("no key needed") }, tablet::sign)
        // As MobileHomeManager.ownMode reads it.
        fun own(kids: List<String>) = runCatching { encryption(kids, null).policy() }.getOrNull()?.takeIf { it.signed != null }?.mode
        assertTrue(encryption(listOf(older), "on").adopt {})
        assertEquals("on", own(listOf(older)))

        val kit = MobileKitAuthority(listOf(key(), key(older, 6)), "desk", state(mode = "enabling"))
        assertNull(own(rotated))
        val ready = kit.readiness(list(kids = rotated), tablet.self(), own(rotated)) as MobileManagerReadiness.Ready
        assertEquals("enabling", ready.mode)
        val before = JSONObject(saved.toString()).toString()
        assertThrows(IllegalStateException::class.java) { encryption(rotated, ready.mode).adopt { error("storage") } }
        assertEquals("a failed save changes nothing", before, JSONObject(saved.toString()).toString())

        // As activateManager does once ready.
        var saves = 0
        assertTrue(encryption(rotated, ready.mode).adopt { saves++ })
        assertEquals(1, saves)
        assertEquals("enabling", own(rotated))
        assertNull(own(listOf(older)))
        assertEquals(2L, saved.getLong("host_epoch"))
        assertFalse("its own state for the newest kid is kept", encryption(rotated, "on").adopt { fail("saved") })

        val gone = later(desk.info(status = MemberStatusKind.REMOVED), phone.info(), tablet.info(), kids = rotated)
        assertSame(MobileManagerReadiness.WaitingForEncryption, kit.readiness(gone, tablet.self()))
        assertEquals("its own adopted state outlives the copy's signer", "enabling",
            (kit.readiness(gone, tablet.self(), own(rotated)) as MobileManagerReadiness.Ready).mode)
    }

    @Test fun theStationKeepsEachManagersOwnSignedState() = runBlocking {
        val stored = mutableMapOf<String, String>()
        val paths = mutableListOf<String>()
        var refuse: String? = null
        fun error(code: String) = JSONObject().put("error", JSONObject().put("code", code))
        val station = MobileManagerStateStation { method, path, body ->
            paths += "$method $path"
            val signer = path.substringAfterLast('/')
            when {
                refuse != null -> 409 to error(refuse!!)
                method == "GET" -> stored[signer]?.let { 200 to JSONObject(it) } ?: (404 to error("account_state_not_found"))
                else -> {
                    assertEquals(setOf("statement", "signature"), body!!.keys().asSequence().toSet())
                    stored[signer] = body.toString(); 200 to JSONObject(body.toString())
                }
            }
        }
        val signed = state()
        assertNull(station.read(genesis, "desk"))
        assertTrue(station.publish(genesis, "desk", signed))
        assertEquals(signed, station.read(genesis, "desk"))
        val prefix = "/api/remote/v1/logs/$genesis/account-states/"
        assertEquals(listOf("GET ${prefix}desk", "PUT ${prefix}desk", "GET ${prefix}desk"), paths)
        refuse = "account_state_superseded"
        assertFalse("Station keeps a later one", station.publish(genesis, "desk", signed))
        refuse = "account_state_changed"
        assertEquals(MobileManagerRequestFailure.CHANGED, try { station.publish(genesis, "desk", signed); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
        fun replying(status: Int, reply: JSONObject) = MobileManagerStateStation { _, _, _ -> status to reply }
        assertEquals(MobileManagerRequestFailure.UNAVAILABLE, try { replying(404, JSONObject()).read(genesis, "desk"); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
        assertEquals(MobileManagerRequestFailure.INVALID, try {
            replying(200, JSONObject(state(mode = "enabling").json())).publish(genesis, "desk", signed); "none"
        } catch (failure: MobileManagerRequestFailure) { failure.reason })
        assertEquals(MobileManagerRequestFailure.INVALID, try {
            replying(200, JSONObject(signed.json()).put("extra", 1)).read(genesis, "desk"); "none"
        } catch (failure: MobileManagerRequestFailure) { failure.reason })
        assertEquals(MobileManagerRequestFailure.REVIEW, try { replying(200, JSONObject()).read(genesis, ".."); "none" }
            catch (failure: MobileManagerRequestFailure) { failure.reason })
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

        suspend fun run(marker: String, vararg targets: String) = MobileManagerHandoffs(station.station, list, "desk", marker,
            contents = { reads++; keys?.map { AccountKey(it.kid, it.k.copyOf()) }?.let { it to state() } }, sign = desk::sign,
            sealed = { MobileHandoffMarkers.sealed(markers, genesis, it) },
            record = { target, value -> MobileHandoffMarkers.record(markers, genesis, target, value) }
        ).handOff(if (targets.isEmpty()) list.otherManagers("desk") else targets.toList()) {}
    }

    @Test fun aManagerWithoutAHandoffGetsOneAndAnotherManagersIsLeftAlone() = runBlocking {
        val handoffs = Handoffs()
        handoffs.station.stored["phone"] = seal(signer = tablet, target = "phone").text
        val outcomes = handoffs.run("h1:on")
        assertEquals(mapOf("phone" to MobileHandoffOutcome.PRESENT, "tablet" to MobileHandoffOutcome.SENT), outcomes)
        assertEquals(listOf("GET phone", "GET tablet", "PUT tablet"), handoffs.station.calls)
        assertEquals(1, handoffs.reads)
        val sent = MobileManagerHandoff.parse(JSONObject(handoffs.station.stored.getValue("tablet")))
        assertEquals(1, open(sent).keys.size)
        assertEquals("h1:on", MobileHandoffMarkers.sealed(handoffs.markers, genesis, "tablet"))
        assertNull(MobileHandoffMarkers.sealed(handoffs.markers, genesis, "phone"))
        // Non-managers and this phone itself are never handed off to.
        assertEquals(emptyMap<String, MobileHandoffOutcome>(), handoffs.run("h1:on", "desk", "nobody"))
    }

    @Test fun thisPhonesOwnHandoffIsResealedOnlyWhenItsMarkerChanges() = runBlocking {
        val handoffs = Handoffs()
        assertEquals(MobileHandoffOutcome.SENT, handoffs.run("h1:none", "tablet")["tablet"])
        val first = handoffs.station.stored.getValue("tablet")
        assertEquals(MobileHandoffOutcome.PRESENT, handoffs.run("h1:none", "tablet")["tablet"])
        assertEquals(first, handoffs.station.stored.getValue("tablet"))
        // The owner turned encryption on: the state goes now.
        assertEquals(MobileHandoffOutcome.SENT, handoffs.run("h1:on", "tablet")["tablet"])
        assertNotEquals(first, handoffs.station.stored.getValue("tablet"))
        // A missing record (as after reinstalling) reseals once.
        handoffs.markers.remove(MobileHandoffMarkers.KEY)
        assertEquals(MobileHandoffOutcome.SENT, handoffs.run("h1:on", "tablet")["tablet"])
        assertEquals(MobileHandoffOutcome.PRESENT, handoffs.run("h1:on", "tablet")["tablet"])
    }

    @Test fun aPhoneMissingACurrentKeySendsNothing() = runBlocking {
        val handoffs = Handoffs(keys = null)
        assertEquals(mapOf("phone" to MobileHandoffOutcome.NO_KEYS), handoffs.run("h1:on"))
        assertEquals(listOf("GET phone"), handoffs.station.calls)
        assertFalse(handoffs.markers.has(MobileHandoffMarkers.KEY))
    }

    @Test fun keysAreClearedAfterSealing() = runBlocking {
        val held = listOf(key())
        MobileManagerHandoffs(FakeStation().station, list(), "desk", "h1:on", contents = { held to null }, sign = desk::sign,
            sealed = { null }, record = { _, _ -> }).handOff(listOf("tablet")) {}
        assertArrayEquals(ByteArray(32), held.single().k)
    }

    @Test fun aConflictKeepsTheNewerHandoffAndAMissingOneMeansTheListMoved() = runBlocking {
        val handoffs = Handoffs()
        handoffs.station.conflict = { handoffs.station.stored["tablet"] = seal(signer = phone).text }
        assertEquals(MobileHandoffOutcome.PRESENT, handoffs.run("h1:on", "tablet")["tablet"])
        assertEquals(listOf("GET tablet", "PUT tablet", "GET tablet"), handoffs.station.calls)
        assertNull("not recorded as this phone's", MobileHandoffMarkers.sealed(handoffs.markers, genesis, "tablet"))
        val moved = Handoffs()
        moved.station.conflict = {}
        assertEquals(MobileManagerRequestFailure.CHANGED, try { moved.run("h1:on", "tablet"); "none" }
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
        { enc, ciphertext, info, aad -> MobileHpke.open(device.x25519, enc, ciphertext, info, aad) }, bridgeHost)

    @Test fun aHandoffCarriesItsBridgeUntilTheCustodianTakesIt() {
        val bridges = listOf(bridge("h1"), bridge("h2", 6))
        val authority = openBridged(MobileManagerHandoff.seal(list(), "desk", "tablet", listOf(key()), state(), desk::sign, bridges))
        assertEquals(bridges, authority.custody)
        val saved = MobileManagerAuthority.parse(authority.json())
        assertEquals(bridges, saved.custody)
        assertEquals(1, saved.keys.size)
        val taken = MobileManagerAuthority.parse(saved.withoutCustody().json())
        assertTrue(taken.custody.isEmpty())
        assertEquals(saved.handoff, taken.handoff)
        assertEquals(saved.state, taken.state)
        assertTrue(open(seal()).custody.isEmpty())
    }

    @Test fun aBridgeTheTargetCantCarryNeverOpens() {
        fun sealed(vararg bridges: MobileCustodyBridge) =
            MobileManagerHandoff.seal(list(), "desk", "tablet", listOf(key()), null, desk::sign, bridges.toList())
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
        MobileManagerHandoffs(station.station, list(), "desk", "h1:on", contents = { listOf(key()) to state() }, sign = desk::sign,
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
        MobileManagerHandoffs(FakeStation().station, list(), "desk", "h1:on", contents = { null }, sign = desk::sign,
            sealed = { null }, record = { _, _ -> }, handover = { unread++; handing }, host = bridgeHost).handOff(listOf("tablet")) {}
        assertEquals(0, unread)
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
        val waiting = MobileManagerAccessText.of(MobileManagerActivation.WAITING_FOR_ENCRYPTION, restored = true)
        assertEquals("This phone was restored from your Recovery Kit. To pair an Atem, it needs your account's encryption " +
            "setting from another manager. Open Astation on another manager, then check again here.", waiting.detail)
        assertEquals("Check again", waiting.primary)
        assertEquals("The account keys changed. Check again here.",
            MobileManagerAccessText.of(MobileManagerActivation.STALE_HANDOFF, restored = true).detail)
        assertEquals("Your manager approved this phone. Finishing manager setup...",
            MobileManagerAccessText.of(MobileManagerAccessState.Approved) { "" }.detail)
        assertTrue(MobileManagerAccessText.of(MobileManagerActivation.WAITING_FOR_ENCRYPTION).detail
            .startsWith("This phone is a manager. To pair an Atem, turn on encryption"))
    }
}
