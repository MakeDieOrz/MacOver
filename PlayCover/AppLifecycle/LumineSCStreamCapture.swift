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

nonisolated final class LumineSCStreamCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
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

    private struct RawBufferedSample: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        let sequence: UInt64
        let timestampNs: UInt64
        let windowFrame: CGRect
    }

    private static let sharedColorSpace: CGColorSpace = {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }()

    private let stateLock = NSLock()
    private let streamQueue = DispatchQueue(
        label: "app.makedie.MacOver.LumineSCStreamCapture",
        qos: .userInteractive
    )
    private let ciContext: CIContext

    private var activeStream: SCStream?
    private var latestRawBuffer: RawBufferedSample?
    private var frameSequence: UInt64 = 0
    private var latestCapturedFrame: CapturedFrame?
    private var targetWindowFrame: CGRect = .zero
    private var lastStreamError: Error?

    override init() {
        let srgb = Self.sharedColorSpace
        self.ciContext = CIContext(options: [
            .workingColorSpace: srgb,
            .outputColorSpace: srgb,
            .useSoftwareRenderer: false
        ])
        super.init()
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
        enum Lookup {
            case empty
            case cached(CapturedFrame)
            case raw(RawBufferedSample)
        }

        let lookup: Lookup = stateLock.withLock {
            if let cached = latestCapturedFrame,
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
            return (frame, frame.sequence != lastSeq)
        case .raw(let raw):
            let ciImage = CIImage(cvImageBuffer: raw.pixelBuffer)
            let extent = ciImage.extent
            guard !extent.isEmpty,
                  let rawImage = ciContext.createCGImage(
                      ciImage,
                      from: extent,
                      format: .BGRA8,
                      colorSpace: Self.sharedColorSpace
                  ) else {
                return nil
            }

            let mapping = AXAccessibilityEngine.resolveContentViewportMapping(
                windowFrame: raw.windowFrame,
                imagePixelSize: CGSize(width: rawImage.width, height: rawImage.height)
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

            let captured = CapturedFrame(
                image: cropped,
                timestampNs: raw.timestampNs,
                logicalSize: mapping.contentLogicalSize,
                sequence: raw.sequence
            )
            stateLock.withLock {
                if latestRawBuffer?.sequence == raw.sequence {
                    latestCapturedFrame = captured
                }
            }
            return (captured, captured.sequence != lastSeq)
        }
    }

    func consumeStreamError() -> Error? {
        stateLock.withLock {
            let err = lastStreamError
            lastStreamError = nil
            return err
        }
    }

    func start(pid: pid_t, preset: LumineFramePreset = .local544p) async throws {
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

        let maxWidth = Double(max(128, min(2560, Int(preset.pixelSize.width))))
        let maxHeight = Double(max(128, min(1600, Int(preset.pixelSize.height))))
        let winW = max(1.0, Double(targetWindow.frame.width))
        let winH = max(1.0, Double(targetWindow.frame.height))
        let fitScale = min(maxWidth / winW, maxHeight / winH)
        let rawPixelWidth = max(128, Int((winW * fitScale).rounded()))
        let rawPixelHeight = max(128, Int((winH * fitScale).rounded()))
        let pixelWidth = max(128, min(2560, rawPixelWidth & ~1))
        let pixelHeight = max(128, min(1600, rawPixelHeight & ~1))

        let config = SCStreamConfiguration()
        config.scalesToFit = true
        config.width = pixelWidth
        config.height = pixelHeight
        config.minimumFrameInterval = CMTime(value: 1, timescale: 5)
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.queueDepth = 3
        config.capturesAudio = false

        let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)

        stateLock.withLock {
            targetWindowFrame = targetWindow.frame
            latestRawBuffer = nil
            frameSequence = 0
            latestCapturedFrame = nil
            lastStreamError = nil
            activeStream = stream
        }

        try await stream.startCapture()
    }

    func stop() async {
        let streamToStop: SCStream? = stateLock.withLock {
            let current = activeStream
            activeStream = nil
            latestRawBuffer = nil
            latestCapturedFrame = nil
            return current
        }
        if let streamToStop {
            try? await streamToStop.stopCapture()
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer) else {
            return
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        stateLock.withLock {
            guard activeStream === stream else { return }
            frameSequence &+= 1
            latestRawBuffer = RawBufferedSample(
                pixelBuffer: pixelBuffer,
                sequence: frameSequence,
                timestampNs: nowNs,
                windowFrame: targetWindowFrame
            )
            latestCapturedFrame = nil
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        stateLock.withLock {
            if activeStream === stream {
                lastStreamError = error
                activeStream = nil
            }
        }
    }
}
