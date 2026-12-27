import CherryCore
import Foundation

extension AppModel {
    var needsLegacyT3: Bool {
        guard let dispatcher = files.value else { return false }
        return t3Needed(dispatcher: dispatcher, lists: boardLists.value)
    }

    func readNativeActivity() async -> T3Activity {
        guard let data = await readNativeSession("/agent/sessions"),
              let sessions = try? JSONDecoder().decode([NativeSessionActivity].self, from: data) else { return T3Activity() }
        return nativeActivity(sessions)
    }

    func readNativeSession(_ target: String) async -> Data? {
        guard case .cherry(let socket) = store else { return nil }
        let reply = await Task.detached {
            agentHTTP(socket: socket, method: "GET", target: target, timeout: 20)
        }.value
        guard let reply, reply.status == 200 else { return nil }
        return reply.data
    }
}
