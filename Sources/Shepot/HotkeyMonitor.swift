import AppKit
import Carbon
import WhisperCore

extension ShortcutModifiers {
    init(_ flags: NSEvent.ModifierFlags) {
        self = []
        if flags.contains(.control) { insert(.control) }
        if flags.contains(.option) { insert(.option) }
        if flags.contains(.command) { insert(.command) }
        if flags.contains(.shift) { insert(.shift) }
    }
}

enum ShortcutKeyboard {
    static func shortcut(for event: NSEvent) -> ActivationShortcut? {
        let special: [UInt16: String] = [49: L("Пробел"), 48: "Tab", 36: "Return", 76: "Enter", 51: "⌫", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑"]
        let label = ActivationShortcut.functionKeyLabel(event.keyCode) ?? special[event.keyCode]
            ?? event.charactersIgnoringModifiers?.uppercased() ?? ""
        let shortcut = ActivationShortcut.key(code: event.keyCode, modifiers: ShortcutModifiers(event.modifierFlags), label: label)
        return shortcut.isValid ? shortcut : nil
    }
}

@MainActor
final class HotkeyMonitor {
    private var global: Any?
    private var local: Any?
    private var detector = ActivationShortcutDetector()
    private var registeredKey: EventHotKeyRef?
    private var carbonHandler: EventHandlerRef?
    var shortcut: ActivationShortcut = .default { didSet { detector.reset(); registerShortcut() } }
    var captureHandler: ((NSEvent) -> Void)? { didSet { detector.reset(); registerShortcut() } }
    var onRegistrationError: ((String) -> Void)?
    var isRecording: (() -> Bool)?
    var isProcessing: (() -> Bool)?
    var onSkipEditing: (() -> Void)?
    var onStart: (() -> Void)?
    var onStop: (() -> Void)?
    var onEscape: (() -> Void)?
    func suppressUntilRelease(of code: UInt16) { detector.suppressUntilRelease(of: code) }
    func start() {
        guard global == nil, local == nil else { return }
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        global = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated { _ = self?.handle(event, isLocal: false) }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event, isLocal: true) == true ? nil : event
        }
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            return MainActor.assumeIsolated {
                Unmanaged<HotkeyMonitor>.fromOpaque(context).takeUnretainedValue().handleRegisteredKey(event)
            }
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), &carbonHandler)
        registerShortcut()
    }
    func stop() {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
        if let registeredKey { UnregisterEventHotKey(registeredKey) }
        if let carbonHandler { RemoveEventHandler(carbonHandler) }
        registeredKey = nil; carbonHandler = nil
        global = nil; local = nil; detector.reset()
    }
    private func registerShortcut() {
        if let registeredKey { UnregisterEventHotKey(registeredKey) }
        registeredKey = nil
        guard global != nil || local != nil else { return }
        onRegistrationError?("")
        guard captureHandler == nil, case .key(let code, let modifiers, _) = shortcut else { return }
        var flags: UInt32 = 0
        if modifiers.contains(.control) { flags |= UInt32(controlKey) }
        if modifiers.contains(.option) { flags |= UInt32(optionKey) }
        if modifiers.contains(.command) { flags |= UInt32(cmdKey) }
        if modifiers.contains(.shift) { flags |= UInt32(shiftKey) }
        let result = RegisterEventHotKey(UInt32(code), flags, EventHotKeyID(signature: 0x53485054, id: 1), GetApplicationEventTarget(), 0, &registeredKey)
        if result != noErr { onRegistrationError?(L("Не удалось назначить %@. Возможно, сочетание занято. Выберите другое.", shortcut.displayKey)) }
    }
    private func handleRegisteredKey(_ event: EventRef) -> OSStatus {
        guard captureHandler == nil, case .key(let code, let modifiers, _) = shortcut else { return OSStatus(eventNotHandledErr) }
        var keyID = EventHotKeyID()
        guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                MemoryLayout<EventHotKeyID>.size, nil, &keyID) == noErr,
              keyID.signature == 0x53485054, keyID.id == 1 else { return OSStatus(eventNotHandledErr) }
        let kind: ShortcutEventKind = GetEventKind(event) == UInt32(kEventHotKeyReleased) ? .keyUp : .keyDown
        perform(detector.action(shortcut: shortcut, kind: kind, code: code, modifiers: modifiers,
                                timestamp: GetEventTime(event), phase: currentPhase))
        return noErr
    }
    private var currentPhase: ShortcutPhase { isRecording?() == true ? .recording : isProcessing?() == true ? .processing : .idle }
    private func perform(_ action: ShortcutAction?) {
        switch action { case .start: onStart?(); case .stop: onStop?(); case .skipEditing: onSkipEditing?(); case nil: break }
    }
    /// Returns whether this app's key event was consumed by shortcut capture or activation.
    @discardableResult private func handle(_ event: NSEvent, isLocal: Bool) -> Bool {
        if let captureHandler {
            if isLocal { captureHandler(event) }
            return isLocal && event.type == .keyDown
        }
        if event.type == .keyDown, event.keyCode == 53 { detector.reset(); onEscape?(); return false }
        // Carbon consumes registered chords globally, so the destination field does not
        // receive their letters or spaces. NSEvent handles only double modifier taps.
        guard shortcut.isDoubleTap else { return false }
        let kind: ShortcutEventKind
        switch event.type { case .keyDown: kind = .keyDown; case .keyUp: kind = .keyUp; default: kind = .modifiersChanged }
        // Fn is implicit on F-keys; for modifier taps it must still invalidate a chord.
        let extra = shortcut.isDoubleTap && event.modifierFlags.contains(.function)
        let action = detector.action(shortcut: shortcut, kind: kind, code: event.keyCode,
                                     modifiers: ShortcutModifiers(event.modifierFlags), timestamp: event.timestamp,
                                     isRepeat: event.type == .keyDown && event.isARepeat,
                                     hasExtraModifier: extra, phase: currentPhase)
        perform(action)
        return action != nil && event.type == .keyDown
    }
}
