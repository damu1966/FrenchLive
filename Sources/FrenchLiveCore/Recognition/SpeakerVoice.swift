// Sources/FrenchLiveCore/Recognition/SpeakerVoice.swift
import Foundation
import AVFoundation

// Apple's SFSpeechRecognizer gives no speaker identity, so speakers are told
// apart from the voice itself: PitchTracker measures the fundamental frequency
// (F0) of the audio between two chunk cuts, SpeakerClassifier turns a chunk's
// median F0 into a stable label such as "MS1" (male speaker 1) or "FS2".
//
// Pitch alone is a coarse signal. Male vs female is usually reliable (adult
// male F0 ~85-155 Hz, female ~165-255 Hz); telling two same-sex voices apart
// only works when their pitch differs by a few semitones.

struct VoiceStats: Equatable {
    let medianF0: Double      // Hz
    let voicedFrames: Int     // 20 ms hops that contained clearly voiced speech
}

// Thread-safe: process() runs on the audio thread, cut() on the main /
// recognition threads.
final class PitchTracker {
    static let minF0 = 70.0
    static let maxF0 = 400.0
    // ~120 ms of voiced speech; below this a chunk is too unvoiced to judge.
    static let minVoicedFrames = 6

    private let lock = NSLock()
    private var pending: [Float] = []   // samples not yet consumed by a full frame
    private var f0s: [Double] = []
    private var sampleRate: Double = 0

    func process(_ buffer: AVAudioPCMBuffer) {
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        var samples = [Float](repeating: 0, count: n)
        if let ch = buffer.floatChannelData {
            for i in 0..<n { samples[i] = ch[0][i] }
        } else if let ch = buffer.int16ChannelData {
            for i in 0..<n { samples[i] = Float(ch[0][i]) / 32768 }
        } else {
            return
        }
        process(samples: samples, sampleRate: buffer.format.sampleRate)
    }

    func process(samples: [Float], sampleRate sr: Double) {
        guard sr >= 8000 else { return }
        lock.lock(); defer { lock.unlock() }
        if sr != sampleRate { sampleRate = sr; pending.removeAll() }
        pending.append(contentsOf: samples)
        let frame = Int(sr * 0.04)
        let hop = Int(sr * 0.02)
        var start = 0
        while start + frame <= pending.count {
            if let f0 = Self.estimateF0(pending, start: start, length: frame, sampleRate: sr) {
                f0s.append(f0)
            }
            start += hop
        }
        if start > 0 { pending.removeFirst(min(start, pending.count)) }
        if f0s.count > 6000 { f0s.removeFirst(f0s.count - 6000) }   // runaway guard
    }

    // Median F0 of everything heard since the previous cut, then start fresh.
    func cut() -> VoiceStats? {
        lock.lock(); defer { lock.unlock() }
        let values = f0s
        f0s.removeAll(keepingCapacity: true)
        guard values.count >= Self.minVoicedFrames else { return nil }
        let sorted = values.sorted()
        return VoiceStats(medianF0: sorted[sorted.count / 2], voicedFrames: values.count)
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        pending.removeAll()
        f0s.removeAll()
    }

    // Normalized autocorrelation pitch estimate for one frame; nil if the frame
    // is quiet or not clearly voiced.
    static func estimateF0(_ x: [Float], start: Int, length: Int, sampleRate sr: Double) -> Double? {
        var mean: Float = 0
        for i in 0..<length { mean += x[start + i] }
        mean /= Float(length)
        var d = [Float](repeating: 0, count: length)
        var energy: Float = 0
        for i in 0..<length {
            let v = x[start + i] - mean
            d[i] = v
            energy += v * v
        }
        guard (energy / Float(length)).squareRoot() > 0.005 else { return nil }   // silence gate

        let minLag = Int(sr / maxF0)
        let maxLag = min(Int(sr / minF0), length / 2)
        guard minLag >= 2, maxLag > minLag + 4 else { return nil }

        var r = [Float](repeating: 0, count: maxLag + 2)
        for lag in (minLag - 1)...(maxLag + 1) {
            var cross: Float = 0, e1: Float = 0, e2: Float = 0
            let n = length - lag
            for i in 0..<n {
                let a = d[i], b = d[i + lag]
                cross += a * b; e1 += a * a; e2 += b * b
            }
            let denom = (e1 * e2).squareRoot()
            r[lag] = denom > 0 ? cross / denom : 0
        }

        var bestLag = minLag
        for lag in minLag...maxLag where r[lag] > r[bestLag] { bestLag = lag }
        guard r[bestLag] >= 0.5 else { return nil }                               // not voiced enough

        // A peak at 2T or 3T is as tall as the one at T (octave error): prefer
        // the shortest lag whose peak is nearly as strong.
        for k in [4, 3, 2] {
            let cand = Int((Double(bestLag) / Double(k)).rounded())
            guard cand >= minLag else { continue }
            var l = cand
            for t in max(minLag, cand - 2)...min(maxLag, cand + 2) where r[t] > r[l] { l = t }
            if r[l] >= 0.85 * r[bestLag] { bestLag = l; break }
        }

        // Parabolic interpolation around the peak for sub-sample resolution.
        var lag = Double(bestLag)
        if bestLag > minLag, bestLag < maxLag {
            let a = Double(r[bestLag - 1]), b = Double(r[bestLag]), c = Double(r[bestLag + 1])
            let denom = a - 2 * b + c
            if denom != 0 { lag += 0.5 * (a - c) / denom }
        }
        let f0 = sr / lag
        return (minF0...maxF0).contains(f0) ? f0 : nil
    }
}

// Turns chunk pitch into speaker labels, learning speakers as they appear.
struct SpeakerClassifier {
    enum Gender: String { case male = "M", female = "F" }

    struct Speaker: Equatable {
        let gender: Gender
        let number: Int
        var meanF0: Double
        var count: Int
        var label: String { "\(gender.rawValue)S\(number)" }
    }

    // Below this a NEW speaker is called male, at or above it female.
    static let genderSplitHz = 165.0
    // A chunk joins the nearest known speaker if within this many semitones.
    static let toleranceSemitones = 3.0
    // Past this many speakers, chunks go to the nearest one instead of spawning noise.
    static let maxSpeakers = 6

    private(set) var speakers: [Speaker] = []

    mutating func assign(_ f0: Double) -> String {
        var nearest: Int?
        var nearestDistance = Double.infinity
        for (i, s) in speakers.enumerated() {
            let d = abs(12 * log2(f0 / s.meanF0))
            if d < nearestDistance { nearestDistance = d; nearest = i }
        }
        if let i = nearest, nearestDistance <= Self.toleranceSemitones || speakers.count >= Self.maxSpeakers {
            let weight = 1.0 / Double(min(speakers[i].count + 1, 12))   // adapt, but slowly
            speakers[i].meanF0 += (f0 - speakers[i].meanF0) * weight
            speakers[i].count += 1
            return speakers[i].label
        }
        let gender: Gender = f0 < Self.genderSplitHz ? .male : .female
        let number = speakers.filter { $0.gender == gender }.count + 1
        let speaker = Speaker(gender: gender, number: number, meanF0: f0, count: 1)
        speakers.append(speaker)
        return speaker.label
    }

    mutating func reset() { speakers.removeAll() }
}
