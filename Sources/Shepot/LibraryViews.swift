import SwiftUI
import WhisperCore

struct CopyTextButton: View {
    let text: String
    @State private var copied: Bool?
    var body: some View {
        Button {
            copied = TextInserter.copy(text)
        } label: {
            Label(copied == true ? L("Скопировано") : copied == false ? L("Повторить") : L("Копировать"),
                  systemImage: copied == true ? "checkmark" : copied == false ? "exclamationmark.triangle" : "doc.on.doc")
        }
        .help(copied == false ? L("Не удалось записать текст в буфер обмена") : L("Скопировать для вставки через ⌘V"))
        .onChange(of: text) { _, _ in copied = nil }
        .task(id: copied) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = nil
        }
    }
}

struct HistoryRow: View {
    var entry: Dictation
    var onDelete: () -> Void
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: entry.style.symbol).foregroundStyle(Palette.accent)
                Text(L(entry.style.title)).font(.system(size: 11, weight: .medium))
                Text("· \(entry.app)").font(.system(size: 11)).foregroundStyle(Palette.muted)
                if entry.usedAI { Text("AI").font(.system(size: 9, weight: .bold)).foregroundStyle(Palette.accent).padding(.horizontal, 5).padding(.vertical, 2).background(Palette.lavender, in: Capsule()) }
                Spacer()
                Text(entry.date, format: .dateTime.day().month(.abbreviated).hour().minute()).font(.system(size: 10)).foregroundStyle(Palette.muted)
            }
            Text(entry.text).font(.system(size: 13)).lineSpacing(5).textSelection(.enabled).lineLimit(expanded ? nil : 3).frame(maxWidth: .infinity, alignment: .leading)
            if expanded {
                Divider()
                Text(L("КАК БЫЛО СКАЗАНО")).font(.system(size: 9, weight: .semibold)).tracking(1).foregroundStyle(Palette.muted)
                Text(entry.original).font(.system(size: 12)).foregroundStyle(Palette.muted).textSelection(.enabled)
            }
            HStack(spacing: 14) {
                Text(L("%@ слов · %@ сек", String(entry.words), String(Int(entry.duration)))).font(.system(size: 10)).foregroundStyle(Palette.muted)
                Spacer()
                Button(expanded ? L("Свернуть") : L("Оригинал")) { expanded.toggle() }.buttonStyle(.plain).foregroundStyle(Palette.muted)
                CopyTextButton(text: entry.text).buttonStyle(.plain)
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }.buttonStyle(.plain).foregroundStyle(Palette.muted).help(L("Удалить диктовку"))
            }.font(.system(size: 10))
        }.padding(18).background(.white, in: RoundedRectangle(cornerRadius: 13)).overlay(RoundedRectangle(cornerRadius: 13).stroke(Palette.line))
    }
}

struct HistoryView: View {
    @ObservedObject var history: HistoryStore
    @State private var query = ""
    @State private var confirmClear = false
    @State private var exportError: String?
    private var filtered: [Dictation] { history.entries.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) || $0.original.localizedCaseInsensitiveContains(query) } }
    var body: some View {
        SectionHeading(eyebrow: L("Ни одна мысль не потеряется"), title: L("Ваша история"), subtitle: L("Последние 200 диктовок. Готовый текст и то, как вы это сказали."))
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Palette.muted)
            TextField(L("Найти мысль…"), text: $query).textFieldStyle(.plain).accessibilityLabel(L("Поиск в истории"))
            Spacer()
            Button(L("Экспорт")) { export() }.buttonStyle(QuietButton()).disabled(history.entries.isEmpty)
            Button { confirmClear = true } label: { Image(systemName: "trash") }.buttonStyle(QuietButton()).disabled(history.entries.isEmpty).help(L("Очистить всю историю"))
        }.padding(12).background(.white, in: RoundedRectangle(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.line))
        if let error = history.storageError ?? exportError { Text(error).foregroundStyle(.red).font(.system(size: 12)) }
        if filtered.isEmpty {
            VStack(spacing: 14) {
                Image(systemName: query.isEmpty ? "clock" : "magnifyingglass").font(.system(size: 34, weight: .light)).foregroundStyle(Palette.accent)
                Text(query.isEmpty ? L("Пока тихо") : L("Ничего не нашлось")).font(.system(size: 20, weight: .medium))
                Text(query.isEmpty ? L("Первая диктовка появится здесь.") : L("Попробуйте поискать другими словами.")).foregroundStyle(Palette.muted)
            }.frame(maxWidth: .infinity).padding(.vertical, 80)
        } else {
            LazyVStack(spacing: 12) { ForEach(filtered) { entry in HistoryRow(entry: entry, onDelete: { history.remove(entry.id) }) } }
        }
        Text(L("История хранится только на этом Mac. Сохранение можно отключить в настройках.")).font(.system(size: 11)).foregroundStyle(Palette.muted)
            .alert(L("Удалить всю историю?"), isPresented: $confirmClear) {
                Button(L("Отмена"), role: .cancel) {}
                Button(L("Удалить"), role: .destructive) { history.clear() }
            } message: { Text(L("Сохранённые диктовки будут удалены с этого Mac.")) }
    }
    private func export() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = L("Шёпот — история.txt")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = history.entries.map {
            let date = $0.date.formatted(.dateTime.locale(InterfaceLocale.shared.language.locale))
            return "\(date) · \(L($0.style.title))\n\($0.text)\n\n\(L("Оригинал")): \($0.original)"
        }.joined(separator: "\n\n────────────\n\n")
        do { try text.write(to: url, atomically: true, encoding: .utf8) }
        catch { exportError = L("Не удалось экспортировать: %@", error.localizedDescription) }
    }
}

struct DictionaryView: View {
    @ObservedObject var settings: AppSettings
    @State private var spoken = ""
    @State private var written = ""
    var body: some View {
        SectionHeading(eyebrow: L("Чтобы понимать с полуслова"), title: L("Мой словарь"), subtitle: L("Имена, названия и термины — именно так, как пишете вы."))
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 9) { Image(systemName: "lightbulb").foregroundStyle(Palette.accent); Text(L("Например: «фигма» → «Figma» или «люиза» → «Луиза».")).font(.system(size: 12)) }
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 7) { Text(L("Как звучит")).font(.system(size: 11)).foregroundStyle(Palette.muted); TextField(L("фигма"), text: $spoken).textFieldStyle(.roundedBorder).accessibilityLabel(L("Как звучит")) }
                Image(systemName: "arrow.right").padding(.bottom, 6).foregroundStyle(Palette.muted)
                VStack(alignment: .leading, spacing: 7) { Text(L("Как писать")).font(.system(size: 11)).foregroundStyle(Palette.muted); TextField("Figma", text: $written).textFieldStyle(.roundedBorder).accessibilityLabel(L("Как писать")) }
                Button(L("Добавить")) { add() }.buttonStyle(PrimaryButton(compact: true)).disabled(spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || written.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).background(Palette.lavender.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
        if settings.dictionary.isEmpty {
            VStack(spacing: 13) {
                Image(systemName: "character.book.closed").font(.system(size: 34, weight: .light)).foregroundStyle(Palette.accent)
                Text(L("Слова, которые важны вам")).font(.system(size: 19, weight: .medium))
                Text(L("Добавьте первое слово — Шёпот запомнит написание.")).foregroundStyle(Palette.muted)
            }.frame(maxWidth: .infinity).padding(.vertical, 65)
        } else {
            VStack(spacing: 0) {
                ForEach(settings.dictionary) { entry in
                    HStack(spacing: 16) {
                        Text(entry.spoken).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.right").foregroundStyle(Palette.muted)
                        Text(entry.written).fontWeight(.medium).frame(maxWidth: .infinity, alignment: .leading)
                        Button { settings.dictionary.removeAll { $0.id == entry.id } } label: { Image(systemName: "xmark").foregroundStyle(Palette.muted) }.buttonStyle(.plain).help(L("Удалить %@", entry.spoken))
                    }.padding(17)
                    if entry.id != settings.dictionary.last?.id { Divider().padding(.horizontal, 17) }
                }
            }.background(.white, in: RoundedRectangle(cornerRadius: 13)).overlay(RoundedRectangle(cornerRadius: 13).stroke(Palette.line))
        }
    }
    private func add() {
        let key = spoken.trimmingCharacters(in: .whitespacesAndNewlines), value = written.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = settings.dictionary.firstIndex(where: { $0.spoken.caseInsensitiveCompare(key) == .orderedSame }) {
            settings.dictionary[index].written = value
        } else { settings.dictionary.append(DictionaryEntry(spoken: key, written: value)) }
        spoken = ""; written = ""
    }
}
