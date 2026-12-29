import AppKit
import SwiftUI
import XCTest
@testable import Pesty

@MainActor
final class BarSearchFieldTests: XCTestCase {
    func testMovingToACardReleasesTheKeyboardAndFocusingAgainKeepsTheQuery() throws {
        let bridge = BarSearchFieldBridge()
        var moves: [Int] = []
        let coordinator = NativeBarSearchField(
            text: .constant("ndocs"), bridge: bridge, onBegin: {}, onEnd: {}, onSubmit: {}, onCancel: {},
            onMoveSelection: { moves.append($0) }).makeCoordinator()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60),
                              styleMask: .titled, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.stringValue = "ndocs"
        field.delegate = coordinator
        window.contentView?.addSubview(field)
        bridge.install(field)

        func press(_ selector: Selector) throws -> Bool {
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            return coordinator.control(field, textView: editor, doCommandBy: selector)
        }

        XCTAssertTrue(bridge.focusAtEnd())
        XCTAssertFalse(try press(#selector(NSResponder.moveLeft(_:))), "moves the caret in the query")
        XCTAssertTrue(bridge.ownsFirstResponder(in: window))

        XCTAssertTrue(try press(#selector(NSResponder.moveRight(_:))))
        XCTAssertEqual(moves, [1])
        XCTAssertFalse(bridge.ownsFirstResponder(in: window))

        XCTAssertTrue(bridge.focusAtEnd())
        XCTAssertEqual(field.stringValue, "ndocs")
        XCTAssertEqual(field.currentEditor()?.selectedRange, NSRange(location: 5, length: 0))
    }
}
