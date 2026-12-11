import Foundation

public func detectFolder(_ folder: URL, runner: any CommandRunner) -> DetectedRepo { DetectedRepo(folder: folder.path) }
public func requiredChecks(repo: String, branch: String, runner: any CommandRunner) -> [String]? { nil }
public func parseT3Projects(_ output: String) -> [(id: String, title: String, root: String)] { [] }
public func existingProject(name: String, cards: Int, vaultFolder: String?, vaultRepo: String?, configData: Data?, added: [String: ProjectStep9],
                            t3Projects: [(id: String, title: String, root: String)], folders: [String],
                            home: URL = FileManager.default.homeDirectoryForCurrentUser) -> ExistingProject { ExistingProject() }
