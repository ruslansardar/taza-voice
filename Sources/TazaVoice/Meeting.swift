import Foundation
import AppKit
import AVFoundation
import CoreAudio
import ScreenCaptureKit
import UserNotifications

/// Звонки: замечает, что WhatsApp / Telegram / Zoom… взяли микрофон, и сам пишет две дорожки:
/// микрофон (это ты) и звук компьютера (это собеседник, даже если он у тебя в наушниках).
@MainActor
final class Meeting: ObservableObject {
    static let shared = Meeting()

    enum State: Equatable { case idle, recording(app: String, since: Date, auto: Bool), processing(String) }
    @Published var state: State = .idle { didSet { HUD.shared.update() } }
    /// Сообщение на плашке после звонка
    enum Notice: Equatable { case saved(String), short, failed(String) }
    @Published var notice: Notice? { didSet { HUD.shared.update() } }
    /// Громкость звонка для волн на плашке: громче из двух, ты или собеседник
    @Published var level: Float = 0
    private var meterTimer: Timer?
    /// Громкость микрофона в системе до звонка: WhatsApp во время звонка её убавляет и не возвращает
    private var inputVolumeBefore: Float32?
    @Published var summarizing: Set<URL> = []
    @Published var lastError: String?

    /// Точно ли это звонок. Голосовое сообщение в WhatsApp / Telegram тоже берёт микрофон,
    /// но звук программа при этом не играет. Звонок считаем звонком, когда программа держит
    /// микрофон и одновременно играет звук (гудки или голос собеседника) хотя бы 4 с.
    /// До этого запись идёт тихо, без плашки; не подтвердилось — ничего не сохраняем.
    @Published var confirmed = true { didSet { HUD.shared.update() } }
    private var callBundle: String?
    private var outTicks = 0
    private var lastOut = ""

    private var watchTimer: Timer?
    private var silentSince: Date?
    private var mic: AVAudioRecorder?
    private var stream: SCStream?
    private var writer: SystemAudioWriter?
    private var dir: URL?

    /// Программы для звонков: начало bundle id → как называть
    static let callApps: [(String, String)] = [
        ("net.whatsapp", "WhatsApp"), ("desktop.WhatsApp", "WhatsApp"),
        ("ru.keepcoder.Telegram", "Telegram"), ("org.telegram", "Telegram"),
        ("us.zoom", "Zoom"), ("com.apple.FaceTime", "FaceTime"), ("com.apple.avconferenced", "FaceTime"),
        ("com.microsoft.teams", "Teams"), ("com.hnc.Discord", "Discord"), ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.skype", "Skype"),
    ]

    /// Браузеры: кто держит микрофон (начало bundle id) → где искать окна → как называть
    static let browsers: [(mic: String, app: String, name: String)] = [
        ("ai.perplexity.comet", "ai.perplexity.comet", "Comet"), ("com.google.Chrome", "com.google.Chrome", "Chrome"),
        ("com.apple.WebKit", "com.apple.Safari", "Safari"), ("com.apple.Safari", "com.apple.Safari", "Safari"),
        ("company.thebrowser", "company.thebrowser", "Arc"), ("com.brave.Browser", "com.brave.Browser", "Brave"),
        ("com.microsoft.edgemac", "com.microsoft.edgemac", "Edge"), ("org.mozilla.firefox", "org.mozilla.firefox", "Firefox"),
        ("ru.yandex", "ru.yandex", "Яндекс Браузер"), ("com.yandex", "com.yandex", "Яндекс Браузер"),
        ("com.operasoftware", "com.operasoftware", "Opera"),
    ]
    /// Звонки в браузере: что ищем в заголовке окна → как называть
    static let webCalls: [(String, String)] = [
        ("whatsapp", "WhatsApp"), ("meet – ", "Google Meet"), ("meet - ", "Google Meet"), ("google meet", "Google Meet"),
        ("zoom", "Zoom"), ("telegram", "Telegram"), ("teams", "Teams"), ("discord", "Discord"),
        ("slack", "Slack"), ("skype", "Skype"), ("jitsi", "Jitsi"), ("facetime", "FaceTime"),
    ]

    /// Ищем звонок в заголовках окон браузера (нужно разрешение «Запись экрана», оно у Taza есть)
    static func webCallName(appPrefix: String) -> String? {
        let pids = Set(NSWorkspace.shared.runningApplications
            .filter { ($0.bundleIdentifier ?? "").hasPrefix(appPrefix) }.map { $0.processIdentifier })
        guard !pids.isEmpty, let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  let title = (w[kCGWindowName as String] as? String)?.lowercased(), !title.isEmpty else { continue }
            if let hit = webCalls.first(where: { title.contains($0.0) }) { return hit.1 }
        }
        return nil
    }

    /// Запись идёт из браузера; нашли ли в нём звонок по заголовку
    private var fromBrowser = false
    private var webMatched = false

    func start() {
        watchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in Meeting.shared.tick() }
        }
    }

    // MARK: слежка за звонком

    private var lastLogged = ""
    private func tick() {
        let users = MicUsers.list()
        let line = users.joined(separator: ", ")
        if line != lastLogged { lastLogged = line; Log.write("микрофон используют: \(line.isEmpty ? "никто" : line)") }
        var call = users.lazy.compactMap { b in Meeting.callApps.first { b.hasPrefix($0.0) }?.1 }.first
        var browser: (mic: String, app: String, name: String)?
        if call == nil, let br = users.lazy.compactMap({ b in Meeting.browsers.first { b.hasPrefix($0.mic) } }).first {
            browser = br
            call = Meeting.webCallName(appPrefix: br.app) ?? br.name
        }

        switch state {
        case .idle:
            if let call, Store.shared.autoCalls {
                begin(app: call, auto: true)
                fromBrowser = browser != nil
                callBundle = browser == nil ? Meeting.callApps.first { c in users.contains { $0.hasPrefix(c.0) } }?.0 : nil
                confirmed = browser != nil      // браузер проверяется по заголовку окна
                outTicks = 0; lastOut = ""
                webMatched = browser != nil && call != browser?.name
                if let br = browser { Log.write("звонок в браузере \(br.name): \(webMatched ? call : "заголовок звонка не нашёл")") }
            }
        case .recording(let app, let since, let auto):
            guard auto else { return }
            // звонок в браузере: имя могло найтись позже (окно звонка открылось после микрофона)
            if fromBrowser, !webMatched, let br = browser, let c = call, c != br.name {
                webMatched = true
                state = .recording(app: c, since: since, auto: auto)
                Log.write("звонок в браузере \(br.name): это \(c)")
            }
            _ = app
            if !confirmed, let cb = callBundle, call != nil {
                let outs = MicUsers.list(output: true).filter { $0.hasPrefix(cb) }
                let o = outs.isEmpty ? "нет" : "да"
                if o != lastOut { lastOut = o; Log.write("звонок \(app): программа играет звук: \(o)") }
                outTicks = outs.isEmpty ? 0 : outTicks + 1
                if outTicks >= 2 { confirmed = true; Log.write("звонок \(app): подтверждён, это не голосовое") }
            }
            if call != nil { silentSince = nil; return }
            if silentSince == nil { silentSince = Date() }
            if let s = silentSince, Date().timeIntervalSince(s) > 6 { stop() }
        case .processing: break
        }
    }

    // MARK: запись

    func begin(app: String, auto: Bool) {
        guard state == .idle else { return }
        if !auto { confirmed = true; callBundle = nil }
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            lastError = "Нет доступа к микрофону"; return
        }
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("taza-meeting-\(Int(Date().timeIntervalSince1970))")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dir = d
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        mic = try? AVAudioRecorder(url: d.appendingPathComponent("mic.wav"), settings: settings)
        inputVolumeBefore = InputVolume.get()
        if let v = inputVolumeBefore { Log.write("громкость микрофона до звонка: \(Int(v * 100))") }
        mic?.isMeteringEnabled = true
        mic?.record()
        silentSince = nil
        lastError = nil
        notice = nil
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            Task { @MainActor in Meeting.shared.updateLevel() }
        }
        state = .recording(app: app, since: Date(), auto: auto)
        Log.write("звонок \(app): запись началась")
        Task { await startSystemAudio(to: d.appendingPathComponent("sys.caf")) }
    }

    private func startSystemAudio(to url: URL) async {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            lastError = "Без «Записи экрана» пишу только твой микрофон"
            return
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { return }
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.capturesAudio = true
            cfg.excludesCurrentProcessAudio = true
            cfg.sampleRate = 48000
            cfg.channelCount = 1
            cfg.width = 2; cfg.height = 2
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let w = SystemAudioWriter(url: url)
            let s = SCStream(filter: filter, configuration: cfg, delegate: nil)
            try s.addStreamOutput(w, type: .audio, sampleHandlerQueue: w.queue)
            try s.addStreamOutput(w, type: .screen, sampleHandlerQueue: w.queue)
            try await s.startCapture()
            writer = w; stream = s
        } catch {
            lastError = "Звук компьютера не пишется: \(error.localizedDescription)"
            Log.write("SCK: \(error)")
        }
    }

    private func updateLevel() {
        var me: Float = 0
        if let m = mic { m.updateMeters(); me = max(0, min(1, (m.averagePower(forChannel: 0) + 50) / 50)) }
        level = max(me, writer?.level ?? 0)
    }

    private func show(_ n: Notice, for seconds: Double) {
        notice = n
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            if Meeting.shared.notice == n { Meeting.shared.notice = nil }
        }
    }

    func stop() {
        guard case .recording(let app, let since, _) = state, let d = dir else { return }
        meterTimer?.invalidate(); meterTimer = nil; level = 0
        mic?.stop(); mic = nil
        if let before = inputVolumeBefore, let now = InputVolume.get(), now < before - 0.05 {
            InputVolume.set(before)
            Log.write("громкость микрофона: программа звонка убавила до \(Int(now * 100)), вернул \(Int(before * 100))")
        }
        inputVolumeBefore = nil
        let s = stream, w = writer
        stream = nil; writer = nil
        let duration = Date().timeIntervalSince(since)
        state = .processing(app)
        Log.write("звонок \(app): стоп, \(Int(duration)) с")
        Task {
            try? await s?.stopCapture()
            w?.close()
            // программа так и не заиграла звук: это было голосовое сообщение, а не звонок
            if !confirmed {
                Log.write("звонок \(app): звука от программы не было, это голосовое, не сохраняю")
                confirmed = true; state = .idle; return
            }
            // голосовое сообщение или случайный вызов: не мусорим
            if duration < 15 { state = .idle; show(.short, for: 3); return }
            // браузер брал микрофон, но звонка в заголовке не было и это недолго: голосовой поиск, не звонок
            if fromBrowser && !webMatched && duration < 60 {
                Log.write("браузер брал микрофон \(Int(duration)) с без звонка, не сохраняю"); state = .idle; return
            }
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH-mm"
            let t = DateFormatter(); t.dateFormat = "dd.MM.yyyy HH:mm"
            let out = Store.shared.meetingsDir.appendingPathComponent("\(f.string(from: since)) \(app).md")
            let sys = d.appendingPathComponent("sys.caf")
            do {
                _ = try await Engine.shared.meeting(mic: d.appendingPathComponent("mic.wav"),
                                                    sys: FileManager.default.fileExists(atPath: sys.path) ? sys : nil,
                                                    out: out, title: "Звонок \(app) · \(t.string(from: since))")
                var file = out, folder = ""
                if Store.shared.sortCalls, let f = await Meeting.classify(out), let moved = Meeting.move(out, to: f) {
                    file = moved; folder = " · папка «\(f)»"
                }
                Store.shared.reloadMeetings()
                let len = duration < 60 ? "\(Int(duration)) с" : "\(Int((duration / 60).rounded())) мин"
                show(.saved("Звонок записан и сохранён · \(app), \(len)\(folder)"), for: 6)
                Notifier.post(title: "Звонок записан и сохранён",
                              body: "\(app), \(len)\(folder). Нажми, чтобы открыть расшифровку.", file: file)
            } catch {
                lastError = "Расшифровка не получилась: \(error.localizedDescription)"
                show(.failed("Звонок не расшифровался"), for: 5)
                Notifier.post(title: "Звонок не расшифровался", body: error.localizedDescription, file: nil)
            }
            state = .idle
        }
    }

    // MARK: папки через Claude

    /// Спрашивает Claude, в какую папку положить звонок. nil, если Claude нет или ответ не понятен.
    static func classify(_ url: URL) async -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let folders = Store.shared.callFolders
        guard let fallback = folders.last?.name else { return nil }
        let list = folders.map { "- \($0.name): \($0.hint)" }.joined(separator: "\n")
        let prompt = """
        Ниже расшифровка звонка. «\(Store.shared.myName)» это владелец программы, «Собеседник» это те, кто на той стороне. \
        Реши, в какую папку положить этот разговор, по его смыслу. Папки:
        \(list)
        Ответь только названием одной папки, ровно как оно написано, без пояснений. Если не уверен, ответь «\(fallback)».
        """
        // для длинных звонков хватит начала и конца
        let input = text.count > 9000 ? String(text.prefix(6500)) + "\n…\n" + String(text.suffix(2500)) : text
        // сначала своя модель на Маке: разговор никуда не уходит
        if let a = await Engine.shared.llm(system: prompt, user: input, maxTokens: 20, timeout: 30)?.lowercased(),
           let hit = folders.first(where: { a.contains($0.name.lowercased()) })?.name {
            Log.write("звонок → папка (\(Engine.shared.llmName)): \(hit)"); return hit
        }
        guard let claude = claudePath else { return nil }
        let answer: String = await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", "\"\(claude)\" -p --model haiku \"$TAZA_PROMPT\""]
            var env = ProcessInfo.processInfo.environment; env["TAZA_PROMPT"] = prompt
            p.environment = env
            let inp = Pipe(), out = Pipe()
            p.standardInput = inp; p.standardOutput = out; p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                inp.fileHandleForWriting.write(input.data(using: .utf8)!)
                try? inp.fileHandleForWriting.close()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                return String(data: data, encoding: .utf8) ?? ""
            } catch { return "" }
        }.value
        let a = answer.lowercased()
        let hit = folders.first { a.contains($0.name.lowercased()) }?.name
        Log.write("звонок → папка: \(hit ?? "не понял ответ «\(answer.prefix(40))»")")
        return hit
    }

    /// Переносит расшифровку в подпапку. Возвращает новый путь.
    static func move(_ url: URL, to folder: String) -> URL? {
        let fm = FileManager.default
        let dir = Store.shared.meetingsDir.appendingPathComponent(folder, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var dest = dir.appendingPathComponent(url.lastPathComponent)
        var n = 2
        while fm.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent) (\(n)).md"); n += 1
        }
        do { try fm.moveItem(at: url, to: dest); return dest } catch { return nil }
    }

    // MARK: итоги через Claude

    static let claudePath = ["/opt/homebrew/bin/claude", NSHomeDirectory() + "/.local/bin/claude", "/usr/local/bin/claude"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    func summarize(_ url: URL) {
        guard let claude = Meeting.claudePath, !summarizing.contains(url),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        summarizing.insert(url)
        let prompt = """
        Это расшифровка звонка. «\(Store.shared.myName)» это я, «Собеседник» это все на той стороне. \
        Напиши по-русски коротко, без воды и без выдумок: 1) кто участвовал и кто кем приходится, если это понятно; \
        2) о чём говорили, 3–6 пунктов; 3) о чём договорились; 4) кто что делает дальше. \
        Если на той стороне несколько людей, попробуй различить их по смыслу. Ответ только в markdown, без заголовка верхнего уровня.
        """
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", "\"\(claude)\" -p \"$TAZA_PROMPT\""]
            var env = ProcessInfo.processInfo.environment; env["TAZA_PROMPT"] = prompt
            p.environment = env
            let inp = Pipe(), out = Pipe()
            p.standardInput = inp; p.standardOutput = out; p.standardError = FileHandle.nullDevice
            var result = ""
            do {
                try p.run()
                inp.fileHandleForWriting.write(text.data(using: .utf8)!)
                try? inp.fileHandleForWriting.close()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                result = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            } catch {}
            let summary = result
            await MainActor.run {
                Meeting.shared.summarizing.remove(url)
                guard !summary.isEmpty else { Meeting.shared.lastError = "Claude не ответил"; return }
                let marker = "## Расшифровка"
                let updated = text.contains(marker)
                    ? text.replacingOccurrences(of: marker, with: "## Итоги\n\n\(summary)\n\n\(marker)")
                    : text + "\n\n## Итоги\n\n\(summary)\n"
                try? updated.write(to: url, atomically: true, encoding: .utf8)
                Store.shared.reloadMeetings()
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - Кто сейчас держит микрофон (Core Audio, macOS 14.2+)

enum MicUsers {
    /// output: true — кто играет звук, а не кто держит микрофон
    static func list(output: Bool = false) -> [String] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        let me = Bundle.main.bundleIdentifier ?? "app.tazavoice"
        var out: [String] = []
        for id in ids {
            var a = AudioObjectPropertyAddress(mSelector: output ? kAudioProcessPropertyIsRunningOutput : kAudioProcessPropertyIsRunningInput,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var s = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, &running) == noErr, running != 0 else { continue }
            var b = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var cf: Unmanaged<CFString>?
            var cs = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &b, 0, nil, &cs, &cf) == noErr, let str = cf?.takeRetainedValue() else { continue }
            let bundle = str as String
            if !bundle.isEmpty && bundle != me { out.append(bundle) }
        }
        return out
    }
}

// MARK: - Запись звука компьютера в файл

final class SystemAudioWriter: NSObject, SCStreamOutput {
    let queue = DispatchQueue(label: "taza.sysaudio")
    private let url: URL
    private var file: AVAudioFile?
    private let start = CMClockGetTime(CMClockGetHostTimeClock())
    private var written: AVAudioFramePosition = 0
    private let lock = NSLock()
    private var lastLevel: Float = 0
    private var lastLevelAt = Date.distantPast

    init(url: URL) { self.url = url }

    /// Громкость собеседника 0…1 (если звука нет дольше 0,3 с, считаем тишиной)
    var level: Float {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastLevelAt) > 0.3 ? 0 : lastLevel
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, let fd = sb.formatDescription,
              var asbd = fd.audioStreamBasicDescription, let fmt = AVAudioFormat(streamDescription: &asbd) else { return }
        try? sb.withAudioBufferList { abl, _ in
            guard let pcm = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: abl.unsafePointer) else { return }
            if file == nil {
                file = try? AVAudioFile(forWriting: url, settings: fmt.settings,
                                        commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
            }
            guard let file else { return }
            // звук идёт кусками только когда что-то играет: тишину между ними добиваем нулями,
            // чтобы время совпадало с дорожкой микрофона
            let at = CMTimeGetSeconds(CMTimeSubtract(sb.presentationTimeStamp, start))
            let expected = AVAudioFramePosition(max(0, at) * fmt.sampleRate)
            let gap = expected - written
            if gap > AVAudioFramePosition(fmt.sampleRate * 0.05),
               let silence = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(gap)) {
                silence.frameLength = AVAudioFrameCount(gap)
                for b in UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList) {
                    if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
                }
                try? file.write(from: silence)
                written += gap
            }
            try? file.write(from: pcm)
            written += AVAudioFramePosition(pcm.frameLength)
            if let ch = pcm.floatChannelData?[0], pcm.frameLength > 0 {
                var sum: Float = 0
                for i in 0..<Int(pcm.frameLength) { sum += ch[i] * ch[i] }
                let db = 20 * log10(max(sqrt(sum / Float(pcm.frameLength)), 1e-6))
                lock.lock(); lastLevel = max(0, min(1, (db + 50) / 50)); lastLevelAt = Date(); lock.unlock()
            }
        }
    }

    func close() { queue.sync { file = nil } }
}

enum Log {
    static let url = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/TazaVoice.log")
    static func write(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "dd.MM HH:mm:ss"
        let line = "\(f.string(from: Date())) \(s)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
        else { try? line.write(to: url, atomically: true, encoding: .utf8) }
    }
}

// MARK: - Уведомления macOS

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    func start() {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        c.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String, file: URL?) {
        let n = UNMutableNotificationContent()
        n.title = title; n.body = body; n.sound = .default
        if let file { n.userInfo = ["file": file.path] }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: n, trigger: nil))
    }

    // показывать баннер, даже когда Taza на переднем плане
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    // клик по уведомлению открывает расшифровку
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if let p = r.notification.request.content.userInfo["file"] as? String {
            NSWorkspace.shared.open(URL(fileURLWithPath: p))
        }
        done()
    }
}

// MARK: - Громкость микрофона в системе

enum InputVolume {
    private static func device() -> AudioObjectID? {
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    private static var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                          mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)

    /// 0…1, nil если у устройства нет регулятора
    static func get() -> Float32? {
        guard let d = device() else { return nil }
        var v = Float32(0); var size = UInt32(MemoryLayout<Float32>.size)
        var a = addr
        guard AudioObjectHasProperty(d, &a), AudioObjectGetPropertyData(d, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func set(_ v: Float32) {
        guard let d = device() else { return }
        var val = max(0, min(1, v)); var a = addr
        _ = AudioObjectSetPropertyData(d, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &val)
    }
}
