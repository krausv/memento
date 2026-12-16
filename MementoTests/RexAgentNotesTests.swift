import XCTest
@testable import Memento

final class RexAgentNotesTests: XCTestCase {
    // MARK: Parser

    private func line(block: String = "block:1", name: String, payload: String) -> String {
        #"{"type":"session_event","payload":{"session_id":"session:1","event":{"type":"block_event","payload":{"block_id":"\#(block)","creator_name":"com.superlogical.terminal","name":"\#(name)","payload":\#(payload)}}}}"#
    }

    func testParsesRootProgramStatus() {
        let text = line(name: "program_status_changed",
                        payload: #"{"id":"","record":{"state":"working","app":"claude-code","effective_app":"claude-code","msg":"Krok"},"reason":"report"}"#)
        XCTAssertEqual(RexEventParser.parse(text), .status(block: "block:1", state: "working", app: "claude-code"))
    }

    func testStatusWithoutAppHasNilApp() {
        let text = line(name: "program_status_changed", payload: #"{"id":"","record":{"state":"idle"}}"#)
        XCTAssertEqual(RexEventParser.parse(text), .status(block: "block:1", state: "idle", app: nil))
    }

    func testIgnoresChildStatusRecord() {
        let text = line(name: "program_status_changed",
                        payload: #"{"id":"build/test","record":{"id":"build/test","state":"working","app":"cargo"}}"#)
        XCTAssertNil(RexEventParser.parse(text))
    }

    func testParsesTitleChange() {
        let text = line(name: "title_changed", payload: #"{"title":"Oprava výkazu","owner":{"pid":1,"name":"claude"}}"#)
        XCTAssertEqual(RexEventParser.parse(text), .title(block: "block:1", title: "Oprava výkazu"))
    }

    func testParsesStatusRemoved() {
        let text = line(name: "program_status_removed", payload: #"{"ids":[""],"reason":"exit"}"#)
        XCTAssertEqual(RexEventParser.parse(text), .statusRemoved(block: "block:1"))
    }

    func testIgnoresOtherEvents() {
        XCTAssertNil(RexEventParser.parse(line(name: "process_changed", payload: #"{"generation":8}"#)))
        XCTAssertNil(RexEventParser.parse(#"{"type":"session_created","payload":{"session":{"session_id":"s"}}}"#))
        XCTAssertNil(RexEventParser.parse("Error: interrupted"))
        XCTAssertNil(RexEventParser.parse(""))
    }

    // MARK: Tracker

    func testStartingWorkReturnsTitle() {
        var tracker = AgentTopicTracker()
        XCTAssertNil(tracker.handle(.title(block: "a", title: "Rex integrace")))
        XCTAssertNil(tracker.handle(.status(block: "a", state: "idle", app: "claude-code")))
        XCTAssertEqual(tracker.handle(.status(block: "a", state: "working", app: "claude-code")), "Rex integrace")
    }

    func testRepeatedWorkingDoesNotRepeat() {
        var tracker = AgentTopicTracker()
        _ = tracker.handle(.title(block: "a", title: "Téma"))
        XCTAssertEqual(tracker.handle(.status(block: "a", state: "working", app: "claude-code")), "Téma")
        XCTAssertNil(tracker.handle(.status(block: "a", state: "working", app: "claude-code")))
    }

    func testTitleChangeWhileWorking() {
        var tracker = AgentTopicTracker()
        _ = tracker.handle(.title(block: "a", title: "Claude Code"))
        XCTAssertNil(tracker.handle(.status(block: "a", state: "working", app: "claude-code")))
        XCTAssertEqual(tracker.handle(.title(block: "a", title: "✳ Nové téma")), "Nové téma")
        // Spinner mění jen symbol, téma zůstává.
        XCTAssertNil(tracker.handle(.title(block: "a", title: "⠂ Nové téma")))
    }

    func testTitleChangeWhileIdleIsIgnored() {
        var tracker = AgentTopicTracker()
        _ = tracker.handle(.status(block: "a", state: "idle", app: "claude-code"))
        XCTAssertNil(tracker.handle(.title(block: "a", title: "Téma")))
    }

    func testBlockWithoutAppIsIgnored() {
        var tracker = AgentTopicTracker()
        _ = tracker.handle(.title(block: "a", title: "Téma"))
        XCTAssertNil(tracker.handle(.status(block: "a", state: "working", app: nil)))
        XCTAssertNil(tracker.handle(.title(block: "a", title: "Jiné téma")))
    }

    func testStatusRemovedEndsWork() {
        var tracker = AgentTopicTracker()
        _ = tracker.handle(.title(block: "a", title: "Téma"))
        _ = tracker.handle(.status(block: "a", state: "working", app: "claude-code"))
        _ = tracker.handle(.statusRemoved(block: "a"))
        XCTAssertNil(tracker.handle(.title(block: "a", title: "Jiné téma")))
    }

    func testBlocksAreIndependent() {
        var tracker = AgentTopicTracker()
        _ = tracker.handle(.title(block: "a", title: "První"))
        _ = tracker.handle(.title(block: "b", title: "Druhé"))
        XCTAssertEqual(tracker.handle(.status(block: "a", state: "working", app: "claude-code")), "První")
        XCTAssertEqual(tracker.handle(.status(block: "b", state: "working", app: "codex")), "Druhé")
    }

    func testCleanTitle() {
        XCTAssertEqual(AgentTopicTracker.cleanTitle("✳ Téma sezení"), "Téma sezení")
        XCTAssertEqual(AgentTopicTracker.cleanTitle("  Oprava #12 "), "Oprava #12")
        XCTAssertNil(AgentTopicTracker.cleanTitle("claude"))
        XCTAssertNil(AgentTopicTracker.cleanTitle("✳ Claude Code"))
        XCTAssertNil(AgentTopicTracker.cleanTitle("zsh"))
        XCTAssertNil(AgentTopicTracker.cleanTitle("~/projekty/memento"))
        XCTAssertNil(AgentTopicTracker.cleanTitle("/usr/bin"))
        XCTAssertNil(AgentTopicTracker.cleanTitle("krausv@mac: ~/projekty"))
        XCTAssertNil(AgentTopicTracker.cleanTitle("   "))
    }

    // MARK: Appender

    func testAppendToEmptyNote() {
        XCTAssertEqual(AgentNoteAppender.append("Téma", to: nil), "• Téma")
        XCTAssertEqual(AgentNoteAppender.append("Téma", to: "•"), "• Téma")
    }

    func testAppendToExistingNote() {
        XCTAssertEqual(AgentNoteAppender.append("Téma", to: "• Konzultace"), "• Konzultace\n• Téma")
        XCTAssertEqual(AgentNoteAppender.append("Téma", to: "Schůzka"), "Schůzka\n• Téma")
    }

    func testDuplicateIsNotAppended() {
        XCTAssertNil(AgentNoteAppender.append("Téma", to: "• Konzultace\n• téma"))
        XCTAssertNil(AgentNoteAppender.append("Schůzka", to: "Schůzka"))
    }
}
