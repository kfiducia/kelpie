import CoreImage
import Foundation

/// A QR code as modules (true: dark), made by CoreImage's `CIQRCodeGenerator`: no dependency
/// beyond the system. The generator draws one pixel per module with a one-module margin; the
/// margin is trimmed here, so the caller chooses the quiet zone.
public enum QRMatrix {
    /// Low error correction keeps a ~400-character code to a version a terminal can draw in
    /// about 70 columns; the code is read off a screen, not a crumpled label.
    public static func make(_ text: String, correction: String = "L") throws -> [[Bool]] {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { throw PairRefusal("CoreImage has no QR generator") }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue(correction, forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage else { throw PairRefusal("The code is too long for a QR code") }
        let width = Int(image.extent.width), height = Int(image.extent.height)
        guard width > 0, height > 0 else { throw PairRefusal("The QR generator returned an empty image") }
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        CIContext(options: [.useSoftwareRenderer: true]).render(
            image, toBitmap: &pixels, rowBytes: width * 4, bounds: image.extent, format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB())
        let rows = (0..<height).map { y in (0..<width).map { x in pixels[(y * width + x) * 4] < 128 } }
        return trim(rows)
    }

    /// Drops all-light rows and columns around the symbol.
    static func trim(_ rows: [[Bool]]) -> [[Bool]] {
        guard let top = rows.firstIndex(where: { $0.contains(true) }),
              let bottom = rows.lastIndex(where: { $0.contains(true) }) else { return [] }
        let width = rows[0].count
        let columns = (0..<width).filter { x in rows.contains { $0[x] } }
        guard let left = columns.first, let right = columns.last else { return [] }
        return rows[top...bottom].map { Array($0[left...right]) }
    }
}

/// Draws a QR matrix in a terminal with half blocks: each character cell holds two modules, one
/// above the other, so the symbol comes out about square. Colours are set explicitly (black on
/// white), so it reads the same in a dark or a light terminal theme.
public enum HalfBlock {
    public static let dark = "\u{1B}[38;5;16m\u{1B}[48;5;231m"
    public static let reset = "\u{1B}[0m"

    /// One string per terminal row, `quiet` light modules around the symbol. With `colour`
    /// false the light modules are spaces and dark ones the blocks, for tests and plain output.
    public static func render(_ matrix: [[Bool]], quiet: Int = 2, colour: Bool = true) -> [String] {
        let size = matrix.count
        let width = (matrix.first?.count ?? 0) + 2 * quiet
        func module(_ x: Int, _ y: Int) -> Bool {
            let mx = x - quiet, my = y - quiet
            guard my >= 0, my < size, mx >= 0, mx < matrix[my].count else { return false }
            return matrix[my][mx]
        }
        let height = size + 2 * quiet
        var lines: [String] = []
        var y = 0
        while y < height {
            var line = colour ? dark : ""
            for x in 0..<width {
                switch (module(x, y), y + 1 < height && module(x, y + 1)) {
                case (true, true): line += "\u{2588}"
                case (true, false): line += "\u{2580}"
                case (false, true): line += "\u{2584}"
                case (false, false): line += " "
                }
            }
            if colour { line += reset }
            lines.append(line)
            y += 2
        }
        return lines
    }

    /// The columns a rendering takes.
    public static func width(_ matrix: [[Bool]], quiet: Int) -> Int { (matrix.first?.count ?? 0) + 2 * quiet }
    /// The rows a rendering takes.
    public static func height(_ matrix: [[Bool]], quiet: Int) -> Int { (matrix.count + 2 * quiet + 1) / 2 }
}
