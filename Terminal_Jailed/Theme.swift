import SwiftUI

enum Theme {
    static let bg = Color(red: 0.055, green: 0.065, blue: 0.075)
    static let bgElevated = Color(red: 0.09, green: 0.105, blue: 0.12)
    static let panel = Color(red: 0.075, green: 0.09, blue: 0.105)
    static let mint = Color(red: 0.30, green: 0.92, blue: 0.68)
    static let cyan = Color(red: 0.32, green: 0.78, blue: 0.96)
    static let amber = Color(red: 1.0, green: 0.70, blue: 0.30)
    static let red = Color(red: 1.0, green: 0.36, blue: 0.34)
    static let textPrimary = Color(red: 0.93, green: 0.96, blue: 0.94)
    static let textSecondary = Color(red: 0.68, green: 0.75, blue: 0.72)
    static let textTertiary = Color(red: 0.45, green: 0.52, blue: 0.49)
    static let hairline = Color.white.opacity(0.09)
}

extension View {
    func card(radius: CGFloat = 16, padding: CGFloat = 14) -> some View {
        self
            .padding(padding)
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(Theme.panel))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(Theme.hairline, lineWidth: 1))
    }
}
