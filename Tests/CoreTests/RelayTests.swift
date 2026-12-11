import Foundation
import os
import Testing
@testable import SluiceCore
import SluiceProviders

/// A provider whose upstream is a local server: a `429` is a spent account, a `403` saying "closed" one that
/// cannot serve, and a `402` one whose plan lacks the model the `X-Model` header asks for.
private struct Fake: Provider {
    let id = "fake"
    let upstream: URL
    let redirect: URL? = nil
    var remoteRedirect: URL? = nil
    let client = "fake"
    let name = "Fake"
    var formula: Formula? = nil
    let home = (variable: "FAKE_HOME", folder: ".fake")
    func signedIn(in profile: String) throws -> String? { nil }
    func folders(in profile: String) throws -> [String] { [] }
    func count(_ event: Data, into spend: inout Spend) {}
    func route(_ on: Bool, profiles: [String]) {}
    func isRouted(profiles: [String]) -> Bool { false }
    /// The week is whole again once the reset "r" has been used, and an account is on a plan once it "is upgraded".
    func usage(of account: Account) async throws -> Usage {
        let noted = await used?.accounts ?? []
        return Usage(
            plan: noted.contains("\(account.label) is upgraded") ? Plan(name: "Big", multiple: 5, business: false, price: nil) : nil,
            windows: noted.contains("reset r") ? [Window(name: "week", used: 0, resetsAt: .distantFuture)] : []
        )
    }
    func clientName(from agent: String) -> String? { agent.hasPrefix("own/") ? agent : nil }
    func resets(of account: Account, as client: String?) async throws -> [Reset]? {
        client.map { [Reset(id: $0, refills: ["7d"], expiresAt: nil, usable: true)] } ?? (spare.isEmpty ? nil : spare)
    }
    /// The resets its accounts hold whoever asks, and where each try at using one is noted. "barred" is
    /// refused in so many words, and "garbled" is answered in a way that does not say whether it was used.
    var spare: [Reset] = []
    var used: Hits?
    func use(_ reset: Reset, of account: Account, as client: String?) async throws {
        await used?.add("reset \(reset.id)")
        if reset.id == "barred" { throw ResetRefused("barred") }
        if reset.id == "garbled" { throw ProviderError.invalidResponse }
    }
    func authorizeURL(redirectURI: String, state: String, challenge: String, hint: String?) -> URL {
        signsInAs == nil ? upstream : URL(string: "\(redirectURI)?code=\(hint ?? "c")&state=\(state)")!
    }
    /// With a name, the sign-in page sends the browser straight back with a code, and the sign-in is that
    /// account's, whatever the page was told; its access token is the address the code was exchanged
    /// with, and its refresh token the code, which is the hint the page was given, or "c".
    var signsInAs: String?
    func signIn(code: String, state: String, redirectURI: String, verifier: String) async throws -> Account {
        guard let signsInAs else { throw Barred.signedOut }
        return Account(provider: id, subject: signsInAs, organization: nil, label: signsInAs, accessToken: redirectURI, refreshToken: code, expiresAt: .distantFuture)
    }
    /// A sign-in whose refresh token is "revoked" is gone for good.
    func refresh(_ account: Account) async throws -> Account {
        if account.refreshToken == "revoked" { throw ProviderError.refused(status: 400, code: "invalid_grant") }
        return account
    }
    func prepare(_ request: inout HTTPRequest, for account: Account) { request.setHeader("X-Account", account.label) }
    func conversation(of request: HTTPRequest) -> (id: String, cacheLifetime: TimeInterval)? { nil }
    func model(of request: HTTPRequest) -> String? { request.header("X-Model") }
    func reading(status: Int, headers: [String: String]) -> Reading {
        Reading(windows: status == 429 ? [Window(name: "week", used: 1, resetsAt: .distantFuture)] : [], refused: status == 429)
    }
    func barred(status: Int, body: Data) -> Barred? { status == 403 && body == Data("closed".utf8) ? .denied("closed") : nil }
    func lacksModel(status: Int, body: Data) -> Bool { status == 402 }
}

private actor Hits {
    var accounts: [String] = []
    func add(_ account: String) { accounts.append(account) }
}

@Suite struct RelayTests {
    @Test func aSpentAccountsRefusalNeverReachesTheClientWhileAnotherCanServe() async throws {
        let hits = Hits()
        let provider = try Server(port: 47611) { request, writer in
            let account = request.header("X-Account") ?? ""
            await hits.add(account)
            if account == "a" { return try await writer.send(429, text: "spent") }
            let parts = AsyncStream<Data> { $0.yield(Data("served by ".utf8)); $0.yield(Data("\(account) \(request.target)".utf8)); $0.finish() }
            try await writer.send(200, headers: [], body: parts)
        }
        try await provider.start()
        let accounts = ["a", "b"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:47611")!)], storage: Storage(loadAccounts: { accounts }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }), port: 47612)
        let server = try Server(port: 47612) { try await relay.handle($0, $1) }
        try await server.start()

        let url = URL(string: "http://127.0.0.1:47612/fake/v1/thing?x=1")!
        let first = try await HTTPCall.send("GET", url)
        #expect(first.status == 200)
        #expect(String(decoding: first.body, as: UTF8.self) == "served by b /v1/thing?x=1")
        // The account that refused is no longer at work on the request.
        #expect(try await relay.status().first { $0.label == "a" }?.streaming == 0)
        // `a` is now known spent, so the next request does not ask it again.
        _ = try await HTTPCall.send("GET", url)
        #expect(await hits.accounts == ["a", "b", "b"])

        let pinned = try await HTTPCall.send("GET", URL(string: "http://127.0.0.1:47612/fake/pin/a/v1/thing")!)
        #expect(pinned.status == 429)
        withExtendedLifetime((provider, server)) {}
    }

    /// An expired subscription's refusal reached Claude Code as a payment past due while another account could serve.
    @Test func anAccountThatCannotServeIsPassedOverUntilItIsSignedInAgain() async throws {
        let hits = Hits()
        let provider = try Server(port: 47632) { request, writer in
            let account = request.header("X-Account") ?? ""
            await hits.add(account)
            if account == "x", await !hits.accounts.contains("renewed") { return try await writer.send(403, text: "closed") }
            try await writer.send(200, text: "served by \(account)")
        }
        try await provider.start()
        let accounts = ["x", "b"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:47632")!, signsInAs: "x")], storage: Storage(loadAccounts: { accounts }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }), port: 47633)
        let server = try Server(port: 47633) { try await relay.handle($0, $1) }
        try await server.start()

        let url = URL(string: "http://127.0.0.1:47633/fake/v1/thing")!
        #expect(String(decoding: try await HTTPCall.send("GET", url).body, as: UTF8.self) == "served by b")
        #expect(try await relay.status().first { $0.label == "x" }?.problem == "closed")
        _ = try await HTTPCall.send("GET", url)
        #expect(await hits.accounts == ["x", "b", "b"])
        // Left with no other, it is asked, and the client hears its own answer.
        let pinned = try await HTTPCall.send("GET", URL(string: "http://127.0.0.1:47633/fake/pin/x/v1/thing")!)
        #expect(pinned.status == 403 && String(decoding: pinned.body, as: UTF8.self) == "closed")

        await hits.add("renewed")
        #expect(try await HTTPCall.send("GET", URL(string: "http://127.0.0.1:47633/login/fake")!).status == 200)
        #expect(String(decoding: try await HTTPCall.send("GET", url).body, as: UTF8.self) == "served by x")
        withExtendedLifetime((provider, server)) {}
    }

    /// A seat without Fable was asked for it while the seat with it was spent, and its answer reached Claude
    /// Code, which then offered Fable only for payment until it was restarted.
    @Test func anAccountWhosePlanLacksAModelIsPassedOverForThatModelAlone() async throws {
        let hits = Hits()
        let provider = try Server(port: 47636) { request, writer in
            let account = request.header("X-Account") ?? "", model = request.header("X-Model") ?? ""
            await hits.add("\(account) \(model)")
            if account == "s", model != "small", await !hits.accounts.contains("s is upgraded") { return try await writer.send(402, text: "not in the plan") }
            if account == "p", await hits.accounts.contains("p is spent") { return try await writer.send(429, text: "spent") }
            try await writer.send(200, text: "served by \(account)")
        }
        try await provider.start()
        let accounts = ["s", "p"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:47636")!, used: hits)], storage: Storage(loadAccounts: { accounts }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }), port: 47637)
        let server = try Server(port: 47637) { try await relay.handle($0, $1) }
        try await server.start()

        func ask(_ model: String) async throws -> String {
            let answer = try await HTTPCall.send("GET", URL(string: "http://127.0.0.1:47637/fake/v1/thing")!, headers: ["X-Model": model])
            return "\(answer.status) \(String(decoding: answer.body, as: UTF8.self))"
        }
        #expect(try await ask("big") == "200 served by p")
        // What `s` said is remembered, of that model only.
        #expect(try await ask("big") == "200 served by p")
        #expect(try await ask("small") == "200 served by s")
        #expect(await hits.accounts == ["s big", "p big", "p big", "s small"])

        // With the one account that has the model spent, the client hears of that limit: for a model `s`
        // is known to lack, and for one it is only now found to.
        await hits.add("p is spent")
        #expect(try await ask("big") == "429 spent")
        #expect(try await ask("huge") == "429 spent")
        #expect(await hits.accounts.suffix(3) == ["p big", "s huge", "p huge"])
        // Asked of `s` alone, the client hears its own answer.
        let pinned = try await HTTPCall.send("GET", URL(string: "http://127.0.0.1:47637/fake/pin/s/v1/thing")!, headers: ["X-Model": "big"])
        #expect(pinned.status == 402)

        // On another plan it may have the model, so it is asked again.
        await hits.add("s is upgraded")
        await relay.checkUsage()
        #expect(try await ask("big") == "200 served by s")
        withExtendedLifetime((provider, server)) {}
    }

    /// A revoked sign-in's 401 reached the client while another account could serve. A 401 may also be
    /// the request's, so an account whose own usage still answers is not passed over for it.
    @Test func aRefusedSignInIsTriedOnAnotherAccountAndBarsOnlyWhereTheAccountsOwnCallSaysSo() async throws {
        let hits = Hits()
        let provider = try Server(port: 47634) { request, writer in
            let account = request.header("X-Account") ?? ""
            await hits.add(account)
            try await writer.send(account == "y" ? 401 : 200, text: "served by \(account)")
        }
        try await provider.start()
        let accounts = ["y", "b"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:47634")!)], storage: Storage(loadAccounts: { accounts }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }), port: 47635)
        let server = try Server(port: 47635) { try await relay.handle($0, $1) }
        try await server.start()

        let url = URL(string: "http://127.0.0.1:47635/fake/v1/thing")!
        for _ in 0..<2 { #expect(String(decoding: try await HTTPCall.send("GET", url).body, as: UTF8.self) == "served by b") }
        #expect(await hits.accounts == ["y", "b", "y", "b"])
        withExtendedLifetime((provider, server)) {}
    }

    @Test func resetsAreAskedForInTheNameTheClientItselfCameThroughWith() async throws {
        let provider = try Server(port: 47618) { _, writer in try await writer.send(200, text: "ok") }
        try await provider.start()
        let account = Account(provider: "fake", subject: "b", organization: nil, label: "b", accessToken: "", refreshToken: "", expiresAt: .distantFuture)
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:47618")!)], storage: Storage(loadAccounts: { [account] }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }), port: 47619)
        let server = try Server(port: 47619) { try await relay.handle($0, $1) }
        try await server.start()

        // Nobody to ask as yet, which is not an answer.
        await relay.checkUsage()
        #expect(try await relay.status().first?.resets.isEmpty == true)
        let url = URL(string: "http://127.0.0.1:47619/fake/v1/thing")!
        _ = try await HTTPCall.send("GET", url, headers: ["User-Agent": "own/1"])
        // Another program through the same relay does not change whom the provider's client is.
        _ = try await HTTPCall.send("GET", url, headers: ["User-Agent": "other/9"])
        await relay.checkUsage()
        #expect(try await relay.status().first?.resets.map(\.id) == ["own/1"])
        // Two versions of the client side by side go by the later one, whichever came through last.
        _ = try await HTTPCall.send("GET", url, headers: ["User-Agent": "own/10"])
        _ = try await HTTPCall.send("GET", url, headers: ["User-Agent": "own/9"])
        await relay.checkUsage(resetsOlderThan: 0)
        #expect(try await relay.status().first?.resets.map(\.id) == ["own/10"])
        withExtendedLifetime((provider, server)) {}
    }

    /// A reset refused in so many words costs nothing, so the next is used. One whose outcome is not known
    /// may have been spent, so no other is tried.
    @Test func aPoolThatIsOutAnswersAfterOneOfItsResetsIsUsedOnlyWhenToldToUseThem() async throws {
        let account = Account(provider: "fake", subject: "a", organization: nil, label: "a", accessToken: "", refreshToken: "", expiresAt: .distantFuture)
        var asked = Config()
        asked.useResets(true)
        for (config, port, held, expected) in [
            (asked, UInt16(47620), ["barred", "r"], ["a", "reset barred", "reset r", "a"]), (Config(), 47622, ["barred", "r"], ["a"]),
            (asked, 47624, ["garbled", "r"], ["a", "reset garbled"]),
        ] {
            let hits = Hits()
            let provider = try Server(port: port) { request, writer in
                await hits.add(request.header("X-Account") ?? "")
                try await writer.send(await hits.accounts.contains("reset r") ? 200 : 429, text: "")
            }
            try await provider.start()
            let fake = Fake(upstream: URL(string: "http://127.0.0.1:\(port)")!, spare: held.map { Reset(id: $0, refills: ["week"], expiresAt: nil, usable: true) }, used: hits)
            let relay = try Relay(providers: [fake], storage: Storage(loadAccounts: { [account] }, storeAccounts: { _ in }, config: { config }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }), port: port + 1)
            let server = try Server(port: port + 1) { try await relay.handle($0, $1) }
            try await server.start()
            await relay.checkUsage()

            let answer = try await HTTPCall.send("GET", URL(string: "http://127.0.0.1:\(port + 1)/fake/v1/thing")!)
            #expect(answer.status == (expected.last == "a" && expected.count > 1 ? 200 : 429))
            #expect(await hits.accounts == expected)
            withExtendedLifetime((provider, server)) {}
        }
    }

    /// A reset cannot be taken back, and a client sends its requests side by side.
    @Test func requestsRefusedTogetherSpendOneResetBetweenThem() async throws {
        let hits = Hits()
        let provider = try Server(port: 47626) { _, writer in try await writer.send(await hits.accounts.contains("reset r") ? 200 : 429, text: "") }
        try await provider.start()
        let accounts = ["a", "b"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        var setting = Config()
        setting.useResets(true)
        let asked = setting
        let fake = Fake(upstream: URL(string: "http://127.0.0.1:47626")!, spare: [Reset(id: "r", refills: ["week"], expiresAt: nil, usable: true)], used: hits)
        let relay = try Relay(providers: [fake], storage: Storage(loadAccounts: { accounts }, storeAccounts: { _ in }, config: { asked }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }), port: 47627)
        let server = try Server(port: 47627) { try await relay.handle($0, $1) }
        try await server.start()
        await relay.checkUsage()

        let statuses = await withTaskGroup(of: Int?.self) { group in
            for _ in 0..<4 { group.addTask { try? await HTTPCall.send("GET", URL(string: "http://127.0.0.1:47627/fake/v1/thing")!).status } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(statuses == [200, 200, 200, 200])
        #expect(await hits.accounts.count { $0 == "reset r" } == 1)
        withExtendedLifetime((provider, server)) {}
    }

    /// What was observed is kept in a file that an upgrade must still read, and what it holds of a window
    /// that has since reset says nothing any more.
    @Test func whatWasRememberedIsReadBackAndAWindowPastItsResetNoLongerCounts() async throws {
        let stored = ["a", "b"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        // The file as it is written. Times are seconds since 2001: one long past, the others far off.
        let memory = try JSONDecoder().decode(Memory.self, from: Data(#"""
        {"accounts":{
          "fake/a":{"plan":{"name":"Big","multiple":20,"business":false,"price":200},"windows":[{"name":"5h","used":1,"resetsAt":1000}],
            "scoped":[{"name":"model","used":0.2,"resetsAt":9000000000}],"resets":[{"id":"r","refills":["7d"],"left":1,"usable":true}],"sizing":{"weighed":0,"answers":0,"rises":[]}},
          "fake/b":{"windows":[{"name":"7d","used":0.5,"resetsAt":9000000000}],"scoped":[],"resets":[],"sizing":{"weighed":0,"answers":0,"rises":[]}}},
         "router":{"holds":[{"conversation":"talk","model":"m","account":"fake/a","warmUntil":9000000000}]},"clients":{}}
        """#.utf8))
        let accounts = try Accounts(storage: Storage(loadAccounts: { stored }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { memory }, storeMemory: { _ in }))
        #expect(try await accounts.candidates(provider: "fake", pin: nil, folder: nil, conversation: nil, model: nil).accounts.map(\.label) == ["b", "a"])
        let told = try await accounts.status().first
        #expect(told?.plan?.multiple == 20 && told?.scoped.map(\.name) == ["model"] && told?.resets.map(\.id) == ["r"] && told?.warmConversations == 1)
        // The file as 1.2.1 wrote it, holding conversations by name alone: what it knew by account is still read.
        let held = try JSONDecoder().decode(Memory.self, from: Data(#"{"accounts":{"fake/a":{"windows":[],"scoped":[],"resets":[],"sizing":{"weighed":0,"answers":0,"rises":[]}}},"router":{"holds":{"talk":{"account":"fake/a","warmUntil":9000000000}}},"clients":{}}"#.utf8))
        #expect(held.accounts.keys.sorted() == ["fake/a"])
        // The file as 1.2.5 wrote it, its rises weighed by a table of models: they are seen again, and the rest is read.
        let weighed = try JSONDecoder().decode(Memory.self, from: Data(#"{"accounts":{"fake/a":{"plan":{"name":"Big","multiple":20,"business":false,"price":200},"windows":[],"scoped":[],"resets":[],"sizing":{"weighed":5,"answers":2,"rises":[2400000,2500000]}}},"router":{"holds":[]},"clients":{}}"#.utf8))
        #expect(weighed.accounts["fake/a"]?.plan?.multiple == 20 && weighed.accounts["fake/a"]?.sizing == Sizing())
        // The file as 0.11.0 wrote it: what it knew by account is relearned.
        let older = try JSONDecoder().decode(Memory.self, from: Data(#"{"usage":{"fake/a":[]},"plans":{},"router":{"holds":{}}}"#.utf8))
        #expect(older.accounts.isEmpty)
    }

    /// An account whose answer breaks off is no longer at work on it: its bars would otherwise play until the relay restarts.
    @Test func anAccountIsNoLongerAtWorkOnAnAnswerThatBrokeOffOrNeverCame() async throws {
        let provider = try Server(port: 47628) { _, writer in
            try await writer.send(200, headers: [], body: AsyncThrowingStream<Data, any Error> { $0.yield(Data("x".utf8)); $0.finish(throwing: CancellationError()) })
        }
        try await provider.start()
        let account = Account(provider: "fake", subject: "a", organization: nil, label: "a", accessToken: "", refreshToken: "", expiresAt: .distantFuture)
        func relay(upstream: Int, port: UInt16) throws -> (Relay, Server) {
            let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:\(upstream)")!)], storage: Storage(loadAccounts: { [account] }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }), port: port)
            return (relay, try Server(port: port) { try await relay.handle($0, $1) })
        }
        let (broken, first) = try relay(upstream: 47628, port: 47629)
        try await first.start()
        _ = try? await HTTPCall.send("GET", URL(string: "http://127.0.0.1:47629/fake/v1/thing")!)
        #expect(try await broken.status().map(\.streaming) == [0])
        // Nothing listens there.
        let (unreached, second) = try relay(upstream: 1, port: 47630)
        try await second.start()
        _ = try? await HTTPCall.send("GET", URL(string: "http://127.0.0.1:47630/fake/v1/thing")!)
        #expect(try await unreached.status().map(\.streaming) == [0])
        withExtendedLifetime((provider, first, second)) {}
    }

    /// A pool weighs its accounts by size, so one sized wrongly misstates how much of the pool is left.
    @Test func accountsAreSizedByTheirPlansUntilTheirWeeksHaveShownWhatAPointOfEachCosts() async throws {
        let stored = ["a", "b"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        let accounts = try Accounts(
            storage: Storage(loadAccounts: { stored }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }),
            formulas: ["fake": Formula(output: 2, cacheWrite: 1, cacheRead: 0, basic: 100, sizes: [:])]
        )
        func week(_ points: Int) -> [Window] { [Window(name: "7d", used: Double(points) / 100, resetsAt: Date(timeIntervalSinceReferenceDate: 9_000_000_000))] }
        func near(_ sizes: [Double], _ expected: [Double]) -> Bool { zip(sizes, expected).allSatisfy { abs($0 - $1) < 0.001 } }
        for account in stored { await accounts.record(Usage(plan: Plan(name: "Big", multiple: 3, business: false, price: nil), windows: week(0)), for: account.id) }
        // Three of the basic plan's hundred.
        #expect(try await accounts.status().map(\.size) == [300, 300])

        var spend = Spend()
        spend.model = "m"
        spend.output = 50
        for point in 1...10 {
            for _ in 0..<4 { await accounts.spent(spend, by: stored[0].id, for: "default", folder: nil, conversation: nil, since: Date()) }
            for _ in 0..<8 { await accounts.spent(spend, by: stored[1].id, for: "default", folder: nil, conversation: nil, since: Date()) }
            for account in stored { await accounts.answered(account.id, reporting: week(point)) }
        }
        // A point of a's week rose on four answers of fifty tokens written out, which weigh two apiece, and of
        // b's on eight: b holds twice what a does, and on one plan the two are, in the middle, as big as it.
        let seen = try await accounts.status()
        #expect(near(seen.map(\.size), [200, 400]) && seen.map(\.spread) == [0, 0])

        // Upgraded, a's week reads a fifth of what it did; the points of the old one would have it weighed
        // as the smaller plan, so it is sized by the new plan again, and b, sized alone, is as big as its plan.
        await accounts.record(Usage(plan: Plan(name: "Bigger", multiple: 15, business: false, price: nil), windows: week(2)), for: stored[0].id)
        let upgraded = try await accounts.status()
        #expect(near(upgraded.map(\.size), [1500, 300]) && upgraded.map(\.spread) == [nil, 0])
    }

    @Test func aSignInStartedForAProfileLandsThereAndOneForNoProfileStaysPut() async throws {
        let work = try JSONDecoder().decode(Config.self, from: Data(#"{"profiles":{"work":{}}}"#.utf8))
        let stored = OSAllocatedUnfairLock(initialState: (accounts: [Account](), config: work))
        let storage = Storage(
            loadAccounts: { stored.withLock { $0.accounts } }, storeAccounts: { next in stored.withLock { $0.accounts = next } },
            config: { stored.withLock { $0.config } }, storeConfig: { next in stored.withLock { $0.config = next } }, loadMemory: { Memory() }, storeMemory: { _ in }
        )
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:1")!, signsInAs: "w")], storage: storage, port: 47616)
        let server = try Server(port: 47616) { try await relay.handle($0, $1) }
        try await server.start()

        #expect(try await HTTPCall.send("GET", URL(string: "http://localhost:47616/login/fake?profile=nowhere")!).status == 404)
        #expect(try await HTTPCall.send("GET", URL(string: "http://localhost:47616/login/fake?profile=work")!).status == 200)
        #expect(try await relay.status().map(\.profile) == ["work"])
        // Signing the same account in again, for no profile, renews it where it is.
        #expect(try await HTTPCall.send("GET", URL(string: "http://localhost:47616/login/fake")!).status == 200)
        #expect(try await relay.status().map(\.profile) == ["work"])
        withExtendedLifetime(server) {}
    }

    @Test func aSignInInSomeoneElsesBrowserIsFinishedWithWhatItShowedAndExchangedWhereItWasSent() async throws {
        let work = try JSONDecoder().decode(Config.self, from: Data(#"{"profiles":{"work":{}}}"#.utf8))
        let stored = OSAllocatedUnfairLock(initialState: (accounts: [Account](), config: work))
        let storage = Storage(
            loadAccounts: { stored.withLock { $0.accounts } }, storeAccounts: { next in stored.withLock { $0.accounts = next } },
            config: { stored.withLock { $0.config } }, storeConfig: { next in stored.withLock { $0.config = next } }, loadMemory: { Memory() }, storeMemory: { _ in }
        )
        let page = URL(string: "https://fake.example/code")!
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:1")!, remoteRedirect: page, signsInAs: "w")], storage: storage, port: 47641)
        let server = try Server(port: 47641) { try await relay.handle($0, $1) }
        try await server.start()

        // The address to send is said, not gone to; their browser lands on the provider's page.
        let asked = try await HTTPCall.send("GET", URL(string: "http://localhost:47641/login/fake?remote=1&profile=work")!)
        let sent = String(decoding: asked.body, as: UTF8.self)
        #expect(asked.status == 200 && sent.hasPrefix(page.absoluteString))
        let (code, state) = try #require(signInCode(sent))
        #expect(try await HTTPCall.send("GET", URL(string: "http://localhost:47641/callback?code=\(code)&state=\(state)")!).status == 200)
        #expect(try await relay.status().map(\.profile) == ["work"])
        #expect(stored.withLock { $0.accounts.map(\.accessToken) } == [page.absoluteString])
        withExtendedLifetime(server) {}
    }

    /// An account whose sign-in is gone is signed in again as itself: its provider's page is told whom to
    /// sign in, and a sign-in that comes back as anyone else changes nothing.
    @Test func anAccountIsSignedInAgainAsItselfAndNoOther() async throws {
        let gone = Account(provider: "fake", subject: "x", organization: nil, label: "x", accessToken: "", refreshToken: "revoked", expiresAt: .distantPast)
        let stored = OSAllocatedUnfairLock(initialState: [gone])
        let storage = Storage(loadAccounts: { stored.withLock { $0 } }, storeAccounts: { next in stored.withLock { $0 = next } }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in })
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:1")!, signsInAs: "w")], storage: storage, port: 47642)
        let server = try Server(port: 47642) { try await relay.handle($0, $1) }
        try await server.start()
        func login(_ query: String) async throws -> Int { try await HTTPCall.send("GET", URL(string: "http://localhost:47642/login/fake\(query)")!).status }

        // Its renewal is refused for good, so it is signed out.
        _ = try await HTTPCall.send("POST", URL(string: "http://localhost:47642/fake/v1/messages")!)
        #expect(try await relay.status().map(\.signedOut) == [true])
        #expect(try await login("?account=nobody") == 404)
        // The browser was signed in as w: nothing is stored, and x is still signed out.
        #expect(try await login("?account=x") == 409)
        #expect(stored.withLock { $0 } == [gone])
        #expect(try await relay.status().map(\.signedOut) == [true])
        // Signing an account in anew, the page is told no one; signing it in again, it is told whom.
        #expect(try await login("") == 200)
        #expect(try await login("?account=w") == 200)
        #expect(stored.withLock { $0.map(\.refreshToken) } == ["revoked", "w"])
        withExtendedLifetime(server) {}
    }

    /// An account its owner wants back is sent no work, not even by a pin, and has none of its resets used
    /// unasked, until it is resumed. What is seen of it is still said.
    @Test func aPausedAccountServesNothingAndHasNoResetUsedUntilResumed() async throws {
        let stored = ["a", "b"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        // b has a reset that lapses within the hour, on a week it has used some of: one used unasked if any is.
        let lapses = Date().addingTimeInterval(3600).timeIntervalSinceReferenceDate
        let memory = try JSONDecoder().decode(Memory.self, from: Data(#"""
        {"accounts":{"fake/b":{"windows":[{"name":"7d","used":0.2,"resetsAt":9000000000}],"scoped":[],
          "resets":[{"id":"r","refills":["7d"],"left":1,"usable":true,"expiresAt":\#(lapses)}],"sizing":{}}}}
        """#.utf8))
        let config = OSAllocatedUnfairLock(initialState: try JSONDecoder().decode(Config.self, from: Data(#"{"autoResets":true,"paused":["fake/b"]}"#.utf8)))
        let accounts = try Accounts(storage: Storage(loadAccounts: { stored }, storeAccounts: { _ in }, config: { config.withLock { $0 } }, storeConfig: { _ in }, loadMemory: { memory }, storeMemory: { _ in }))
        func pinned(_ label: String?) async throws -> (accounts: [String], paused: Bool) {
            let found = try await accounts.candidates(provider: "fake", pin: label, folder: nil, conversation: nil, model: nil)
            return (found.accounts.map(\.label), found.paused)
        }
        #expect(try await pinned(nil).accounts == ["a"])
        let toB = try await pinned("b")
        #expect(toB.accounts.isEmpty && toB.paused)
        #expect(await accounts.due(stored[1]) == nil)
        #expect(try await accounts.status().map(\.paused) == [false, true])

        config.withLock { $0.pause("fake", "b", false) }
        #expect(try await pinned("b").accounts == ["b"])
        #expect(await accounts.due(stored[1])?.id == "r")
    }

    @Test func aPinDoesNotReachIntoAnotherProfile() async throws {
        let config = try JSONDecoder().decode(Config.self, from: Data(#"{"profiles":{"work":{"accounts":["w"]}}}"#.utf8))
        let stored = ["w", "mine"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) }
        let accounts = try Accounts(storage: Storage(loadAccounts: { stored }, storeAccounts: { _ in }, config: { config }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }))
        // A caller with no folder is doing the default profile's work.
        #expect(try await accounts.candidates(provider: "fake", pin: "w", folder: nil, conversation: nil, model: nil).accounts.isEmpty)
        #expect(try await accounts.candidates(provider: "fake", pin: "mine", folder: nil, conversation: nil, model: nil).accounts.map(\.label) == ["mine"])
    }

    @Test func aReadingIsALineOfHistoryOnlyWhenItSaysSomethingNew() async throws {
        let stored = [Account(provider: "fake", subject: "a", organization: nil, label: "a", accessToken: "", refreshToken: "", expiresAt: .distantFuture)]
        let lines = OSAllocatedUnfairLock(initialState: [Sample]())
        let accounts = try Accounts(storage: Storage(
            loadAccounts: { stored }, storeAccounts: { _ in }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in },
            appendSample: { sample in lines.withLock { $0.append(sample) } }
        ))
        let reset = Date().addingTimeInterval(86400)
        await accounts.answered("fake/a", reporting: [Window(name: "7d", used: 0.4, resetsAt: reset)])
        // The same reading again, its reset a second off as providers report it.
        await accounts.answered("fake/a", reporting: [Window(name: "7d", used: 0.4, resetsAt: reset.addingTimeInterval(1))])
        await accounts.answered("fake/a", reporting: [Window(name: "7d", used: 0.41, resetsAt: reset)])
        // The provider's two sources round a point apart; a real fall, as at a reset, is kept.
        await accounts.answered("fake/a", reporting: [Window(name: "7d", used: 0.4, resetsAt: reset)])
        await accounts.answered("fake/a", reporting: [Window(name: "7d", used: 0.1, resetsAt: reset)])
        #expect(lines.withLock { $0.map { $0.windows.map(\.used) } } == [[0.4], [0.41], [0.1]])
        // A model's own share of the week moving is news too, though the week reads the same.
        for share in [0.2, 0.2, 0.3] {
            await accounts.record(Usage(plan: nil, windows: [Window(name: "7d", used: 0.1, resetsAt: reset)], scoped: [Window(name: "fable", used: share, resetsAt: reset)]), for: "fake/a")
        }
        #expect(lines.withLock { $0.dropFirst(3).map { $0.scoped?.first?.used } } == [0.2, 0.3])
        #expect(lines.withLock { $0.first?.account } == "a")
    }

    @Test func aRemovedAccountIsForgottenAndOnlyDeleteRemoves() async throws {
        let stored = OSAllocatedUnfairLock(initialState: ["a", "b"].map { Account(provider: "fake", subject: $0, organization: nil, label: $0, accessToken: "", refreshToken: "", expiresAt: .distantFuture) })
        let storage = Storage(loadAccounts: { stored.withLock { $0 } }, storeAccounts: { next in stored.withLock { $0 = next } }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in })
        let relay = try Relay(providers: [Fake(upstream: URL(string: "http://127.0.0.1:1")!)], storage: storage, port: 47614)
        let server = try Server(port: 47614) { try await relay.handle($0, $1) }
        try await server.start()

        let address = URL(string: "http://127.0.0.1:47614/accounts/fake/a")!
        #expect(try await HTTPCall.send("GET", address).status == 405)
        #expect(try await HTTPCall.send("DELETE", address).status == 200)
        #expect(stored.withLock { $0.map(\.label) } == ["b"])
        #expect(try await relay.status().map(\.label) == ["b"])
        #expect(try await HTTPCall.send("DELETE", address).status == 404)
        withExtendedLifetime(server) {}
    }

    @Test func anAnswerUnderWayIsFinishedWhileAnotherCopyTakesThePort() async throws {
        let old = try Server(port: 47640) { _, writer in
            try await writer.send(200, headers: [], body: AsyncStream<Data> { pieces in
                Task {
                    for piece in 0..<5 {
                        try? await Task.sleep(for: .milliseconds(200))
                        pieces.yield(Data("\(piece)".utf8))
                    }
                    pieces.finish()
                }
            })
        }
        try await old.start()
        let address = URL(string: "http://127.0.0.1:47640/")!
        async let underWay = HTTPCall.send("GET", address)
        try await Task.sleep(for: .milliseconds(300))

        let drained = Task { await old.drain { false } }
        var new = try Server(port: 47640) { _, writer in try await writer.send(200, text: "new") }
        // The port is free once the old one has let go of it, which is within its next turn.
        for attempt in 0... {
            do { try await new.start(); break } catch where attempt < 50 {
                try await Task.sleep(for: .milliseconds(20))
                new = try Server(port: 47640) { _, writer in try await writer.send(200, text: "new") }
            }
        }
        #expect(String(decoding: try await HTTPCall.send("GET", address).body, as: UTF8.self) == "new")
        #expect(String(decoding: try await underWay.body, as: UTF8.self) == "01234")
        await drained.value
        withExtendedLifetime(new) {}
    }

    @Test func aSignInAnotherCopySavedIsKeptWhenThisOneSavesItsOwn() async throws {
        @Sendable func account(_ name: String, token: String = "") -> Account { Account(provider: "fake", subject: name, organization: nil, label: name, accessToken: token, refreshToken: "", expiresAt: .distantFuture) }
        let stored = OSAllocatedUnfairLock(initialState: [account("a")])
        let accounts = try Accounts(storage: Storage(loadAccounts: { stored.withLock { $0 } }, storeAccounts: { next in stored.withLock { $0 = next } }, config: { Config() }, storeConfig: { _ in }, loadMemory: { Memory() }, storeMemory: { _ in }))
        // Another copy signs b in, which this one has not read.
        stored.withLock { $0.append(account("b")) }
        try await accounts.save(account("a", token: "renewed"))
        #expect(stored.withLock { $0.map(\.label) } == ["a", "b"])
        #expect(stored.withLock { $0.first?.accessToken } == "renewed")
    }
}
