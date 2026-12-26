import Foundation
import Observation
import WhisperCore

enum InterfaceLanguage: String, CaseIterable {
    case russian = "ru", english = "en", german = "de", spanish = "es", french = "fr"

    init(saved: String?) {
        self = saved.flatMap(Self.init(rawValue:)) ?? .russian
    }

    var name: String {
        switch self {
        case .russian: return "Русский"
        case .english: return "English"
        case .german: return "Deutsch"
        case .spanish: return "Español"
        case .french: return "Français"
        }
    }

    var locale: Locale { Locale(identifier: rawValue) }

    // The distributed .app carries the same catalogs as SwiftPM's resource bundle.
    static let catalogs: [InterfaceLanguage: Bundle] = {
        let resources = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        return Dictionary(uniqueKeysWithValues: allCases.compactMap { language in
            guard let url = resources.url(forResource: language.rawValue, withExtension: "lproj"),
                  let bundle = Bundle(url: url) else { return nil }
            return (language, bundle)
        })
    }()

    func text(_ key: String) -> String {
        Self.catalogs[self]?.localizedString(forKey: key, value: key, table: nil) ?? key
    }
}

// Observe the language wherever SwiftUI builds a translated label, without
// recreating the view tree and losing drafts, scroll position or input focus.
// UserDefaults also supports reads from the audio and editor queues.
@Observable
final class InterfaceLocale {
    static let shared = InterfaceLocale()
    var language: InterfaceLanguage {
        get {
            access(keyPath: \.language)
            return InterfaceLanguage(saved: UserDefaults.standard.string(forKey: "interfaceLanguage"))
        }
        set {
            withMutation(keyPath: \.language) {
                UserDefaults.standard.set(newValue.rawValue, forKey: "interfaceLanguage")
            }
        }
    }
}

func L(_ key: String, _ arguments: String...) -> String {
    let template = InterfaceLocale.shared.language.text(key)
    return arguments.isEmpty ? template : String(format: template, arguments: arguments)
}

extension ActivationShortcut {
    var displayKey: String {
        guard case let .key(code, modifiers, _) = self, code == 49 else { return keyLabel }
        return modifiers.symbols + L("Пробел")
    }
    var displayStop: String { isDoubleTap ? stopLabel : displayKey }
    var displayStart: String {
        isDoubleTap ? L("Дважды %@ — начать", stopLabel) : L("%@ — начать", displayKey)
    }
    var displayInstructions: String { L("%@. %@ — закончить.", displayStart, displayStop) }
}
