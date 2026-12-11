import Testing
@testable import FrenchLiveCore

@Suite struct RecognizerBackoffTests {
    @Test func firstFailuresRetryImmediately() {
        #expect(SpeechRecognizer.restartDelay(consecutiveQuickFailures: 0) == 0)
        #expect(SpeechRecognizer.restartDelay(consecutiveQuickFailures: 1) == 0)
    }
    @Test func laterFailuresBackOffAndCap() {
        #expect(SpeechRecognizer.restartDelay(consecutiveQuickFailures: 2) == 0.25)
        #expect(SpeechRecognizer.restartDelay(consecutiveQuickFailures: 3) == 0.5)
        #expect(SpeechRecognizer.restartDelay(consecutiveQuickFailures: 4) == 1.0)
        #expect(SpeechRecognizer.restartDelay(consecutiveQuickFailures: 50) == 5.0)
    }
}
