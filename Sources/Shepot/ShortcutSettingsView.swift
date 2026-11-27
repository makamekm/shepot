import SwiftUI
import WhisperCore

struct ShortcutSettingsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    private var selection: Binding<String> {
        Binding(get: {
            if case .doubleTap(let modifier) = settings.activationShortcut { return modifier.rawValue }
            return "custom"
        }, set: { value in
            app.cancelShortcutCapture()
            if let modifier = ShortcutModifier(rawValue: value) { settings.activationShortcut = .doubleTap(modifier) }
            else { app.beginShortcutCapture() }
        })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Клавиша активации", systemImage: "keyboard")
                Spacer()
                Picker("Клавиша активации", selection: selection) {
                    ForEach(ShortcutModifier.allCases) { modifier in
                        Text("\(modifier.symbol) \(modifier.title) × 2").tag(modifier.rawValue)
                    }
                    Text(settings.activationShortcut.isDoubleTap ? "Своё сочетание…" : settings.activationShortcut.keyLabel).tag("custom")
                }.labelsHidden().frame(width: 210)
                Button("Изменить…") { app.beginShortcutCapture() }.buttonStyle(QuietButton())
            }.disabled(app.isBusy || app.inputTestRunning)
            if app.shortcutCaptureActive {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "keyboard.badge.ellipsis")
                    Text(app.shortcutCaptureHint).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Отмена") { app.cancelShortcutCapture() }.buttonStyle(.plain)
                }.padding(12).foregroundStyle(Palette.accent).background(Palette.lavender, in: RoundedRectangle(cornerRadius: 9))
            }
            Text(settings.activationShortcut.instructions).font(.system(size: 11, weight: .medium))
            Text("Выберите двойное нажатие модификатора или задайте своё сочетание, например ⌥Пробел или F8. Повторное сочетание останавливает запись; при редактировании вставляет без ожидания AI. Выбор сохраняется автоматически.")
                .font(.system(size: 10)).foregroundStyle(Palette.muted).fixedSize(horizontal: false, vertical: true)
            if !app.shortcutRegistrationError.isEmpty {
                Text(app.shortcutRegistrationError).font(.system(size: 11)).foregroundStyle(.orange)
            }
        }
        .onDisappear { app.cancelShortcutCapture() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in app.cancelShortcutCapture() }
    }
}
