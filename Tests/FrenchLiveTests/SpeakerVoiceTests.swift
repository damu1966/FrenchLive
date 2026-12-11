import Testing
import Foundation
@testable import FrenchLiveCore

// Synthetic harmonic "voice" of a known pitch, in odd-sized pieces like real audio.
private func tracked(_ f0: Double, sampleRate sr: Double = 16000, noise: Float = 0.02) -> VoiceStats? {
    let n = Int(sr), t = PitchTracker()
    var phase = 0.0
    let samples: [Float] = (0..<n).map { _ in
        phase += 2 * Double.pi * f0 / sr
        var v = 0.0
        for h in 1...10 { v += sin(Double(h) * phase) / Double(h) }
        return Float(v * 0.15) + Float.random(in: -noise...noise)
    }
    var i = 0
    while i < n { let k = min(1500, n - i); t.process(samples: Array(samples[i..<i + k]), sampleRate: sr); i += k }
    return t.cut()
}

@Suite struct PitchTrackerTests {
    @Test(arguments: [95.0, 120, 150, 180, 210, 250])
    func estimatesPitchWithin3Percent(f0: Double) throws {
        let stats = try #require(tracked(f0))
        #expect(abs(stats.medianF0 - f0) / f0 < 0.03)
    }
    @Test func worksAtNativeMicRate() throws {
        let stats = try #require(tracked(120, sampleRate: 48000))
        #expect(abs(stats.medianF0 - 120) / 120 < 0.03)
    }
    @Test func silenceAndNoiseAreUnvoiced() {
        let silent = PitchTracker()
        silent.process(samples: [Float](repeating: 0, count: 16000), sampleRate: 16000)
        #expect(silent.cut() == nil)
        let noise = PitchTracker()
        noise.process(samples: (0..<16000).map { _ in Float.random(in: -0.3...0.3) }, sampleRate: 16000)
        #expect(noise.cut() == nil)
    }
    @Test func cutStartsFresh() {
        let t = PitchTracker()
        t.process(samples: (0..<8000).map { Float(sin(Double($0) * 2 * .pi * 120 / 16000)) * 0.3 }, sampleRate: 16000)
        _ = t.cut()
        #expect(t.cut() == nil)
    }
}

@Suite struct SpeakerClassifierTests {
    @Test func labelsByGenderAndRecognisesReturningSpeakers() {
        var c = SpeakerClassifier()
        #expect(c.assign(115) == "MS1")
        #expect(c.assign(210) == "FS1")
        #expect(c.assign(118) == "MS1")
        #expect(c.assign(205) == "FS1")
    }
    @Test func separatesSameSexVoicesFarEnoughApart() {
        var c = SpeakerClassifier()
        _ = c.assign(110)
        #expect(c.assign(140) == "MS2")   // ~4 semitones
        #expect(c.assign(112) == "MS1")
    }
    @Test func neverExceedsTheSpeakerCap() {
        var c = SpeakerClassifier()
        for f in [100.0, 130, 170, 220, 260, 300, 350, 400] { _ = c.assign(f) }
        #expect(c.speakers.count <= SpeakerClassifier.maxSpeakers)
    }
}
