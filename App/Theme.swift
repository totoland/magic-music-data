import SwiftUI

/// NEON//CUE palette, lifted from design/neon-cue.fragment.html.
enum Neon {
    static let background = Color(hex: 0x0C0C14)
    static let titlebar = Color(hex: 0x14141E)
    static let sidebar = Color(hex: 0x11111C)
    static let surface = Color(hex: 0x12121E)
    static let pad = Color(hex: 0x171722)
    static let padHover = Color(hex: 0x222230)
    static let chip = Color(hex: 0x20202D)
    static let control = Color(hex: 0x1C1B28)

    static let border = Color(hex: 0x2E2E40)
    static let borderSoft = Color(hex: 0x272734)
    static let padBorder = Color(hex: 0x323242)
    static let controlBorder = Color(hex: 0x42404E)
    static let marker = Color(hex: 0x494659)

    static let accent = Color(hex: 0xD9FF43)
    static let accentInk = Color(hex: 0x11180A)
    static let accentSurface = Color(hex: 0x252A1B)
    static let accentBorder = Color(hex: 0x4E5631)
    static let cyan = Color(hex: 0x3BD1E2)
    static let played = Color(hex: 0xBCE735)
    static let led = Color(hex: 0x66EDC0)
    static let magenta = Color(hex: 0xEDAAFF)
    static let magentaSurface = Color(hex: 0x281D32)
    static let magentaBorder = Color(hex: 0x634373)
    static let pink = Color(hex: 0xDE5BCB)

    static let text = Color(hex: 0xEDF0F5)
    static let textStrong = Color(hex: 0xF2F3FA)
    static let muted = Color(hex: 0xA6A6B9)
    static let dim = Color(hex: 0x8C8C9E)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

extension Font {
    static func mono(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }
}

/// Size/density differences between the Mac control desk and the iPad performance pads.
struct DeckMetrics {
    let isPad: Bool
    let width: CGFloat
    /// Points the waveform gives up so stems and cue pads stay on screen without scrolling
    /// (0…`maxSqueeze`, set by `DeckView` from the space it actually has).
    var squeeze: CGFloat = 0

    var titleSize: CGFloat { width < 620 ? 34 : (isPad ? 39 : 48) }
    var waveAreaHeight: CGFloat { (isPad ? 124 : 148) - squeeze }
    var waveHeight: CGFloat { (isPad ? 70 : 87) - squeeze }
    /// The waveform never gets shorter than 40 pt.
    var maxSqueeze: CGFloat { (isPad ? 70 : 87) - 40 }
    /// Cue pads fill the row: few cues get wide pads instead of a half-empty grid. More cues than
    /// fit in one row split into two even rows (9 cues on Mac = 5 + 4, not 6 + 3).
    func cueColumns(count: Int) -> Int {
        let perRow = isPad ? (width < 620 ? 2 : 3) : (width < 760 ? 3 : 6)
        let count = max(1, count)
        if count <= perRow { return max(isPad ? perRow : 2, count) }
        let rows = Int((Double(count) / Double(perRow)).rounded(.up))
        return min(perRow, Int((Double(count) / Double(rows)).rounded(.up)))
    }
    var padMinHeight: CGFloat { isPad ? 84 : 64 }
    var transportHeight: CGFloat { isPad ? 56 : 44 }
    var horizontalPadding: CGFloat { width < 620 ? 16 : (isPad ? 28 : 24) }
    var showArt: Bool { width >= 620 }
}

/// Small "kicker" label used for section headings.
struct Kicker: View {
    let text: String
    var color: Color = Neon.muted

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .tracking(1.8)
            .foregroundStyle(color)
            .textCase(.uppercase)
    }
}

struct LED: View {
    var color: Color = Neon.led
    var body: some View {
        Circle().fill(color).frame(width: 5, height: 5)
            .shadow(color: color.opacity(0.7), radius: 3)
    }
}
