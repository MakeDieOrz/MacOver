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
        stateLock.withLock { latestCapturedFrame }
    }

    func consumeStreamError() -> Error? {
        stateLock.withLock {
            let err = lastStreamError
            lastStreamError = nil
            return err
        }
    }

    func start(pid: pid_t) async throws {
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

        let backingScale = await MainActor.run {
            let rawScale = NSScreen.main?.backingScaleFactor ?? 2.0
            return min(2.0, max(1.0, rawScale))
        }

        let pixelWidth = max(128, min(2560, Int((targetWindow.frame.width * backingScale).rounded())))
        let pixelHeight = max(128, min(1600, Int((targetWindow.frame.height * backingScale).rounded())))

        let config = SCStreamConfiguration()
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
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let ciImage = CIImage(cvImageBuffer: pixelBuffer)
        let extent = ciImage.extent
        guard !extent.isEmpty,
              let rawImage = ciContext.createCGImage(
                  ciImage,
                  from: extent,
                  format: .BGRA8,
                  colorSpace: Self.sharedColorSpace
              ) else {
            return
        }

        let winFrame = stateLock.withLock { targetWindowFrame }
        let mapping = AXAccessibilityEngine.resolveContentViewportMapping(
            windowFrame: winFrame,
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
            timestampNs: DispatchTime.now().uptimeNanoseconds,
            logicalSize: mapping.contentLogicalSize
        )
        stateLock.withLock {
            if activeStream === stream {
                latestCapturedFrame = captured
            }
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
