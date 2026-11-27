import AppKit
import XCTest
import WhisperCore
@testable import Shepot

@MainActor final class ShortcutSettingsTests: XCTestCase {
    private func defaults() -> UserDefaults {
        let name = "shepot-shortcut-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }
    private func model() -> AppModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return AppModel(history: HistoryStore(directory: directory), settings: AppSettings(defaults: defaults()))
    }
    private func event(_ type: NSEvent.EventType = .keyDown, code: UInt16, flags: NSEvent.ModifierFlags = [], characters: String = "") -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0, context: nil,
                        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }
    func testExistingSettingsKeepDoubleControlAndNewChoicePersists() {
        let defaults = defaults(), settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.activationShortcut, .default)
        let custom = ActivationShortcut.key(code: 49, modifiers: .option, label: "Пробел")
        settings.activationShortcut = custom
        XCTAssertEqual(AppSettings(defaults: defaults).activationShortcut, custom)
    }
    func testInvalidOrCorruptSettingsFallBackToControl() throws {
        let defaults = defaults()
        defaults.set(Data("broken".utf8), forKey: "activationShortcut")
        XCTAssertEqual(AppSettings(defaults: defaults).activationShortcut, .default)
        defaults.set(try JSONEncoder().encode(ActivationShortcut.key(code: 0, modifiers: [], label: "A")), forKey: "activationShortcut")
        XCTAssertEqual(AppSettings(defaults: defaults).activationShortcut, .default)
    }
    func testSettingsChangeImmediatelyUpdatesMatcherAndMenuCallback() {
        let model = model()
        var changed: ActivationShortcut?
        model.onShortcutChange = { changed = $0 }
        model.settings.activationShortcut = .doubleTap(.option)
        XCTAssertEqual(model.hotkey.shortcut, .doubleTap(.option))
        XCTAssertEqual(changed, .doubleTap(.option))
    }
    func testCaptureSavesChordAndEndsWithoutStartingRecording() {
        let model = model()
        model.beginShortcutCapture()
        model.hotkey.captureHandler?(event(.flagsChanged, code: 58, flags: .option))
        XCTAssertTrue(model.shortcutCaptureActive)
        model.hotkey.captureHandler?(event(code: 49, flags: .option, characters: " "))
        XCTAssertEqual(model.settings.activationShortcut, .key(code: 49, modifiers: .option, label: "Пробел"))
        XCTAssertFalse(model.shortcutCaptureActive)
        XCTAssertNil(model.hotkey.captureHandler)
        XCTAssertEqual(model.phase, .idle)
    }
    func testModifierIsSavedOnlyAfterRelease() {
        let model = model()
        model.beginShortcutCapture()
        model.hotkey.captureHandler?(event(.flagsChanged, code: 54, flags: .command))
        XCTAssertEqual(model.settings.activationShortcut, .default)
        model.hotkey.captureHandler?(event(.flagsChanged, code: 54))
        XCTAssertEqual(model.settings.activationShortcut, .doubleTap(.command))
        XCTAssertFalse(model.shortcutCaptureActive)
    }
    func testEscapeAndCancellationKeepPreviousChoice() {
        let model = model()
        model.settings.activationShortcut = .doubleTap(.shift)
        model.beginShortcutCapture()
        model.hotkey.captureHandler?(event(code: 53))
        XCTAssertFalse(model.shortcutCaptureActive)
        XCTAssertEqual(model.settings.activationShortcut, .doubleTap(.shift))
        model.beginShortcutCapture()
        model.cancelShortcutCapture()
        XCTAssertNil(model.hotkey.captureHandler)
        XCTAssertEqual(model.settings.activationShortcut, .doubleTap(.shift))
    }
    func testPlainLettersAreRejectedAndFKeysAccepted() {
        let model = model()
        model.beginShortcutCapture()
        model.hotkey.captureHandler?(event(code: 0, characters: "a"))
        XCTAssertTrue(model.shortcutCaptureActive)
        XCTAssertEqual(model.settings.activationShortcut, .default)
        model.hotkey.captureHandler?(event(code: 100, flags: .function))
        XCTAssertEqual(model.settings.activationShortcut, .key(code: 100, modifiers: [], label: "F8"))
    }
    func testCaptureDoesNotInterruptRecording() {
        let model = model()
        model.phase = .recording
        model.beginShortcutCapture()
        XCTAssertFalse(model.shortcutCaptureActive)
        XCTAssertNil(model.hotkey.captureHandler)
        model.phase = .idle
    }
}
