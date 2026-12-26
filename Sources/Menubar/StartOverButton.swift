import SwiftUI

/// Under why no device can open the account's saved credentials any more: one question, then `start`, which the owner
/// confirms with Touch ID.
struct StartOverButton: View {
    let busy: Bool
    let start: () -> Void
    @State private var asking = false

    static let question = "Start over with credentials?"
    static let consequence = "The saved ones can’t be opened any more and are deleted. Hosts get new keys by themselves. "
        + "Enter your credentials again, and tick your connections again."

    var body: some View {
        Button("Start Over…") { asking = true }
            .disabled(busy)
            .alert(Self.question, isPresented: $asking) {
                Button("Start Over", role: .destructive, action: start)
                Button("Cancel", role: .cancel) {}
            } message: { Text(Self.consequence) }
    }
}
