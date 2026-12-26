import SwiftUI
import AVFoundation
import ServiceManagement

struct SettingsView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var settings: AppSettings
    @State private var key = ""
    @State private var keyMessage = ""
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var launchError = ""
    var body: some View {
        SectionHeading(eyebrow: L("Всё под вашим контролем"), title: L("Пусть будет удобно"), subtitle: L("Несколько настроек — и Шёпот работает так, как нужно вам."))
        HStack {
            Label(L("Язык интерфейса"), systemImage: "character.bubble")
            Spacer()
            Picker(L("Язык интерфейса"), selection: $settings.interfaceLanguage) {
                ForEach(InterfaceLanguage.allCases, id: \.self) { language in
                    Text(language.name).tag(language)
                }
            }.labelsHidden().frame(width: 210).accessibilityLabel(L("Язык интерфейса"))
        }.padding(18).background(.white, in: RoundedRectangle(cornerRadius: 15))
        card("01", L("Доступ к macOS"), L("Нужен для записи и вставки текста в другие приложения.")) {
            permissionRow(settings.language.usesAppleSpeech ? L("Микрофон и распознавание речи") : L("Микрофон"),
                          detail: L("Аудио не сохраняется в файлы."), granted: app.recordingAccessGranted, action: {
                app.requestPermissions()
            })
            Divider()
            permissionRow(AppControlAccess.settingsName, detail: app.controlAccess.description, granted: app.controlAccess == .keyboard, action: { AppControlAccess.request() })
            if app.controlAccess != .keyboard {
                if #available(macOS 27.3, *) {
                    Text(L("В разделе «%@» нажмите +, выберите «Шёпот» и разрешите нужные приложения. Если доступ уже указан, но не работает, удалите из списка только «Шёпот» и добавьте текущую копию заново.", AppControlAccess.settingsName))
                        .font(.system(size: 11)).foregroundStyle(Palette.muted).lineSpacing(3)
                }
                Text(L("При ограниченном доступе вставка работает в полях, которые разрешают замену выделения. В остальных нажмите «Копировать» на панели и вставьте текст через ⌘V."))
                    .font(.system(size: 11)).foregroundStyle(Palette.muted).lineSpacing(3)
            }
            HStack {
                Text(L("Статус обновляется автоматически после выдачи доступа.")).font(.system(size: 10)).foregroundStyle(Palette.muted)
                Spacer()
                Button(L("Проверить доступ")) { app.refreshPermissions() }.buttonStyle(QuietButton())
            }
            HStack {
                Text(L("Разрешение нужно для этой копии Шёпота.")).font(.system(size: 10)).foregroundStyle(Palette.muted)
                Spacer()
                Button(L("Показать приложение")) {
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }.buttonStyle(QuietButton())
            }
            if !app.message.isEmpty && app.phase != .recording { Text(app.message).font(.system(size: 11)).foregroundStyle(Palette.muted).textSelection(.enabled) }
            if !app.lastTimingSummary.isEmpty {
                Text(app.lastTimingSummary).font(.system(size: 11, design: .monospaced)).foregroundStyle(Palette.muted)
            }
            HStack(spacing: 15) {
                Button(L("Настройки микрофона ↗")) { openPrivacy("Microphone") }.buttonStyle(.plain)
                if settings.language.usesAppleSpeech {
                    Button(L("Распознавание речи ↗")) { openPrivacy("SpeechRecognition") }.buttonStyle(.plain)
                }
            }.font(.system(size: 10)).foregroundStyle(Palette.accent)
        }
        card("02", L("Диктовка"), settings.activationShortcut.displayInstructions) {
            ShortcutSettingsView(app: app, settings: settings)
            Divider()
            MicrophonePicker(selection: $settings.microphoneID)
                .disabled(app.isBusy)
            Divider()
            HStack {
                Label(L("Язык речи"), systemImage: "globe")
                Spacer()
                SpeechLanguageMenu(app: app, settings: settings, recorder: app.recorder)
            }
            Text(L("Нажмите на язык на панели записи, чтобы сменить его со следующей фразы. Выбор сохранится.")).font(.system(size: 11)).foregroundStyle(Palette.muted)
            if settings.language.usesAppleSpeech {
                Toggle(L("Apple Speech только на устройстве"), isOn: $settings.offlineOnly).toggleStyle(.switch).controlSize(.small).disabled(app.isBusy)
                Text(L("Если локальная модель недоступна или прервала работу, Apple Speech может отправить аудио в Apple. Включите этот режим, чтобы запретить передачу.")).font(.system(size: 11)).foregroundStyle(Palette.muted).lineSpacing(3)
            } else {
                Label(L("GigaAM v4 · На устройстве"), systemImage: "waveform").font(.system(size: 12, weight: .medium))
                Text(L("Модель распознаёт русский и английский без переключения языка. Аудио остаётся на Mac. Для полностью автономной работы отключите перефразирование.")).font(.system(size: 11)).foregroundStyle(Palette.muted).lineSpacing(3)
            }
            Divider()
            Label(L("Текст вводится прямо в выбранное поле"), systemImage: "text.cursor").font(.system(size: 12, weight: .medium))
            Text(L("Автоматический ввод сохраняет буфер обмена. При ошибке можно повторить вставку или нажать «Копировать».")).font(.system(size: 10)).foregroundStyle(Palette.muted)
            HStack {
                Button(app.inputTestRunning ? L("Проверяем…") : L("Проверить ввод")) { app.testInput() }
                    .buttonStyle(QuietButton()).disabled(app.inputTestRunning || app.isBusy)
                Text(L("Через 5 секунд введёт короткий пример в выбранное поле.")).font(.system(size: 10)).foregroundStyle(Palette.muted)
            }
            if !app.inputTestStatus.isEmpty { Text(app.inputTestStatus).font(.system(size: 11)).foregroundStyle(Palette.accent).textSelection(.enabled) }
            Divider()
            Text(L("Говорите до нажатия клавиши активации — общего лимита по времени нет. Новые фразы добавляются к предыдущим. Распознавание автоматически продолжается частями. Esc — отменить.")).font(.system(size: 10)).foregroundStyle(Palette.muted)
        }
        card("03", L("Перефразирование"), L("Превращает устную речь в ясный, связный текст и сохраняет ваш смысл.")) {
            Toggle(L("Перефразировать и исправлять текст"), isOn: $settings.useAI).toggleStyle(.switch).controlSize(.small)
            Picker(L("Обработчик"), selection: $settings.editorBackend) {
                ForEach(EditorBackend.allCases) { backend in Text(backend.title).tag(backend) }
            }.pickerStyle(.segmented)
            if settings.editorBackend == .codexLuna {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Codex · GPT-6 Luna").font(.system(size: 13, weight: .semibold))
                        Text(app.codexStatus).font(.system(size: 11)).foregroundStyle(Palette.accent)
                    }
                    Spacer()
                    Button(app.codexChecking ? L("Проверяем…") : L("Проверить Codex")) { app.checkCodex() }.buttonStyle(QuietButton()).disabled(app.codexChecking)
                }
                TextField(L("Путь к установленному codex"), text: $settings.codexPath).textFieldStyle(.roundedBorder).accessibilityLabel(L("Путь к Codex CLI"))
                Text(L("Используется установленный Codex CLI и ваш вход в Codex. Отдельный API-ключ не нужен. Когда включена редактура, Шёпот готовит соединение с Luna во время записи. Текст и словарь отправляются после остановки. Действуют лимиты Codex.")).font(.system(size: 11)).foregroundStyle(Palette.muted).lineSpacing(3)
            } else {
            HStack(spacing: 9) {
                SecureField(settings.hasAPIKey ? L("Новый API-ключ (текущий сохранён)") : L("API-ключ OpenAI"), text: $key).textFieldStyle(.roundedBorder).accessibilityLabel(L("API-ключ OpenAI"))
                    .onAppear { settings.refreshAPIKeyStatus() }
                Button(L("Сохранить")) {
                    do { try settings.saveAPIKey(key); key = ""; keyMessage = L("Ключ сохранён в Связке ключей.") }
                    catch { keyMessage = error.localizedDescription }
                }.buttonStyle(QuietButton()).disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if settings.hasAPIKey {
                    Button { do { try settings.saveAPIKey(""); settings.useAI = false; keyMessage = L("Ключ удалён.") } catch { keyMessage = error.localizedDescription } } label: { Image(systemName: "trash") }.buttonStyle(QuietButton()).help(L("Удалить ключ"))
                }
            }
            if !keyMessage.isEmpty { Text(keyMessage).font(.system(size: 11)).foregroundStyle(Palette.accent) }
            HStack {
                Text(L("Модель")).foregroundStyle(Palette.muted)
                TextField(AIEditor.defaultModel, text: $settings.model).textFieldStyle(.roundedBorder).frame(width: 210)
                Spacer()
                Link(L("Получить ключ ↗"), destination: URL(string: "https://platform.openai.com/api-keys")!).font(.system(size: 11))
            }
            Text(L("API оплачивается отдельно. Ключ хранится в Связке ключей macOS.")).font(.system(size: 11)).foregroundStyle(Palette.muted).lineSpacing(3)
            }
            Text(L("На редактуру отправляется распознанный текст и словарь. Ожидание AI — до %@ секунд. Если AI недоступен, вводится текст с базовой пунктуацией. Чтобы вставить без ожидания AI, сразу после остановки записи нажмите %@ ещё раз. Буфер обмена не используется.", String(Int(settings.editorBackend.timeout)), settings.activationShortcut.displayStop)).font(.system(size: 11)).foregroundStyle(Palette.muted).lineSpacing(3)
            Text(L("Без AI: базовая пунктуация, команды «новый абзац», «новая строка» и ваш словарь. Переформулирование и исправление грамматики доступны с AI.")).font(.system(size: 10)).foregroundStyle(Palette.muted).lineSpacing(3)
        }.onAppear { app.checkCodex() }
        card("04", L("Повседневные мелочи"), L("Шёпот остаётся в строке меню, когда вы закрываете окно.")) {
            Toggle(L("Сохранять историю на этом Mac"), isOn: $settings.saveHistory).toggleStyle(.switch).controlSize(.small)
            Divider()
            Toggle(L("Открывать при входе в систему"), isOn: $launchAtLogin).toggleStyle(.switch).controlSize(.small)
                .onChange(of: launchAtLogin) { _, value in
                    do {
                        if value { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                        launchError = SMAppService.mainApp.status == .requiresApproval ? L("Подтвердите автозапуск в Системных настройках → Основные → Объекты входа.") : ""
                    } catch { launchError = error.localizedDescription; launchAtLogin = SMAppService.mainApp.status == .enabled }
                }
            if !launchError.isEmpty { Text(launchError).font(.system(size: 11)).foregroundStyle(Palette.muted) }
        }
        HStack { BrandMark(size: 26); Text("Шёпот \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3.4")").font(.system(size: 11, weight: .medium)); Spacer(); Text(L("Меньше клавиш. Больше вас.")).font(.system(size: 11)).foregroundStyle(Palette.muted) }
    }
    private func card<Content: View>(_ number: String, _ title: String, _ subtitle: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .top, spacing: 12) {
                Text(number).font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundStyle(Palette.accent).padding(8).background(Palette.lavender, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 5) { Text(title).font(.system(size: 16, weight: .semibold)); Text(subtitle).font(.system(size: 11)).foregroundStyle(Palette.muted).lineSpacing(3) }
            }
            Divider()
            content()
        }.padding(21).background(.white, in: RoundedRectangle(cornerRadius: 15)).overlay(RoundedRectangle(cornerRadius: 15).stroke(Palette.line))
    }
    private func permissionRow(_ title: String, detail: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(granted ? Palette.green : Palette.muted).font(.system(size: 18))
            VStack(alignment: .leading, spacing: 4) { Text(title).font(.system(size: 12, weight: .medium)); Text(detail).font(.system(size: 10)).foregroundStyle(Palette.muted) }
            Spacer()
            if granted { Tag(text: L("Разрешено")) }
            else { Button(L("Разрешить"), action: action).buttonStyle(QuietButton()) }
        }
    }
    private func openPrivacy(_ anchor: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(anchor)")!)
    }
}

private struct MicrophonePicker: View {
    @Binding var selection: String
    @State private var list: MicrophoneList?
    @State private var refreshID = 0

    var body: some View {
        let missing = !selection.isEmpty && list?.inputs.contains { $0.id == selection } != true
        let systemName = try? list?.selected("").name
        HStack {
            Label(L("Микрофон"), systemImage: "mic")
            Spacer()
            Picker(L("Микрофон"), selection: $selection) {
                Text(systemName.map { L("Системный · %@", $0) } ?? L("Системный")).tag("")
                if missing { Text(list == nil ? L("Поиск…") : L("Выбранный недоступен")).tag(selection) }
                ForEach(list?.inputs ?? []) { device in
                    Text(device.name).tag(device.id)
                }
            }.labelsHidden().frame(maxWidth: 340).accessibilityLabel(L("Микрофон"))
        }
        .task(id: refreshID) {
            let devices = await Task.detached(priority: .userInitiated) { MicrophoneList.discover() }.value
            if !Task.isCancelled { list = devices }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)) { _ in refreshID += 1 }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)) { _ in refreshID += 1 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshID += 1 }
        if let list, case let .failure(error) = Result(catching: { try list.selected(selection) }) {
            Text(error.localizedDescription).font(.system(size: 11)).foregroundStyle(Palette.muted)
        }
    }
}
