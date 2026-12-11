import Foundation
import CherryCore

// CF-211: feature ideas the iPad sent to CherryAgent wait in feature-ideas.json. When the board loads, each new one becomes a
// New feature draft (`importIdeas`), so the interview carries on here. Only the app writes the draft files.

extension AppModel {
    /// Turns ideas not imported yet into drafts, saves the drafts, then marks the ideas, all under the inbox's lock.
    /// Ideas already drafted on any board are only marked, so an import cut short never makes a second draft elsewhere.
    func importFeatureIdeas() {
        guard !sample, canPlanFeatures else { return }
        let file = featureIdeasFile(folder: AppModel.support)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        var titles: [String] = []
        do {
            try changeFeatureIdeas(file) { inbox in
                var drafts = featureDrafts
                let made = importIdeas(&inbox, into: &drafts, now: Date(), drafted: featureDraftIDs(in: AppModel.support))
                guard !made.isEmpty else { return } // marking ideas drafted elsewhere still writes the inbox
                for id in Set(drafts.drafts.keys).subtracting(featureDrafts.drafts.keys) { if var d = drafts.draft(id) { settleIdeaProject(&d); drafts.save(d) } }
                try commitFeatureDrafts(drafts) // throws before the inbox is written, so the ideas stay new
                titles = made
            }
        } catch {
            report(AnswerTrouble(title: "New feature", message: "Feature ideas from your iPad could not be turned into drafts: \(error.localizedDescription)", card: ""))
            return
        }
        guard !titles.isEmpty else { return }
        say(titles.map { "New feature idea from your iPad: \($0)" }.joined(separator: "\n"))
    }

    /// The project as the Mac spells it, with its stage defaults like a draft started here. A project the Mac doesn't know is
    /// cleared, so the flow asks for one (`pickFeatureProject`) before the interview starts.
    private func settleIdeaProject(_ d: inout FeatureDraft) {
        let known = projectsWithAdded
        if !d.project.isEmpty, !known.isEmpty {
            d.project = known.first { $0.compare(d.project, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame } ?? ""
        }
        if !d.project.isEmpty { d.deliverable.stages = defaultStageChoices(projectBook.projects[d.project]) }
    }
}
