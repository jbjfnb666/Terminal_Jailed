import SwiftUI
import UIKit

@main
struct TerminalJailedApp: App {
    @State private var app = AppState()

    init() {
        L10n.install()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .preferredColorScheme(.dark)
                .tint(Theme.mint)
        }
    }
}
