import CoreText
import SwiftUI
import UIKit

/// The terminal's font: JetBrains Mono (herdr-app's default) with Symbols Nerd
/// Font for the icons in the Unicode private use areas, then the system's
/// fallbacks (emoji). Same order as herdr-app's `fallback_icon`.
enum TerminalFont {
    static let family = "JetBrains Mono"
    static let symbols = "Symbols Nerd Font"

    /// Registers the bundled fonts once, at launch.
    static func register() {
        for name in ["JetBrainsMono-Variable", "SymbolsNerdFont-Regular"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "ttf", subdirectory: "Fonts")
                ?? Bundle.main.url(forResource: name, withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
    }

    static func uiFont(size: CGFloat) -> UIFont {
        let symbols = UIFontDescriptor(fontAttributes: [.family: symbols])
        let descriptor = UIFontDescriptor(fontAttributes: [.family: family])
            .addingAttributes([.cascadeList: [symbols]])
        return UIFont(descriptor: descriptor, size: size)
    }

    static func font(size: CGFloat) -> Font {
        Font(uiFont(size: size))
    }
}
