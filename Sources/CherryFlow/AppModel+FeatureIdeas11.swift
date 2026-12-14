import Foundation
import CherryCore

// CF-211: feature ideas the iPad sent to CherryAgent wait in feature-ideas.json. When the board loads, each new one becomes a
// New feature draft (`importIdeas`), so the interview carries on here. Only the app writes the draft files.
// The project is resolved against the loaded board when the interview starts (`retryFeature`, `pickFeatureProject`), not here.

extension AppModel {
    /// Turns ideas not imported yet into drafts, saves the drafts, then marks the ideas, all under the inbox's lock.
    /// Ideas already drafted on any board are only marked; when a board's drafts can't be read, the ideas wait for the next load.
    func importFeatureIdeas() {
        guard !sample, canPlanFeatures else { return }
        let file = featureIdeasFile(folder: AppModel.support)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        var titles: [String] = []
        do {
            try changeFeatureIdeas(file) { inbox in
                guard inbox.ideas.contains(where: { !$0.imported }) else { return }
                guard let drafted = featureDraftIDs(in: AppModel.support) else {
                    throw FeatureIdeaError(message: String(localized: "a saved feature drafts file could not be read, so they wait until it can.", table: "AppMessages", bundle: .cherry))
                }
                var drafts = featureDrafts
                let made = importIdeas(&inbox, into: &drafts, now: Date(), drafted: drafted, language: .app)
                guard !made.isEmpty else { return } // marking ideas drafted elsewhere still writes the inbox
                try commitFeatureDrafts(drafts) // throws before the inbox is written, so the ideas stay new
                titles = made
            }
        } catch {
            let why = (error as? FeatureIdeaError)?.message ?? error.localizedDescription
            report(AnswerTrouble(title: String(localized: "New feature", table: "AppMessages", bundle: .cherry), message: String(localized: "Feature ideas from your iPad were not turned into drafts: \(why)", table: "AppMessages", bundle: .cherry), card: ""))
            return
        }
        guard !titles.isEmpty else { return }
        say(titles.map { String(localized: "New feature idea from your iPad: \($0)", table: "AppMessages", bundle: .cherry) }.joined(separator: "\n"))
    }
}
