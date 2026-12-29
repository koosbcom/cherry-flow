import Foundation
import Testing
@testable import CherryCore

@Suite struct AgentTranscriptTests {
    @Test("S3 combines streamed text and keeps tools and questions in order")
    func transcript() {
        var transcript = AgentTranscript()
        transcript.append([
            event(1, "text", "I "),
            event(2, "text", "found ")
        ])
        transcript.append([
            event(2, "text", "found "),
            event(3, "text", "it."),
            event(4, "tool", "Read the manifest", #"{"name":"Read"}"#),
            event(5, "question", "Use Swift?", #"{"options":["Yes","No"]}"#)
        ])
        #expect(transcript.lines.map(\.id) == [1, 4, 5])
        #expect(transcript.lines.map(\.content) == [
            .message("I found it."),
            .tool(name: "Read", summary: "Read the manifest"),
            .question("Use Swift?", options: ["Yes", "No"])
        ])
        #expect(transcript.cursor == 5)
    }

    @Test("the blank line between two messages shows as a paragraph, and never at the top of a line after a tool")
    func messagesOfOneTurn() {
        var transcript = AgentTranscript()
        transcript.append([
            event(1, "text", "Reading."),
            event(2, "text", "\n\nStill reading."),
            event(3, "tool", "Read the manifest", #"{"name":"Read"}"#),
            event(4, "text", "\n\nF1: FIXED"),
            event(5, "turnEnded", "Reading.\n\nStill reading.\n\nF1: FIXED", #"{"isError":false}"#)
        ])
        #expect(transcript.lines.map(\.content) == [
            .message("Reading.\n\nStill reading."),
            .tool(name: "Read", summary: "Read the manifest"),
            .message("F1: FIXED"),
            .turnEnded(nil)
        ])
    }

    @Test("S3 only a pending request enables answering and only active states allow stopping",
          arguments: ["running", "waiting", "idle", "error"], [true, false])
    func controls(state: String, hasPending: Bool) {
        let controls = AgentChatControls(state: state, hasPending: hasPending)
        #expect(controls.canAnswer == hasPending)
        #expect(controls.canStop == (state == "running" || state == "waiting"))
    }

    @Test("S3 sends the pending request ID to answer and posts stop")
    func socketCommands() throws {
        var calls: [String] = []
        var answer: [String: String]?
        let client = AgentChatClient { method, target, body in
            calls.append("\(method) \(target)")
            if let body { answer = try? JSONDecoder().decode([String: String].self, from: body) }
            return (200, Data())
        }
        let pending = try JSONDecoder().decode(AgentChatRequest.self, from: Data(
            #"{"requestId":"request-7","questions":[{"question":"Use Swift?","options":["Yes"]}]}"#.utf8
        ))
        try client.answer(session: "cf-demo", request: pending, text: "Yes")
        try client.stop(session: "cf-demo")
        #expect(calls == ["POST /agent/sessions/cf-demo/answer", "POST /agent/sessions/cf-demo/stop"])
        #expect(answer == ["requestId": "request-7", "text": "Yes"])
    }

    @Test("S3 reads the next socket batch and distinguishes answers, turn endings and errors")
    func socketEvents() throws {
        let events = """
        [
          {"seq":8,"type":"text","text":"Done.","json":"{}"},
          {"seq":9,"type":"turnEnded","text":"Done.","json":"{}"},
          {"seq":10,"type":"answer","text":"Go ahead","json":"{}"},
          {"seq":11,"type":"error","text":"Tool unavailable","json":"{}"}
        ]
        """
        let client = AgentChatClient { method, target, body in
            #expect(method == "GET")
            #expect(target == "/agent/sessions/cf-demo/events?since=7")
            #expect(body == nil)
            return (200, Data(events.utf8))
        }
        var transcript = AgentTranscript()
        transcript.append(try client.events(session: "cf-demo", since: 7))
        #expect(transcript.cursor == 11)
        #expect(transcript.lines.map(\.content) == [
            .message("Done."), .turnEnded(nil), .answer("Go ahead"), .error("Tool unavailable")
        ])
    }

    @Test("Agent conversation uses the app’s localization bundle")
    func localization() throws {
        let lines = try sourceLines("Sources/CherryFlow/AgentChatView.swift")
        #expect(unlocalizedLiterals(in: lines).isEmpty)
        #expect(untranslatedSentences(in: lines, allow: "AgentChat").isEmpty)
    }

    private func event(_ seq: Int64, _ type: String, _ text: String?, _ json: String = "{}") -> AgentChatEvent {
        AgentChatEvent(seq: seq, type: type, text: text, json: json)
    }
}
