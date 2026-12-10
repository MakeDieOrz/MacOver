import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PlayCoverCore
import PlayCoverMCP
import PlayCoverNetwork

@MainActor
final class MCPExtensionRunner {
    struct ResolvedTarget {
        let point: LogicalPoint
        let node: CompactedUINode?
        let label: String?
        let frame: UITreeRect
    }

    private unowned let coordinator: MCPHostCoordinator

    init(coordinator: MCPHostCoordinator) {
        self.coordinator = coordinator
    }

    func resolveTarget(
        _ target: MCPExtensionTarget,
        app: PlayApp,
        pid: pid_t,
        args: [String: MCPJSONValue] = [:],
        fastOCR: Bool = false
    ) async throws -> ResolvedTarget {
        let bundleID = app.info.bundleIdentifier
        let viewport = coordinator.currentLogicalViewport(for: app)
        let effectiveArea = target.region ?? target.area?.normalizedRect

        let resolvedText = target.text.map { MCPExtensionValidator.interpolate($0, args: args) }
        let resolvedNear = target.near.map { MCPExtensionValidator.interpolate($0, args: args) }

        // 1. Asset template match (for unlabelled icon controls)
        if let assetName = target.asset?.trimmingCharacters(in: .whitespacesAndNewlines), !assetName.isEmpty {
            guard let assetURL = coordinator.extensionStore.assetURL(named: assetName, bundleID: bundleID),
                  let assetCG = loadCGImage(at: assetURL) else {
                if let fallbackPt = target.point {
                    let pt = try CoordinateMapper.resolvePoint(
                        x: nil, y: nil, nx: fallbackPt.x, ny: fallbackPt.y, viewport: viewport
                    )
                    return ResolvedTarget(
                        point: pt,
                        node: nil,
                        label: nil,
                        frame: UITreeRect(x: pt.x - 12, y: pt.y - 12, width: 24, height: 24)
                    )
                }
                throw AXBridgeError.actionFailed("Extension asset '\(assetName)' not found for \(bundleID)")
            }

            let viewportSize = CGSize(width: viewport.width, height: viewport.height)
            let captured = try await coordinator.captureWindowCGImageForInternalUse(
                pid: pid,
                targetViewport: viewportSize
            )
            if let hit = await MCPVisualPerceptionEngine.matchTemplateAsset(
                assetImage: assetCG,
                in: captured.image,
                logicalSize: captured.logicalSize,
                searchRegionNorm: effectiveArea
            ) {
                let pt = LogicalPoint(x: hit.rect.centerX, y: hit.rect.centerY)
                return ResolvedTarget(point: pt, node: nil, label: assetName, frame: hit.rect)
            }
        }

        // 2. Unified UI tree resolution (AX -> Bridge UIKit -> Web DOM -> Local Vision OCR)
        if resolvedText != nil || resolvedNear != nil || target.role != nil {
            let snap = try await coordinator.captureCompactedSnapshot(
                bundleID: bundleID,
                pid: pid,
                query: UISnapshotQuery(interactiveOnly: false, viewportOnly: true, maxNodes: 200)
            )
            if let hit = matchInNodes(
                snap.nodes,
                viewport: viewport,
                target: target,
                resolvedText: resolvedText,
                resolvedNear: resolvedNear
            ) {
                return hit
            }

            // If initial snapshot was not OCR (or we had a tight region crop), perform targeted local OCR fallback.
            if snap.source != .ocr || effectiveArea != nil {
                let viewportSize = CGSize(width: viewport.width, height: viewport.height)
                if let captured = try? await coordinator.captureWindowCGImageForInternalUse(
                    pid: pid,
                    targetViewport: viewportSize
                ),
                   let ocrNodes = try? await MCPVisualPerceptionEngine.recognizeTextNodes(
                       image: captured.image,
                       logicalSize: captured.logicalSize,
                       regionNorm: effectiveArea,
                       fast: fastOCR
                   ) {
                    let ocrRaw = RawUITreeSnapshot(
                        bundleID: bundleID,
                        pid: pid,
                        width: Double(captured.logicalSize.width),
                        height: Double(captured.logicalSize.height),
                        source: .ocr,
                        root: UITreeNode(
                            id: "ocr-root",
                            role: "win",
                            frame: UITreeRect(
                                x: 0,
                                y: 0,
                                width: Double(captured.logicalSize.width),
                                height: Double(captured.logicalSize.height)
                            ),
                            children: ocrNodes
                        )
                    )
                    let compactedOCR = AXTreeCompactor.compact(
                        snapshot: ocrRaw,
                        query: UISnapshotQuery(interactiveOnly: false, viewportOnly: true, maxNodes: 200),
                        revision: snap.revision
                    )
                    if let hit = matchInNodes(
                        compactedOCR.nodes,
                        viewport: viewport,
                        target: target,
                        resolvedText: resolvedText,
                        resolvedNear: resolvedNear
                    ) {
                        return hit
                    }
                }
            }
        }

        // 3. Normalized fallback point
        if let point = target.point {
            let resolved = try CoordinateMapper.resolvePoint(
                x: nil, y: nil, nx: point.x, ny: point.y, viewport: viewport
            )
            return ResolvedTarget(
                point: resolved,
                node: nil,
                label: resolvedText,
                frame: UITreeRect(x: resolved.x - 12, y: resolved.y - 12, width: 24, height: 24)
            )
        }

        let summary = resolvedText ?? resolvedNear ?? target.asset ?? target.role ?? "target"
        throw AXBridgeError.actionFailed("Could not locate screen target '\(summary)'")
    }

    func run(
        command: MCPAppExtensionCommand,
        app: PlayApp,
        pid: pid_t,
        args: [String: MCPJSONValue],
        confirmed: Bool
    ) async -> MCPToolCallResult {
        guard command.enabled else {
            return .text("Extension command '\(command.name)' is disabled in MacOver settings.", isError: true)
        }
        if command.requiresConfirmation && !confirmed {
            return .json(.object([
                "requiresConfirmation": .bool(true),
                "bundleID": .string(app.info.bundleIdentifier),
                "command": .string(command.name),
                "title": .string(command.title),
                "description": .string(command.description),
                "message": .string(
                    "Confirmation required before running '\(command.title)'. "
                        + "Ask the user to confirm, then invoke macover_ext(op:'run', confirmed:true)."
                )
            ]))
        }

        var mergedArgs: [String: MCPJSONValue] = [:]
        if let params = command.params {
            for param in params {
                if let provided = args[param.name] {
                    mergedArgs[param.name] = provided
                } else if let def = param.defaultValue {
                    mergedArgs[param.name] = def
                } else if param.required == true {
                    return .text(
                        "Missing required argument '\(param.name)' for command '\(command.name)'.",
                        isError: true
                    )
                }
            }
        }
        for (k, v) in args where mergedArgs[k] == nil {
            mergedArgs[k] = v
        }

        var variables: [String: MCPJSONValue] = [:]
        var executedCount = 0
        var skippedOptionalCount = 0

        for (idx, step) in command.steps.enumerated() {
            if Task.isCancelled {
                return .json(.object([
                    "ok": .bool(false),
                    "command": .string(command.name),
                    "failedStep": .int(idx),
                    "action": .string(step.action.rawValue),
                    "error": .string("Extension execution cancelled"),
                    "cancelled": .bool(true),
                    "data": .object(variables)
                ]), isError: true)
            }
            do {
                try await executeStep(
                    step,
                    app: app,
                    pid: pid,
                    args: mergedArgs,
                    variables: &variables
                )
                executedCount += 1
            } catch is CancellationError {
                return .json(.object([
                    "ok": .bool(false),
                    "command": .string(command.name),
                    "failedStep": .int(idx),
                    "action": .string(step.action.rawValue),
                    "error": .string("Extension execution cancelled"),
                    "cancelled": .bool(true),
                    "data": .object(variables)
                ]), isError: true)
            } catch {
                if Task.isCancelled {
                    return .json(.object([
                        "ok": .bool(false),
                        "command": .string(command.name),
                        "failedStep": .int(idx),
                        "action": .string(step.action.rawValue),
                        "error": .string("Extension execution cancelled"),
                        "cancelled": .bool(true),
                        "data": .object(variables)
                    ]), isError: true)
                }
                if step.optional == true {
                    skippedOptionalCount += 1
                    continue
                }
                return .json(.object([
                    "ok": .bool(false),
                    "command": .string(command.name),
                    "failedStep": .int(idx),
                    "action": .string(step.action.rawValue),
                    "error": .string(error.localizedDescription),
                    "data": .object(variables)
                ]), isError: true)
            }
        }

        var outputData = variables
        if let fields = command.output?.fields, !fields.isEmpty {
            outputData = variables.filter { fields.contains($0.key) }
        }
        var summaryText = "\(command.title) completed (\(executedCount) steps)"
        if let template = command.output?.summaryTemplate, !template.isEmpty {
            var combined = mergedArgs
            for (k, v) in variables {
                combined[k] = v
            }
            summaryText = MCPExtensionValidator.interpolate(template, args: combined)
        }

        return .json(.object([
            "ok": .bool(true),
            "bundleID": .string(app.info.bundleIdentifier),
            "command": .string(command.name),
            "stepsExecuted": .int(executedCount),
            "optionalSkipped": .int(skippedOptionalCount),
            "summary": .string(summaryText),
            "data": .object(outputData)
        ]))
    }

    private func executeStep(
        _ step: MCPExtensionStep,
        app: PlayApp,
        pid: pid_t,
        args: [String: MCPJSONValue],
        variables: inout [String: MCPJSONValue]
    ) async throws {
        let bundleID = app.info.bundleIdentifier
        let viewport = coordinator.currentLogicalViewport(for: app)

        switch step.action {
        case .tap, .longPress:
            guard let target = step.target else {
                throw AXBridgeError.actionFailed("Missing target for \(step.action.rawValue)")
            }
            let resolved = try await resolveTarget(target, app: app, pid: pid, args: args)
            let gesture = (step.action == .longPress) ? "long_press" : "tap"
            try await coordinator.performResolvedTouchOrSemantic(
                app: app,
                pid: pid,
                action: gesture,
                resolved: resolved,
                durationMs: step.durationMs
            )

        case .input:
            let textValue = MCPExtensionValidator.interpolate(step.text ?? "", args: args)
            if let target = step.target {
                let resolved = try await resolveTarget(target, app: app, pid: pid, args: args)
                try await coordinator.performResolvedInput(
                    app: app,
                    pid: pid,
                    resolved: resolved,
                    text: textValue,
                    clear: step.clear ?? true
                )
            } else {
                try await coordinator.performFocusedTextEntry(
                    app: app,
                    pid: pid,
                    text: textValue
                )
            }

        case .swipe:
            let (startPt, endPt) = try resolveSwipePoints(step: step, viewport: viewport)
            try await coordinator.performBridgeTouchGesture(
                bundleID: bundleID,
                pid: pid,
                gesture: "swipe",
                start: startPt,
                end: endPt,
                durationMs: step.durationMs
            )

        case .wait:
            try await performWaitStep(step, app: app, pid: pid, args: args)

        case .read:
            guard let target = step.target else {
                throw AXBridgeError.actionFailed("Missing target for read step")
            }
            let resolved = try await resolveTarget(target, app: app, pid: pid, args: args)
            let val = resolved.node?.value ?? resolved.node?.label ?? resolved.label ?? ""
            let key = step.saveAs ?? "result"
            variables[key] = .string(val)

        case .key:
            guard let keyName = step.key, !keyName.isEmpty else {
                throw AXBridgeError.actionFailed("Missing key for key step")
            }
            let modifiers = step.modifiers ?? []
            try await coordinator.sendKeyToApp(app: app, pid: pid, key: keyName, modifiers: modifiers)

        case .sleep:
            let ms = max(50, min(10_000, step.delayMs ?? step.durationMs ?? 300))
            try await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)

        case .networkRead:
            guard let net = step.network else {
                throw AXBridgeError.actionFailed("Missing network filter")
            }
            let extracted = try coordinator.extractLatestNetworkEntry(
                bundleID: bundleID,
                filter: net,
                args: args
            )
            variables[step.saveAs ?? "network"] = extracted

        case .networkReplay:
            guard let net = step.network else {
                throw AXBridgeError.actionFailed("Missing network filter")
            }
            let replayed = try await coordinator.replayMatchingNetworkEntry(
                bundleID: bundleID,
                filter: net,
                args: args
            )
            variables[step.saveAs ?? "network"] = replayed
        }
    }

    private func resolveSwipePoints(
        step: MCPExtensionStep,
        viewport: LogicalViewport
    ) throws -> (LogicalPoint, LogicalPoint) {
        if let from = step.from, let to = step.to {
            let p1 = try CoordinateMapper.resolvePoint(x: nil, y: nil, nx: from.x, ny: from.y, viewport: viewport)
            let p2 = try CoordinateMapper.resolvePoint(x: nil, y: nil, nx: to.x, ny: to.y, viewport: viewport)
            return (p1, p2)
        }
        let dir = (step.direction ?? "up").lowercased()
        let (fnx, fny, tnx, tny): (Double, Double, Double, Double) = switch dir {
        case "down": (0.5, 0.25, 0.5, 0.75)
        case "left": (0.75, 0.5, 0.25, 0.5)
        case "right": (0.25, 0.5, 0.75, 0.5)
        default: (0.5, 0.75, 0.5, 0.25) // "up"
        }
        let p1 = try CoordinateMapper.resolvePoint(x: nil, y: nil, nx: fnx, ny: fny, viewport: viewport)
        let p2 = try CoordinateMapper.resolvePoint(x: nil, y: nil, nx: tnx, ny: tny, viewport: viewport)
        return (p1, p2)
    }

    private func performWaitStep(
        _ step: MCPExtensionStep,
        app: PlayApp,
        pid: pid_t,
        args: [String: MCPJSONValue]
    ) async throws {
        let bundleID = app.info.bundleIdentifier
        let timeoutMs = max(200, min(60_000, step.timeoutMs ?? 8_000))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var lastStableText: String?
        var stableSince: Date?

        while true {
            try Task.checkCancellation()
            if let net = step.until?.network {
                if coordinator.hasMatchingNetworkEntry(bundleID: bundleID, filter: net, args: args) {
                    return
                }
            } else if let stableTargetMs = step.until?.stableMs {
                let snap = try await coordinator.captureTransientCompactedSnapshot(
                    bundleID: bundleID,
                    pid: pid,
                    query: UISnapshotQuery(interactiveOnly: false)
                )
                let now = Date()
                if lastStableText == snap.text {
                    if let stableSince, now.timeIntervalSince(stableSince) * 1000.0 >= Double(stableTargetMs) {
                        return
                    }
                } else {
                    lastStableText = snap.text
                    stableSince = now
                }
            } else if let target = step.target {
                do {
                    let useFastOCR = Self.canUseFastOCR(for: target, args: args)
                    _ = try await resolveTarget(target, app: app, pid: pid, args: args, fastOCR: useFastOCR)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                }
            } else if let waitTextRaw = step.until?.text {
                let needle = MCPExtensionValidator.interpolate(waitTextRaw, args: args)
                let target = MCPExtensionTarget(text: needle)
                do {
                    let useFastOCR = Self.canUseFastOCR(for: target, args: args)
                    _ = try await resolveTarget(target, app: app, pid: pid, args: args, fastOCR: useFastOCR)
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                }
            } else if let goneRaw = step.until?.gone {
                let needle = MCPExtensionValidator.interpolate(goneRaw, args: args)
                let snap = try await coordinator.captureTransientCompactedSnapshot(
                    bundleID: bundleID,
                    pid: pid,
                    query: UISnapshotQuery(interactiveOnly: false)
                )
                if !snap.text.localizedCaseInsensitiveContains(needle) {
                    return
                }
            } else {
                return
            }

            if Date() >= deadline {
                throw AXBridgeError.actionFailed("Wait step timed out after \(timeoutMs)ms")
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    private static func canUseFastOCR(
        for target: MCPExtensionTarget,
        args: [String: MCPJSONValue]
    ) -> Bool {
        let queries = [target.text, target.near]
            .compactMap { $0.map { MCPExtensionValidator.interpolate($0, args: args) } }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !queries.isEmpty else { return false }
        return queries.allSatisfy { $0.allSatisfy(\.isASCII) }
    }

    // MARK: - Spatial & Semantic Matching

    func matchInNodes(
        _ nodes: [CompactedUINode],
        viewport: LogicalViewport,
        target: MCPExtensionTarget,
        resolvedText: String?,
        resolvedNear: String?
    ) -> ResolvedTarget? {
        let exact = target.exact ?? false
        let role = target.role
        let side = target.side
        let region = target.region ?? target.area?.normalizedRect
        let index = target.index ?? 0
        let text = resolvedText
        let near = resolvedNear
        let visible = nodes.filter { node in
            guard !node.frame.isEmpty else { return false }
            if let region, region.isValid {
                let normX = node.frame.centerX / max(1.0, viewport.width)
                let normY = node.frame.centerY / max(1.0, viewport.height)
                guard normX >= region.x && normX <= (region.x + region.w)
                    && normY >= region.y && normY <= (region.y + region.h) else {
                    return false
                }
            }
            return true
        }

        if let near, !near.isEmpty {
            let anchors = rankNodes(visible, text: near, exact: false, role: nil)
            for anchor in anchors {
                let candidates = visible.filter { cand in
                    guard cand.ref != anchor.ref || cand.rawID != anchor.rawID else { return false }
                    if let role, !role.isEmpty, cand.role.caseInsensitiveCompare(role) != .orderedSame {
                        return false
                    }
                    if let text, !text.isEmpty, !nodeMatchesText(cand, text: text, exact: exact) {
                        return false
                    }
                    return matchesSide(candidate: cand.frame, anchor: anchor.frame, side: side)
                }
                let sorted = candidates.sorted {
                    frameDistance($0.frame, anchor.frame) < frameDistance($1.frame, anchor.frame)
                }
                if sorted.indices.contains(index) {
                    let chosen = sorted[index]
                    return ResolvedTarget(
                        point: LogicalPoint(x: chosen.frame.centerX, y: chosen.frame.centerY),
                        node: chosen,
                        label: chosen.value ?? chosen.label,
                        frame: chosen.frame
                    )
                }
                // Relative spatial offset fallback if user specified side without text/role match
                if text == nil && role == nil, let side {
                    let pt = offsetPoint(from: anchor.frame, side: side, viewport: viewport)
                    return ResolvedTarget(
                        point: pt,
                        node: nil,
                        label: anchor.label,
                        frame: UITreeRect(x: pt.x - 12, y: pt.y - 12, width: 24, height: 24)
                    )
                }
            }
            return nil
        }

        let ranked = rankNodes(visible, text: text, exact: exact, role: role)
        guard ranked.indices.contains(index) else { return nil }
        let chosen = ranked[index]
        return ResolvedTarget(
            point: LogicalPoint(x: chosen.frame.centerX, y: chosen.frame.centerY),
            node: chosen,
            label: chosen.value ?? chosen.label,
            frame: chosen.frame
        )
    }

    private func rankNodes(
        _ nodes: [CompactedUINode],
        text: String?,
        exact: Bool,
        role: String?
    ) -> [CompactedUINode] {
        var scored: [(node: CompactedUINode, score: Int)] = []
        for node in nodes {
            if let role, !role.isEmpty, node.role.caseInsensitiveCompare(role) != .orderedSame {
                continue
            }
            if let text, !text.isEmpty {
                let s = textMatchScore(node: node, text: text, exact: exact)
                guard s > 0 else { continue }
                scored.append((node, s + (node.actions.isEmpty ? 0 : 2)))
            } else {
                scored.append((node, node.actions.isEmpty ? 1 : 3))
            }
        }
        return scored.sorted { $0.score > $1.score }.map(\.node)
    }

    private func nodeMatchesText(_ node: CompactedUINode, text: String, exact: Bool) -> Bool {
        textMatchScore(node: node, text: text, exact: exact) > 0
    }

    private func textMatchScore(node: CompactedUINode, text: String, exact: Bool) -> Int {
        let candidates = [node.label, node.value, node.identifier].compactMap { $0 }
        let lowerNeedle = text.lowercased()
        var best = 0
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.caseInsensitiveCompare(text) == .orderedSame {
                best = max(best, 100)
            } else if !exact {
                let lower = trimmed.lowercased()
                if lower.hasPrefix(lowerNeedle) {
                    best = max(best, 70)
                } else if lower.contains(lowerNeedle) {
                    best = max(best, 40)
                }
            }
        }
        return best
    }

    private func matchesSide(candidate: UITreeRect, anchor: UITreeRect, side: MCPExtensionSide?) -> Bool {
        guard let side else { return true }
        switch side {
        case .left:
            return candidate.centerX < anchor.centerX
        case .right:
            return candidate.centerX > anchor.centerX
        case .above:
            return candidate.centerY < anchor.centerY
        case .below:
            return candidate.centerY > anchor.centerY
        }
    }

    private func frameDistance(_ a: UITreeRect, _ b: UITreeRect) -> Double {
        let dx = a.centerX - b.centerX
        let dy = a.centerY - b.centerY
        return (dx * dx + dy * dy).squareRoot()
    }

    private func offsetPoint(
        from anchor: UITreeRect,
        side: MCPExtensionSide,
        viewport: LogicalViewport
    ) -> LogicalPoint {
        let stepX = max(36.0, anchor.width * 0.65)
        let stepY = max(36.0, anchor.height * 0.85)
        let (rawX, rawY): (Double, Double) = switch side {
        case .left: (anchor.x - stepX * 0.5, anchor.centerY)
        case .right: (anchor.x + anchor.width + stepX * 0.5, anchor.centerY)
        case .above: (anchor.centerX, anchor.y - stepY * 0.5)
        case .below: (anchor.centerX, anchor.y + anchor.height + stepY * 0.5)
        }
        return LogicalPoint(
            x: min(max(4.0, rawX), max(4.0, viewport.width - 4.0)),
            y: min(max(4.0, rawY), max(4.0, viewport.height - 4.0))
        )
    }

    private func loadCGImage(at url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}
