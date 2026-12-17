import Foundation
import CherryCore

// CF-373: the app's helpers start and drive their T3 threads through T3's own API (T3Client), so a Mac without node runs them.

extension AppModel {
    /// T3 on this Mac, with Cherry Flow's token. Throws a sentence the screen can show.
    func t3Threads() async throws -> any T3Threads {
        if t3Token == nil { t3Token = try? await Keychain.read(service: CherryKeychain.service, account: CherryKeychain.t3Account) }
        guard let token = t3Token else { throw Problem(description: String(localized: "Connect T3 in Settings first", table: "AppMessages", bundle: .cherry)) }
        guard let runtime = T3.runtime() else { throw Problem(description: String(localized: "T3 is not running", table: "AppMessages", bundle: .cherry)) }
        return try T3Client.local(runtimeJSON: runtime, token: token)
    }

    /// The start, or why there is none: the dispatcher has no T3 project for the repo.
    func required(_ start: T3Start?, repo: String) throws -> T3Start {
        guard let start else { throw Problem(description: String(localized: "The dispatcher has no T3 project for \(repo)", table: "AppMessages", bundle: .cherry)) }
        return start
    }

    /// Marks threads as done in T3. Best effort: a thread T3 cannot settle stays as it is.
    func settleThreads(_ threads: [String]) {
        guard !threads.isEmpty else { return }
        Task {
            guard let t3 = try? await t3Threads() else { return }
            for thread in threads { try? await t3.settle(thread) }
        }
    }
}
