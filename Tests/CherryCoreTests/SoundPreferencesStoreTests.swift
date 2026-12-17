import Foundation
import Testing
@testable import CherryCore

@Suite struct SoundPreferencesStoreTests {
    /// A defaults suite unique to the test, removed when `body` ends.
    private func withSuite(_ body: (UserDefaults, String) throws -> Void) throws {
        let suite = "SoundPreferencesStoreTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, suite)
    }

    @Test("S5 silenciar o chat desliga o interruptor do chat") func muteChatTurnsSwitchOff() throws {
        try withSuite { defaults, _ in
            let store = SoundPreferencesStore(defaults: defaults)
            #expect(!store.chatMuted && store.prefs.chatOn)
            store.chatMuted = true
            #expect(store.prefs.chatOn == false)
            #expect(defaults.bool(forKey: chatSoundsMutedKey))
        }
    }

    @Test("S5 ligar o interruptor do chat tira o mudo do botão") func switchOnUnmutesChat() throws {
        try withSuite { defaults, _ in
            let store = SoundPreferencesStore(defaults: defaults)
            store.chatMuted = true
            store.prefs.chatOn = true
            #expect(store.chatMuted == false)
            #expect(defaults.bool(forKey: chatSoundsMutedKey) == false)
        }
    }

    @Test("S5 uma loja nova sobre o mesmo suite lê os mesmos valores") func reopenReadsSameValues() throws {
        try withSuite { defaults, suite in
            let store = SoundPreferencesStore(defaults: defaults)
            store.chatMuted = true
            store.prefs.allMuted = true
            store.prefs[.approval] = false
            let reopened = SoundPreferencesStore(defaults: try #require(UserDefaults(suiteName: suite)))
            #expect(reopened.prefs == store.prefs)
            #expect(reopened.chatMuted && reopened.prefs.allMuted && !reopened.prefs[.approval] && reopened.prefs[.error])
        }
    }

    @Test("S5 o ▶ toca os sons do chat e o som de cada aviso") func previewResources() throws {
        try withSuite { defaults, _ in
            let store = SoundPreferencesStore(defaults: defaults)
            #expect(store.previewResources(chat: ChatSoundCue.allCases) == ["chat-send", "chat-receive"])
            #expect(store.previewResources(for: .decision) == ["attention-decision"])
            #expect(store.previewResources(for: .approval) == ["attention-approval"])
            #expect(store.previewResources(for: .done) == ["attention-done"])
            #expect(store.previewResources(for: .error) == ["attention-error"])
        }
    }
}
