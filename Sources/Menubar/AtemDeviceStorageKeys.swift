import Foundation
import AstationRemote

typealias AtemHeldStorageKey = AstationRemote.AtemHeldStorageKey
typealias AtemPendingStorageKey = AstationRemote.AtemPendingStorageKey
typealias AtemDeviceStorageKeys = AstationRemote.AtemDeviceStorageKeys

struct AtemUnlockAuthorization {
    let wire: AtemUnlockRequestWire
    let request: AtemUnlockRequest
    let pin: AtemDevicePin
    let signingPublicKey: Data
    let lastUnlock: UInt64?
}

struct AtemStorageKeyStatus: Equatable {
    let currentKid: String?
    let pendingKid: String?
    let lastUnlock: UInt64?
}
