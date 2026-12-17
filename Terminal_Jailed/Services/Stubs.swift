import Foundation
import UIKit
import Observation

/// Lightweight stand-in for Terminal_Jailed's PiP pairing indicator (not needed in Terminal Jailed).
@MainActor
final class PeakPiPController {
    static let shared = PeakPiPController()
    private init() {}
    func startForPairing(detail: String) {}
    func updatePairingCode(_ code: String, state: String, detail: String) {}
    func stop() {}
}
