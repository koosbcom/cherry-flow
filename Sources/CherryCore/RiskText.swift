import Foundation

// The risk comment's words in each language a repo can pick. They live here rather than in the app's catalogs
// because the language is set per repo, not by the Mac running the app. Rule reasons (`Rated.why`) stay as the rules wrote them.

/// The words of one language for the risk comment.
public struct RiskText: Sendable {
    public var heading: @Sendable (_ door: String, _ radius: String) -> String
    public var door: @Sendable (Door) -> String
    public var radius: @Sendable (Radius) -> String
    public var oneWayCallout: String
    public var hardToUndoCallout: String
    /// Start of the `Rated …` line, which the body hash leaves out.
    public var ratedPrefix: String
    public var rated: @Sendable (_ sha7: String, _ utc: String, _ reaches: String) -> String
    public var tableHeader: String
    public var doorLabel: String
    public var radiusLabel: String
    public var effortLabel: String
    public var judgeLabel: String
    public var autoMergeLabel: String
    public var effortRating: @Sendable (_ withinLimit: Bool) -> String
    public var effortWhy: @Sendable (_ lines: Int, _ files: Int, _ limit: Int) -> String
    public var noReason: String
    public var raisedBy: String
    public var judgeAgreed: String
    public var judgeAgreedWhy: String
    public var judgeRaised: String
    public var judgeRaisedWhat: @Sendable (_ what: String, _ why: String) -> String
    public var raisedRadius: @Sendable (Radius) -> String
    public var raisedDoor: @Sendable (Door) -> String
    public var judgeLower: String
    public var judgeLowerWhy: @Sendable (_ why: String) -> String
    public var judgePending: String
    public var judgePendingWhy: String
    public var judgePartial: String
    public var judgePartialWhy: String
    public var judgeFailed: String
    public var judgeFailedWhy: @Sendable (_ reason: String) -> String
    public var autoMergeRating: @Sendable (AutoMergeRow) -> String
    public var autoMergeOff: String
    public var autoMergeEligible: @Sendable (_ missing: String) -> String
    public var autoMergeNothingMissing: String
    public var autoMergeNotEligible: @Sendable (_ reasons: String) -> String
    public var autoMergeMerged: @Sendable (_ sha7: String) -> String
    public var autoMergePaused: @Sendable (_ revertPr: Int) -> String
    public var autoMergeNotForThisPR: @Sendable (_ kind: String) -> String
    public var prKind: @Sendable (RiskPRKind) -> String
    public var signalsSummary: String
    public var signalGroups: [String]
    public var importers: @Sendable (_ direct: Int, _ total: Int, _ method: String) -> String
    public var filesHeading: @Sendable (_ count: Int) -> String
    public var noSignals: String
    public var judgeSummary: String
    public var noEvidence: String
    public var blindSpotsSummary: String
    public var blindSpotsIntro: String
    public var blindSpots: [String]
    public var more: @Sendable (_ count: Int) -> String

    public static func of(_ lang: RiskLanguage) -> RiskText {
        switch lang {
        case .en: return en
        case .ptBR: return ptBR
        }
    }

    // MARK: en

    public static let en = RiskText(
        heading: { door, radius in "## Cherry Flow risk: \(door) · \(radius) blast radius" },
        door: { $0.rawValue },
        radius: { $0.rawValue },
        oneWayCallout: "**One-way door.**",
        hardToUndoCallout: "**Hard to undo.**",
        ratedPrefix: "Rated commit `",
        rated: { sha7, utc, reaches in "Rated commit `\(sha7)` · \(utc) · merge reaches \(reaches)" },
        tableHeader: "| | Rating | Why |",
        doorLabel: "Door",
        radiusLabel: "Blast radius",
        effortLabel: "Review effort",
        judgeLabel: "AI judge",
        autoMergeLabel: "Auto-merge",
        effortRating: { $0 ? "within limit" : "over limit" },
        effortWhy: { lines, files, limit in "\(lines) non-test lines in \(files) files (limit \(limit))" },
        noReason: "no reason recorded",
        raisedBy: "raised by AI judge:",
        judgeAgreed: "agreed",
        judgeAgreedWhy: "agreed with the rules",
        judgeRaised: "raised",
        judgeRaisedWhat: { what, why in "raised \(what): \(why)" },
        raisedRadius: { "blast radius to \($0.rawValue)" },
        raisedDoor: { "door to \($0.rawValue)" },
        judgeLower: "rules kept",
        judgeLowerWhy: { why in "rated it lower, the rules' rating stays: \(why)" },
        judgePending: "pending",
        judgePendingWhy: "pending: the AI judge has not answered for this commit yet",
        judgePartial: "partial",
        judgePartialWhy: "partial: the AI judge read only part of the diff",
        judgeFailed: "failed",
        judgeFailedWhy: { reason in "failed: \(reason)" },
        autoMergeRating: { row in
            switch row {
            case .off: return "off"
            case .eligible: return "eligible"
            case .notEligible: return "not eligible"
            case .merged: return "merged"
            case .paused: return "paused"
            case .notForThisPR: return "not for this PR"
            }
        },
        autoMergeOff: "Off for this repo",
        autoMergeEligible: { missing in "Eligible: merges when \(missing)" },
        autoMergeNothingMissing: "nothing is missing",
        autoMergeNotEligible: { reasons in "Not eligible: \(reasons)" },
        autoMergeMerged: { sha7 in "Merged at \(sha7)" },
        autoMergePaused: { pr in "Paused after revert of #\(pr)" },
        autoMergeNotForThisPR: { kind in "Not for this PR (\(kind))" },
        prKind: { kind in
            switch kind {
            case .task: return "task PR"
            case .featureBranch: return "feature branch"
            case .stage: return "stage"
            case .promote: return "promote"
            case .single: return "single PR"
            }
        },
        signalsSummary: "Signals",
        signalGroups: ["Hard blocks", "Data-deleting SQL", "Renaming SQL", "Weakened tests", "Blocking suppressions",
                       "Listed suppressions", "Removed resources", "Release version", "Removed keys", "Schema removals"],
        importers: { direct, total, method in "Importers: \(direct) direct, \(total) total (\(method))" },
        filesHeading: { count in "Files (\(count))" },
        noSignals: "No signal found.",
        judgeSummary: "AI judge evidence",
        noEvidence: "No evidence from the AI judge.",
        blindSpotsSummary: "Blind spots",
        blindSpotsIntro: "Neither the rules nor the AI judge can see:",
        blindSpots: ["dynamic imports", "reflection", "runtime config", "events and message queues", "other repos and services"],
        more: { count in "… and \(count) more" }
    )

    // MARK: pt-BR

    public static let ptBR = RiskText(
        heading: { door, radius in "## Risco Cherry Flow: \(door) · raio de impacto \(radius)" },
        door: ptDoor,
        radius: ptRadius,
        oneWayCallout: "**Porta sem volta.**",
        hardToUndoCallout: "**Difícil de desfazer.**",
        ratedPrefix: "Commit avaliado `",
        rated: { sha7, utc, reaches in "Commit avaliado `\(sha7)` · \(utc) · o merge chega a \(reaches)" },
        tableHeader: "| | Nota | Motivo |",
        doorLabel: "Porta",
        radiusLabel: "Raio de impacto",
        effortLabel: "Esforço de revisão",
        judgeLabel: "Juiz de IA",
        autoMergeLabel: "Auto-merge",
        effortRating: { $0 ? "dentro do limite" : "acima do limite" },
        effortWhy: { lines, files, limit in "\(lines) linhas fora de teste em \(files) arquivos (limite \(limit))" },
        noReason: "nenhum motivo registrado",
        raisedBy: "elevada pelo juiz de IA:",
        judgeAgreed: "concordou",
        judgeAgreedWhy: "concordou com as regras",
        judgeRaised: "elevou",
        judgeRaisedWhat: { what, why in "elevou \(what): \(why)" },
        raisedRadius: { radius in "o raio de impacto para \(ptRadius(radius))" },
        raisedDoor: { door in "a porta para \(ptDoor(door))" },
        judgeLower: "regras mantidas",
        judgeLowerWhy: { why in "deu nota menor, a nota das regras fica: \(why)" },
        judgePending: "pendente",
        judgePendingWhy: "pendente: o juiz de IA ainda não respondeu para este commit",
        judgePartial: "parcial",
        judgePartialWhy: "parcial: o juiz de IA leu só parte do diff",
        judgeFailed: "falhou",
        judgeFailedWhy: { reason in "falhou: \(reason)" },
        autoMergeRating: { row in
            switch row {
            case .off: return "desligado"
            case .eligible: return "elegível"
            case .notEligible: return "não elegível"
            case .merged: return "mergeado"
            case .paused: return "pausado"
            case .notForThisPR: return "não vale para este PR"
            }
        },
        autoMergeOff: "Desligado neste repo",
        autoMergeEligible: { missing in "Elegível: mergeia quando \(missing)" },
        autoMergeNothingMissing: "nada falta",
        autoMergeNotEligible: { reasons in "Não elegível: \(reasons)" },
        autoMergeMerged: { sha7 in "Mergeado em \(sha7)" },
        autoMergePaused: { pr in "Pausado após o revert do #\(pr)" },
        autoMergeNotForThisPR: { kind in "Não vale para este PR (\(kind))" },
        prKind: { kind in
            switch kind {
            case .task: return "PR da tarefa"
            case .featureBranch: return "branch da entrega"
            case .stage: return "stage"
            case .promote: return "promote"
            case .single: return "PR único"
            }
        },
        signalsSummary: "Sinais",
        signalGroups: ["Bloqueios", "SQL que apaga dados", "SQL que renomeia", "Testes enfraquecidos", "Supressões que bloqueiam",
                       "Supressões listadas", "Recursos removidos", "Versão de release", "Chaves removidas", "Remoções de schema"],
        importers: { direct, total, method in "Importadores: \(direct) diretos, \(total) no total (\(method))" },
        filesHeading: { count in "Arquivos (\(count))" },
        noSignals: "Nenhum sinal encontrado.",
        judgeSummary: "Evidência do juiz de IA",
        noEvidence: "O juiz de IA não trouxe evidência.",
        blindSpotsSummary: "Pontos cegos",
        blindSpotsIntro: "Nem as regras nem o juiz de IA enxergam:",
        blindSpots: ["imports dinâmicos", "reflection", "config de runtime", "eventos e filas de mensagens", "outros repos e serviços"],
        more: { count in "… e mais \(count)" }
    )
}

@Sendable private func ptDoor(_ door: Door) -> String {
    switch door {
    case .twoWay: return "mão dupla"
    case .hardToUndo: return "difícil de desfazer"
    case .oneWay: return "sem volta"
    }
}

@Sendable private func ptRadius(_ radius: Radius) -> String {
    switch radius {
    case .small: return "pequeno"
    case .medium: return "médio"
    case .large: return "grande"
    }
}
