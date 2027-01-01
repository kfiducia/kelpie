import HerdrKit
import SwiftUI

/// A program's tile, as fleet and the desktop draw it: its tile colour, with its glyph in its
/// colour (a picture icon as it is), or its initial when Kelpie has no icon for it.
struct ProgramTile: View {
    let program: Programs.Entry
    var size: CGFloat = 22
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(Color(hex: program.tile))
            .overlay {
                if let icon = program.icon {
                    Image("Programs/" + icon)
                        .resizable()
                        .renderingMode(program.tint ? .template : .original)
                        .scaledToFit()
                        .foregroundStyle(Color(hex: program.color))
                        .padding(size * 0.2)
                } else {
                    Text(program.initial)
                        .font(.system(size: size * 0.55, weight: .bold, design: .rounded))
                        .foregroundStyle(Color(hex: program.color))
                }
            }
            // Most tiles are near-black: an edge keeps them apart from a dark list.
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .strokeBorder(Color.primary.opacity(scheme == .dark ? 0.18 : 0.06), lineWidth: 0.5)
            }
            .frame(width: size, height: size)
            .accessibilityElement()
            .accessibilityLabel(program.name)
            .accessibilityAddTraits(.isImage)
    }
}

/// A session's title with its program's tile in front (a shell has none).
struct ProgramTitle: View {
    let terminal: Terminal

    var body: some View {
        HStack(spacing: 6) {
            if let program = Programs.program(for: terminal) {
                ProgramTile(program: program, size: 18)
            }
            Text(terminal.displayName).font(.headline).lineLimit(1)
        }
    }
}

extension Color {
    /// `#rrggbb`; grey for anything else.
    init(hex: String) {
        if let c = Programs.rgb(hex) {
            self.init(red: c.red, green: c.green, blue: c.blue)
        } else {
            self.init(white: 0.5)
        }
    }
}
