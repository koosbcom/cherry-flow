import Foundation

// CherryAgent answers every client in English (Sources/CherryStore/Devices.swift). The Mac's iPad tab shows these
// answers in the app's language: each known message is matched here and read through coreText; anything else stays as sent.

/// CherryAgent's answer to a device request, in the app's language when it is one of the known device messages.
public func deviceErrorText(_ message: String) -> String {
    func middle(_ prefix: String, _ suffix: String) -> String? {
        guard message.hasPrefix(prefix), message.hasSuffix(suffix), message.count > prefix.count + suffix.count else { return nil }
        return String(message.dropFirst(prefix.count).dropLast(suffix.count))
    }
    if message == "Name the device in up to 60 characters, on one line." {
        return coreText("Name the device in up to 60 characters, on one line.", table: "Settings")
    }
    if message == "This agent keeps no devices." { return coreText("This agent keeps no devices.", table: "Settings") }
    if message == "The body is not the JSON this route takes." { return coreText("The body is not the JSON this route takes.", table: "Settings") }
    if message == "The request could not be understood." { return coreText("The request could not be understood.", table: "Settings") }
    if let path = middle("", " is not a list of devices.") { return coreText("%@ is not a list of devices.", table: "Settings", path) }
    if let name = middle("There is already a device called ", ". Remove it first to give it a new token.") {
        return coreText("There is already a device called %@. Remove it first to give it a new token.", table: "Settings", name)
    }
    if let name = middle("There is no device called ", ".") { return coreText("There is no device called %@.", table: "Settings", name) }
    if let path = middle("Could not make ", " private (0700).") { return coreText("Could not make %@ private (0700).", table: "Settings", path) }
    if let path = middle("Could not make ", " private (0600).") { return coreText("Could not make %@ private (0600).", table: "Settings", path) }
    if let path = middle("Could not lock ", ".") { return coreText("Could not lock %@.", table: "Settings", path) }
    if let path = middle("Could not write ", ".") { return coreText("Could not write %@.", table: "Settings", path) }
    if let path = middle("Could not replace ", ".") { return coreText("Could not replace %@.", table: "Settings", path) }
    return message
}
