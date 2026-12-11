import SluiceProviders
import SwiftUI

/// An account signed in from a teammate's browser, for a profile, or one of theirs signed in again: the
/// address to send them, copied by a click, and where what their browser showed is pasted once they send
/// it back. It stays while the panel is shut, as their answer may take a while.
struct SignInLink: View {
    let provider: String
    let profile: String?
    let account: String?
    let leave: () -> Void
    @Environment(Running.self) private var running
    @State private var link: String?
    @State private var copied = false
    @State private var pasted = ""
    @State private var adding = false
    @State private var problem = ""
    @FocusState private var typing: Bool

    /// Whether their browser lands on a page of the provider's that shows a code, and not on one it cannot open.
    private var showsCode: Bool { providers.first { $0.id == provider }?.remoteRedirect != nil }
    private var typed: String { pasted.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func add() {
        guard !typed.isEmpty, !adding else { return }
        adding = true
        Task {
            do {
                try await running.finishRemoteSignIn(typed)
                leave()
            } catch {
                problem = "\(error)"
                adding = false
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let mark = providerMark(provider) { Image(nsImage: mark).resizable().frame(width: 11, height: 11).foregroundStyle(.secondary) }
                Text(account.map { "Sign-in link for \($0)" } ?? "\(running.titles[provider] ?? provider) sign-in link").font(.caption.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
            }
            if let link {
                HStack(spacing: 6) {
                    Text(link).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link, forType: .string)
                        copied = true
                    }
                    .controlSize(.small)
                }
                Text("Send them this. Once they have signed in, they send back \(showsCode ? "the code their browser shows" : "the address of the page their browser could not open").")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    TextField(showsCode ? "Their code" : "That page's address", text: $pasted)
                        .textFieldStyle(.plain).font(.caption).focused($typing)
                        .onSubmit(add)
                        .onExitCommand(perform: leave)
                    if adding { ProgressView().controlSize(.mini) } else { Confirm(undoable: true, ready: !typed.isEmpty, act: add, back: leave) }
                }
            } else if problem.isEmpty {
                ProgressView().controlSize(.small)
            }
            if !problem.isEmpty {
                Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                if link == nil { Button("Close", action: leave).controlSize(.small) }
            }
        }
        .padding(8).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        // Shown again when the panel opens, it keeps the address already sent. One asked for while the panel
        // shut is asked for again, and is no problem.
        .task {
            guard link == nil else { return }
            problem = ""
            do { link = try await remoteSignInAddress(provider: provider, profile: profile, account: account) } catch let error where !Task.isCancelled { problem = "\(error)" } catch {}
        }
        .onChange(of: pasted) { problem = "" }
    }
}
