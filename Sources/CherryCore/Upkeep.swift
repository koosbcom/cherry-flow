import Foundation

public struct FeatureFilesFolder: Equatable, Sendable {
    public var name: String
    public var modified: Date
    public init(name: String, modified: Date) { self.name = name; self.modified = modified }
}
public func featureFoldersToClean(_ folders: [FeatureFilesFolder], drafts: [FeatureDraft]?, days: Int, now: Date) -> [String] { [] }
public func loadAllFeatureDrafts(in folder: URL) -> [FeatureDraft]? { nil }
public func featureFilesFolders(base: URL) -> [FeatureFilesFolder] { [] }
public let graphifyPin = ""
public func graphifyPinned(config: Data?) -> String { "" }
public func runTool(_ executable: String, _ arguments: [String], timeout: TimeInterval, environment: [String: String]? = nil) -> CommandResult? { nil }
public func firstVersion(_ text: String) -> String? { nil }
public func toolReport(_ tool: String, _ result: CommandResult?, expected: String? = nil, timeout: Int = 10) -> String { "" }
public func ghReport(version: CommandResult?, auth: CommandResult?, timeout: Int = 10) -> String { "" }
public func toolSearchDirs(home: String, path: String?) -> [String] { [] }
public func findTool(_ name: String, configured: String?, dirs: [String], home: String = NSHomeDirectory(), isExecutable: (String) -> Bool = FileManager.default.isExecutableFile) -> String? { nil }
