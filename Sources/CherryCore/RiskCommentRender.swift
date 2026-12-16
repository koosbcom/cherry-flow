import Foundation

/// The body of the risk comment posted on a PR (stub, step red).
public func renderRiskComment(_ ev: RiskEvaluation, lang: RiskLanguage, ratedAt: Date) -> String { "" }

/// SHA-256 of a risk comment body without its `Rated …` line (stub, step red).
public func riskBodyHash(_ body: String) -> String { "" }
