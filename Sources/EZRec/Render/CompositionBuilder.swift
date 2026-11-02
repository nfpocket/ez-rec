import AVFoundation
import CoreImage
import Foundation

enum EZRecError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let m): return m }
    }
}

/// Builds the edited timeline (cuts applied) and the Core Image based video
/// composition that draws the cursor, zoom and captions.
enum CompositionBuilder {
    static let timescale: CMTimeScale = 60000

    static func cmTime(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: timescale)
    }

    static func buildTimeline(asset: AVAsset, map: EditMap) async throws -> (AVMutableComposition, AVAudioMix?) {
        let composition = AVMutableComposition()
        guard let srcVideo = try await asset.loadTracks(withMediaType: .video).first else {
            throw EZRecError.message("The recording has no video track.")
        }
        let srcAudio = try await asset.loadTracks(withMediaType: .audio).first
        let videoRange = try await srcVideo.load(.timeRange)
        let audioRange = try await srcAudio?.load(.timeRange)

        guard let videoTrack = composition.addMutableTrack(withMediaType: .video,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw EZRecError.message("Could not create the video timeline.")
        }
        videoTrack.preferredTransform = try await srcVideo.load(.preferredTransform)
        let audioTrack = srcAudio == nil ? nil
            : composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        var cursor = CMTime.zero
        for k in map.kept {
            let range = CMTimeRange(start: cmTime(k.start), end: cmTime(k.end))
            let vRange = range.intersection(videoRange)
            if !vRange.isEmpty {
                try videoTrack.insertTimeRange(vRange, of: srcVideo, at: cursor + (vRange.start - range.start))
            }
            if let srcAudio, let audioTrack, let audioRange {
                let aRange = range.intersection(audioRange)
                if !aRange.isEmpty {
                    try audioTrack.insertTimeRange(aRange, of: srcAudio, at: cursor + (aRange.start - range.start))
                }
            }
            cursor = cursor + range.duration
        }

        // Short volume ramps at every join so cuts don't click.
        var audioMix: AVAudioMix?
        if let audioTrack, !map.joinPoints.isEmpty {
            let params = AVMutableAudioMixInputParameters(track: audioTrack)
            let fade = 0.025
            for p in map.joinPoints {
                params.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                                     timeRange: CMTimeRange(start: cmTime(max(0, p - fade)), end: cmTime(p)))
                params.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1,
                                     timeRange: CMTimeRange(start: cmTime(p), end: cmTime(p + fade)))
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            audioMix = mix
        }
        return (composition, audioMix)
    }

    static func videoComposition(for composition: AVAsset, renderer: FrameRenderer,
                                 renderSize: CGSize) async throws -> AVVideoComposition {
        let size = renderSize
        let vc = try await AVMutableVideoComposition.videoComposition(with: composition) { request in
            let t = request.compositionTime.seconds
            let image = renderer.render(source: request.sourceImage, outputTime: t.isFinite ? t : 0, outputSize: size)
            request.finish(with: image, context: renderer.ciContext)
        }
        vc.renderSize = renderSize
        vc.frameDuration = CMTime(value: 1, timescale: 60)
        return vc
    }

    /// Even pixel dimensions that fit `size` inside `maxWidth`×`maxHeight`.
    static func fittedSize(_ size: CGSize, maxWidth: Double, maxHeight: Double) -> CGSize {
        let scale = min(1, min(maxWidth / size.width, maxHeight / size.height))
        func even(_ v: Double) -> Double { max(2, (v * scale / 2).rounded() * 2) }
        return CGSize(width: even(size.width), height: even(size.height))
    }
}

// MARK: - Export

enum ExportResolution: String, CaseIterable, Identifiable {
    case original, p1080, p720
    var id: String { rawValue }
    var label: String {
        switch self {
        case .original: return "Original"
        case .p1080: return "1080p"
        case .p720: return "720p"
        }
    }

    func size(for source: CGSize) -> CGSize {
        switch self {
        case .original: return CompositionBuilder.fittedSize(source, maxWidth: 3840, maxHeight: 2400)
        case .p1080: return CompositionBuilder.fittedSize(source, maxWidth: 1920, maxHeight: 1200)
        case .p720: return CompositionBuilder.fittedSize(source, maxWidth: 1280, maxHeight: 800)
        }
    }
}

enum Exporter {
    static func export(videoURL: URL, snapshot: RenderSnapshot, resolution: ExportResolution,
                       to outputURL: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: videoURL)
        let (composition, audioMix) = try await CompositionBuilder.buildTimeline(asset: asset, map: snapshot.map)
        let renderSize = resolution.size(for: snapshot.project.videoSize)
        let renderer = FrameRenderer(state: RenderState(snapshot), highQuality: true)
        let videoComposition = try await CompositionBuilder.videoComposition(
            for: composition, renderer: renderer, renderSize: renderSize)

        // H.264 for maximum compatibility (Slack, browsers, Keynote...). Above
        // 4K-ish widths the H.264 encoder gives up, so use HEVC there.
        let preset = renderSize.width > 4096 || renderSize.height > 2304
            ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw EZRecError.message("Could not create an export session.")
        }
        session.videoComposition = videoComposition
        session.audioMix = audioMix
        session.shouldOptimizeForNetworkUse = true

        try? FileManager.default.removeItem(at: outputURL)
        let monitor = Task {
            for await state in session.states(updateInterval: 0.1) {
                if case .exporting(let p) = state { progress(p.fractionCompleted) }
            }
        }
        defer { monitor.cancel() }
        try await session.export(to: outputURL, as: .mp4)
        progress(1)
    }

    /// SubRip subtitles in *output* time (after cuts).
    static func srt(captions: [Caption], map: EditMap) -> String {
        func stamp(_ t: Double) -> String {
            let ms = Int((max(0, t) * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000)
        }
        var out = ""
        var index = 1
        for c in captions.sorted(by: { $0.start < $1.start }) {
            let text = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let a = map.outputTime(source: c.start)
            let b = map.outputTime(source: c.end)
            guard b - a > 0.05 else { continue }  // caption was cut out entirely
            out += "\(index)\n\(stamp(a)) --> \(stamp(b))\n\(text)\n\n"
            index += 1
        }
        return out
    }
}
