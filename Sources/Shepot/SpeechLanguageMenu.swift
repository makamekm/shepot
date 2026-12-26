import SwiftUI

struct SpeechLanguageMenu: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    @ObservedObject var recorder: SpeechRecorder

    var body: some View {
        Menu {
            Picker(L("Язык речи"), selection: Binding(get: { settings.language }, set: app.selectLanguage)) {
                ForEach(SpeechLanguage.allCases, id: \.self) { language in
                    Text(language.title + (language.usesAppleSpeech ? " · Apple Speech" : " · GigaAM v4")).tag(language)
                }
            }.pickerStyle(.inline)
            Divider()
            Text(settings.offlineOnly ? L("Apple Speech только на устройстве") : L("Apple Speech может передавать звук в Apple"))
        } label: {
            Label(settings.language.title, systemImage: "globe")
                .font(.system(size: 12, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.white.opacity(0.85), in: Capsule())
        .overlay(Capsule().stroke(Palette.line))
        .disabled(recorder.switching || (app.isBusy && app.phase != .recording))
        .accessibilityLabel(L("Язык речи"))
        .accessibilityValue(settings.language.title)
        .help(L("Выбрать язык диктовки"))
    }
}
