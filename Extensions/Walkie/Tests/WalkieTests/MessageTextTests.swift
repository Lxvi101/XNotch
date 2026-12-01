import XCTest
@testable import Walkie

/// How a message's words are laid out in a bubble.
final class MessageTextTests: XCTestCase {
    func testParagraphsKeepOneBlankLine() {
        let text = "What Levi still needs to do\n\n\n\nRedeploy the hosted server.\nRun the seed."
        XCTAssertEqual(ChatItem.tidy(text), "What Levi still needs to do\n\nRedeploy the hosted server.\nRun the seed.")
    }

    func testBlankEndsAndTrailingSpacesGo() {
        XCTAssertEqual(ChatItem.tidy("\n \nHello   \n\nthere \n\n \n"), "Hello\n\nthere")
        XCTAssertEqual(ChatItem.tidy("a\r\n\r\nb"), "a\n\nb")
    }

    func testIndentationAndPlainTextStay() {
        XCTAssertEqual(ChatItem.tidy("Perfect 👍"), "Perfect 👍")
        XCTAssertEqual(ChatItem.tidy("List:\n  - one\n  - two"), "List:\n  - one\n  - two")
        XCTAssertEqual(ChatItem.tidy(""), "")
        XCTAssertEqual(ChatItem.tidy(" \n\t\n"), "")
    }
}
