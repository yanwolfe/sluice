import Foundation

/// A rise of an account's week: the points it rose by, and the tokens it answered with on the way, weighed
/// by kind and kept by model.
struct Rise: Codable, Equatable {
    let points: Double
    let tokens: [String: Double]
}

/// What a provider's accounts' weeks are seen to hold, fitted together from their last rises: what a
/// model's tokens weigh beside another's, the same on every account, and what a point of each account's
/// week holds in those weights. Least squares, a step at a time: each account's points per weighed token
/// given the weights, then the weights given those, with the rises the fit misses most (use outside
/// Sluice, a point rounded) left out of the next step.
///
/// Weights only say how models compare, so the sizes they give are held to the plans' sizes: the middle
/// account is as big as its plan is taken to be, and one not yet sized, taken as its plan, is in the
/// same measure as the rest.
struct Fit {
    /// A model behind fewer points than this weighs as the heaviest behind more. One weighed too light
    /// would have its account run into its limit unforeseen; one too heavy only moves work off it early.
    static let seen = 20.0
    /// How many rises an account is sized on, at the fewest.
    static let enough = 10

    private(set) var weights: [String: Double] = [:]
    /// By account: the weighed tokens in a point of its week, and how far that varies from rise to rise
    /// as a share of it, half the width of the middle half.
    private(set) var sizes: [String: Double] = [:]
    private(set) var spreads: [String: Double] = [:]

    /// `rises` and `plans` by account: what the provider's accounts rose by, and what their plans are
    /// taken to hold.
    init(rises: [String: [Rise]], plans: [String: Double]) {
        let accounts = rises.keys.filter { rises[$0]!.count >= Self.enough && plans[$0] != nil }.sorted()
        guard !accounts.isEmpty else { return }
        let models = Set(accounts.flatMap { rises[$0]!.flatMap(\.tokens.keys) }).sorted()
        let rows = accounts.indices.flatMap { account in
            rises[accounts[account]]!.map { rise in (account: account, points: rise.points, tokens: models.map { rise.tokens[$0] ?? 0 }) }
        }

        // What a model's weight can be told from: the points it was behind, by its share of each rise's tokens.
        var behind = [Double](repeating: 0, count: models.count)
        for row in rows {
            let total = row.tokens.reduce(0, +)
            if total > 0 { for model in models.indices { behind[model] += row.points * row.tokens[model] / total } }
        }
        let free = models.indices.filter { behind[$0] >= Self.seen }
        let all = models.indices.map { model in rows.map(\.tokens[model]).reduce(0, +) }

        var weights = [Double](repeating: 1, count: models.count)
        var perToken = [Double](repeating: 0, count: accounts.count)
        var kept = Array(rows.indices)
        func weighed(_ row: Int) -> Double { zip(weights, rows[row].tokens).map(*).reduce(0, +) }
        func perTokenOfEach() {
            perToken = accounts.indices.map { account in
                let own = kept.filter { rows[$0].account == account }
                let square = own.map { weighed($0) * weighed($0) }.reduce(0, +)
                return square > 0 ? own.map { rows[$0].points * weighed($0) }.reduce(0, +) / square : 0
            }
        }
        for _ in 0..<25 {
            perTokenOfEach()
            // Least squares with no weight below nought, a weight at a time; the models seen too little are
            // held at the heaviest of the rest, or all alike while none can be told.
            let columns = kept.map { row in rows[row].tokens.map { $0 * perToken[rows[row].account] } }
            let gram = models.indices.map { a in models.indices.map { b in columns.map { $0[a] * $0[b] }.reduce(0, +) } }
            let aim = models.indices.map { a in zip(columns, kept).map { $0[a] * rows[$1].points }.reduce(0, +) }
            for _ in 0..<300 {
                for a in free where gram[a][a] > 0 {
                    let others = zip(gram[a], weights).map(*).reduce(0, +) - gram[a][a] * weights[a]
                    weights[a] = max(0, (aim[a] - others) / gram[a][a])
                }
                let heaviest = free.map { weights[$0] }.max() ?? 1
                for model in models.indices where !free.contains(model) { weights[model] = heaviest }
            }
            let missed = rows.indices.map { abs(rows[$0].points - perToken[rows[$0].account] * weighed($0)) }
            kept = rows.indices.sorted { missed[$0] < missed[$1] }.prefix(rows.count * 9 / 10).sorted()
            // The weights' scale is free, so it is held: they average 1 over the tokens seen.
            let mean = zip(weights, all).map(*).reduce(0, +) / max(all.reduce(0, +), .leastNonzeroMagnitude)
            if mean > 0 { weights = weights.map { $0 / mean } }
        }
        perTokenOfEach()

        let found = accounts.indices.filter { perToken[$0] > 0 }
        guard !found.isEmpty else { return }
        let ratios = found.map { 1 / perToken[$0] / plans[accounts[$0]]! }.sorted()
        let middle = ratios.count % 2 == 1 ? ratios[ratios.count / 2] : (ratios[ratios.count / 2 - 1] + ratios[ratios.count / 2]) / 2
        weights = weights.map { $0 / middle }
        self.weights = Dictionary(uniqueKeysWithValues: zip(models, weights))
        for account in found {
            let size = 1 / perToken[account] / middle
            let each = rows.indices.filter { rows[$0].account == account && rows[$0].points > 0 }.map { weighed($0) / rows[$0].points }.sorted()
            sizes[accounts[account]] = size
            spreads[accounts[account]] = (each[each.count * 3 / 4] - each[each.count / 4]) / 2 / size
        }
    }
}
