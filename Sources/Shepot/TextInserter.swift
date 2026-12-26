import AppKit
import ApplicationServices
import Carbon

enum InsertionMethod {
    case keyboard, selectionOnly, selectionOrKeyboard
}

@MainActor
protocol TextInputTarget {
    var appName: String { get }
    var bundleID: String? { get }
    var secure: Bool { get }
    var insertionMethod: InsertionMethod { get }
    func readState() -> TextInputState?
    func focusProblem() -> String?
    func replaceSelection(_ text: String) -> Bool
    func typeUnicode(_ text: String) async throws
}

extension TextInputTarget {
    var bundleID: String? { nil }
    var insertionMethod: InsertionMethod { .selectionOrKeyboard }
}

struct TextInputState: Equatable {
    var value: String
    var selection: NSRange?

    func expectedValue(inserting text: String) -> String? {
        guard let selection, selection.location != NSNotFound,
              selection.location >= 0, selection.length >= 0,
              selection.location <= value.utf16.count, selection.length <= value.utf16.count - selection.location else { return nil }
        return (value as NSString).replacingCharacters(in: selection, with: text)
    }
    func confirmsInsertion(_ text: String, from before: TextInputState) -> Bool {
        if let expected = before.expectedValue(inserting: text) {
            guard Self.comparable(value) == Self.comparable(expected) else { return false }
            // Replacing a selection with the same text is valid only when the caret advances.
            return value != before.value || selection != before.selection
        }
        let after = Self.comparable(value), previous = Self.comparable(before.value), inserted = Self.comparable(text)
        guard after != previous, !inserted.isEmpty, let range = after.range(of: inserted) else { return false }
        var withoutInsertion = after
        withoutInsertion.removeSubrange(range)
        return Self.comparable(withoutInsertion) == previous
    }
    private static func comparable(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private enum InputVerification { case confirmed, unchanged, changedUnexpectedly, unavailable }

enum InsertionOutcome { case confirmed, sentUnverified, failed }

enum InputFieldGeometry {
    static func isSameField(_ initial: CGRect, _ current: CGRect) -> Bool {
        let sameColumn = abs(initial.minX - current.minX) < 2 && abs(initial.width - current.width) < 2
        // Chat composers grow upward or downward while receiving a long dictation.
        let sameAnchor = abs(initial.minY - current.minY) < 2 || abs(initial.maxY - current.maxY) < 2
        return sameColumn && sameAnchor
    }
}

struct InsertionResult {
    var outcome: InsertionOutcome
    var message: String
    var inserted: Bool { outcome == .confirmed }
    var shouldDismissHUD: Bool { outcome != .failed }
}

enum UnicodeInput {
    // Respect UTF-16 boundaries, including surrogate pairs, across keyboard events.
    static func chunks(_ text: String, limit: Int = 20) -> [[UniChar]] {
        let units = Array(text.utf16), limit = max(2, limit)
        var chunks: [[UniChar]] = [], start = 0
        while start < units.count {
            var end = start + min(limit, units.count - start)
            if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
            chunks.append(Array(units[start..<end]))
            start = end
        }
        return chunks
    }
    static func events(for units: [UniChar]) throws -> (CGEvent, CGEvent) {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            throw AppError.message(L("macOS не удалось создать события ввода."))
        }
        down.flags = []; up.flags = []
        units.withUnsafeBufferPointer { buffer in
            down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
            up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
        }
        return (down, up)
    }
}

@MainActor
final class TextInserter {
    typealias Target = any TextInputTarget
    func captureTarget() -> Target? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier,
           let responder = NSApp.keyWindow?.firstResponder,
           responder is NSTextInputClient {
            return LocalTextTarget(responder: responder)
        }
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let element = AppControlAccess.canControl(app.bundleIdentifier) ? Self.focusedElement(pid: app.processIdentifier) : nil
        return ExternalTextTarget(app: app, element: element)
    }
    fileprivate static func focusedElement(pid: pid_t) -> AXUIElement? {
        var value: CFTypeRef?
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// No clipboard access in this path, including all failures and cancellations.
    func deliver(_ text: String, to target: Target?, modifiersDown: () -> Bool = {
        !CGEventSource.flagsState(.combinedSessionState).intersection([.maskControl, .maskCommand, .maskShift, .maskAlternate]).isEmpty
    }) async -> InsertionResult {
        guard !text.isEmpty else { return InsertionResult(outcome: .failed, message: L("Нет текста для вставки.")) }
        guard let target else { return InsertionResult(outcome: .failed, message: L("Выберите поле ввода и нажмите «Вставить в поле».")) }
        guard !target.secure else { return InsertionResult(outcome: .failed, message: L("В поле пароля текст не вводится. Выберите обычное поле.")) }
        // Wait for the activation shortcut modifiers to be released before injecting text.
        let releaseDeadline = ContinuousClock.now + .seconds(3)
        while modifiersDown(), ContinuousClock.now < releaseDeadline {
            do { try await Task.sleep(for: .milliseconds(10)) }
            catch { return InsertionResult(outcome: .failed, message: L("Вставка отменена.")) }
        }
        guard !Task.isCancelled else { return InsertionResult(outcome: .failed, message: L("Вставка отменена.")) }
        guard !modifiersDown() else { return InsertionResult(outcome: .failed, message: L("Отпустите клавиши сочетания и нажмите «Вставить в поле».")) }
        if let problem = target.focusProblem() { return InsertionResult(outcome: .failed, message: problem) }
        let method = target.insertionMethod
        let before = target.readState()
        let cannotType = InsertionResult(outcome: .failed, message: L("Это поле не принимает прямую вставку, а отправка клавиш недоступна. Нажмите «Копировать» и вставьте текст через ⌘V."))
        if method == .selectionOnly, before?.expectedValue(inserting: text) == nil { return cannotType }
        if method != .keyboard, before != nil, target.replaceSelection(text) {
            switch await verify(text, before: before, target: target) {
            case .confirmed: return InsertionResult(outcome: .confirmed, message: L("Вставлено в %@", target.appName))
            case .unchanged: break // Some AX setters return success while doing nothing.
            case .changedUnexpectedly, .unavailable:
                return InsertionResult(outcome: .failed, message: L("Поле изменилось, но вставку подтвердить не удалось. Проверьте текст в поле перед повторной вставкой."))
            }
        }
        guard method != .selectionOnly else { return cannotType }
        do {
            try await target.typeUnicode(text)
            switch await verify(text, before: before, target: target) {
            case .confirmed: return InsertionResult(outcome: .confirmed, message: L("Вставлено в %@", target.appName))
            case .unchanged: return InsertionResult(outcome: .failed, message: L("Поле не приняло текст. Нажмите «Копировать» и вставьте его через ⌘V."))
            case .changedUnexpectedly:
                guard !Task.isCancelled else { return InsertionResult(outcome: .failed, message: L("Вставка отменена.")) }
                if let problem = target.focusProblem() { return InsertionResult(outcome: .failed, message: problem) }
                return InsertionResult(outcome: .sentUnverified, message: L("Ввод завершён; поле изменилось. Точное совпадение автоматически подтвердить не удалось."))
            case .unavailable:
                guard !Task.isCancelled else { return InsertionResult(outcome: .failed, message: L("Вставка отменена.")) }
                if let problem = target.focusProblem() { return InsertionResult(outcome: .failed, message: problem) }
                // An opaque input is not a confirmed insertion or a known failure.
                // All events were sent; keep the diagnostic without holding the HUD open.
                return InsertionResult(outcome: .sentUnverified, message: L("События ввода отправлены, но это поле не позволяет подтвердить результат. Проверьте текст в поле."))
            }
        } catch { return InsertionResult(outcome: .failed, message: error.localizedDescription) }
    }
    private func verify(_ text: String, before: TextInputState?, target: Target) async -> InputVerification {
        guard let before else { return .unavailable }
        var observed: TextInputState?
        for attempt in 0..<18 {
            guard !Task.isCancelled, target.focusProblem() == nil else { return .unavailable }
            observed = target.readState()
            if let observed, observed.confirmsInsertion(text, from: before) {
                // Allow the target UI to render; don't trust a transient AX cache update.
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return .unavailable }
                guard !Task.isCancelled, target.focusProblem() == nil else { return .unavailable }
                if target.readState()?.confirmsInsertion(text, from: before) == true { return .confirmed }
            }
            // Check promptly on the next frame, keeping the grace period for slow fields.
            if attempt < 17 {
                do { try await Task.sleep(for: .milliseconds(attempt < 2 ? 10 : 30)) }
                catch { return .unavailable }
            }
        }
        guard let observed else { return .unavailable }
        return observed == before ? .unchanged : .changedUnexpectedly
    }
    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
        // Used only by explicit user-facing Copy buttons.
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}

@MainActor
final class LocalTextTarget: TextInputTarget {
    let appName = "Шёпот"
    let responder: NSResponder
    init(responder: NSResponder) { self.responder = responder }
    var secure: Bool {
        if let view = responder as? NSTextView { return view.delegate is NSSecureTextField }
        return responder is NSSecureTextField
    }
    func focusProblem() -> String? {
        NSApp.keyWindow?.firstResponder === responder ? nil : L("Выберите исходное поле и нажмите «Вставить в поле».")
    }
    func replaceSelection(_ text: String) -> Bool {
        guard let client = responder as? NSTextInputClient else { return false }
        client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        return true
    }
    func readState() -> TextInputState? {
        guard let view = responder as? NSTextView else { return nil }
        return TextInputState(value: view.string, selection: view.selectedRange())
    }
    func typeUnicode(_ text: String) async throws { throw AppError.message(L("Это поле не поддерживает ввод текста.")) }
}

@MainActor
private final class ExternalTextTarget: TextInputTarget {
    // Per-app control can allow AXSelectedText without granting global event posting.
    var insertionMethod: InsertionMethod { CGPreflightPostEventAccess() ? .keyboard : .selectionOnly }
    var bundleID: String? { app.bundleIdentifier }
    let app: NSRunningApplication
    let element: AXUIElement?
    let secure: Bool
    let initialID: String?
    let initialFrame: CGRect?
    let initialRole: String?
    let initialWindow: AXUIElement?
    var appName: String { app.localizedName ?? L("приложение") }

    init(app: NSRunningApplication, element: AXUIElement?) {
        self.app = app; self.element = element
        secure = Self.string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        let snapshot = Self.attributes(element, [kAXIdentifierAttribute, kAXRoleAttribute, kAXPositionAttribute,
                                                 kAXSizeAttribute, kAXWindowAttribute])
        initialID = snapshot[kAXIdentifierAttribute] as? String
        initialRole = snapshot[kAXRoleAttribute] as? String
        initialFrame = Self.frame(snapshot)
        initialWindow = Self.window(snapshot)
    }
    func focusProblem() -> String? {
        guard AppControlAccess.canControl(bundleID) else {
            return AppControlAccess.deniedMessage(for: appName)
        }
        guard !app.isTerminated else { return L("Исходное приложение закрыто. Выберите новое поле и нажмите «Вставить в поле».") }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier else {
            return L("Выберите поле в %@ и нажмите «Вставить в поле».", appName)
        }
        guard !IsSecureEventInputEnabled() else { return L("Защищённый ввод включён. Переключитесь в обычное текстовое поле.") }
        let current = TextInserter.focusedElement(pid: app.processIdentifier)
        if Self.string(current, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { return L("В поле пароля текст не вводится.") }
        guard let element, let current else { return nil }
        if CFEqual(element, current) { return nil }
        let snapshot = Self.attributes(current, [kAXIdentifierAttribute, kAXRoleAttribute, kAXPositionAttribute,
                                                 kAXSizeAttribute, kAXWindowAttribute])
        let sameWindow: Bool
        if let initialWindow, let currentWindow = Self.window(snapshot) { sameWindow = CFEqual(initialWindow, currentWindow) }
        else { sameWindow = false }
        // Browsers can recreate AX objects for the same input while a dictation is processing.
        if sameWindow, let initialID, !initialID.isEmpty, initialID == snapshot[kAXIdentifierAttribute] as? String,
           initialRole == snapshot[kAXRoleAttribute] as? String { return nil }
        if sameWindow, let initialFrame, let currentFrame = Self.frame(snapshot), initialRole == snapshot[kAXRoleAttribute] as? String,
           InputFieldGeometry.isSameField(initialFrame, currentFrame) { return nil }
        return L("Поле ввода изменилось. Нажмите «Вставить в поле», чтобы ввести текст в выбранное поле.")
    }
    func replaceSelection(_ text: String) -> Bool {
        guard !Task.isCancelled, focusProblem() == nil,
              let current = TextInserter.focusedElement(pid: app.processIdentifier),
              Self.string(current, kAXSubroleAttribute) != kAXSecureTextFieldSubrole else { return false }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(current, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(current, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }
    func readState() -> TextInputState? {
        guard let current = TextInserter.focusedElement(pid: app.processIdentifier) else { return nil }
        let snapshot = Self.attributes(current, [kAXValueAttribute, kAXSelectedTextRangeAttribute])
        guard let value = snapshot[kAXValueAttribute] as? String else { return nil }
        var range = CFRange(location: 0, length: 0)
        var selection: NSRange?
        if let rangeValue = snapshot[kAXSelectedTextRangeAttribute], CFGetTypeID(rangeValue) == AXValueGetTypeID(),
           AXValueGetValue(rangeValue as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 {
            selection = NSRange(location: range.location, length: range.length)
        }
        return TextInputState(value: value, selection: selection)
    }
    func typeUnicode(_ text: String) async throws {
        guard CGPreflightPostEventAccess() else {
            throw AppError.message(L("macOS не разрешает отправку клавиш. Нажмите «Копировать» и вставьте текст через ⌘V."))
        }
        for (index, units) in UnicodeInput.chunks(text).enumerated() {
            if index > 0 { try await Task.sleep(for: .milliseconds(4)) }
            try Task.checkCancellation()
            if let problem = focusProblem() { throw AppError.message(problem + L(" Ввод остановлен.")) }
            let flags = CGEventSource.flagsState(.combinedSessionState)
            guard flags.intersection([.maskControl, .maskCommand, .maskShift, .maskAlternate]).isEmpty else {
                throw AppError.message(L("Ввод остановлен: нажата клавиша-модификатор. Текст остался в панели."))
            }
            let (down, up) = try UnicodeInput.events(for: units)
            down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        }
    }
    // One cross-process request instead of a round trip for every field property.
    private static func attributes(_ element: AXUIElement?, _ names: [String]) -> [String: AnyObject] {
        guard let element else { return [:] }
        var values: CFArray?
        if AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values) == .success,
           let array = values as? [AnyObject], array.count == names.count {
            return Dictionary(uniqueKeysWithValues: zip(names, array))
        }
        // Some editors only implement single-attribute queries.
        var result: [String: AnyObject] = [:]
        for name in names {
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success { result[name] = value }
        }
        return result
    }
    private static func window(_ attributes: [String: AnyObject]) -> AXUIElement? {
        guard let value = attributes[kAXWindowAttribute], CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    private static func string(_ element: AXUIElement?, _ attribute: String) -> String? {
        guard let element else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
    private static func frame(_ attributes: [String: AnyObject]) -> CGRect? {
        guard let p = attributes[kAXPositionAttribute], let s = attributes[kAXSizeAttribute],
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
}
