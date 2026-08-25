import Foundation

@MainActor
final class SettingsStore: ObservableObject {

    struct LanguageOption: Identifiable {
        var id: String { code }
        let code: String
        let label: String
    }

    static let sourceLanguages: [LanguageOption] = [
        LanguageOption(code: "fr-FR", label: "French"),
        LanguageOption(code: "es-ES", label: "Spanish"),
        LanguageOption(code: "it-IT", label: "Italian"),
        LanguageOption(code: "de-DE", label: "German"),
        LanguageOption(code: "pt-BR", label: "Portuguese"),
    ]

    static let targetLanguages: [LanguageOption] = [
        LanguageOption(code: "en", label: "English"),
        LanguageOption(code: "es", label: "Spanish"),
        LanguageOption(code: "fr", label: "French"),
        LanguageOption(code: "de", label: "German"),
        LanguageOption(code: "it", label: "Italian"),
        LanguageOption(code: "pt", label: "Portuguese"),
    ]

    // Fixed suite so prefs persist whether running from .app bundle or swift run.
    // nonisolated: a plain String literal is Sendable, and this needs to be
    // readable from the default-parameter expression below, which runs in a
    // nonisolated context even though the initializer itself is on @MainActor.
    private nonisolated static let productionSuiteName = "com.frenchlive.app"
    private let ud: UserDefaults

    @Published var selectedSource: AudioSourceMode {
        didSet { ud.set(selectedSource.rawValue, forKey: Keys.selectedSource) }
    }
    @Published var sourceLanguage: String {
        didSet { ud.set(sourceLanguage, forKey: Keys.sourceLanguage) }
    }
    @Published var targetLanguage: String {
        didSet { ud.set(targetLanguage, forKey: Keys.targetLanguage) }
    }
    @Published var outputFolderPath: String {
        didSet { ud.set(outputFolderPath, forKey: Keys.outputFolderPath) }
    }
    @Published var autoSaveInterval: Int {
        didSet { ud.set(autoSaveInterval, forKey: Keys.autoSaveInterval) }
    }
    #if os(iOS)
    // A plain path string isn't durable access to a user-picked folder
    // outside the app's own container on iOS — the security-scoped
    // bookmark is what actually grants access on relaunch.
    @Published var outputFolderBookmark: Data? {
        didSet { ud.set(outputFolderBookmark, forKey: Keys.outputFolderBookmark) }
    }
    #endif

    private enum Keys {
        static let selectedSource    = "selectedSource"
        static let sourceLanguage    = "sourceLanguage"
        static let targetLanguage    = "targetLanguage"
        static let outputFolderPath  = "outputFolderPath"
        static let autoSaveInterval  = "autoSaveInterval"
        #if os(iOS)
        static let outputFolderBookmark = "outputFolderBookmark"
        #endif
    }

    // Defaults to the real, disk-persisted app suite. Tests should pass an
    // isolated `UserDefaults(suiteName:)` here instead — this suite is
    // shared with the actual running app, so writing to it from a test
    // both risks cross-test pollution and clobbers the user's real settings.
    init(userDefaults: UserDefaults = UserDefaults(suiteName: SettingsStore.productionSuiteName) ?? .standard) {
        self.ud = userDefaults
        let defaultFolder = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FrenchTranscripts").path
        let rawSource = ud.string(forKey: Keys.selectedSource) ?? AudioSourceMode.both.rawValue
        selectedSource   = AudioSourceMode(rawValue: rawSource) ?? .both
        sourceLanguage   = ud.string(forKey: Keys.sourceLanguage)   ?? "fr-FR"
        targetLanguage   = ud.string(forKey: Keys.targetLanguage)   ?? "en"
        outputFolderPath = ud.string(forKey: Keys.outputFolderPath) ?? defaultFolder
        autoSaveInterval = ud.object(forKey: Keys.autoSaveInterval) as? Int ?? 0
        #if os(iOS)
        outputFolderBookmark = ud.data(forKey: Keys.outputFolderBookmark)
        #endif
    }

    // Resolves the accessible output folder URL for writing/reading
    // transcripts. On iOS, resolves the saved security-scoped bookmark,
    // falling back to the app's own Documents directory (always
    // accessible, no bookmark needed) if none has been saved yet or it
    // fails to resolve. On macOS, outputFolderPath alone is always
    // sufficient (no sandboxed bookmark requirement for user-chosen
    // folders in this app).
    func resolvedOutputFolderURL() -> URL {
        #if os(iOS)
        if let bookmark = outputFolderBookmark {
            var isStale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) {
                return url
            }
        }
        return FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FrenchTranscripts")
        #else
        return URL(fileURLWithPath: outputFolderPath)
        #endif
    }
}
