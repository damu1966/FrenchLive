// Sources/FrenchLiveCore/Session/PartialTranslationCache.swift
import Foundation

// Pre-translates the live partial transcript so that, by the time
// SpeechRecognizer cuts a chunk (onFlushReady), the English for that exact
// text is often already sitting here and can be shown with no wait.
//
// Pure value logic, main-thread only (SessionManager owns one per stream).
// At most ONE translation is in flight; partials that arrive meanwhile only
// update `latestText`, and when the in-flight call returns we chase the
// newest text. That keeps the call rate bounded by translation speed rather
// than by the 5-10 partials/sec the recognizer emits.
struct PartialTranslationCache {
    static let minWords = 3

    private(set) var latestText = ""
    private var inFlightText: String?
    // Last text we sent out, success or not — never retried, so a failing
    // translator can't turn into a tight request loop.
    private var lastAttempted = ""
    private var cachedText = ""
    private var cachedEnglish: String?

    // A new partial arrived. Returns the text the caller should translate now,
    // or nil if a call is already in flight / nothing new to translate.
    mutating func offer(_ text: String) -> String? {
        latestText = text
        guard inFlightText == nil else { return nil }
        return startIfWorthwhile(text)
    }

    // A translation for `text` came back. Returns the next text to translate
    // (the newest partial, if it moved on), or nil.
    mutating func finished(text: String, english: String) -> String? {
        guard inFlightText == text else { return nil }
        inFlightText = nil
        // Failure placeholders ("[translation unavailable]") must never be reused.
        if !english.isEmpty, !english.hasPrefix("[") {
            cachedText = text
            cachedEnglish = english
        }
        return startIfWorthwhile(latestText)
    }

    // English for exactly this text, if already translated.
    func lookup(_ text: String) -> String? {
        text == cachedText ? cachedEnglish : nil
    }

    mutating func reset() {
        latestText = ""
        inFlightText = nil
        lastAttempted = ""
        cachedText = ""
        cachedEnglish = nil
    }

    private mutating func startIfWorthwhile(_ text: String) -> String? {
        guard text != cachedText, text != lastAttempted,
              text.split(separator: " ").count >= Self.minWords
        else { return nil }
        inFlightText = text
        lastAttempted = text
        return text
    }
}
