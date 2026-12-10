import CherryCore
import SwiftUI

// Part C: how explanations look. Stubs until built; part D uses these names.

/// Who said something on the Decisions screen. Shown as a label and spoken first, never told by colour or side alone.
enum Speaker: Equatable {
    case you, builder, verifier, decider, dispatcher, helper
    var name: String {
        switch self {
        case .you: "You"
        case .builder: "Builder"
        case .verifier: "Verifier"
        case .decider: "Decider"
        case .dispatcher: "Dispatcher"
        case .helper: "Helper"
        }
    }
}

/// One message: the speaker's label and symbol, then the content on a solid fill. Yours sits on the right.
/// VoiceOver reads it as one element starting with "<name> said:" and `spoken`.
struct MessageRow<Content: View>: View {
    let speaker: Speaker
    var detail: String? = nil
    var spoken: String
    @ViewBuilder var content: Content
    var body: some View { VStack(alignment: .leading) { Text(speaker.name); content } }
}

/// Blocks drawn with the app's own views.
struct ExplainBlocksView: View {
    let blocks: [ExplainBlock]
    var body: some View { VStack(alignment: .leading) { ForEach(Array(blocks.enumerated()), id: \.offset) { _, b in Text(b.texts.joined(separator: " ")) } } }
}

/// The facts from the app's own data: project, feature, deliverable, how long it has waited, what it unblocks, the pull request.
struct FactsStrip: View {
    let facts: DecisionFacts
    var body: some View { Text(facts.project) }
}

/// The top of a decision: the brief when it is there, else the agent's question. `original` is the agent's own words, one click away.
struct BriefCard: View {
    let brief: DecisionBrief?
    let facts: DecisionFacts
    let original: String
    let speaker: Speaker
    var working = false
    /// The brief's reply text, shown when it could not be read as a brief.
    var fallback: String? = nil
    var body: some View { VStack(alignment: .leading) { FactsStrip(facts: facts); Text(brief?.problem ?? original) } }
}
