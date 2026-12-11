// Sources/FrenchLiveCore/Recognition/SpeechRecognizer.swift
import Speech
import AVFoundation

final class SpeechRecognizer {
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var isRunning = false

    private var silenceWorkItem: DispatchWorkItem?
    // 3 s lets conversational turn-taking finish naturally before forcing a cut.
    private static let silenceTimeout: TimeInterval = 3.0
    // Push a translation every N words instead of waiting out a full silence,
    // so long monologues start showing English quickly.
    private static let wordFlushThreshold = 6
    // Short grace period so the Nth word is fully confirmed before we cut.
    private static let wordFlushDelay: TimeInterval = 0.15

    // Bumped every startTask() call. Lets an in-flight task's completion
    // closure recognize it's been superseded by a newer task (started
    // proactively by a flush, before this task's own isFinal arrived) and
    // skip restarting a second time — see startTask().
    private var generation = 0

    // Restart throttling. A task that dies within `quickFailureWindow` of
    // starting, without ever producing a result, counts as a quick failure
    // (typically "No speech detected" because no audio is arriving). Restarting
    // those instantly made a tight loop of ~30 restarts/second.
    private var consecutiveQuickFailures = 0
    private var taskStartedAt = Date()
    private static let quickFailureWindow: TimeInterval = 1.0

    // Pure: how long to wait before restarting after this many quick failures in a
    // row. The first failure retries at once (a one-off is normal); after that
    // the delay doubles from 0.25 s up to 5 s.
    static func restartDelay(consecutiveQuickFailures n: Int) -> TimeInterval {
        guard n >= 2 else { return 0 }
        return min(0.25 * pow(2.0, Double(n - 2)), 5.0)
    }

    // Last partial result accumulated during the current task — rescued if the
    // task errors out before it can send a proper isFinal result.
    private var lastPartialText: String = ""
    private var lastPartialTokens: [WordToken] = []

    // Audio-gap buffering. A flush calls request.endAudio(), but the next task
    // only starts once the old one delivers its final (tens to hundreds of ms
    // later). An ended request silently ignores appended audio, so anything
    // spoken in that window used to vanish. While the gap is open we queue
    // incoming buffers here and replay them, in order, into the new request.
    // Touched from the audio thread (appendBuffer), the recognition callback
    // thread (startTask) and main (flush timer), hence the lock; `request` is
    // read/written under the same lock.
    private let gapLock = NSLock()
    private var isGapOpen = false
    private var gapBuffers: [AVAudioPCMBuffer] = []
    // ~10 s of 4096-frame buffers at 16 kHz is far more than any real gap;
    // the cap only guards against a gap that never closes.
    private static let maxGapBuffers = 400

    // Speaker identification from voice pitch (see SpeakerVoice.swift).
    // pitchTracker is fed every buffer; at each chunk cut its accumulated F0
    // is stashed against the flush id, then picked up when that chunk's final
    // arrives. Natural finals (no flush) read the tracker directly.
    private let pitchTracker = PitchTracker()
    private let voiceLock = NSLock()
    private var speakerClassifier = SpeakerClassifier()
    private var chunkVoice: [UUID: VoiceStats] = [:]

    // Identifies the flush (if any) that triggered the endAudio() call
    // currently awaiting a result. Set the instant a flush fires, consumed
    // (read once, then cleared) by whichever final/error follows — the only
    // reliable way to tell the caller which speculative translation (if any)
    // corresponds to this final. Matching by text or by queue position both
    // failed in production (see onFinalResult's flushID param below); an
    // explicit id threaded end-to-end has neither failure mode.
    private var pendingFlushID: UUID?

    var onPartialResult: ((String) -> Void)?
    // Third param is the raw speaker label ("0", "1", …) from Apple; nil when
    // unavailable. Fourth param is the id of the flush that produced this
    // final (see onFlushReady), or nil if no flush preceded it — e.g. Apple's
    // own silence detection finalized before our flush timer fired.
    var onFinalResult: (([WordToken], String, String?, UUID?) -> Void)?
    var onError: ((Error) -> Void)?
    // Fired the instant a chunk is about to be cut (right before endAudio()),
    // with a fresh id for this flush and the snapshotted text — lets the
    // caller start translating in parallel with SFSpeechRecognizer's
    // finalization instead of waiting for isFinal first. The id reappears in
    // onFinalResult once this flush's result comes back.
    var onFlushReady: ((UUID, String) -> Void)?

    func start(locale: Locale) {
        guard !isRunning else { return }

        if recognizer == nil {
            guard let rec = SFSpeechRecognizer(locale: locale) else {
                print("FrenchLive: SpeechRecognizer unavailable for locale \(locale.identifier)")
                onError?(NSError(domain: "SpeechRecognizer", code: -1,
                                 userInfo: [NSLocalizedDescriptionKey: "Locale \(locale.identifier) unavailable"]))
                return
            }
            rec.defaultTaskHint = .dictation
            recognizer = rec
        }

        guard let rec = recognizer, rec.isAvailable else {
            print("FrenchLive: SpeechRecognizer not available")
            return
        }
        isRunning = true
        startTask(with: rec, locale: locale)
    }

    func appendBuffer(_ buffer: AVAudioPCMBuffer) {
        pitchTracker.process(buffer)   // before the gap check: pitch must see every sample
        gapLock.lock()
        if isGapOpen {
            if gapBuffers.count >= Self.maxGapBuffers { gapBuffers.removeFirst() }
            if let copy = Self.copy(of: buffer) { gapBuffers.append(copy) }
            gapLock.unlock()
            return
        }
        let req = request
        gapLock.unlock()
        req?.append(buffer)
    }

    // The engine may reuse a tap buffer after the callback returns, so anything
    // we hold on to must be a private copy.
    private static func copy(of src: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let dst = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: src.frameLength) else { return nil }
        dst.frameLength = src.frameLength
        let frames = Int(src.frameLength)
        let channels = Int(src.format.channelCount)
        if let s = src.floatChannelData, let d = dst.floatChannelData {
            for c in 0..<channels { d[c].update(from: s[c], count: frames) }
        } else if let s = src.int16ChannelData, let d = dst.int16ChannelData {
            for c in 0..<channels { d[c].update(from: s[c], count: frames) }
        } else if let s = src.int32ChannelData, let d = dst.int32ChannelData {
            for c in 0..<channels { d[c].update(from: s[c], count: frames) }
        } else {
            return nil
        }
        return dst
    }

    func stop() {
        cancelSilenceTimer()
        isRunning = false
        lastPartialText = ""
        lastPartialTokens = []
        pendingFlushID = nil
        voiceLock.lock(); chunkVoice.removeAll(); voiceLock.unlock()
        gapLock.lock()
        isGapOpen = false
        gapBuffers.removeAll()
        let ending = request
        request = nil
        gapLock.unlock()
        ending?.endAudio()
        task?.finish()
        task = nil
        recognizer = nil
    }

    // MARK: - Private

    private func startTask(with rec: SFSpeechRecognizer, locale: Locale) {
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = rec.supportsOnDeviceRecognition

        // Swap to new request first so appendBuffer never sees nil between segments.
        gapLock.lock()
        let oldRequest = self.request
        self.request = req
        // Close the gap: replay what arrived while the old request was ended.
        // Done inside the lock so live buffers can't overtake the replay.
        let replay = gapBuffers
        gapBuffers.removeAll()
        isGapOpen = false
        for b in replay { req.append(b) }
        gapLock.unlock()
        // Do NOT cancel self.task here — if called from an isFinal callback the
        // task is already done; cancelling it triggers a second error callback
        // that would call stop() and fight the new task we just created.
        self.task = nil

        taskStartedAt = Date()
        let mode = rec.supportsOnDeviceRecognition ? "on-device" : "server"
        print("FrenchLive: starting recognition task (\(mode))")
        task = rec.recognitionTask(with: req) { [weak self] result, error in
            guard let self else { return }
            var restarted = false

            if let result = result {
                self.consecutiveQuickFailures = 0
                let transcription = result.bestTranscription
                let text = transcription.formattedString
                if result.isFinal {
                    self.cancelSilenceTimer()
                    if !text.isEmpty {
                        let tokens = transcription.segments.map {
                            WordToken(word: $0.substring, confidence: $0.confidence)
                        }
                        self.emitFinalResult(tokens: tokens, text: text)
                    } else if !self.lastPartialText.isEmpty {
                        // Apple's finalization can revise a non-empty partial down to
                        // an empty final (common for short/quiet utterances) — rescue
                        // the last known partial instead of silently dropping the
                        // chunk, same as the error-path rescue below.
                        self.emitFinalResult(tokens: self.lastPartialTokens, text: self.lastPartialText)
                    }
                    self.lastPartialText = ""
                    self.lastPartialTokens = []
                    if let rec = self.recognizer {
                        self.startTask(with: rec, locale: locale)
                    }
                    restarted = true
                } else {
                    // Keep the latest partial so we can rescue it if the task errors.
                    self.lastPartialText = text
                    self.lastPartialTokens = transcription.segments.map {
                        WordToken(word: $0.substring, confidence: $0.confidence)
                    }
                    self.onPartialResult?(text)
                    let wordCount = text.split(separator: " ").count
                    if wordCount >= Self.wordFlushThreshold {
                        self.scheduleFlush(text: text, after: Self.wordFlushDelay)
                    } else {
                        self.scheduleFlush(text: text, after: Self.silenceTimeout)
                    }
                }
            }
            if let error = error {
                let nsError = error as NSError
                print("FrenchLive: recognition error \(nsError.domain) \(nsError.code): \(nsError.localizedDescription)")
                if !restarted {
                    // A short utterance (<6 words) schedules its flush after a long
                    // silenceTimeout (3s). If the recognizer errors out (e.g. "no
                    // speech detected") before that timer fires — common during a
                    // long pause — the timer is left dangling. Left alone, it later
                    // fires against the NEW request created below, calling endAudio()
                    // on whatever the user is saying next and truncating it. Cancel it
                    // now so the fresh task below starts with no stale timer armed.
                    self.cancelSilenceTimer()

                    // This error follows whatever flush (if any) triggered the
                    // endAudio() call now failing — consume it once so it
                    // travels with the rescued final below, then clear it so a
                    // later, unrelated final can never inherit a stale id.
                    let flushID = self.pendingFlushID
                    self.pendingFlushID = nil

                    // Rescue any partial text the task accumulated before erroring
                    // so the sentence isn't silently dropped from the transcript.
                    let savedText = self.lastPartialText
                    let savedTokens = self.lastPartialTokens
                    self.lastPartialText = ""
                    self.lastPartialTokens = []
                    if !savedText.isEmpty {
                        self.onFinalResult?(savedTokens, savedText, self.speakerLabel(forFlush: flushID), flushID)
                    }

                    // After an explicit stop() (isRunning false, recognizer nil) the
                    // cancelled task still reports an error. That must NOT bring the
                    // recognizer back: it used to, which left a zombie recognizer
                    // spinning forever and starving the next session.
                    guard self.isRunning, let rec = self.recognizer else { return }

                    let lived = Date().timeIntervalSince(self.taskStartedAt)
                    self.consecutiveQuickFailures = lived < Self.quickFailureWindow ? self.consecutiveQuickFailures + 1 : 0
                    let delay = Self.restartDelay(consecutiveQuickFailures: self.consecutiveQuickFailures)
                    if delay == 0 {
                        // Zero-gap restart so no audio is dropped.
                        self.startTask(with: rec, locale: locale)
                    } else {
                        // Hold incoming audio while we wait; startTask replays it.
                        self.gapLock.lock(); self.isGapOpen = true; self.gapLock.unlock()
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                            guard let self, self.isRunning, let rec = self.recognizer else { return }
                            self.startTask(with: rec, locale: locale)
                        }
                    }
                }
            }
        }

        // End old request after new task is already receiving audio.
        oldRequest?.endAudio()
    }

    // MARK: - Speaker labels

    // Forget the speakers heard so far (call at the start of each session).
    func resetSpeakers() {
        voiceLock.lock()
        speakerClassifier.reset()
        chunkVoice.removeAll()
        voiceLock.unlock()
        pitchTracker.reset()
    }

    // Label for the chunk behind this final, e.g. "MS1" / "FS2"; nil when the
    // chunk had too little voiced speech to judge.
    private func speakerLabel(forFlush flushID: UUID?) -> String? {
        voiceLock.lock(); defer { voiceLock.unlock() }
        let stats: VoiceStats?
        if let flushID {
            stats = chunkVoice.removeValue(forKey: flushID)
        } else {
            stats = pitchTracker.cut()
        }
        guard let stats else { return nil }
        return speakerClassifier.assign(stats.medianF0)
    }

    // MARK: - Result emission

    private func emitFinalResult(tokens: [WordToken], text: String) {
        guard !tokens.isEmpty else { return }
        // Consume+clear here too: a NATURAL isFinal (Apple's own silence
        // detection, preempting our flush timer) leaves pendingFlushID nil,
        // which is correct — there's genuinely no speculative translation for
        // it. Clearing unconditionally prevents a stale id from ever leaking
        // into an unrelated later final.
        let flushID = pendingFlushID
        pendingFlushID = nil
        onFinalResult?(tokens, text, speakerLabel(forFlush: flushID), flushID)
    }

    // MARK: - Silence detection

    private func scheduleFlush(text: String, after delay: TimeInterval) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.silenceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let flushID = UUID()
                self.pendingFlushID = flushID
                if let stats = self.pitchTracker.cut() {
                    self.voiceLock.lock(); self.chunkVoice[flushID] = stats; self.voiceLock.unlock()
                }
                self.onFlushReady?(flushID, text)
                self.gapLock.lock()
                self.isGapOpen = true
                let ending = self.request
                self.gapLock.unlock()
                ending?.endAudio()
            }
            self.silenceWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func cancelSilenceTimer() {
        DispatchQueue.main.async { [weak self] in
            self?.silenceWorkItem?.cancel()
            self?.silenceWorkItem = nil
        }
    }
}
