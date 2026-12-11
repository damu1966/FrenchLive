import Testing
@testable import FrenchLiveCore

@Suite struct PartialTranslationCacheTests {
    @Test func ignoresShortPartials() {
        var c = PartialTranslationCache()
        #expect(c.offer("bonjour tout") == nil)
    }

    @Test func onlyOneInFlightAndChasesNewest() {
        var c = PartialTranslationCache()
        #expect(c.offer("bonjour tout le") == "bonjour tout le")
        #expect(c.offer("bonjour tout le monde") == nil)       // busy
        #expect(c.finished(text: "bonjour tout le", english: "Hello everyone") == "bonjour tout le monde")
    }

    @Test func lookupHitsOnlyExactText() {
        var c = PartialTranslationCache()
        _ = c.offer("bonjour tout le monde")
        _ = c.finished(text: "bonjour tout le monde", english: "Hello everyone")
        #expect(c.lookup("bonjour tout le monde") == "Hello everyone")
        #expect(c.lookup("bonjour tout le monde ici") == nil)
    }

    @Test func failureIsNotCached() {
        var c = PartialTranslationCache()
        _ = c.offer("bonjour tout le monde")
        _ = c.finished(text: "bonjour tout le monde", english: "[translation unavailable]")
        #expect(c.lookup("bonjour tout le monde") == nil)
    }

    @Test func staleResultIsIgnored() {
        var c = PartialTranslationCache()
        _ = c.offer("un deux trois")
        #expect(c.finished(text: "autre texte ici", english: "x") == nil)
    }

    @Test func doesNotRetranslateCachedText() {
        var c = PartialTranslationCache()
        _ = c.offer("un deux trois")
        _ = c.finished(text: "un deux trois", english: "one two three")
        #expect(c.offer("un deux trois") == nil)
    }

    @Test func failedTextIsNotRetriedInALoop() {
        var c = PartialTranslationCache()
        _ = c.offer("un deux trois")
        #expect(c.finished(text: "un deux trois", english: "[translation unavailable]") == nil)
        #expect(c.offer("un deux trois") == nil)
    }
}
