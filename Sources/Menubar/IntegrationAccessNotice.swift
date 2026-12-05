import Foundation

enum IntegrationAccessNotice {
    private static let builtInOrigins: Set<String> = [
        "https://station.agora.build", "https://station-dev.agora.build"
    ]

    static func operatorName(stationOrigin: String) -> String {
        builtInOrigins.contains(stationOrigin) ? "Agora.Build" : "The operator of \(stationOrigin)"
    }

    static func mailboxDisclosure(stationOrigin: String) -> String? {
        guard builtInOrigins.contains(stationOrigin) else { return nil }
        return "On the built-in Station, Agora.Build's server stores the sealed messages your hosts send each other for up to 24 hours. " +
            "It can't read or change them. It can see which of your hosts exchange messages, and when, but not what they say."
    }

    static func disclosure(stationOrigin: String) -> String {
        let integration = "\(operatorName(stationOrigin: stationOrigin)) can read and process the agent content permitted by this integration. This grants no access to your vault or saved credentials."
        return [integration, mailboxDisclosure(stationOrigin: stationOrigin)].compactMap { $0 }.joined(separator: "\n\n")
    }

    static func ownerAuthenticationReason(stationOrigin: String) -> String {
        "approve agent access on \(stationOrigin). \(operatorName(stationOrigin: stationOrigin)) can read and process the permitted agent content"
    }
}
