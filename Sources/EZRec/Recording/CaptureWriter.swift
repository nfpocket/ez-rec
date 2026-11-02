import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

/// Receives ScreenCaptureKit sample buffers (screen + microphone) and writes
/// them to a QuickTime movie. All work happens on `queue`.
final class CaptureWriter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "ezrec.capture", qos: .userInteractive)
    let url: URL

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?

    private var firstPTS: CMTime?
    private var lastVideoPTS: CMTime = .invalid
    private var lastPixelBuffer: CVPixelBuffer?
    private var stopped = false
    private(set) var frameCount = 0

    /// Called (on `queue`) with the host time of the first frame.
    var onFirstFrame: ((CMTime) -> Void)?
    /// Called (on the main queue) if the stream dies unexpectedly.
    var onStreamError: ((Error) -> Void)?

    init(url: URL, width: Int, height: Int, withAudio: Bool) throws {
        self.url = url
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let bitrate = max(6_000_000, min(40_000_000, width * height * 3))
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: 60,
                AVVideoAllowFrameReorderingKey: false,
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        videoInput.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)
        writer.add(videoInput)

        if withAudio {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            ])
            input.expectsMediaDataInRealTime = true
            writer.add(input)
            audioInput = input
        } else {
            audioInput = nil
        }
        super.init()
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, !stopped else { return }
        switch type {
        case .screen: handleVideo(sampleBuffer)
        case .microphone: handleAudio(sampleBuffer)
        default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.onStreamError?(error) }
    }

    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }

        let pts = sampleBuffer.presentationTimeStamp
        if firstPTS == nil {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: pts)
            firstPTS = pts
            onFirstFrame?(pts)
        }
        guard videoInput.isReadyForMoreMediaData, pts > lastVideoPTS || !lastVideoPTS.isValid else { return }
        if adaptor.append(pixelBuffer, withPresentationTime: pts) {
            lastVideoPTS = pts
            lastPixelBuffer = pixelBuffer
            frameCount += 1
        }
    }

    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard let first = firstPTS, let audioInput, audioInput.isReadyForMoreMediaData,
              sampleBuffer.presentationTimeStamp >= first else { return }
        audioInput.append(sampleBuffer)
    }

    // MARK: Finish

    struct Result {
        let firstFrameHostTime: Double
        let duration: Double
    }

    /// Stops accepting samples and finalises the movie. `stopHostTime` is the
    /// host-clock time the user pressed stop.
    func finish(stopHostTime: CMTime) async throws -> Result {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
            queue.async {
                self.stopped = true
                guard let first = self.firstPTS, self.writer.status == .writing else {
                    self.writer.cancelWriting()
                    cont.resume(throwing: self.writer.error ?? EZRecError.message(
                        "No video frames were captured. Check the Screen Recording permission in System Settings."))
                    return
                }
                // The screen only delivers frames when something changes, so
                // repeat the last frame to cover a static ending.
                let frameDur = CMTime(value: 1, timescale: 60)
                var end = max(stopHostTime, self.lastVideoPTS + frameDur)
                if let pb = self.lastPixelBuffer, stopHostTime - frameDur > self.lastVideoPTS,
                   self.videoInput.isReadyForMoreMediaData {
                    if self.adaptor.append(pb, withPresentationTime: stopHostTime - frameDur) {
                        end = stopHostTime
                    }
                }
                self.lastPixelBuffer = nil
                self.videoInput.markAsFinished()
                self.audioInput?.markAsFinished()
                self.writer.endSession(atSourceTime: end)
                self.writer.finishWriting {
                    if self.writer.status == .completed {
                        cont.resume(returning: Result(firstFrameHostTime: first.seconds,
                                                      duration: (end - first).seconds))
                    } else {
                        cont.resume(throwing: self.writer.error ?? EZRecError.message("Could not finish the recording."))
                    }
                }
            }
        }
    }

    func cancel() {
        queue.async {
            self.stopped = true
            self.lastPixelBuffer = nil
            if self.writer.status == .writing { self.writer.cancelWriting() }
            try? FileManager.default.removeItem(at: self.url)
        }
    }
}

/// Samples the mouse position at 120 Hz and records clicks, timestamped with
/// the same host clock ScreenCaptureKit uses for frames.
@MainActor
final class CursorTracker {
    private var samples: [(t: Double, x: Double, y: Double)] = []
    private var clicks: [(t: Double, x: Double, y: Double, right: Bool)] = []
    private var timer: Timer?
    private var monitor: Any?
    private let bounds: CGRect   // recorded region in global coordinates, top-left origin, points

    init(region: CGRect) {
        bounds = region
        samples.reserveCapacity(120 * 600)
    }

    static func hostNow() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    func start() {
        sample()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let loc = CGEvent(source: nil)?.location else { return }
                let p = self.normalize(loc)
                self.clicks.append((Self.hostNow(), p.x, p.y, event.type == .rightMouseDown))
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func normalize(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - bounds.minX) / bounds.width, y: (p.y - bounds.minY) / bounds.height)
    }

    private func sample() {
        guard let loc = CGEvent(source: nil)?.location else { return }
        let p = normalize(loc)
        if let last = samples.last, abs(last.x - p.x) < 1e-7, abs(last.y - p.y) < 1e-7,
           samples.count >= 2, abs(samples[samples.count - 2].x - p.x) < 1e-7, abs(samples[samples.count - 2].y - p.y) < 1e-7 {
            // Stationary: just move the latest sample's timestamp forward to keep files small.
            samples[samples.count - 1].t = Self.hostNow()
            return
        }
        samples.append((Self.hostNow(), p.x, p.y))
    }

    func makeRecording(firstFrameHostTime t0: Double) -> CursorRecording {
        CursorRecording(
            displayPointWidth: bounds.width,
            displayPointHeight: bounds.height,
            samples: samples.map { .init(t: $0.t - t0, x: $0.x, y: $0.y) },
            clicks: clicks.map { .init(t: $0.t - t0, x: $0.x, y: $0.y, right: $0.right) })
    }
}
