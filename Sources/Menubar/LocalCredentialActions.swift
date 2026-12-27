import Foundation
import LocalAuthentication

/// How a change to the account's credentials asks for this Mac's owner: Touch ID, or the login password.
enum LocalCredentialActions {
    /// Asks with a reason, answers once, and returns a way to cancel the question.
    typealias Authenticate = (String, @escaping (Bool) -> Void) -> (() -> Void)

    static func deviceOwner(reason: String, completion: @escaping (Bool) -> Void) -> (() -> Void) {
        deviceOwner(context: LAContext(), reason: reason, completion: completion)
    }

    static func deviceOwner(context: LAContext, reason: String, completion: @escaping (Bool) -> Void) -> (() -> Void) {
        context.localizedFallbackTitle = "Use Password..."
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            DispatchQueue.main.async { completion(false) }
            return { context.invalidate() }
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { accepted, _ in
            DispatchQueue.main.async { completion(accepted) }
        }
        return { context.invalidate() }
    }
}
