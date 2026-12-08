import Testing
@testable import CherryCore

@Test("a full disk is named as the cause, not the errors after it") func fullDisk() {
    var w = Watcher()
    let faults = [DispatcherFault(at: ago(3), message: "ENOSPC: no space left on device", fatal: true), DispatcherFault(at: ago(2), message: "ENOENT: no lock", fatal: true), DispatcherFault(at: ago(1), message: "ENOENT: no lock", fatal: true)]
    let r = w.look(Observation(now: noon, awakeSince: ago(60), stateSaved: noon, faults: faults))
    #expect(r.show.first?.body.contains("ENOSPC") == true && w.dispatcherProblem == r.show.first?.body)
}
