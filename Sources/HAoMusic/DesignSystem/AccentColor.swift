import SwiftUI

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Hex colors for the customizable accent (chen 2026-12-02: 设置 → 外观 →
/// 强调色). Pure value logic — no singletons — so tests cover it directly.
extension Color {
    /// Parses "#RRGGBB" or "RRGGBB". Anything else (wrong length,
    /// non-hex digits) is nil.
    init?(hex: String) {
        var value = hex
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, let rgb = UInt64(value, radix: 16) else { return nil }
        self.init(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }

    /// "#RRGGBB", uppercase.
    func toHexString() -> String {
        let c = resolvedComponents
        return String(
            format: "#%02X%02X%02X",
            Int((c.r * 255).rounded()),
            Int((c.g * 255).rounded()),
            Int((c.b * 255).rounded())
        )
    }

    private var resolvedComponents: (r: Double, g: Double, b: Double) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        #if os(macOS)
        NSColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        #else
        UIColor(self).getRed(&r, green: &g, blue: &b, alpha: &a)
        #endif
        return (Double(r), Double(g), Double(b))
    }

    /// Darkens toward black by `amount` (0...1, clamped).
    func darker(by amount: Double) -> Color {
        let c = resolvedComponents
        let f = max(0, min(1, 1 - amount))
        return Color(red: c.r * f, green: c.g * f, blue: c.b * f)
    }

    /// Lightens toward white by `amount` (0...1, clamped).
    func lighter(by amount: Double) -> Color {
        let c = resolvedComponents
        let f = max(0, min(1, amount))
        return Color(
            red: c.r + (1 - c.r) * f,
            green: c.g + (1 - c.g) * f,
            blue: c.b + (1 - c.b) * f
        )
    }
}
