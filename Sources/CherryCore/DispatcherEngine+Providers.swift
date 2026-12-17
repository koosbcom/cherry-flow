import Foundation

// CF-379: the provider switch of the Node dispatcher's lib/engine.mjs (providerRanOut, moved, tell). When a thread's provider runs
// out of usage, a builder goes on in the same thread on another provider, and a review starts again on a provider that did not
// write the code. A reset that is close is waited for. Only with `fallback` in dispatcher.json; without it nothing here acts.

extension DispatcherEngine {
    /// Writes the card's record now, so a crash in the middle of a switch never loses what was already done.
    mutating func persist(_ s: DispatcherCardRecord) {
        state.cards[s.shortLink] = s; save()
    }

    /// The thread's provider ran out. True when that was dealt with, by moving the work or by waiting.
    mutating func providerRanOut(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ tid: String, _ st: T3Status, _ role: String) async throws -> Bool {
        guard providers().on else { return false }
        switch st {
        case .failed, .limit: break
        default: s.switching = nil; s.limit = nil; return false
        }
        if let sw = s.switching, sw.thread == tid, sw.done == true { return try await tell(&card, &s, tid) } // moved, the message did not get through
        if let at = s.switchedAt, minutes(since: at) < 1.5 { return true } // T3 may still show the old run
        var memory = s.limit
        let found = await providers().ranOut(tid, st, memory: &memory)
        s.limit = memory
        guard let hit = found else { return false }
        if hit.back {
            s.limit = nil; s.limitNoted = false
            if role == "Verifier" {
                _ = try await act("settle verifier \(tid)") { try await t3.settle(tid) }
                enter(&s, .ci); return true
            }
            let text = try prompt("retry", ["reason": "usage-limit", "text": "the limit was reset"], business: s.business)
            _ = try await act("resume \(s.shortLink) after reset") { try await t3.send(tid, text) }
            s.switchedAt = now; s.phaseAt = now; return true
        }
        let from = try await t3.models(tid).provider
        if let sw = s.switching, sw.thread == tid, sw.provider == from { return try await moved(&card, &s, tid) } // it worked, T3 did not say so
        state.depleted[from] = hit.until; persist(s)
        let p = providers()
        func wait(_ why: String) async throws -> Bool {
            if !s.limitNoted {
                s.limitNoted = true
                let f = ISO8601DateFormatter(); f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate]
                let until = String(f.string(from: hit.until).prefix(16))
                try await say(card, "\(role) hit a provider usage limit (\(from), until \(until)Z). \(why) T3 resumes it after reset.")
            }
            return true
        }
        if p.soon(hit.until) { return try await wait("That is soon, so it waits.") }
        guard let roles = repoSettings(of: s).roles else { return try await wait("No other provider is set for this repo.") }
        var pc = ProviderCard(builder: s.builder ?? tid, authors: s.authors)
        if role == "Verifier" {
            let next = p.pick(.verifier, roles, banned: try await p.authors(&pc))
            s.authors = pc.authors
            guard let next else { return try await wait("Nobody else who did not write this code can review it now.") }
            _ = try await act("settle verifier \(tid)") { try await t3.settle(tid) }
            s.limitNoted = false; enter(&s, .ci)
            try await say(card, "The reviewer's provider ran out (\(from)). A new review starts on \(next.provider) (\(next.model)).")
            return true
        }
        let next = try await p.nextBuilder(&pc, roles, current: from)
        s.authors = pc.authors
        guard let next else { return try await wait("No other provider can take over and leave one to review it.") }
        if (s.switchFails ?? 0) >= 3 { return try await wait("It could not be moved to \(next.provider).") }
        s.switching = DispatcherSwitch(thread: tid, from: from, provider: next.provider, model: next.model, effort: next.effort)
        persist(s)
        do { _ = try await act("switch \(s.shortLink) \(from) -> \(next.provider)") { try await t3.switchModel(tid, to: next) } }
        catch {
            s.switchFails = (s.switchFails ?? 0) + 1
            emit(DispatcherEvent(t: now, card: s.shortLink, warn: "switch failed: \(Self.message(error))"))
            return true
        }
        if dry { return true }
        return try await moved(&card, &s, tid)
    }

    /// T3 took the switch: the new provider is one of the card's authors now.
    mutating func moved(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ tid: String) async throws -> Bool {
        s.switching?.done = true; s.switchFails = 0
        if let p = s.switching?.provider {
            var authors = s.authors ?? []
            if !authors.contains(p) { authors.append(p) }
            s.authors = authors
        }
        persist(s)
        return try await tell(&card, &s, tid)
    }

    /// Tells the thread it takes over. A failed message is sent again on the next tick.
    mutating func tell(_ card: inout BoardCard, _ s: inout DispatcherCardRecord, _ tid: String) async throws -> Bool {
        guard let sw = s.switching else { return false }
        let text = try prompt("retry", ["reason": "usage-limit", "text": "\(sw.from) ran out of usage, so you take over. Check the branch and the working tree first, some work may be unfinished"], business: s.business)
        do { _ = try await act("continue \(s.shortLink) on \(sw.provider)") { try await t3.send(tid, text) } }
        catch {
            emit(DispatcherEvent(t: now, card: s.shortLink, warn: "message after switch failed: \(Self.message(error))"))
            return true
        }
        s.switching = nil; s.limitNoted = false; s.switchedAt = now; s.phaseAt = now
        persist(s)
        try await say(card, "The builder's provider ran out (\(sw.from)). It goes on in the same thread on \(sw.provider) (\(sw.model)).")
        return true
    }
}
