import Testing
@testable import SluiceCore

/// Rises made from known truths: what a point of an account's week holds, and what a token of "heavy"
/// weighs beside one of "light". Each rise mixes the two in another share.
private func rises(holding size: Double, heavy: Double = 3) -> [Rise] {
    (0..<30).map { index in
        let points = Double(1 + index % 3), light = Double(index % 10) / 10
        return Rise(points: points, tokens: ["light": points * size * light, "heavy": points * size * (1 - light) / heavy])
    }
}

struct FitTests {
    /// A model the provider counts three times another would otherwise be weighed as anything it was told,
    /// and accounts that mix them otherwise would be sized by their mix.
    @Test func whatAModelWeighsIsLearnedFromTheRisesOfAccountsOfOtherSizes() {
        let fit = Fit(rises: ["a": rises(holding: 100), "b": rises(holding: 300)], plans: ["a": 100, "b": 200])
        #expect(abs(fit.weights["heavy"]! / fit.weights["light"]! - 3) < 0.01)
        #expect(abs(fit.sizes["b"]! / fit.sizes["a"]! - 3) < 0.01)
        // Held to the plans: beside them, the two average one.
        #expect(abs(fit.sizes["a"]! / 100 + fit.sizes["b"]! / 200 - 2) < 0.01)
        #expect(fit.spreads["a"]! < 0.01 && fit.spreads["b"]! < 0.01)
    }

    /// A new model is seen in a few rises before its weight can be told: weighed lightly meanwhile, the
    /// accounts it ran on would be taken to hold more than they do.
    @Test func aModelBehindTooFewPointsWeighsAsTheHeaviestBehindMore() {
        var a = rises(holding: 100)
        // A little of it, counted as nothing.
        a[0] = Rise(points: a[0].points, tokens: a[0].tokens.merging(["new": 10]) { $1 })
        let fit = Fit(rises: ["a": a, "b": rises(holding: 300)], plans: ["a": 100, "b": 200])
        #expect(fit.weights["new"] == fit.weights["heavy"])
    }

    @Test func anAccountIsNotSizedOnFewerThanTenRises() {
        let fit = Fit(rises: ["a": Array(rises(holding: 100).prefix(9)), "b": rises(holding: 300)], plans: ["a": 100, "b": 200])
        #expect(fit.sizes["a"] == nil && fit.sizes["b"] != nil)
    }
}
