import XCTest
@testable import WhisperCore

final class ActivationShortcutTests: XCTestCase {
    func testEveryModifierStartsOnTwoCompleteTapsAndStopsOnFirstDown() {
        let codes: [ShortcutModifier: UInt16] = [.control: 59, .option: 58, .command: 55, .shift: 56]
        for modifier in ShortcutModifier.allCases {
            var detector = ActivationShortcutDetector()
            let shortcut = ActivationShortcut.doubleTap(modifier), code = codes[modifier]!
            XCTAssertNil(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: code, modifiers: modifier.flag, timestamp: 1, phase: .idle))
            XCTAssertNil(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: code, modifiers: [], timestamp: 1.1, phase: .idle))
            XCTAssertNil(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: code, modifiers: modifier.flag, timestamp: 1.2, phase: .idle))
            XCTAssertEqual(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: code, modifiers: [], timestamp: 1.3, phase: .idle), .start)
            XCTAssertEqual(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: code, modifiers: modifier.flag, timestamp: 2, phase: .recording), .stop)
            XCTAssertNil(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: code, modifiers: [], timestamp: 2.1, phase: .idle))
        }
    }
    func testOldControlNoLongerTriggersOptionShortcut() {
        var detector = ActivationShortcutDetector()
        for (time, flags) in [(1.0, ShortcutModifiers.control), (1.1, []), (1.2, .control), (1.3, [])] {
            XCTAssertNil(detector.action(shortcut: .doubleTap(.option), kind: .modifiersChanged, code: 59, modifiers: flags, timestamp: time, phase: .idle))
        }
        XCTAssertNil(detector.action(shortcut: .doubleTap(.option), kind: .modifiersChanged, code: 59, modifiers: .control, timestamp: 2, phase: .recording))
    }
    func testChordsAndLongHoldsDoNotBecomeDoubleTaps() {
        var detector = ActivationShortcutDetector()
        let shortcut = ActivationShortcut.doubleTap(.command)
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: 55, modifiers: .command, timestamp: 1, phase: .idle))
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyDown, code: 8, modifiers: .command, timestamp: 1.05, phase: .idle))
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: 55, modifiers: [], timestamp: 1.1, phase: .idle))
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: 55, modifiers: .command, timestamp: 1.2, phase: .idle))
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .modifiersChanged, code: 55, modifiers: [], timestamp: 2, phase: .idle))
    }
    func testCustomShortcutTogglesOnlyOnNewPressAndSkipsEditing() {
        var detector = ActivationShortcutDetector()
        let shortcut = ActivationShortcut.key(code: 49, modifiers: .option, label: "Пробел")
        XCTAssertEqual(detector.action(shortcut: shortcut, kind: .keyDown, code: 49, modifiers: .option, timestamp: 1, phase: .idle), .start)
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyDown, code: 49, modifiers: .option, timestamp: 1.1, isRepeat: true, phase: .recording))
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyDown, code: 49, modifiers: .option, timestamp: 1.15, phase: .recording))
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyUp, code: 49, modifiers: [], timestamp: 1.2, phase: .recording))
        XCTAssertEqual(detector.action(shortcut: shortcut, kind: .keyDown, code: 49, modifiers: .option, timestamp: 2, phase: .recording), .stop)
        _ = detector.action(shortcut: shortcut, kind: .keyUp, code: 49, modifiers: [], timestamp: 2.1, phase: .processing)
        XCTAssertEqual(detector.action(shortcut: shortcut, kind: .keyDown, code: 49, modifiers: .option, timestamp: 3, phase: .processing), .skipEditing)
    }
    func testCustomChordRequiresExactModifiers() {
        var detector = ActivationShortcutDetector()
        let shortcut = ActivationShortcut.key(code: 49, modifiers: .option, label: "Пробел")
        for flags: ShortcutModifiers in [[], .control, [.option, .shift], [.option, .command]] {
            XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyDown, code: 49, modifiers: flags, timestamp: 1, phase: .idle))
        }
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyDown, code: 0, modifiers: .option, timestamp: 1, phase: .idle))
    }
    func testSingleModifierSkipsEditingAndRightModifierWorks() {
        var detector = ActivationShortcutDetector()
        XCTAssertEqual(detector.action(shortcut: .doubleTap(.option), kind: .modifiersChanged, code: 61, modifiers: .option, timestamp: 1, phase: .processing), .skipEditing)
    }
    func testChangingShortcutClearsHeldState() {
        var detector = ActivationShortcutDetector()
        let shortcut = ActivationShortcut.key(code: 100, modifiers: [], label: "F8")
        XCTAssertEqual(detector.action(shortcut: shortcut, kind: .keyDown, code: 100, modifiers: [], timestamp: 1, phase: .idle), .start)
        detector.reset()
        XCTAssertEqual(detector.action(shortcut: shortcut, kind: .keyDown, code: 100, modifiers: [], timestamp: 2, phase: .idle), .start)
    }
    func testValidationAndCodableRoundTrip() throws {
        for shortcut in [ActivationShortcut.default, .doubleTap(.shift), .key(code: 100, modifiers: [], label: "F8"), .key(code: 49, modifiers: [.control, .option], label: "Пробел")] {
            XCTAssertTrue(shortcut.isValid)
            XCTAssertEqual(try JSONDecoder().decode(ActivationShortcut.self, from: JSONEncoder().encode(shortcut)), shortcut)
        }
        XCTAssertFalse(ActivationShortcut.key(code: 0, modifiers: [], label: "A").isValid)
        XCTAssertFalse(ActivationShortcut.key(code: 0, modifiers: .shift, label: "A").isValid)
        XCTAssertFalse(ActivationShortcut.key(code: 53, modifiers: .option, label: "Esc").isValid)
    }
    func testHintsDescribeSelectedShortcut() {
        XCTAssertEqual(ActivationShortcut.doubleTap(.option).instructions, "Дважды Option — начать. Option — закончить.")
        let shortcut = ActivationShortcut.key(code: 49, modifiers: [.control, .option], label: "Пробел")
        XCTAssertEqual(shortcut.startLabel, "⌃⌥Пробел")
        XCTAssertFalse(shortcut.instructions.contains("Control"))
    }
    func testCapturingShortcutCannotActivateItUntilKeyReleased() {
        var detector = ActivationShortcutDetector()
        let shortcut = ActivationShortcut.key(code: 100, modifiers: [], label: "F8")
        detector.suppressUntilRelease(of: 100)
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyDown, code: 100, modifiers: [], timestamp: 1, phase: .idle))
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyDown, code: 100, modifiers: [], timestamp: 1.1, isRepeat: true, phase: .idle))
        XCTAssertNil(detector.action(shortcut: shortcut, kind: .keyUp, code: 100, modifiers: [], timestamp: 1.2, phase: .idle))
        XCTAssertEqual(detector.action(shortcut: shortcut, kind: .keyDown, code: 100, modifiers: [], timestamp: 2, phase: .idle), .start)
    }
}
