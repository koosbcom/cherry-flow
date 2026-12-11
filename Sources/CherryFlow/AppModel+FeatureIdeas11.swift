import Foundation
import CherryCore

// CF-211: feature ideas the iPad sent to CherryAgent wait in feature-ideas.json. When the board loads, each new one becomes a
// New feature draft (`importIdeas`), so the interview carries on here. Only the app writes the draft files.

extension AppModel {
    /// Turns ideas not imported yet into drafts, saves the drafts, then marks the ideas, all under the inbox's lock.
    func importFeatureIdeas() {
        guard !sample, canPlanFeatures else { return }
        let file = featureIdeasFile(folder: AppModel.support)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        var titles: [String] = []
        do {
            try changeFeatureIdeas(file) { inbox in
                var drafts = featureDrafts
                let made = importIdeas(&inbox, into: &drafts, now: Date())
                guard !made.isEmpty else { return }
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
}
