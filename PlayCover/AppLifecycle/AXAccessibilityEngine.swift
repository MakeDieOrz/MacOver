import ApplicationServices
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PlayCoverMCP
import ScreenCaptureKit
import UniformTypeIdentifiers

nonisolated enum AXBridgeError: LocalizedError, Sendable {
    case permissionDenied
    case noWindow(pid_t)
    case nodeNotFound(String)
    case actionFailed(String)
    case screenshotFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Accessibility permission is not granted for MacOver. Enable it in Settings -> MCP."
        case .noWindow(let pid):
            return "No accessible or visible window found for pid \(pid)."
        case .nodeNotFound(let id):
            return "AXUIElement handle not found for node \(id). Re-run macover_ui_snapshot."
        case .actionFailed(let detail):
            return "Accessibility action failed: \(detail)"
        case .screenshotFailed(let detail):
            return "Screenshot capture failed: \(detail)"
        }
    }
}

nonisolated struct EncodedScreenshotPayload: Sendable {
    let base64Data: String
    let mimeType: String
    let pixelWidth: Int
    let pixelHeight: Int
    let logicalWidth: Double
    let logicalHeight: Double
}

nonisolated struct ContentViewportMapping: Equatable, Sendable {
    let cropPixelRect: CGRect
    let contentLogicalSize: CGSize
    let mappedLogicalSize: CGSize
}

nonisolated struct ScreenshotCaptureOptions: Sendable {
    let clipRect: UITreeRect?
    let maxDim: Int
    let format: String
    let quality: Double
    let overlayNodes: [CompactedUINode]
    let drawGrid: Bool
    let targetViewport: CGSize?

    init(
        clipRect: UITreeRect?,
        maxDim: Int,
        format: String,
        quality: Double,
        overlayNodes: [CompactedUINode],
        drawGrid: Bool = false,
        targetViewport: CGSize? = nil
    ) {
        self.clipRect = clipRect
        self.maxDim = maxDim
        self.format = format
        self.quality = quality
        self.overlayNodes = overlayNodes
        self.drawGrid = drawGrid
        self.targetViewport = targetViewport
    }
}

actor AXAccessibilityEngine {
    private var elementCache: [String: [String: AXUIElement]] = [:]

    static nonisolated func isProcessTrusted(prompt: Bool = false) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func clearCache(for bundleID: String) {
        elementCache.removeValue(forKey: bundleID)
    }

    static nonisolated func resolveContentViewportMapping(
        windowFrame: CGRect,
        imagePixelSize: CGSize,
        axContentFrame: CGRect? = nil,
        axTitlebarHeight: Double? = nil,
        targetViewport: CGSize? = nil
    ) -> ContentViewportMapping {
        let winW = max(1.0, Double(windowFrame.width))
        let winH = max(1.0, Double(windowFrame.height))
        let imgW = max(1.0, Double(imagePixelSize.width))
        let imgH = max(1.0, Double(imagePixelSize.height))

        var leftInset = 0.0
        var topInset = 0.0
        var contentW = winW
        var contentH = winH

        if let axContentFrame,
           axContentFrame.width >= 0.85 * winW,
           axContentFrame.height >= 0.50 * winH,
           axContentFrame.minY >= windowFrame.minY,
           (axContentFrame.minY - windowFrame.minY) <= 80.0 {
            leftInset = max(0.0, Double(axContentFrame.minX - windowFrame.minX))
            topInset = max(0.0, Double(axContentFrame.minY - windowFrame.minY))
            contentW = max(1.0, min(Double(axContentFrame.width), winW - leftInset))
            contentH = max(1.0, min(Double(axContentFrame.height), winH - topInset))
        } else if let axTitlebarHeight,
                  axTitlebarHeight >= 1.0,
                  axTitlebarHeight <= 80.0,
                  winH > axTitlebarHeight + 20.0 {
            topInset = axTitlebarHeight
            contentH = winH - topInset
        } else if let targetViewport,
                  targetViewport.width > 0,
                  targetViewport.height > 0 {
            let inferredTop = winH - Double(targetViewport.height) * (winW / Double(targetViewport.width))
            if inferredTop >= 16.0, inferredTop <= 64.0, winH > inferredTop + 20.0 {
                topInset = inferredTop
                contentH = winH - topInset
            }
        }

        let scaleX = imgW / winW
        let scaleY = imgH / winH
        let cropX = max(0.0, min(imgW - 1.0, (leftInset * scaleX).rounded()))
        let cropY = max(0.0, min(imgH - 1.0, (topInset * scaleY).rounded()))
        let cropW = max(1.0, min(imgW - cropX, (contentW * scaleX).rounded()))
        let cropH = max(1.0, min(imgH - cropY, (contentH * scaleY).rounded()))
        let cropPixelRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH)

        let contentLogicalSize = CGSize(width: contentW, height: contentH)
        let mappedLogicalSize: CGSize
        if let targetViewport, targetViewport.width > 0, targetViewport.height > 0 {
            mappedLogicalSize = targetViewport
        } else {
            mappedLogicalSize = contentLogicalSize
        }
        return ContentViewportMapping(
            cropPixelRect: cropPixelRect,
            contentLogicalSize: contentLogicalSize,
            mappedLogicalSize: mappedLogicalSize
        )
    }

    func captureTree(
        pid: pid_t,
        bundleID: String,
        maxDepth: Int = 12,
        maxNodes: Int = 500,
        targetViewport: CGSize? = nil,
        cacheElements: Bool = true
    ) throws -> RawUITreeSnapshot {
        guard Self.isProcessTrusted(prompt: false) else {
            throw AXBridgeError.permissionDenied
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 1.0)
        _ = AXUIElementSetAttributeValue(
            appElement,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )

        var windows = copyAttribute(appElement, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if windows.isEmpty,
           let focused = copyElementAttribute(appElement, kAXFocusedWindowAttribute) {
            windows = [focused]
        }
        guard !windows.isEmpty else {
            throw AXBridgeError.noWindow(pid)
        }

        let primaryWindow = copyElementAttribute(appElement, kAXMainWindowAttribute)
            ?? copyElementAttribute(appElement, kAXFocusedWindowAttribute)
            ?? windows[0]
        let winFrame = readFrame(primaryWindow) ?? UITreeRect(x: 0, y: 0, width: 1280, height: 800)
        let metrics = extractWindowContentMetrics(from: primaryWindow, windowFrame: CGRect(
            x: winFrame.x,
            y: winFrame.y,
            width: winFrame.width,
            height: winFrame.height
        ))
        let winCGRect = CGRect(x: winFrame.x, y: winFrame.y, width: winFrame.width, height: winFrame.height)
        let mapping = Self.resolveContentViewportMapping(
            windowFrame: winCGRect,
            imagePixelSize: winCGRect.size,
            axContentFrame: metrics.contentFrame,
            axTitlebarHeight: metrics.titlebarHeight,
            targetViewport: targetViewport
        )
        let contentOriginFrame = UITreeRect(
            x: winFrame.x + mapping.cropPixelRect.minX,
            y: winFrame.y + mapping.cropPixelRect.minY,
            width: mapping.contentLogicalSize.width,
            height: mapping.contentLogicalSize.height
        )
        let scaleX = mapping.mappedLogicalSize.width / max(1.0, mapping.contentLogicalSize.width)
        let scaleY = mapping.mappedLogicalSize.height / max(1.0, mapping.contentLogicalSize.height)
        var context = TreeBuildContext(maxDepth: maxDepth, maxNodes: maxNodes, scaleX: scaleX, scaleY: scaleY)

        var rootChildren: [UITreeNode] = []
        rootChildren.reserveCapacity(windows.count)
        for window in windows {
            let originFrame = CFEqual(window, primaryWindow)
                ? contentOriginFrame
                : (readFrame(window) ?? contentOriginFrame)
            if let built = buildNode(window, depth: 0, originFrame: originFrame, context: &context) {
                rootChildren.append(built)
            }
        }
        if cacheElements {
            elementCache[bundleID] = context.nodeMap
        }

        let rootNode: UITreeNode
        if rootChildren.count == 1, let single = rootChildren.first {
            rootNode = single
        } else {
            rootNode = UITreeNode(
                id: "ax-app-root",
                role: "AXWindow",
                label: bundleID,
                frame: UITreeRect(
                    x: 0,
                    y: 0,
                    width: mapping.mappedLogicalSize.width,
                    height: mapping.mappedLogicalSize.height
                ),
                children: rootChildren
            )
        }

        return RawUITreeSnapshot(
            bundleID: bundleID,
            pid: pid,
            width: max(1, mapping.mappedLogicalSize.width),
            height: max(1, mapping.mappedLogicalSize.height),
            source: .ax,
            isCanvasOnlyHint: !context.hasInteractive && winFrame.width > 100 && winFrame.height > 100,
            root: rootNode
        )
    }

    private nonisolated struct AXElementKey: Hashable {
        let element: AXUIElement

        func hash(into hasher: inout Hasher) {
            hasher.combine(CFHash(element))
        }

        static func == (lhs: AXElementKey, rhs: AXElementKey) -> Bool {
            CFEqual(lhs.element, rhs.element)
        }
    }

    private struct TreeBuildContext {
        let maxDepth: Int
        let maxNodes: Int
        let scaleX: Double
        let scaleY: Double
        var nodeMap: [String: AXUIElement] = [:]
        var visitedElements = Set<AXElementKey>()
        var nodeCounter = 0
        var hasInteractive = false
    }

    private func extractWindowContentMetrics(
        from window: AXUIElement,
        windowFrame: CGRect
    ) -> (contentFrame: CGRect?, titlebarHeight: Double?) {
        var contentFrame: CGRect?
        var titlebarHeight: Double?
        let children = copyAttribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
        for child in children {
            guard let childRect = readFrame(child) else { continue }
            let cgRect = CGRect(x: childRect.x, y: childRect.y, width: childRect.width, height: childRect.height)
            let role = (copyAttribute(child, kAXRoleAttribute) as? String) ?? ""
            if role == kAXToolbarRole || role == kAXButtonRole {
                let bottomOffset = Double(cgRect.maxY - windowFrame.minY)
                if bottomOffset > 0, bottomOffset <= 80.0 {
                    titlebarHeight = max(titlebarHeight ?? 0.0, bottomOffset)
                }
                continue
            }
            if cgRect.width >= 0.85 * windowFrame.width,
               cgRect.height >= 0.50 * windowFrame.height,
               cgRect.minY >= windowFrame.minY,
               Double(cgRect.minY - windowFrame.minY) <= 80.0 {
                if let existing = contentFrame {
                    if cgRect.width * cgRect.height > existing.width * existing.height {
                        contentFrame = cgRect
                    }
                } else {
                    contentFrame = cgRect
                }
            }
        }
        return (contentFrame, titlebarHeight)
    }

    private func queryWindowContentMetrics(
        pid: pid_t,
        windowFrame: CGRect
    ) -> (contentFrame: CGRect?, titlebarHeight: Double?) {
        guard Self.isProcessTrusted(prompt: false) else {
            return (nil, nil)
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        var windows = copyAttribute(appElement, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if windows.isEmpty, let focused = copyElementAttribute(appElement, kAXFocusedWindowAttribute) {
            windows = [focused]
        }
        guard !windows.isEmpty else { return (nil, nil) }
        let matched = windows.min { lhs, rhs in
            let lf = readFrame(lhs)
            let rf = readFrame(rhs)
            let ld = lf.map {
                abs($0.width - windowFrame.width) + abs($0.height - windowFrame.height)
            } ?? .greatestFiniteMagnitude
            let rd = rf.map {
                abs($0.width - windowFrame.width) + abs($0.height - windowFrame.height)
            } ?? .greatestFiniteMagnitude
            return ld < rd
        } ?? windows[0]
        return extractWindowContentMetrics(from: matched, windowFrame: windowFrame)
    }

    private func buildNode(
        _ element: AXUIElement,
        depth: Int,
        originFrame: UITreeRect,
        context: inout TreeBuildContext
    ) -> UITreeNode? {
        if depth > context.maxDepth || context.nodeCounter >= context.maxNodes {
            return nil
        }
        let key = AXElementKey(element: element)
        if context.visitedElements.contains(key) {
            return nil
        }
        context.visitedElements.insert(key)

        context.nodeCounter += 1
        let nodeID = "ax-\(context.nodeCounter)"
        context.nodeMap[nodeID] = element

        let rawRole = (copyAttribute(element, kAXRoleAttribute) as? String) ?? "AXGroup"
        let subrole = copyAttribute(element, kAXSubroleAttribute) as? String
        let title = copyAttribute(element, kAXTitleAttribute) as? String
        let desc = copyAttribute(element, kAXDescriptionAttribute) as? String
        let label = (title?.isEmpty == false ? title : desc)
        let valueStr = stringifyValue(copyAttribute(element, kAXValueAttribute))
        let identifier = copyAttribute(element, kAXIdentifierAttribute) as? String
        let enabled = (copyAttribute(element, kAXEnabledAttribute) as? Bool) ?? true
        let selected = (copyAttribute(element, kAXSelectedAttribute) as? Bool) ?? false
        let focused = (copyAttribute(element, kAXFocusedAttribute) as? Bool) ?? false
        let absFrame = readFrame(element) ?? UITreeRect(x: 0, y: 0, width: 0, height: 0)
        let relFrame = UITreeRect(
            x: (absFrame.x - originFrame.x) * context.scaleX,
            y: (absFrame.y - originFrame.y) * context.scaleY,
            width: absFrame.width * context.scaleX,
            height: absFrame.height * context.scaleY
        )
        let actions = copyActions(element)
        let interactive = isInteractiveAX(role: rawRole, actions: actions)
        if interactive {
            context.hasInteractive = true
        }
        let isList = rawRole == kAXListRole || rawRole == kAXTableRole || rawRole == kAXOutlineRole

        let axChildren = copyAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        var children: [UITreeNode] = []
        children.reserveCapacity(axChildren.count)
        for child in axChildren {
            if context.nodeCounter >= context.maxNodes { break }
            if let built = buildNode(child, depth: depth + 1, originFrame: originFrame, context: &context) {
                children.append(built)
            }
        }

        return UITreeNode(
            id: nodeID,
            role: rawRole,
            subrole: subrole,
            label: label,
            value: valueStr,
            identifier: identifier,
            enabled: enabled,
            selected: selected,
            focused: focused,
            hidden: false,
            alpha: 1.0,
            frame: relFrame,
            actions: actions,
            isInteractive: interactive,
            isListContainer: isList,
            isCanvas: false,
            children: children
        )
    }

    func performAction(
        bundleID: String,
        nodeID: String,
        action: String,
        text: String?,
        clear: Bool
    ) throws {
        guard let element = elementCache[bundleID]?[nodeID] else {
            throw AXBridgeError.nodeNotFound(nodeID)
        }
        AXUIElementSetMessagingTimeout(element, 1.0)

        switch action {
        case "press":
            try performAXAction(element, name: kAXPressAction as CFString)
        case "increment":
            try performAXAction(element, name: kAXIncrementAction as CFString)
        case "decrement":
            try performAXAction(element, name: kAXDecrementAction as CFString)
        case "menu":
            try performAXAction(element, name: kAXShowMenuAction as CFString)
        case "scroll_to":
            try performAXAction(element, name: "AXScrollToVisible" as CFString)
        case "set_value", "input":
            let nextText = text ?? ""
            _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            let finalText: String
            if action == "input" && !clear,
               let existing = stringifyValue(copyAttribute(element, kAXValueAttribute)),
               !existing.isEmpty {
                finalText = existing + nextText
            } else {
                finalText = nextText
            }
            let err = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, finalText as CFString)
            if err != .success {
                throw AXBridgeError.actionFailed("AXSetValue returned \(err.rawValue)")
            }
        default:
            throw AXBridgeError.actionFailed("Unsupported AX action '\(action)' (use bridge for touch gestures)")
        }
    }

    func captureWindowCGImage(
        pid: pid_t,
        targetViewport: CGSize? = nil
    ) async throws -> (image: CGImage, logicalSize: CGSize) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let matchingWindows = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.frame.width > 20 && $0.frame.height > 20
        }
        let primaryLayerWindows = matchingWindows.filter { $0.windowLayer == 0 }
        let candidatePool = primaryLayerWindows.isEmpty ? matchingWindows : primaryLayerWindows
        guard let targetWindow = candidatePool.max(by: { lhs, rhs in
            let lhsArea = lhs.frame.width * lhs.frame.height
            let rhsArea = rhs.frame.width * rhs.frame.height
            if lhsArea != rhsArea {
                return lhsArea < rhsArea
            }
            return !lhs.isActive && rhs.isActive
        }) else {
            throw AXBridgeError.noWindow(pid)
        }

        let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
        let config = SCStreamConfiguration()
        config.scalesToFit = true
        let winSize = targetWindow.frame.size
        config.width = max(1, Int(winSize.width.rounded()))
        config.height = max(1, Int(winSize.height.rounded()))
        config.showsCursor = false

        let rawImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )
        let metrics = queryWindowContentMetrics(pid: pid, windowFrame: targetWindow.frame)
        let mapping = Self.resolveContentViewportMapping(
            windowFrame: targetWindow.frame,
            imagePixelSize: CGSize(width: rawImage.width, height: rawImage.height),
            axContentFrame: metrics.contentFrame,
            axTitlebarHeight: metrics.titlebarHeight,
            targetViewport: targetViewport
        )
        let fullBounds = CGRect(x: 0, y: 0, width: rawImage.width, height: rawImage.height)
        if mapping.cropPixelRect.width >= 2,
           mapping.cropPixelRect.height >= 2,
           mapping.cropPixelRect != fullBounds,
           let cropped = rawImage.cropping(to: mapping.cropPixelRect) {
            return (cropped, mapping.mappedLogicalSize)
        }
        return (rawImage, mapping.mappedLogicalSize)
    }

    func captureWindowScreenshot(
        pid: pid_t,
        options: ScreenshotCaptureOptions
    ) async throws -> EncodedScreenshotPayload {
        let captured = try await captureWindowCGImage(pid: pid, targetViewport: options.targetViewport)
        return try Self.encodeProcessedCGImage(
            captured.image,
            logicalSize: captured.logicalSize,
            options: options
        )
    }

    @concurrent
    nonisolated static func annotateImageData(
        _ imageData: Data,
        logicalSize: CGSize,
        options: ScreenshotCaptureOptions
    ) async throws -> EncodedScreenshotPayload {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw AXBridgeError.screenshotFailed("Failed to decode container screenshot image data")
        }
        let resolvedSize = (logicalSize.width > 0 && logicalSize.height > 0)
            ? logicalSize
            : CGSize(width: cgImage.width, height: cgImage.height)
        return try encodeProcessedCGImage(cgImage, logicalSize: resolvedSize, options: options)
    }

    static func encodeProcessedCGImage(
        _ initialImage: CGImage,
        logicalSize winSize: CGSize,
        options: ScreenshotCaptureOptions
    ) throws -> EncodedScreenshotPayload {
        var image = initialImage
        if options.drawGrid {
            image = Self.drawNormalizedGrid(on: image, logicalSize: winSize) ?? image
        }
        if !options.overlayNodes.isEmpty {
            image = Self.drawOverlay(on: image, nodes: options.overlayNodes, logicalSize: winSize) ?? image
        }

        if let clipRect = options.clipRect {
            let scaleX = Double(image.width) / max(1.0, winSize.width)
            let scaleY = Double(image.height) / max(1.0, winSize.height)
            let cropBounds = CGRect(
                x: clipRect.x * scaleX,
                y: clipRect.y * scaleY,
                width: clipRect.width * scaleX,
                height: clipRect.height * scaleY
            ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard !cropBounds.isNull, cropBounds.width >= 2, cropBounds.height >= 2,
                  let cropped = image.cropping(to: cropBounds) else {
                throw AXBridgeError.screenshotFailed("Requested clipRect lies outside captured window bounds")
            }
            image = cropped
        }

        let boundedMaxDim = max(128, min(2048, options.maxDim))
        let maxSide = max(image.width, image.height)
        if maxSide > boundedMaxDim {
            let ratio = Double(boundedMaxDim) / Double(maxSide)
            let targetW = max(1, Int((Double(image.width) * ratio).rounded()))
            let targetH = max(1, Int((Double(image.height) * ratio).rounded()))
            if let resized = Self.resize(image: image, width: targetW, height: targetH) {
                image = resized
            }
        }

        let isPNG = options.format.lowercased() == "png"
        let utType = isPNG ? UTType.png.identifier : UTType.jpeg.identifier
        let mimeType = isPNG ? "image/png" : "image/jpeg"
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, utType as CFString, 1, nil) else {
            throw AXBridgeError.screenshotFailed("Failed to create CGImageDestination")
        }
        let clampedQuality = min(1.0, max(0.2, options.quality))
        let props: [CFString: Any] = isPNG
            ? [:]
            : [kCGImageDestinationLossyCompressionQuality: clampedQuality]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw AXBridgeError.screenshotFailed("Failed to finalize image encoding")
        }

        return EncodedScreenshotPayload(
            base64Data: (outData as Data).base64EncodedString(),
            mimeType: mimeType,
            pixelWidth: image.width,
            pixelHeight: image.height,
            logicalWidth: winSize.width,
            logicalHeight: winSize.height
        )
    }

    private func performAXAction(_ element: AXUIElement, name: CFString) throws {
        let err = AXUIElementPerformAction(element, name)
        if err != .success {
            throw AXBridgeError.actionFailed("AXPerformAction(\(name)) returned \(err.rawValue)")
        }
    }

    private func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    private func copyElementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let raw = copyAttribute(element, attribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(raw, to: AXUIElement.self)
    }

    private func copyActions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let list = names as? [String] else {
            return []
        }
        return list
    }

    private func readFrame(_ element: AXUIElement) -> UITreeRect? {
        guard let posVal = copyAttribute(element, kAXPositionAttribute),
              let sizeVal = copyAttribute(element, kAXSizeAttribute),
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        let posAX = unsafeDowncast(posVal, to: AXValue.self)
        let sizeAX = unsafeDowncast(sizeVal, to: AXValue.self)
        guard AXValueGetValue(posAX, .cgPoint, &point),
              AXValueGetValue(sizeAX, .cgSize, &size) else {
            return nil
        }
        return UITreeRect(x: point.x, y: point.y, width: size.width, height: size.height)
    }

    private func stringifyValue(_ value: CFTypeRef?) -> String? {
        guard let value else { return nil }
        if let str = value as? String {
            return str
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "1" : "0"
            }
            return num.stringValue
        }
        return nil
    }

    private func isInteractiveAX(role: String, actions: [String]) -> Bool {
        if actions.contains(kAXPressAction)
            || actions.contains(kAXIncrementAction)
            || actions.contains(kAXDecrementAction)
            || actions.contains(kAXShowMenuAction) {
            return true
        }
        switch role {
        case kAXButtonRole, kAXTextFieldRole, "AXSearchField", kAXTextAreaRole,
             kAXCheckBoxRole, "AXSwitch", kAXSliderRole, kAXPopUpButtonRole,
             kAXRadioButtonRole, "AXLink", kAXMenuItemRole, "AXTab":
            return true
        default:
            return false
        }
    }

    private static func resize(image: CGImage, width: Int, height: Int) -> CGImage? {
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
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

    private static func drawOverlay(
        on image: CGImage,
        nodes: [CompactedUINode],
        logicalSize: CGSize
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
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
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let scaleX = Double(width) / max(1.0, logicalSize.width)
        let scaleY = Double(height) / max(1.0, logicalSize.height)
        ctx.setLineWidth(2.0)

        for node in nodes.prefix(40) where !node.frame.isEmpty {
            let flippedY = Double(height) - (node.frame.y + node.frame.height) * scaleY
            let rect = CGRect(
                x: node.frame.x * scaleX,
                y: flippedY,
                width: node.frame.width * scaleX,
                height: node.frame.height * scaleY
            )
            ctx.setStrokeColor(red: 0.95, green: 0.25, blue: 0.2, alpha: 0.9)
            ctx.stroke(rect)

            let badgeRect = CGRect(x: rect.minX, y: max(2, rect.maxY - 18), width: 42, height: 18)
            ctx.setFillColor(red: 0.95, green: 0.25, blue: 0.2, alpha: 0.9)
            ctx.fill(badgeRect)

            let font = CTFontCreateWithName("Menlo-Bold" as CFString, 11, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
                    red: 1, green: 1, blue: 1, alpha: 1
                )
            ]
            let attrStr = CFAttributedStringCreate(nil, node.ref as CFString, attrs as CFDictionary)
            if let attrStr {
                let line = CTLineCreateWithAttributedString(attrStr)
                ctx.textPosition = CGPoint(x: badgeRect.minX + 4, y: badgeRect.minY + 4)
                CTLineDraw(line, ctx)
            }
        }
        return ctx.makeImage()
    }

    private static func drawNormalizedGrid(
        on image: CGImage,
        logicalSize _: CGSize
    ) -> CGImage? {
        let width = image.width
        let height = image.height
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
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
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.setStrokeColor(red: 0.2, green: 0.75, blue: 1.0, alpha: 0.45)

        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 10, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(
                red: 0.15, green: 0.85, blue: 1.0, alpha: 0.9
            )
        ]

        for step in 1...9 {
            let frac = Double(step) / 10.0
            let px = CGFloat(frac * Double(width))
            let py = CGFloat((1.0 - frac) * Double(height))

            ctx.move(to: CGPoint(x: px, y: 0))
            ctx.addLine(to: CGPoint(x: px, y: CGFloat(height)))
            ctx.strokePath()

            ctx.move(to: CGPoint(x: 0, y: py))
            ctx.addLine(to: CGPoint(x: CGFloat(width), y: py))
            ctx.strokePath()

            let label = String(format: "%.1f", frac)
            if let attr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary) {
                let line = CTLineCreateWithAttributedString(attr)
                ctx.textPosition = CGPoint(x: px + 2, y: CGFloat(height) - 14)
                CTLineDraw(line, ctx)
                ctx.textPosition = CGPoint(x: 4, y: py + 2)
                CTLineDraw(line, ctx)
            }
        }
        return ctx.makeImage()
    }

    func sendKeyboardEvent(pid: pid_t, key: String, modifiers: [String]) throws {
        guard Self.isProcessTrusted(prompt: false) else {
            throw AXBridgeError.permissionDenied
        }
        guard let keyCode = Self.virtualKeyCode(for: key) else {
            throw AXBridgeError.actionFailed("Unsupported key '\(key)'")
        }
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw AXBridgeError.actionFailed("Failed to allocate CGEvent for key '\(key)'")
        }
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "meta":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            default:
                break
            }
        }
        if !flags.isEmpty {
            down.flags = flags
            up.flags = flags
        }
        down.postToPid(pid)
        up.postToPid(pid)
    }

    private static let keyCodeTable: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
        "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36, "l": 37,
        "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "backspace": 51,
        "delete": 51, "esc": 53, "escape": 53,
        "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103,
        "f10": 109, "f12": 111, "home": 115, "pageup": 116, "forwarddelete": 117,
        "f4": 118, "end": 119, "f2": 120, "pagedown": 121, "f1": 122,
        "left": 123, "right": 124, "down": 125, "up": 126
    ]

    private static func virtualKeyCode(for rawKey: String) -> CGKeyCode? {
        let lower = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return keyCodeTable[lower]
    }
}
