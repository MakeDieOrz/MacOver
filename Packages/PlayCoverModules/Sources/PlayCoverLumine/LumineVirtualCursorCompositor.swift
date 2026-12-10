import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum LumineFramePreset: String, Codable, Sendable, CaseIterable {
    case remote720p
    case local544p
    case local448p

    public var pixelSize: CGSize {
        switch self {
        case .remote720p:
            return CGSize(width: 1280, height: 720)
        case .local544p:
            return CGSize(width: 960, height: 544)
        case .local448p:
            return CGSize(width: 800, height: 448)
        }
    }
}

public enum LumineCompositorError: Error, LocalizedError, Equatable, Sendable {
    case colorSpaceUnavailable
    case bitmapCreationFailed
    case jpegEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .colorSpaceUnavailable:
            return "Unable to construct sRGB CGColorSpace."
        case .bitmapCreationFailed:
            return "Unable to render resized sRGB bitmap context."
        case .jpegEncodingFailed:
            return "Unable to encode composited sRGB frame to JPEG."
        }
    }
}

public enum LumineVirtualCursorCompositor {
    public struct CompositedFrame: Sendable {
        public let image: CGImage
        public let jpegData: Data
        public let dataURI: String
        public let pixelSize: CGSize
        public let drewVirtualCursor: Bool
    }

    private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)

    private static let arrowPolygon: [CGPoint] = [
        CGPoint(x: 0.00, y: 0.00),
        CGPoint(x: 0.00, y: 18.0),
        CGPoint(x: 4.50, y: 13.8),
        CGPoint(x: 7.80, y: 20.5),
        CGPoint(x: 10.2, y: 19.3),
        CGPoint(x: 6.90, y: 12.6),
        CGPoint(x: 12.2, y: 12.6)
    ]

    public static func renderFrame(
        from sourceImage: CGImage,
        preset: LumineFramePreset,
        drawCursor: Bool,
        cursorNormX: Double = 0.5,
        cursorNormY: Double = 0.5,
        jpegQuality: Double = 0.85
    ) throws -> CompositedFrame {
        guard let srgbSpace = srgbColorSpace else {
            throw LumineCompositorError.colorSpaceUnavailable
        }

        let targetSize = preset.pixelSize
        let width = Int(targetSize.width)
        let height = Int(targetSize.height)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: srgbSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw LumineCompositorError.bitmapCreationFailed
        }

        context.interpolationQuality = (sourceImage.width == width && sourceImage.height == height) ? .none : .high
        context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        if drawCursor {
            drawWindowsArrowCursor(
                in: context,
                canvasWidth: CGFloat(width),
                canvasHeight: CGFloat(height),
                normX: min(max(cursorNormX, 0.0), 1.0),
                normY: min(max(cursorNormY, 0.0), 1.0)
            )
        }

        guard let outImage = context.makeImage() else {
            throw LumineCompositorError.bitmapCreationFailed
        }

        let encodedData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            encodedData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw LumineCompositorError.jpegEncodingFailed
        }

        let clampedQuality = min(max(jpegQuality, 0.2), 1.0)
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality
        ]
        CGImageDestinationAddImage(dest, outImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw LumineCompositorError.jpegEncodingFailed
        }

        let jpegData = encodedData as Data
        let dataURI = "data:image/jpeg;base64,\(jpegData.base64EncodedString())"
        return CompositedFrame(
            image: outImage,
            jpegData: jpegData,
            dataURI: dataURI,
            pixelSize: targetSize,
            drewVirtualCursor: drawCursor
        )
    }

    private static func drawWindowsArrowCursor(
        in context: CGContext,
        canvasWidth: CGFloat,
        canvasHeight: CGFloat,
        normX: Double,
        normY: Double
    ) {
        // Note: CGContext has origin at bottom-left, while normalized screen coordinates have Y=0 at top.
        let tipX = CGFloat(normX) * canvasWidth
        let tipY = (1.0 - CGFloat(normY)) * canvasHeight
        let scale = max(1.0, canvasHeight / 720.0)

        let path = CGMutablePath()
        for (idx, pt) in arrowPolygon.enumerated() {
            let mapped = CGPoint(x: tipX + pt.x * scale, y: tipY - pt.y * scale)
            if idx == 0 {
                path.move(to: mapped)
            } else {
                path.addLine(to: mapped)
            }
        }
        path.closeSubpath()

        context.saveGState()
        context.addPath(path)
        context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        context.setStrokeColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        context.setLineWidth(1.5 * scale)
        context.setLineJoin(.miter)
        context.drawPath(using: .fillStroke)
        context.restoreGState()
    }
}
