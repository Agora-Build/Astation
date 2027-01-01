import Cocoa
import Combine
import SwiftUI

/// A page of Settings about the account. Signed out, it shows only the card.
@MainActor
final class AccountPage: NSViewController {
    /// The pages, with what each shows.
    static let sees = ["connections": "your connections", "agent-tools": "your agent tools", "integrations": "your integrations",
        "credentials": "your credentials", "security": "your devices"]
    private let page: NSViewController
    private let card: () -> NSViewController
    private let hubManager: AstationHubManager
    private var signedOut: AnyCancellable?

    init(_ page: NSViewController, sees: String, hubManager: AstationHubManager, signIn: @escaping @MainActor () -> Void) {
        self.page = page
        self.hubManager = hubManager
        card = {
            let card = NSHostingController(rootView: SignedOutPage(hubManager: hubManager, sees: sees, onSignIn: signIn))
            card.sizingOptions = []
            return card
        }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        signedOut = hubManager.$isSignedOut.removeDuplicates().sink { [weak self] in self?.show($0) }
    }

    /// Taken out and put in again, a page reads what it shows anew.
    private func show(_ isSignedOut: Bool) {
        for child in children {
            child.view.removeFromSuperview()
            child.removeFromParent()
        }
        let shown = isSignedOut ? card() : page
        addChild(shown)
        shown.view.frame = view.bounds
        shown.view.autoresizingMask = [.width, .height]
        view.addSubview(shown.view)
    }
}

private struct SignedOutPage: View {
    @ObservedObject var hubManager: AstationHubManager
    let sees: String
    let onSignIn: @MainActor () -> Void

    var body: some View {
        SignedOutCard(isSigningIn: hubManager.accountSignInInProgress, sees: sees) { MainActor.assumeIsolated(onSignIn) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
