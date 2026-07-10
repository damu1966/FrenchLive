import Foundation

enum SessionState: Equatable {
    case idle
    case recording
    case paused
    case stopping
}

enum AudioSourceMode: String, CaseIterable {
    case mic    = "Mic Only"
    case system = "System Audio"
    case both   = "Mic + System Audio"

    // System audio capture (ScreenCaptureKit) has no iOS equivalent — Phase 1
    // of the iOS port is mic-only, so iOS only ever offers .mic here.
    static var availableCases: [AudioSourceMode] {
        #if os(macOS)
        return allCases
        #else
        return [.mic]
        #endif
    }
}
