import Foundation
import Testing
@testable import CherryCore

// CF-251: iPad text the Mac app shows follows the app's language; CherryAgent, with no hook, keeps English.
// Every sample is invented.

@Suite struct IPadLocalizationTests {
    @Test("CF-251 an imported iPad idea keeps the app's language for its prompts")
    func importedDraftLanguage() throws {
        var box = FeatureIdeas()
        _ = try box.add(project: "Storefront", title: "Saved carts", idea: "Keep the cart.", device: "ipad-a", at: ago(5))
        var drafts = FeatureDrafts()
        _ = importIdeas(&box, into: &drafts, now: noon, language: .ptBR)
        #expect(drafts.active.map(\.outputLanguage) == [.ptBR])

        var other = FeatureIdeas(), english = FeatureDrafts()
        _ = try other.add(project: nil, title: "Dark receipts", idea: "", device: "ipad-a", at: ago(5))
        _ = importIdeas(&other, into: &english, now: noon)
        #expect(english.active.map(\.outputLanguage) == [.en])
    }

    @Test("CF-251 CherryAgent's device errors read in Portuguese on the Mac, and stay English without the hook")
    func deviceErrors() throws {
        let duplicate = "There is already a device called Studio iPad. Remove it first to give it a new token."
        #expect(deviceErrorText(duplicate) == duplicate)
        #expect(deviceErrorText("Something else went wrong.") == "Something else went wrong.")
        let pt = try catalogHook("pt-BR")
        withCoreText(pt) {
            #expect(deviceErrorText(duplicate) == "Já existe um dispositivo chamado Studio iPad. Remova-o antes para dar a ele um novo token.")
            #expect(deviceErrorText("There is no device called Studio iPad.") == "Não há nenhum dispositivo chamado Studio iPad.")
            #expect(deviceErrorText("Name the device in up to 60 characters, on one line.") == "Dê ao dispositivo um nome de até 60 caracteres, em uma linha.")
            #expect(deviceErrorText("Could not lock /tmp/devices.") == "Não foi possível travar /tmp/devices.")
            #expect(deviceErrorText("/tmp/support/devices.json is not a list of devices.") == "/tmp/support/devices.json não é uma lista de dispositivos.")
            #expect(deviceErrorText("The body is not the JSON this route takes.") == "O corpo não é o JSON que esta rota aceita.")
            #expect(deviceErrorText("Something else went wrong.") == "Something else went wrong.")
        }
    }

    @Test("CF-251 every error CherryAgent's device file can send has a Portuguese reading on the Mac")
    func everyDeviceError() throws {
        let source = try String(contentsOf: packageRoot.appendingPathComponent("Sources/CherryStore/Devices.swift"), encoding: .utf8)
        let sent = source.matches(of: /StoreError\.notAllowed\("((?:[^"\\]|\\\([^)]*\))*)"\)/).map {
            String($0.1).replacing(/\\\([^)]*\)/, with: "/tmp/sample")
        }
        #expect(sent.count >= 9)
        let pt = try catalogHook("pt-BR")
        withCoreText(pt) {
            for message in sent { #expect(deviceErrorText(message) != message, "\(message)") }
        }
    }

    @Test("CF-251 a silent tailscale serve failure is told in the app's language")
    func shareFallbacks() throws {
        #expect(TailscaleSetup.shareOutcome(exit: 1, timedOut: false, output: "", configured: false) == .failed("tailscale serve did not set up the proxy."))
        withCoreText(try catalogHook("pt-BR")) {
            #expect(TailscaleSetup.shareOutcome(exit: 0, timedOut: true, output: "", configured: false) == .failed("o tailscale serve ficou esperando algo e foi parado."))
            #expect(TailscaleSetup.shareOutcome(exit: 1, timedOut: false, output: "", configured: false) == .failed("o tailscale serve não configurou o proxy."))
        }
    }

    @Test("CF-251 an unreadable feature ideas inbox is told in the app's language")
    func inboxErrors() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cf251-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("feature-ideas.json")
        try Data("not json".utf8).write(to: file)
        #expect(throws: FeatureIdeaError(message: "feature-ideas.json could not be understood, so it was left as it is.")) { try loadFeatureIdeas(from: file) }
        try withCoreText(try catalogHook("pt-BR")) {
            #expect(throws: FeatureIdeaError(message: "feature-ideas.json não pôde ser entendido, então foi deixado como estava.")) { try loadFeatureIdeas(from: file) }
        }
    }
}
