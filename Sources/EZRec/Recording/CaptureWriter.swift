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

/// Samples the mouse position at 120 Hz and records clicks, scrolling and
/// (optionally) key presses, timestamped with the same host clock
/// ScreenCaptureKit uses for frames.
@MainActor
final class CursorTracker {
    private var samples: [(t: Double, x: Double, y: Double)] = []
    private var clicks: [(t: Double, x: Double, y: Double, right: Bool)] = []
    private var scrolls: [CursorRecording.Scroll] = []
    private var keys: [CursorRecording.Key] = []
    private var timer: Timer?
    private var monitors: [Any] = []
    private var keyTap: KeyTap?
    private let recordKeys: Bool
    private let bounds: CGRect   // recorded region in global coordinates, top-left origin, points

    init(region: CGRect, recordKeys: Bool = false) {
        bounds = region
        self.recordKeys = recordKeys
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
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let loc = CGEvent(source: nil)?.location else { return }
                let p = self.normalize(loc)
                self.clicks.append((Self.hostNow(), p.x, p.y, event.type == .rightMouseDown))
            }
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.recordScroll(event) }
        }) { monitors.append(m) }
        if recordKeys {
            let tap = KeyTap { [weak self] event in self?.recordKey(event) }
            if tap.start() { keyTap = tap } else { NSLog("EZRec: could not listen to the keyboard (Input Monitoring permission?)") }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors = []
        keyTap?.stop()
        keyTap = nil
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

    private func recordScroll(_ event: NSEvent) {
        // Momentum (the glide after the fingers lift) isn't the user scrolling.
        guard event.momentumPhase.isEmpty else { return }
        let factor = event.hasPreciseScrollingDeltas ? 1.0 : 10.0      // lines → roughly points
        let dx = event.scrollingDeltaX * factor, dy = event.scrollingDeltaY * factor
        guard dx != 0 || dy != 0 else { return }
        scrolls.append(.init(t: Self.hostNow(), dx: dx, dy: dy))
    }

    private func recordKey(_ event: CGEvent) {
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        // Held keys repeat; only a held ⌫ matters (it deletes more of the typed text).
        if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 && code != 51 { return }
        let flags = event.flags
        var mods = KeyMods()
        if flags.contains(.maskShift) { mods.insert(.shift) }
        if flags.contains(.maskControl) { mods.insert(.control) }
        if flags.contains(.maskAlternate) { mods.insert(.option) }
        if flags.contains(.maskCommand) { mods.insert(.command) }
        let ns = NSEvent(cgEvent: event)
        keys.append(.init(t: Self.hostNow(), code: code, mods: mods.rawValue,
                          chars: ns?.characters ?? "", base: ns?.charactersIgnoringModifiers ?? ""))
    }

    func makeRecording(firstFrameHostTime t0: Double) -> CursorRecording {
        CursorRecording(
            displayPointWidth: bounds.width,
            displayPointHeight: bounds.height,
            samples: samples.map { .init(t: $0.t - t0, x: $0.x, y: $0.y) },
            clicks: clicks.map { .init(t: $0.t - t0, x: $0.x, y: $0.y, right: $0.right) },
            scrolls: scrolls.map { .init(t: $0.t - t0, dx: $0.dx, dy: $0.dy) },
            keys: keys.map { .init(t: $0.t - t0, code: $0.code, mods: $0.mods, chars: $0.chars, base: $0.base) })
    }
}

/// The "record keystrokes" setting and the permission it needs (Input Monitoring).
enum KeyCapture {
    static let defaultsKey = "keysEnabled"
    private static let askedKey = "keysPermissionAsked"

    /// On unless switched off; it only takes effect once macOS allows it.
    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }
    static var isAllowed: Bool { CGPreflightListenEventAccess() }
    static var isActive: Bool { isEnabled && isAllowed }
    static var wasAsked: Bool { UserDefaults.standard.bool(forKey: askedKey) }

    /// Shows macOS' permission prompt the first time, the Input Monitoring settings after that.
    static func requestAccess() {
        let askedBefore = wasAsked
        UserDefaults.standard.set(true, forKey: askedKey)
        if !CGRequestListenEventAccess() && askedBefore,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Listens (read-only) to key presses in every app. Needs the Input Monitoring
/// permission; keys typed while macOS Secure Input is on (password fields)
/// never arrive here.
@MainActor
final class KeyTap {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let onKey: (CGEvent) -> Void

    init(onKey: @escaping (CGEvent) -> Void) { self.onKey = onKey }

    func start() -> Bool {
        guard tap == nil else { return true }
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                if let refcon {
                    let me = Unmanaged<KeyTap>.fromOpaque(refcon).takeUnretainedValue()
                    MainActor.assumeIsolated { me.handle(type, event) }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.tap = tap
        self.source = source
        return true
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        case .keyDown:
            onKey(event)
        default:
            break
        }
    }
}
