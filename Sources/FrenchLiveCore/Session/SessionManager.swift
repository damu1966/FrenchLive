// Sources/FrenchLiveCore/Session/SessionManager.swift
import Foundation
import AVFoundation
import Speech

@MainActor
final class SessionManager: ObservableObject {
    @Published private(set) var state: SessionState = .idle
    @Published private(set) var elapsedSeconds: Int = 0

    var selectedSource: AudioSourceMode {
        get { settings.selectedSource }
        set { settings.selectedSource = newValue }
    }

    let store: TranscriptStore
    let translator: Translator
    let settings: SettingsStore

    private let micEngine = MicEngine()
    #if os(macOS)
    private let captureEngine = ScreenCaptureEngine()
    #endif
    private let micRecognizer = SpeechRecognizer()
    private let systemRecognizer = SpeechRecognizer()
    private var sessionStartDate: Date?
    private var timer: Timer?
    private var autoSaveTimer: Timer?

    // Maps raw Apple speaker labels ("0", "1", …) → friendly labels ("P1", "P2", …).
    // Reset each time a new session starts so numbering is consistent per conversation.
    private var speakerLabelMap: [String: String] = [:]
    private var speakerCounter = 0

    // Speculative in-flight translations, one queue per recognizer stream —
    // kicked off by SpeechRecognizer.onFlushReady before the final transcript
    // text is confirmed. A queue, not a single slot: the next chunk's flush
    // can fire before the previous chunk's translation call returns (MyMemory
    // latency can exceed the time it takes to speak 6 more words), so more
    // than one speculative translation can be in flight at once. See
    // PendingFlush.swift.
    private var pendingMicFlushes: [PendingFlush] = []
    private var pendingSystemFlushes: [PendingFlush] = []

    // Pre-translation of live partials, one per stream — see PartialTranslationCache.
    private var micPartials = PartialTranslationCache()
    private var systemPartials = PartialTranslationCache()

    // [debug] Temporary latency instrumentation — remove once the
    // translate-vs-finalize breakdown has been read. Records flush start
    // time so translate/finalize/display can each be logged as an elapsed
    // interval from the same t0.
    private var micFlushStartTimes: [UUID: Date] = [:]
    private var systemFlushStartTimes: [UUID: Date] = [:]

    init(store: TranscriptStore, translator: Translator, settings: SettingsStore) {
        self.store = store
        self.translator = translator
        self.settings = settings
        wireRecognizers()
    }

    func start() async {
        guard state == .idle else { return }
        await requestPermissions()
        state = .recording
        sessionStartDate = Date()
        speakerLabelMap = [:]
        speakerCounter = 0
        startTimer()
        startAutoSave()
        print("FrenchLive: SessionManager start, source=\(selectedSource)")
        translator.warmUp(from: settings.sourceLanguage, to: settings.targetLanguage)
        micRecognizer.resetSpeakers()
        systemRecognizer.resetSpeakers()
        micPartials.reset()
        systemPartials.reset()

        let locale = Locale(identifier: settings.sourceLanguage)

        if selectedSource == .mic || selectedSource == .both {
            micEngine.onBuffer = { [weak self] buffer in
                self?.micRecognizer.appendBuffer(buffer)
            }
            do {
                try micEngine.start()
            } catch {
                print("FrenchLive: MicEngine failed to start: \(error)")
            }
            micRecognizer.start(locale: locale)
        }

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
        guard state == .recording else { return }
        store.liveText = ""
        store.liveSource = nil
        pendingMicFlushes.removeAll()
        pendingSystemFlushes.removeAll()
        state = .paused
    }

    func resume() async {
        guard state == .paused else { return }
        state = .recording
        let locale = Locale(identifier: settings.sourceLanguage)

        if selectedSource == .mic || selectedSource == .both {
            micEngine.onBuffer = { [weak self] buffer in
                self?.micRecognizer.appendBuffer(buffer)
            }
            do {
                try micEngine.start()
            } catch {
                print("FrenchLive: MicEngine failed to resume: \(error)")
            }
            micRecognizer.start(locale: locale)
        }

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

    func stop() async {
        guard state == .recording || state == .paused else { return }
        let wasRecording = state == .recording
        state = .stopping
        stopTimer()
        autoSaveTimer?.invalidate()
        autoSaveTimer = nil

        if wasRecording {
            micEngine.stop()
            micRecognizer.stop()
            #if os(macOS)
            await captureEngine.stop()
            #endif
            systemRecognizer.stop()
        }

        if let startDate = sessionStartDate {
            let outputURL = settings.resolvedOutputFolderURL()
            do {
                try TranscriptFileWriter(folderURL: outputURL).write(store.entries, startDate: startDate)
            } catch {
                print("FrenchLive: auto-save failed: \(error)")
            }
        }
        sessionStartDate = nil
        store.liveText = ""
        store.liveSource = nil
        pendingMicFlushes.removeAll()
        pendingSystemFlushes.removeAll()
        state = .idle
    }

    /// Exposed for unit testing only — sets state without touching hardware.
    func testSetState(_ newState: SessionState) {
        state = newState
    }

    // MARK: - Private

    private func wireRecognizers() {
        // DispatchQueue.main.async is lighter than Task { @MainActor } —
        // no heap allocation for a Task object on every partial result (5-10/sec).
        micRecognizer.onPartialResult = { [weak self] text in
            DispatchQueue.main.async {
                self?.store.liveText = text
                self?.store.liveSource = .mic
                self?.preTranslate(text, mic: true)
            }
        }
        micRecognizer.onError = { error in
            print("FrenchLive: mic recognizer error: \(error)")
        }
        // Fires right before SpeechRecognizer cuts the chunk — start translating
        // now instead of waiting for isFinal, so recognizer finalization and the
        // MyMemory round-trip run concurrently. Appended to a queue (not a single
        // slot) since more than one flush can be in flight at once. flushID is
        // minted by SpeechRecognizer and is the ONLY thing used to reunite this
        // entry with its final — never text, never queue position (both failed
        // in production; see PendingFlush.swift).
        micRecognizer.onFlushReady = { [weak self] flushID, text in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var flush = PendingFlush(id: flushID, text: text, english: nil, entryID: nil)
                self.micFlushStartTimes[flushID] = Date()
                // Already translated while the sentence was still being spoken?
                // Then there's nothing to wait for — the final will find it ready.
                if let cached = self.micPartials.lookup(text) {
                    flush.english = cached
                    self.pendingMicFlushes.append(flush)
                    print("[latency] mic \(flushID.uuidString.prefix(8)): translate=0ms (pre-translated partial)")
                    return
                }
                self.pendingMicFlushes.append(flush)
                let translator = self.translator
                let srcLang    = self.settings.sourceLanguage
                let tgtLang    = self.settings.targetLanguage
                translator.translateGCD(text, from: srcLang, to: tgtLang) { [weak self] english in
                    guard let self,
                          let idx = self.pendingMicFlushes.firstIndex(where: { $0.id == flushID })
                    else { return }
                    if let start = self.micFlushStartTimes[flushID] {
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        print("[latency] mic \(flushID.uuidString.prefix(8)): translate=\(ms)ms")
                    }
                    self.pendingMicFlushes[idx].english = english
                    if let id = self.pendingMicFlushes[idx].entryID {
                        if let start = self.micFlushStartTimes[flushID] {
                            let ms = Int(Date().timeIntervalSince(start) * 1000)
                            print("[latency] mic \(flushID.uuidString.prefix(8)): display=\(ms)ms (pendingText path)")
                        }
                        self.micFlushStartTimes.removeValue(forKey: flushID)
                        self.store.updateEnglish(for: id, english: english, from: text)
                        self.pendingMicFlushes.remove(at: idx)
                    }
                }
            }
        }
        micRecognizer.onFinalResult = { [weak self] tokens, text, speaker, flushID in
            guard let self else { return }
            guard shouldKeepFinal(text) else {
                print("[dropped] mic final: \"\(text)\"")
                // No transcript entry is created, but this final still consumed
                // whatever flush preceded it — discard that entry by id so it
                // doesn't linger in the queue forever.
                if let flushID {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if let idx = self.pendingMicFlushes.firstIndex(where: { $0.id == flushID }) {
                            self.pendingMicFlushes.remove(at: idx)
                        }
                    }
                }
                return
            }
            let capturedAt = Date()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let entry = TranscriptEntry(timestamp: capturedAt, source: .mic,
                                            french: text, tokens: tokens, english: "",
                                            speakerLabel: speaker)
                self.store.append(entry)
                let entryID    = entry.id
                let store      = self.store
                let translator = self.translator
                let srcLang    = self.settings.sourceLanguage
                let tgtLang    = self.settings.targetLanguage
                let matchIndex = flushID.flatMap { fid in self.pendingMicFlushes.firstIndex(where: { $0.id == fid }) }
                let pending    = matchIndex.map { self.pendingMicFlushes[$0] }
                if let flushID, let start = self.micFlushStartTimes[flushID] {
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    print("[latency] mic \(flushID.uuidString.prefix(8)): finalize=\(ms)ms")
                }
                let resolution = resolveFlush(pending)
                switch resolution {
                case .ready(let english):
                    if let idx = matchIndex { self.pendingMicFlushes.remove(at: idx) }
                    store.updateEnglish(for: entryID, english: english, from: pending?.text)
                    self.retranslateIfStale(pending?.text, final: text, entryID: entryID)
                    if let flushID, let start = self.micFlushStartTimes[flushID] {
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        print("[latency] mic \(flushID.uuidString.prefix(8)): display=\(ms)ms (ready path)")
                        self.micFlushStartTimes.removeValue(forKey: flushID)
                    }
                case .pendingText:
                    if let idx = matchIndex {
                        if self.shouldRetranslate(pending?.text, final: text) {
                            // The speculative text is stale — don't wait for it.
                            self.pendingMicFlushes.remove(at: idx)
                            if let flushID { self.micFlushStartTimes.removeValue(forKey: flushID) }
                            self.translateFinal(text, entryID: entryID, keepExistingOnFailure: false)
                        } else {
                            self.pendingMicFlushes[idx].entryID = entryID
                        }
                    }
                case .none:
                    if let flushID { self.micFlushStartTimes.removeValue(forKey: flushID) }
                    // translateGCD uses URLSession.dataTask — no Swift Concurrency,
                    // no actor executor — reliable on macOS 26.
                    translator.translateGCD(text, from: srcLang, to: tgtLang) { english in
                        store.updateEnglish(for: entryID, english: english, from: text)
                    }
                }
            }
        }

        systemRecognizer.onPartialResult = { [weak self] text in
            DispatchQueue.main.async {
                self?.store.liveText = text
                self?.store.liveSource = .system
                self?.preTranslate(text, mic: false)
            }
        }
        systemRecognizer.onError = { error in
            print("FrenchLive: system recognizer error: \(error)")
        }
        systemRecognizer.onFlushReady = { [weak self] flushID, text in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var flush = PendingFlush(id: flushID, text: text, english: nil, entryID: nil)
                self.systemFlushStartTimes[flushID] = Date()
                // Already translated while the sentence was still being spoken?
                // Then there's nothing to wait for — the final will find it ready.
                if let cached = self.systemPartials.lookup(text) {
                    flush.english = cached
                    self.pendingSystemFlushes.append(flush)
                    print("[latency] system \(flushID.uuidString.prefix(8)): translate=0ms (pre-translated partial)")
                    return
                }
                self.pendingSystemFlushes.append(flush)
                let translator = self.translator
                let srcLang    = self.settings.sourceLanguage
                let tgtLang    = self.settings.targetLanguage
                translator.translateGCD(text, from: srcLang, to: tgtLang) { [weak self] english in
                    guard let self,
                          let idx = self.pendingSystemFlushes.firstIndex(where: { $0.id == flushID })
                    else { return }
                    if let start = self.systemFlushStartTimes[flushID] {
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        print("[latency] system \(flushID.uuidString.prefix(8)): translate=\(ms)ms")
                    }
                    self.pendingSystemFlushes[idx].english = english
                    if let id = self.pendingSystemFlushes[idx].entryID {
                        if let start = self.systemFlushStartTimes[flushID] {
                            let ms = Int(Date().timeIntervalSince(start) * 1000)
                            print("[latency] system \(flushID.uuidString.prefix(8)): display=\(ms)ms (pendingText path)")
                        }
                        self.systemFlushStartTimes.removeValue(forKey: flushID)
                        self.store.updateEnglish(for: id, english: english, from: text)
                        self.pendingSystemFlushes.remove(at: idx)
                    }
                }
            }
        }
        systemRecognizer.onFinalResult = { [weak self] tokens, text, speaker, flushID in
            guard let self else { return }
            guard shouldKeepFinal(text) else {
                print("[dropped] system final: \"\(text)\"")
                if let flushID {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        if let idx = self.pendingSystemFlushes.firstIndex(where: { $0.id == flushID }) {
                            self.pendingSystemFlushes.remove(at: idx)
                        }
                    }
                }
                return
            }
            let capturedAt = Date()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let entry = TranscriptEntry(timestamp: capturedAt, source: .system,
                                            french: text, tokens: tokens, english: "",
                                            speakerLabel: speaker)
                self.store.append(entry)
                let entryID    = entry.id
                let store      = self.store
                let translator = self.translator
                let srcLang    = self.settings.sourceLanguage
                let tgtLang    = self.settings.targetLanguage
                let matchIndex = flushID.flatMap { fid in self.pendingSystemFlushes.firstIndex(where: { $0.id == fid }) }
                let pending    = matchIndex.map { self.pendingSystemFlushes[$0] }
                if let flushID, let start = self.systemFlushStartTimes[flushID] {
                    let ms = Int(Date().timeIntervalSince(start) * 1000)
                    print("[latency] system \(flushID.uuidString.prefix(8)): finalize=\(ms)ms")
                }
                let resolution = resolveFlush(pending)
                switch resolution {
                case .ready(let english):
                    if let idx = matchIndex { self.pendingSystemFlushes.remove(at: idx) }
                    store.updateEnglish(for: entryID, english: english, from: pending?.text)
                    self.retranslateIfStale(pending?.text, final: text, entryID: entryID)
                    if let flushID, let start = self.systemFlushStartTimes[flushID] {
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        print("[latency] system \(flushID.uuidString.prefix(8)): display=\(ms)ms (ready path)")
                        self.systemFlushStartTimes.removeValue(forKey: flushID)
                    }
                case .pendingText:
                    if let idx = matchIndex {
                        if self.shouldRetranslate(pending?.text, final: text) {
                            // The speculative text is stale — don't wait for it.
                            self.pendingSystemFlushes.remove(at: idx)
                            if let flushID { self.systemFlushStartTimes.removeValue(forKey: flushID) }
                            self.translateFinal(text, entryID: entryID, keepExistingOnFailure: false)
                        } else {
                            self.pendingSystemFlushes[idx].entryID = entryID
                        }
                    }
                case .none:
                    if let flushID { self.systemFlushStartTimes.removeValue(forKey: flushID) }
                    translator.translateGCD(text, from: srcLang, to: tgtLang) { english in
                        store.updateEnglish(for: entryID, english: english, from: text)
                    }
                }
            }
        }
    }

    // MARK: Final-text retranslation

    // Only worth doing when translation is free and fast (on-device); over
    // MyMemory it would double the network calls per chunk.
    private func shouldRetranslate(_ translated: String?, final: String) -> Bool {
        guard let translated, translator.hasOnDeviceSession else { return false }
        return needsRetranslation(translated: translated, final: final)
    }

    private func retranslateIfStale(_ translated: String?, final: String, entryID: UUID) {
        guard shouldRetranslate(translated, final: final) else { return }
        translateFinal(final, entryID: entryID, keepExistingOnFailure: true)
    }

    private func translateFinal(_ text: String, entryID: UUID, keepExistingOnFailure: Bool) {
        let store = self.store
        translator.translateGCD(text, from: settings.sourceLanguage, to: settings.targetLanguage) { english in
            // A failed redo must not overwrite a usable early translation.
            if keepExistingOnFailure, english.hasPrefix("[") { return }
            store.updateEnglish(for: entryID, english: english, from: text)
        }
    }

    // Translate the live partial ahead of the chunk cut. No-op unless the free
    // on-device translator is up (see Translator.hasOnDeviceSession).
    private func preTranslate(_ text: String, mic: Bool) {
        guard translator.hasOnDeviceSession else { return }
        // A new utterance starts short: drop the previous line's English so it
        // doesn't linger under fresh French.
        if text.split(separator: " ").count < PartialTranslationCache.minWords { store.liveEnglish = "" }
        let next = mic ? micPartials.offer(text) : systemPartials.offer(text)
        if let next { runPartialTranslation(next, mic: mic) }
    }

    private func runPartialTranslation(_ text: String, mic: Bool) {
        translator.translateGCD(text, from: settings.sourceLanguage, to: settings.targetLanguage) { [weak self] english in
            guard let self else { return }
            // Show it live — unless the line has already been committed.
            if !english.hasPrefix("["), !self.store.liveText.isEmpty { self.store.liveEnglish = english }
            let next = mic ? self.micPartials.finished(text: text, english: english)
                           : self.systemPartials.finished(text: text, english: english)
            if let next { self.runPartialTranslation(next, mic: mic) }
        }
    }

    // Maps raw Apple speaker IDs ("0", "1", …) to "P1", "P2", …
    // Returns nil when the OS doesn't provide a label (single-speaker or older macOS).
    private func resolveSpeakerLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if let existing = speakerLabelMap[raw] { return existing }
        speakerCounter += 1
        let label = "P\(speakerCounter)"
        speakerLabelMap[raw] = label
        return label
    }

    private func requestPermissions() async {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { _ in cont.resume() }
        }
        await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .audio) { _ in cont.resume() }
        }
    }

    private func startTimer() {
        elapsedSeconds = 0
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.elapsedSeconds += 1 }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func startAutoSave() {
        guard settings.autoSaveInterval > 0 else { return }
        autoSaveTimer = Timer.scheduledTimer(
            withTimeInterval: Double(settings.autoSaveInterval) * 60,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let startDate = self.sessionStartDate else { return }
                let outputURL = self.settings.resolvedOutputFolderURL()
                do {
                    try TranscriptFileWriter(folderURL: outputURL).write(self.store.entries, startDate: startDate)
                } catch {
                    print("FrenchLive: auto-save failed: \(error)")
                }
            }
        }
    }
}
