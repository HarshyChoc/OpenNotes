import SwiftUI
import UIKit

/// Shared visual language for OpenNotes' document focused interface.
/// Colors are resolved from the current appearance so controls retain contrast
/// when the person chooses Light, Dark, or Auto in Settings.
enum OpenNotesStyle {
    static func background(_ scheme: ColorScheme) -> Color { canvas(scheme) }

    static func canvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x212121) : Color(hex: 0xF5F3EE)
    }

    static func surface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x292929) : Color(hex: 0xFFFFFF)
    }

    static func raisedSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x303030) : Color(hex: 0xEEECE6)
    }

    static func primaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xF4F1EA) : Color(hex: 0x24231F)
    }

    static func secondaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xB8B5AE) : Color(hex: 0x6A6861)
    }

    static let accent = Color(hex: 0xB4BF57)
    static func accentText(_ scheme: ColorScheme) -> Color { scheme == .dark ? accent : Color(hex: 0x526118) }
    static let separator = Color.gray.opacity(0.22)

    static func editorial(_ size: CGFloat) -> Font {
        let descriptor = UIFont.systemFont(ofSize: size).fontDescriptor
        let font = UIFont(descriptor: descriptor.withDesign(.serif) ?? descriptor, size: size)
        return Font(UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: font))
    }

    static func sectionTitle(_ size: CGFloat = 15) -> Font {
        Font(UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: size, weight: .semibold)))
    }

    static func metadata(_ size: CGFloat = 13) -> Font {
        Font(UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .systemFont(ofSize: size)))
    }
}

extension Color {
    fileprivate init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

struct OpenNotesCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(OpenNotesStyle.surface(colorScheme), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(OpenNotesStyle.separator, lineWidth: 0.7))
    }
}

struct OpenNotesPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(OpenNotesStyle.sectionTitle(16))
            .foregroundStyle(Color(hex: 0x202119))
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(OpenNotesStyle.accent.opacity(configuration.isPressed ? 0.78 : 1), in: Capsule())
            .opacity(isEnabled ? 1 : 0.5)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct OpenNotesQuietButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(OpenNotesStyle.primaryText(colorScheme))
            .background(OpenNotesStyle.raisedSurface(colorScheme).opacity(configuration.isPressed ? 0.7 : 1), in: Capsule())
            .contentShape(Capsule())
    }
}
