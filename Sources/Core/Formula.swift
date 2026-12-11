import Foundation

/// How a provider's meter counts tokens: what a token of each kind weighs beside one read new, as
/// `script/fit.py` fits it to the histories, and what a point of the week is taken to hold on each plan.
/// What a model's tokens weigh beside another's is not written here: it is learned from the rises (`Fit`).
public struct Formula: Sendable {
    let output, cacheWrite, cacheRead: Double
    /// The weighed tokens in a point of the week on the basic plan, and on the plans of a multiple that
    /// do not hold that many of the basic one: what an account is taken to hold until it has shown it.
    let basic: Double
    let sizes: [Int: Double]

    public init(output: Double, cacheWrite: Double, cacheRead: Double, basic: Double, sizes: [Int: Double]) {
        (self.output, self.cacheWrite, self.cacheRead, self.basic, self.sizes) = (output, cacheWrite, cacheRead, basic, sizes)
    }

    func weigh(_ spend: Spend) -> Double {
        Double(spend.input) + output * Double(spend.output) + cacheWrite * Double(spend.cacheWrite) + cacheRead * Double(spend.cacheRead)
    }

    func size(of plan: Plan?) -> Double {
        let multiple = plan?.multiple ?? 1
        return sizes[multiple] ?? basic * Double(multiple)
    }
}

/// What an account's week was seen to cost: the tokens it answered with between one rise of the week and
/// the next, by model, at the last rises.
struct Sizing: Codable, Equatable {
    /// The week as it read at its last rise.
    private var from: Window?
    /// What it has answered with since: the weighed tokens by model, and in how many answers.
    private var answered: [String: Double] = [:]
    private var answers = 0
    private(set) var rises: [Rise] = []

    init() {}

    /// An older Sluice kept its rises weighed by a table of models, and not by model: they are seen again.
    init(from decoder: any Decoder) throws {
        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        guard let rises = try? keyed.decode([Rise].self, forKey: .rises), let answered = try? keyed.decode([String: Double].self, forKey: .answered) else { return }
        (from, self.answered, answers, self.rises) = (try keyed.decodeIfPresent(Window.self, forKey: .from), answered, try keyed.decode(Int.self, forKey: .answers), rises)
    }

    /// `model` is what answered: its name, and its speed where that is not the usual one, which may be
    /// counted otherwise.
    mutating func answered(_ model: String, weighing tokens: Double) {
        answered[model, default: 0] += tokens
        answers += 1
    }

    /// The week now reads `budget`. Risen within the same week, what was answered since is what those
    /// points cost, unless too little was answered to have raised it. A new week, or one given back,
    /// starts the count over.
    mutating func read(_ budget: Window) {
        guard let from, from.settled.resetsAt == budget.settled.resetsAt, budget.used >= from.used else { return start(at: budget) }
        let points = ((budget.used - from.used) * 100).rounded()
        guard points >= 1 else { return }
        if answers >= 3 { rises = (rises + [Rise(points: points, tokens: answered)]).suffix(120) }
        start(at: budget)
    }

    private mutating func start(at budget: Window) {
        (from, answered, answers) = (budget, [:], 0)
    }
}
