import Foundation

// New feature (step 4): the shared shapes. An interview settles the deliverable, a planner writes the cards,
// a refuter checks them, and the app creates everything at once. Spec: specs/step-4-new-feature.md.

/// Where an interview stands. The phase track shows these in order.
public enum FeaturePhase: String, Codable, CaseIterable, Sendable {
    case deliverable, research, cards, check, review, created
}

/// How big the helper judges the feature, which sets the question budget.
public enum FeatureSize: String, Codable, CaseIterable, Sendable {
    case small, medium, large
    /// About how many deliverable questions to aim for (decision 26). Past it the helper must propose the lock.
    public var questionBudget: Int { switch self { case .small: 4; case .medium: 7; case .large: 10 } }
}

/// The lines of the deliverable panel. A question names the line its answer fills.
public enum DeliverableField: String, Codable, CaseIterable, Sendable {
    case name, promise, scenarios, runsIn, outOfScope, steps, link
}

/// Production, or a test environment named by the user (decision 5).
public enum RunsIn: Codable, Equatable, Sendable {
    case production
    case test(String)
}

/// "I open X, do Y, I see Z". `id` is S1, S2…; cards cite these ids.
public struct AcceptanceScenario: Codable, Equatable, Sendable {
    public var id: String
    public var text: String
    public init(id: String, text: String) { self.id = id; self.text = text }
}

/// What a draft the app creates from now on starts with for `DeliverableDraft.singlePR`.
public let singlePRByDefault = true

/// The deliverable as the interview builds it. Turned into a `Deliverable` when the feature is created.
public struct DeliverableDraft: Codable, Equatable, Sendable {
    /// The feature name, written as every card's `Topic:` line.
    public var feature: String
    public var name: String
    public var promise: String
    public var scenarios: [AcceptanceScenario]
    public var runsIn: RunsIn?
    public var outOfScope: [String]
    public var steps: String
    public var link: String
    /// Lines filled with a default after "That's enough", shown as defaults until he edits them.
    public var defaulted: Set<DeliverableField>
    /// Step 8: local, dev and prod, each on or off with why it was dropped. Nil for drafts started before step 8, which keep `runsIn`.
    public var stages: [StageChoice]?
    /// One PR per repo for the whole feature instead of one per task. Nil for drafts saved before this mode existed: they keep
    /// one PR per task. New drafts start at `singlePRByDefault`.
    public var singlePR: Bool?
    /// CF-479: points still open when his question limit was reached, each `[NEEDS CLARIFICATION: … — default: … — owner: Sergio]`.
    /// Their own list, so a line with fixed values (where it runs, the stages) never has to hold one. Nil when there are none.
    public var needsClarification: [String]?
    public init(feature: String = "", name: String = "", promise: String = "", scenarios: [AcceptanceScenario] = [], runsIn: RunsIn? = nil,
                outOfScope: [String] = [], steps: String = "", link: String = "", defaulted: Set<DeliverableField> = [], stages: [StageChoice]? = nil,
                singlePR: Bool? = nil, needsClarification: [String]? = nil) {
        self.feature = feature; self.name = name; self.promise = promise; self.scenarios = scenarios; self.runsIn = runsIn
        self.outOfScope = outOfScope; self.steps = steps; self.link = link; self.defaulted = defaulted; self.stages = stages
        self.singlePR = singlePR; self.needsClarification = needsClarification
    }
}

/// One interview question, shaped like a decision: recommendation first, 1 to 3 alternatives, a free answer.
public struct FeatureQuestion: Codable, Equatable, Identifiable, Sendable {
    public struct Option: Codable, Equatable, Sendable {
        public var label: String
        public var detail: String
        public init(label: String, detail: String = "") { self.label = label; self.detail = detail }
    }
    public var id: String
    public var text: String
    /// One line on why it asks.
    public var why: String
    /// What the helper checked in the code before asking, if anything.
    public var checked: String?
    public var field: DeliverableField?
    public var recommended: Option
    public var alternatives: [Option]
    public var multiSelect: Bool
    public init(id: String, text: String, why: String, checked: String? = nil, field: DeliverableField? = nil,
                recommended: Option, alternatives: [Option], multiSelect: Bool = false) {
        self.id = id; self.text = text; self.why = why; self.checked = checked; self.field = field
        self.recommended = recommended; self.alternatives = alternatives; self.multiSelect = multiSelect
    }
}

public struct FeatureAnswer: Codable, Equatable, Sendable {
    public var question: String
    /// Labels picked. Empty when he only typed.
    public var chosen: [String]
    public var typed: String?
    /// Logged so the app can tell how often the recommendation is taken (decision 27).
    public var tookRecommendation: Bool
    public var at: Date
    public init(question: String, chosen: [String], typed: String? = nil, tookRecommendation: Bool, at: Date) {
        self.question = question; self.chosen = chosen; self.typed = typed; self.tookRecommendation = tookRecommendation; self.at = at
    }
}

/// One planned card. `ref` is D1, D2…; inside `desc`, `{{D1}}` stands for that card's id until it exists.
public struct CardDraft: Codable, Equatable, Identifiable, Sendable {
    public var ref: String
    public var title: String
    public var repo: String
    /// The full card contract, with `Topic:`, `Repo:` and `Depends on:` lines.
    public var desc: String
    /// Refs of planned cards (D…) or ids of existing cards (CF-…) it waits for.
    public var dependsOn: [String]
    /// Scenario ids it serves.
    public var scenarios: [String]
    public var isEndToEnd: Bool
    public var isRollout: Bool
    public var size: FeatureSize
    /// Ids of finished cards the planner judged most like this one, best first.
    public var lookAlikes: [String]
    /// Step 8: a stage card Cherry Flow added, or nil.
    public var stage: StageKind?
    /// Step 8: the feature branch a promote card opens into its repo's base, or nil.
    public var promotes: String?
    public var id: String { ref }
    public init(ref: String, title: String, repo: String, desc: String, dependsOn: [String] = [], scenarios: [String] = [],
                isEndToEnd: Bool = false, isRollout: Bool = false, size: FeatureSize = .medium, lookAlikes: [String] = [],
                stage: StageKind? = nil, promotes: String? = nil) {
        self.ref = ref; self.title = title; self.repo = repo; self.desc = desc; self.dependsOn = dependsOn; self.scenarios = scenarios
        self.isEndToEnd = isEndToEnd; self.isRollout = isRollout; self.size = size; self.lookAlikes = lookAlikes
        self.stage = stage; self.promotes = promotes
    }
}

public struct ResearchNote: Codable, Equatable, Sendable {
    public var text: String
    public var source: String?
    public init(text: String, source: String? = nil) { self.text = text; self.source = source }
}

public struct FeaturePlan: Codable, Equatable, Sendable {
    public var cards: [CardDraft]
    public var research: [ResearchNote]
    /// What the refuter's rounds changed, for the "what the check changed" note.
    public var checkChanges: [String]
    /// What the refuter still found after the last fix round. Shown in the review; creating then needs his confirmation.
    public var objections: [RefuterVerdict.Finding]
    /// The user's path through the feature, or nil when the planner drew none.
    public var userFlow: UserFlow?
    /// What the delivery adds, changes or removes in the infrastructure, or nil when it touches none or the planner drew none.
    public var infraDiagram: InfraDiagram?
    public init(cards: [CardDraft] = [], research: [ResearchNote] = [], checkChanges: [String] = [], objections: [RefuterVerdict.Finding] = [],
                userFlow: UserFlow? = nil, infraDiagram: InfraDiagram? = nil) {
        self.cards = cards; self.research = research; self.checkChanges = checkChanges; self.objections = objections; self.userFlow = userFlow
        self.infraDiagram = infraDiagram
    }
    /// As synthesized, except that plans saved before `objections`, `userFlow` or `infraDiagram` existed load with none.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cards = try c.decode([CardDraft].self, forKey: .cards); research = try c.decode([ResearchNote].self, forKey: .research)
        checkChanges = try c.decode([String].self, forKey: .checkChanges)
        objections = try c.decodeIfPresent([RefuterVerdict.Finding].self, forKey: .objections) ?? []
        userFlow = try c.decodeIfPresent(UserFlow.self, forKey: .userFlow)
        infraDiagram = try c.decodeIfPresent(InfraDiagram.self, forKey: .infraDiagram)
    }
}

public struct RefuterVerdict: Codable, Equatable, Sendable {
    public struct Finding: Codable, Equatable, Sendable {
        public var card: String?
        public var problem: String
        public init(card: String? = nil, problem: String) { self.card = card; self.problem = problem }
    }
    public var passed: Bool
    public var findings: [Finding]
    public init(passed: Bool, findings: [Finding]) { self.passed = passed; self.findings = findings }
}

/// The round to resume and, when its verdict needs changes, the work still owed by the planner.
public struct FeatureVerification: Codable, Equatable, Sendable {
    public struct Correction: Codable, Equatable, Sendable {
        public var findings: [RefuterVerdict.Finding]
        public var displayedFindings: [RefuterVerdict.Finding]
        public init(findings: [RefuterVerdict.Finding], displayedFindings: [RefuterVerdict.Finding]) {
            self.findings = findings
            self.displayedFindings = displayedFindings
        }
    }

    public static let lastRound = 3
    public let round: Int
    public let correction: Correction?
    public init(round: Int = 1, correction: Correction? = nil) {
        self.round = round
        self.correction = correction
    }
}

/// What a helper may send back: one JSON object between the reply markers (see FeaturePrompts).
public enum FeatureReply: Equatable, Sendable {
    /// The first reply: the proposed feature name and size.
    case started(feature: String, size: FeatureSize)
    case question(FeatureQuestion)
    /// Nothing material is open: he locks it or adds one more thing.
    case proposeLock(DeliverableDraft)
    case research([ResearchNote])
    case plan(FeaturePlan)
    case verdict(RefuterVerdict)
}

/// p50 and p85 in seconds.
public struct Range85: Codable, Equatable, Sendable {
    public var p50: TimeInterval
    public var p85: TimeInterval
    public init(p50: TimeInterval, p85: TimeInterval) { self.p50 = p50; self.p85 = p85 }
}

public struct FeatureEstimate: Codable, Equatable, Sendable {
    public var total: Range85
    /// The p50 split into agent time and waiting for the user.
    public var agents: TimeInterval
    public var you: TimeInterval
    public var perCard: [String: Range85]
    /// Refs on the most common critical path, in order.
    public var criticalPath: [String]
    /// Past cards the draws came from.
    public var sample: Int
    public var lowConfidence: Bool
    public init(total: Range85, agents: TimeInterval, you: TimeInterval, perCard: [String: Range85], criticalPath: [String], sample: Int, lowConfidence: Bool) {
        self.total = total; self.agents = agents; self.you = you; self.perCard = perCard; self.criticalPath = criticalPath; self.sample = sample; self.lowConfidence = lowConfidence
    }
}

/// Which helper thread does what.
public enum FeatureRole: String, Codable, CaseIterable, Sendable { case interviewer, researcher, planner, refuter }

/// A document he attached while planning: a copy in Cherry Flow's own folder, which the helpers open with their own read-only tools.
public struct FeatureFile: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    /// The file name as he had it.
    public var name: String
    /// Absolute path of the copy.
    public var path: String
    public var bytes: Int64
    public var addedAt: Date
    /// The helpers that have been given it.
    public var sentTo: Set<FeatureRole>
    public init(id: String = UUID().uuidString, name: String, path: String, bytes: Int64, addedAt: Date, sentTo: Set<FeatureRole> = []) {
        self.id = id; self.name = name; self.path = path; self.bytes = bytes; self.addedAt = addedAt; self.sentTo = sentTo
    }
}

/// An interview in progress, saved after every answer (decision 19).
public struct FeatureDraft: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var project: String
    public var description: String
    /// Links he pasted or dropped. Files are in `files`.
    public var attachments: [String]
    /// Documents he attached, copied into Cherry Flow's folder.
    public var files: [FeatureFile]
    public var size: FeatureSize?
    public var phase: FeaturePhase
    public var threads: [FeatureRole: String]
    /// The providers that started the saved helper threads.
    public var threadProviders: [FeatureRole: String] = [:]
    public var deliverable: DeliverableDraft
    public var asked: [FeatureQuestion]
    public var answers: [FeatureAnswer]
    /// The question on screen, if any.
    public var open: FeatureQuestion?
    public var locked: Bool
    public var plan: FeaturePlan?
    public var verification: FeatureVerification?
    public var estimate: FeatureEstimate?
    /// Goes up on every change he makes. A helper reply written against an older revision is not applied.
    public var revision: Int
    public var createdAt: Date
    public var touchedAt: Date
    public var archivedAt: Date?
    public var sessionClones: DraftSessionClones?
    /// Lines he reopened that the interviewer must ask again.
    public var reopened: Set<DeliverableField>
    /// What he added with "One more thing", until the interviewer's next reply. A lock proposal that follows it may change answered lines.
    public var oneMoreThing: String?
    /// He pressed "That's enough": every line a proposal fills from then on is a default.
    public var saidEnough: Bool
    /// Ref → `CF-<n>` of the cards made, kept until the deliverable is saved, so a restart still finds the rollout card.
    public var created: [String: String]
    /// The deliverable saved in the book by this draft, so deleting the draft removes only its own deliverable.
    public var deliverableID: String?
    /// The language its helpers write in, set when the feature starts from the app's language then, and kept, so a later
    /// language switch does not change a feature midway. Nil for drafts saved before it existed: English.
    public var language: OutputLanguage?
    /// The most questions he allows the interviewer, chosen on the start form (CF-479). Nil: no limit, the interviewer asks
    /// as many as it needs.
    public var questionLimit: Int?
    /// CF-479: he set a limit and the interviewer has asked that many questions, so only a lock proposal may come next.
    public var atQuestionLimit: Bool { questionLimit.map { asked.count >= $0 } ?? false }
    /// The language to pass to its prompts.
    public var outputLanguage: OutputLanguage { language ?? .en }
    public init(id: String = UUID().uuidString, project: String, description: String, attachments: [String] = [], at: Date, language: OutputLanguage? = nil) {
        self.id = id; self.project = project; self.description = description; self.attachments = attachments; self.files = []
        self.size = nil; self.phase = .deliverable; self.threads = [:]; self.deliverable = DeliverableDraft(); self.asked = []; self.answers = []
        self.open = nil; self.locked = false; self.plan = nil; self.estimate = nil; self.revision = 0; self.createdAt = at; self.touchedAt = at; self.archivedAt = nil; self.reopened = []
        self.oneMoreThing = nil; self.saidEnough = false; self.created = [:]; self.deliverableID = nil; self.language = language
        self.questionLimit = nil
    }
    /// As synthesized, except that drafts saved before `reopened`, `oneMoreThing`, `saidEnough`, `created` or `files` existed load without them.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id); project = try c.decode(String.self, forKey: .project)
        description = try c.decode(String.self, forKey: .description); attachments = try c.decode([String].self, forKey: .attachments)
        size = try c.decodeIfPresent(FeatureSize.self, forKey: .size); phase = try c.decode(FeaturePhase.self, forKey: .phase)
        threads = try c.decode([FeatureRole: String].self, forKey: .threads); deliverable = try c.decode(DeliverableDraft.self, forKey: .deliverable)
        threadProviders = try c.decodeIfPresent([FeatureRole: String].self, forKey: .threadProviders) ?? [:]
        if threadProviders[.interviewer] == nil {
            let legacy = try decoder.container(keyedBy: PreviousProviderKey.self)
            threadProviders[.interviewer] = try legacy.decodeIfPresent(String.self, forKey: .interviewerProvider)
        }
        asked = try c.decode([FeatureQuestion].self, forKey: .asked); answers = try c.decode([FeatureAnswer].self, forKey: .answers)
        open = try c.decodeIfPresent(FeatureQuestion.self, forKey: .open); locked = try c.decode(Bool.self, forKey: .locked)
        plan = try c.decodeIfPresent(FeaturePlan.self, forKey: .plan); estimate = try c.decodeIfPresent(FeatureEstimate.self, forKey: .estimate)
        verification = try c.decodeIfPresent(FeatureVerification.self, forKey: .verification)
        revision = try c.decode(Int.self, forKey: .revision); createdAt = try c.decode(Date.self, forKey: .createdAt)
        touchedAt = try c.decode(Date.self, forKey: .touchedAt); archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
        reopened = try c.decodeIfPresent(Set<DeliverableField>.self, forKey: .reopened) ?? []
        oneMoreThing = try c.decodeIfPresent(String.self, forKey: .oneMoreThing)
        saidEnough = try c.decodeIfPresent(Bool.self, forKey: .saidEnough) ?? false
        created = try c.decodeIfPresent([String: String].self, forKey: .created) ?? [:]
        deliverableID = try c.decodeIfPresent(String.self, forKey: .deliverableID)
        files = try c.decodeIfPresent([FeatureFile].self, forKey: .files) ?? []
        language = try c.decodeIfPresent(OutputLanguage.self, forKey: .language)
        questionLimit = try c.decodeIfPresent(Int.self, forKey: .questionLimit)
        sessionClones = try c.decodeIfPresent(DraftSessionClones.self, forKey: .sessionClones)
    }

    private enum PreviousProviderKey: String, CodingKey { case interviewerProvider }
}

/// A finished or running card as history for estimates and interview material.
public struct PastCard: Codable, Equatable, Sendable {
    public var id: String
    public var project: String
    public var repo: String
    public var type: String
    public var title: String
    /// Builder start to done, split as `cycleTime` splits it. For a card not done yet: its age so far.
    public var agents: TimeInterval
    public var you: TimeInterval
    public var done: Bool
    public init(id: String, project: String, repo: String, type: String, title: String, agents: TimeInterval, you: TimeInterval, done: Bool) {
        self.id = id; self.project = project; self.repo = repo; self.type = type; self.title = title; self.agents = agents; self.you = you; self.done = done
    }
}
