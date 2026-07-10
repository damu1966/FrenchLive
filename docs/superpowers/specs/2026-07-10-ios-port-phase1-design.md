# Port FrenchLive to iOS (Phase 1: mic-only)

## Problem

FrenchLive is a macOS-only Swift Package Manager app (live French speech
transcription + English translation via `SFSpeechRecognizer` and the
`Translation`/MyMemory pipeline in `FrenchLiveCore`). The user wants it on
their iPhone, sideloaded via Xcode with a personal (free) Apple ID.

iOS has no public API for capturing arbitrary system/app audio in real time —
the closest equivalent is a ReplayKit broadcast extension, which is a
fundamentally different, heavier subsystem (separate ~50MB-memory-capped
process, persistent system recording indicator, mic audio also rerouted
through the extension once broadcasting starts). That is out of scope here
and will get its own spec later (Phase 2). This phase ports the mic-only path
only, reusing `FrenchLiveCore` as-is wherever it has no macOS dependency.

## Design

### Project structure

`FrenchLiveCore` stays the shared Swift package. `Package.swift` gains
`.iOS(.v17)` alongside the existing `.macOS(.v13)` platform entry. The
`ScreenCaptureKit` linked framework becomes platform-conditional via
`.linkedFramework("ScreenCaptureKit", .when(platforms: [.macOS]))` so the iOS
build doesn't try to link a framework that doesn't exist there.

A new Xcode project, `FrenchLiveiOS.xcodeproj`, is created with an iOS App
target that adds `FrenchLiveCore` as a local Swift package dependency. It
gets its own `FrenchLiveiOSApp.swift` entry point:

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

(The existing `Sources/FrenchLive/FrenchLiveApp.swift` keeps its
`.windowStyle`/`.windowResizability`/`.commands` calls, which are macOS-only
`Scene` modifiers with no iOS equivalent — hence a separate, much shorter
file rather than a shared one.) The existing `Resources/build-app.sh` /
`Resources/test.sh` scripts and macOS build are untouched; the iOS target is
purely additive and built/run from Xcode.

### Per-file changes in `FrenchLiveCore`

- **`ScreenCaptureEngine.swift`**: entire file body wrapped in
  `#if os(macOS)` — compiles to nothing on iOS.
- **`SessionManager.swift`**: the `.system`/`.both` branches that reference
  `captureEngine` (in `start()`, `resume()`) are wrapped in `#if os(macOS)`,
  so the file compiles on iOS with only the mic path active. The
  `AudioSourceMode` picker in Settings hides "System audio" and "Both" on
  iOS, leaving only "Mic" selectable (`#if os(macOS)` around those cases in
  `SettingsSheet`).
- **`ContentView.swift`**: the `WindowLevelAccessor` (`NSViewRepresentable`)
  and the "always on top" pin button are wrapped in `#if os(macOS)`. The
  "History" and "Open Folder" buttons are also wrapped in `#if os(macOS)`
  and hidden on iOS (see corrected `HistorySheet.swift` note below) —
  `openTranscriptsFolder()` uses `NSWorkspace.shared.open(...)`, AppKit-only
  with no iOS equivalent for "reveal an arbitrary external folder." Everything
  else (transcript list, start/stop controls, settings sheet presentation) is
  plain SwiftUI, shared as-is.
- **`SettingsSheet.swift`**: `chooseFolder()` branches on platform.
  - macOS (unchanged): `NSOpenPanel`, result stored as a plain path string
    in `SettingsStore.outputFolderPath`.
  - iOS (new): presents `UIDocumentPickerViewController(forOpeningContentTypes:
    [.folder])` wrapped as a `UIViewControllerRepresentable`, sheet-presented.
    On selection, the picked `URL`'s security-scoped bookmark
    (`url.bookmarkData(...)`) is saved to a new iOS-only
    `outputFolderBookmark: Data?` field on `SettingsStore` — a bare path
    string (what `outputFolderPath` holds today) isn't durable across
    launches for locations outside the app's own container, so iOS needs
    this separate field alongside the existing one. On each launch/write,
    the bookmark is resolved back to a `URL` via
    `URL(resolvingBookmarkData:)`, and
    `startAccessingSecurityScopedResource()` /
    `stopAccessingSecurityScopedResource()` bracket each write in
    `TranscriptFileWriter`, on iOS only. Before any folder has been picked,
    writes default to the app's own Documents directory.
- **`MicEngine.swift`**: one addition, not a removal — `#if os(iOS)` block
  activates `AVAudioSession.Category.record` (mic input only, no playback
  needed) and calls `setActive(true)` at `start()`, deactivating on `stop()`,
  since macOS has no audio-session concept and doesn't need this.
- **`HistorySheet.swift`** (correction — this was incorrectly listed as
  untouched below in an earlier draft of this spec): uses `HSplitView`,
  `NSPasteboard` (Copy button), and `.onDeleteCommand`, all macOS-only with
  no iOS equivalent used here. Rather than porting this UI now, it's simply
  not presented on iOS — see the `ContentView.swift` entry above. Transcripts
  still auto-save to disk and remain browsable via the Files app. A proper
  iOS History UI (`NavigationSplitView` or push navigation instead of
  `HSplitView`, `UIPasteboard` instead of `NSPasteboard`, swipe-to-delete
  instead of `.onDeleteCommand`) is a follow-up, not part of this phase.
- **Untouched**: `SpeechRecognizer.swift`, `Translator.swift`,
  `PendingFlush.swift`, `TranscriptStore.swift`, `TranscriptEntry.swift`,
  `SettingsStore.swift` (aside from the new bookmark field) — pure
  Swift/SwiftUI/Speech/Translation-framework code with no macOS dependency.

### Permissions

The iOS target's Info.plist includes, reusing the exact wording from
`Resources/Info.plist`:

```xml
<key>NSMicrophoneUsageDescription</key>
<string>FrenchLive uses your microphone to capture French speech for transcription.</string>
<key>NSSpeechRecognitionUsageDescription</key>
<string>FrenchLive uses speech recognition to transcribe French audio in real time.</string>
```

Plus `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace` set to
`true`, so the app's own Documents directory (the default save location
before a custom folder is picked) is visible under Files > On My iPhone.

The macOS `Resources/FrenchLive.entitlements` file (App Sandbox entitlements)
has no iOS equivalent — iOS apps get network access and mic/speech
permissions through Info.plist usage-description strings and runtime
permission prompts, not sandbox entitlements, so no new entitlements file is
needed.

## Error handling / edge cases

- **Folder access revoked or bookmark stale** (user moves/deletes the picked
  folder, or the bookmark fails to resolve): `TranscriptFileWriter` falls
  back to the app's own Documents directory and clears the stale bookmark
  from `SettingsStore`, matching the "best-effort, never block the user"
  posture the macOS auto-save path already has (`print` + continue on
  write failure, per `SessionManager.stop()`'s existing
  `catch { print(...) }`).
- **Mic permission denied**: existing `requestPermissions()` /
  `SFSpeechRecognizer.requestAuthorization` flow is shared code and already
  handles this the same way on both platforms (recognizer unavailable →
  `onError` → printed, no crash).
- **AVAudioSession interruption** (e.g. an incoming phone call): iOS-only
  concern with no macOS equivalent. Phase 1 does not add interruption
  handling (`AVAudioSession.interruptionNotification`) — if this proves
  disruptive in manual testing, treat it as a follow-up, not a Phase 1
  blocker, since it doesn't affect the app's usability for its primary
  use case (dedicated foreground use, not backgrounded during a call).
- **7-day sideload expiry**: personal free Apple ID signing expires the
  installed app after 7 days; reinstalling from Xcode is the "fix." Not a
  code concern, just an expectation to document for the user.

## Testing

No new automated tests — this project's established precedent (see
`docs/superpowers/specs/2026-07-09-translation-latency-design.md`'s Testing
section) is that `SFSpeechRecognizer`/`AVAudioEngine`-dependent code isn't
mockable and is verified manually; the same now applies to
`AVAudioSession` activation and the document-picker/bookmark flow, which are
equally UIKit/hardware-dependent. `bash Resources/test.sh` / `swift test`
keep running unchanged against the macOS target only.

Phase 1 is verified by: building the iOS target in Xcode, running it on the
iPhone via sideload (personal Apple ID), and manually confirming — mic
permission prompt appears and is granted, live French transcription and
English translation work end-to-end, the folder picker opens and persists a
choice across an app relaunch, and transcripts auto-save to the picked (or
default) folder.
