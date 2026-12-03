import XCTest
@testable import Finder_Toolbox

final class SummaryDialogMessageTests: XCTestCase {

    private let a = URL(fileURLWithPath: "/Volumes/Share/test rename")
    private let b = URL(fileURLWithPath: "/Volumes/Share/scan.pdf")
    private let c = URL(fileURLWithPath: "/Volumes/Share/invoice.pdf")

    func testSingleFailureNamesItemInTitleAndReasonAsBody() {
        let summary = BatchSummary(outcomes: [
            .failed(a, error: "A folder can’t be moved into a folder inside itself."),
        ])
        let m = SummaryDialog.message(for: summary, action: .move)
        XCTAssertEqual(m.title, "Couldn’t move “test rename”")
        XCTAssertEqual(m.lead, "A folder can’t be moved into a folder inside itself.")
        XCTAssertTrue(m.details.isEmpty)
    }

    func testSingleFailureAmongSuccessesMentionsTheRest() {
        let summary = BatchSummary(outcomes: [
            .renamed(from: b, to: b),
            .renamed(from: c, to: c),
            .failed(a, error: "permission denied"),
        ])
        let m = SummaryDialog.message(for: summary, action: .rename)
        XCTAssertEqual(m.title, "Couldn’t rename “test rename”")
        XCTAssertEqual(m.lead, "Permission denied. The other 2 items were renamed.")
    }

    func testSeveralFailuresGetCountTitleAndOneParagraphEach() {
        let summary = BatchSummary(outcomes: [
            .renamed(from: c, to: c),
            .failed(a, error: "first reason"),
            .failed(b, error: "second reason."),
        ])
        let m = SummaryDialog.message(for: summary, action: .copy)
        XCTAssertEqual(m.title, "Couldn’t copy 2 of 3 items")
        XCTAssertEqual(m.lead, "1 item was copied. These weren’t:")
        XCTAssertEqual(m.details, ["test rename\nFirst reason.", "scan.pdf\nSecond reason."])
    }

    func testNoGlyphsInAnyText() {
        let summary = BatchSummary(outcomes: [
            .renamed(from: c, to: c),
            .failed(a, error: "x"),
            .failed(b, error: "y"),
        ])
        let m = SummaryDialog.message(for: summary, action: .move)
        let all = ([m.title, m.lead] + m.details).joined()
        XCTAssertFalse(all.contains("✗"))
        XCTAssertFalse(all.contains("✓"))
    }
}
