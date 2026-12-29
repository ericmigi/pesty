import AppKit
import XCTest
@testable import Pesty

@MainActor
final class ClipboardMonitorTests: XCTestCase {
    private func makeMonitor() -> (ClipboardMonitor, NSPasteboard) {
        let pasteboard = NSPasteboard(name: .init("PestyTests-\(UUID().uuidString)"))
        addTeardownBlock { pasteboard.releaseGlobally() }
        return (ClipboardMonitor(pasteboard: pasteboard) { (nil, nil) }, pasteboard)
    }

    func testContentArrivingAfterTheCopyIsAnnouncedIsCaptured() {
        let (monitor, pasteboard) = makeMonitor()
        XCTAssertNil(monitor.nextCopy())

        let announced = pasteboard.clearContents()
        XCTAssertNil(monitor.nextCopy())
        pasteboard.setString("late", forType: .string)
        XCTAssertEqual(pasteboard.changeCount, announced)

        guard case .clip(let item) = monitor.nextCopy() else { return XCTFail("late content was missed") }
        XCTAssertEqual(item.text, "late")
        XCTAssertNil(monitor.nextCopy(), "one copy is captured once")
    }

    func testWaitingEndsForPrivateAndEmptyCopies() {
        let (monitor, pasteboard) = makeMonitor()
        pasteboard.declareTypes([.init("org.nspasteboard.ConcealedType")], owner: nil)
        guard case .ignored = monitor.nextCopy() else { return XCTFail("concealed copy was not ignored") }
        XCTAssertNil(monitor.nextCopy())

        pasteboard.clearContents()
        var polls = 1
        var last = monitor.nextCopy()
        while last == nil, polls < 100 { polls += 1; last = monitor.nextCopy() }
        XCTAssertEqual(polls, 25)
        guard case .empty = last else { return XCTFail("an empty copy was not reported") }
        XCTAssertNil(monitor.nextCopy())
    }

    func testPestysOwnWritesAndPausedCopiesAreNotWaitedFor() {
        let (monitor, pasteboard) = makeMonitor()
        monitor.suppressUntilChangeCount = pasteboard.clearContents()
        XCTAssertNil(monitor.nextCopy())
        pasteboard.setString("own", forType: .string)
        XCTAssertNil(monitor.nextCopy())

        monitor.togglePause()
        pasteboard.clearContents()
        XCTAssertNil(monitor.nextCopy())
        monitor.togglePause()
        pasteboard.setString("private", forType: .string)
        XCTAssertNil(monitor.nextCopy())
    }
}
