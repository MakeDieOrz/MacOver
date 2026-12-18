//
//  LumineSCStreamCapture.swift
//  PlayCover
//
//  Persistent 5 Hz ScreenCaptureKit frame source for the Lumine 2 visual agent.
//

import AppKit
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import PlayCoverLumine
@preconcurrency import ScreenCaptureKit

nonisolated enum LumineCaptureError: Error, LocalizedError, Sendable {
    case screenRecordingPermissionDenied
    case windowNotFound(pid_t)
    case colorSpaceUnavailable
    case streamFailed(String)

    var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionDenied:
            return "Screen Recording permission is required to observe the target application window."
        case .windowNotFound(let pid):
            return "No active window found for running application (PID \(pid))."
        case .colorSpaceUnavailable:
            return "Failed to initialize sRGB color space for frame capture."
        case .streamFailed(let detail):
            return "ScreenCaptureKit stream error: \(detail)"
        }
    }
}

nonisolated final class SCWindowFrameBuffer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct RenderedFrame: Sendable {
        let image: CGImage
        let timestampNs: UInt64
        let logicalSize: CGSize
        let sequence: UInt64
    }

    private struct RawBufferedSample: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        let sequence: UInt64
        let timestampNs: UInt64
        let windowFrame: CGRect
    }

    private static let sharedColorSpace: CGColorSpace = {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }()

    private static let sharedCIContext: CIContext = {
        let srgb = sharedColorSpace
        return CIContext(options: [
            .workingColorSpace: srgb,
            .outputColorSpace: srgb,
            .useSoftwareRenderer: false
        ])
    }()

    private let stateLock = NSLock()
    private let sampleQueue: DispatchQueue
    private let postProcess: (@Sendable (CGImage, CGRect) -> (image: CGImage, logicalSize: CGSize))?

    private var activeStream: SCStream?
    private var latestRawBuffer: RawBufferedSample?
    private var frameSequence: UInt64 = 0
    private var cachedFrame: RenderedFrame?
    private var targetWindowFrame: CGRect = .zero
    private var lastStreamError: Error?
    private var closed = false

    init(
        queueLabel: String,
        qos: DispatchQoS,
        postProcess: (@Sendable (CGImage, CGRect) -> (image: CGImage, logicalSize: CGSize))? = nil
    ) {
        self.sampleQueue = DispatchQueue(label: queueLabel, qos: qos)
        self.postProcess = postProcess
        super.init()
    }

    func start(
        window: SCWindow,
        pixelWidth: Int,
        pixelHeight: Int,
        fps: Int32,
        queueDepth: Int,
        respectPermanentClose: Bool = false
    ) async throws {
        let config = SCStreamConfiguration()
        config.scalesToFit = true
        config.width = pixelWidth
        config.height = pixelHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = queueDepth
        config.capturesAudio = false

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)

        let shouldAbort: Bool = stateLock.withLock {
            if respectPermanentClose && closed {
                return true
            }
            closed = false
            targetWindowFrame = window.frame
            latestRawBuffer = nil
            frameSequence = 0
            cachedFrame = nil
            lastStreamError = nil
            activeStream = stream
            return false
        }
        if shouldAbort { return }

        do {
            try await stream.startCapture()
        } catch {
            stateLock.withLock {
                if activeStream === stream {
                    activeStream = nil
                }
            }
            throw error
        }

        let abortedAfterStart = stateLock.withLock {
            closed || activeStream !== stream
        }
        if abortedAfterStart {
            try? await stream.stopCapture()
        }
    }

    func stop(permanently: Bool = false) async {
        let streamToStop: SCStream? = stateLock.withLock {
            if permanently {
                closed = true
            }
            let current = activeStream
            activeStream = nil
            latestRawBuffer = nil
            cachedFrame = nil
            return current
        }
        if let streamToStop {
            try? await streamToStop.stopCapture()
        }
    }

    func renderLatest(maxAgeNs: UInt64? = nil) -> RenderedFrame? {
        enum Lookup {
            case empty
            case cached(RenderedFrame)
            case raw(RawBufferedSample)
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let lookup: Lookup = stateLock.withLock {
            if closed { return .empty }
            if let maxAgeNs {
                guard let raw = latestRawBuffer, raw.timestampNs > 0, nowNs &- raw.timestampNs <= maxAgeNs else {
                    if let cached = cachedFrame, cached.timestampNs > 0, nowNs &- cached.timestampNs <= maxAgeNs {
                        return .cached(cached)
                    }
                    return .empty
                }
                if let cached = cachedFrame, cached.sequence == raw.sequence {
                    return .cached(cached)
                }
                return .raw(raw)
            }
            if let cached = cachedFrame,
               latestRawBuffer?.sequence == cached.sequence || latestRawBuffer == nil {
                return .cached(cached)
            }
            if let raw = latestRawBuffer {
                return .raw(raw)
            }
            return .empty
        }

        switch lookup {
        case .empty:
            return nil
        case .cached(let frame):
            return frame
        case .raw(let raw):
            let ciImage = CIImage(cvImageBuffer: raw.pixelBuffer)
            let extent = ciImage.extent
            guard !extent.isEmpty,
                  let rawImage = Self.sharedCIContext.createCGImage(
                      ciImage,
                      from: extent,
                      format: .BGRA8,
                      colorSpace: Self.sharedColorSpace
                  ) else {
                return nil
            }
            let processed = postProcess?(rawImage, raw.windowFrame) ?? (
                image: rawImage,
                logicalSize: raw.windowFrame.size
            )
            let rendered = RenderedFrame(
                image: processed.image,
                timestampNs: raw.timestampNs,
                logicalSize: processed.logicalSize,
                sequence: raw.sequence
            )
            stateLock.withLock {
                if !closed, latestRawBuffer?.sequence == raw.sequence {
                    cachedFrame = rendered
                }
            }
            return rendered
        }
    }

    func consumeError() -> Error? {
        stateLock.withLock {
            let err = lastStreamError
            lastStreamError = nil
            return err
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        stateLock.withLock {
            guard !closed, activeStream === stream else { return }
            frameSequence &+= 1
            latestRawBuffer = RawBufferedSample(
                pixelBuffer: pixelBuffer,
                sequence: frameSequence,
                timestampNs: nowNs,
                windowFrame: targetWindowFrame
            )
            cachedFrame = nil
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.withLock {
            if activeStream === stream {
                lastStreamError = error
                activeStream = nil
                latestRawBuffer = nil
                cachedFrame = nil
            }
        }
    }
}

nonisolated final class LumineSCStreamCapture: @unchecked Sendable {
    private final class ViewportCropState: @unchecked Sendable {
        private let lock = NSLock()
        private var axContentFrame: CGRect?
        private var axTitlebarHeight: Double?
        private var targetViewport: CGSize?

        func update(axContentFrame: CGRect?, axTitlebarHeight: Double?, targetViewport: CGSize?) {
            lock.withLock {
                self.axContentFrame = axContentFrame
                self.axTitlebarHeight = axTitlebarHeight
                self.targetViewport = targetViewport
            }
        }

        func snapshot() -> (axContentFrame: CGRect?, axTitlebarHeight: Double?, targetViewport: CGSize?) {
            lock.withLock {
                (axContentFrame, axTitlebarHeight, targetViewport)
            }
        }
    }

    struct CapturedFrame: Sendable {
        let image: CGImage
        let timestampNs: UInt64
        let logicalSize: CGSize
        let sequence: UInt64

        init(image: CGImage, timestampNs: UInt64, logicalSize: CGSize, sequence: UInt64 = 0) {
            self.image = image
            self.timestampNs = timestampNs
            self.logicalSize = logicalSize
            self.sequence = sequence
        }
    }

    private let viewportState = ViewportCropState()
    private let buffer: SCWindowFrameBuffer

    init() {
        let state = viewportState
        self.buffer = SCWindowFrameBuffer(
            queueLabel: "app.makedie.MacOver.LumineSCStreamCapture",
            qos: .userInteractive
        ) { rawImage, windowFrame in
            let snap = state.snapshot()
            let mapping = AXAccessibilityEngine.resolveContentViewportMapping(
                windowFrame: windowFrame,
                imagePixelSize: CGSize(width: rawImage.width, height: rawImage.height),
                axContentFrame: snap.axContentFrame,
                axTitlebarHeight: snap.axTitlebarHeight,
                targetViewport: snap.targetViewport
            )
            var cropped = rawImage
            let cropRect = mapping.cropPixelRect.integral
            if cropRect.width >= 32,
               cropRect.height >= 32,
               cropRect.maxX <= CGFloat(rawImage.width),
               cropRect.maxY <= CGFloat(rawImage.height),
               let piece = rawImage.cropping(to: cropRect) {
                cropped = piece
            }
            return (cropped, mapping.mappedLogicalSize)
        }
    }

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    func latestFrame() -> CapturedFrame? {
        latestFrame(afterSequence: 0)?.frame
    }

    func latestFrame(afterSequence lastSeq: UInt64) -> (frame: CapturedFrame, isNew: Bool)? {
        guard let rendered = buffer.renderLatest() else { return nil }
        let frame = CapturedFrame(
            image: rendered.image,
            timestampNs: rendered.timestampNs,
            logicalSize: rendered.logicalSize,
            sequence: rendered.sequence
        )
        return (frame, frame.sequence != lastSeq)
    }

    func consumeStreamError() -> Error? {
        buffer.consumeError()
    }

    func start(
        pid: pid_t,
        preset: LumineFramePreset = .local544p,
        targetViewport: CGSize? = nil
    ) async throws {
        guard Self.hasScreenRecordingPermission() else {
            throw LumineCaptureError.screenRecordingPermissionDenied
        }

        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        let matchingWindows = content.windows.filter { win in
            win.owningApplication?.processID == pid && win.frame.width >= 64 && win.frame.height >= 64
        }
        guard let targetWindow = matchingWindows.max(by: {
            ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height)
        }) else {
            throw LumineCaptureError.windowNotFound(pid)
        }

        let metrics = AXAccessibilityEngine.queryWindowContentMetricsDirect(
            pid: pid,
            windowFrame: targetWindow.frame
        )
        viewportState.update(
            axContentFrame: metrics.contentFrame,
            axTitlebarHeight: metrics.titlebarHeight,
            targetViewport: targetViewport
        )

        let maxWidth = Double(max(128, min(2560, Int(preset.pixelSize.width))))
        let maxHeight = Double(max(128, min(1600, Int(preset.pixelSize.height))))
        let winW = max(1.0, Double(targetWindow.frame.width))
        let winH = max(1.0, Double(targetWindow.frame.height))
        let fitScale = min(maxWidth / winW, maxHeight / winH)
        let rawPixelWidth = max(128, Int((winW * fitScale).rounded()))
        let rawPixelHeight = max(128, Int((winH * fitScale).rounded()))
        let pixelWidth = max(128, min(2560, rawPixelWidth & ~1))
        let pixelHeight = max(128, min(1600, rawPixelHeight & ~1))

        try await buffer.start(
            window: targetWindow,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            fps: 5,
            queueDepth: 3
        )
    }

    func stop() async {
        await buffer.stop()
    }
}
