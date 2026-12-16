import SwiftUI
import UserNotifications
import AppKit
import AVFoundation
import ApplicationServices
import Combine

@main
struct TazaVoiceMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        MainActor.assumeIsolated {
            // служебный режим: снимок панели в PNG для проверки дизайна
            let args = CommandLine.arguments
            if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
                Snapshot.render(to: URL(fileURLWithPath: args[i + 1])); NSApp.terminate(nil); return
            }
            if let i = args.firstIndex(of: "--snapshot-hud"), i + 1 < args.count {   // снимки плашки звонка
                Snapshot.renderHUD(to: args[i + 1]); NSApp.terminate(nil); return
            }
            if args.contains("--web-call-test") {   // какие звонки видны в окнах браузеров
                for b in Meeting.browsers { print(b.name, "→", Meeting.webCallName(appPrefix: b.app) ?? "нет") }
                fflush(stdout); NSApp.terminate(nil); return
            }
            if args.contains("--input-volume") {   // громкость микрофона в системе
                if let i = args.firstIndex(of: "--input-volume"), i + 1 < args.count, let v = Float32(args[i + 1]) { InputVolume.set(v / 100) }
                print("громкость микрофона:", InputVolume.get().map { Int($0 * 100) } ?? -1); fflush(stdout)
                NSApp.terminate(nil); return
            }
            if args.contains("--notify-status") {   // разрешены ли уведомления
                UNUserNotificationCenter.current().getNotificationSettings { s in
                    print("уведомления:", s.authorizationStatus.rawValue, "баннеры:", s.alertSetting.rawValue); fflush(stdout)
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                }
                return
            }
            if let i = args.firstIndex(of: "--call-test"), i + 1 < args.count {   // живая проверка плашки звонка
                let secs = Double(args[i + 1]) ?? 20
                Engine.shared.start(); Notifier.shared.start()
                Meeting.shared.begin(app: "Проверка", auto: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + secs) { Meeting.shared.stop() }
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                    Task { @MainActor in
                        if case .idle = Meeting.shared.state, Meeting.shared.notice == nil { NSApp.terminate(nil) }
                    }
                }
                return
            }
            if let i = args.firstIndex(of: "--polish-test"), i + 1 < args.count {   // проверка «причесать» без клавиши
                let raw = args[i + 1]
                Task { @MainActor in
                    let r = await Polisher.polish(raw, words: Store.shared.words)
                    print(r ?? "(Claude не ответил, вставился бы обычный текст)"); fflush(stdout)
                    NSApp.terminate(nil)
                }
                return
            }
            Engine.shared.start()
            Dictation.shared.start()
            Meeting.shared.start()
            Notifier.shared.start()
            StatusItem.shared.start()
            if !AXIsProcessTrusted() {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            }
            // первый запуск: сразу показать панель с разрешениями
            if !Permissions.allGranted { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { StatusItem.shared.toggle() } }
        }
    }

    func applicationWillTerminate(_ n: Notification) {
        MainActor.assumeIsolated { Engine.shared.stop() }
    }
}

// MARK: - Разрешения

enum Permissions {
    static var mic: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    static var accessibility: Bool { AXIsProcessTrusted() }
    static var screen: Bool { CGPreflightScreenCaptureAccess() }
    static var allGranted: Bool { mic && accessibility && screen }

    static func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
    static func askAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        open("Privacy_Accessibility")
    }
}

// MARK: - Значок в строке меню и панель

@MainActor
final class StatusItem {
    static let shared = StatusItem()
    private var item: NSStatusItem?
    private var panel: NSPanel?
    private var monitor: Any?
    private var bag: Set<AnyCancellable> = []

    func start() {
        let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        it.button?.target = self
        it.button?.action = #selector(clicked)
        item = it
        Meeting.shared.$state.combineLatest(Dictation.shared.$phase, Meeting.shared.$confirmed)
            .receive(on: RunLoop.main).sink { [weak self] m, d, ok in self?.render(ok ? m : .idle, d) }.store(in: &bag)
    }

    private func render(_ m: Meeting.State, _ d: Dictation.Phase) {
        guard let b = item?.button else { return }
        var symbol = "waveform"
        var title = ""
        if case .recording = m { symbol = "record.circle"; title = " Звонок" }
        if case .processing = m { symbol = "ellipsis.circle" }
        if d == .listening { symbol = "mic.fill" }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "Taza Voice")
        img?.isTemplate = true
        b.image = img
        b.imagePosition = .imageLeading
        b.title = title
    }

    @objc private func clicked() { toggle() }

    func toggle() {
        if let p = panel { hide(p); return }
        guard let b = item?.button, let w = b.window, let screen = w.screen ?? NSScreen.main else { return }
        let r = w.convertToScreen(b.convert(b.bounds, to: nil))
        let host = FirstClickHostingView(rootView: AnyView(PanelRoot()
            .environmentObject(Engine.shared).environmentObject(Store.shared)
            .environmentObject(Dictation.shared).environmentObject(Meeting.shared)))
        let size = host.fittingSize
        let vis = screen.visibleFrame.insetBy(dx: 8, dy: 0)
        let x = min(max(r.midX - size.width / 2, vis.minX), vis.maxX - size.width)
        let p = KeyPanel(contentRect: NSRect(x: x, y: r.minY - 6 - size.height, width: size.width, height: size.height),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .transient, .fullScreenAuxiliary]
        p.appearance = NSAppearance(named: .darkAqua)
        p.contentView = host
        p.orderFrontRegardless()
        p.makeKey()
        panel = p
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { _ in
            Task { @MainActor in
                let s = StatusItem.shared
                guard let p = s.panel else { return }
                if !p.frame.contains(NSEvent.mouseLocation) { s.hide(p) }
            }
        }
    }

    func close() { if let p = panel { hide(p) } }

    /// Пересчитать высоту панели (например, когда открылось поле исправления)
    func relayout() {
        DispatchQueue.main.async {
            guard let p = self.panel, let v = p.contentView else { return }
            let size = v.fittingSize
            let top = p.frame.maxY
            p.setFrame(NSRect(x: p.frame.minX, y: top - size.height, width: size.width, height: size.height), display: true)
        }
    }

    private func hide(_ p: NSPanel) {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        p.orderOut(nil)
        panel = nil
    }
}

struct PanelRoot: View {
    var body: some View {
        MenuPanel()
            .background(PanelChrome())
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Color.white.opacity(0.12), lineWidth: 1))
            .environment(\.colorScheme, .dark)
    }
}

struct PanelChrome: View {
    var body: some View {
        ZStack(alignment: .top) {
            Color(red: 0.075, green: 0.075, blue: 0.09)
            LinearGradient(colors: [Brand.color.opacity(0.16), .clear], startPoint: .top, endPoint: .bottom).frame(height: 240)
        }
    }
}

// MARK: - Содержимое панели

struct MenuPanel: View {
    @EnvironmentObject var engine: Engine
    @EnvironmentObject var store: Store
    @EnvironmentObject var dict: Dictation
    @EnvironmentObject var meeting: Meeting
    @State private var tick = Date()
    @State private var editing: UUID?
    @State private var draft = ""
    @State private var note: String?
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !Permissions.allGranted { permissions }
            dictationCard
            callCard
            if !store.history.isEmpty { historyBlock }
            if !store.meetings.isEmpty { meetingsBlock }
            footer
        }
        .padding(16)
        .frame(width: 360)
        .onReceive(clock) { tick = $0 }
    }

    private var header: some View {
        HStack(spacing: 10) {
            LogoMark(size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("Taza Voice").font(TFont.sans(16, .bold)).foregroundStyle(Brand.ink)
                HStack(spacing: 6) {
                    switch engine.status {
                    case .ready(let d): Dot(color: .green); Text("Движок готов · \(d)\(engine.hasLLM ? " + \(engine.llmName)" : "") · без интернета")
                    case .starting: Dot(color: .orange); Text("Загружаю модель…")
                    case .failed(let e): Dot(color: .red); Text(e)
                    }
                }.font(TFont.mono(10.5)).foregroundStyle(Brand.muted)
            }
            Spacer()
        }
    }

    private var permissions: some View {
        Card {
            SectionLabel(text: "Разрешения")
            permRow("Микрофон", ok: Permissions.mic) {
                if !AXIsProcessTrusted() {
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            }
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
                else { Permissions.open("Privacy_Microphone") }
            }
            permRow("Универсальный доступ · вставка текста", ok: Permissions.accessibility) { Permissions.askAccessibility() }
            permRow("Запись экрана · голос собеседника", ok: Permissions.screen) {
                CGRequestScreenCaptureAccess(); Permissions.open("Privacy_ScreenCapture")
            }
            Text("После «Записи экрана» macOS попросит перезапустить программу.")
                .font(TFont.sans(11)).foregroundStyle(Brand.muted)
        }
    }

    private func permRow(_ title: String, ok: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? .green : Brand.muted)
            Text(title).font(TFont.sans(12.5)).foregroundStyle(Brand.ink)
            Spacer()
            if !ok { Button("Открыть", action: action).buttonStyle(GhostButtonStyle()) }
        }
    }

    private var dictationCard: some View {
        Card {
            HStack {
                SectionLabel(text: "Диктовка")
                Spacer()
                Segmented(selection: $store.hotKey)
            }
            Text("Зажми \(store.hotKey.title) и говори, отпусти, и текст встанет туда, где курсор. Два быстрых нажатия: диктовка без удержания.")
                .font(TFont.sans(12.5)).foregroundStyle(Brand.ink).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(dict.phase == .listening ? "Закончить" : "Проверить здесь") { dict.toggleFromUI() }
                    .buttonStyle(AccentButtonStyle(color: dict.phase == .listening ? Brand.rec : Brand.color))
                Button("Словарь") { store.openDictionary() }.buttonStyle(GhostButtonStyle())
                Spacer()
            }
            if Meeting.claudePath != nil || engine.hasLLM {
                HStack {
                    Text("Причёсывать текст").font(TFont.sans(12.5, .medium)).foregroundStyle(Brand.ink)
                    Spacer()
                    Switch(isOn: $store.polish)
                }
                Text(store.polish
                     ? (engine.hasLLM
                        ? "Убираю «короче», «вот», повторы и ставлю точки. Работает \(engine.llmName) прямо на Маке: без интернета, около секунды. Если не справилась, подхватывает Claude."
                        : "Убираю «короче», «вот», повторы и ставлю точки. Через Claude: плюс 2–4 секунды, нужен интернет.")
                     : "Вставляю слово в слово, сразу и без интернета.")
                    .font(TFont.sans(11)).foregroundStyle(Brand.muted).fixedSize(horizontal: false, vertical: true)
            }
            if Engine.llmModels.count > 1 {
                HStack {
                    Text("Модель на Маке").font(TFont.sans(12)).foregroundStyle(Brand.ink)
                    Spacer()
                    Menu(engine.hasLLM ? engine.llmName : "загружаю…") {
                        ForEach(Engine.llmModels, id: \.self) { m in
                            Button((m == engine.llmFolder ? "✓ " : "") + Engine.pretty(m)) { engine.switchLLM(to: m) }
                        }
                    }.fixedSize()
                }
            }
            if store.hotKey == .fn {
                Text("Если на fn открываются эмодзи: Настройки → Клавиатура → «Нажатие 🌐» → «Ничего не делать».")
                    .font(TFont.sans(11)).foregroundStyle(Brand.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var callCard: some View {
        Card {
            HStack {
                SectionLabel(text: "Звонки")
                Spacer()
                Text("Записывать сами").font(TFont.sans(11.5)).foregroundStyle(Brand.muted)
                Switch(isOn: $store.autoCalls)
            }
            switch meeting.state {
            case .idle:
                Text(store.autoCalls ? "Жду звонок в WhatsApp, Telegram, Zoom, FaceTime. Начнёшь говорить, и я сам начну записывать." : "Автозапись выключена.")
                    .font(TFont.sans(12.5)).foregroundStyle(Brand.ink).fixedSize(horizontal: false, vertical: true)
                Button("Записать вручную") { meeting.begin(app: "Встреча", auto: false) }.buttonStyle(GhostButtonStyle())
            case .recording(let app, let since, _):
                HStack(spacing: 8) {
                    Dot(color: Brand.rec)
                    Text("Пишу звонок · \(app)").font(TFont.sans(13, .semibold)).foregroundStyle(Brand.ink)
                    Spacer()
                    Text(Self.mmss(tick.timeIntervalSince(since))).font(TFont.mono(12)).foregroundStyle(Brand.muted)
                }
                Text("Ты и собеседник пишетесь отдельно, поэтому в тексте будет видно, кто что сказал. Закончится сам, когда положишь трубку.")
                    .font(TFont.sans(11.5)).foregroundStyle(Brand.muted).fixedSize(horizontal: false, vertical: true)
                Button("Остановить") { meeting.stop() }.buttonStyle(AccentButtonStyle(color: Brand.rec))
            case .processing(let app):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Расшифровываю звонок · \(app)").font(TFont.sans(12.5)).foregroundStyle(Brand.ink)
                }
            }
            if let e = meeting.lastError {
                Text(e).font(TFont.sans(11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var historyBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "Последние диктовки · клик копирует · ✎ учит")
            ForEach(store.history.prefix(4)) { h in
                if editing == h.id {
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("", text: $draft, axis: .vertical)
                            .textFieldStyle(.plain).font(TFont.sans(12)).foregroundStyle(Brand.ink)
                            .lineLimit(2...6)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Brand.color.opacity(0.6)))
                        HStack {
                            Button("Запомнить") {
                                let learned = store.learn(original: h.text, corrected: draft, id: h.id)
                                note = learned.isEmpty ? "Сохранил. Новые имена ушли в словарь." : "Запомнил: " + learned.joined(separator: ", ")
                                editing = nil; StatusItem.shared.relayout()
                            }.buttonStyle(AccentButtonStyle())
                            Button("Отмена") { editing = nil; StatusItem.shared.relayout() }.buttonStyle(GhostButtonStyle())
                            Spacer()
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        Button {
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(h.text, forType: .string)
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                Text(Self.time(h.date)).font(TFont.mono(10.5)).foregroundStyle(Brand.muted).frame(width: 36, alignment: .leading)
                                Text(h.text).font(TFont.sans(12)).foregroundStyle(Brand.ink).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Button { draft = h.text; editing = h.id; note = nil; StatusItem.shared.relayout() } label: {
                            Image(systemName: "pencil").font(.system(size: 11, weight: .semibold)).foregroundStyle(Brand.sky)
                                .frame(width: 22, height: 22).contentShape(Rectangle())
                        }.buttonStyle(.plain).help("Исправить, и Taza запомнит")
                    }
                }
            }
            if let note { Text(note).font(TFont.sans(11)).foregroundStyle(Brand.sky).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private var meetingsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "Звонки")
            ForEach(store.meetings.prefix(3), id: \.self) { u in
                HStack(spacing: 8) {
                    Image(systemName: "doc.text").foregroundStyle(Brand.sky).font(.system(size: 11))
                    Button(u.deletingPathExtension().lastPathComponent) { NSWorkspace.shared.open(u) }
                        .buttonStyle(.plain).font(TFont.sans(12)).foregroundStyle(Brand.ink).lineLimit(1)
                    Spacer()
                    if u.deletingLastPathComponent().standardizedFileURL != store.meetingsDir.standardizedFileURL {
                        Text(u.deletingLastPathComponent().lastPathComponent).font(TFont.sans(10.5)).foregroundStyle(Brand.muted)
                    }
                    if Meeting.claudePath != nil {
                        if meeting.summarizing.contains(u) { ProgressView().controlSize(.mini) }
                        else { Button("Итоги") { meeting.summarize(u) }.buttonStyle(GhostButtonStyle()) }
                    }
                }
            }
            if Meeting.claudePath != nil || engine.hasLLM {
                HStack {
                    Text("Раскладывать по папкам").font(TFont.sans(12)).foregroundStyle(Brand.ink)
                    Spacer()
                    Button("Папки") { store.openFolders() }.buttonStyle(GhostButtonStyle())
                    Switch(isOn: $store.sortCalls)
                }
                Text(store.sortCalls
                     ? (engine.hasLLM
                        ? "\(engine.llmName) на Маке читает расшифровку и кладёт звонок в Работу, Друзей, Семью или Другое. Разговор никуда не уходит."
                        : "Claude читает расшифровку и кладёт звонок в Работу, Друзей, Семью или Другое. Папки и подсказки правятся в «Папки».")
                     : "Все звонки лежат в одной папке.")
                    .font(TFont.sans(11)).foregroundStyle(Brand.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("Папка звонков") { NSWorkspace.shared.open(store.meetingsDir) }.buttonStyle(GhostButtonStyle())
            Spacer()
            Text("Автозапуск").font(TFont.sans(11.5)).foregroundStyle(Brand.muted)
            Switch(isOn: $store.launchAtLogin)
            Text("v0.3").font(TFont.mono(10.5)).foregroundStyle(Brand.muted)
            Button("Выйти") { NSApp.terminate(nil) }.buttonStyle(GhostButtonStyle())
        }
    }

    static func mmss(_ t: TimeInterval) -> String { String(format: "%02d:%02d", Int(t) / 60, Int(t) % 60) }
    static func time(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d) }
}

// MARK: - Снимок панели

@MainActor
enum Snapshot {
    /// Плашка в трёх видах: идёт звонок, расшифровка, сохранено. Файлы <путь>-1.png, -2.png, -3.png
    static func renderHUD(to base: String) {
        let m = Meeting.shared
        let states: [(Meeting.State, Meeting.Notice?)] = [
            (.recording(app: "Telegram", since: Date().addingTimeInterval(-754), auto: true), nil),
            (.processing("Telegram"), nil),
            (.idle, .saved("Звонок записан и сохранён · Telegram, 13 мин")),
        ]
        for (i, st) in states.enumerated() {
            m.state = st.0; m.notice = st.1; m.level = 0.7
            let view = HUDView().environmentObject(Dictation.shared).environmentObject(m)
                .frame(width: 420, height: 64).background(Color(white: 0.55))
            let r = ImageRenderer(content: view)
            r.scale = 2
            if let img = r.nsImage, let tiff = img.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "\(base)-\(i + 1).png"))
            }
        }
        HUD.shared.hide()
    }

    static func render(to url: URL) {
        Store.shared.history = [
            .init(date: Date(), text: "Привет! Скинул тебе макет в Figma, посмотри, пожалуйста."),
            .init(date: Date().addingTimeInterval(-600), text: "Открой Illustrator и сохрани этикетку в PDF."),
        ]
        Engine.shared.status = .ready("MLX")
        let view = PanelRoot()
            .environmentObject(Engine.shared).environmentObject(Store.shared)
            .environmentObject(Dictation.shared).environmentObject(Meeting.shared)
        let r = ImageRenderer(content: view)
        r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
        }
    }
}
