import Foundation
import Testing
@testable import FrenchLiveCore

@Suite struct SettingsStoreTests {

    @Test func testSourceLanguagesNonEmpty() {
        #expect(!SettingsStore.sourceLanguages.isEmpty)
    }

    @Test func testTargetLanguagesNonEmpty() {
        #expect(!SettingsStore.targetLanguages.isEmpty)
    }

    @Test func testSourceLanguagesContainsFrench() {
        #expect(SettingsStore.sourceLanguages.contains { $0.code == "fr-FR" })
    }

    @Test func testTargetLanguagesContainsEnglish() {
        #expect(SettingsStore.targetLanguages.contains { $0.code == "en" })
    }

    @Test func testSourceLanguagesHaveNonEmptyLabels() {
        for lang in SettingsStore.sourceLanguages {
            #expect(!lang.label.isEmpty)
        }
    }

    @Test func testTargetLanguagesHaveNonEmptyLabels() {
        for lang in SettingsStore.targetLanguages {
            #expect(!lang.label.isEmpty)
        }
    }

    // Isolated per-test suite so these never touch the real, disk-persisted
    // com.frenchlive.app domain — that domain is shared with the actual
    // running app, so writing to it here would both leak state across test
    // runs and clobber the user's real saved settings.
    private static func isolatedUserDefaults() -> (UserDefaults, cleanup: () -> Void) {
        let suiteName = "com.frenchlive.app.tests.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suiteName)!
        return (ud, { ud.removePersistentDomain(forName: suiteName) })
    }

    @Test func testSourceLanguagePersistedToUserDefaults() async {
        await MainActor.run {
            let (ud, cleanup) = Self.isolatedUserDefaults()
            defer { cleanup() }
            let store = SettingsStore(userDefaults: ud)
            store.sourceLanguage = "de-DE"
            #expect(ud.string(forKey: "sourceLanguage") == "de-DE")
        }
    }

    @Test func testAutoSaveIntervalPersistedToUserDefaults() async {
        await MainActor.run {
            let (ud, cleanup) = Self.isolatedUserDefaults()
            defer { cleanup() }
            let store = SettingsStore(userDefaults: ud)
            store.autoSaveInterval = 10
            #expect(ud.integer(forKey: "autoSaveInterval") == 10)
        }
    }

    @Test func testResolvedOutputFolderURLMatchesPathOnMacOS() async {
        await MainActor.run {
            let (ud, cleanup) = Self.isolatedUserDefaults()
            defer { cleanup() }
            let store = SettingsStore(userDefaults: ud)
            store.outputFolderPath = "/tmp/SomeFolder"
            #expect(store.resolvedOutputFolderURL() == URL(fileURLWithPath: "/tmp/SomeFolder"))
        }
    }
}
