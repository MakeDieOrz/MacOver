import Foundation

public struct ContainerScreenshotPayload: Equatable, Sendable {
    public let base64Data: String
    public let mimeType: String
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let pointWidth: Double
    public let pointHeight: Double
    public let coordinateScale: Double

    public init(
        base64Data: String,
        mimeType: String,
        pixelWidth: Int,
        pixelHeight: Int,
        pointWidth: Double,
        pointHeight: Double,
        coordinateScale: Double
    ) {
        self.base64Data = base64Data
        self.mimeType = mimeType
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.coordinateScale = coordinateScale
    }
}

public struct ContainerKeyCommand: Equatable, Sendable {
    public let method: String
    public let params: [String: MCPJSONValue]

    public init(method: String, params: [String: MCPJSONValue]) {
        self.method = method
        self.params = params
    }
}

public enum ContainerUITreeNormalizer {
    public static let maxNormalizedNodes = 500
    public static let maxNormalizedStringLength = 1_024
    public static let maxScreenshotBase64Bytes = 24 * 1024 * 1024

    private static let hardwareButtons: [String: String] = [
        "home": "home",
        "power": "power",
        "lock": "power",
        "side": "power",
        "wake": "wake",
        "mute": "mute",
        "silent": "mute",
        "volup": "volume-up",
        "volume_up": "volume-up",
        "volumeup": "volume-up",
        "volume-up": "volume-up",
        "voldown": "volume-down",
        "volume_down": "volume-down",
        "volumedown": "volume-down",
        "volume-down": "volume-down"
    ]

    public static func parseTargetSpecifier(
        bundleID rawBundleID: String,
        explicitContainerID: String?
    ) -> (bundleID: String, containerID: String?) {
        let trimmedExplicit = explicitContainerID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedExplicit = (trimmedExplicit?.isEmpty == false) ? trimmedExplicit : nil
        let trimmedBundle = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)

        if let atIndex = trimmedBundle.lastIndex(of: "@") {
            let candidateBundle = String(trimmedBundle[..<atIndex])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateContainer = String(trimmedBundle[trimmedBundle.index(after: atIndex)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidateBundle.isEmpty && !candidateContainer.isEmpty {
                return (candidateBundle, resolvedExplicit ?? candidateContainer)
            }
        }
        return (trimmedBundle, resolvedExplicit)
    }

    private static let interactiveRoles: Set<String> = [
        "button", "axbutton", "uibutton", "textfield", "axtextfield", "uitextfield",
        "searchfield", "axsearchfield", "securetextfield", "textarea", "axtextarea",
        "switch", "axswitch", "uiswitch", "checkbox", "axcheckbox", "toggle",
        "slider", "axslider", "uislider", "link", "axlink", "tab", "axtab",
        "cell", "axcell", "row", "axrow", "menuitem", "axmenuitem",
        "popupbutton", "axpopupbutton", "radiobutton", "axradiobutton",
        "stepper", "axstepper", "segmentedcontrol"
    ]

    private static func clampedCoordinate(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return max(-1_000_000.0, min(1_000_000.0, value))
    }

    private static func clampedDimension(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return max(0.0, min(32_768.0, value))
    }

    private static func clampedDimensionInt(_ value: Double) -> Int {
        guard let bounded = clampedDimension(value) else { return 0 }
        return Int(bounded.rounded())
    }

    public static func parseScreenPointSize(from payload: MCPJSONValue) -> (width: Double, height: Double)? {
        guard let obj = payload.objectValue else { return nil }
        let target = obj["screen"]?.objectValue ?? obj

        if let rawPW = numericValue(target["point_width"] ?? target["pointWidth"]),
           let rawPH = numericValue(target["point_height"] ?? target["pointHeight"]),
           let pointWidth = clampedDimension(rawPW),
           let pointHeight = clampedDimension(rawPH),
           pointWidth > 0, pointHeight > 0 {
            return (pointWidth, pointHeight)
        }

        guard let rawW = numericValue(target["width"]),
              let rawH = numericValue(target["height"]),
              let width = clampedDimension(rawW),
              let height = clampedDimension(rawH),
              width > 0, height > 0 else {
            return nil
        }

        let hasExplicitScale = target["coordinate_scale"] != nil
            || target["scale"] != nil
            || target["coordinateScale"] != nil
        let rawScale = numericValue(target["coordinate_scale"] ?? target["scale"] ?? target["coordinateScale"]) ?? 1.0
        let scale = rawScale.isFinite ? max(1.0, min(16.0, rawScale)) : 1.0
        if scale > 1.0,
           hasExplicitScale,
           max(width, height) > 1000,
           min(width, height) > 600 {
            return (width / scale, height / scale)
        }
        return (width, height)
    }

    public static func normalizeUITree(
        bundleID: String,
        treePayload: MCPJSONValue,
        screenWidth: Double,
        screenHeight: Double
    ) -> RawUITreeSnapshot {
        let resolvedWidth = screenWidth > 0 ? screenWidth : 402
        let resolvedHeight = screenHeight > 0 ? screenHeight : 874
        let screenSize = (width: resolvedWidth, height: resolvedHeight)
        let obj = treePayload.objectValue ?? [:]
        var remainingNodes = maxNormalizedNodes

        var children: [UITreeNode] = []
        if let roots = obj["roots"]?.arrayValue, !roots.isEmpty {
            for (idx, rawRoot) in roots.enumerated() where remainingNodes > 0 {
                if let node = convertElement(
                    rawRoot,
                    path: "r\(idx)",
                    depth: 0,
                    screenSize: screenSize,
                    remainingNodes: &remainingNodes
                ) {
                    children.append(node)
                }
            }
        } else if let root = obj["root"],
                  let node = convertElement(
                      root,
                      path: "root",
                      depth: 0,
                      screenSize: screenSize,
                      remainingNodes: &remainingNodes
                  ) {
            children.append(node)
        } else {
            let flatArray = obj["elements"]?.arrayValue
                ?? obj["items"]?.arrayValue
                ?? obj["nodes"]?.arrayValue
                ?? treePayload.arrayValue
                ?? []
            for (idx, item) in flatArray.enumerated() where remainingNodes > 0 {
                if let node = convertElement(
                    item,
                    path: "e\(idx)",
                    depth: 0,
                    screenSize: screenSize,
                    remainingNodes: &remainingNodes
                ) {
                    children.append(node)
                }
            }
        }

        let rootNode = UITreeNode(
            id: "vphone-root",
            role: "AXWindow",
            label: bundleID,
            enabled: true,
            frame: UITreeRect(x: 0, y: 0, width: resolvedWidth, height: resolvedHeight),
            isInteractive: false,
            children: children
        )
        return RawUITreeSnapshot(
            bundleID: bundleID,
            pid: 0,
            width: resolvedWidth,
            height: resolvedHeight,
            source: .ax,
            isCanvasOnlyHint: children.isEmpty,
            root: rootNode
        )
    }

    public static func normalizeOCR(
        bundleID: String,
        ocrPayload: MCPJSONValue,
        screenWidth: Double,
        screenHeight: Double
    ) -> RawUITreeSnapshot {
        let resolvedWidth = screenWidth > 0 ? screenWidth : 402
        let resolvedHeight = screenHeight > 0 ? screenHeight : 874
        let obj = ocrPayload.objectValue ?? [:]
        let items = obj["items"]?.arrayValue
            ?? obj["observations"]?.arrayValue
            ?? obj["blocks"]?.arrayValue
            ?? obj["lines"]?.arrayValue
            ?? obj["results"]?.arrayValue
            ?? ocrPayload.arrayValue
            ?? []

        var children: [UITreeNode] = []
        for (idx, item) in items.enumerated() where children.count < maxNormalizedNodes {
            guard let itemObj = item.objectValue else { continue }
            guard let rawText = (itemObj.string("text") ?? itemObj.string("string") ?? itemObj.string("label"))?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  let text = boundedString(rawText) else { continue }
            let rect = extractFrame(from: itemObj, screenWidth: resolvedWidth, screenHeight: resolvedHeight)
                ?? UITreeRect(x: 0, y: 0, width: resolvedWidth, height: 24)
            children.append(
                UITreeNode(
                    id: "ocr-\(idx)",
                    role: "AXStaticText",
                    label: text,
                    enabled: true,
                    frame: rect,
                    actions: ["AXPress"],
                    isInteractive: true
                )
            )
        }

        let rootNode = UITreeNode(
            id: "vphone-ocr-root",
            role: "AXWindow",
            label: bundleID,
            enabled: true,
            frame: UITreeRect(x: 0, y: 0, width: resolvedWidth, height: resolvedHeight),
            isInteractive: false,
            isCanvas: children.isEmpty,
            children: children
        )
        return RawUITreeSnapshot(
            bundleID: bundleID,
            pid: 0,
            width: resolvedWidth,
            height: resolvedHeight,
            source: .ocr,
            isCanvasOnlyHint: true,
            root: rootNode
        )
    }

    public static func parseScreenshotPayload(_ payload: MCPJSONValue) -> ContainerScreenshotPayload? {
        guard let obj = payload.objectValue else { return nil }
        guard let rawBase64 = obj.string("base64") ?? obj.string("data") ?? obj.string("image"),
              !rawBase64.isEmpty,
              rawBase64.utf8.count <= maxScreenshotBase64Bytes else {
            return nil
        }

        let rawMime = (obj.string("mime_type") ?? obj.string("mimeType") ?? "image/jpeg").lowercased()
        let mimeType = rawMime.contains("/") ? rawMime : "image/\(rawMime)"
        let rawWidth = obj.int("width") ?? clampedDimensionInt(numericValue(obj["width"]) ?? 0)
        let rawHeight = obj.int("height") ?? clampedDimensionInt(numericValue(obj["height"]) ?? 0)
        let pixelWidth = clampedDimensionInt(Double(rawWidth))
        let pixelHeight = clampedDimensionInt(Double(rawHeight))
        let rawScale = numericValue(obj["coordinate_scale"] ?? obj["scale"] ?? obj["coordinateScale"]) ?? 1.0
        let scale = rawScale.isFinite ? max(1.0, min(16.0, rawScale)) : 1.0
        let pointWidth = clampedDimension(numericValue(obj["point_width"] ?? obj["pointWidth"]) ?? 0)
            .flatMap { $0 > 0 ? $0 : nil }
            ?? (pixelWidth > 0 ? Double(pixelWidth) / scale : 0)
        let pointHeight = clampedDimension(numericValue(obj["point_height"] ?? obj["pointHeight"]) ?? 0)
            .flatMap { $0 > 0 ? $0 : nil }
            ?? (pixelHeight > 0 ? Double(pixelHeight) / scale : 0)

        return ContainerScreenshotPayload(
            base64Data: rawBase64,
            mimeType: mimeType,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            pointWidth: pointWidth,
            pointHeight: pointHeight,
            coordinateScale: scale
        )
    }

    public static func clampRegion(
        _ rect: UITreeRect,
        screenWidth: Double,
        screenHeight: Double
    ) -> UITreeRect? {
        guard screenWidth >= 1, screenHeight >= 1,
              rect.x.isFinite, rect.y.isFinite, rect.width.isFinite, rect.height.isFinite else {
            return nil
        }
        let minX = max(0, floor(rect.x))
        let minY = max(0, floor(rect.y))
        let maxX = min(screenWidth, ceil(rect.x + rect.width))
        let maxY = min(screenHeight, ceil(rect.y + rect.height))
        let clampedW = maxX - minX
        let clampedH = maxY - minY
        guard clampedW >= 1, clampedH >= 1 else {
            return nil
        }
        return UITreeRect(x: minX, y: minY, width: clampedW, height: clampedH)
    }

    public static func buildKeyCommand(key: String, modifiers: [String]) -> ContainerKeyCommand {
        let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerKey = normalizedKey.lowercased()
        let cleanedModifiers = modifiers
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        if cleanedModifiers.isEmpty, let buttonName = hardwareButtons[lowerKey] {
            return ContainerKeyCommand(method: "input.button", params: ["name": .string(buttonName)])
        }

        let mappedKeyName: String
        switch lowerKey {
        case "enter":
            mappedKeyName = "return"
        case "esc":
            mappedKeyName = "escape"
        case "backspace":
            mappedKeyName = "delete"
        default:
            mappedKeyName = normalizedKey
        }

        let combo = cleanedModifiers.isEmpty
            ? mappedKeyName
            : (cleanedModifiers + [mappedKeyName]).joined(separator: "+")
        return ContainerKeyCommand(method: "input.key", params: ["name": .string(combo)])
    }

    public static func shouldUsePaste(for text: String) -> Bool {
        if text.count > 24 {
            return true
        }
        return !text.allSatisfy { scalar in
            scalar.isASCII
        }
    }

    private static func convertElement(
        _ value: MCPJSONValue,
        path: String,
        depth: Int,
        screenSize: (width: Double, height: Double),
        remainingNodes: inout Int
    ) -> UITreeNode? {
        guard depth <= 32, remainingNodes > 0, let obj = value.objectValue else { return nil }
        remainingNodes -= 1
        let rawRole = (obj.string("role") ?? obj.string("type") ?? obj.string("class") ?? "AXGroup")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let role = boundedString(rawRole.isEmpty ? "AXGroup" : rawRole) ?? "AXGroup"
        let label = firstNonEmptyString(in: obj, keys: ["label", "title", "name", "text"])
        let valueText = firstNonEmptyString(in: obj, keys: ["value"])
        let hint = firstNonEmptyString(in: obj, keys: ["hint", "placeholder"])
        let identifier = firstNonEmptyString(in: obj, keys: ["identifier", "id"])
        let rawID = firstNonEmptyString(in: obj, keys: ["id", "uid", "element_id"]) ?? boundedString(path) ?? path

        let frame = extractFrame(from: obj, screenWidth: screenSize.width, screenHeight: screenSize.height)
            ?? UITreeRect(x: 0, y: 0, width: 0, height: 0)

        let actions = (obj.stringArray("actions") ?? []).compactMap { boundedString($0) }
        let enabled = resolveEnabled(from: obj)
        let selected = obj.bool("selected") ?? false
        let focused = resolveFocused(from: obj)
        let hidden = obj.bool("hidden") ?? (obj.bool("visible") == false)
        let lowerRole = role.lowercased()
        let isInteractive = obj.bool("interactive")
            ?? obj.bool("clickable")
            ?? (interactiveRoles.contains(lowerRole) || !actions.isEmpty)

        var childNodes: [UITreeNode] = []
        if let rawChildren = obj["children"]?.arrayValue {
            for (idx, child) in rawChildren.enumerated() where remainingNodes > 0 {
                if let converted = convertElement(
                    child,
                    path: "\(path).\(idx)",
                    depth: depth + 1,
                    screenSize: screenSize,
                    remainingNodes: &remainingNodes
                ) {
                    childNodes.append(converted)
                }
            }
        }

        return UITreeNode(
            id: rawID,
            role: role,
            label: label,
            value: valueText,
            hint: hint,
            identifier: identifier,
            enabled: enabled,
            selected: selected,
            focused: focused,
            hidden: hidden,
            frame: frame,
            actions: actions,
            isInteractive: isInteractive,
            children: childNodes
        )
    }

    private static func extractFrame(
        from obj: [String: MCPJSONValue],
        screenWidth: Double,
        screenHeight: Double
    ) -> UITreeRect? {
        if let frameObj = obj["frame"]?.objectValue ?? obj["rect"]?.objectValue ?? obj["bounds"]?.objectValue {
            return parseRectObject(frameObj)
        }
        if let frameArr = obj["frame"]?.arrayValue ?? obj["rect"]?.arrayValue,
           frameArr.count == 4,
           let x = numericValue(frameArr[0]),
           let y = numericValue(frameArr[1]),
           let w = numericValue(frameArr[2]),
           let h = numericValue(frameArr[3]) {
            return UITreeRect(x: x, y: y, width: w, height: h)
        }
        if let direct = parseRectObject(obj) {
            return direct
        }
        if screenWidth > 0, screenHeight > 0,
           let normObj = obj["norm_frame"]?.objectValue ?? obj["normalized_frame"]?.objectValue,
           let rect = parseRectObject(normObj) {
            return UITreeRect(
                x: rect.x * screenWidth,
                y: rect.y * screenHeight,
                width: rect.width * screenWidth,
                height: rect.height * screenHeight
            )
        }
        return nil
    }

    private static func parseRectObject(_ obj: [String: MCPJSONValue]) -> UITreeRect? {
        guard let rawX = numericValue(obj["x"]),
              let rawY = numericValue(obj["y"]),
              let rawW = numericValue(obj["width"] ?? obj["w"]),
              let rawH = numericValue(obj["height"] ?? obj["h"]),
              let x = clampedCoordinate(rawX),
              let y = clampedCoordinate(rawY),
              let w = clampedDimension(rawW),
              let h = clampedDimension(rawH) else {
            return nil
        }
        return UITreeRect(x: x, y: y, width: w, height: h)
    }

    private static func resolveEnabled(from obj: [String: MCPJSONValue]) -> Bool {
        if let explicit = obj.bool("enabled") {
            return explicit
        }
        if let traits = parseTraitsBitmask(obj["traits"]) {
            // AX NotEnabled trait bit is 0x100
            return (traits & 0x100) == 0
        }
        return true
    }

    private static func resolveFocused(from obj: [String: MCPJSONValue]) -> Bool {
        if let explicit = obj.bool("focused") {
            return explicit
        }
        if let traits = parseTraitsBitmask(obj["traits"]) {
            return (traits & 0x200000) != 0
        }
        return false
    }

    private static func parseTraitsBitmask(_ raw: MCPJSONValue?) -> UInt64? {
        guard let raw else { return nil }
        if let intVal = raw.intValue, intVal >= 0 {
            return UInt64(intVal)
        }
        if let strVal = raw.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if strVal.lowercased().hasPrefix("0x") {
                return UInt64(strVal.dropFirst(2), radix: 16)
            }
            return UInt64(strVal)
        }
        return nil
    }

    private static func firstNonEmptyString(in obj: [String: MCPJSONValue], keys: [String]) -> String? {
        for key in keys {
            if let value = obj.string(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let bounded = boundedString(value) {
                return bounded
            }
        }
        return nil
    }

    private static func boundedString(_ raw: String, maxLength: Int = maxNormalizedStringLength) -> String? {
        guard !raw.isEmpty else { return nil }
        if raw.count <= maxLength {
            return raw
        }
        return String(raw.prefix(maxLength))
    }

    private static func numericValue(_ raw: MCPJSONValue?) -> Double? {
        guard let raw else { return nil }
        if let dbl = raw.doubleValue {
            return dbl
        }
        if let intVal = raw.intValue {
            return Double(intVal)
        }
        return nil
    }
}
