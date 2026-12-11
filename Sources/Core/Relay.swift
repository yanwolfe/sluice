import CryptoKit
import Foundation
import os

/// A local address, read as a route. The grammar:
/// `/login/<provider>[?profile=<name>][&remote=1][&account=<account>]`, `/callback?code=…&state=…`, `/status`, `/accounts/<provider>/<account>[?reset=<id>]`, and
/// `/<provider>[/pin/<account>]/<the provider's own path and query>`. The caller's folder decides the
/// profile (see `Config.profile`); a pin names one account of that profile's pool.
enum Route: Equatable {
    /// With `account`, that account is signed in again, and no other.
    case login(provider: String, profile: String?, remote: Bool, account: String?)
    case callback(code: String, state: String)
    case status
    case account(provider: String, label: String)
    case relay(provider: String, pin: String?, target: String)

    init?(target: String) {
        let parts = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let query = parts.count > 1 ? "?" + parts[1] : ""
        var rest = parts[0].dropFirst()
        func segment() -> Substring {
            let part = rest.prefix { $0 != "/" }
            rest = rest.dropFirst(part.count)
            return part
        }
        let first = String(segment())
        switch (first, rest) {
        case ("", _): return nil
        case ("status", ""): self = .status
        case ("callback", ""):
            guard let code = Self.query("code", in: target), let state = Self.query("state", in: target) else { return nil }
            self = .callback(code: code, state: state)
        case ("accounts", _):
            rest = rest.dropFirst()
            let provider = String(segment())
            rest = rest.dropFirst()
            guard !provider.isEmpty, let label = String(rest).removingPercentEncoding, !label.isEmpty, !label.contains("/") else { return nil }
            self = .account(provider: provider, label: label)
        case ("login", _):
            rest = rest.dropFirst()
            let provider = String(segment())
            guard !provider.isEmpty, rest.isEmpty else { return nil }
            self = .login(provider: provider, profile: Self.query("profile", in: target), remote: Self.query("remote", in: target) == "1", account: Self.query("account", in: target))
        default:
            var pin: String?
            if rest.hasPrefix("/pin/") {
                rest = rest.dropFirst(5)
                guard let name = segment().removingPercentEncoding, !name.isEmpty else { return nil }
                pin = name
            }
            self = .relay(provider: first, pin: pin, target: (rest.isEmpty ? "/" : String(rest)) + query)
        }
    }

    static func query(_ name: String, in target: String) -> String? {
        URLComponents(string: target)?.queryItems?.first { $0.name == name }?.value
    }
}

public final class Relay: Sendable {
    private let providers: [String: any Provider]
    private let accounts: Accounts
    private let storage: Storage
    private let signIns = SignIns()
    private let refills = Refills()
    private let upstream = Upstream()
    private let redirectURI: String

    public init(providers: [any Provider], storage: Storage, port: UInt16) throws {
        self.providers = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })
        accounts = try Accounts(storage: storage, formulas: Dictionary(uniqueKeysWithValues: providers.compactMap { provider in provider.formula.map { (provider.id, $0) } }))
        self.storage = storage
        redirectURI = "http://localhost:\(port)/callback"
    }

    public func status() async throws -> [AccountStatus] {
        try await accounts.status()
    }

    /// Asks the providers about every account at once: for its usage where that was last told longer ago
    /// than `age`, and then for its resets where those were last asked for longer ago than `resetsAge`;
    /// providers answer about resets grudgingly. An account that cannot sign in is marked; a usage
    /// address that does not answer says nothing about the account, so that is only logged.
    public func checkUsage(olderThan age: TimeInterval = 0, resetsOlderThan resetsAge: TimeInterval = 3600) async {
        await withTaskGroup(of: Void.self) { group in
            for account in await accounts.all {
                group.addTask { [self] in
                    // An account is only ever stored under a provider that signed it in.
                    let provider = providers[account.provider]!
                    let usageDue = await accounts.owesUsage(account.id, after: age), resetsDue = await accounts.owesResets(account.id, after: resetsAge)
                    guard usageDue || resetsDue, let fresh = try? await accounts.fresh(account.id, using: provider) else { return }
                    if resetsDue { await checkResets(of: fresh, at: provider) }
                    // What is not read now is not acted on: a reset is never used on what an account stood at before.
                    guard usageDue, await checkUsage(of: fresh, at: provider) else { return }
                    if let reset = await accounts.due(account) { try? await use(reset, of: fresh, at: provider) }
                }
            }
        }
    }

    /// Asks the provider for the account's usage. False when it was not told.
    @discardableResult
    private func checkUsage(of account: Account, at provider: any Provider) async -> Bool {
        do {
            try await accounts.record(provider.usage(of: account), for: account.id)
            return true
        } catch let barred as Barred {
            await accounts.bar(account.id, barred)
        } catch {
            log("\(account.provider) \(account.label) usage check failed: \(error)")
        }
        return false
    }

    /// Asks which resets an account holds. An answer that fails is logged and counts as asked; a
    /// provider that cannot be asked yet is asked at the next check.
    private func checkResets(of account: Account, at provider: any Provider) async {
        do {
            guard let held = try await provider.resets(of: account, as: accounts.client(of: provider.id)) else { return }
            await accounts.record(resets: held, for: account.id)
        } catch {
            await accounts.resetsNotTold(account.id)
            log("\(account.provider) \(account.label) resets check failed: \(error)")
        }
    }

    /// Uses the reset `id` that a person picked on an account. `ResetRefused` says it was not used; any
    /// other error leaves that unknown.
    func use(reset id: String, provider: String, account label: String) async throws {
        guard let at = providers[provider], let (held, reset) = await accounts.reset(id, heldBy: label, at: provider) else {
            throw ResetRefused("the \(provider) account \(label) holds no reset \(id)")
        }
        let account: Account
        do { account = try await accounts.fresh(held.id, using: at) } catch { throw ResetRefused("\(label) could not renew its sign-in: \(error)") }
        try await use(reset, of: account, at: at)
    }

    /// Spends a reset an account holds. Whatever the provider answers, it is then asked how the account
    /// stands: its usage and the resets it holds.
    private func use(_ reset: Reset, of account: Account, at provider: any Provider) async throws {
        var failure: (any Error)?
        do { try await provider.use(reset, of: account, as: accounts.client(of: provider.id)) } catch { failure = error }
        await checkUsage(of: account, at: provider)
        await checkResets(of: account, at: provider)
        await accounts.usedReset(on: account.id, well: failure == nil || failure is ResetRefused)
        guard let failure else { return log("\(provider.id) \(account.label) used reset \(reset.id)") }
        await accounts.notTaken(reset, by: account.id)
        log("\(provider.id) \(account.label) reset \(reset.id) \(failure is ResetRefused ? "was not used" : "may have been used"): \(failure)")
        throw failure
    }

    /// Every one of these accounts refused. The account to send the request to again: one that is back by
    /// itself, or one a reset was just used on. What is known may be stale, so each is asked how it stands,
    /// and only those that answer are considered. A reset its provider refused in so many words was not
    /// spent, so the next is tried. A use whose outcome is not known, or that did not bring the account
    /// back, ends it and stops resets being used on that account unasked.
    private func refill(_ pool: [Account], for model: String?, at provider: any Provider) async -> Account? {
        var read: [Account] = []
        for account in pool {
            if let fresh = try? await accounts.fresh(account.id, using: provider), await checkUsage(of: fresh, at: provider) { read.append(fresh) }
        }
        while let back = await accounts.back(among: read, model: model) {
            switch back {
            case .open(let account): return account
            case .reset(let account, let reset):
                do { try await use(reset, of: account, at: provider) } catch is ResetRefused { continue } catch {}
                if case .open = await accounts.back(among: [account], model: model) { return account }
                await accounts.usedReset(on: account.id, well: false)
                log("\(provider.id) \(account.label) is not back after reset \(reset.id): no more are used on it unasked")
                return nil
            }
        }
        return nil
    }

    public func handle(_ request: HTTPRequest, _ writer: ResponseWriter) async throws {
        switch Route(target: request.target) {
        case nil:
            try await writer.send(404, text: "sluice: no such address")
        case .status:
            do {
                try await writer.send(200, contentType: "application/json", text: String(decoding: JSONEncoder().encode(status()), as: UTF8.self))
            } catch {
                try await writer.send(500, text: "sluice: \(error)")
            }
        case .account(let provider, let label):
            // By address an account is forgotten, or has a reset it holds used.
            if request.method == "POST", let id = Route.query("reset", in: request.target) {
                do {
                    try await use(reset: id, provider: provider, account: label)
                    return try await writer.send(200, text: "used")
                } catch let refusal as ResetRefused {
                    return try await writer.send(409, text: "sluice: the reset was not used: \(refusal)")
                } catch {
                    return try await writer.send(502, text: "sluice: the reset may have been used: \(error)")
                }
            }
            guard request.method == "DELETE" else { return try await writer.send(405, text: "sluice: an account is removed with DELETE, and a reset used with POST and ?reset=<id>") }
            do {
                guard try await accounts.remove(provider: provider, label: label) else { return try await writer.send(404, text: "sluice: no \(provider) account \(label)") }
                log("\(provider) \(label) removed")
                try await writer.send(200, text: "removed")
            } catch {
                try await writer.send(500, text: "sluice: \(error)")
            }
        case .login(let id, let profile, let remote, let label):
            guard let provider = providers[id] else { return try await writer.send(404, text: "sluice: no provider \(id)") }
            do {
                if let profile, try !storage.config().names.contains(profile) { return try await writer.send(404, text: "sluice: no profile named \(profile)") }
            } catch {
                return try await writer.send(500, text: "sluice: \(error)")
            }
            let again = await accounts.all.first { $0.provider == id && $0.label == label }
            if let label, again == nil { return try await writer.send(404, text: "sluice: no \(id) account \(label)") }
            let redirect = (remote ? provider.remoteRedirect ?? provider.redirect : provider.redirect)?.absoluteString ?? redirectURI
            if !remote, let port = provider.redirect?.port {
                do {
                    try await signIns.listen(on: port) {
                        let server = try Server(port: UInt16(port)) { [self] request, writer in
                            guard let code = Route.query("code", in: request.target), let state = Route.query("state", in: request.target) else { return try await writer.send(400, text: "sluice: the sign-in came back without a code") }
                            try await finishSignIn(code: code, state: state, writer, inBrowser: true)
                            await signIns.close(port: port)
                        }
                        try await server.start()
                        return server
                    }
                } catch {
                    return try await writer.send(500, text: "sluice: \(id) signs in on port \(port), which is in use: \(error.localizedDescription)")
                }
            }
            let (state, challenge) = await signIns.begin(provider: id, profile: profile, redirect: redirect, again: again.map { ($0.id, $0.label) })
            let page = provider.authorizeURL(redirectURI: redirect, state: state, challenge: challenge, hint: again?.label)
            // Opened in someone else's browser, the sign-in comes back pasted (`sluice login --code`), so
            // nothing listens for it and the address is said rather than gone to.
            if remote { try await writer.send(200, text: page.absoluteString) } else { try await writer.redirect(to: page) }
        case .callback(let code, let state):
            try await finishSignIn(code: code, state: state, writer, inBrowser: request.header("Accept")?.contains("text/html") == true)
        case .relay(let id, let pin, let target):
            guard let provider = providers[id] else { return try await writer.send(404, text: "sluice: no provider \(id)") }
            let conversation = provider.conversation(of: request), model = provider.model(of: request), asked = Date()
            // Under a new name the provider may tell of resets it would not tell of before.
            if let client = request.header("User-Agent").flatMap(provider.clientName), await accounts.seen(client: client, of: id) {
                Task {
                    for account in await accounts.all where account.provider == id {
                        if let fresh = try? await accounts.fresh(account.id, using: provider) { await checkResets(of: fresh, at: provider) }
                    }
                }
            }
            let candidates: [Account], profile: String, pool: [Account], paused: Bool
            do {
                (profile, candidates, pool, paused) = try await accounts.candidates(provider: id, pin: pin, folder: request.callerFolder, conversation: conversation?.id, model: model)
            } catch {
                return try await writer.send(500, text: "sluice: \(error)")
            }
            // Work whose folder is not known is taken for the default profile's.
            if request.callerFolder == nil { log("a \(id) request came from a program whose folder could not be read", kept: true) }
            guard !candidates.isEmpty else {
                if paused {
                    let which = pin.map { "\(provider.name) account \($0) is" } ?? "\(provider.name) accounts are"
                    return try await writer.send(403, text: "sluice: profile \(profile)'s \(which) paused. Resume \(pin == nil ? "one" : "it") in the panel or with: sluice account resume \(id) <account>")
                }
                let wanted = pin.map { "the \(provider.name) account \($0)" } ?? "a \(provider.name) account"
                return try await writer.send(403, text: "sluice: profile \(profile) does not have \(wanted), and work is only paid by its own profile's accounts. See: sluice status")
            }
            var queue = candidates[...], refilled = false, lacking: Set<String> = []
            while let candidate = queue.popFirst() {
                var isLast = queue.isEmpty
                let account: Account
                do {
                    account = try await accounts.fresh(candidate.id, using: provider)
                } catch {
                    log("\(id) \(candidate.label) could not renew: \(error)")
                    if isLast { return try await writer.send(502, text: "sluice: could not renew \(candidate.label): \(error)") }
                    continue
                }
                var outgoing = request
                outgoing.target = target
                provider.prepare(&outgoing, for: account)
                // `target` begins with "/" and the upstream is a fixed, valid URL.
                var call = URLRequest(url: URL(string: provider.upstream.absoluteString + target)!)
                call.httpMethod = outgoing.method
                for (name, value) in outgoing.headers where !Hop.request.contains(name.lowercased()) { call.setValue(value, forHTTPHeaderField: name) }
                if !outgoing.body.isEmpty { call.httpBody = outgoing.body }
                // The account is at work on it from here until the last of its answer is handed on: a
                // provider may take long over an answer before it sends the first of it.
                let accounts = accounts
                await accounts.streams(account.id, 1)
                func ended() async { await accounts.streams(account.id, -1) }
                let response: HTTPURLResponse, body: AsyncThrowingStream<Data, any Error>
                do {
                    (response, body) = try await upstream.send(call)
                } catch {
                    await ended()
                    // Every account shares the upstream host, so an unreachable one is not retried on another.
                    return try await writer.send(502, text: "sluice: could not reach \(provider.id): \(error.localizedDescription)")
                }
                let headers = response.allHeaderFields.compactMap { name, value in (name as? String).map { ($0, "\(value)") } }
                let errorBody: Data?
                do { errorBody = try await response.statusCode < 400 ? nil : body.reduce(into: Data()) { $0.append($1) } } catch {
                    await ended()
                    return try await writer.send(502, text: "sluice: \(provider.id)'s answer broke off: \(error.localizedDescription)")
                }
                let reading = provider.reading(status: response.statusCode, headers: Dictionary(headers.map { ($0.0.lowercased(), $0.1) }) { $1 })
                let barred = errorBody.flatMap { provider.barred(status: response.statusCode, body: $0) }
                let lacks = model != nil && errorBody.map { provider.lacksModel(status: response.statusCode, body: $0) } == true
                // A 401 says the sign-in is gone, or that the client's request is not fit to sign: another
                // account is tried, and the account's own usage says which.
                let refused = reading.refused || barred != nil || lacks || response.statusCode == 401
                if let barred { await accounts.bar(account.id, barred) } else { await accounts.answered(account.id, reporting: reading.windows) }
                log("\(id) \(account.label) \(request.method) \(target.prefix { $0 != "?" }) \(response.statusCode)\(reading.refused ? " spent" : lacks ? " lacks the model" : refused ? " refused" : "")")
                // The pool was ordered as though the account had the model. Ordered again without it, an
                // account passed over as spent is asked too: the client is to hear of that limit, and not
                // that the model is to be had for payment.
                if lacks, let model {
                    await accounts.lacks(account.id, model)
                    lacking.insert(account.id)
                    queue = await accounts.order(pool, pinned: pin != nil, conversation: conversation?.id, model: model).filter { !lacking.contains($0.id) }[...]
                    isLast = queue.isEmpty
                }
                // The whole pool is out. An account that is back after all, or that a reset the pool holds
                // brings back where the user said to use them, is sent the request, once.
                if refused, isLast, !refilled {
                    let back = await refills.one(for: "\(profile)/\(id)/\(pin ?? "")", refusedBy: account.id) { [self] in await refill(pool, for: model, at: provider) }
                    if let back {
                        await ended()
                        refilled = true
                        queue = [back]
                        continue
                    }
                } else if refused, barred == nil, !lacks, !reading.windows.contains(where: { $0.used >= 1 }) {
                    // It refused over a limit its answers do not report, such as one model's own, or with a 401:
                    // it is asked how it stands, so that the next such request is not sent to it.
                    Task { await checkUsage(of: account, at: provider) }
                }
                if refused, !isLast {
                    await ended()
                    continue
                }
                if let conversation, !refused {
                    await accounts.served(conversation.id, model: model, by: account.id, cacheLifetime: conversation.cacheLifetime)
                }
                let folder = request.callerFolder
                let counted = Metered(base: errorBody.map { whole in AsyncThrowingStream { $0.yield(whole); $0.finish() } } ?? body, count: provider.count) { spend in
                    Task { await accounts.spent(spend, by: account.id, for: profile, folder: folder, conversation: conversation?.id, since: asked) }
                }
                do { try await writer.send(response.statusCode, headers: headers, body: counted) } catch {
                    await ended()
                    throw error
                }
                return await ended()
            }
        }
    }

    /// The refills under way and just done, so that requests refused together use one reset between them,
    /// and a pool that stays out is not asked how it stands at every request.
    private actor Refills {
        private var running: [String: Task<Account?, Never>] = [:]
        private var last: [String: (at: Date, back: Account?)] = [:]

        /// The account that is back for the pool. For five minutes a refill's answer stands, except for a
        /// request refused by the very account it brought back: for that one the pool is asked again.
        func one(for pool: String, refusedBy account: String, _ refill: @escaping @Sendable () async -> Account?) async -> Account? {
            if let task = running[pool] { return await task.value }
            if let last = last[pool], Date().timeIntervalSince(last.at) < 300, last.back?.id != account { return last.back }
            let task = Task { await refill() }
            running[pool] = task
            let back = await task.value
            running[pool] = nil
            last[pool] = (Date(), back)
            return back
        }
    }

    private func finishSignIn(code: String, state: String, _ writer: ResponseWriter, inBrowser: Bool) async throws {
        guard let pending = await signIns.finish(state: state), let provider = providers[pending.provider] else {
            return try await writer.send(400, text: "sluice: this sign-in was not started here, or was already used")
        }
        do {
            let account = try await provider.signIn(code: code, state: state, redirectURI: pending.redirect, verifier: pending.verifier)
            // The browser may have been signed in as someone else already, and taken for them.
            if let again = pending.again, account.id != again.id {
                let who = account.label == again.label ? "\(account.label) of another organization" : account.label
                return try await writer.send(409, text: "sluice: this was to sign \(again.label) in again, and the browser signed in \(who), so nothing was changed. Sign in as \(again.label), in a private window if that browser is signed in as someone else, and try again.")
            }
            try await accounts.signedIn(account)
            if let profile = pending.profile { try storage.change { try $0.move(account: account.label, to: profile) } }
            try await writer.send(200, text: "Signed in to \(provider.name) as \(account.label)\(pending.profile.map { ", for profile \($0)" } ?? "").\(inBrowser ? " You can close this tab." : "")")
        } catch {
            try await writer.send(502, text: "sluice: sign-in failed: \(error)")
        }
    }
}

/// Sign-ins in flight: the PKCE verifier each browser round trip must come back to.
actor SignIns {
    private var pending: [String: Pending] = [:]

    struct Pending {
        let provider: String
        /// Where the account is to land; nil leaves it where it is, or in the default when new.
        let profile: String?
        /// Where the sign-in was sent back to, which the code is exchanged with.
        let redirect: String
        let verifier: String
        /// The account it signs in again, and no other.
        let again: (id: String, label: String)?
    }
    /// Listeners on providers' fixed redirect ports, by port, open while a sign-in there is in flight.
    private var listeners: [Int: Server] = [:]

    func listen(on port: Int, _ start: () async throws -> Server) async throws {
        if listeners[port] == nil { listeners[port] = try await start() }
    }

    func close(port: Int) {
        listeners.removeValue(forKey: port)?.stop()
    }

    func begin(provider: String, profile: String?, redirect: String, again: (id: String, label: String)?) -> (state: String, challenge: String) {
        let verifier = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }).base64URL
        let state = UUID().uuidString
        pending[state] = Pending(provider: provider, profile: profile, redirect: redirect, verifier: verifier, again: again)
        return (state, Data(SHA256.hash(data: Data(verifier.utf8))).base64URL)
    }

    func finish(state: String) -> Pending? {
        pending.removeValue(forKey: state)
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// A line in the system log: `log stream --info --predicate 'subsystem == "dev.vikng.sluice"'`. One per
/// relayed request passes through it; what went wrong is kept there.
func log(_ line: String, kept: Bool = false) {
    logger.log(level: kept ? .default : .info, "\(line, privacy: .public)")
}

private let logger = Logger(subsystem: Sluice.id, category: "relay")
