//
//  PTCoordinateMath.swift
//  PlayTools
//

import CoreGraphics
import Darwin
import Foundation
import Synchronization

#if targetEnvironment(macCatalyst)
@_silgen_name("pt_enter_internal_scope")
private func pt_coord_enter_internal_scope()

@_silgen_name("pt_leave_internal_scope")
private func pt_coord_leave_internal_scope()
#endif

private typealias SharedStrictDeviceDisplaySpec = StrictDeviceDisplaySpec

public enum PTCoordinateMath {
    public static func cursorPosition(
        mousePoint: CGPoint,
        windowFrame: CGRect,
        viewRect: CGRect,
        resizable: Bool,
        fullscreen: Bool,
        edgeMargin: CGFloat = 10
    ) -> CGPoint? {
        guard mousePoint.x.isFinite,
              mousePoint.y.isFinite,
              windowFrame.origin.x.isFinite,
              windowFrame.origin.y.isFinite,
              windowFrame.size.width.isFinite,
              windowFrame.size.height.isFinite,
              viewRect.origin.x.isFinite,
              viewRect.origin.y.isFinite,
              viewRect.size.width.isFinite,
              viewRect.size.height.isFinite,
              edgeMargin.isFinite,
              windowFrame.size.width >= 1,
              windowFrame.size.height >= 1,
              viewRect.size.width > 0,
              viewRect.size.height > 0 else {
            return nil
        }

        var point = mousePoint
        if resizable && !fullscreen {
            if point.x < edgeMargin || point.x > windowFrame.width - edgeMargin ||
                point.y < edgeMargin || point.y > windowFrame.height - edgeMargin {
                return nil
            }
        }

        let widthRate = viewRect.width / windowFrame.width
        let heightRate = viewRect.height / windowFrame.height
        let rate = max(widthRate, heightRate)
        guard rate.isFinite, rate > 0 else {
            return nil
        }

        if fullscreen {
            point.y -= (windowFrame.height - viewRect.height / rate) / 2
        }
        point.y *= rate
        point.y = viewRect.height - point.y
        if !point.y.isFinite || point.y < 0 || point.y > viewRect.height {
            return nil
        }
        point.x -= (windowFrame.width - viewRect.width / rate) / 2
        point.x *= rate
        guard point.x.isFinite,
              point.y.isFinite,
              point.x >= 0,
              point.x <= viewRect.width else {
            return nil
        }
        return point
    }

    public static func aspectRatio(width: CGFloat, height: CGFloat) -> CGFloat {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return 0 }
        let ratio = width > height ? (width / height) : (height / width)
        return ratio.isFinite ? ratio : 0
    }

    public static func screenPercent(for size: CGSize) -> CGFloat {
        guard size.width.isFinite, size.height.isFinite else { return 0 }
        let pct = max(0, max(size.width, size.height)) / 100.0
        return pct.isFinite ? pct : 0
    }

    public static func relativeX(_ x: CGFloat, screenWidth: CGFloat) -> CGFloat {
        guard x.isFinite, screenWidth.isFinite, screenWidth > 0 else { return 0 }
        let value = x / screenWidth
        return value.isFinite ? value : 0
    }

    public static func relativeY(_ y: CGFloat, screenHeight: CGFloat) -> CGFloat {
        guard y.isFinite, screenHeight.isFinite, screenHeight > 0 else { return 0 }
        let value = y / screenHeight
        return value.isFinite ? value : 0
    }

    public static func relativeSize(_ size: CGFloat, screenSize: CGSize) -> CGFloat {
        guard size.isFinite else { return 0 }
        let pct = screenPercent(for: screenSize)
        guard pct > 0 else { return 0 }
        let value = size / pct
        return value.isFinite ? value : 0
    }

    public static func absoluteX(_ relativeX: CGFloat, screenWidth: CGFloat) -> CGFloat {
        guard relativeX.isFinite, screenWidth.isFinite else { return 0 }
        let value = relativeX * screenWidth
        return value.isFinite ? value : 0
    }

    public static func absoluteY(_ relativeY: CGFloat, screenHeight: CGFloat) -> CGFloat {
        guard relativeY.isFinite, screenHeight.isFinite else { return 0 }
        let value = relativeY * screenHeight
        return value.isFinite ? value : 0
    }

    public static func absoluteSize(_ relativeSize: CGFloat, screenSize: CGSize) -> CGFloat {
        guard relativeSize.isFinite else { return 0 }
        let value = relativeSize * screenPercent(for: screenSize)
        return value.isFinite ? value : 0
    }

    public static func isPointOutOfBounds(_ point: CGPoint, boundsSize: CGSize) -> Bool {
        guard point.x.isFinite,
              point.y.isFinite,
              boundsSize.width.isFinite,
              boundsSize.height.isFinite,
              boundsSize.width >= 0,
              boundsSize.height >= 0 else {
            return true
        }
        return point.x < 0 || point.y < 0 || point.x > boundsSize.width || point.y > boundsSize.height
    }

    public static func velocityScaler(
        predicted: CGPoint,
        current: CGPoint,
        boundsSize: CGSize
    ) -> CGFloat {
        guard predicted.x.isFinite,
              predicted.y.isFinite,
              current.x.isFinite,
              current.y.isFinite,
              boundsSize.width.isFinite,
              boundsSize.height.isFinite,
              boundsSize.width > 0,
              boundsSize.height > 0,
              !isPointOutOfBounds(current, boundsSize: boundsSize) else {
            return 0
        }
        var scaler: CGFloat = 1.0
        let dx = predicted.x - current.x
        if dx != 0 {
            if predicted.x < 0 {
                scaler = min(scaler, (0 - current.x) / dx)
            } else if predicted.x > boundsSize.width {
                scaler = min(scaler, (boundsSize.width - current.x) / dx)
            }
        }
        let dy = predicted.y - current.y
        if dy != 0 {
            if predicted.y < 0 {
                scaler = min(scaler, (0 - current.y) / dy)
            } else if predicted.y > boundsSize.height {
                scaler = min(scaler, (boundsSize.height - current.y) / dy)
            }
        }
        return scaler.isFinite ? max(0, scaler) : 0
    }

    public static func applySwipeDelta(
        _ location: CGPoint,
        deltaX: CGFloat,
        deltaY: CGFloat
    ) -> CGPoint {
        guard location.x.isFinite, location.y.isFinite else {
            return .zero
        }
        guard deltaX.isFinite, deltaY.isFinite else {
            return location
        }
        let nextX = location.x + deltaX
        let nextY = location.y - deltaY
        guard nextX.isFinite, nextY.isFinite else {
            return location
        }
        return CGPoint(x: nextX, y: nextY)
    }

    public static func scaledCameraDelta(
        deltaX: CGFloat,
        deltaY: CGFloat,
        sensitivity: Float
    ) -> CGVector {
        guard deltaX.isFinite, deltaY.isFinite, sensitivity.isFinite else {
            return .zero
        }
        let sensy = CGFloat(sensitivity * 0.6)
        let dx = deltaX * sensy
        let dy = -deltaY * sensy
        guard sensy.isFinite, dx.isFinite, dy.isFinite else {
            return .zero
        }
        return CGVector(dx: dx, dy: dy)
    }

    public static func clampPoint(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        guard point.x.isFinite,
              point.y.isFinite,
              !bounds.isNull,
              !bounds.isInfinite,
              bounds.origin.x.isFinite,
              bounds.origin.y.isFinite,
              bounds.size.width.isFinite,
              bounds.size.height.isFinite,
              bounds.size.width >= 0,
              bounds.size.height >= 0 else {
            return .zero
        }
        return CGPoint(
            x: min(max(point.x, bounds.minX), bounds.maxX),
            y: min(max(point.y, bounds.minY), bounds.maxY)
        )
    }

    public static func isWithinDeadZone(
        from previous: CGPoint,
        to current: CGPoint,
        deadZone: CGFloat
    ) -> Bool {
        guard previous.x.isFinite,
              previous.y.isFinite,
              current.x.isFinite,
              current.y.isFinite,
              deadZone.isFinite,
              deadZone >= 0 else {
            return false
        }
        return hypot(current.x - previous.x, current.y - previous.y) <= deadZone
    }
}

public struct PTMouseMoveCoalescer {
    public let minIntervalNanoseconds: UInt64
    public let deadZone: CGFloat
    private var lastFlushNanoseconds: UInt64
    public private(set) var accumulatedDelta: CGVector = .zero

    public init(
        maxPollingRate: Int,
        deadZone: CGFloat = 0,
        initialTimestampNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        let clampedRate = max(1, maxPollingRate)
        self.minIntervalNanoseconds = UInt64(1_000_000_000 / clampedRate)
        self.deadZone = (deadZone.isFinite && deadZone >= 0) ? deadZone : 0
        self.lastFlushNanoseconds = initialTimestampNanoseconds
    }

    public mutating func ingest(
        deltaX: CGFloat,
        deltaY: CGFloat,
        timestampNanoseconds: UInt64
    ) -> CGVector? {
        guard deltaX.isFinite, deltaY.isFinite else {
            return nil
        }
        accumulatedDelta.dx += deltaX
        accumulatedDelta.dy += deltaY

        let nextAllowed = lastFlushNanoseconds &+ minIntervalNanoseconds
        guard timestampNanoseconds >= nextAllowed else {
            return nil
        }

        let magnitude = hypot(accumulatedDelta.dx, accumulatedDelta.dy)
        guard magnitude.isFinite else {
            accumulatedDelta = .zero
            return nil
        }
        if deadZone > 0 && magnitude <= deadZone {
            return nil
        }

        lastFlushNanoseconds = timestampNanoseconds
        let output = accumulatedDelta
        accumulatedDelta = .zero
        return output
    }

    public mutating func reset(timestampNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        accumulatedDelta = .zero
        lastFlushNanoseconds = timestampNanoseconds
    }
}

public enum PTWindowGeometryMath {
    public static func clampedContentSize(
        requested: CGSize,
        visibleScreenFrame: CGRect,
        aspectRatio: CGSize? = nil,
        titleBarHeight: CGFloat = 0
    ) -> CGSize {
        guard requested.width.isFinite,
              requested.height.isFinite,
              requested.width > 0,
              requested.height > 0 else {
            return .zero
        }

        let safeTitleHeight = (titleBarHeight.isFinite && titleBarHeight > 0) ? titleBarHeight : 0
        let hasValidWidth = visibleScreenFrame.width.isFinite && visibleScreenFrame.width > 0
        let hasValidHeight = visibleScreenFrame.height.isFinite && visibleScreenFrame.height > 0
        let rawMaxW = hasValidWidth ? visibleScreenFrame.width : requested.width
        let rawMaxH = hasValidHeight ? max(1.0, visibleScreenFrame.height - safeTitleHeight) : requested.height
        let maxW = (hasValidWidth && rawMaxW >= 1.0) ? floor(rawMaxW) : rawMaxW
        let maxH = (hasValidHeight && rawMaxH >= 1.0) ? floor(rawMaxH) : rawMaxH

        let targetW = requested.width
        var targetH = requested.height
        if let ratio = aspectRatio,
           ratio.width.isFinite,
           ratio.height.isFinite,
           ratio.width > 0,
           ratio.height > 0 {
            targetH = targetW * (ratio.height / ratio.width)
        }

        let scale = min(1.0, min(maxW / max(1.0, targetW), maxH / max(1.0, targetH)))
        var finalW = max(1.0, (targetW * scale).rounded())
        var finalH = max(1.0, (targetH * scale).rounded())
        if (hasValidWidth && finalW > maxW) || (hasValidHeight && finalH > maxH) {
            finalW = max(1.0, floor(targetW * scale))
            finalH = max(1.0, floor(targetH * scale))
        }
        guard finalW.isFinite, finalH.isFinite else {
            return .zero
        }
        return CGSize(width: finalW, height: finalH)
    }

    public struct StrictDeviceDisplaySpec: Equatable, Sendable {
        public let model: String
        public let nativePixelWidth: Int
        public let nativePixelHeight: Int
        public let nativeScale: Double
        public let isIPad: Bool

        public var portraitLogicalSize: CGSize {
            let shortPx = Double(min(nativePixelWidth, nativePixelHeight))
            let longPx = Double(max(nativePixelWidth, nativePixelHeight))
            return CGSize(
                width: (shortPx / nativeScale).rounded(),
                height: (longPx / nativeScale).rounded()
            )
        }

        public func logicalSize(orientation: String) -> CGSize {
            orientedSize(baseSize: portraitLogicalSize, portrait: isPortrait(orientation))
        }

        private func isPortrait(_ orientation: String) -> Bool {
            orientation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "portrait"
        }

        private func orientedSize(baseSize: CGSize, portrait: Bool) -> CGSize {
            PTWindowGeometryMath.orientedSize(baseSize: baseSize, portrait: portrait)
        }

        private init(shared: SharedStrictDeviceDisplaySpec) {
            self.model = shared.model
            self.nativePixelWidth = shared.portraitPixelWidth
            self.nativePixelHeight = shared.portraitPixelHeight
            self.nativeScale = shared.nativeScale
            self.isIPad = shared.isIPad
        }

        private static let cachedHostIOSMajor: Int = {
            #if targetEnvironment(macCatalyst)
            pt_coord_enter_internal_scope()
            defer { pt_coord_leave_internal_scope() }
            #endif
            if let plist = NSDictionary(contentsOfFile: "/System/Library/CoreServices/SystemVersion.plist"),
               let rawSupport = plist["iOSSupportVersion"] as? String {
                let trimmed = rawSupport.trimmingCharacters(in: .whitespacesAndNewlines)
                if let majorToken = trimmed.split(separator: ".").first,
                   let major = Int(majorToken),
                   major >= 13 {
                    return major
                }
            }
            let osMajor = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
            if osMajor >= 26 {
                return osMajor
            }
            if osMajor >= 11 {
                return osMajor + 3
            }
            return 18
        }()

        public static func currentHostIOSMajor() -> Int {
            cachedHostIOSMajor
        }

        public static func supportedIOSMajorRange(for rawModel: String) -> ClosedRange<Int>? {
            ReportedIOSVersionMode.supportedIOSMajorRange(for: rawModel).map { $0.min...$0.max }
        }

        public static func normalizedReportedIOSVersion(_ raw: String?) -> String {
            ReportedIOSVersionMode(rawSetting: raw).rawValue
        }

        public static func effectiveIOSMajor(
            forNormalizedReportedIOSVersion normalized: String,
            hostIOSMajor: Int? = nil
        ) -> Int {
            switch normalized {
            case ReportedIOSVersionMode.compat13_7.rawValue:
                return 13
            case ReportedIOSVersionMode.compat18_3.rawValue:
                return 18
            default:
                return hostIOSMajor ?? currentHostIOSMajor()
            }
        }

        private static let gpuFamilyProfiles: [(
            model: String,
            isIPad: Bool,
            minIOSMajor: Int,
            maxIOSMajor: Int,
            maxAppleGPUFamily: Int32
        )] = [
            ("iPad6,7", true, 9, 16, 1003),
            ("iPad8,6", true, 12, 18, 1005),
            ("iPad13,8", true, 14, 99, 1007),
            ("iPad14,5", true, 16, 99, 1008),
            ("iPad16,6", true, 17, 99, 1009),
            ("iPad17,3", true, 26, 99, 1010),
            ("iPhone12,5", false, 13, 99, 1006),
            ("iPhone13,4", false, 14, 99, 1007),
            ("iPhone14,3", false, 15, 99, 1008),
            ("iPhone15,3", false, 16, 99, 1008),
            ("iPhone16,2", false, 17, 99, 1009),
            ("iPhone17,2", false, 18, 99, 1009),
            ("iPhone18,2", false, 26, 99, 1010)
        ]

        public static func effectiveModel(
            for rawModel: String,
            normalizedReportedIOSVersion: String,
            hostIOSMajor: Int? = nil,
            hostAppleGPUFamily: Int32? = nil
        ) -> String {
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = trimmed.isEmpty ? "iPad13,8" : trimmed
            let targetMajor = effectiveIOSMajor(
                forNormalizedReportedIOSVersion: normalizedReportedIOSVersion,
                hostIOSMajor: hostIOSMajor
            )
            let iosCoerced: String
            if targetMajor <= 0 {
                iosCoerced = base
            } else {
                iosCoerced = ReportedIOSVersionMode.effectiveDeviceModel(
                    base,
                    for: ReportedIOSVersionMode(rawSetting: normalizedReportedIOSVersion),
                    hostIOSMajor: targetMajor
                )
            }
            guard let hostFam = hostAppleGPUFamily,
                  hostFam > 0,
                  let cur = gpuFamilyProfiles.first(where: { $0.model == iosCoerced }),
                  cur.maxAppleGPUFamily > hostFam else {
                return iosCoerced
            }
            let matching = gpuFamilyProfiles.filter {
                $0.isIPad == cur.isIPad &&
                $0.maxAppleGPUFamily <= hostFam &&
                (targetMajor <= 0 || (targetMajor >= $0.minIOSMajor && targetMajor <= $0.maxIOSMajor))
            }
            let fallback = gpuFamilyProfiles.filter { $0.isIPad == cur.isIPad && $0.maxAppleGPUFamily <= hostFam }
            let chosen = (matching.isEmpty ? fallback : matching).max { lhs, rhs in
                if lhs.maxAppleGPUFamily != rhs.maxAppleGPUFamily {
                    return lhs.maxAppleGPUFamily < rhs.maxAppleGPUFamily
                }
                return lhs.minIOSMajor < rhs.minIOSMajor
            }
            return chosen?.model ?? iosCoerced
        }

        public static func resolve(forModel rawModel: String) -> StrictDeviceDisplaySpec {
            let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if let exact = SharedStrictDeviceDisplaySpec.knownProfiles[trimmed] {
                return StrictDeviceDisplaySpec(shared: exact)
            }
            if trimmed.hasPrefix("iPhone"),
               let fallbackPhone = SharedStrictDeviceDisplaySpec.knownProfiles["iPhone17,2"] {
                return StrictDeviceDisplaySpec(shared: fallbackPhone)
            }
            let fallbackPad = SharedStrictDeviceDisplaySpec.knownProfiles["iPad13,8"]
                ?? SharedStrictDeviceDisplaySpec.resolve(for: "iPad13,8")
            return StrictDeviceDisplaySpec(shared: fallbackPad)
        }
    }

    public struct StrictViewportWindowPlan: Equatable {
        public let logicalSceneSize: CGSize
        public let windowContentSize: CGSize
        public let lockedAspectRatio: CGSize
        public let allowsUserResize: Bool
    }

    public static func normalizedStrictOrientation(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed == "portrait" ? "portrait" : "landscape"
    }

    public static func normalizedStrictScaleMode(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed == "native1x" ? "native1x" : "fitScreen"
    }

    public static func strictViewportWindowPlan(
        logicalSceneSize: CGSize,
        scaleMode: String?,
        visibleScreenFrame: CGRect,
        titleBarHeight: CGFloat
    ) -> StrictViewportWindowPlan {
        let normalizedScale = normalizedStrictScaleMode(scaleMode)
        let clamped = clampedContentSize(
            requested: logicalSceneSize,
            visibleScreenFrame: visibleScreenFrame,
            titleBarHeight: titleBarHeight
        )
        let allowsResize = (normalizedScale == "fitScreen")
        return StrictViewportWindowPlan(
            logicalSceneSize: logicalSceneSize,
            windowContentSize: clamped,
            lockedAspectRatio: logicalSceneSize,
            allowsUserResize: allowsResize
        )
    }

    public static func orientedSize(baseSize: CGSize, portrait: Bool) -> CGSize {
        guard baseSize.width.isFinite,
              baseSize.height.isFinite,
              baseSize.width > 0,
              baseSize.height > 0 else {
            return .zero
        }
        let shortSide = min(baseSize.width, baseSize.height)
        let longSide = max(baseSize.width, baseSize.height)
        return portrait
            ? CGSize(width: shortSide, height: longSide)
            : CGSize(width: longSide, height: shortSide)
    }

    public static func centeredFrame(
        forContentSize contentSize: CGSize,
        currentFrame: CGRect,
        visibleScreenFrame: CGRect,
        titleBarHeight: CGFloat = 0
    ) -> CGRect {
        guard contentSize.width.isFinite,
              contentSize.height.isFinite,
              contentSize.width > 0,
              contentSize.height > 0 else {
            return currentFrame
        }
        let safeTitleHeight = (titleBarHeight.isFinite && titleBarHeight >= 0) ? titleBarHeight : 0
        let totalWidth = contentSize.width
        let totalHeight = contentSize.height + safeTitleHeight

        let centerX = currentFrame.width > 0 ? currentFrame.midX : visibleScreenFrame.midX
        let centerY = currentFrame.height > 0 ? currentFrame.midY : visibleScreenFrame.midY

        var originX = (centerX - totalWidth / 2.0).rounded()
        var originY = (centerY - totalHeight / 2.0).rounded()

        if visibleScreenFrame.width >= totalWidth && visibleScreenFrame.height >= totalHeight {
            originX = min(max(originX, visibleScreenFrame.minX), visibleScreenFrame.maxX - totalWidth)
            originY = min(max(originY, visibleScreenFrame.minY), visibleScreenFrame.maxY - totalHeight)
        }

        return CGRect(x: originX, y: originY, width: totalWidth, height: totalHeight)
    }

    public static func isAuxiliaryHostWindow(
        className: String,
        delegateClassName: String?,
        isPanel: Bool,
        isSheet: Bool = false,
        isChildWindow: Bool = false,
        isVisible: Bool = true,
        canBecomeMain: Bool = true,
        hasTitleOrFullScreenStyle: Bool,
        frameSize: CGSize
    ) -> Bool {
        if isPanel || isSheet || isChildWindow || (isVisible && !canBecomeMain) {
            return true
        }
        if className.hasPrefix("TUINS")
            || className.contains("ToolbarFullScreen")
            || className.contains("FullScreenTransition")
            || className.contains("PopoverWindow")
            || className.contains("StatusBarWindow")
            || className.contains("MenuWindow") {
            return true
        }
        if delegateClassName?.contains("UINSSceneWindowController") == true
            || className.contains("UINSWindow") {
            return false
        }
        if !hasTitleOrFullScreenStyle {
            guard frameSize.width.isFinite,
                  frameSize.height.isFinite,
                  frameSize.width >= 120,
                  frameSize.height >= 120 else {
                return true
            }
        }
        return false
    }

    public static func isAuxiliaryUIWindow(className: String) -> Bool {
        className.contains("TextEffectsWindow")
            || className.contains("RemoteKeyboardWindow")
            || className.contains("InputWindow")
    }

    /// Associated tag value stored on `PlaySettings.internalOverlayTagKeyAddress` for internal
    /// overlay windows that host interactive guest app content (e.g. `PTCustomInputWindow` for
    /// custom `inputView` / `inputAccessoryView` secure keyboards) and must participate in
    /// touch routing while staying hidden from primary/key window selection and guest enumeration.
    public static let interactiveInputHostOverlayTagValue: Int = 2

    public static func isExcludedFromTouchRouting(
        isChromeOverlayWindow: Bool,
        internalOverlayTagValue: Int?
    ) -> Bool {
        if isChromeOverlayWindow {
            return true
        }
        guard let tagValue = internalOverlayTagValue else {
            return false
        }
        return tagValue != interactiveInputHostOverlayTagValue
    }

    public static func isPointInTitleBar(
        pointInWindow: CGPoint,
        contentLayoutRect: CGRect
    ) -> Bool {
        guard pointInWindow.x.isFinite,
              pointInWindow.y.isFinite,
              contentLayoutRect.origin.x.isFinite,
              contentLayoutRect.origin.y.isFinite,
              contentLayoutRect.size.width.isFinite,
              contentLayoutRect.size.height.isFinite,
              contentLayoutRect.height > 0 else {
            return false
        }
        return pointInWindow.y > contentLayoutRect.maxY
    }

    public static func shouldTerminateOnWindowClose(
        isClosingWindowPrimary: Bool,
        otherVisiblePrimaryWindowCount: Int
    ) -> Bool {
        isClosingWindowPrimary && otherVisiblePrimaryWindowCount == 0
    }

    public static func shouldTerminateOnWindowClose(
        quitOnWindowCloseEnabled: Bool,
        isClosingWindowPrimary: Bool,
        otherVisiblePrimaryWindowCount: Int
    ) -> Bool {
        quitOnWindowCloseEnabled && shouldTerminateOnWindowClose(
            isClosingWindowPrimary: isClosingWindowPrimary,
            otherVisiblePrimaryWindowCount: otherVisiblePrimaryWindowCount
        )
    }

    public struct TouchWindowCandidate {
        public let isHidden: Bool
        public let alpha: CGFloat
        public let isUserInteractionEnabled: Bool
        public let boundsSize: CGSize
        public let windowLevel: CGFloat

        public init(
            isHidden: Bool,
            alpha: CGFloat,
            isUserInteractionEnabled: Bool,
            boundsSize: CGSize,
            windowLevel: CGFloat
        ) {
            self.isHidden = isHidden
            self.alpha = alpha
            self.isUserInteractionEnabled = isUserInteractionEnabled
            self.boundsSize = boundsSize
            self.windowLevel = windowLevel
        }
    }

    public static func orderedTouchCandidateIndices(
        _ windows: [TouchWindowCandidate]
    ) -> [Int] {
        windows.enumerated()
            .filter { _, win in
                !win.isHidden
                    && win.alpha.isFinite
                    && win.alpha > 0.01
                    && win.isUserInteractionEnabled
                    && win.boundsSize.width.isFinite
                    && win.boundsSize.height.isFinite
                    && win.boundsSize.width > 1
                    && win.boundsSize.height > 1
            }
            .sorted { lhs, rhs in
                if lhs.element.windowLevel != rhs.element.windowLevel {
                    return lhs.element.windowLevel > rhs.element.windowLevel
                }
                return lhs.offset > rhs.offset
            }
            .map(\.offset)
    }

    public static func pointInWindow(
        scenePoint: CGPoint,
        windowOrigin: CGPoint
    ) -> CGPoint {
        guard scenePoint.x.isFinite,
              scenePoint.y.isFinite,
              windowOrigin.x.isFinite,
              windowOrigin.y.isFinite else {
            return scenePoint
        }
        return CGPoint(
            x: scenePoint.x - windowOrigin.x,
            y: scenePoint.y - windowOrigin.y
        )
    }
}

public enum PTControlTransitionInvalidation: Equatable {
    case none
    case nonButtonActions
    case allActions
}

public enum PTControlModeTransitionPolicy {
    public static func usesDirectTouchMouse(modeRawValue: String) -> Bool {
        modeRawValue == "arbitraryClick" || modeRawValue == "textInput"
    }

    // swiftlint:disable:next function_parameter_count
    public static func invalidation(
        from previousModeRawValue: String,
        to nextModeRawValue: String,
        wasCursorHidden: Bool,
        nextCursorHidden: Bool,
        isInitial: Bool,
        keymappingEnabled: Bool
    ) -> PTControlTransitionInvalidation {
        guard !isInitial, keymappingEnabled else {
            return .none
        }
        if nextModeRawValue == "off" || nextModeRawValue == "editor" {
            if previousModeRawValue != nextModeRawValue || wasCursorHidden != nextCursorHidden {
                return .allActions
            }
            return .none
        }
        if wasCursorHidden != nextCursorHidden {
            return .nonButtonActions
        }
        let prevTouch = usesDirectTouchMouse(modeRawValue: previousModeRawValue)
        let nextTouch = usesDirectTouchMouse(modeRawValue: nextModeRawValue)
        if previousModeRawValue != nextModeRawValue && prevTouch != nextTouch {
            return .nonButtonActions
        }
        return .none
    }
}

public struct PTLongPressStateMachine {
    public static let defaultMinimumHoldMilliseconds: Int = 650

    public private(set) var isActive: Bool = false
    public private(set) var isPhysicalButtonDown: Bool = false
    public private(set) var minHoldCompleted: Bool = false
    public private(set) var generation: UInt64 = 0
    public private(set) var anchorPoint: CGPoint = .zero

    public init() {}

    public mutating func begin(at point: CGPoint) -> (cancelledPrevious: Bool, generation: UInt64) {
        let cancelledPrevious = isActive
        generation &+= 1
        isActive = true
        isPhysicalButtonDown = true
        minHoldCompleted = false
        anchorPoint = point
        return (cancelledPrevious, generation)
    }

    public mutating func allowMove(to point: CGPoint) -> Bool {
        guard isActive, isPhysicalButtonDown, minHoldCompleted else {
            return false
        }
        anchorPoint = point
        return true
    }

    public mutating func onMinimumHoldElapsed(generation: UInt64) -> Bool {
        guard isActive, self.generation == generation else {
            return false
        }
        minHoldCompleted = true
        guard !isPhysicalButtonDown else {
            return false
        }
        isActive = false
        return true
    }

    public mutating func onPhysicalRelease() -> Bool {
        guard isActive else {
            isPhysicalButtonDown = false
            return false
        }
        isPhysicalButtonDown = false
        guard minHoldCompleted else {
            return false
        }
        isActive = false
        return true
    }

    public mutating func finishEarly() -> Bool {
        let wasActive = isActive
        isActive = false
        isPhysicalButtonDown = false
        minHoldCompleted = false
        generation &+= 1
        return wasActive
    }

    public mutating func invalidate() -> Bool {
        finishEarly()
    }
}

private final class PTDispatchWorkItemBox: @unchecked Sendable {
    let item: DispatchWorkItem

    init(_ item: DispatchWorkItem) {
        self.item = item
    }
}

/// Off-main-thread termination watchdog that guarantees Catalyst apps with lingering
/// UIKit background tasks do not remain stalled in `TerminatingWaitingForBackgroundTasks`.
public final class PTTerminationWatchdogController: @unchecked Sendable {
    public static let defaultTimeoutSeconds: TimeInterval = 2.0

    private struct State: Sendable {
        var generation: UInt64 = 0
        var pendingWorkItem: PTDispatchWorkItemBox?
    }

    private let state = Mutex(State())
    private let queue: DispatchQueue
    private let onTimeout: @Sendable () -> Void

    public init(
        queue: DispatchQueue = DispatchQueue.global(qos: .userInitiated),
        onTimeout: @escaping @Sendable () -> Void
    ) {
        self.queue = queue
        self.onTimeout = onTimeout
    }

    public var isArmed: Bool {
        state.withLock { $0.pendingWorkItem != nil }
    }

    @discardableResult
    public func arm(timeoutSeconds: TimeInterval = defaultTimeoutSeconds) -> UInt64 {
        let clampedDelay = (timeoutSeconds.isFinite && timeoutSeconds > 0) ? timeoutSeconds : 0.01
        let (token, previous) = state.withLock { current -> (UInt64, PTDispatchWorkItemBox?) in
            let prev = current.pendingWorkItem
            current.generation &+= 1
            current.pendingWorkItem = nil
            return (current.generation, prev)
        }
        previous?.item.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let shouldTrigger = self.state.withLock { current -> Bool in
                guard current.generation == token else { return false }
                current.pendingWorkItem = nil
                return true
            }
            if shouldTrigger {
                self.onTimeout()
            }
        }
        let boxed = PTDispatchWorkItemBox(workItem)
        let shouldSchedule = state.withLock { current -> Bool in
            guard current.generation == token else { return false }
            current.pendingWorkItem = boxed
            return true
        }
        if shouldSchedule {
            queue.asyncAfter(deadline: .now() + clampedDelay, execute: workItem)
        }
        return token
    }

    public func cancel(token: UInt64? = nil) {
        let pending = state.withLock { current -> PTDispatchWorkItemBox? in
            if let token, current.generation != token {
                return nil
            }
            let prev = current.pendingWorkItem
            current.pendingWorkItem = nil
            current.generation &+= 1
            return prev
        }
        pending?.item.cancel()
    }
}

/// Tracks pressed keycodes and modifier bitmasks across Command-modified NSEvent streams
/// so keyUp transitions are never swallowed and flagsChanged deltas never go stale (#12).
public struct PTKeyboardMonitorState: Sendable {
    public struct ModifierMask: OptionSet, Hashable, Sendable {
        public let rawValue: UInt

        public init(rawValue: UInt) {
            self.rawValue = rawValue
        }

        public static let capsLock = ModifierMask(rawValue: 1 << 16)
        public static let shift    = ModifierMask(rawValue: 1 << 17)
        public static let control  = ModifierMask(rawValue: 1 << 18)
        public static let option   = ModifierMask(rawValue: 1 << 19)
        public static let command  = ModifierMask(rawValue: 1 << 20)

        public static let relevant: ModifierMask = [.capsLock, .shift, .control, .option, .command]
    }

    public enum FlagsChangedAction: Equatable, Sendable {
        case passThrough(releaseKeyCode: UInt16?, controlPressed: Bool)
        case swapMode
        case dispatchKey(keyCode: UInt16, pressed: Bool, controlPressed: Bool)
    }

    public private(set) var cmdPressed: Bool = false
    public private(set) var activeModifiers: ModifierMask = []
    public private(set) var pressedKeyCodes: Set<UInt16> = []

    public init() {}

    public static func modifierMask(forKeyCode keyCode: UInt16) -> ModifierMask? {
        switch keyCode {
        case 54, 55: return .command
        case 56, 60: return .shift
        case 58, 61: return .option
        case 59, 62: return .control
        case 57:     return .capsLock
        default:     return nil
        }
    }

    public mutating func prepareKeyDown(
        modifiersRawValue: UInt
    ) -> (shouldDispatch: Bool, cmdPressed: Bool, controlPressed: Bool) {
        let current = ModifierMask(rawValue: modifiersRawValue).intersection(.relevant)
        cmdPressed = current.contains(.command)
        return (!cmdPressed, cmdPressed, current.contains(.control))
    }

    public mutating func recordKeyDownConsumed(_ keyCode: UInt16) {
        pressedKeyCodes.insert(keyCode)
    }

    public mutating func handleKeyDown(
        keyCode: UInt16,
        modifiersRawValue: UInt,
        isRepeat: Bool,
        keyboard: (UInt16, Bool, Bool, Bool) -> Bool
    ) -> Bool {
        let step = prepareKeyDown(modifiersRawValue: modifiersRawValue)
        guard step.shouldDispatch else {
            return false
        }
        let consumed = keyboard(keyCode, true, isRepeat, step.controlPressed)
        if consumed {
            recordKeyDownConsumed(keyCode)
        }
        return consumed
    }

    public mutating func prepareKeyUp(
        keyCode: UInt16,
        modifiersRawValue: UInt
    ) -> (shouldDispatch: Bool, swallowOnConsume: Bool, cmdPressed: Bool, controlPressed: Bool) {
        let current = ModifierMask(rawValue: modifiersRawValue).intersection(.relevant)
        cmdPressed = current.contains(.command)
        let wasPressed = pressedKeyCodes.remove(keyCode) != nil
        if cmdPressed {
            return (wasPressed, false, true, current.contains(.control))
        }
        return (true, true, false, current.contains(.control))
    }

    public mutating func handleKeyUp(
        keyCode: UInt16,
        modifiersRawValue: UInt,
        keyboard: (UInt16, Bool, Bool, Bool) -> Bool
    ) -> Bool {
        let step = prepareKeyUp(keyCode: keyCode, modifiersRawValue: modifiersRawValue)
        guard step.shouldDispatch else {
            return false
        }
        let consumed = keyboard(keyCode, false, false, step.controlPressed)
        return step.swallowOnConsume ? consumed : false
    }

    public mutating func handleFlagsChanged(
        keyCode: UInt16,
        modifiersRawValue: UInt
    ) -> FlagsChangedAction {
        let current = ModifierMask(rawValue: modifiersRawValue).intersection(.relevant)
        let prev = activeModifiers
        activeModifiers = current
        cmdPressed = current.contains(.command)

        let toggledFlag = Self.modifierMask(forKeyCode: keyCode)
        let pressed: Bool
        if let toggledFlag {
            pressed = current.contains(toggledFlag)
        } else {
            let changed = prev.symmetricDifference(current)
            pressed = !current.isDisjoint(with: changed)
        }

        if toggledFlag == .command || current.contains(.command) {
            let releaseKey: UInt16?
            if toggledFlag != .command && !pressed && pressedKeyCodes.remove(keyCode) != nil {
                releaseKey = keyCode
            } else {
                releaseKey = nil
            }
            return .passThrough(releaseKeyCode: releaseKey, controlPressed: current.contains(.control))
        }

        if toggledFlag == .option && pressed {
            return .swapMode
        }

        return .dispatchKey(
            keyCode: keyCode,
            pressed: pressed,
            controlPressed: current.contains(.control)
        )
    }

    public mutating func recordFlagsDispatch(keyCode: UInt16, pressed: Bool, consumed: Bool) {
        if pressed && consumed {
            pressedKeyCodes.insert(keyCode)
        } else if !pressed {
            pressedKeyCodes.remove(keyCode)
        }
    }
}

/// Evaluates whether an active input action should be invalidated on control-mode transitions (#13).
public enum PTActionInvalidationPolicy {
    public static func shouldInvalidateOnModeSwitch(
        isButtonAction: Bool,
        isDraggableButtonAction: Bool,
        isJoystickAction: Bool
    ) -> Bool {
        if isJoystickAction {
            return false
        }
        if isButtonAction && !isDraggableButtonAction {
            return false
        }
        return true
    }
}

/// Pure-math linear camera swipe state machine for Lumine 2 synthetic 30 Hz input (MO-ADR-0005).
/// Eliminates Swing/SwipeAction first-slice `.began`-only displacement drop, minTotalCounter=16
/// clamping, 20 ms edge cooldown, and 400 ms lift-off hover linger.
public struct PTLinearAgentCameraSwipeState: Sendable {
    public enum Phase: Equatable, Sendable {
        case began
        case moved
        case ended
    }

    public struct TouchStep: Equatable, Sendable {
        public let phase: Phase
        public let point: CGPoint

        public init(phase: Phase, point: CGPoint) {
            self.phase = phase
            self.point = point
        }
    }

    public private(set) var isActive: Bool = false
    public private(set) var location: CGPoint = .zero

    public init() {}

    public mutating func step(
        anchor: CGPoint,
        boundsSize: CGSize,
        deltaX: CGFloat,
        deltaY: CGFloat,
        scale: CGFloat = 1.0
    ) -> [TouchStep] {
        guard deltaX.isFinite, deltaY.isFinite, scale.isFinite else { return [] }
        let effectiveScale = scale > 0 ? scale : 1.0
        let scaledDX = deltaX * effectiveScale
        let scaledDY = deltaY * effectiveScale
        guard scaledDX != 0 || scaledDY != 0 else { return [] }
        // Match PTCoordinateMath.scaledCameraDelta: applySwipeDelta subtracts deltaY,
        // so positive screen-down Lumine deltaY must be negated to move touch +Y downward.
        let swipeDY = -scaledDY

        var events: [TouchStep] = []
        if !isActive {
            location = anchor
            isActive = true
            events.append(TouchStep(phase: .began, point: anchor))
            let next = PTCoordinateMath.applySwipeDelta(anchor, deltaX: scaledDX, deltaY: swipeDY)
            location = clampedPoint(next, boundsSize: boundsSize)
            events.append(TouchStep(phase: .moved, point: location))
            return events
        }

        let candidate = PTCoordinateMath.applySwipeDelta(location, deltaX: scaledDX, deltaY: swipeDY)
        if PTCoordinateMath.isPointOutOfBounds(candidate, boundsSize: boundsSize) {
            // Instant zero-cooldown edge re-anchor.
            events.append(TouchStep(phase: .ended, point: location))
            events.append(TouchStep(phase: .began, point: anchor))
            let fresh = PTCoordinateMath.applySwipeDelta(anchor, deltaX: scaledDX, deltaY: swipeDY)
            location = clampedPoint(fresh, boundsSize: boundsSize)
            events.append(TouchStep(phase: .moved, point: location))
            return events
        }

        location = candidate
        events.append(TouchStep(phase: .moved, point: location))
        return events
    }

    public mutating func endSwipe() -> CGPoint? {
        guard isActive else { return nil }
        isActive = false
        return location
    }

    private func clampedPoint(_ pt: CGPoint, boundsSize: CGSize) -> CGPoint {
        guard boundsSize.width > 0, boundsSize.height > 0 else { return pt }
        return CGPoint(
            x: min(max(pt.x, 1), boundsSize.width - 1),
            y: min(max(pt.y, 1), boundsSize.height - 1)
        )
    }
}

/// Pure-math analog stick and trigger shaping utilities for Controller-to-Touch mapping.
public enum PTControllerStickShaper {
    /// Curves: 0 = linear, 1 = exponential (square magnitude), 2 = S-curve (Hermite smoothstep).
    public static func shapeAxisPair(
        x: CGFloat,
        y: CGFloat,
        deadzone: CGFloat,
        curveRawValue: Int
    ) -> CGVector {
        guard x.isFinite, y.isFinite else { return .zero }
        let clampedDeadzone = deadzone.isFinite ? min(max(deadzone, 0), 0.95) : 0
        let rawMag = hypot(x, y)
        guard rawMag > clampedDeadzone, rawMag > 0 else { return .zero }

        let clampedMag = min(rawMag, 1.0)
        let denom = max(1.0 - clampedDeadzone, 1e-6)
        let normMag = min(max((clampedMag - clampedDeadzone) / denom, 0), 1.0)

        let curvedMag: CGFloat
        switch curveRawValue {
        case 1:
            curvedMag = normMag * normMag
        case 2:
            curvedMag = normMag * normMag * (3.0 - 2.0 * normMag)
        default:
            curvedMag = normMag
        }

        let scale = curvedMag / rawMag
        return CGVector(dx: x * scale, dy: y * scale)
    }

    /// Computes frame-rate-independent camera delta from shaped right-stick vector.
    /// Normalized to a 60 Hz baseline (`dt * 60.0`) with a `0.1 s` dt spike clamp.
    public static func cameraDelta(
        shapedVector: CGVector,
        deltaTimeSeconds: CFTimeInterval,
        sensitivityX: CGFloat,
        sensitivityY: CGFloat,
        invertY: Bool
    ) -> CGVector {
        guard shapedVector.dx != 0 || shapedVector.dy != 0 else { return .zero }
        let clampedDT = deltaTimeSeconds.isFinite ? min(max(deltaTimeSeconds, 0), 0.1) : (1.0 / 60.0)
        let frameScale = CGFloat(clampedDT * 60.0)
        let sx = sensitivityX.isFinite ? sensitivityX : 6.0
        let sy = sensitivityY.isFinite ? sensitivityY : 6.0
        let ySign: CGFloat = invertY ? -1.0 : 1.0
        return CGVector(
            dx: shapedVector.dx * sx * frameScale,
            dy: shapedVector.dy * sy * frameScale * ySign
        )
    }

    /// Evaluates analog trigger hysteresis around `threshold`:
    /// activates at `>= threshold`, releases below `max(0.02, threshold - 0.10)`.
    public static func triggerPressed(
        value: Float,
        wasPressed: Bool,
        threshold: Float
    ) -> Bool {
        guard value.isFinite else { return false }
        let clampedThreshold = threshold.isFinite ? min(max(threshold, 0.05), 0.95) : 0.35
        if wasPressed {
            let releaseThreshold = max(0.02, clampedThreshold - 0.10)
            return value >= releaseThreshold
        }
        return value >= clampedThreshold
    }
}

public enum PTHostSettingsLocator {
    public static func resolveHostUserRoot(fallbackToUsersUsername: Bool = true) -> String {
        let rawEnv = getenv("CFFIXED_USER_HOME") ?? getenv("HOME")
        if let rawEnv, let envStr = String(validatingCString: rawEnv), envStr.hasPrefix("/") {
            var path = envStr
            if path.hasPrefix("/System/Volumes/Data/") {
                path.removeFirst("/System/Volumes/Data".count)
            }
            if let range = path.range(of: "/Library/Containers/"), range.lowerBound > path.startIndex {
                return String(path[..<range.lowerBound])
            }
            if path.hasPrefix("/Users/") {
                let afterUsers = path.index(path.startIndex, offsetBy: "/Users/".count)
                if let slash = path[afterUsers...].firstIndex(of: "/") {
                    return String(path[..<slash])
                }
                if afterUsers < path.endIndex {
                    return path
                }
            }
        }
        if let pw = getpwuid(getuid()), let dirPtr = pw.pointee.pw_dir {
            let dir = String(cString: dirPtr)
            if dir.hasPrefix("/") {
                return dir
            }
        }
        #if targetEnvironment(macCatalyst)
        return fallbackToUsersUsername ? "/Users/\(NSUserName())" : NSHomeDirectory()
        #else
        return fallbackToUsersUsername
            ? "/Users/\(NSUserName())"
            : FileManager.default.homeDirectoryForCurrentUser.path
        #endif
    }

    public static func resolveSettingsURL(
        bundleIdentifier: String,
        fallbackToUsersUsername: Bool = true
    ) -> URL {
        if let overridePtr = getenv("PLAYTOOLS_SETTINGS_PLIST"),
           let overridePath = String(validatingCString: overridePtr),
           overridePath.hasPrefix("/") {
            return URL(fileURLWithPath: overridePath)
        }
        let settingsDir = URL(fileURLWithPath: resolveHostUserRoot(fallbackToUsersUsername: fallbackToUsersUsername))
            .appendingPathComponent("Library/Containers/app.makedie.MacOver")
            .appendingPathComponent("App Settings")
        if !bundleIdentifier.isEmpty {
            let primary = settingsDir.appendingPathComponent("\(bundleIdentifier).plist")
            if FileManager.default.fileExists(atPath: primary.path) {
                return primary
            }
            if let cfContainerID = containerIDFromCffixedHome() {
                let alt = settingsDir.appendingPathComponent("\(cfContainerID).plist")
                if FileManager.default.fileExists(atPath: alt.path) {
                    return alt
                }
            }
            return primary
        }
        if let cfContainerID = containerIDFromCffixedHome() {
            return settingsDir.appendingPathComponent("\(cfContainerID).plist")
        }
        return settingsDir.appendingPathComponent("\(bundleIdentifier).plist")
    }

    private static func containerIDFromCffixedHome() -> String? {
        guard let cfHomePtr = getenv("CFFIXED_USER_HOME"),
              let cfHome = String(validatingCString: cfHomePtr),
              let marker = cfHome.range(of: "/Library/Containers/") else {
            return nil
        }
        let cid = cfHome[marker.upperBound...].prefix(while: { $0 != "/" })
        return cid.isEmpty ? nil : String(cid)
    }
}
