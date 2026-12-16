import Foundation

/// Локальный движок распознавания (Resources/server.py на Python с моделью Whisper turbo).
/// Приложение запускает его один раз, дальше общается по http://127.0.0.1:47321.
@MainActor
final class Engine: ObservableObject {
    static let shared = Engine()
    static let port = 47321
    /// Окружение Python с MLX создаёт setup.sh в ~/.tazavoice/venv
    static let python = NSHomeDirectory() + "/.tazavoice/venv/bin/python"

    enum Status: Equatable { case starting, ready(String), failed(String) }
    @Published var status: Status = .starting
    /// В движке загружена своя языковая модель (Qwen): «причесать» и папки работают без интернета
    @Published var hasLLM = false

    private var process: Process?
    private var poll: Timer?

    var isReady: Bool { if case .ready = status { return true }; return false }

    func start() {
        Task {
            if await health() != nil { return }  // уже работает (например, остался от прошлого запуска)
            launch()
        }
        poll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in
                let e = Engine.shared
                if let dev = await e.health() { e.status = .ready(dev.uppercased()) }
                else if e.isReady { e.status = .starting; e.launch() }
            }
        }
    }

    private func launch() {
        guard process?.isRunning != true else { return }
        guard FileManager.default.fileExists(atPath: Engine.python) else {
            status = .failed("Нет ~/.tazavoice: запусти setup.sh"); return
        }
        guard let script = Bundle.main.url(forResource: "server", withExtension: "py")?.path else {
            status = .failed("Нет server.py в программе"); return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Engine.python)
        p.arguments = [script, "--port", "\(Engine.port)"]
        let logURL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/TazaVoice-engine.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: logURL) { p.standardOutput = h; p.standardError = h }
        do { try p.run(); process = p; status = .starting }
        catch { status = .failed("Движок не запустился") }
    }

    func stop() { process?.terminate() }

    private func health() async -> String? {
        guard let url = URL(string: "http://127.0.0.1:\(Engine.port)/health") else { return nil }
        var req = URLRequest(url: url); req.timeoutInterval = 1.5
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              j["ok"] as? Bool == true else { return nil }
        let llm = j["llm"] as? Bool ?? false
        if hasLLM != llm { hasLLM = llm }
        return j["device"] as? String ?? "?"
    }

    func post(_ path: String, _ body: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(Engine.port)\(path)")!)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, _) = try await URLSession.shared.data(for: req)
        let j = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        if let err = j["error"] as? String { throw NSError(domain: "engine", code: 1, userInfo: [NSLocalizedDescriptionKey: err]) }
        return j
    }

    /// Задание своей модели на Маке. nil, если модели нет или она не ответила.
    func llm(system: String, user: String, maxTokens: Int = 400, timeout: TimeInterval = 15) async -> String? {
        guard hasLLM else { return nil }
        let j = try? await post("/llm", ["system": system, "user": user, "max_tokens": maxTokens], timeout: timeout)
        guard let t = j?["text"] as? String, !t.isEmpty else { return nil }
        return t
    }

    func dictate(wav: URL) async throws -> String {
        let j = try await post("/dictate", ["wav": wav.path, "prompt": Store.shared.prompt, "language": "ru"], timeout: 60)
        return j["text"] as? String ?? ""
    }

    func meeting(mic: URL?, sys: URL?, out: URL, title: String) async throws -> URL {
        var body: [String: Any] = ["out": out.path, "title": title, "me": Store.shared.myName,
                                   "them": "Собеседник", "prompt": Store.shared.prompt, "language": "ru"]
        if let mic { body["mic"] = mic.path }
        if let sys { body["sys"] = sys.path }
        _ = try await post("/meeting", body, timeout: 3600)
        return out
    }
}
