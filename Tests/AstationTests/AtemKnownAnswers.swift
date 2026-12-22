import Foundation

// Atem PR #38, bd77a4b6: src/memory/kat_tests.rs known-answer fixtures.
enum AtemKnownAnswers {
    static let account = "acct-1"
    static let deviceId = "dev-1"
    static let kid = "0123abcd"
    static let devicePub = "7b4e909bbe7ffe44c465a220037d608ee35897d31ef972f07f74892cb0f73f13"
    static let deviceSignPub = "a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0"
    static let unlockAuthPub = "17cb79fb2b4120f2b1ec65e4198d6e08b28e813feb01e4a400839b85e18080ce"
    static let signPub = "0457e977f6db7e33c3fe7acf2842ed987009caf56d458682fca447b7d3d762ab34c5ab3770ba573bdff5414065640ffb5b346dfa84dec4db4d68e5f59cc471c2ec"
    static let encPub = "219e4d800da968d2a5fcb009c784f4746c7138edb9ee4844b739e830b05cf424"
    static let recoverySignPub = "c853ad0f0cd2b619aea92ceec4fd56a24d6499d584ce79257e45cfd8139b60a7"
    static let encSample = "000000046174656d00000000000000020102"
    static let commitment = "24763549320fde4498bc72c2cf8b6bb6deb3df3911e611a762d912d0c5a8be05"
    static let safetyCode = "MN3H-A74N-FJE4"
    static let transcript = "101b660209618c9130060c9cb737e9647b8ec0ab826684009427bd9cbabcec5f"
    static let deviceVerified = "000000176174656d2d6465766963652d76657269666965642d763100000006616363742d31000000080000000000000001000000056465762d31000000207b4e909bbe7ffe44c465a220037d608ee35897d31ef972f07f74892cb0f73f1300000020a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f00000002017cb79fb2b4120f2b1ec65e4198d6e08b28e813feb01e4a400839b85e18080ce00000020101b660209618c9130060c9cb737e9647b8ec0ab826684009427bd9cbabcec5f000000080000000000000001"
    static let deviceVerifiedSignature = "fff634a2bd4621e42ec788123d0222e3bbda96705baf2ac0d210fcd76e0b05d930d0781c1d133ae5b99a0aeaad5546c4e5c53502a1557c2cc295594be900bf9f"

    static func bytes(_ hex: String) -> Data {
        let raw = Array(hex.utf8)
        return Data(stride(from: 0, to: raw.count, by: 2).map {
            UInt8(String(decoding: raw[$0..<$0 + 2], as: UTF8.self), radix: 16)!
        })
    }
}
