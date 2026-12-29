import Foundation

#if os(macOS) || os(Linux)
#if os(Linux)
private let launching = NSLock()
#endif

/// Starts `process`. On Linux, one at a time: two started at the same moment can each inherit the files that tell Foundation the
/// other one ended, and waiting for the first then lasts until the second ends too. The Mac hands a child only its own files.
func launch(_ process: Process) throws {
    #if os(Linux)
    try launching.withLock { try process.run() }
    #else
    try process.run()
    #endif
}
#endif
