import Foundation
import SluiceCore

public let providers: [any Provider] = [Claude(), Codex()]

/// Starts the relay with every provider on Sluice's port, taking it over from a copy that has it, and
/// keeps every account's usage current: a request's answer updates the account it went through, and the
/// rest are asked every five minutes. `yielded` is told when a newer copy takes the port from this one.
public func startSluice(yielded: @escaping @Sendable () -> Void = {}) async throws -> (server: Server, relay: Relay) {
    let relay = try Relay(providers: providers, storage: .live, port: Sluice.port)
    let server = try await Handover.start({ try Server(port: Sluice.port) { try await relay.handle($0, $1) } }, yielded: yielded)
    Task {
        while !Task.isCancelled {
            await relay.checkUsage()
            try await Task.sleep(for: .seconds(300))
        }
    }
    return (server, relay)
}

private var standIns: [String] { providers.map(\.client) }

private func profiles() throws -> [String] { try Storage.live.config().names }

/// Each client, and whom it is itself signed in as in `profile`.
public func identities(in profile: String) throws -> [Identity] {
    try providers.map { Identity(provider: $0.id, client: $0.client, account: try $0.signedIn(in: profile)) }
}

/// The owners of the repositories the clients have worked in: what an owner claim could be about. A
/// client's record that cannot be read offers none, and its sign-in line already says why.
public func knownOwners() -> [String] {
    let folders = (try? profiles())?.flatMap { profile in
        providers.flatMap { (try? $0.folders(in: profile)) ?? [] }
    }
    return Set((folders ?? []).compactMap(Repo.owner)).sorted()
}

/// What a command could not do, in words that say what to do instead.
public struct CommandError: Error, CustomStringConvertible {
    public let description: String
}

/// A call to the running relay. One that cannot be made says the relay is not running, and one that got
/// no answer says only that, since what was asked may have been done; one it refuses says so in the
/// relay's own words.
private func relay(_ method: String, _ path: String) async throws -> Data {
    let answer: (status: Int, body: Data)
    // `path` is made here, of plain or percent-encoded segments.
    do { answer = try await HTTPCall.send(method, URL(string: Sluice.address + path)!) } catch let error as URLError where error.code == .cannotConnectToHost {
        throw CommandError(description: "not running (\(error.localizedDescription)). Start the app or run: sluice serve")
    } catch {
        throw CommandError(description: "the relay did not answer (\(error.localizedDescription)), so what was asked may or may not have been done. See: sluice status")
    }
    guard answer.status == 200 else { throw CommandError(description: String(decoding: answer.body, as: UTF8.self).replacing("sluice: ", with: "")) }
    return answer.body
}

/// Where someone else's browser signs an account in, for a profile or for none, or signs `account` in again.
public func remoteSignInAddress(provider: String, profile: String?, account: String?) async throws -> String {
    String(decoding: try await relay("GET", "/login/\(provider)" + signInQuery(remote: true, profile: profile, account: account)), as: UTF8.self)
}

/// Finishes a sign-in made in someone else's browser, with what it showed, and says whose account it is.
public func finishSignIn(pasted: String) async throws -> String {
    guard let (code, state) = signInCode(pasted) else {
        throw CommandError(description: "that is neither a code nor the address of a page a sign-in was sent to")
    }
    return String(decoding: try await relay("GET", "/callback?code=\(queryValue(code))&state=\(queryValue(state))"), as: UTF8.self)
}

/// The code and state of a sign-in, from what the browser it was made in showed: the provider's page's
/// `<code>#<state>`, or the address it was sent to, which carries them as `code` and `state`.
public func signInCode(_ pasted: String) -> (code: String, state: String)? {
    let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
    if let items = URLComponents(string: text)?.queryItems {
        guard let code = items.first(where: { $0.name == "code" })?.value, let state = items.first(where: { $0.name == "state" })?.value else { return nil }
        return (code, state)
    }
    let parts = text.split(separator: "#", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
    return (String(parts[0]), String(parts[1]))
}

/// Where a browser signs an account in, for a profile or for none, or signs `account` in again.
public func signInAddress(provider: String, profile: String?, account: String?) -> String {
    "\(Sluice.address)/login/\(provider)" + signInQuery(remote: false, profile: profile, account: account)
}

private func signInQuery(remote: Bool, profile: String?, account: String?) -> String {
    let items = [remote ? "remote=1" : nil, profile.map { "profile=\(queryValue($0))" }, account.map { "account=\(queryValue($0))" }].compactMap { $0 }
    return items.isEmpty ? "" : "?" + items.joined(separator: "&")
}

private func queryValue(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~")))!
}

public func relayAccounts() async throws -> [AccountStatus] {
    try JSONDecoder().decode([AccountStatus].self, from: try await relay("GET", "/status"))
}

/// Forgets a sign-in: the running relay drops it, and the profiles stop listing a name no account has any
/// more. Signed in again, it is not paused.
public func forget(provider: String, account label: String) async throws {
    // The account's name is one segment of the address, whatever characters it has.
    guard let segment = label.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw CommandError(description: "unreadable account name") }
    _ = try await relay("DELETE", "/accounts/\(provider)/\(segment)")
    // The same name may still be signed in at another provider, and then the profiles keep it.
    let named = try await relayAccounts().contains { $0.label == label }
    try Storage.live.change { config in
        config.pause(provider, label, false)
        if !named { config.forget(account: label) }
    }
}

/// Uses a reset an account holds, which cannot be taken back.
public func useReset(_ id: String, provider: String, account label: String) async throws {
    guard let segment = label.addingPercentEncoding(withAllowedCharacters: .alphanumerics), let reset = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
        throw CommandError(description: "unreadable account or reset name")
    }
    _ = try await relay("POST", "/accounts/\(provider)/\(segment)?reset=\(reset)")
}

/// Sets this machine up: every client talks to Sluice in every profile, and `program` (Sluice itself)
/// stands in for the clients to open the right profile and writes their status lines.
public func setUp(program: URL) throws {
    for provider in providers { try provider.route(true, profiles: try profiles()) }
    try StandIns.install(standIns, program: program)
    try showStatusLines(by: program)
}

/// The providers whose client shows a status line that Sluice can write.
public var statusShowing: [any StatusShowing] { providers.compactMap { $0 as? any StatusShowing } }

/// Has every client that shows a status line run `program` for it, or none of them where the user
/// turned the line off or `program` is nil.
public func showStatusLines(by program: URL?) throws {
    let config = try Storage.live.config()
    for provider in statusShowing { try provider.showStatus(by: config.statusLineOn ? program : nil, profiles: config.names) }
}

/// Makes every client talk to its provider again. With `all`, the stand-ins go too; without, they stay,
/// since work keeps belonging to its profile whether or not Sluice relays it.
/// A client that cannot be set back does not keep the others talking to a relay that is going away:
/// each is tried, and the first failure is the one thrown.
public func stopRouting(all: Bool) throws {
    let profiles = try profiles()
    var failure: (any Error)?
    for provider in providers { do { try provider.route(false, profiles: profiles) } catch { failure = failure ?? error } }
    do { try showStatusLines(by: nil) } catch { failure = failure ?? error }
    if all { try StandIns.remove(standIns) }
    if let failure { throw failure }
}

public func isSetUp() throws -> Bool {
    let profiles = try profiles()
    return try providers.allSatisfy { try $0.isRouted(profiles: profiles) } && standIns.allSatisfy(StandIns.isInstalled)
}
