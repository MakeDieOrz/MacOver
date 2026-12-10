import CoreGraphics
import CPlayCoverLumineShm
import Darwin
import Foundation
import PlayCoverKeymapping

public enum LumineControlMode: UInt8, Codable, Sendable, CaseIterable {
    case off = 0
    case cameraRotate = 1
    case arbitraryClick = 2
    case textInput = 3
    case editor = 4

    public var label: String {
        switch self {
        case .off: return "off"
        case .cameraRotate: return "cameraRotate"
        case .arbitraryClick: return "arbitraryClick"
        case .textInput: return "textInput"
        case .editor: return "editor"
        }
    }
}

public enum LuminePaymentGuardReason: UInt32, Codable, Sendable {
    case none = 0
    case storeKit = 1
    case appleAuth = 2
    case paymentWebView = 3
    case highRiskAlert = 4

    public var descriptionText: String {
        switch self {
        case .none: return "none"
        case .storeKit: return "StoreKit payment request blocked"
        case .appleAuth: return "ASAuthorizationController request blocked"
        case .paymentWebView: return "Payment WebView navigation blocked"
        case .highRiskAlert: return "High-risk purchase/account alert intercepted"
        }
    }
}

public struct LumineGuestFeedback: Equatable, Sendable {
    public let guestPID: Int32
    public let lastConsumedSeq: UInt64
    public let actualMode: LumineControlMode
    public let agentAttached: Bool
    public let guardTripReason: LuminePaymentGuardReason
    public let guardTripGeneration: UInt64
    public let guardTripDetail: String

    public init(
        guestPID: Int32,
        lastConsumedSeq: UInt64,
        actualMode: LumineControlMode,
        agentAttached: Bool,
        guardTripReason: LuminePaymentGuardReason,
        guardTripGeneration: UInt64,
        guardTripDetail: String
    ) {
        self.guestPID = guestPID
        self.lastConsumedSeq = lastConsumedSeq
        self.actualMode = actualMode
        self.agentAttached = agentAttached
        self.guardTripReason = guardTripReason
        self.guardTripGeneration = guardTripGeneration
        self.guardTripDetail = guardTripDetail
    }
}

public struct LuminePreparedSlice: Equatable, Sendable {
    public let desiredMode: LumineControlMode
    public let keyCodes: [UInt16]
    public let mouseButtons: UInt8
    public let dx: Float
    public let dy: Float
    public let wheel: Float
    public let cursorNormX: Float
    public let cursorNormY: Float
    public let hasCursorPos: Bool
    public let linearCamera: Bool
    public let endCameraSwipe: Bool
    public let cameraScale: Float

    public init(
        desiredMode: LumineControlMode,
        keyCodes: [UInt16],
        mouseButtons: UInt8,
        dx: Float,
        dy: Float,
        wheel: Float,
        cursorNormX: Float,
        cursorNormY: Float,
        hasCursorPos: Bool,
        linearCamera: Bool,
        endCameraSwipe: Bool = false,
        cameraScale: Float = 1.0
    ) {
        self.desiredMode = desiredMode
        self.keyCodes = keyCodes
        self.mouseButtons = mouseButtons
        self.dx = dx
        self.dy = dy
        self.wheel = wheel
        self.cursorNormX = cursorNormX
        self.cursorNormY = cursorNormY
        self.hasCursorPos = hasCursorPos
        self.linearCamera = linearCamera
        self.endCameraSwipe = endCameraSwipe
        self.cameraScale = cameraScale
    }
}

public protocol LumineInputExecutor: Sendable {
    func setControlMode(_ mode: LumineControlMode) async throws
    func applySlice(_ slice: LuminePreparedSlice) async throws
    func releaseAllInputs() async
    func pollFeedback() async -> LumineGuestFeedback?
}

public final class LumineSafetyGuard: @unchecked Sendable {
    public private(set) var currentDesiredMode: LumineControlMode = .cameraRotate
    public private(set) var virtualCursorNormX: Double = 0.5
    public private(set) var virtualCursorNormY: Double = 0.5
    private var altHeldPreviousSlice = false
    private let cameraScale: Float
    private let lock = NSLock()

    private static let movementKeyTokens: Set<String> = ["W", "A", "S", "D"]
    private static let forbiddenTokens: Set<String> = [
        "CMD", "COMMAND", "LCMD", "RCMD", "META", "SUPER", "WIN",
        "CTRL", "CONTROL", "LCTRL", "RCTRL",
        "OPT", "OPTION", "LOPT", "ROPT"
    ]
    private static let burstDigitMap: [String: UInt16] = [
        "1": 30, "ONE": 30,
        "2": 31, "TWO": 31,
        "3": 32, "THREE": 32,
        "4": 33, "FOUR": 33,
        "5": 34, "FIVE": 34
    ]
    private static let tokenToHIDCode: [String: UInt16] = {
        var map: [String: UInt16] = [:]
        for (code, name) in KeyCodeNames.keyCodes where code > 0 {
            map[name.uppercased()] = UInt16(code)
        }
        map["SPACE"] = 44
        map["SPC"] = 44
        map["SHIFT"] = 225
        map["LSHIFT"] = 225
        map["LSHFT"] = 225
        map["RSHIFT"] = 229
        map["RSHFT"] = 229
        map["ESCAPE"] = 41
        map["ESC"] = 41
        map["RETURN"] = 40
        map["ENTER"] = 40
        map["BACKSPACE"] = 42
        map["DEL"] = 42
        map["ONE"] = 30
        map["TWO"] = 31
        map["THREE"] = 32
        map["FOUR"] = 33
        map["FIVE"] = 34
        return map
    }()

    public init(initialMode: LumineControlMode = .cameraRotate, cameraScale: Float = 1.0) {
        self.currentDesiredMode = initialMode
        self.cameraScale = cameraScale > 0 ? cameraScale : 1.0
    }

    public func reset() {
        lock.withLock {
            currentDesiredMode = .cameraRotate
            virtualCursorNormX = 0.5
            virtualCursorNormY = 0.5
            altHeldPreviousSlice = false
        }
    }

    public func sanitizeTurn(
        _ turn: LumineParsedTurn,
        cursorReferenceSize: CGSize = CGSize(width: 1280, height: 720)
    ) -> [LuminePreparedSlice] {
        lock.withLock {
            let sliceCount = max(1, turn.slices.count)
            let perSliceDX = Float(turn.dx) / Float(sliceCount)
            let perSliceDY = Float(turn.dy) / Float(sliceCount)
            let perSliceWheel = Float(turn.wheel) / Float(sliceCount)

            var output: [LuminePreparedSlice] = []
            output.reserveCapacity(turn.slices.count)

            for (index, rawSlice) in turn.slices.enumerated() {
                var keyCodes: [UInt16] = []
                var mouseButtons: UInt8 = 0
                var hasStandaloneAlt = false
                var burstDigits: [UInt16] = []

                let upperTokens = rawSlice.tokens.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                let hasRawAlt = upperTokens.contains { $0.caseInsensitiveCompare("Alt") == .orderedSame }

                for token in upperTokens {
                    let upper = token.uppercased()
                    if Self.isForbiddenComboOrModifier(upper) {
                        continue
                    }
                    if upper.hasPrefix("ALT+") {
                        let rhs = String(upper.dropFirst(4))
                        if let digitCode = Self.burstDigitMap[rhs] {
                            burstDigits.append(digitCode)
                        }
                        continue
                    }
                    if upper == "ALT" {
                        if let matchedDigit = Self.firstBurstDigit(in: upperTokens) {
                            burstDigits.append(matchedDigit)
                        } else {
                            hasStandaloneAlt = true
                        }
                        continue
                    }
                    if hasRawAlt, let digitCode = Self.burstDigitMap[upper] {
                        burstDigits.append(digitCode)
                        continue
                    }
                    if upper == "LB" || upper == "LMB" || upper == "LEFTCLICK" {
                        mouseButtons |= (1 << 0)
                        continue
                    }
                    if upper == "RB" || upper == "RMB" || upper == "RIGHTCLICK" {
                        mouseButtons |= (1 << 1)
                        continue
                    }
                    if upper == "MB" || upper == "MMB" || upper == "MIDDLECLICK" {
                        mouseButtons |= (1 << 2)
                        continue
                    }
                    if let hid = Self.tokenToHIDCode[upper],
                       !keyCodes.contains(hid),
                       keyCodes.count < Int(PT_SYNTH_MAX_KEYS) {
                        keyCodes.append(hid)
                    }
                }

                for digitCode in burstDigits
                where !keyCodes.contains(digitCode) && keyCodes.count < Int(PT_SYNTH_MAX_KEYS) {
                    keyCodes.append(digitCode)
                }

                if hasStandaloneAlt {
                    if !altHeldPreviousSlice {
                        currentDesiredMode = .arbitraryClick
                        virtualCursorNormX = 0.5
                        virtualCursorNormY = 0.5
                    }
                    altHeldPreviousSlice = true
                } else {
                    if altHeldPreviousSlice {
                        currentDesiredMode = .cameraRotate
                    }
                    altHeldPreviousSlice = false
                }

                let isCursorMode = (currentDesiredMode == .arbitraryClick)
                if isCursorMode {
                    let refW = max(1.0, Double(cursorReferenceSize.width))
                    let refH = max(1.0, Double(cursorReferenceSize.height))
                    virtualCursorNormX = min(max(virtualCursorNormX + Double(perSliceDX) / refW, 0.0), 1.0)
                    virtualCursorNormY = min(max(virtualCursorNormY + Double(perSliceDY) / refH, 0.0), 1.0)
                }

                let isLastSlice = (index == turn.slices.count - 1)
                let slice = LuminePreparedSlice(
                    desiredMode: currentDesiredMode,
                    keyCodes: keyCodes,
                    mouseButtons: mouseButtons,
                    dx: isCursorMode ? 0 : perSliceDX,
                    dy: isCursorMode ? 0 : perSliceDY,
                    wheel: perSliceWheel,
                    cursorNormX: Float(virtualCursorNormX),
                    cursorNormY: Float(virtualCursorNormY),
                    hasCursorPos: isCursorMode,
                    linearCamera: !isCursorMode,
                    endCameraSwipe: !isCursorMode && isLastSlice && turn.dx == 0 && turn.dy == 0,
                    cameraScale: cameraScale
                )
                output.append(slice)
            }
            return output
        }
    }

    public static func isPureMovementKey(_ token: String) -> Bool {
        movementKeyTokens.contains(token.uppercased())
    }

    public static func hidCode(forMovementToken token: String) -> UInt16? {
        guard isPureMovementKey(token) else { return nil }
        return tokenToHIDCode[token.uppercased()]
    }

    private static func firstBurstDigit(in tokens: [String]) -> UInt16? {
        for tok in tokens {
            if let code = burstDigitMap[tok.uppercased()] {
                return code
            }
        }
        return nil
    }

    private static func isForbiddenComboOrModifier(_ upper: String) -> Bool {
        if forbiddenTokens.contains(upper) {
            return true
        }
        let forbiddenPrefixes = ["CMD+", "COMMAND+", "CTRL+", "CONTROL+", "OPT+", "OPTION+", "META+", "SUPER+"]
        return forbiddenPrefixes.contains { upper.hasPrefix($0) }
    }
}

public final class LumineActionContinuity: @unchecked Sendable {
    public static let maxExtensionNs: UInt64 = 250_000_000
    private static let pureMovementHIDCodes: Set<UInt16> = [26, 4, 22, 7] // W, A, S, D
    private var lastPureMovementCodes: [UInt16] = []
    private var lastMode: LumineControlMode = .cameraRotate
    private var movementStartNs: UInt64?
    private let lock = NSLock()

    public init() {}

    public func update(from lastSlice: LuminePreparedSlice?, hasThought: Bool, frameAnalysis: LumineFrameAnalysis?) {
        lock.withLock {
            if hasThought
                || frameAnalysis?.isSceneCut == true
                || frameAnalysis?.isLoadingScreen == true
                || frameAnalysis?.isNoProgress == true {
                lastPureMovementCodes = []
                movementStartNs = nil
                return
            }
            guard let lastSlice else {
                lastPureMovementCodes = []
                movementStartNs = nil
                return
            }
            let filtered = lastSlice.keyCodes.filter { Self.pureMovementHIDCodes.contains($0) }
            lastPureMovementCodes = filtered
            lastMode = lastSlice.desiredMode
            movementStartNs = filtered.isEmpty ? nil : DispatchTime.now().uptimeNanoseconds
        }
    }

    public func clear() {
        lock.withLock {
            lastPureMovementCodes = []
            movementStartNs = nil
        }
    }

    public func continuationSlice(nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds) -> LuminePreparedSlice? {
        lock.withLock {
            guard !lastPureMovementCodes.isEmpty,
                  let started = movementStartNs,
                  nowNs >= started,
                  (nowNs - started) <= Self.maxExtensionNs else {
                lastPureMovementCodes = []
                movementStartNs = nil
                return nil
            }
            return LuminePreparedSlice(
                desiredMode: lastMode,
                keyCodes: lastPureMovementCodes,
                mouseButtons: 0,
                dx: 0,
                dy: 0,
                wheel: 0,
                cursorNormX: 0.5,
                cursorNormY: 0.5,
                hasCursorPos: false,
                linearCamera: lastMode == .cameraRotate,
                endCameraSwipe: true,
                cameraScale: 1.0
            )
        }
    }
}

public enum LumineSliceScheduler {
    public static let sliceIntervalNs: UInt64 = 33_333_333

    private static let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        if info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    public static func nanosecondsToMachTicks(_ ns: UInt64) -> UInt64 {
        let numer = UInt64(timebaseInfo.numer)
        let denom = UInt64(timebaseInfo.denom)
        if numer == denom {
            return ns
        }
        let (product, overflow) = ns.multipliedReportingOverflow(by: denom)
        if overflow {
            return (ns / numer) * denom
        }
        return product / numer
    }

    public static func executeSlices(
        _ slices: [LuminePreparedSlice],
        executor: any LumineInputExecutor,
        shouldAbort: @escaping @Sendable () -> Bool
    ) async throws -> Int {
        guard !slices.isEmpty else { return 0 }
        let intervalTicks = nanosecondsToMachTicks(sliceIntervalNs)
        var nextDeadline = mach_absolute_time()
        var executed = 0

        for slice in slices {
            if Task.isCancelled || shouldAbort() {
                await executor.releaseAllInputs()
                return executed
            }

            try await executor.applySlice(slice)
            executed += 1

            nextDeadline &+= intervalTicks
            if Task.isCancelled || shouldAbort() {
                await executor.releaseAllInputs()
                return executed
            }

            await waitUntilMachTicks(nextDeadline, shouldAbort: shouldAbort)
        }
        return executed
    }

    static func waitUntilMachTicks(_ deadline: UInt64, shouldAbort: @escaping @Sendable () -> Bool) async {
        while true {
            let now = mach_absolute_time()
            if now >= deadline || Task.isCancelled || shouldAbort() {
                return
            }
            let remainingTicks = deadline - now
            let fiveMsTicks = nanosecondsToMachTicks(5_000_000)
            if remainingTicks <= fiveMsTicks {
                let remainingNs = machTicksToNanoseconds(remainingTicks)
                if remainingNs > 0 {
                    try? await Task.sleep(for: .nanoseconds(Int64(remainingNs)))
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func machTicksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let numer = UInt64(timebaseInfo.numer)
        let denom = UInt64(timebaseInfo.denom)
        if numer == denom {
            return ticks
        }
        let (product, overflow) = ticks.multipliedReportingOverflow(by: numer)
        if overflow {
            return (ticks / denom) * numer
        }
        return product / denom
    }
}

public final class LuminePipelinedSlicePlayer: @unchecked Sendable {
    private let executor: any LumineInputExecutor
    private let shouldAbort: @Sendable () -> Bool
    private let queue = DispatchQueue(label: "app.makedie.MacOver.LumineSlicePlayer", qos: .userInteractive)
    private let stateLock = NSLock()
    private let executionLock = NSLock()
    private var pendingSlices: [LuminePreparedSlice] = []
    private var nextIndex: Int = 0
    private var generation: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private var pendingAsyncTail: Task<Void, Never>?

    public var hasPendingSlices: Bool {
        stateLock.withLock {
            nextIndex < pendingSlices.count
        }
    }

    public init(
        executor: any LumineInputExecutor,
        shouldAbort: @escaping @Sendable () -> Bool
    ) {
        self.executor = executor
        self.shouldAbort = shouldAbort
    }

    deinit {
        stateLock.withLock {
            generation &+= 1
            pendingSlices.removeAll()
            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil
            pendingAsyncTail?.cancel()
            pendingAsyncTail = nil
        }
    }

    public func enqueue(_ slices: [LuminePreparedSlice]) {
        guard !slices.isEmpty else { return }
        if shouldAbort() {
            stopAndRelease()
            return
        }

        let (firstSlice, currentGen, hasMore) = stateLock.withLock { () -> (LuminePreparedSlice, UInt64, Bool) in
            generation &+= 1
            pendingSlices = slices
            nextIndex = 1
            return (slices[0], generation, slices.count > 1)
        }

        dispatchSlice(firstSlice, expectedGeneration: currentGen)

        if hasMore {
            scheduleTimer(generation: currentGen)
        } else {
            stateLock.withLock {
                guard generation == currentGen else { return }
                timer?.setEventHandler {}
                timer?.cancel()
                timer = nil
            }
        }
    }

    public func stopAndRelease() {
        let releasedGen = stateLock.withLock { () -> UInt64 in
            generation &+= 1
            pendingSlices.removeAll(keepingCapacity: true)
            nextIndex = 0
            timer?.setEventHandler {}
            timer?.cancel()
            timer = nil
            return generation
        }
        if let shmClient = executor as? LuminePlayToolsSHMClient {
            executionLock.withLock {
                let valid = stateLock.withLock { generation == releasedGen }
                guard valid else { return }
                shmClient.releaseAllInputsSync()
            }
            return
        }
        enqueueNonSHMWork(expectedGeneration: releasedGen, checkAbort: false) { exec in
            await exec.releaseAllInputs()
        }
    }

    private func enqueueNonSHMWork(
        expectedGeneration: UInt64,
        checkAbort: Bool,
        work: @escaping @Sendable (any LumineInputExecutor) async -> Void
    ) {
        let exec = executor
        stateLock.withLock {
            let prev = pendingAsyncTail
            let created = Task.detached(priority: .userInitiated) { [weak self] in
                if let prev {
                    await prev.value
                }
                if let self {
                    let valid = self.stateLock.withLock { self.generation == expectedGeneration }
                    guard valid, !checkAbort || !self.shouldAbort() else { return }
                }
                await work(exec)
            }
            pendingAsyncTail = created
        }
    }

    private func scheduleTimer(generation expectedGen: UInt64) {
        stateLock.withLock {
            guard generation == expectedGen else { return }
            timer?.setEventHandler {}
            timer?.cancel()

            let source = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            source.schedule(
                deadline: .now() + .nanoseconds(Int(LumineSliceScheduler.sliceIntervalNs)),
                repeating: .nanoseconds(Int(LumineSliceScheduler.sliceIntervalNs)),
                leeway: .milliseconds(1)
            )
            source.setEventHandler { [weak self] in
                self?.fireTimerTick(expectedGeneration: expectedGen)
            }
            timer = source
            source.resume()
        }
    }

    private func fireTimerTick(expectedGeneration: UInt64) {
        if shouldAbort() {
            stopAndRelease()
            return
        }
        let nextSlice: LuminePreparedSlice? = stateLock.withLock {
            guard generation == expectedGeneration else { return nil }
            guard nextIndex < pendingSlices.count else {
                pendingSlices.removeAll(keepingCapacity: true)
                nextIndex = 0
                timer?.setEventHandler {}
                timer?.cancel()
                timer = nil
                return nil
            }
            let slice = pendingSlices[nextIndex]
            nextIndex += 1
            if nextIndex >= pendingSlices.count {
                pendingSlices.removeAll(keepingCapacity: true)
                nextIndex = 0
                timer?.setEventHandler {}
                timer?.cancel()
                timer = nil
            }
            return slice
        }
        if let nextSlice {
            dispatchSlice(nextSlice, expectedGeneration: expectedGeneration)
        }
    }

    private func dispatchSlice(_ slice: LuminePreparedSlice, expectedGeneration: UInt64) {
        if let shmClient = executor as? LuminePlayToolsSHMClient {
            executionLock.withLock {
                let valid = stateLock.withLock { generation == expectedGeneration }
                guard valid, !shouldAbort() else { return }
                _ = try? shmClient.applySliceSync(slice)
            }
            return
        }
        let stillValid = stateLock.withLock { generation == expectedGeneration }
        guard stillValid, !shouldAbort() else { return }
        enqueueNonSHMWork(expectedGeneration: expectedGeneration, checkAbort: true) { exec in
            try? await exec.applySlice(slice)
        }
    }
}
