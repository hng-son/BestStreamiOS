import SwiftUI

enum CPTheme {
    static let bg = Color(hex: 0x111214)
    static let surface = Color(hex: 0x1A1C20)
    static let elevated = Color(hex: 0x24272D)
    static let pressed = Color(hex: 0x2F333B)
    static let border = Color(hex: 0x2E323A)
    static let text = Color(hex: 0xF2F3F5)
    static let textSub = Color(hex: 0x9A9FA8)
    static let accent = Color(hex: 0xE8EAED)
    static let accentFg = Color(hex: 0x111214)

    static let ok = Color(hex: 0x30D158)
    static let warn = Color(hex: 0xFF9F0A)
    static let err = Color(hex: 0xFF453A)

    static let accountDots: [Color] = [
        Color(hex: 0xE8EAED),
        Color(hex: 0x8E99B0),
        Color(hex: 0x64B587),
        Color(hex: 0xD4A559),
        Color(hex: 0xB985A8),
        Color(hex: 0x7FA2D4),
        Color(hex: 0x6BB3AD),
        Color(hex: 0xCC8B6B)
    ]

    static func accountDot(_ index: Int) -> Color {
        let count = accountDots.count
        let idx = ((index % count) + count) % count
        return accountDots[idx]
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}
