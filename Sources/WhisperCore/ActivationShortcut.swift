import Foundation

public struct ShortcutModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let control = Self(rawValue: 1 << 0)
    public static let option = Self(rawValue: 1 << 1)
    public static let command = Self(rawValue: 1 << 2)
    public static let shift = Self(rawValue: 1 << 3)
    public static let all: Self = [.control, .option, .command, .shift]
    public var symbols: String {
        [(Self.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { contains($0.0) }.map(\.1).joined()
    }
}

public enum ShortcutModifier: String, CaseIterable, Codable, Identifiable, Sendable {
    case control, option, command, shift
    public var id: String { rawValue }
    public var title: String {
        switch self { case .control: return "Control"; case .option: return "Option"; case .command: return "Command"; case .shift: return "Shift" }
    }
    public var flag: ShortcutModifiers {
        switch self { case .control: return .control; case .option: return .option; case .command: return .command; case .shift: return .shift }
    }
    public var symbol: String { flag.symbols }
    public func matches(keyCode: UInt16) -> Bool {
        switch self {
        case .control: return [59, 62].contains(keyCode)
        case .option: return [58, 61].contains(keyCode)
        case .command: return [55, 54].contains(keyCode)
        case .shift: return [56, 60].contains(keyCode)
        }
    }
}

public enum ActivationShortcut: Codable, Equatable, Sendable {
    case doubleTap(ShortcutModifier)
    case key(code: UInt16, modifiers: ShortcutModifiers, label: String)
    public static let `default`: Self = .doubleTap(.control)
    public var isDoubleTap: Bool { if case .doubleTap = self { return true }; return false }
    public var keyLabel: String {
        switch self { case .doubleTap(let modifier): return modifier.symbol; case .key(_, let modifiers, let label): return modifiers.symbols + label }
    }
    public var startLabel: String { isDoubleTap ? "\(keyLabel) × 2" : keyLabel }
    public var stopLabel: String {
        switch self { case .doubleTap(let modifier): return modifier.title; case .key: return keyLabel }
    }
    public var startHint: String {
        switch self { case .doubleTap(let modifier): return "Дважды \(modifier.title) — начать"; case .key: return "\(keyLabel) — начать" }
    }
    public var instructions: String { "\(startHint). \(stopLabel) — закончить." }
    public var isValid: Bool {
        switch self {
        case .doubleTap: return true
        case .key(let code, let modifiers, let label):
            return code != 53 && !label.isEmpty && label.count <= 24 && modifiers.isSubset(of: .all)
                && (!modifiers.intersection([.control, .option, .command]).isEmpty || Self.functionKeyLabel(code) != nil)
        }
    }
    public static func functionKeyLabel(_ code: UInt16) -> String? {
        let codes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        return codes.firstIndex(of: code).map { "F\($0 + 1)" }
    }
}

public enum ShortcutEventKind { case keyDown, keyUp, modifiersChanged }
public enum ShortcutPhase { case idle, recording, processing }
public enum ShortcutAction: Equatable { case start, stop, skipEditing }

/// Pure event matching; shared by the native monitor and regression tests.
public struct ActivationShortcutDetector {
    private var taps = DoubleControlDetector()
    private var keyIsDown = false
    private var capturedKey: UInt16?
    public init() {}
    public mutating func reset() { taps.reset(); keyIsDown = false; capturedKey = nil }
    public mutating func suppressUntilRelease(of code: UInt16) { reset(); capturedKey = code }
    public mutating func action(shortcut: ActivationShortcut, kind: ShortcutEventKind, code: UInt16,
                                modifiers: ShortcutModifiers, timestamp: TimeInterval, isRepeat: Bool = false,
                                hasExtraModifier: Bool = false, phase: ShortcutPhase) -> ShortcutAction? {
        if let capturedKey {
            if kind == .keyUp, code == capturedKey { self.capturedKey = nil }
            return nil
        }
        switch shortcut {
        case .doubleTap(let modifier):
            guard kind == .modifiersChanged, modifier.matches(keyCode: code) else {
                if kind != .keyUp { taps.reset() }
                return nil
            }
            let result = taps.action(controlDown: modifiers.contains(modifier.flag),
                                     otherModifierDown: hasExtraModifier || !modifiers.subtracting(modifier.flag).isEmpty,
                                     timestamp: timestamp, isRecording: phase != .idle)
            switch result { case .start: return .start; case .stop: return phase == .processing ? .skipEditing : .stop; case nil: return nil }
        case .key(let keyCode, let required, _):
            if kind == .keyUp, code == keyCode { keyIsDown = false; return nil }
            guard kind == .keyDown, code == keyCode, modifiers == required,
                  !isRepeat, !keyIsDown, !hasExtraModifier else { return nil }
            keyIsDown = true
            switch phase { case .idle: return .start; case .recording: return .stop; case .processing: return .skipEditing }
        }
    }
}
