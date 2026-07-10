# Port FrenchLive to iOS (Phase 1: mic-only) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Get FrenchLive's mic-based live transcription + translation running on the user's iPhone, sideloaded via Xcode with a personal (free) Apple ID.

**Architecture:** `FrenchLiveCore` becomes a cross-platform Swift package (`.macOS` + `.iOS`); every macOS-only file/branch (`ScreenCaptureKit`, `AppKit` window chrome, `NSOpenPanel`, `HSplitView`/`NSPasteboard` History UI) is gated behind `#if os(macOS)`, with iOS-specific replacements added only where Phase 1 needs them (a `UIDocumentPickerViewController`-based folder picker with security-scoped bookmarks, `AVAudioSession` activation). A new, separate Xcode project (`FrenchLiveiOS.xcodeproj`) adds `FrenchLiveCore` as a local package dependency and supplies its own minimal iOS app entry point.

**Tech Stack:** Swift 5.9, SwiftUI, Speech framework, AVFoundation, Xcode (full IDE, not just Command Line Tools — must be installed by the user before Task 10).

## Global Constraints

- Spec: `docs/superpowers/specs/2026-07-10-ios-port-phase1-design.md`
- iOS platform floor: `.iOS(.v17)`.
- System audio (ScreenCaptureKit) is explicitly out of scope — mic-only for this phase. The `AudioSourceMode` picker only ever offers "Mic Only" on iOS.
- History viewer and "Open Folder" are hidden on iOS this phase (their macOS implementations use `HSplitView`/`NSPasteboard`/`.onDeleteCommand`/`NSWorkspace`, none of which exist on iOS) — not ported now, deferred to a follow-up.
- Distribution is sideload-only via a personal (free) Apple ID — no paid Developer Program account, no TestFlight, no App Store submission.
- Existing macOS build/test tooling (`Resources/build-app.sh`, `Resources/test.sh`, `Package.swift`'s `FrenchLive` executable target) must keep working unchanged throughout.
- Reuse `FrenchLiveCore`'s existing recognition/translation/session logic as-is wherever it has no macOS dependency — no rewrites, no refactors beyond what's needed for the platform split.
- This machine currently has only Xcode Command Line Tools installed, not full Xcode — Tasks 1-9 are verified via `swift build`/`swift test` on macOS only; Tasks 10-13 require the user to install Xcode and are executed by hand (no CLI verification available in this environment).

---

### Task 1: `Package.swift` — add iOS platform + conditional `ScreenCaptureKit` linking

**Files:**
- Modify: `Package.swift`

**Interfaces:** none — this is a manifest-only change with no Swift symbols consumed by other tasks.

- [ ] **Step 1: Add the iOS platform and make `ScreenCaptureKit` macOS-only**

Replace:

```swift
let package = Package(
    name: "FrenchLive",
    platforms: [.macOS(.v13)],
```

with:

```swift
let package = Package(
    name: "FrenchLive",
    platforms: [.macOS(.v13), .iOS(.v17)],
```

Replace:

```swift
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Translation"),
                .linkedFramework("_Translation_SwiftUI"),
            ]
```

with:

```swift
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("ScreenCaptureKit", .when(platforms: [.macOS])),
                .linkedFramework("Translation"),
                .linkedFramework("_Translation_SwiftUI"),
            ]
```

- [ ] **Step 2: Verify the macOS build still succeeds**

Run: `swift build 2>&1 | tail -20`
Expected: `Build complete!` — this only proves the manifest is valid; it does not compile for iOS (that happens in Task 12 via Xcode, since plain `swift build` on this machine has no iOS SDK access).

- [ ] **Step 3: Commit**

```bash
git add Package.swift
git commit -m "$(cat <<'EOF'
Add iOS platform target to Package.swift

Makes ScreenCaptureKit linking macOS-only via .when(platforms:) since
it has no iOS equivalent — system audio capture stays macOS-only.
EOF
)"
```

---

### Task 2: Gate `ScreenCaptureEngine.swift` to macOS only

**Files:**
- Modify: `Sources/FrenchLiveCore/Audio/ScreenCaptureEngine.swift`

**Interfaces:** none — `ScreenCaptureEngine` becomes unavailable to iOS callers; Task 3 updates the one caller (`SessionManager`) accordingly.

- [ ] **Step 1: Wrap the entire file body in `#if os(macOS)`**

Replace line 1-2:

```swift
// Sources/FrenchLiveCore/Audio/ScreenCaptureEngine.swift
import ScreenCaptureKit
```

with:

```swift
// Sources/FrenchLiveCore/Audio/ScreenCaptureEngine.swift
#if os(macOS)
import ScreenCaptureKit
```

Add `#endif` as the new final line of the file, after the closing `}` of the `private extension CMSampleBuffer` block.

- [ ] **Step 2: Verify the macOS build still succeeds**

Run: `swift build 2>&1 | tail -20`
Expected: `Build complete!` (macOS still compiles the whole file, since `#if os(macOS)` is true when building on macOS).

- [ ] **Step 3: Commit**

```bash
git add Sources/FrenchLiveCore/Audio/ScreenCaptureEngine.swift
git commit -m "Gate ScreenCaptureEngine.swift to macOS only"
```

---

### Task 3: Gate system/both audio source availability to macOS

**Files:**
- Modify: `Sources/FrenchLiveCore/Session/SessionState.swift`
- Modify: `Sources/FrenchLiveCore/ContentView.swift:61-65` (source picker only)
- Modify: `Sources/FrenchLiveCore/Session/SessionManager.swift` (5 spots — property + 4 usages)

**Interfaces:**
- Produces: `AudioSourceMode.availableCases: [AudioSourceMode]` (static computed property) — `.mic` only on iOS, all cases on macOS. Consumed by `ContentView`'s source picker.

- [ ] **Step 1: Add `AudioSourceMode.availableCases`**

In `Sources/FrenchLiveCore/Session/SessionState.swift`, replace:

```swift
enum AudioSourceMode: String, CaseIterable {
    case mic    = "Mic Only"
    case system = "System Audio"
    case both   = "Mic + System Audio"
}
```

with:

```swift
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
```

- [ ] **Step 2: Use `availableCases` in the source picker**

In `Sources/FrenchLiveCore/ContentView.swift`, replace:

```swift
            Picker("", selection: $settings.selectedSource) {
                ForEach(AudioSourceMode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
```

with:

```swift
            Picker("", selection: $settings.selectedSource) {
                ForEach(AudioSourceMode.availableCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
```

- [ ] **Step 3: Gate `captureEngine` and its 4 usages in `SessionManager.swift`**

Replace:

```swift
    private let micEngine = MicEngine()
    private let captureEngine = ScreenCaptureEngine()
    private let micRecognizer = SpeechRecognizer()
```

with:

```swift
    private let micEngine = MicEngine()
    #if os(macOS)
    private let captureEngine = ScreenCaptureEngine()
    #endif
    private let micRecognizer = SpeechRecognizer()
```

In `start()`, replace:

```swift
        if selectedSource == .system || selectedSource == .both {
            captureEngine.onBuffer = { [weak self] buffer in
                self?.systemRecognizer.appendBuffer(buffer)
            }
            do {
                try await captureEngine.start()
                systemRecognizer.start(locale: locale)
            } catch {
                print("FrenchLive: ScreenCaptureEngine failed to start: \(error)")
            }
        }
    }

    func pause() async {
        guard state == .recording else { return }
        micEngine.stop()
        micRecognizer.stop()
        await captureEngine.stop()
        systemRecognizer.stop()
```

with:

```swift
        #if os(macOS)
        if selectedSource == .system || selectedSource == .both {
            captureEngine.onBuffer = { [weak self] buffer in
                self?.systemRecognizer.appendBuffer(buffer)
            }
            do {
                try await captureEngine.start()
                systemRecognizer.start(locale: locale)
            } catch {
                print("FrenchLive: ScreenCaptureEngine failed to start: \(error)")
            }
        }
        #endif
    }

    func pause() async {
        guard state == .recording else { return }
        micEngine.stop()
        micRecognizer.stop()
        #if os(macOS)
        await captureEngine.stop()
        #endif
        systemRecognizer.stop()
```

In `resume()`, replace:

```swift
        if selectedSource == .system || selectedSource == .both {
            captureEngine.onBuffer = { [weak self] buffer in
                self?.systemRecognizer.appendBuffer(buffer)
            }
            do {
                try await captureEngine.start()
                systemRecognizer.start(locale: locale)
            } catch {
                print("FrenchLive: ScreenCaptureEngine failed to resume: \(error)")
            }
        }
    }
```

with:

```swift
        #if os(macOS)
        if selectedSource == .system || selectedSource == .both {
            captureEngine.onBuffer = { [weak self] buffer in
                self?.systemRecognizer.appendBuffer(buffer)
            }
            do {
                try await captureEngine.start()
                systemRecognizer.start(locale: locale)
            } catch {
                print("FrenchLive: ScreenCaptureEngine failed to resume: \(error)")
            }
        }
        #endif
    }
```

In `stop()`, replace:

```swift
        if wasRecording {
            micEngine.stop()
            micRecognizer.stop()
            await captureEngine.stop()
            systemRecognizer.stop()
        }
```

with:

```swift
        if wasRecording {
            micEngine.stop()
            micRecognizer.stop()
            #if os(macOS)
            await captureEngine.stop()
            #endif
            systemRecognizer.stop()
        }
```

- [ ] **Step 4: Verify macOS build and tests still pass**

Run: `swift build 2>&1 | tail -20`
Expected: `Build complete!`

Run: `bash Resources/test.sh 2>&1 | tail -20`
Expected: same 3 pre-existing failures as before this plan (`testDefaultSourceIsBoth`, `testAutoSaveIntervalPersistedToUserDefaults`, `testSourceLanguagePersistedToUserDefaults` — all pre-existing `UserDefaults`-suite test bugs unrelated to this change), no new failures.

- [ ] **Step 5: Commit**

```bash
git add Sources/FrenchLiveCore/Session/SessionState.swift Sources/FrenchLiveCore/ContentView.swift Sources/FrenchLiveCore/Session/SessionManager.swift
git commit -m "$(cat <<'EOF'
Gate system/both audio source to macOS only

iOS has no ScreenCaptureKit equivalent. AudioSourceMode.availableCases
restricts the source picker to .mic on iOS; SessionManager's
captureEngine property and its 4 usage sites are now #if os(macOS).
EOF
)"
```

---

### Task 4: Gate AppKit-only `ContentView` chrome + gate `HistorySheet.swift` to macOS

**Files:**
- Modify: `Sources/FrenchLiveCore/ContentView.swift` (window pin, History, Open Folder)
- Modify: `Sources/FrenchLiveCore/History/HistorySheet.swift`

**Interfaces:** none — `HistorySheet` becomes unavailable to iOS callers; its one call site (in `ContentView`) is gated in this same task.

- [ ] **Step 1: Gate `HistorySheet.swift` entirely to macOS**

In `Sources/FrenchLiveCore/History/HistorySheet.swift`, replace line 1:

```swift
import SwiftUI
```

with:

```swift
#if os(macOS)
import SwiftUI
```

Add `#endif` as the new final line of the file (after the closing `}` of the `struct HistorySheet` — check whether there's trailing content after it first; if the file ends right after `HistorySheet`'s closing brace, append `#endif` there).

- [ ] **Step 2: Gate the `alwaysOnTop` state and window-pin modifier in `ContentView.swift`**

Replace:

```swift
    @State private var showingSettings = false
    @State private var showingHistory = false
    @State private var alwaysOnTop = false
```

with:

```swift
    @State private var showingSettings = false
    #if os(macOS)
    @State private var showingHistory = false
    @State private var alwaysOnTop = false
    #endif
```

Replace:

```swift
        .frame(minWidth: 520, minHeight: 420)
        .background(WindowLevelAccessor(isFloating: $alwaysOnTop))
        .sheet(isPresented: $showingSettings) {
            SettingsSheet(settings: settings)
        }
        .sheet(isPresented: $showingHistory) {
            HistorySheet(folderPath: settings.outputFolderPath)
        }
```

with:

```swift
        .frame(minWidth: 520, minHeight: 420)
        #if os(macOS)
        .background(WindowLevelAccessor(isFloating: $alwaysOnTop))
        #endif
        .sheet(isPresented: $showingSettings) {
            SettingsSheet(settings: settings)
        }
        #if os(macOS)
        .sheet(isPresented: $showingHistory) {
            HistorySheet(folderPath: settings.outputFolderPath)
        }
        #endif
```

- [ ] **Step 3: Gate the "Open Folder", "History", and pin buttons**

Replace:

```swift
            Button("Open Folder") { openTranscriptsFolder() }

            Button("History") { showingHistory = true }

            Button { alwaysOnTop.toggle() } label: {
                Image(systemName: alwaysOnTop ? "pin.fill" : "pin")
            }
            .help(alwaysOnTop ? "Disable always on top" : "Keep window on top of other apps")

            Button { showingSettings = true } label: {
```

with:

```swift
            #if os(macOS)
            Button("Open Folder") { openTranscriptsFolder() }

            Button("History") { showingHistory = true }

            Button { alwaysOnTop.toggle() } label: {
                Image(systemName: alwaysOnTop ? "pin.fill" : "pin")
            }
            .help(alwaysOnTop ? "Disable always on top" : "Keep window on top of other apps")
            #endif

            Button { showingSettings = true } label: {
```

- [ ] **Step 4: Gate `openTranscriptsFolder()` and `WindowLevelAccessor`**

Replace:

```swift
    private func openTranscriptsFolder() {
        let folder = URL(fileURLWithPath: settings.outputFolderPath)
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(folder)
    }
}

// MARK: - Window level

// SwiftUI's WindowGroup exposes no window-level API, so this reaches into
// AppKit via the hosting NSView to keep the window floating above others.
private struct WindowLevelAccessor: NSViewRepresentable {
    @Binding var isFloating: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { apply(to: view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { apply(to: nsView.window) }
    }

    private func apply(to window: NSWindow?) {
        window?.level = isFloating ? .floating : .normal
    }
}
```

with:

```swift
    #if os(macOS)
    private func openTranscriptsFolder() {
        let folder = URL(fileURLWithPath: settings.outputFolderPath)
        let fm = FileManager.default
        if !fm.fileExists(atPath: folder.path) {
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(folder)
    }
    #endif
}

#if os(macOS)
// MARK: - Window level

// SwiftUI's WindowGroup exposes no window-level API, so this reaches into
// AppKit via the hosting NSView to keep the window floating above others.
private struct WindowLevelAccessor: NSViewRepresentable {
    @Binding var isFloating: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { apply(to: view.window) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { apply(to: nsView.window) }
    }

    private func apply(to window: NSWindow?) {
        window?.level = isFloating ? .floating : .normal
    }
}
#endif
```

- [ ] **Step 5: Verify macOS build and tests still pass**

Run: `swift build 2>&1 | tail -20`
Expected: `Build complete!`

Run: `bash Resources/test.sh 2>&1 | tail -20`
Expected: same 3 pre-existing failures only, no new ones.

- [ ] **Step 6: Commit**

```bash
git add Sources/FrenchLiveCore/ContentView.swift Sources/FrenchLiveCore/History/HistorySheet.swift
git commit -m "$(cat <<'EOF'
Gate AppKit-only ContentView chrome and HistorySheet to macOS

HistorySheet.swift (HSplitView, NSPasteboard, .onDeleteCommand) and
openTranscriptsFolder() (NSWorkspace) have no iOS equivalent used here
— hidden on iOS for Phase 1 rather than ported now. Transcripts still
auto-save to disk and remain browsable via the Files app on iOS.
EOF
)"
```

---

### Task 5: `SettingsStore` — add `outputFolderBookmark` + `resolvedOutputFolderURL()`

**Files:**
- Modify: `Sources/FrenchLiveCore/Settings/SettingsStore.swift`
- Test: `Tests/FrenchLiveTests/SettingsStoreTests.swift`

**Interfaces:**
- Produces: `SettingsStore.outputFolderBookmark: Data?` (iOS-only `@Published` property), `SettingsStore.resolvedOutputFolderURL() -> URL`. Consumed by Task 6 (folder picker writes the bookmark) and Task 7 (`TranscriptFileWriter`/`SessionManager` read the resolved URL).

- [ ] **Step 1: Add the iOS-only bookmark property and its persistence key**

Replace:

```swift
    @Published var outputFolderPath: String {
        didSet { Self.ud.set(outputFolderPath, forKey: Keys.outputFolderPath) }
    }
    @Published var autoSaveInterval: Int {
        didSet { Self.ud.set(autoSaveInterval, forKey: Keys.autoSaveInterval) }
    }

    private enum Keys {
        static let selectedSource    = "selectedSource"
        static let sourceLanguage    = "sourceLanguage"
        static let targetLanguage    = "targetLanguage"
        static let outputFolderPath  = "outputFolderPath"
        static let autoSaveInterval  = "autoSaveInterval"
    }
```

with:

```swift
    @Published var outputFolderPath: String {
        didSet { Self.ud.set(outputFolderPath, forKey: Keys.outputFolderPath) }
    }
    @Published var autoSaveInterval: Int {
        didSet { Self.ud.set(autoSaveInterval, forKey: Keys.autoSaveInterval) }
    }
    #if os(iOS)
    // A plain path string isn't durable access to a user-picked folder
    // outside the app's own container on iOS — the security-scoped
    // bookmark is what actually grants access on relaunch.
    @Published var outputFolderBookmark: Data? {
        didSet { Self.ud.set(outputFolderBookmark, forKey: Keys.outputFolderBookmark) }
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
```

- [ ] **Step 2: Load the bookmark in `init()`**

Replace:

```swift
        outputFolderPath = ud.string(forKey: Keys.outputFolderPath) ?? defaultFolder
        autoSaveInterval = ud.object(forKey: Keys.autoSaveInterval) as? Int ?? 0
    }
}
```

with:

```swift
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
```

- [ ] **Step 3: Write a test for the macOS branch of `resolvedOutputFolderURL()`**

In `Tests/FrenchLiveTests/SettingsStoreTests.swift`, add:

```swift
    @Test func testResolvedOutputFolderURLMatchesPathOnMacOS() async {
        await MainActor.run {
            let store = SettingsStore()
            store.outputFolderPath = "/tmp/SomeFolder"
            #expect(store.resolvedOutputFolderURL() == URL(fileURLWithPath: "/tmp/SomeFolder"))
        }
    }
```

(The `#if os(iOS)` bookmark-resolution branch can't be exercised by this macOS-only test target — same constraint as the project's existing `SFSpeechRecognizer`-dependent code, verified manually on-device in Task 13 instead.)

- [ ] **Step 4: Run the test**

Run: `bash Resources/test.sh --filter SettingsStoreTests 2>&1 | tail -20`
Expected: `testResolvedOutputFolderURLMatchesPathOnMacOS` PASSES. (The two pre-existing `UserDefaults`-suite test bugs in this same suite will still fail — unrelated, unchanged by this task.)

- [ ] **Step 5: Commit**

```bash
git add Sources/FrenchLiveCore/Settings/SettingsStore.swift Tests/FrenchLiveTests/SettingsStoreTests.swift
git commit -m "$(cat <<'EOF'
Add outputFolderBookmark and resolvedOutputFolderURL() to SettingsStore

iOS needs a security-scoped bookmark (not just a path string) to keep
write access to a user-picked folder across launches. macOS keeps
using outputFolderPath directly, unchanged.
EOF
)"
```

---

### Task 6: iOS folder picker in `SettingsSheet.swift`

**Files:**
- Modify: `Sources/FrenchLiveCore/Settings/SettingsSheet.swift`

**Interfaces:**
- Consumes: `SettingsStore.outputFolderBookmark` (Task 5).
- Produces: nothing consumed elsewhere — this is a leaf UI change.

No automated test: `UIDocumentPickerViewController` presentation isn't testable without a real device/simulator UI session, consistent with this project's existing pattern for UIKit/AppKit-dependent code (`NSOpenPanel` above it has no test either). Verified manually in Task 13.

- [ ] **Step 1: Add iOS imports and picker-presentation state**

Replace:

```swift
// Sources/FrenchLiveCore/Settings/SettingsSheet.swift
import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
```

with:

```swift
// Sources/FrenchLiveCore/Settings/SettingsSheet.swift
import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#endif

struct SettingsSheet: View {
    @ObservedObject var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var showingFolderPicker = false
    #endif
```

- [ ] **Step 2: Present the picker sheet on iOS**

Replace:

```swift
            .formStyle(.grouped)
        }
        .frame(width: 380)
    }
```

with:

```swift
            .formStyle(.grouped)
        }
        .frame(width: 380)
        #if os(iOS)
        .sheet(isPresented: $showingFolderPicker) {
            FolderPicker { url in
                saveFolderBookmark(for: url)
            }
        }
        #endif
    }
```

- [ ] **Step 3: Branch `chooseFolder()` by platform and add the bookmark-saving helper**

Replace:

```swift
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            settings.outputFolderPath = url.path
        }
    }
}
```

with:

```swift
    private func chooseFolder() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            settings.outputFolderPath = url.path
        }
        #else
        showingFolderPicker = true
        #endif
    }

    #if os(iOS)
    private func saveFolderBookmark(for url: URL) {
        guard url.startAccessingSecurityScopedResource() else { return }
        defer { url.stopAccessingSecurityScopedResource() }
        guard let bookmark = try? url.bookmarkData() else { return }
        settings.outputFolderBookmark = bookmark
        settings.outputFolderPath = url.path
    }
    #endif
}

#if os(iOS)
private struct FolderPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(url)
        }
    }
}
#endif
```

- [ ] **Step 4: Verify macOS build still succeeds**

Run: `swift build 2>&1 | tail -20`
Expected: `Build complete!` (the `#if os(iOS)` blocks compile to nothing on macOS; `chooseFolder()`'s macOS branch is unchanged behavior).

- [ ] **Step 5: Commit**

```bash
git add Sources/FrenchLiveCore/Settings/SettingsSheet.swift
git commit -m "$(cat <<'EOF'
Add iOS folder picker to SettingsSheet

UIDocumentPickerViewController (wrapped as UIViewControllerRepresentable)
replaces NSOpenPanel on iOS; the picked folder's security-scoped
bookmark is saved via SettingsStore.outputFolderBookmark.
EOF
)"
```

---

### Task 7: Security-scoped access in `TranscriptFileWriter` + wire `resolvedOutputFolderURL()` into `SessionManager`

**Files:**
- Modify: `Sources/FrenchLiveCore/Transcript/TranscriptFileWriter.swift`
- Modify: `Sources/FrenchLiveCore/Session/SessionManager.swift:154-157` (`stop()`), and the equivalent line in `startAutoSave()`

**Interfaces:**
- Consumes: `SettingsStore.resolvedOutputFolderURL()` (Task 5).

- [ ] **Step 1: Bracket `write()` with security-scoped access on iOS**

Replace:

```swift
    @discardableResult
    func write(_ entries: [TranscriptEntry], startDate: Date) throws -> URL {
        let fm = FileManager.default
```

with:

```swift
    @discardableResult
    func write(_ entries: [TranscriptEntry], startDate: Date) throws -> URL {
        #if os(iOS)
        let didStartAccessing = folderURL.startAccessingSecurityScopedResource()
        defer { if didStartAccessing { folderURL.stopAccessingSecurityScopedResource() } }
        #endif
        let fm = FileManager.default
```

- [ ] **Step 2: Use `resolvedOutputFolderURL()` in `SessionManager.stop()`**

Replace:

```swift
        if let startDate = sessionStartDate {
            let outputURL = URL(fileURLWithPath: settings.outputFolderPath)
            do {
                try TranscriptFileWriter(folderURL: outputURL).write(store.entries, startDate: startDate)
            } catch {
                print("FrenchLive: auto-save failed: \(error)")
            }
        }
        sessionStartDate = nil
```

with:

```swift
        if let startDate = sessionStartDate {
            let outputURL = settings.resolvedOutputFolderURL()
            do {
                try TranscriptFileWriter(folderURL: outputURL).write(store.entries, startDate: startDate)
            } catch {
                print("FrenchLive: auto-save failed: \(error)")
            }
        }
        sessionStartDate = nil
```

- [ ] **Step 3: Use `resolvedOutputFolderURL()` in `startAutoSave()`**

Replace:

```swift
            Task { @MainActor [weak self] in
                guard let self, let startDate = self.sessionStartDate else { return }
                let outputURL = URL(fileURLWithPath: self.settings.outputFolderPath)
                do {
```

with:

```swift
            Task { @MainActor [weak self] in
                guard let self, let startDate = self.sessionStartDate else { return }
                let outputURL = self.settings.resolvedOutputFolderURL()
                do {
```

- [ ] **Step 4: Verify macOS build and tests still pass**

Run: `swift build 2>&1 | tail -20`
Expected: `Build complete!`

Run: `bash Resources/test.sh 2>&1 | tail -20`
Expected: same 3 pre-existing failures only (`TranscriptFileWriterTests` should still pass — `resolvedOutputFolderURL()` on macOS returns the same `URL(fileURLWithPath:)` value as before, so `write()`'s behavior is unchanged on macOS).

- [ ] **Step 5: Commit**

```bash
git add Sources/FrenchLiveCore/Transcript/TranscriptFileWriter.swift Sources/FrenchLiveCore/Session/SessionManager.swift
git commit -m "$(cat <<'EOF'
Wire resolvedOutputFolderURL() into SessionManager's write paths

stop() and startAutoSave() now resolve the output folder through
SettingsStore instead of building a URL from outputFolderPath
directly, so iOS's security-scoped bookmark is actually used.
TranscriptFileWriter.write() brackets the write in
start/stopAccessingSecurityScopedResource() on iOS.
EOF
)"
```

---

### Task 8: `AVAudioSession` activation in `MicEngine` (iOS only)

**Files:**
- Modify: `Sources/FrenchLiveCore/Audio/MicEngine.swift`

**Interfaces:** none — internal to `MicEngine`, no signature changes.

- [ ] **Step 1: Activate the audio session in `start()`**

Replace:

```swift
    func start() throws {
        let inputNode = engine.inputNode
```

with:

```swift
    func start() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        #endif

        let inputNode = engine.inputNode
```

(`.measurement` mode minimizes the system's own audio processing/AGC, which otherwise fights with what `SFSpeechRecognizer` wants from the raw signal — this is the standard category/mode pairing for dictation-style iOS apps.)

- [ ] **Step 2: Deactivate the session in `stop()`**

Replace:

```swift
    func stop() {
        converter = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
```

with:

```swift
    func stop() {
        converter = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
```

- [ ] **Step 3: Verify macOS build still succeeds**

Run: `swift build 2>&1 | tail -20`
Expected: `Build complete!` (the `#if os(iOS)` blocks compile to nothing on macOS; `MicEngine`'s macOS behavior is byte-for-byte unchanged).

- [ ] **Step 4: Commit**

```bash
git add Sources/FrenchLiveCore/Audio/MicEngine.swift
git commit -m "$(cat <<'EOF'
Activate AVAudioSession in MicEngine on iOS

macOS has no audio-session concept and doesn't need this; iOS
requires an active .record/.measurement session before AVAudioEngine
will deliver mic input, and deactivates it again on stop().
EOF
)"
```

---

### Task 9: Full macOS regression run

**Files:** none — verification only.

- [ ] **Step 1: Run the full test suite**

Run: `bash Resources/test.sh 2>&1 | tail -40`
Expected: same 3 pre-existing failures as at the start of this plan (`testDefaultSourceIsBoth`, `testAutoSaveIntervalPersistedToUserDefaults`, `testSourceLanguagePersistedToUserDefaults`), plus the new `testResolvedOutputFolderURLMatchesPathOnMacOS` passing. No other failures.

- [ ] **Step 2: Build the release app bundle**

Run: `bash Resources/build-app.sh 2>&1 | tail -15`
Expected: ends with `Built: /Users/damodaransubramanian/FrenchLive/FrenchLive.app`, no build errors.

- [ ] **Step 3: Smoke-test the macOS app still runs**

Run: `open /Users/damodaransubramanian/FrenchLive/FrenchLive.app`
Confirm: the app launches, the main window shows the source picker (all 3 options still present on macOS), Settings sheet opens and "Choose…" still opens a native folder picker, "History" and the pin button are still present (macOS is unaffected by all the `#if os(macOS)` gating — it should look and behave identically to before this plan).

- [ ] **Step 4: Commit only if Step 3 required any fixes**

If Steps 1-3 all pass cleanly with no code changes needed, there is nothing to commit here — this task is verification-only. If any fix was needed, commit it with a message describing what regressed and why.

---

### Task 10: Install Xcode (manual, user-executed)

**Files:** none.

- [ ] **Step 1: Install Xcode from the App Store**

Open the App Store app, search "Xcode", install it (this is a multi-GB download and can take 30-60+ minutes depending on connection speed).

- [ ] **Step 2: Switch the active developer directory from Command Line Tools to full Xcode**

Run: `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`
Then: `sudo xcodebuild -license accept`

- [ ] **Step 3: Verify**

Run: `xcodebuild -version`
Expected: prints an Xcode version number (e.g. `Xcode 16.x`), not the `requires Xcode` Command Line Tools error seen at the start of this plan.

---

### Task 11: Create the `FrenchLiveiOS` Xcode project (manual, user-executed)

**Files:**
- Create (via Xcode, not by hand): `FrenchLiveiOS.xcodeproj`, `FrenchLiveiOS/FrenchLiveiOSApp.swift`, `FrenchLiveiOS/Info.plist` (or equivalent Info-tab build settings, depending on the Xcode template).

- [ ] **Step 1: Create the project**

In Xcode: File > New > Project > iOS > App.
- Product Name: `FrenchLiveiOS`
- Organization Identifier: `com.frenchlive` (so the bundle ID becomes `com.frenchlive.FrenchLiveiOS`, distinct from the macOS app's `com.frenchlive.app`)
- Interface: SwiftUI
- Language: Swift
- Uncheck "Include Tests" (not needed — this plan adds no iOS-side automated tests, per the spec's Testing section)

Save it at the FrenchLive repo root: `/Users/damodaransubramanian/FrenchLive/FrenchLiveiOS.xcodeproj` (alongside the existing `Sources/`, `Tests/`, `Package.swift`).

- [ ] **Step 2: Add `FrenchLiveCore` as a local package dependency**

In Xcode: File > Add Package Dependencies... > click "Add Local..." (bottom left) > select the `/Users/damodaransubramanian/FrenchLive` folder (the one containing `Package.swift`) > Add Package > check the `FrenchLiveCore` library for the `FrenchLiveiOS` target > Add Package.

- [ ] **Step 3: Replace the app entry point**

Delete the placeholder `ContentView.swift` Xcode auto-generated inside the new `FrenchLiveiOS` group (the "Hello, world!" one — not to be confused with `FrenchLiveCore`'s own `ContentView.swift`, which is what the app will actually use).

Edit the auto-generated `FrenchLiveiOSApp.swift` to:

```swift
import SwiftUI
import FrenchLiveCore

@main
struct FrenchLiveiOSApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
```

- [ ] **Step 4: Add Info.plist entries**

In the target's "Info" tab (or the physical `Info.plist` if the template generated one — either way, add these as custom keys):

| Key | Type | Value |
|---|---|---|
| `NSMicrophoneUsageDescription` | String | `FrenchLive uses your microphone to capture French speech for transcription.` |
| `NSSpeechRecognitionUsageDescription` | String | `FrenchLive uses speech recognition to transcribe French audio in real time.` |
| `UIFileSharingEnabled` | Boolean | `YES` |
| `LSSupportsOpeningDocumentsInPlace` | Boolean | `YES` |

- [ ] **Step 5: Configure signing**

Select the FrenchLiveiOS project > target "FrenchLiveiOS" > "Signing & Capabilities" tab > check "Automatically manage signing" > select your personal Team (sign in via Xcode > Settings > Accounts with your Apple ID first if it's not listed).

- [ ] **Step 6: Build for the simulator**

Product > Build (⌘B), with an iOS Simulator selected as the run destination.
Expected: "Build Succeeded". If it isn't, this is the first point where all the `#if os(iOS)`/`#if os(macOS)` gating from Tasks 1-8 gets compiled for real — fix whatever Xcode reports. One likely candidate: if Xcode reports a linker error for `_Translation_SwiftUI` or `ScreenCaptureKit`, remove that specific `.linkedFramework(...)` entry from `Package.swift`'s `linkerSettings` — Xcode app targets link system frameworks automatically based on `import` statements, so explicit linking (needed for the plain `swift build` CLI path) can occasionally conflict with it.

---

### Task 12: Build and run on the iPhone (manual, user-executed)

**Files:** none.

- [ ] **Step 1: Connect the iPhone**

Connect via USB (or enable wireless debugging: Xcode > Window > Devices and Simulators, with the phone connected once via USB first). Trust the computer on the phone if prompted.

- [ ] **Step 2: Select the device and run**

In Xcode's toolbar, select your iPhone as the run destination (next to the scheme selector). Product > Run (⌘R).

- [ ] **Step 3: Trust the developer certificate on the phone**

On first install with a personal (free) Apple ID, the app won't open until you trust it: on the iPhone, go to Settings > General > VPN & Device Management, find your Apple ID under "Developer App", tap it, and tap "Trust".

- [ ] **Step 4: Confirm it launches**

Expected: the FrenchLive main screen appears on the iPhone, matching the macOS layout minus History/Open Folder/pin button and with only "Mic Only" in the source picker.

Note for later: with a personal (free) Apple ID, this install expires after 7 days — the app icon stops launching and needs a fresh `⌘R` from Xcode with the phone connected to reinstall it. Not a code issue, just how free sideloading works.

---

### Task 13: Manual verification checklist (manual, user-executed)

**Files:** none.

- [ ] Tap Start; confirm the microphone permission prompt appears, grant it.
- [ ] Confirm the speech-recognition permission prompt appears, grant it.
- [ ] Speak a French sentence; confirm live transcription appears, followed by the English translation.
- [ ] Open Settings, tap "Choose…" under Files; confirm the iOS folder picker (Files app UI) opens; pick a folder; confirm the shortened path updates in Settings.
- [ ] Force-quit the app (swipe up in the App Switcher) and relaunch it; reopen Settings; confirm the previously picked folder's path is still shown (proves the bookmark persisted across a full process restart, not just backgrounding).
- [ ] Stop a recording session; confirm a `.txt` transcript file appears in the picked folder (browsable via the Files app).
- [ ] Confirm the "History" and "Open Folder" buttons are absent from the iOS control bar (expected — Phase 1 scope, see Task 4).
- [ ] Confirm the Source picker only offers "Mic Only" (System Audio / Mic + System Audio hidden, per Task 3).
