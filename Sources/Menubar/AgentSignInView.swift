import AppKit
import AstationRemote
import SwiftUI

/// Wording for agent sign-in modes, launch reports and refusals (Atem designs/agent-auth.md §2–§4).
enum AgentAuthText {
    static func provider(_ value: String) -> String {
        let name = value.lowercased()
        if name.contains("claude") { return "Claude" }
        if name.contains("codex") { return "Codex" }
        return value
    }

    /// Whose key Atem Credentials serves the agent: OpenAI's for Codex, otherwise Anthropic's.
    static func keyName(_ provider: String?) -> String { self.provider(provider ?? "") == "Codex" ? "OpenAI" : "Anthropic" }

    static func modeLabel(_ mode: String, provider: String) -> String {
        switch mode {
        case "oauth": return "\(self.provider(provider)) sign-in"
        case "env": return "API key"
        case "credentials": return "Atem Credentials"
        default: return "Host setup"
        }
    }

    static func modeLine(_ mode: String, provider: String) -> String {
        let name = self.provider(provider)
        switch mode {
        case "oauth": return "Your \(name == "Codex" ? "ChatGPT" : name) account, signed in on the host"
        case "env": return "The API key set for this profile on the host"
        case "credentials": return "Your account's \(keyName(provider)) key from Atem Credentials, never given to the agent"
        default: return "\(name) as already set up on the host"
        }
    }

    private static let modelFamilies: Set<String> = ["opus", "sonnet", "haiku", "fable"]

    /// A model as people read it: `claude-opus-5-5` is "Opus 5.5", the alias `opus` "Opus (latest)",
    /// and a `[1m]` suffix adds "1M context". Any other name is shown as given.
    static func modelLabel(_ name: String) -> String {
        var base = name
        var extra = ""
        if name.hasSuffix("[1m]") {
            base = String(name.dropLast(4))
            extra = " · 1M context"
        }
        func family(_ f: Substring) -> String { f.prefix(1).uppercased() + f.dropFirst() }
        func version(_ major: Substring, _ minor: Substring?) -> String { minor.map { "\(major).\($0)" } ?? String(major) }
        if modelFamilies.contains(base) { return "\(family(Substring(base))) (latest)\(extra)" }
        if let m = base.wholeMatch(of: #/claude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:-\d{8})?/#), modelFamilies.contains(String(m.1)) {
            return "\(family(m.1)) \(version(m.2, m.3))\(extra)"
        }
        if let m = base.wholeMatch(of: #/claude-(\d+)(?:-(\d{1,2}))?-([a-z]+)(?:-\d{8})?/#), modelFamilies.contains(String(m.3)) {
            return "\(family(m.3)) \(version(m.1, m.2))\(extra)"
        }
        return name
    }

    static func refusal(_ code: String, mode: String? = nil, provider: String? = nil) -> String {
        switch code {
        case "no_key" where mode == "credentials":
            return "Atem Credentials has no usable \(keyName(provider)) key for this workspace. Add one in Credentials, or choose another sign-in."
        case "no_key" where keyName(provider) == "OpenAI":
            return "This host has no OpenAI key set. Add one to the profile's env file, or use ChatGPT sign-in."
        case "no_key": return "This host has no Claude key set. Add one to the profile's env file, or use Claude sign-in."
        case "cred_locked": return "Atem Credentials is locked on this host. Unlock it there, then launch again."
        case "cred_no_grant": return "This host can't read the account's \(keyName(provider)) key yet. Grant it access in Credentials, then launch again."
        case "cred_integrity": return "The account's credentials failed a security check, so no key was used. Review Credentials before launching again."
        case "cred_unavailable": return "The account's credentials couldn't be read just now. Try again shortly."
        case "settings_key" where keyName(provider) == "OpenAI":
            return "This host's Codex setup routes it elsewhere: an admin config in /etc/codex sets a provider or base URL, or the .env in CODEX_HOME sets a proxy. Choose Host setup, or remove that setting."
        case "settings_key": return "This host's Claude settings choose a key or another platform. Choose Host setup, or remove that setting."
        case "settings_args": return "This host's CLAUDE_CLI_ARGS passes --settings, which Atem reserves for chat and approvals. Remove --settings there, then launch again."
        case "codex_args": return "This host's CODEX_CLI_ARGS passes an option that would take Codex past Atem Credentials, such as -c, --profile or a subcommand. Remove it there, or choose another sign-in."
        case "sign_in_failed": return "Sign-in didn't finish. Try again."
        case "sign_in_expired": return "Sign-in timed out. Launch again for a new link."
        case "sign_in_link_rejected": return "The host's sign-in link pointed to an unexpected site, so it wasn't shown."
        case "sign_in_canceled": return "Sign-in canceled."
        default: return "The host refused this launch."
        }
    }

    static func launchRefusal(_ code: String) -> String { "Launch refused: \(code)" }

    /// The mode, how the host checked it, and the model, or nil with nothing to say.
    static func summary(_ report: RemoteLaunchReport, provider: String) -> String? {
        let check: String?
        switch report.auth.check {
        case "pending": check = "Checking sign-in"
        case "key": check = report.auth.mode == "credentials" ? "Using your key from Atem Credentials" : "Using the host's API key"
        case "signed_in": check = "Signed in with \(self.provider(provider))"
        case "signing_in": check = "Waiting for sign-in"
        case "not_checked": check = report.auth.mode == "oauth" ? "Sign-in not checked" : nil
        default: check = nil
        }
        let parts = [check ?? (report.auth.check == "refused" ? nil : modeLabel(report.auth.mode, provider: provider)),
                     report.model.map { "Model: \(modelLabel($0))" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Sign-in mode and model for one profile. A picker appears only with more than one choice.
struct AgentLaunchOptionsView: View {
    let options: RemoteAgentOptions
    let provider: String
    @Binding var auth: String?
    @Binding var model: String?
    let enabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if options.auth.count > 1 {
                Picker("Sign in", selection: Binding(get: { auth ?? options.auth[0] }, set: { auth = $0 })) {
                    ForEach(options.auth, id: \.self) { mode in
                        Text(AgentAuthText.modeLabel(mode, provider: provider)).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                Text(AgentAuthText.modeLine(auth ?? options.auth[0], provider: provider))
                    .font(.caption).foregroundStyle(.secondary)
            } else if let mode = options.auth.first {
                Text(AgentAuthText.modeLine(mode, provider: provider)).font(.caption).foregroundStyle(.secondary)
            }
            if options.models.count > 1 {
                Picker("Model", selection: Binding(get: { model ?? options.model }, set: { model = $0 })) {
                    if options.model == nil { Text("Agent default").tag(String?.none) }
                    ForEach(options.models, id: \.self) { Text(AgentAuthText.modelLabel($0)).tag(Optional($0)) }
                }
            } else if let only = options.models.first {
                Text("Model: \(AgentAuthText.modelLabel(only))").font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(!enabled)
    }
}

/// The provider sign-in a launch waits on. The link opens in the browser; the page's code is pasted back.
struct AgentSignInCard: View {
    let work: RemoteHostWork
    let requestID: String
    let signIn: RemoteLaunchSignIn
    let hostName: String
    @State private var code = ""

    private var busy: Bool { work.isSigningIn(requestID: requestID) }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Text("Sign in to \(AgentAuthText.provider(signIn.provider)) on \(hostName)").font(.headline)
                switch signIn.state {
                case "choose":
                    ForEach(kinds, id: \.kind) { choice in
                        Button { start(choice.kind) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(choice.title).font(.body.weight(.medium))
                                Text(choice.detail).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .disabled(busy || !work.canSignIn(requestID: requestID, .start(kind: choice.kind)))
                    }
                case "opening":
                    ProgressView("Getting the sign-in link...").controlSize(.small)
                case "open":
                    if let domain = signIn.domain { Text("Opens \(domain)").font(.title3.weight(.semibold)) }
                    Button("Open Sign-in Page") { openLink() }
                        .buttonStyle(.borderedProminent)
                        .disabled(link == nil)
                    if signIn.code == "required" {
                        HStack {
                            TextField("Paste the code from the page", text: $code)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit(submit)
                            Button("Continue", action: submit)
                                .disabled(busy || !work.canSignIn(requestID: requestID, .code(trimmed)))
                        }
                    } else if let userCode = signIn.user_code {
                        Text(userCode).font(.title2.monospaced()).textSelection(.enabled)
                        Text("Confirm this code on the page").font(.caption).foregroundStyle(.secondary)
                    }
                default:
                    ProgressView("Checking sign-in...").controlSize(.small)
                }
                if let status = work.signInStatus { Text(status).font(.caption).foregroundStyle(.orange) }
                HStack {
                    Spacer()
                    Button("Cancel") { work.signIn(requestID: requestID, .cancel) }
                        .disabled(busy)
                }
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: signIn.state) { _, _ in code = "" }
    }

    private var kinds: [(kind: String, title: String, detail: String)] {
        [("claudeai", "Claude subscription", "Individual, Team or Enterprise"),
         ("console", "Anthropic Console", "API usage billing"),
         ("sso", "Use SSO", "A Claude account through your organization")]
            .filter { signIn.kinds?.contains($0.kind) == true }
    }

    private var trimmed: String { code.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The shared core already checked the link; open it only while it still names its domain exactly.
    private var link: URL? {
        guard let text = signIn.url, let url = URL(string: text), url.scheme == "https", url.host == signIn.domain,
              url.port == nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    private func start(_ kind: String) { work.signIn(requestID: requestID, .start(kind: kind)) }
    private func openLink() { if let link { NSWorkspace.shared.open(link) } }
    private func submit() {
        guard !busy, work.canSignIn(requestID: requestID, .code(trimmed)) else { return }
        work.signIn(requestID: requestID, .code(trimmed))
    }
}
