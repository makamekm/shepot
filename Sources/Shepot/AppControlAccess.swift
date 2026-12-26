import AppKit
import ApplicationServices

/// On 27.3 AXIsProcessTrusted() may mean that just one app is allowed.
/// Query again for the actual destination at delivery time, including on retry.
enum AppControlAccess: Equatable {
    case unavailable, selectedApps, selectionOnly, keyboard

    static var settingsName: String {
        if #available(macOS 27.3, *) { return L("Обход защиты системы и приложений") }
        return L("Универсальный доступ")
    }

    static var current: Self {
        guard AXIsProcessTrusted() else { return .unavailable }
        if let options = targetOptions, !options.check(options.allApplications) { return .selectedApps }
        return CGPreflightPostEventAccess() ? .keyboard : .selectionOnly
    }

    static func canControl(_ bundleID: String?) -> Bool {
        guard let options = targetOptions else { return AXIsProcessTrusted() }
        return options.check(bundleID.map { $0 as CFString } ?? options.allApplications)
    }

    static var supportsTargetChecks: Bool { targetOptions != nil }

    static func request(for bundleID: String? = nil) {
        var request: [String: Any] = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        if let options = targetOptions, let bundleID {
            request[options.targetKey as String] = bundleID
        }
        _ = AXIsProcessTrustedWithOptions(request as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    static func deniedMessage(for app: String) -> String {
        L("macOS не разрешает Шёпоту вводить текст в %@. Проверьте раздел «%@» или нажмите «Копировать» и вставьте текст через ⌘V.", app, settingsName)
    }

    var description: String {
        switch self {
        case .unavailable: return L("Нет доступа к другим приложениям")
        case .selectedApps: return L("Доступ к выбранным приложениям")
        case .selectionOnly: return L("Ввод только в поддерживаемые поля")
        case .keyboard: return L("Доступ к вводу разрешён")
        }
    }

    // Only the two public 27.3 SDK constants are cached. Resolve them at
    // runtime so builds with the macOS 26 SDK can use per-app checks too.
    private struct TargetOptions {
        let targetKey: CFString
        let allApplications: CFString

        func check(_ target: CFString) -> Bool {
            AXIsProcessTrustedWithOptions([targetKey as String: target] as CFDictionary)
        }
    }

    private static let targetOptions: TargetOptions? = {
        guard #available(macOS 27.3, *), let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let key = dlsym(handle, "kAXTrustedCheckOptionTargetBundleIdentifier"),
              let all = dlsym(handle, "kAXTrustedCheckTargetAllApplications") else { return nil }
        return TargetOptions(targetKey: key.load(as: CFString.self), allApplications: all.load(as: CFString.self))
    }()
}
