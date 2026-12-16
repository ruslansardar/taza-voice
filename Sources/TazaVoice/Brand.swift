import SwiftUI
import AppKit

/// Фирменный стиль из TazaMac: голубой → синий, тёмная панель, шрифты Medeo
enum Brand {
    static let color = Color(red: 0.18, green: 0.42, blue: 1.0)          // #2E6BFF
    static let deep  = Color(red: 0.07, green: 0.22, blue: 1.0)          // #1238FF
    static let sky   = Color(red: 0.62, green: 0.93, blue: 1.0)          // #9EEDFF
    static let rec   = Color(red: 1.0, green: 0.33, blue: 0.36)          // запись
    static let gradient = LinearGradient(colors: [sky, Color(red: 0.24, green: 0.55, blue: 1.0), deep],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
    static let cell  = Color.white.opacity(0.045)
    static let line  = Color.white.opacity(0.08)
    static let ink   = Color.white.opacity(0.92)
    static let muted = Color.white.opacity(0.5)
}

enum TFont {
    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom("MedeoSans-Regular", size: size).weight(weight)
    }
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .custom("MedeoMono-Regular", size: size).weight(weight)
    }
}

/// Знак Taza Voice: скруглённый квадрат с градиентом и волной
struct LogoMark: View {
    var size: CGFloat = 26
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(Brand.gradient)
            .frame(width: size, height: size)
            .overlay(Image(systemName: "waveform").font(.system(size: size * 0.5, weight: .bold)).foregroundStyle(.white))
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Brand.cell))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Brand.line))
    }
}

struct AccentButtonStyle: ButtonStyle {
    var color: Color = Brand.color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(TFont.sans(12.5, .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(color))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Rectangle())
    }
}

struct GhostButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(TFont.sans(12, .medium))
            .foregroundStyle(Brand.ink)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.white.opacity(configuration.isPressed ? 0.14 : 0.08)))
            .contentShape(Rectangle())
    }
}

/// Подпись раздела: моно, капсом, приглушённая
struct SectionLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(TFont.mono(10.5)).tracking(0.8).foregroundStyle(Brand.muted)
    }
}

struct Dot: View {
    let color: Color
    var body: some View { Circle().fill(color).frame(width: 7, height: 7) }
}

final class FirstClickHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Переключатель клавиши диктовки в стиле панели
struct Segmented: View {
    @Binding var selection: Store.HotKey
    var body: some View {
        HStack(spacing: 2) {
            ForEach(Store.HotKey.allCases, id: \.self) { k in
                Button { selection = k } label: {
                    Text(k.title).font(TFont.sans(11.5, .medium))
                        .foregroundStyle(selection == k ? .white : Brand.muted)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(selection == k ? Brand.color : .clear))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.white.opacity(0.06)))
    }
}

struct Switch: View {
    @Binding var isOn: Bool
    var body: some View {
        Button { withAnimation(.easeOut(duration: 0.15)) { isOn.toggle() } } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? Brand.color : Color.white.opacity(0.14)).frame(width: 30, height: 18)
                Circle().fill(.white).frame(width: 14, height: 14).padding(2)
            }
        }.buttonStyle(.plain)
    }
}
