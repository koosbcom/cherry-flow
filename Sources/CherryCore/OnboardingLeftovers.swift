import Foundation

/// What closed Provider setup windows left running: their steps (installs, fixes, sign-ins) and their status checks.
/// A new window's step waits for the earlier steps, so two never run at once; Delete test data waits for all of it.
@MainActor
public final class OnboardingLeftovers {
    public static let shared = OnboardingLeftovers()

    private var steps: [Task<Void, Never>] = []
    /// Kept only in `--onboarding-test`, for Delete test data; a step never waits for them.
    private var checks: [Task<Void, Never>] = []

    public init() {}

    /// A window closed with these steps and checks still running. `keepsChecks` is true in `--onboarding-test`.
    public func closed(steps: [Task<Void, Never>], checks: [Task<Void, Never>], keepsChecks: Bool) {
        self.steps += steps
        if keepsChecks { self.checks += checks }
    }

    /// What a new step waits for before it starts: the earlier steps only. A check reads and never changes anything.
    public func beforeStep() -> [Task<Void, Never>] { steps }

    /// The step waited for `earlier`; they are done.
    public func waited(for earlier: [Task<Void, Never>]) {
        steps.removeAll { earlier.contains($0) }
    }

    public var isEmpty: Bool { steps.isEmpty && checks.isEmpty }

    /// Returns once everything closed windows left has ended.
    public func untilStopped() async {
        while let task = steps.first ?? checks.first {
            await task.value
            steps.removeAll { $0 == task }
            checks.removeAll { $0 == task }
        }
    }
}
