import AstationRemote
import Foundation

typealias AtemMigrationError = AstationRemote.AtemMigrationError
typealias AtemMigrationCompletion = AstationRemote.AtemMigrationCompletion

extension AtemMigrationCompletion {
    func verifyKey(_ key: AccountDataKey?) throws { try verifyKey(id: key?.kid, bytes: key?.key) }
}

struct AtemAcceptedMigration: Codable, Equatable {
    let completion: AtemSignedWire
    let pin: AtemDevicePin
    let verificationEpoch: UInt64
    let signingPublicKey: Data
    let route: AtemVerificationRoute
}

struct AtemEncryptionMigration: Codable, Equatable {
    let target: String
    let kid: String
    let startEpoch: UInt64
    var accepted: AtemAcceptedMigration?
    var finalState: AtemSignedWire?

    init(state: AtemAccountState) {
        target = state.mode == "enabling" ? "on" : "off"
        kid = state.kid ?? ""
        startEpoch = state.epoch
    }

    func validate(account: String, state: AtemAccountState, signingPublicKey: Data) throws {
        guard ["on", "off"].contains(target), AtemStatementReader.validKid(kid), startEpoch <= state.epoch else {
            throw AtemIdentityError.invalidStoredIdentity
        }
        if let finalState {
            let fields = try AtemStatementReader.fields(finalState.statement, label: "atem-account-state-v1", count: 6)
            guard state.mode == target, state.kid == (target == "off" ? nil : kid),
                  fields[1] == Data(account.utf8), try AtemStatementReader.number(fields[2]) == 1,
                  fields[3] == Data(target.utf8), fields[4] == Data((target == "off" ? "" : kid).utf8),
                  try AtemStatementReader.number(fields[5]) >= startEpoch,
                  try AtemStatementReader.number(fields[5]) <= state.epoch,
                  AtemE2ECrypto.verifyP256Signature(finalState.signature, message: finalState.statement, publicKey: signingPublicKey) else {
                throw AtemIdentityError.invalidStoredIdentity
            }
        } else if state.mode != (target == "on" ? "enabling" : "disabling") || state.kid != kid {
            throw AtemIdentityError.invalidStoredIdentity
        }
        if let accepted {
            let report = try AtemMigrationCompletion(accepted.completion)
            guard accepted.pin.account == account, report.account == account,
                  report.deviceId == accepted.route.deviceId, report.kid == kid, report.target == target,
                  report.stateEpoch >= startEpoch, report.stateEpoch >= accepted.verificationEpoch,
                  report.stateEpoch <= state.epoch else {
                throw AtemIdentityError.invalidStoredIdentity
            }
            try AtemStatementReader.verify(accepted.completion, publicKey: accepted.pin.deviceSignPub)
        }
    }
}

struct AtemMigrationCommit {
    let account: String
    let target: String
    let kid: String
    let signedState: AtemSignedWire
}
