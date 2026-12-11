// Tests/FrenchLiveTests/PendingFlushTests.swift
import Testing
import Foundation
@testable import FrenchLiveCore

@Suite struct PendingFlushTests {

    @Test func testNoPendingFlushReturnsNone() {
        let result = resolveFlush(nil)
        guard case .none = result else {
            Issue.record("expected .none, got \(result)")
            return
        }
    }

    @Test func testResolvedEnglishReturnsReady() {
        let pending = PendingFlush(id: UUID(), text: "Bonjour le monde", english: "Hello world", entryID: nil)
        let result = resolveFlush(pending)
        guard case .ready(let english) = result else {
            Issue.record("expected .ready, got \(result)")
            return
        }
        #expect(english == "Hello world")
    }

    @Test func testUnresolvedEnglishReturnsPendingText() {
        let pending = PendingFlush(id: UUID(), text: "Bonjour le monde", english: nil, entryID: nil)
        let result = resolveFlush(pending)
        guard case .pendingText = result else {
            Issue.record("expected .pendingText, got \(result)")
            return
        }
    }
}

@Suite struct ShouldKeepFinalTests {
    @Test func keepsOneWordLines() {
        #expect(shouldKeepFinal("Merci."))
        #expect(shouldKeepFinal("Oui"))
    }
    @Test func keepsNumbers() { #expect(shouldKeepFinal("8")) }
    @Test func dropsEmptyAndPunctuationOnly() {
        #expect(!shouldKeepFinal(""))
        #expect(!shouldKeepFinal("   "))
        #expect(!shouldKeepFinal("..."))
    }
}

@Suite struct NeedsRetranslationTests {
    @Test func identicalTextNeedsNothing() {
        #expect(!needsRetranslation(translated: "Parce que c'était rare", final: "Parce que c'était rare"))
    }
    @Test func caseAndPunctuationAreIgnored() {
        #expect(!needsRetranslation(translated: "merci beaucoup", final: "Merci, beaucoup."))
    }
    @Test func extraTrailingWordsTriggerRedo() {
        #expect(needsRetranslation(translated: "En particulier dans l'épopée chaire y",
                                   final: "En particulier dans l'épopée chez maire il y a une"))
    }
    @Test func revisedWordTriggersRedo() {
        #expect(needsRetranslation(translated: "Précaire malmené par une mère sombre",
                                   final: "Précaire malmené par une mer sombre"))
    }
}

