//
//  VirtualCameraMediaStore.swift
//  PlayCover
//
//  Manages per-app virtual camera media staged under
//  ~/Library/Containers/app.makedie.MacOver/VirtualMedia/<bundleID>/.
//

import AppKit
import AVFoundation
import CoreImage
import Foundation
import MapKit
import PlayCoverCore
import PlayCoverTelemetry
import Synchronization
import UniformTypeIdentifiers
import Vision

struct VirtualCameraImportResult: Sendable {
    let imageURL: URL
    let videoURL: URL?
    let detectedQRPayload: String
    let detectedBarcodeType: String
}

nonisolated enum VirtualCameraMediaStore {
    static func mediaDirectory(for bundleID: String) -> URL {
        var sanitized = PTTelemetryShmReader.sanitizeBundleIDForFilename(bundleID)
        if sanitized.isEmpty || sanitized == "." || sanitized == ".."
            || sanitized.hasPrefix(".") || sanitized.contains("..") || sanitized.contains("/") {
            sanitized = "unknown"
        }
        return PlayTools.playCoverContainer
            .appendingPathComponent("VirtualMedia", isDirectory: true)
            .appendingPathComponent(sanitized, isDirectory: true)
    }

    static func imageFileURL(for bundleID: String) -> URL {
        mediaDirectory(for: bundleID).appendingPathComponent("camera.png", isDirectory: false)
    }

    static func videoFileURL(for bundleID: String) -> URL {
        mediaDirectory(for: bundleID).appendingPathComponent("camera.mp4", isDirectory: false)
    }

    static func loadPreviewImage(for bundleID: String) -> NSImage? {
        let url = imageFileURL(for: bundleID)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return NSImage(contentsOf: url)
    }

    static func clearMedia(for bundleID: String) {
        let dir = mediaDirectory(for: bundleID)
        try? FileManager.default.removeItem(at: imageFileURL(for: bundleID))
        try? FileManager.default.removeItem(at: videoFileURL(for: bundleID))
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: dir.path),
           contents.isEmpty {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    static func importImage(from url: URL, for bundleID: String) throws -> VirtualCameraImportResult {
        guard let image = NSImage(contentsOf: url) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try importNSImage(image, for: bundleID, removeExistingVideo: true)
    }

    static func importNSImage(
        _ image: NSImage,
        for bundleID: String,
        removeExistingVideo: Bool = true
    ) throws -> VirtualCameraImportResult {
        guard let cgImage = normalizedCGImage(from: image, maxDimension: 1280) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let destDir = mediaDirectory(for: bundleID)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        if removeExistingVideo {
            try? FileManager.default.removeItem(at: videoFileURL(for: bundleID))
        }
        let imgURL = imageFileURL(for: bundleID)
        try writePNG(cgImage, to: imgURL)
        let detected = detectBarcode(in: cgImage)
        return VirtualCameraImportResult(
            imageURL: imgURL,
            videoURL: nil,
            detectedQRPayload: detected.payload,
            detectedBarcodeType: detected.symbology
        )
    }

    static func generateQRCode(text: String, for bundleID: String) throws -> VirtualCameraImportResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let filter = CIFilter(name: "CIQRCodeGenerator") else {
            throw CocoaError(.validationStringTooShort)
        }
        filter.setValue(Data(trimmed.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ciOutput = filter.outputImage else {
            throw CocoaError(.fileWriteUnknown)
        }

        let extent = ciOutput.extent.integral
        let targetSide: CGFloat = 720
        let quietZone: CGFloat = 64
        let drawableSide = targetSide - quietZone * 2
        let scale = max(1.0, floor(drawableSide / max(1.0, extent.width)))
        let scaledCI = ciOutput.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let ciCtx = CIContext(options: [.useSoftwareRenderer: false])
        guard let qrCG = ciCtx.createCGImage(scaledCI, from: scaledCI.extent) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let sizeInt = Int(targetSide)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: sizeInt,
                  height: sizeInt,
                  bitsPerComponent: 8,
                  bytesPerRow: sizeInt * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: targetSide, height: targetSide))
        ctx.interpolationQuality = .none
        let actualSide = CGFloat(qrCG.width)
        let origin = (targetSide - actualSide) * 0.5
        ctx.draw(qrCG, in: CGRect(x: origin, y: origin, width: actualSide, height: actualSide))
        guard let finalCG = ctx.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }

        let destDir = mediaDirectory(for: bundleID)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: videoFileURL(for: bundleID))
        let imgURL = imageFileURL(for: bundleID)
        try writePNG(finalCG, to: imgURL)
        return VirtualCameraImportResult(
            imageURL: imgURL,
            videoURL: nil,
            detectedQRPayload: trimmed,
            detectedBarcodeType: "org.iso.QRCode"
        )
    }

    nonisolated static func importVideo(from url: URL, for bundleID: String) async throws -> VirtualCameraImportResult {
        try await Task.detached(priority: .userInitiated) {
            let destDir = mediaDirectory(for: bundleID)
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let dstVideo = videoFileURL(for: bundleID)
            if FileManager.default.fileExists(atPath: dstVideo.path) {
                try FileManager.default.removeItem(at: dstVideo)
            }
            try FileManager.default.copyItem(at: url, to: dstVideo)

            let imgURL = imageFileURL(for: bundleID)
            try? FileManager.default.removeItem(at: imgURL)

            let asset = AVURLAsset(url: dstVideo)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 1280, height: 1280)
            let frameCG = await generateThumbnailWithTimeout(generator: generator, seconds: 3.0)

            var detectedPayload = ""
            var detectedType = "org.iso.QRCode"
            if let frameCG {
                try writePNG(frameCG, to: imgURL)
                let det = detectBarcode(in: frameCG)
                detectedPayload = det.payload
                detectedType = det.symbology
            }
            return VirtualCameraImportResult(
                imageURL: imgURL,
                videoURL: dstVideo,
                detectedQRPayload: detectedPayload,
                detectedBarcodeType: detectedType
            )
        }.value
    }

    private nonisolated static func generateThumbnailWithTimeout(
        generator: AVAssetImageGenerator,
        seconds: TimeInterval
    ) async -> CGImage? {
        await withCheckedContinuation { continuation in
            let pending = Mutex<CheckedContinuation<CGImage?, Never>?>(continuation)
            let timeoutItem = DispatchWorkItem {
                if let cont = pending.withLock({ box -> CheckedContinuation<CGImage?, Never>? in
                    let current = box
                    box = nil
                    return current
                }) {
                    generator.cancelAllCGImageGeneration()
                    cont.resume(returning: nil)
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: timeoutItem)

            generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
                timeoutItem.cancel()
                if let cont = pending.withLock({ box -> CheckedContinuation<CGImage?, Never>? in
                    let current = box
                    box = nil
                    return current
                }) {
                    cont.resume(returning: image)
                }
            }
        }
    }

    private static func normalizedCGImage(from image: NSImage, maxDimension: CGFloat) -> CGImage? {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let src = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }
        let srcW = CGFloat(src.width)
        let srcH = CGFloat(src.height)
        guard srcW > 0, srcH > 0 else { return nil }
        let ratio = min(1.0, maxDimension / max(srcW, srcH))
        let dstW = max(2, Int((srcW * ratio).rounded()) & ~1)
        let dstH = max(2, Int((srcH * ratio).rounded()) & ~1)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: dstW,
                  height: dstH,
                  bitsPerComponent: 8,
                  bytesPerRow: dstW * 4,
                  space: cs,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return src
        }
        ctx.interpolationQuality = .high
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage() ?? src
    }

    private static func writePNG(_ cgImage: CGImage, to url: URL) throws {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)
    }

    private static func detectBarcode(in cgImage: CGImage) -> (payload: String, symbology: String) {
        let request = VNDetectBarcodesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            if let obs = request.results?.first(where: { !($0.payloadStringValue?.isEmpty ?? true) }),
               let payload = obs.payloadStringValue {
                return (payload, mapSymbologyToAVMetadataType(obs.symbology))
            }
        } catch {
            // Ignore barcode scan failures on regular photos
        }
        return ("", "org.iso.QRCode")
    }

    private static func mapSymbologyToAVMetadataType(_ symbology: VNBarcodeSymbology) -> String {
        switch symbology {
        case .qr: return "org.iso.QRCode"
        case .ean13: return "org.gs1.EAN-13"
        case .ean8: return "org.gs1.EAN-8"
        case .code128: return "org.iso.Code128"
        case .code39: return "org.iso.Code39"
        case .pdf417: return "org.iso.PDF417"
        case .aztec: return "org.iso.Aztec"
        case .dataMatrix: return "org.iso.DataMatrix"
        case .upce: return "org.gs1.UPC-E"
        default: return "org.iso.QRCode"
        }
    }
}

@MainActor
enum VirtualLocationUIHelper {
    static func currentWGS84(_ settings: AppSettings) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: settings.settings.virtualLocationLatitude,
            longitude: settings.settings.virtualLocationLongitude
        )
    }

    static func formattedFields(
        _ settings: AppSettings,
        coordSystem: VirtualLocationCoordSystem
    ) -> (lat: String, lon: String) {
        let wgsLat = settings.settings.virtualLocationLatitude
        let wgsLon = settings.settings.virtualLocationLongitude
        let disp: (latitude: Double, longitude: Double) = coordSystem == .gcj02
            ? CoordinateConverter.wgs84ToGcj02(latitude: wgsLat, longitude: wgsLon)
            : (wgsLat, wgsLon)
        return (String(format: "%.6f", disp.latitude), String(format: "%.6f", disp.longitude))
    }

    static func secondaryReadout(
        _ settings: AppSettings,
        coordSystem: VirtualLocationCoordSystem
    ) -> String {
        let lat = settings.settings.virtualLocationLatitude
        let lon = settings.settings.virtualLocationLongitude
        switch coordSystem {
        case .wgs84:
            let gcj = CoordinateConverter.wgs84ToGcj02(latitude: lat, longitude: lon)
            return String(format: "GCJ-02: %.6f, %.6f", gcj.latitude, gcj.longitude)
        case .gcj02:
            return String(format: "WGS-84: %.6f, %.6f", lat, lon)
        }
    }

    static func applyWGS84(
        _ settings: AppSettings,
        latitude: Double,
        longitude: Double,
        altitude: Double? = nil
    ) {
        let clamped = CoordinateConverter.clamp(latitude: latitude, longitude: longitude)
        settings.update {
            $0.virtualLocationLatitude = clamped.latitude
            $0.virtualLocationLongitude = clamped.longitude
            if let altitude {
                $0.virtualLocationAltitude = altitude
            }
        }
        _ = settings.flush()
    }

    static func applyManualInputs(
        _ settings: AppSettings,
        latInput: String,
        lonInput: String,
        coordSystem: VirtualLocationCoordSystem
    ) -> Bool {
        guard let parsedLat = Double(latInput.trimmingCharacters(in: .whitespacesAndNewlines)),
              let parsedLon = Double(lonInput.trimmingCharacters(in: .whitespacesAndNewlines)),
              parsedLat.isFinite, parsedLon.isFinite else {
            return false
        }
        let wgs: (latitude: Double, longitude: Double) = coordSystem == .gcj02
            ? CoordinateConverter.gcj02ToWgs84(latitude: parsedLat, longitude: parsedLon)
            : (parsedLat, parsedLon)
        applyWGS84(settings, latitude: wgs.latitude, longitude: wgs.longitude)
        return true
    }

    static func searchPlaces(
        query: String,
        completion: @escaping @MainActor ([MKMapItem]) -> Void
    ) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion([])
            return
        }
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = trimmed
        let search = MKLocalSearch(request: req)
        search.start { response, _ in
            let items = response?.mapItems ?? []
            Task { @MainActor in
                completion(items)
            }
        }
    }

    static func saveFavorite(
        _ settings: AppSettings,
        name: String,
        coordSystem: VirtualLocationCoordSystem
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = VirtualLocationPreset(
            name: trimmed,
            latitude: settings.settings.virtualLocationLatitude,
            longitude: settings.settings.virtualLocationLongitude,
            altitude: settings.settings.virtualLocationAltitude,
            coordSystem: coordSystem
        )
        settings.update { $0.virtualLocationFavorites.append(preset) }
        _ = settings.flush()
    }

    static func removeFavorite(_ settings: AppSettings, id: UUID) {
        settings.update { $0.virtualLocationFavorites.removeAll { $0.id == id } }
        _ = settings.flush()
    }
}

@MainActor
enum VirtualCameraUIHelper {
    static func applyImportResult(
        _ result: VirtualCameraImportResult,
        source: VirtualCameraSourceType,
        settings: AppSettings
    ) {
        settings.update {
            $0.virtualCameraSourceType = source.rawValue
            $0.virtualCameraDetectedQRPayload = result.detectedQRPayload
            $0.virtualCameraDetectedBarcodeType = result.detectedBarcodeType
            $0.virtualCameraMediaRevision += 1
        }
        _ = settings.flush()
    }

    static func clearMedia(bundleID: String, settings: AppSettings) {
        VirtualCameraMediaStore.clearMedia(for: bundleID)
        settings.update {
            $0.virtualCameraDetectedQRPayload = ""
            $0.virtualCameraMediaRevision += 1
        }
        _ = settings.flush()
    }

    static func chooseImage(
        bundleID: String,
        settings: AppSettings,
        onComplete: @escaping @MainActor (String?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .tiff, .webP, .image]
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    let result = try VirtualCameraMediaStore.importImage(from: url, for: bundleID)
                    applyImportResult(result, source: .image, settings: settings)
                    onComplete(nil)
                } catch {
                    onComplete(error.localizedDescription)
                }
            }
        }
    }

    static func chooseVideo(
        bundleID: String,
        settings: AppSettings,
        onComplete: @escaping @MainActor (String?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    let result = try await VirtualCameraMediaStore.importVideo(from: url, for: bundleID)
                    applyImportResult(result, source: .video, settings: settings)
                    onComplete(nil)
                } catch {
                    onComplete(error.localizedDescription)
                }
            }
        }
    }

    static func pasteFromClipboard(
        bundleID: String,
        settings: AppSettings,
        qrDraft: inout String
    ) -> String? {
        if let image = NSImage(pasteboard: NSPasteboard.general) {
            do {
                let result = try VirtualCameraMediaStore.importNSImage(image, for: bundleID)
                applyImportResult(result, source: .image, settings: settings)
                return nil
            } catch {
                return error.localizedDescription
            }
        } else if let str = NSPasteboard.general.string(forType: .string),
                  !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            qrDraft = str
            return generateQR(text: str, bundleID: bundleID, settings: settings)
        }
        return NSLocalizedString("sim.camera.clipboardEmpty", comment: "")
    }

    static func generateQR(
        text: String,
        bundleID: String,
        settings: AppSettings
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let result = try VirtualCameraMediaStore.generateQRCode(text: trimmed, for: bundleID)
            settings.update { $0.virtualCameraQRText = trimmed }
            applyImportResult(result, source: .qrText, settings: settings)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    static func handleDrop(
        _ providers: [NSItemProvider],
        bundleID: String,
        settings: AppSettings,
        onComplete: @escaping @MainActor (String?) -> Void
    ) -> Bool {
        guard let provider = providers.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }) else {
            return false
        }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            guard let data = item as? Data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else {
                return
            }
            let ext = url.pathExtension.lowercased()
            let isVideo = (ext == "mp4" || ext == "mov" || ext == "m4v")
            Task { @MainActor in
                do {
                    if isVideo {
                        let result = try await VirtualCameraMediaStore.importVideo(from: url, for: bundleID)
                        applyImportResult(result, source: .video, settings: settings)
                    } else {
                        let result = try VirtualCameraMediaStore.importImage(from: url, for: bundleID)
                        applyImportResult(result, source: .image, settings: settings)
                    }
                    onComplete(nil)
                } catch {
                    onComplete(error.localizedDescription)
                }
            }
        }
        return true
    }
}
