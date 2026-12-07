import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import PlayCoverMCP
import UniformTypeIdentifiers
import Vision

nonisolated enum MCPVisualPerceptionEngine {
    static func recognizeTextNodes(
        image: CGImage,
        logicalSize: CGSize,
        regionNorm: MCPExtensionNormRect? = nil,
        fast: Bool = false
    ) async throws -> [UITreeNode] {
        let cropNorm = regionNorm ?? MCPExtensionNormRect(x: 0.0, y: 0.0, w: 1.0, h: 1.0)
        let targetImage: CGImage
        if let regionNorm, regionNorm.isValid {
            let cropRect = CGRect(
                x: regionNorm.x * Double(image.width),
                y: regionNorm.y * Double(image.height),
                width: regionNorm.w * Double(image.width),
                height: regionNorm.h * Double(image.height)
            ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            if !cropRect.isNull, cropRect.width >= 4, cropRect.height >= 4,
               let cropped = image.cropping(to: cropRect) {
                targetImage = cropped
            } else {
                return []
            }
        } else {
            targetImage = image
        }

        let boxes: [(text: String, box: CGRect)] = try await Task.detached(priority: .userInitiated) {
            try recognizeTextSynchronously(in: targetImage, fast: fast)
        }.value

        let sorted = boxes.sorted { lhs, rhs in
            // Sort top-to-bottom (higher Vision maxY comes first), then left-to-right.
            let ly = 1.0 - lhs.box.maxY
            let ry = 1.0 - rhs.box.maxY
            if abs(ly - ry) > 0.018 {
                return ly < ry
            }
            return lhs.box.minX < rhs.box.minX
        }

        return sorted.enumerated().map { idx, item in
            let b = item.box
            let normX = cropNorm.x + b.origin.x * cropNorm.w
            let normY = cropNorm.y + (1.0 - b.origin.y - b.height) * cropNorm.h
            let normW = b.width * cropNorm.w
            let normH = b.height * cropNorm.h
            let frame = UITreeRect(
                x: normX * logicalSize.width,
                y: normY * logicalSize.height,
                width: max(2.0, normW * logicalSize.width),
                height: max(2.0, normH * logicalSize.height)
            )
            return UITreeNode(
                id: "vis-\(idx + 1)",
                role: "text",
                label: item.text,
                frame: frame,
                actions: ["tap"],
                isInteractive: true
            )
        }
    }

    private static func recognizeTextSynchronously(
        in cgImage: CGImage,
        fast: Bool
    ) throws -> [(text: String, box: CGRect)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP"]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        let observations = request.results ?? []
        var items: [(text: String, box: CGRect)] = []
        items.reserveCapacity(observations.count)
        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let cleaned = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            items.append((cleaned, obs.boundingBox))
        }
        return items
    }

    @concurrent
    static func cropAndSaveAsset(
        windowImage: CGImage,
        logicalSize _: CGSize,
        regionNorm: MCPExtensionNormRect,
        to destinationURL: URL
    ) async throws {
        guard regionNorm.isValid else {
            throw MCPExtensionIOError.invalidManifest(["Invalid asset crop region."])
        }
        let cropRect = CGRect(
            x: regionNorm.x * Double(windowImage.width),
            y: regionNorm.y * Double(windowImage.height),
            width: regionNorm.w * Double(windowImage.width),
            height: regionNorm.h * Double(windowImage.height)
        ).intersection(CGRect(x: 0, y: 0, width: windowImage.width, height: windowImage.height))
        guard !cropRect.isNull, cropRect.width >= 2, cropRect.height >= 2,
              var cropped = windowImage.cropping(to: cropRect) else {
            throw MCPExtensionIOError.unsafePath("Requested asset region lies outside window bounds.")
        }

        let maxSide = max(cropped.width, cropped.height)
        if maxSide > 256 {
            let ratio = 256.0 / Double(maxSide)
            let tw = max(2, Int((Double(cropped.width) * ratio).rounded()))
            let th = max(2, Int((Double(cropped.height) * ratio).rounded()))
            if let resized = downsampleCGImage(cropped, width: tw, height: th) {
                cropped = resized
            }
        }

        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true
        )
        let dirFD = Darwin.open(parentDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw MCPExtensionIOError.unsafePath("Extension assets directory cannot be opened safely.")
        }
        Darwin.close(dirFD)

        var fileStat = Darwin.stat()
        if Darwin.lstat(destinationURL.path, &fileStat) == 0,
           (fileStat.st_mode & S_IFMT) == S_IFLNK {
            throw MCPExtensionIOError.unsafePath("Refusing to overwrite symlinked extension asset.")
        }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw MCPExtensionIOError.unsafePath("Failed to encode PNG asset.")
        }
        CGImageDestinationAddImage(dest, cropped, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw MCPExtensionIOError.unsafePath("Failed to finalize PNG asset.")
        }
        try (data as Data).write(to: destinationURL, options: [.atomic])
    }

    static func matchTemplateAsset(
        assetImage: CGImage,
        in windowImage: CGImage,
        logicalSize: CGSize,
        searchRegionNorm: MCPExtensionNormRect? = nil,
        minScore: Double = 0.72
    ) async -> (rect: UITreeRect, score: Double)? {
        await Task.detached(priority: .userInitiated) {
            matchTemplateAssetSynchronously(
                assetImage: assetImage,
                in: windowImage,
                logicalSize: logicalSize,
                searchRegionNorm: searchRegionNorm,
                minScore: minScore
            )
        }.value
    }

    private static func matchTemplateAssetSynchronously(
        assetImage: CGImage,
        in windowImage: CGImage,
        logicalSize: CGSize,
        searchRegionNorm: MCPExtensionNormRect? = nil,
        minScore: Double = 0.72
    ) -> (rect: UITreeRect, score: Double)? {
        let cropNorm = searchRegionNorm ?? MCPExtensionNormRect(x: 0.0, y: 0.0, w: 1.0, h: 1.0)
        let searchCG: CGImage
        if let searchRegionNorm, searchRegionNorm.isValid {
            let cropRect = CGRect(
                x: searchRegionNorm.x * Double(windowImage.width),
                y: searchRegionNorm.y * Double(windowImage.height),
                width: searchRegionNorm.w * Double(windowImage.width),
                height: searchRegionNorm.h * Double(windowImage.height)
            ).intersection(CGRect(x: 0, y: 0, width: windowImage.width, height: windowImage.height))
            guard !cropRect.isNull, cropRect.width >= 4, cropRect.height >= 4,
                  let cropped = windowImage.cropping(to: cropRect) else {
                return nil
            }
            searchCG = cropped
        } else {
            searchCG = windowImage
        }

        let workScale = min(1.0, 640.0 / Double(max(windowImage.width, 1)))
        let searchW = max(8, Int((Double(searchCG.width) * workScale).rounded()))
        let searchH = max(8, Int((Double(searchCG.height) * workScale).rounded()))
        guard let searchGray = grayscaleFloats(from: searchCG, width: searchW, height: searchH) else {
            return nil
        }

        let baseRatioX = Double(assetImage.width) / Double(max(windowImage.width, 1))
        let baseRatioY = Double(assetImage.height) / Double(max(windowImage.height, 1))
        let fullW = max(4.0, Double(windowImage.width) * workScale * baseRatioX)
        let fullH = max(4.0, Double(windowImage.height) * workScale * baseRatioY)

        var bestScore = -1.0
        var bestBox: (x: Int, y: Int, w: Int, h: Int)?

        let searchPatch = GrayImagePatch(values: searchGray, width: searchW, height: searchH, norm: 1.0)
        for scale in [1.0, 0.85, 1.15] {
            let tw = max(4, Int((fullW * scale).rounded()))
            let th = max(4, Int((fullH * scale).rounded()))
            guard tw <= searchW, th <= searchH,
                  let tmplZeroMean = zeroMeanNormalizedFloats(from: assetImage, width: tw, height: th) else {
                continue
            }

            let tmplPatch = GrayImagePatch(
                values: tmplZeroMean.values,
                width: tw,
                height: th,
                norm: tmplZeroMean.norm
            )
            if let hit = findBestNCCPatch(search: searchPatch, tmpl: tmplPatch), hit.score > bestScore {
                bestScore = hit.score
                bestBox = (hit.x, hit.y, tw, th)
            }
        }

        guard let bestBox, bestScore >= minScore else {
            return nil
        }

        let relX = Double(bestBox.x) / Double(searchW)
        let relY = Double(bestBox.y) / Double(searchH)
        let relW = Double(bestBox.w) / Double(searchW)
        let relH = Double(bestBox.h) / Double(searchH)

        let rect = UITreeRect(
            x: (cropNorm.x + relX * cropNorm.w) * logicalSize.width,
            y: (cropNorm.y + relY * cropNorm.h) * logicalSize.height,
            width: relW * cropNorm.w * logicalSize.width,
            height: relH * cropNorm.h * logicalSize.height
        )
        return (rect, bestScore)
    }

    private static func downsampleCGImage(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private static func grayscaleFloats(from image: CGImage, width: Int, height: Int) -> [Float]? {
        let count = width * height
        guard count > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var floats = [Float](repeating: 0, count: count)
        vDSP.convertElements(of: bytes, to: &floats)
        return floats
    }

    private static func zeroMeanNormalizedFloats(
        from image: CGImage,
        width: Int,
        height: Int
    ) -> (values: [Float], norm: Float)? {
        guard var floats = grayscaleFloats(from: image, width: width, height: height) else {
            return nil
        }
        let mean = vDSP.mean(floats)
        vDSP.add(-mean, floats, result: &floats)
        let sumSq = vDSP.sumOfSquares(floats)
        let norm = sqrt(sumSq)
        guard norm > 1e-3 else { return nil }
        return (floats, norm)
    }

    private struct GrayImagePatch {
        let values: [Float]
        let width: Int
        let height: Int
        let norm: Float
    }

    private static func findBestNCCPatch(
        search: GrayImagePatch,
        tmpl: GrayImagePatch
    ) -> (x: Int, y: Int, score: Double)? {
        let maxX = search.width - tmpl.width
        let maxY = search.height - tmpl.height
        guard maxX >= 0, maxY >= 0 else { return nil }

        func scoreAt(x0: Int, y0: Int) -> Double {
            var sum: Float = 0
            var sumSq: Float = 0
            var dot: Float = 0
            let n = Float(tmpl.width * tmpl.height)
            for row in 0..<tmpl.height {
                let sOffset = (y0 + row) * search.width + x0
                let tOffset = row * tmpl.width
                search.values.withUnsafeBufferPointer { sBuf in
                    tmpl.values.withUnsafeBufferPointer { tBuf in
                        guard let sp = sBuf.baseAddress?.advanced(by: sOffset),
                              let tp = tBuf.baseAddress?.advanced(by: tOffset) else {
                            return
                        }
                        var rowSum: Float = 0
                        var rowSq: Float = 0
                        var rowDot: Float = 0
                        vDSP_sve(sp, 1, &rowSum, vDSP_Length(tmpl.width))
                        vDSP_svesq(sp, 1, &rowSq, vDSP_Length(tmpl.width))
                        vDSP_dotpr(sp, 1, tp, 1, &rowDot, vDSP_Length(tmpl.width))
                        sum += rowSum
                        sumSq += rowSq
                        dot += rowDot
                    }
                }
            }
            let mean = sum / n
            let variance = max(0, sumSq - mean * sum)
            let patchNorm = sqrt(variance)
            guard patchNorm > 1e-3 else { return 0.0 }
            return Double(dot / (patchNorm * tmpl.norm))
        }

        let coarseStep = (maxX > 24 || maxY > 24) ? 2 : 1
        var bestX = 0
        var bestY = 0
        var bestScore = -1.0

        var y = 0
        while y <= maxY {
            var x = 0
            while x <= maxX {
                let s = scoreAt(x0: x, y0: y)
                if s > bestScore {
                    bestScore = s
                    bestX = x
                    bestY = y
                }
                x += coarseStep
            }
            y += coarseStep
        }

        if coarseStep > 1 {
            let loX = max(0, bestX - coarseStep)
            let hiX = min(maxX, bestX + coarseStep)
            let loY = max(0, bestY - coarseStep)
            let hiY = min(maxY, bestY + coarseStep)
            for fy in loY...hiY {
                for fx in loX...hiX {
                    let s = scoreAt(x0: fx, y0: fy)
                    if s > bestScore {
                        bestScore = s
                        bestX = fx
                        bestY = fy
                    }
                }
            }
        }

        return (bestX, bestY, bestScore)
    }
}
