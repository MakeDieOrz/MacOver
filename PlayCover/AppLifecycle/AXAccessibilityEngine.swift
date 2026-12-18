import ApplicationServices
import CoreGraphics
import CoreImage
import CoreText
import CoreVideo
import Foundation
import ImageIO
import PlayCoverMCP
@preconcurrency import ScreenCaptureKit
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

nonisolated private final class PooledWindowStream: @unchecked Sendable {
    let pid: pid_t
    let windowID: CGWindowID
    let windowFrame: CGRect
    private let buffer: SCWindowFrameBuffer

    init(pid: pid_t, windowID: CGWindowID, windowFrame: CGRect) {
        self.pid = pid
        self.windowID = windowID
        self.windowFrame = windowFrame
        self.buffer = SCWindowFrameBuffer(
            queueLabel: "app.makedie.MacOver.AXStreamPool.\(pid)",
            qos: .userInitiated
        )
    }

    func start(window: SCWindow) async throws {
        try await buffer.start(
            window: window,
            pixelWidth: max(1, Int(window.frame.width.rounded())),
            pixelHeight: max(1, Int(window.frame.height.rounded())),
            fps: 15,
            queueDepth: 2,
            respectPermanentClose: true
        )
    }

    func freshCGImage(maxAgeNs: UInt64 = 250_000_000) -> CGImage? {
        buffer.renderLatest(maxAgeNs: maxAgeNs)?.image
    }

    func stop() async {
        await buffer.stop(permanently: true)
    }
}

nonisolated private struct ViewportMetricsCacheKey: Hashable, Sendable {
    let pid: pid_t
    let x: Int
    let y: Int
    let width: Int
    let height: Int
}

nonisolated private struct CachedViewportMetrics: Sendable {
    let contentFrame: CGRect?
    let titlebarHeight: Double?
    let timestampNs: UInt64
}

nonisolated private final class SendableCFBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

actor AXAccessibilityEngine {
    private var elementCache: [String: [String: AXUIElement]] = [:]
    private var pidByBundleID: [String: pid_t] = [:]
    private var manualAXConfiguredPIDs: Set<pid_t> = []
    private var viewportMetricsCache: [ViewportMetricsCacheKey: CachedViewportMetrics] = [:]
    private var streamPool: [pid_t: PooledWindowStream] = [:]
    private var streamIdleTasks: [pid_t: Task<Void, Never>] = [:]
    private var warmingPIDs: Set<pid_t> = []

    private static let sharedSRGBColorSpace: CGColorSpace = {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }()
    private static let overlayFontBox = SendableCFBox<CTFont>(CTFontCreateWithName("Menlo-Bold" as CFString, 11, nil))
    private static let gridFontBox = SendableCFBox<CTFont>(CTFontCreateWithName("Menlo-Bold" as CFString, 10, nil))
    private static var overlayFont: CTFont { overlayFontBox.value }
    private static var gridFont: CTFont { gridFontBox.value }
    private static let overlayWhiteCGColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
    private static let gridTextCGColor = CGColor(red: 0.15, green: 0.85, blue: 1.0, alpha: 0.9)
    private static let nodeAttributesBox = SendableCFBox<CFArray>([
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXIdentifierAttribute,
        kAXEnabledAttribute,
        kAXSelectedAttribute,
        kAXFocusedAttribute,
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXChildrenAttribute
    ] as CFArray)
    private static let childContentAttributesBox = SendableCFBox<CFArray>([
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXRoleAttribute
    ] as CFArray)
    private static var nodeAttributesCFArray: CFArray { nodeAttributesBox.value }
    private static var childContentAttributesCFArray: CFArray { childContentAttributesBox.value }

    static nonisolated func isProcessTrusted(prompt: Bool = false) -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    func clearCache(for bundleID: String) {
        elementCache.removeValue(forKey: bundleID)
        if let pid = pidByBundleID.removeValue(forKey: bundleID) {
            manualAXConfiguredPIDs.remove(pid)
            viewportMetricsCache = viewportMetricsCache.filter { $0.key.pid != pid }
            evictPooledStream(for: pid)
        }
    }

    private func evictPooledStream(for pid: pid_t) {
        streamIdleTasks.removeValue(forKey: pid)?.cancel()
        warmingPIDs.remove(pid)
        if let pooled = streamPool.removeValue(forKey: pid) {
            Task.detached(priority: .utility) {
                await pooled.stop()
            }
        }
    }

    private func scheduleStreamIdleEviction(for pid: pid_t) {
        streamIdleTasks[pid]?.cancel()
        streamIdleTasks[pid] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            await self?.evictPooledStream(for: pid)
        }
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
        pidByBundleID[bundleID] = pid
        if !manualAXConfiguredPIDs.contains(pid) {
            _ = AXUIElementSetAttributeValue(
                appElement,
                "AXManualAccessibility" as CFString,
                kCFBooleanTrue
            )
            manualAXConfiguredPIDs.insert(pid)
        }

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

    private nonisolated static func extractWindowContentMetricsStatic(
        from window: AXUIElement,
        windowFrame: CGRect
    ) -> (contentFrame: CGRect?, titlebarHeight: Double?) {
        var contentFrame: CGRect?
        var titlebarHeight: Double?
        let children = copyAttributeStatic(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
        for child in children {
            var valuesRef: CFArray?
            let batchErr = AXUIElementCopyMultipleAttributeValues(
                child,
                childContentAttributesCFArray,
                [],
                &valuesRef
            )
            let childRect: UITreeRect?
            let role: String
            if batchErr == .success, let arr = valuesRef as? [AnyObject], arr.count == 3 {
                childRect = decodeFrameStatic(posVal: arr[0], sizeVal: arr[1])
                role = (arr[2] as? String) ?? ""
            } else {
                childRect = readFrameStatic(child)
                role = (copyAttributeStatic(child, kAXRoleAttribute) as? String) ?? ""
            }
            guard let childRect else { continue }
            let cgRect = CGRect(x: childRect.x, y: childRect.y, width: childRect.width, height: childRect.height)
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

    private func extractWindowContentMetrics(
        from window: AXUIElement,
        windowFrame: CGRect
    ) -> (contentFrame: CGRect?, titlebarHeight: Double?) {
        Self.extractWindowContentMetricsStatic(from: window, windowFrame: windowFrame)
    }

    nonisolated static func queryWindowContentMetricsDirect(
        pid: pid_t,
        windowFrame: CGRect
    ) -> (contentFrame: CGRect?, titlebarHeight: Double?) {
        guard isProcessTrusted(prompt: false) else {
            return (nil, nil)
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        var windows = copyAttributeStatic(appElement, kAXWindowsAttribute) as? [AXUIElement] ?? []
        if windows.isEmpty, let focused = copyElementAttributeStatic(appElement, kAXFocusedWindowAttribute) {
            windows = [focused]
        }
        guard !windows.isEmpty else { return (nil, nil) }
        let matched = windows.min { lhs, rhs in
            let lf = readFrameStatic(lhs)
            let rf = readFrameStatic(rhs)
            let ld = lf.map {
                abs($0.width - windowFrame.width) + abs($0.height - windowFrame.height)
            } ?? .greatestFiniteMagnitude
            let rd = rf.map {
                abs($0.width - windowFrame.width) + abs($0.height - windowFrame.height)
            } ?? .greatestFiniteMagnitude
            return ld < rd
        } ?? windows[0]
        return extractWindowContentMetricsStatic(from: matched, windowFrame: windowFrame)
    }

    private func queryWindowContentMetrics(
        pid: pid_t,
        windowFrame: CGRect
    ) -> (contentFrame: CGRect?, titlebarHeight: Double?) {
        let key = ViewportMetricsCacheKey(
            pid: pid,
            x: Int(windowFrame.origin.x.rounded()),
            y: Int(windowFrame.origin.y.rounded()),
            width: Int(windowFrame.width.rounded()),
            height: Int(windowFrame.height.rounded())
        )
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if let cached = viewportMetricsCache[key], nowNs &- cached.timestampNs < 5_000_000_000 {
            return (cached.contentFrame, cached.titlebarHeight)
        }
        let metrics = Self.queryWindowContentMetricsDirect(pid: pid, windowFrame: windowFrame)
        if Self.isProcessTrusted(prompt: false) {
            if viewportMetricsCache.count >= 64, let oldestKey = viewportMetricsCache.keys.first {
                viewportMetricsCache.removeValue(forKey: oldestKey)
            }
            viewportMetricsCache[key] = CachedViewportMetrics(
                contentFrame: metrics.contentFrame,
                titlebarHeight: metrics.titlebarHeight,
                timestampNs: nowNs
            )
        }
        return metrics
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

        var batchValuesRef: CFArray?
        let batchStatus = AXUIElementCopyMultipleAttributeValues(
            element,
            Self.nodeAttributesCFArray,
            [],
            &batchValuesRef
        )
        let rawRole: String
        let subrole: String?
        let label: String?
        let valueStr: String?
        let identifier: String?
        let enabled: Bool
        let selected: Bool
        let focused: Bool
        let absFrame: UITreeRect
        let axChildren: [AXUIElement]

        if batchStatus == .success, let arr = batchValuesRef as? [AnyObject], arr.count == 12 {
            rawRole = (arr[0] as? String) ?? "AXGroup"
            subrole = arr[1] as? String
            let title = arr[2] as? String
            let desc = arr[3] as? String
            label = (title?.isEmpty == false ? title : desc)
            valueStr = stringifyValue(arr[4])
            identifier = arr[5] as? String
            enabled = (arr[6] as? Bool) ?? true
            selected = (arr[7] as? Bool) ?? false
            focused = (arr[8] as? Bool) ?? false
            absFrame = decodeFrame(posVal: arr[9], sizeVal: arr[10]) ?? UITreeRect(x: 0, y: 0, width: 0, height: 0)
            axChildren = (arr[11] as? [AXUIElement]) ?? []
        } else {
            rawRole = (copyAttribute(element, kAXRoleAttribute) as? String) ?? "AXGroup"
            subrole = copyAttribute(element, kAXSubroleAttribute) as? String
            let title = copyAttribute(element, kAXTitleAttribute) as? String
            let desc = copyAttribute(element, kAXDescriptionAttribute) as? String
            label = (title?.isEmpty == false ? title : desc)
            valueStr = stringifyValue(copyAttribute(element, kAXValueAttribute))
            identifier = copyAttribute(element, kAXIdentifierAttribute) as? String
            enabled = (copyAttribute(element, kAXEnabledAttribute) as? Bool) ?? true
            selected = (copyAttribute(element, kAXSelectedAttribute) as? Bool) ?? false
            focused = (copyAttribute(element, kAXFocusedAttribute) as? Bool) ?? false
            absFrame = readFrame(element) ?? UITreeRect(x: 0, y: 0, width: 0, height: 0)
            axChildren = copyAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }

        let relFrame = UITreeRect(
            x: (absFrame.x - originFrame.x) * context.scaleX,
            y: (absFrame.y - originFrame.y) * context.scaleY,
            width: absFrame.width * context.scaleX,
            height: absFrame.height * context.scaleY
        )
        let actions: [String]
        switch rawRole {
        case kAXScrollBarRole, kAXSplitterRole,
             "AXValueIndicator", "AXRulerMarker", "AXLayoutArea":
            actions = []
        default:
            actions = copyActions(element)
        }
        let interactive = isInteractiveAX(role: rawRole, actions: actions)
        if interactive {
            context.hasInteractive = true
        }
        let isList = rawRole == kAXListRole || rawRole == kAXTableRole || rawRole == kAXOutlineRole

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

    func performActionAtPoint(
        pid: pid_t,
        logicalPoint: LogicalPoint,
        action: String
    ) throws {
        guard Self.isProcessTrusted(prompt: false) else {
            throw AXBridgeError.permissionDenied
        }
        let axActionName: String
        switch action {
        case "press":
            axActionName = kAXPressAction as String
        case "increment":
            axActionName = kAXIncrementAction as String
        case "decrement":
            axActionName = kAXDecrementAction as String
        case "menu":
            axActionName = kAXShowMenuAction as String
        case "scroll_to":
            axActionName = "AXScrollToVisible"
        default:
            throw AXBridgeError.actionFailed("Unsupported AX action '\(action)'")
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 1.0)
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
        let metrics = extractWindowContentMetrics(
            from: primaryWindow,
            windowFrame: CGRect(
                x: winFrame.x,
                y: winFrame.y,
                width: winFrame.width,
                height: winFrame.height
            )
        )
        let baseOrigin = metrics.contentFrame?.origin ?? CGPoint(x: winFrame.x, y: winFrame.y)
        let topOffset = metrics.contentFrame == nil ? (metrics.titlebarHeight ?? 0) : 0
        let contentSize = metrics.contentFrame?.size ?? CGSize(
            width: winFrame.width,
            height: max(1, winFrame.height - topOffset)
        )
        let scaleX = winFrame.width > 0 ? (contentSize.width / winFrame.width) : 1.0
        let scaleY = (winFrame.height - topOffset) > 0
            ? (contentSize.height / max(1, winFrame.height - topOffset))
            : 1.0
        let screenX = Float(baseOrigin.x + logicalPoint.x * scaleX)
        let screenY = Float(baseOrigin.y + topOffset + logicalPoint.y * scaleY)

        var hitElement: AXUIElement?
        let hitErr = AXUIElementCopyElementAtPosition(appElement, screenX, screenY, &hitElement)
        guard hitErr == .success, let hit = hitElement else {
            throw AXBridgeError.actionFailed("AXUIElementCopyElementAtPosition returned \(hitErr.rawValue)")
        }

        var candidate: AXUIElement = hit
        for _ in 0..<4 {
            if copyActions(candidate).contains(axActionName) {
                AXUIElementSetMessagingTimeout(candidate, 1.0)
                try performAXAction(candidate, name: axActionName as CFString)
                return
            }
            guard let parent = copyElementAttribute(candidate, kAXParentAttribute) else { break }
            candidate = parent
        }

        AXUIElementSetMessagingTimeout(hit, 1.0)
        try performAXAction(hit, name: axActionName as CFString)
    }

    private func isWarmStreamStillValid(_ warmStream: PooledWindowStream, pid: pid_t) -> Bool {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionIncludingWindow],
            warmStream.windowID
        ) as? [[String: Any]],
            let winInfo = infoList.first else {
            return false
        }
        guard (winInfo[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid else {
            return false
        }
        let isOnscreen = (winInfo[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
        guard isOnscreen,
              let boundsDict = winInfo[kCGWindowBounds as String] as? NSDictionary,
              let currentBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
            return false
        }
        let tol: CGFloat = 1.0
        return abs(currentBounds.origin.x - warmStream.windowFrame.origin.x) <= tol
            && abs(currentBounds.origin.y - warmStream.windowFrame.origin.y) <= tol
            && abs(currentBounds.width - warmStream.windowFrame.width) <= tol
            && abs(currentBounds.height - warmStream.windowFrame.height) <= tol
    }

    func captureWindowCGImage(
        pid: pid_t,
        targetViewport: CGSize? = nil
    ) async throws -> (image: CGImage, logicalSize: CGSize) {
        if let warmStream = streamPool[pid] {
            if isWarmStreamStillValid(warmStream, pid: pid) {
                if let freshRaw = warmStream.freshCGImage() {
                    scheduleStreamIdleEviction(for: pid)
                    return cropWindowImage(
                        rawImage: freshRaw,
                        pid: pid,
                        windowFrame: warmStream.windowFrame,
                        targetViewport: targetViewport
                    )
                }
            } else {
                evictPooledStream(for: pid)
            }
        }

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

        if let warmStream = streamPool[pid] {
            if warmStream.windowID == targetWindow.windowID,
               warmStream.windowFrame == targetWindow.frame,
               let freshRaw = warmStream.freshCGImage() {
                scheduleStreamIdleEviction(for: pid)
                return cropWindowImage(
                    rawImage: freshRaw,
                    pid: pid,
                    windowFrame: targetWindow.frame,
                    targetViewport: targetViewport
                )
            }
            if warmStream.windowID != targetWindow.windowID || warmStream.windowFrame != targetWindow.frame {
                evictPooledStream(for: pid)
            }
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
        warmWindowStreamIfNeeded(pid: pid, window: targetWindow)
        return cropWindowImage(
            rawImage: rawImage,
            pid: pid,
            windowFrame: targetWindow.frame,
            targetViewport: targetViewport
        )
    }

    private func cropWindowImage(
        rawImage: CGImage,
        pid: pid_t,
        windowFrame: CGRect,
        targetViewport: CGSize?
    ) -> (image: CGImage, logicalSize: CGSize) {
        let metrics = queryWindowContentMetrics(pid: pid, windowFrame: windowFrame)
        let mapping = Self.resolveContentViewportMapping(
            windowFrame: windowFrame,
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

    private func warmWindowStreamIfNeeded(pid: pid_t, window: SCWindow) {
        guard CGPreflightScreenCaptureAccess(),
              streamPool[pid] == nil,
              !warmingPIDs.contains(pid) else {
            return
        }
        warmingPIDs.insert(pid)
        let pooled = PooledWindowStream(
            pid: pid,
            windowID: window.windowID,
            windowFrame: window.frame
        )
        Task { [weak self] in
            do {
                try await pooled.start(window: window)
                guard let self else {
                    await pooled.stop()
                    return
                }
                await self.registerWarmedStream(pooled, pid: pid)
            } catch {
                await self?.finishWarmAttempt(pid: pid, failedStream: pooled)
            }
        }
    }

    private func registerWarmedStream(_ pooled: PooledWindowStream, pid: pid_t) {
        guard warmingPIDs.remove(pid) != nil else {
            Task.detached(priority: .utility) { await pooled.stop() }
            return
        }
        if let existing = streamPool.removeValue(forKey: pid) {
            Task.detached(priority: .utility) { await existing.stop() }
        }
        streamPool[pid] = pooled
        scheduleStreamIdleEviction(for: pid)
    }

    private func finishWarmAttempt(pid: pid_t, failedStream: PooledWindowStream) {
        warmingPIDs.remove(pid)
        Task.detached(priority: .utility) { await failedStream.stop() }
    }

    func captureWindowScreenshot(
        pid: pid_t,
        options: ScreenshotCaptureOptions
    ) async throws -> EncodedScreenshotPayload {
        let captured = try await captureWindowCGImage(pid: pid, targetViewport: options.targetViewport)
        return try await Self.encodeProcessedCGImage(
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
        return try await encodeProcessedCGImage(cgImage, logicalSize: resolvedSize, options: options)
    }

    private struct OverlayRenderSpec {
        let nodes: [CompactedUINode]
        let canvasWidth: Int
        let canvasHeight: Int
        let logicalOrigin: CGPoint
        let logicalSize: CGSize
    }

    private struct GridRenderSpec {
        let canvasWidth: Int
        let canvasHeight: Int
        let fullLogicalSize: CGSize
        let logicalClip: CGRect
    }

    @concurrent
    nonisolated static func encodeProcessedCGImage(
        _ initialImage: CGImage,
        logicalSize winSize: CGSize,
        options: ScreenshotCaptureOptions
    ) async throws -> EncodedScreenshotPayload {
        var workingImage = initialImage
        let logicalClip: CGRect
        if let clipRect = options.clipRect {
            let scaleX = Double(initialImage.width) / max(1.0, winSize.width)
            let scaleY = Double(initialImage.height) / max(1.0, winSize.height)
            let fullBounds = CGRect(x: 0, y: 0, width: initialImage.width, height: initialImage.height)
            let cropBounds = CGRect(
                x: clipRect.x * scaleX,
                y: clipRect.y * scaleY,
                width: clipRect.width * scaleX,
                height: clipRect.height * scaleY
            ).intersection(fullBounds)
            guard !cropBounds.isNull, cropBounds.width >= 2, cropBounds.height >= 2,
                  let cropped = initialImage.cropping(to: cropBounds) else {
                throw AXBridgeError.screenshotFailed("Requested clipRect lies outside captured window bounds")
            }
            workingImage = cropped
            logicalClip = CGRect(
                x: cropBounds.minX / scaleX,
                y: cropBounds.minY / scaleY,
                width: cropBounds.width / scaleX,
                height: cropBounds.height / scaleY
            )
        } else {
            logicalClip = CGRect(origin: .zero, size: winSize)
        }

        let boundedMaxDim = max(128, min(2048, options.maxDim))
        let maxSide = max(workingImage.width, workingImage.height)
        let targetW: Int
        let targetH: Int
        if maxSide > boundedMaxDim {
            let ratio = Double(boundedMaxDim) / Double(maxSide)
            targetW = max(1, Int((Double(workingImage.width) * ratio).rounded()))
            targetH = max(1, Int((Double(workingImage.height) * ratio).rounded()))
        } else {
            targetW = workingImage.width
            targetH = workingImage.height
        }

        let needsResize = (targetW != workingImage.width || targetH != workingImage.height)
        let finalImage: CGImage
        if !options.drawGrid && options.overlayNodes.isEmpty && !needsResize {
            finalImage = workingImage
        } else {
            let candidateCS = workingImage.colorSpace
            let colorSpace = (candidateCS?.model == .rgb) ? (candidateCS ?? sharedSRGBColorSpace) : sharedSRGBColorSpace
            guard let ctx = CGContext(
                data: nil,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                throw AXBridgeError.screenshotFailed("Failed to allocate screenshot bitmap context")
            }
            ctx.interpolationQuality = needsResize ? .high : .none
            ctx.draw(workingImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

            if options.drawGrid {
                drawNormalizedGrid(
                    in: ctx,
                    spec: GridRenderSpec(
                        canvasWidth: targetW,
                        canvasHeight: targetH,
                        fullLogicalSize: winSize,
                        logicalClip: logicalClip
                    )
                )
            }
            if !options.overlayNodes.isEmpty {
                drawOverlay(
                    in: ctx,
                    spec: OverlayRenderSpec(
                        nodes: options.overlayNodes,
                        canvasWidth: targetW,
                        canvasHeight: targetH,
                        logicalOrigin: logicalClip.origin,
                        logicalSize: logicalClip.size
                    )
                )
            }
            finalImage = ctx.makeImage() ?? workingImage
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
        CGImageDestinationAddImage(dest, finalImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw AXBridgeError.screenshotFailed("Failed to finalize image encoding")
        }

        return EncodedScreenshotPayload(
            base64Data: (outData as Data).base64EncodedString(),
            mimeType: mimeType,
            pixelWidth: finalImage.width,
            pixelHeight: finalImage.height,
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

    private nonisolated static func copyAttributeStatic(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    private func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        Self.copyAttributeStatic(element, attribute)
    }

    private nonisolated static func copyElementAttributeStatic(
        _ element: AXUIElement,
        _ attribute: String
    ) -> AXUIElement? {
        guard let raw = copyAttributeStatic(element, attribute),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeDowncast(raw, to: AXUIElement.self)
    }

    private func copyElementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        Self.copyElementAttributeStatic(element, attribute)
    }

    private func copyActions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success,
              let list = names as? [String] else {
            return []
        }
        return list
    }

    private nonisolated static func decodeFrameStatic(posVal: AnyObject?, sizeVal: AnyObject?) -> UITreeRect? {
        guard let posVal,
              let sizeVal,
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

    private func decodeFrame(posVal: AnyObject?, sizeVal: AnyObject?) -> UITreeRect? {
        Self.decodeFrameStatic(posVal: posVal, sizeVal: sizeVal)
    }

    private nonisolated static func readFrameStatic(_ element: AXUIElement) -> UITreeRect? {
        decodeFrameStatic(
            posVal: copyAttributeStatic(element, kAXPositionAttribute),
            sizeVal: copyAttributeStatic(element, kAXSizeAttribute)
        )
    }

    private func readFrame(_ element: AXUIElement) -> UITreeRect? {
        Self.readFrameStatic(element)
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

    private static func drawOverlay(
        in ctx: CGContext,
        spec: OverlayRenderSpec
    ) {
        let scaleX = Double(spec.canvasWidth) / max(1.0, Double(spec.logicalSize.width))
        let scaleY = Double(spec.canvasHeight) / max(1.0, Double(spec.logicalSize.height))
        ctx.saveGState()
        ctx.setLineWidth(2.0)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): overlayFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): overlayWhiteCGColor
        ]

        for node in spec.nodes.prefix(40) where !node.frame.isEmpty {
            let localX = node.frame.x - Double(spec.logicalOrigin.x)
            let localY = node.frame.y - Double(spec.logicalOrigin.y)
            let flippedY = Double(spec.canvasHeight) - (localY + node.frame.height) * scaleY
            let rect = CGRect(
                x: localX * scaleX,
                y: flippedY,
                width: node.frame.width * scaleX,
                height: node.frame.height * scaleY
            )
            guard rect.maxX >= 0,
                  rect.minX <= Double(spec.canvasWidth),
                  rect.maxY >= 0,
                  rect.minY <= Double(spec.canvasHeight) else {
                continue
            }
            ctx.setStrokeColor(red: 0.95, green: 0.25, blue: 0.2, alpha: 0.9)
            ctx.stroke(rect)

            let badgeRect = CGRect(x: rect.minX, y: max(2, rect.maxY - 18), width: 42, height: 18)
            ctx.setFillColor(red: 0.95, green: 0.25, blue: 0.2, alpha: 0.9)
            ctx.fill(badgeRect)

            if let attrStr = CFAttributedStringCreate(nil, node.ref as CFString, attrs as CFDictionary) {
                let line = CTLineCreateWithAttributedString(attrStr)
                ctx.textPosition = CGPoint(x: badgeRect.minX + 4, y: badgeRect.minY + 4)
                CTLineDraw(line, ctx)
            }
        }
        ctx.restoreGState()
    }

    private static func drawNormalizedGrid(
        in ctx: CGContext,
        spec: GridRenderSpec
    ) {
        let clipW = max(1.0, Double(spec.logicalClip.width))
        let clipH = max(1.0, Double(spec.logicalClip.height))
        let scaleX = Double(spec.canvasWidth) / clipW
        let scaleY = Double(spec.canvasHeight) / clipH

        ctx.saveGState()
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.setStrokeColor(red: 0.2, green: 0.75, blue: 1.0, alpha: 0.45)

        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): gridFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): gridTextCGColor
        ]

        for step in 1...9 {
            let frac = Double(step) / 10.0
            let fullLogX = frac * Double(spec.fullLogicalSize.width)
            let fullLogY = frac * Double(spec.fullLogicalSize.height)
            let px = CGFloat((fullLogX - Double(spec.logicalClip.minX)) * scaleX)
            let py = CGFloat(Double(spec.canvasHeight) - (fullLogY - Double(spec.logicalClip.minY)) * scaleY)

            if px >= 0 && px <= CGFloat(spec.canvasWidth) {
                ctx.move(to: CGPoint(x: px, y: 0))
                ctx.addLine(to: CGPoint(x: px, y: CGFloat(spec.canvasHeight)))
                ctx.strokePath()
            }
            if py >= 0 && py <= CGFloat(spec.canvasHeight) {
                ctx.move(to: CGPoint(x: 0, y: py))
                ctx.addLine(to: CGPoint(x: CGFloat(spec.canvasWidth), y: py))
                ctx.strokePath()
            }

            let label = String(format: "%.1f", frac)
            if let attr = CFAttributedStringCreate(nil, label as CFString, attrs as CFDictionary) {
                let line = CTLineCreateWithAttributedString(attr)
                if px >= 0 && px <= CGFloat(spec.canvasWidth) {
                    ctx.textPosition = CGPoint(x: px + 2, y: CGFloat(spec.canvasHeight) - 14)
                    CTLineDraw(line, ctx)
                }
                if py >= 0 && py <= CGFloat(spec.canvasHeight) {
                    ctx.textPosition = CGPoint(x: 4, y: py + 2)
                    CTLineDraw(line, ctx)
                }
            }
        }
        ctx.restoreGState()
    }

    static func normalizedKeyName(_ rawKey: String) -> String {
        rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func normalizedModifiers(_ modifiers: [String]) -> Set<String> {
        var result: Set<String> = []
        for mod in modifiers {
            switch mod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "meta", "super":
                result.insert("cmd")
            case "shift":
                result.insert("shift")
            case "opt", "option", "alt":
                result.insert("opt")
            case "ctrl", "control":
                result.insert("ctrl")
            default:
                let cleaned = mod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !cleaned.isEmpty {
                    result.insert(cleaned)
                }
            }
        }
        return result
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
        for mod in Self.normalizedModifiers(modifiers) {
            switch mod {
            case "cmd":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt":
                flags.insert(.maskAlternate)
            case "ctrl":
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
        keyCodeTable[normalizedKeyName(rawKey)]
    }
}
