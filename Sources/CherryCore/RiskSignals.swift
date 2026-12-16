import Foundation

public func fileKind(path: String, testPaths: [String], addedRemoved: [String] = []) -> FileKind { .runtime }

public func riskSignals(files: [String], diff: String, testPaths: [String]) -> RiskSignals { RiskSignals() }
