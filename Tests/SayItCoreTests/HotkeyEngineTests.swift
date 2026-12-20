import XCTest
@testable import SayItCore

private final class TestClock: @unchecked Sendable {
    var now: Double
    init(_ now: Double) { self.now = now }
}

final class HotkeyEngineTests: XCTestCase {
    func testPrimaryComboTriggersAndConsumes() throws {
        let clock = TestClock(10.0)
        let engine = try HotkeyEngine(primary: "left_ctrl+z", clock: { clock.now })

        XCTAssertNil(engine.onPress(KeyEvent(name: "left_ctrl")))
        XCTAssertFalse(engine.lastEventConsumed)

        let action = engine.onPress(KeyEvent(char: "z", vk: 6))
        XCTAssertEqual(action, .triggered)
        XCTAssertTrue(engine.lastEventConsumed)

        // Repeat while held should not re-trigger
        XCTAssertNil(engine.onPress(KeyEvent(char: "z", vk: 6)))

        XCTAssertNil(engine.onRelease(KeyEvent(char: "z", vk: 6)))
        XCTAssertTrue(engine.lastEventConsumed)
        XCTAssertNil(engine.onRelease(KeyEvent(name: "left_ctrl")))

        // Debounce blocks rapid re-trigger
        clock.now += 0.1
        XCTAssertNil(engine.onPress(KeyEvent(name: "left_ctrl")))
        XCTAssertNil(engine.onPress(KeyEvent(char: "z", vk: 6)))

        // After debounce window, triggers again
        clock.now += 0.5
        XCTAssertNil(engine.onRelease(KeyEvent(char: "z", vk: 6)))
        XCTAssertEqual(engine.onPress(KeyEvent(char: "z", vk: 6)), .triggered)
    }

    func testInteractiveCaptureComboAndModifierOnly() throws {
        let engine = try HotkeyEngine(primary: "left_ctrl+z")

        XCTAssertEqual(engine.beginCapture(slot: 2), .captureStarted(slot: 2))
        XCTAssertNil(engine.onPress(KeyEvent(name: "right_alt")))
        let completed = engine.onRelease(KeyEvent(name: "right_alt"))
        XCTAssertEqual(completed, .captureCompleted(slot: 2, spec: "right_alt"))
        XCTAssertEqual(engine.secondarySpec, "right_alt")

        // Secondary slot now triggers
        XCTAssertEqual(engine.onPress(KeyEvent(name: "right_alt")), .triggered)
    }
}
