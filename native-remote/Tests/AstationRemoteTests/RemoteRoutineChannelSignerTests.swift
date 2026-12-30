import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
private final class RoutineSignerHarness {
    var now: UInt64 = 100
    var active = true
    var current = true
    var accepted = true
    var confirmations = 0
    var signed: [SignRequest] = []
    var confirmation: (() async -> Bool)?
    var foregroundWait: (() async throws -> Void)?
    var foregroundStages: [RemoteOwnerAuthenticationStage] = []
    var signError: Error?
    lazy var signer = RemoteRoutineChannelSigner(keyID: "device-key", now: { [unowned self] in now },
        active: { [unowned self] in active },
        waitForForeground: { [unowned self] stage in
            foregroundStages.append(stage)
            try await foregroundWait?()
        }, confirm: { [unowned self] in
            confirmations += 1
            return await confirmation?() ?? accepted
        }, sign: { [unowned self] request in
            if let signError { throw signError }
            signed.append(request)
            return Data("signature".utf8)
        })
    func request(_ hash: UInt8 = 1) -> SignRequest {
        SignRequest(keyId: "device-key", purpose: .channel, freshConfirmation: false,
            label: "atem-ch1-client-sig-v1", input: signingInput(label: .channelClient, payload: Data(repeating: hash, count: 32)), bodyJson: nil)
    }
    func sign(_ request: SignRequest? = nil) async throws -> Data {
        try await signer.sign(request ?? self.request(), isCurrent: { current })
    }
}

/// The error a quiet preparation gives, or nil when it may sign.
@MainActor
private func quietly(_ signer: RemoteRoutineChannelSigner) async -> RemoteOwnerAuthenticationError? {
    do { try await signer.prepare(isCurrent: { true }, quietly: true); return nil }
    catch { return error as? RemoteOwnerAuthenticationError ?? .invalidated }
}

final class RemoteRoutineChannelSignerTests: XCTestCase {
    /// An agent channel's signer and the custodian's share one confirmation: either one's covers the other's quiet
    /// opens for under five minutes, and invalidating or ending it asks again. A signer that doesn't share it never
    /// benefits.
    @MainActor
    func testSignersSharingAConfirmationAreCoveredByEithersForUnderFiveMinutes() async throws {
        var now: UInt64 = 100, prompts = 0
        let shared = RemoteRoutineConfirmation()
        func signer(_ confirmation: RemoteRoutineConfirmation) -> RemoteRoutineChannelSigner {
            RemoteRoutineChannelSigner(keyID: "device-key", now: { now }, active: { true }, confirmation: confirmation,
                confirm: { prompts += 1; return true }, sign: { _ in Data("signature".utf8) })
        }
        let agent = signer(shared), custody = signer(shared), other = signer(RemoteRoutineConfirmation())
        let unconfirmed = await quietly(custody)
        XCTAssertEqual(unconfirmed, .expired)
        try await agent.prepare(isCurrent: { true })
        now += 299_999
        let covered = await quietly(custody)
        XCTAssertNil(covered)
        _ = try await custody.sign(RoutineSignerHarness().request(), isCurrent: { true }, quietly: true)
        let unshared = await quietly(other)
        XCTAssertEqual(unshared, .expired)
        now += 1
        let expired = await quietly(custody)
        XCTAssertEqual(expired, .expired)
        try await custody.prepare(isCurrent: { true })
        let agentCovered = await quietly(agent)
        XCTAssertNil(agentCovered)
        custody.invalidate()
        let locked = await quietly(agent)
        XCTAssertEqual(locked, .expired)
        try await agent.prepare(isCurrent: { true })
        shared.end()
        let ended = await quietly(custody)
        XCTAssertEqual(ended, .expired)
        XCTAssertEqual(prompts, 3)
    }

    /// A phone's counts while the app is in front and for under 15 minutes after it left. Nothing signs meanwhile.
    @MainActor
    func testAPhonesConfirmationStaysInFrontAndForUnderFifteenMinutesAway() async throws {
        var now: UInt64 = 100, inFront = true, prompts = 0
        let shared = RemoteRoutineConfirmation(onPhone: true)
        let signer = RemoteRoutineChannelSigner(keyID: "device-key", now: { now }, active: { inFront }, confirmation: shared,
            confirm: { prompts += 1; return true }, sign: { _ in Data("signature".utf8) })
        try await signer.prepare(isCurrent: { true })
        now += 3_600_000
        let hourLater = await quietly(signer)
        XCTAssertNil(hourLater)

        func leave(for time: UInt64) async {
            shared.left(at: now); inFront = false
            now += time - 1
            let away = await quietly(signer)
            XCTAssertEqual(away, .notForeground)
            // Locking it on the way is part of the same time away.
            shared.left(at: now)
            now += 1; inFront = true
            shared.cameBack(at: now)
        }
        await leave(for: 899_999)
        try await signer.prepare(isCurrent: { true })
        await leave(for: 899_999)
        try await signer.prepare(isCurrent: { true })
        XCTAssertEqual(prompts, 1, "each time away counts by itself")
        await leave(for: 900_000)
        let tooLong = await quietly(signer)
        XCTAssertEqual(tooLong, .expired)
        try await signer.prepare(isCurrent: { true })
        XCTAssertEqual(prompts, 2)
        shared.end()
        let ended = await quietly(signer)
        XCTAssertEqual(ended, .expired)
    }

    /// Several hosts opened together ask the owner once, whatever the answer. A prompt from before a lock is nobody's
    /// answer any more.
    @MainActor
    func testSignersThatNeedAConfirmationTogetherShareOnePrompt() async throws {
        var now: UInt64 = 100, answers: [CheckedContinuation<Bool, Never>] = [], prompts = 0
        let shared = RemoteRoutineConfirmation()
        func signer() -> RemoteRoutineChannelSigner {
            RemoteRoutineChannelSigner(keyID: "device-key", now: { now }, active: { true }, confirmation: shared,
                confirm: { prompts += 1; return await withCheckedContinuation { answers.append($0) } },
                sign: { _ in Data("signature".utf8) })
        }
        func prepare(_ current: @escaping () -> Bool = { true }) -> Task<RemoteOwnerAuthenticationError?, Never> {
            let signer = signer()
            return Task {
                do { try await signer.prepare(isCurrent: current); return nil }
                catch { return error as? RemoteOwnerAuthenticationError ?? .invalidated }
            }
        }
        func settle() async { for _ in 0..<20 { await Task.yield() } }
        func results(_ tasks: [Task<RemoteOwnerAuthenticationError?, Never>]) async -> [RemoteOwnerAuthenticationError?] {
            var out: [RemoteOwnerAuthenticationError?] = []
            for task in tasks { out.append(await task.value) }
            return out
        }

        let refused = [prepare(), prepare(), prepare()]
        await settle()
        XCTAssertEqual(prompts, 1)
        answers.removeFirst().resume(returning: false)
        let declined = await results(refused)
        XCTAssertEqual(declined, [.denied, .denied, .denied])

        // Asked again later, with one host closed while the owner is asked: the others still connect.
        var open = true
        let allowed = [prepare({ open }), prepare(), prepare()]
        await settle()
        XCTAssertEqual(prompts, 2)
        open = false
        now += 5
        answers.removeFirst().resume(returning: true)
        let accepted = await results(allowed)
        XCTAssertEqual(accepted, [.staleContext, nil, nil])
        let covered = await quietly(signer())
        XCTAssertNil(covered)

        shared.end()
        let before = prepare()
        await settle()
        shared.end()
        let after = prepare()
        await settle()
        XCTAssertEqual(prompts, 4, "the lock ended the first prompt")
        answers.removeFirst().resume(returning: true)
        let fenced = await before.value
        XCTAssertEqual(fenced, .invalidated)
        let uncovered = await quietly(signer())
        XCTAssertEqual(uncovered, .expired)
        answers.removeFirst().resume(returning: true)
        let fresh = await after.value
        XCTAssertNil(fresh)
    }

    /// An unlock's handshake is signed with nobody asked. It never counts as the owner's confirmation, and neither
    /// needs, starts, extends nor ends one.
    @MainActor
    func testAnUnlocksHandshakeAsksNobodyAndNeverMovesTheConfirmation() async throws {
        let h = RoutineSignerHarness()
        func unlock() throws { _ = try h.signer.signForUnlock(h.request(), isCurrent: { h.current }) }
        try unlock()
        XCTAssertEqual(h.signed.count, 1)
        let unconfirmed = await quietly(h.signer)
        XCTAssertEqual(unconfirmed, .expired, "it started none")

        try await h.signer.prepare(isCurrent: { true })
        h.now += 299_999
        try unlock()
        let covered = await quietly(h.signer)
        XCTAssertNil(covered, "it ended none")
        h.now += 1
        try unlock()
        let expired = await quietly(h.signer)
        XCTAssertEqual(expired, .expired, "it extended none")
        XCTAssertEqual(h.confirmations, 1)
        XCTAssertEqual(h.signed.count, 3)

        h.active = false
        XCTAssertThrowsError(try unlock()) { XCTAssertEqual($0 as? RemoteOwnerAuthenticationError, .notForeground) }
        h.active = true
        h.current = false
        XCTAssertThrowsError(try unlock()) { XCTAssertEqual($0 as? RemoteOwnerAuthenticationError, .staleContext) }
        h.current = true
        var other = h.request()
        other.keyId = "other"
        XCTAssertThrowsError(try h.signer.signForUnlock(other, isCurrent: { true }))
        var membership = h.request()
        membership.purpose = .enroll
        XCTAssertThrowsError(try h.signer.signForUnlock(membership, isCurrent: { true }))
        XCTAssertEqual([h.signed.count, h.confirmations], [3, 1])
    }

    /// The Wraith case: the owner's confirmation for a host's agents lets the custodian answer a key need on a quiet
    /// unlock channel, until lock or background ends it. Another enrollment's confirmation doesn't count.
    @MainActor
    func testAPhonesAgentChannelConfirmationLetsItsQuietUnlockChannelOpen() async throws {
        let device = DeviceIdentityFixture(), station = "https://station.agora.build"
        let http = try RemoteRecoveryHTTP(relayURL: station, configuration: .ephemeral, accessToken: { "token" })
        func enrollment() throws -> RemotePhoneEnrollment {
            RemotePhoneEnrollment(issuer: "https://auth.dev.agora.build", owner: "account-a", station: station, transport: http,
                identity: try device.load(account: "account-a"), read: { nil }, write: { _ in },
                now: { HostClock(wallMs: 1_793_100_000_000, monoMs: 10, bootId: "routine-test") })
        }
        let phone = try enrollment(), other = try enrollment()
        var custodyPrompts = 0
        let custody = phone.custodySigner(active: { true }, confirm: { custodyPrompts += 1; return true })
        let unconfirmed = await quietly(custody)
        XCTAssertEqual(unconfirmed, .expired)
        try await phone.agentSigner(current: { true }, confirm: { true }).prepare(isCurrent: { true })
        let covered = await quietly(custody)
        XCTAssertNil(covered)
        let elsewhere = await quietly(other.custodySigner(active: { true }, confirm: { true }))
        XCTAssertEqual(elsewhere, .expired)
        phone.channelConfirmation.end()
        let ended = await quietly(custody)
        XCTAssertEqual(ended, .expired)
        XCTAssertEqual(custodyPrompts, 0)
    }

    @MainActor
    func testActivationMayFinishBeforePromptAndAfterSuccessfulSystemAuthentication() async throws {
        let h = RoutineSignerHarness()
        h.active = false
        var waits = 0
        h.foregroundWait = {
            waits += 1
            XCTAssertTrue(h.signed.isEmpty)
            h.active = true
        }
        h.confirmation = { h.active = false; h.signer.clearReuse(); return true }
        try await h.signer.prepare(isCurrent: { h.current })
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(h.foregroundStages, [.beforeConfirmation, .afterConfirmation])
        XCTAssertEqual(h.confirmations, 1)
        XCTAssertTrue(h.signed.isEmpty)
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 1)
    }

    @MainActor
    func testOnlyCurrentSuccessfulConfirmationMayRequestFocusRestoration() async throws {
        for outcome in ["denied", "locked", "stale", "cancelled"] {
            let h = RoutineSignerHarness()
            let prompted = expectation(description: "Owner confirmation")
            var answer: CheckedContinuation<Bool, Never>?
            h.confirmation = { await withCheckedContinuation { answer = $0; prompted.fulfill() } }
            let task = Task { try await h.sign() }
            await fulfillment(of: [prompted], timeout: 1)
            h.active = false
            if outcome == "locked" { h.signer.invalidate() }
            if outcome == "stale" { h.current = false }
            if outcome == "cancelled" { task.cancel() }
            try XCTUnwrap(answer).resume(returning: outcome != "denied")
            do { _ = try await task.value; XCTFail("Invalid confirmation succeeded: \(outcome)") } catch { }
            XCTAssertTrue(h.foregroundStages.isEmpty, "No focus restoration after \(outcome)")
            XCTAssertTrue(h.signed.isEmpty)
        }
    }

    @MainActor
    func testForegroundWaitCannotExtendConfirmationOrBypassFences() async throws {
        for outcome in ["expired", "locked", "stale", "cancelled"] {
            let h = RoutineSignerHarness()
            let waiting = expectation(description: "Waiting for activation")
            var restore: CheckedContinuation<Void, Never>?
            h.confirmation = { h.active = false; return true }
            h.foregroundWait = { await withCheckedContinuation { restore = $0; waiting.fulfill() } }
            let task = Task { try await h.sign() }
            await fulfillment(of: [waiting], timeout: 1)
            switch outcome {
            case "expired": h.now += 300_000
            case "locked": h.signer.invalidate()
            case "stale": h.current = false
            default: task.cancel()
            }
            h.active = true
            try XCTUnwrap(restore).resume()
            do { _ = try await task.value; XCTFail("Foreground wait bypassed \(outcome)") } catch { }
            XCTAssertTrue(h.signed.isEmpty)
            h.current = true; h.confirmation = nil; h.foregroundWait = nil
            _ = try await h.sign()
            XCTAssertEqual(h.confirmations, 2, "Fenced confirmation cannot be reused")
        }
    }

    @MainActor
    func testSystemAuthenticationFocusChangeDoesNotDiscardFreshForegroundConfirmation() async throws {
        let h = RoutineSignerHarness()
        h.confirmation = {
            h.active = false
            h.signer.clearReuse()
            h.active = true
            return true
        }
        try await h.signer.prepare(isCurrent: { h.current })
        XCTAssertTrue(h.signed.isEmpty)
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 1)
        h.active = false; h.signer.clearReuse(); h.active = true
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 2, "Background always clears a completed confirmation's reuse")
    }

    @MainActor
    func testSuccessfulPromptWhileStillBackgroundCannotAuthorizeOrBeReused() async throws {
        let h = RoutineSignerHarness()
        h.confirmation = { h.active = false; h.signer.clearReuse(); return true }
        do { try await h.signer.prepare(isCurrent: { h.current }); XCTFail("Background confirmation accepted") }
        catch { XCTAssertEqual(error as? RemoteOwnerAuthenticationError, .notForeground) }
        XCTAssertTrue(h.signed.isEmpty)
        h.active = true; h.confirmation = nil
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 2)
    }

    @MainActor
    func testPreparationCanOutlastTheHandshakeWindowWithoutSigningAnything() async throws {
        let h = RoutineSignerHarness()
        h.confirmation = { h.now += 20_000; return true }
        try await h.signer.prepare(isCurrent: { h.current })
        XCTAssertEqual(h.confirmations, 1)
        XCTAssertTrue(h.signed.isEmpty)
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 1)
        XCTAssertEqual(h.signed.count, 1)
        var membership = h.request(); membership.purpose = .enroll
        do { _ = try await h.sign(membership); XCTFail("Preparation authorized membership signing") } catch { }
        XCTAssertEqual(h.signed.count, 1)
    }

    @MainActor
    func testCancelledOrStalePreparationCannotLeaveReusableConfirmation() async throws {
        for cancelled in [false, true] {
            let h = RoutineSignerHarness()
            let prompted = expectation(description: "Owner prompt")
            var answer: CheckedContinuation<Bool, Never>?
            h.confirmation = {
                await withCheckedContinuation { answer = $0; prompted.fulfill() }
            }
            let task = Task { try await h.signer.prepare(isCurrent: { h.current }) }
            await fulfillment(of: [prompted], timeout: 1)
            if cancelled { task.cancel() } else { h.current = false }
            try XCTUnwrap(answer).resume(returning: true)
            do { try await task.value; XCTFail("Fenced preparation succeeded") } catch { }
            XCTAssertTrue(h.signed.isEmpty)
            h.current = true; h.confirmation = nil
            _ = try await h.sign()
            XCTAssertEqual(h.confirmations, 2)
        }
    }

    @MainActor
    func testOneConfirmationCoversRoutineTranscriptsForLessThanFiveMinutesOnly() async throws {
        let h = RoutineSignerHarness()
        _ = try await h.sign()
        h.now += 299_999
        _ = try await h.sign(h.request(2))
        XCTAssertEqual(h.confirmations, 1)
        h.now += 1
        _ = try await h.sign(h.request(3))
        XCTAssertEqual(h.confirmations, 2)
        XCTAssertEqual(h.signed.count, 3)
    }

    @MainActor
    func testConcurrentCallsShareTheConfirmationWithoutExtendingItsWindow() async throws {
        let h = RoutineSignerHarness()
        var answer: CheckedContinuation<Bool, Never>?
        h.confirmation = { await withCheckedContinuation { answer = $0 } }
        let a = Task { try await h.sign() }
        let b = Task { try await h.sign(h.request(2)) }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(h.confirmations, 1)
        try XCTUnwrap(answer).resume(returning: true)
        _ = try await a.value; _ = try await b.value
        XCTAssertEqual(h.signed.count, 2)
        h.confirmation = nil
        h.now += 300_000
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 2)
    }

    @MainActor
    func testInvalidationFencesAnOutstandingConfirmationAndDoesNotRestoreReuse() async throws {
        let h = RoutineSignerHarness()
        var answer: CheckedContinuation<Bool, Never>?
        h.confirmation = { await withCheckedContinuation { answer = $0 } }
        let task = Task { try await h.sign() }
        for _ in 0..<10 { await Task.yield() }
        h.signer.invalidate()
        try XCTUnwrap(answer).resume(returning: true)
        do { _ = try await task.value; XCTFail("Late confirmation signed") } catch { }
        XCTAssertTrue(h.signed.isEmpty)
        h.confirmation = nil
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 2)
    }

    @MainActor
    func testBackgroundStaleRouteAndCancellationFenceSigningAfterOwnerPrompt() async throws {
        for outcome in ["background", "stale", "cancel"] {
            let h = RoutineSignerHarness()
            var answer: CheckedContinuation<Bool, Never>?
            h.confirmation = { await withCheckedContinuation { answer = $0 } }
            let task = Task { try await h.sign() }
            for _ in 0..<10 { await Task.yield() }
            if outcome == "background" { h.active = false }
            if outcome == "stale" { h.current = false }
            if outcome == "cancel" { task.cancel() }
            try XCTUnwrap(answer).resume(returning: true)
            do { _ = try await task.value; XCTFail("Fenced signing: \(outcome)") } catch { }
            XCTAssertTrue(h.signed.isEmpty)
        }
    }

    @MainActor
    func testMalformedOrOtherPurposeRequestsNeverPromptOrUseThePrimitive() async throws {
        let h = RoutineSignerHarness()
        let original = h.request()
        var invalid: [SignRequest] = []
        var wrong = original; wrong.keyId = "other"; invalid.append(wrong)
        wrong = original; wrong.purpose = .enroll; invalid.append(wrong)
        wrong = original; wrong.freshConfirmation = true; invalid.append(wrong)
        wrong = original; wrong.label = "atem-membership-entry-v1"; invalid.append(wrong)
        wrong = original; wrong.bodyJson = "{}"; invalid.append(wrong)
        wrong = original; wrong.input = signingInput(label: .channelHost, payload: Data(repeating: 1, count: 32)); invalid.append(wrong)
        wrong = original; wrong.input.append(0); invalid.append(wrong)
        for request in invalid {
            do { _ = try await h.sign(request); XCTFail("Invalid signing request accepted") } catch { }
        }
        XCTAssertEqual(h.confirmations, 0)
        XCTAssertTrue(h.signed.isEmpty)
    }

    @MainActor
    func testDenialSigningFailureAndClockRegressionRequireConfirmationAgain() async throws {
        let h = RoutineSignerHarness()
        h.accepted = false
        do { _ = try await h.sign(); XCTFail("Denied signature") } catch { }
        h.accepted = true
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 2)
        h.signError = RemoteChannelError.invalidInput
        do { _ = try await h.sign(); XCTFail("Broken key signed") } catch { }
        h.signError = nil
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 3)
        h.now = 50
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 4)
        XCTAssertEqual(h.signed.count, 3)
    }

    @MainActor
    func testAStaleCompletionCannotLeaveAnExpiredPromptCachedAndBackgroundClearsReuse() async throws {
        let h = RoutineSignerHarness()
        h.confirmation = { h.current = false; return true }
        do { _ = try await h.sign(); XCTFail("Stale route signed") } catch { }
        h.current = true
        h.now += 300_000
        h.confirmation = nil
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 2)
        h.active = false
        do { _ = try await h.sign(); XCTFail("Background signed") } catch { }
        h.active = true
        _ = try await h.sign()
        XCTAssertEqual(h.confirmations, 3)
    }
}
