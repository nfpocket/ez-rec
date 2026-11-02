import AVFoundation
import Foundation

/// Loudness envelope of the recording's audio, used for the waveform display
/// and for finding pauses.
struct AudioAnalysis: Sendable {
    static let frameRate = 50.0                     // 20 ms analysis frames
    /// Loudness per frame in dBFS (−100 = digital silence).
    var levelsDB: [Float]
    /// Threshold picked automatically from the recording's noise floor.
    var autoThresholdDB: Double

    var isEmpty: Bool { levelsDB.isEmpty }
}

enum AudioAnalyzer {
    static let sampleRate = 16000.0

    /// Decodes the audio track to 16 kHz mono, computes the loudness envelope
    /// and (optionally) writes a WAV file aligned to source time for speech recognition.
    static func analyze(asset: AVAsset, writeWAVTo wavURL: URL?) async throws -> AudioAnalysis? {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? EZRecError.message("Could not read the audio track.")
        }

        var audioFile: AVAudioFile?
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        if let wavURL {
            try? FileManager.default.removeItem(at: wavURL)
            audioFile = try AVAudioFile(forWriting: wavURL, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
        }

        let frameLength = Int(sampleRate / AudioAnalysis.frameRate)   // 320 samples
        var levels: [Float] = []
        var acc: Double = 0
        var accCount = 0
        var started = false

        func consume(_ samples: UnsafeBufferPointer<Float>) throws {
            for v in samples {
                acc += Double(v) * Double(v)
                accCount += 1
                if accCount == frameLength {
                    let rms = sqrt(acc / Double(frameLength))
                    levels.append(Float(20 * log10(max(rms, 1e-5))))
                    acc = 0; accCount = 0
                }
            }
            if let audioFile, samples.count > 0,
               let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) {
                buffer.frameLength = AVAudioFrameCount(samples.count)
                buffer.floatChannelData![0].update(from: samples.baseAddress!, count: samples.count)
                try audioFile.write(from: buffer)
            }
        }

        while let sampleBuffer = output.copyNextSampleBuffer() {
            if !started {
                started = true
                // Pad so that sample 0 corresponds to source time 0.
                let offset = sampleBuffer.presentationTimeStamp.seconds
                if offset.isFinite && offset > 0 {
                    let zeros = [Float](repeating: 0, count: Int(offset * sampleRate))
                    try zeros.withUnsafeBufferPointer { try consume($0) }
                }
            }
            guard let block = sampleBuffer.dataBuffer else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var data = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = data.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            guard status == noErr else { continue }
            try data.withUnsafeBufferPointer { try consume($0) }
        }
        if reader.status == .failed { throw reader.error ?? EZRecError.message("Audio decoding failed.") }

        return AudioAnalysis(levelsDB: levels, autoThresholdDB: autoThreshold(levels))
    }

    static func autoThreshold(_ levels: [Float]) -> Double {
        let sorted = levels.filter { $0 > -99 }.sorted()
        guard sorted.count > 10 else { return -45 }
        let noise = Double(sorted[Int(Double(sorted.count) * 0.10)])
        let speech = Double(sorted[Int(Double(sorted.count) * 0.92)])
        let threshold = speech - noise < 12 ? noise + 6 : noise + (speech - noise) * 0.35
        return min(max(threshold, -65), -20)
    }

    /// Ranges of the source that are quiet for at least `minDuration`, shrunk by
    /// `padding` on each side so speech isn't clipped.
    static func silences(in analysis: AudioAnalysis, thresholdDB: Double, minDuration: Double,
                         padding: Double, duration: Double) -> [TimeRange] {
        let levels = analysis.levelsDB
        guard !levels.isEmpty else { return [] }
        let fr = AudioAnalysis.frameRate

        // Voice activity, ignoring very short blips (mouse clicks, key taps).
        var voiced = levels.map { Double($0) > thresholdDB }
        let minBlip = Int(0.08 * fr)
        var i = 0
        while i < voiced.count {
            if voiced[i] {
                var j = i
                while j < voiced.count && voiced[j] { j += 1 }
                if j - i < minBlip { for k in i..<j { voiced[k] = false } }
                i = j
            } else { i += 1 }
        }

        var result: [TimeRange] = []
        // Anything after the analysed audio counts as silence too.
        let totalFrames = max(voiced.count, Int(duration * fr))
        i = 0
        while i < totalFrames {
            let isVoiced = i < voiced.count ? voiced[i] : false
            if isVoiced { i += 1; continue }
            var j = i
            while j < totalFrames && !(j < voiced.count ? voiced[j] : false) { j += 1 }
            let start = Double(i) / fr
            let end = min(duration, Double(j) / fr)
            if end - start >= minDuration {
                let a = start <= 0.001 ? 0 : start + padding
                let b = end >= duration - 0.001 ? duration : end - padding
                if b - a > 0.05 { result.append(TimeRange(start: a, end: b)) }
            }
            i = j
        }
        return result
    }
}
