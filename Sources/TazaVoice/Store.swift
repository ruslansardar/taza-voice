import Foundation
import AppKit
import ServiceManagement

/// Настройки, словарь, история диктовок и список встреч
@MainActor
final class Store: ObservableObject {
    static let shared = Store()

    struct Dictation: Codable, Identifiable { var id = UUID(); var date: Date; var text: String }

    enum HotKey: String, CaseIterable { case fn, rightOption
        var title: String { self == .fn ? "fn 🌐" : "правый ⌥" }
    }

    @Published var history: [Dictation] = []
    @Published var meetings: [URL] = []
    @Published var hotKey: HotKey { didSet { UserDefaults.standard.set(hotKey.rawValue, forKey: "hotKey") } }
    @Published var autoCalls: Bool { didSet { UserDefaults.standard.set(autoCalls, forKey: "autoCalls") } }
    /// «Причесать» диктовку через Claude (по умолчанию включено)
    @Published var polish: Bool { didSet { UserDefaults.standard.set(polish, forKey: "polish") } }
    /// Раскладывать звонки по папкам (Работа, Друзья, Семья…) через Claude
    @Published var sortCalls: Bool { didSet { UserDefaults.standard.set(sortCalls, forKey: "sortCalls") } }
    /// Запускать при входе в систему (Настройки → Основные → Объекты входа)
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet {
            guard launchAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do { launchAtLogin ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() }
            catch { Log.write("автозапуск: \(error)") }
        }
    }

    let myName = "Я"
    let support = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/TazaVoice")
    let meetingsDir = URL(fileURLWithPath: NSHomeDirectory() + "/Documents/Taza Voice/Встречи")
    var dictionaryURL: URL { support.appendingPathComponent("dictionary.txt") }
    var replacementsURL: URL { support.appendingPathComponent("replacements.txt") }
    var foldersURL: URL { support.appendingPathComponent("folders.txt") }

    static let defaultFolders = """
    # Папки для звонков. Одна строка: Название: о чём такие разговоры.
    # Чем точнее подсказка, тем реже ошибки: допиши имена людей, компании, темы.
    # Последняя папка идёт для всего, что не подошло.
    Работа: клиенты, заказы, проекты, сроки, деньги за работу, коллеги, партнёры
    Друзья: друзья и знакомые, встречи, отдых, просто поболтать
    Семья: родные, родители, дети, дом, быт, здоровье близких
    Другое: всё остальное

    """

    /// Папки из folders.txt: название и подсказка, о чём там разговоры
    var callFolders: [(name: String, hint: String)] {
        let text = (try? String(contentsOf: foldersURL, encoding: .utf8)) ?? Store.defaultFolders
        return text.split(separator: "\n").compactMap { line in
            let l = line.trimmingCharacters(in: .whitespaces)
            guard !l.isEmpty, !l.hasPrefix("#") else { return nil }
            let parts = l.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            let name = parts[0].replacingOccurrences(of: "/", with: "-")
            guard !name.isEmpty, name != "." , name != ".." else { return nil }
            return (name, parts.count > 1 ? parts[1] : "")
        }
    }

    func openFolders() { NSWorkspace.shared.open(foldersURL) }
    private var historyURL: URL { support.appendingPathComponent("history.json") }

    static let defaultWords = """
    # Словарь Taza Voice: имена, бренды и слова, которые надо писать точно.
    # Одно слово или фраза на строку. Строки с # не читаются.
    Taza Voice
    Figma
    Illustrator
    Photoshop
    Premiere Pro
    Tilda
    Claude
    ChatGPT
    Gemini
    YouTube
    Instagram
    Reels
    Zoom
    WhatsApp
    Telegram
    """

    init() {
        hotKey = HotKey(rawValue: UserDefaults.standard.string(forKey: "hotKey") ?? "") ?? .fn
        autoCalls = UserDefaults.standard.object(forKey: "autoCalls") as? Bool ?? true
        polish = UserDefaults.standard.object(forKey: "polish") as? Bool ?? true
        sortCalls = UserDefaults.standard.object(forKey: "sortCalls") as? Bool ?? true
        let fm = FileManager.default
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        try? fm.createDirectory(at: meetingsDir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: dictionaryURL.path) {
            try? Store.defaultWords.write(to: dictionaryURL, atomically: true, encoding: .utf8)
        }
        if !fm.fileExists(atPath: foldersURL.path) {
            try? Store.defaultFolders.write(to: foldersURL, atomically: true, encoding: .utf8)
        }
        if !fm.fileExists(atPath: replacementsURL.path) {
            try? "# Замены: как распозналось = как надо. Пополняется само, когда ты исправляешь диктовку.\nАквавойс = Aqua Voice\nАква Войс = Aqua Voice\n"
                .write(to: replacementsURL, atomically: true, encoding: .utf8)
        }
        addWords(["Aqua Voice", "Visual Studio Code", "VS Code"])
        // автозапуск включаем сами один раз, дальше как решит пользователь
        if !UserDefaults.standard.bool(forKey: "loginAsked") {
            UserDefaults.standard.set(true, forKey: "loginAsked")
            try? SMAppService.mainApp.register()
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
        if let d = try? Data(contentsOf: historyURL), let h = try? JSONDecoder().decode([Dictation].self, from: d) { history = h }
        reloadMeetings()
    }

    /// Подсказка для распознавания: слова из словаря + короткая фраза с пунктуацией (Whisper подхватывает стиль)
    var prompt: String {
        return words.joined(separator: ", ") + ". Привет, открой Figma, пожалуйста."
    }

    /// Слова из словаря
    var words: [String] {
        ((try? String(contentsOf: dictionaryURL, encoding: .utf8)) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    func addWords(_ new: [String]) {
        let have = Set(words.map { $0.lowercased() })
        let add = new.filter { !$0.isEmpty && !have.contains($0.lowercased()) }
        guard !add.isEmpty else { return }
        var text = (try? String(contentsOf: dictionaryURL, encoding: .utf8)) ?? ""
        if !text.hasSuffix("\n") { text += "\n" }
        text += add.joined(separator: "\n") + "\n"
        try? text.write(to: dictionaryURL, atomically: true, encoding: .utf8)
    }

    var replacements: [(String, String)] {
        ((try? String(contentsOf: replacementsURL, encoding: .utf8)) ?? "")
            .split(separator: "\n").compactMap { line in
                let l = line.trimmingCharacters(in: .whitespaces)
                guard !l.hasPrefix("#"), let r = l.range(of: " = ") else { return nil }
                let a = String(l[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                let b = String(l[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                return a.isEmpty ? nil : (a, b)
            }
    }

    /// Применить замены к распознанному тексту (без учёта регистра, только целые слова)
    func applyReplacements(_ text: String) -> String {
        var t = text
        for (a, b) in replacements.sorted(by: { $0.0.count > $1.0.count }) {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: a) + "(?![\\p{L}\\p{N}])"
            if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: NSRegularExpression.escapedTemplate(for: b))
            }
        }
        return t
    }

    /// Обучение: сравниваем то, что распознал, с тем, как ты исправил.
    /// Отличающиеся слова запоминаются как замены, новые имена и латиница уходят в словарь.
    @discardableResult
    func learn(original: String, corrected: String, id: UUID) -> [String] {
        if let i = history.firstIndex(where: { $0.id == id }) { history[i].text = corrected; save() }
        func tokens(_ s: String) -> [String] {
            s.components(separatedBy: CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: "-")).inverted)
                .filter { !$0.isEmpty }
        }
        let a = tokens(original), b = tokens(corrected)
        let diff = b.difference(from: a)
        var removed: [(Int, String)] = [], inserted: [(Int, String)] = []
        for c in diff {
            switch c {
            case .remove(let o, let e, _): removed.append((o, e))
            case .insert(let o, let e, _): inserted.append((o, e))
            }
        }
        removed.sort { $0.0 < $1.0 }; inserted.sort { $0.0 < $1.0 }
        var learned: [String] = []
        var pairs: [(String, String)] = []
        // группируем подряд идущие слова: «Аква Войс» → «Aqua Voice»
        func groups(_ xs: [(Int, String)]) -> [[String]] {
            var out: [[String]] = []; var last = -10
            for (i, w) in xs { if i == last + 1, !out.isEmpty { out[out.count - 1].append(w) } else { out.append([w]) }; last = i }
            return out
        }
        let gr = groups(removed), gi = groups(inserted)
        if gr.count == gi.count {
            for (r, n) in zip(gr, gi) { pairs.append((r.joined(separator: " "), n.joined(separator: " "))) }
        }
        if !pairs.isEmpty {
            var text = (try? String(contentsOf: replacementsURL, encoding: .utf8)) ?? ""
            if !text.hasSuffix("\n") { text += "\n" }
            let have = Set(replacements.map { $0.0.lowercased() })
            for (x, y) in pairs where !have.contains(x.lowercased()) && x.lowercased() != y.lowercased() {
                text += "\(x) = \(y)\n"; learned.append("\(x) → \(y)")
            }
            try? text.write(to: replacementsURL, atomically: true, encoding: .utf8)
        }
        // новые слова с большой буквы или латиницей помогают распознаванию в следующий раз
        let fresh = gi.map { $0.joined(separator: " ") }.filter { w in
            guard let f = w.first else { return false }
            return f.isUppercase || w.range(of: "[A-Za-z]", options: .regularExpression) != nil
        }
        addWords(fresh)
        return learned
    }

    private func save() { if let d = try? JSONEncoder().encode(history) { try? d.write(to: historyURL) } }

    func add(_ text: String) {
        history.insert(Dictation(date: Date(), text: text), at: 0)
        if history.count > 200 { history.removeLast(history.count - 200) }
        save()
    }

    func reloadMeetings() {
        // звонки лежат и в самой папке, и в подпапках (Работа, Друзья, Семья…)
        let e = FileManager.default.enumerator(at: meetingsDir, includingPropertiesForKeys: [.contentModificationDateKey],
                                               options: [.skipsHiddenFiles])
        let files = (e?.allObjects as? [URL]) ?? []
        meetings = files.filter { $0.pathExtension == "md" }
            .sorted { ($0.modDate ?? .distantPast) > ($1.modDate ?? .distantPast) }
    }

    func openDictionary() { NSWorkspace.shared.open(dictionaryURL) }
}

extension URL {
    var modDate: Date? { (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
}
