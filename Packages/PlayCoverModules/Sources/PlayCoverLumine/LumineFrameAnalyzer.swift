import Accelerate
import CoreGraphics
import Foundation

public struct LumineFrameAnalysis: Equatable, Sendable {
    public let meanAbsoluteDelta: Double
    public let luminanceVariance: Double
    public let isSceneCut: Bool
    public let isNoProgress: Bool
    public let isLoadingScreen: Bool

    public init(
        meanAbsoluteDelta: Double,
        luminanceVariance: Double,
        isSceneCut: Bool,
        isNoProgress: Bool,
        isLoadingScreen: Bool
    ) {
        self.meanAbsoluteDelta = meanAbsoluteDelta
        self.luminanceVariance = luminanceVariance
        self.isSceneCut = isSceneCut
        self.isNoProgress = isNoProgress
        self.isLoadingScreen = isLoadingScreen
    }
}

public final class LumineFrameAnalyzer: @unchecked Sendable {
    public static let thumbnailWidth = 20
    public static let thumbnailHeight = 12
    public static let thumbnailPixelCount = thumbnailWidth * thumbnailHeight

    public static let defaultSceneCutThreshold = 0.23
    public static let defaultNoProgressThreshold = 0.006
    public static let defaultLoadingVarianceThreshold = 18.0
    public static let defaultLoadingStaticFramesRequired = 3

    private let sceneCutThreshold: Double
    private let noProgressThreshold: Double
    private let loadingVarianceThreshold: Double
    private let loadingStaticFramesRequired: Int

    private var previousThumbnail: [UInt8]?
    private var consecutiveLowVarianceStaticFrames = 0

    public init(
        sceneCutThreshold: Double = LumineFrameAnalyzer.defaultSceneCutThreshold,
        noProgressThreshold: Double = LumineFrameAnalyzer.defaultNoProgressThreshold,
        loadingVarianceThreshold: Double = LumineFrameAnalyzer.defaultLoadingVarianceThreshold,
        loadingStaticFramesRequired: Int = LumineFrameAnalyzer.defaultLoadingStaticFramesRequired
    ) {
        self.sceneCutThreshold = sceneCutThreshold
        self.noProgressThreshold = noProgressThreshold
        self.loadingVarianceThreshold = loadingVarianceThreshold
        self.loadingStaticFramesRequired = max(1, loadingStaticFramesRequired)
    }

    public func reset() {
        previousThumbnail = nil
        consecutiveLowVarianceStaticFrames = 0
    }

    public func analyze(image: CGImage) -> LumineFrameAnalysis {
        let thumb = extractGrayscaleThumbnail(from: image)
        return analyze(thumbnail: thumb)
    }

    public func analyze(thumbnail: [UInt8]) -> LumineFrameAnalysis {
        let variance = computeLuminanceVariance(thumbnail)
        let delta: Double
        if let prev = previousThumbnail, prev.count == thumbnail.count {
            delta = computeNormalizedL1Delta(lhs: prev, rhs: thumbnail)
        } else {
            delta = 0.0
        }
        let hadPrevious = (previousThumbnail != nil)
        previousThumbnail = thumbnail

        let isSceneCut = hadPrevious && delta >= sceneCutThreshold
        let isNoProgress = hadPrevious && delta < noProgressThreshold

        if variance <= loadingVarianceThreshold && (!hadPrevious || delta < 0.008) {
            consecutiveLowVarianceStaticFrames += 1
        } else {
            consecutiveLowVarianceStaticFrames = 0
        }
        let isLoadingScreen = consecutiveLowVarianceStaticFrames >= loadingStaticFramesRequired

        return LumineFrameAnalysis(
            meanAbsoluteDelta: delta,
            luminanceVariance: variance,
            isSceneCut: isSceneCut,
            isNoProgress: isNoProgress,
            isLoadingScreen: isLoadingScreen
        )
    }

    public func extractGrayscaleThumbnail(from image: CGImage) -> [UInt8] {
        var grayBytes = [UInt8](repeating: 0, count: Self.thumbnailPixelCount)
        guard let graySpace = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) else {
            return grayBytes
        }
        grayBytes.withUnsafeMutableBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return }
            if let ctx = CGContext(
                data: base,
                width: Self.thumbnailWidth,
                height: Self.thumbnailHeight,
                bitsPerComponent: 8,
                bytesPerRow: Self.thumbnailWidth,
                space: graySpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(
                    image,
                    in: CGRect(x: 0, y: 0, width: Self.thumbnailWidth, height: Self.thumbnailHeight)
                )
            }
        }
        return grayBytes
    }

    private func computeNormalizedL1Delta(lhs: [UInt8], rhs: [UInt8]) -> Double {
        let count = min(lhs.count, rhs.count)
        guard count > 0 else { return 0.0 }
        var aFloat = [Float](repeating: 0, count: count)
        var bFloat = [Float](repeating: 0, count: count)
        var diff = [Float](repeating: 0, count: count)
        vDSP_vfltu8(lhs, 1, &aFloat, 1, vDSP_Length(count))
        vDSP_vfltu8(rhs, 1, &bFloat, 1, vDSP_Length(count))
        vDSP_vsub(bFloat, 1, aFloat, 1, &diff, 1, vDSP_Length(count))
        vDSP_vabs(diff, 1, &diff, 1, vDSP_Length(count))
        var sum: Float = 0
        vDSP_sve(diff, 1, &sum, vDSP_Length(count))
        return Double(sum) / (Double(count) * 255.0)
    }

    private func computeLuminanceVariance(_ bytes: [UInt8]) -> Double {
        guard !bytes.isEmpty else { return 0.0 }
        let count = bytes.count
        var floats = [Float](repeating: 0, count: count)
        vDSP_vfltu8(bytes, 1, &floats, 1, vDSP_Length(count))
        var mean: Float = 0
        var meanSquare: Float = 0
        vDSP_meanv(floats, 1, &mean, vDSP_Length(count))
        vDSP_measqv(floats, 1, &meanSquare, vDSP_Length(count))
        return max(0.0, Double(meanSquare - mean * mean))
    }
}
