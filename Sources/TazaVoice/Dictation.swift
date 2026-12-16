import SwiftUI
import AppKit
import AVFoundation
import ApplicationServices

/// Диктовка: зажал клавишу → говоришь → отпустил → текст вставляется туда, где курсор.
/// Двойное нажатие: запись без удержания, следующее нажатие её заканчивает.
@MainActor
final class Dictation: ObservableObject {
    static let shared = Dictation()

    enum Phase: Equatable { case idle, listening, thinking, polishing, done(String), error(String) }
    @Published var phase: Phase = .idle
    @Published var level: Float = 0
    @Published var locked = false
    /// Диктовку включила внешняя программа: текст отдаём ей напрямую (файл remote.json), без ⌘V
    var remoteReply = false

    private var recorder: AVAudioRecorder?
    private var meter: Timer?
    private var pending: DispatchWorkItem?
    private var keyDown = false
    private var startedAt = Date()
    private var lastTap = Date.distantPast
    private var monitors: [Any] = []
    private var fileURL: URL { FileManager.default.temporaryDirectory.appendingPathComponent("taza-dictation.wav") }

    func start() {
        let flags: (NSEvent) -> Void = { e in Task { @MainActor in Dictation.shared.onFlags(e) } }
        let keys: (NSEvent) -> Void = { _ in Task { @MainActor in Dictation.shared.onOtherKey() } }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: flags) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: keys) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { flags($0); return $0 }) { monitors.append(m) }
        RemoteMic.shared.listen()
    }

    /// Кнопка микрофона в другой программе (например, своё расширение редактора): первое нажатие включает
    /// диктовку без удержания, второе её заканчивает, текст вставляется туда, где курсор.
    func remoteToggle(reply: Bool = false) {
        switch phase {
        case .listening: finish()
        case .thinking, .polishing: return
        default: locked = true; remoteReply = reply; begin()
        }
    }

    // MARK: клавиша

    private func onFlags(_ e: NSEvent) {
        let key = Store.shared.hotKey
        let code: UInt16 = key == .fn ? 63 : 61
        guard e.keyCode == code else { return }
        let down = key == .fn ? e.modifierFlags.contains(.function) : e.modifierFlags.contains(.option)
        if down == keyDown { return }
        keyDown = down
        down ? pressed() : released()
    }

    private func pressed() {
        if locked, phase == .listening { locked = false; finish(); return }
        if phase == .thinking || phase == .polishing { return }
        remoteReply = false                                     // обычная диктовка клавишей
        if Date().timeIntervalSince(lastTap) < 0.4 {            // двойное нажатие
            locked = true; begin(); return
        }
        let w = DispatchWorkItem { Task { @MainActor in Dictation.shared.begin() } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: w)
    }

    private func released() {
        if let p = pending { p.cancel(); pending = nil; lastTap = Date() }
        guard phase == .listening, !locked else { return }
        if Date().timeIntervalSince(startedAt) < 0.35 { cancel(); lastTap = Date(); return }
        finish()
    }

    /// Нажата обычная клавиша вместе с fn (например, fn+стрелка): это не диктовка
    private func onOtherKey() {
        guard keyDown else { return }
        pending?.cancel(); pending = nil
        if phase == .listening && !locked { cancel() }
    }

    // MARK: запись

    func begin() {
        pending = nil
        guard phase != .listening else { return }
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            show(.error("Разреши микрофон: Настройки → Конфиденциальность → Микрофон")); return
        }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        guard let r = try? AVAudioRecorder(url: fileURL, settings: settings) else { show(.error("Микрофон недоступен")); return }
        r.isMeteringEnabled = true
        r.record()
        recorder = r
        startedAt = Date()
        show(.listening)
        meter = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            Task { @MainActor in
                guard let r = Dictation.shared.recorder else { return }
                r.updateMeters()
                let db = r.averagePower(forChannel: 0)                  // -160…0
                Dictation.shared.level = max(0, min(1, (db + 50) / 50))
            }
        }
    }

    func cancel() {
        stopRecorder()
        locked = false
        show(.idle)
    }

    func toggleFromUI() { phase == .listening ? finish() : { locked = true; begin() }() }

    private func stopRecorder() {
        meter?.invalidate(); meter = nil
        recorder?.stop(); recorder = nil
        level = 0
    }

    private func finish() {
        stopRecorder()
        locked = false
        guard Engine.shared.isReady else { show(.error("Движок ещё загружается, попробуй через пару секунд")); return }
        show(.thinking)
        let url = fileURL
        Task {
            do {
                var text = Store.shared.applyReplacements(try await Engine.shared.dictate(wav: url))
                if text.isEmpty { show(.idle); return }
                if Store.shared.polish, Polisher.shouldPolish(text) {
                    show(.polishing)
                    if let clean = await Polisher.polish(text, words: Store.shared.words) {
                        text = Store.shared.applyReplacements(clean)
                    }
                }
                Store.shared.add(text)
                if remoteReply {                                    // внешняя программа сама вставит текст
                    RemoteMic.report("done", text); remoteReply = false
                    show(.done(text)); return
                }
                let pasted = Paster.paste(text)
                show(.done(pasted ? text : "Скопировано. Вставь ⌘V (нет доступа «Универсальный доступ»)"))
            } catch {
                show(.error("Не распознал: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: плашка

    /// Короткое сообщение на плашке (например, «расшифровка готова»), если сейчас не идёт диктовка
    func flash(_ text: String) {
        guard phase == .idle else { return }
        show(.done(text))
    }

    private func show(_ p: Phase) {
        phase = p
        if remoteReply {                                        // сообщаем внешней программе, что происходит
            switch p {
            case .listening: RemoteMic.report("listening")
            case .thinking: RemoteMic.report("thinking")
            case .polishing: RemoteMic.report("polishing")
            case .idle: RemoteMic.report("idle"); remoteReply = false
            case .error(let m): RemoteMic.report("error", m); remoteReply = false
            case .done: break
            }
        }
        switch p {
        case .idle, .listening, .thinking, .polishing: HUD.shared.update()
        case .done, .error:
            HUD.shared.update()
            var wait = 2.4
            if case .done = p { wait = 1.4 }
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                if Dictation.shared.phase == p { Dictation.shared.phase = .idle; HUD.shared.update() }
            }
        }
    }
}

// MARK: - Вставка текста в активное окно

enum Paster {
    /// true — вставили сами, false — оставили в буфере обмена.
    /// Текст диктовки остаётся в буфере навсегда: если окно было
    /// неактивно и вставка ушла в никуда, его можно вставить ⌘V вручную.
    @MainActor static func paste(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        guard AXIsProcessTrusted() else { Log.write("вставка: нет «Универсального доступа», текст в буфере"); return false }
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        down?.flags = .maskCommand; up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap); up?.post(tap: .cghidEventTap)
        return true
    }
}

// MARK: - Плашка внизу экрана

/// Сигнал от других программ: `app.tazavoice.toggle` (distributed notification).
/// Отправить из терминала: osascript -l JavaScript -e "ObjC.import('Foundation'); $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately('app.tazavoice.toggle', null, null, true)"
final class RemoteMic: NSObject {
    static let shared = RemoteMic()
    func listen() {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(toggle),
            name: .init("app.tazavoice.toggle"), object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(toggleReply),
            name: .init("app.tazavoice.toggle-reply"), object: nil, suspensionBehavior: .deliverImmediately)
    }
    @objc func toggle() { Task { @MainActor in Dictation.shared.remoteToggle() } }
    /// То же, но текст не вставляется ⌘V, а пишется в remote.json: его читает внешняя программа
    @objc func toggleReply() { Task { @MainActor in Dictation.shared.remoteToggle(reply: true) } }

    private static var seq = 0
    /// ~/Library/Application Support/TazaVoice/remote.json: {seq, state, text, ts}
    /// state: listening, thinking, polishing, done (text), idle (ничего не расслышал / отмена), error (text)
    static func report(_ state: String, _ text: String = "") {
        seq += 1
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/TazaVoice")
        let obj: [String: Any] = ["seq": seq, "state": state, "text": text, "ts": Date().timeIntervalSince1970]
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? data.write(to: dir.appendingPathComponent("remote.json"), options: .atomic)
    }
}

@MainActor
final class HUD {
    static let shared = HUD()
    private var panel: NSPanel?

    func show() {
        if panel == nil {
            let host = NSHostingView(rootView: HUDView().environmentObject(Dictation.shared).environmentObject(Meeting.shared))
            host.frame = NSRect(x: 0, y: 0, width: 420, height: 64)
            let p = NSPanel(contentRect: host.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.contentView = host
            panel = p
        }
        guard let p = panel else { return }
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let s = screen?.visibleFrame {
            p.setFrameOrigin(NSPoint(x: s.midX - p.frame.width / 2, y: s.minY + 28))
        }
        p.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }

    /// Плашка видна, пока идёт диктовка или звонок, или висит сообщение о звонке
    func update() {
        let dict = Dictation.shared.phase != .idle
        var call = Meeting.shared.notice != nil
        if case .idle = Meeting.shared.state {} else if Meeting.shared.confirmed { call = true }
        dict || call ? show() : hide()
    }
}

struct HUDView: View {
    @EnvironmentObject var d: Dictation
    @EnvironmentObject var m: Meeting
    var body: some View {
        HStack(spacing: 10) {
            if d.phase != .idle { dictationContent } else if m.confirmed { callContent }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).frame(height: 40)
        .background(Capsule().fill(Color(red: 0.075, green: 0.075, blue: 0.09).opacity(0.96)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14)))
        .frame(maxWidth: 420, maxHeight: 64)
        .environment(\.colorScheme, .dark)
    }

    /// Звонок: пульсирующая точка, волны, программа и время
    @ViewBuilder private var callContent: some View {
        switch m.state {
        case .recording(let app, let since, _):
            PulseDot()
            Bars(level: m.level)
            Text("Пишу звонок · \(app)").font(TFont.sans(13, .medium))
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(MenuPanel.mmss(ctx.date.timeIntervalSince(since)))
                    .font(TFont.mono(12)).foregroundStyle(.white.opacity(0.55)).monospacedDigit()
            }
        case .processing(let app):
            ProgressView().controlSize(.small).tint(.white)
            Text("Расшифровываю звонок · \(app)").font(TFont.sans(13, .medium))
        case .idle:
            switch m.notice {
            case .saved(let t):
                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Brand.sky)
                Text(t).font(TFont.sans(13)).lineLimit(1)
            case .short:
                Image(systemName: "info.circle").foregroundStyle(.white.opacity(0.6))
                Text("Звонок короче 15 с, не сохранил").font(TFont.sans(13)).lineLimit(1)
            case .failed(let t):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(t).font(TFont.sans(12.5)).lineLimit(2)
            case nil: EmptyView()
            }
        }
    }

    @ViewBuilder private var dictationContent: some View {
            switch d.phase {
            case .listening:
                Circle().fill(Brand.rec).frame(width: 8, height: 8)
                Bars(level: d.level)
                Text(d.locked ? "Слушаю · нажми ещё раз, чтобы закончить" : "Слушаю").font(TFont.sans(13, .medium))
            case .thinking:
                ProgressView().controlSize(.small).tint(.white)
                Text("Распознаю…").font(TFont.sans(13, .medium))
            case .polishing:
                ProgressView().controlSize(.small).tint(.white)
                Text("Причёсываю…").font(TFont.sans(13, .medium))
            case .done(let t):
                Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Brand.sky)
                Text(t).font(TFont.sans(13)).lineLimit(1)
            case .error(let t):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(t).font(TFont.sans(12.5)).lineLimit(2)
            case .idle: EmptyView()
            }
    }
}

/// Красная точка записи, которая мягко дышит
struct PulseDot: View {
    @State private var on = false
    var body: some View {
        Circle().fill(Brand.rec).frame(width: 8, height: 8)
            .opacity(on ? 0.35 : 1)
            .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: on)
            .onAppear { on = true }
    }
}

/// Пять столбиков, которые прыгают от громкости
struct Bars: View {
    let level: Float
    private let k: [CGFloat] = [0.5, 0.8, 1, 0.75, 0.45]
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<5, id: \.self) { i in
                Capsule().fill(Brand.gradient)
                    .frame(width: 3, height: 4 + 16 * CGFloat(level) * k[i])
            }
        }
        .frame(height: 20)
        .animation(.easeOut(duration: 0.08), value: level)
    }
}
