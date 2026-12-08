//
//  LumineHumanTakeoverMonitor.swift
//  PlayCover
//
//  Listen-only CGEventTap human takeover detector (< 35 ms pause/release)
//  and emergency stop shortcut (Cmd+Shift+.) for Lumine 2.
//

import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import PlayCoverLumine

nonisolated enum LumineTakeoverReason: String, Sendable {
    case humanInput
    case emergencyStop
}

nonisolated enum LumineTakeoverMonitorMode: String, Sendable, Equatable {
    case emergencyStopOnly
    case fullHumanTakeover
}

nonisolated enum LumineTakeoverError: Error, LocalizedError, Sendable {
    case inputMonitoringDenied
    case eventTapCreationFailed

    var errorDescription: String? {
        switch self {
        case .inputMonitoringDenied:
            return "Input Monitoring permission is required to detect instant human takeover."
        case .eventTapCreationFailed:
            return "Unable to install global listen-only CGEventTap for takeover protection."
        }
    }
}

nonisolated final class LumineHumanTakeoverMonitor: @unchecked Sendable {
    typealias TakeoverCallback = @Sendable (LumineTakeoverReason) -> Void

    static let syntheticEventTag: Int64 = 0x4D434C55
    static let mouseMoveTakeoverThresholdPixels: CGFloat = 4.0

    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: Thread?
    private var callback: TakeoverCallback?
    private var monitorMode: LumineTakeoverMonitorMode = .emergencyStopOnly
    private var lastMousePoint: CGPoint?
    private var triggered = false

    struct EventSnapshot: Sendable {
        let userData: Int64
        let eventType: CGEventType
        let keyCode: Int64
        let flags: CGEventFlags
        let deltaFromPrevious: CGFloat
    }

    deinit {
        stop()
    }

    static func hasInputMonitoringPermission() -> Bool {
        CGPreflightListenEventAccess()
    }

    @discardableResult
    static func requestInputMonitoringPermission() -> Bool {
        CGRequestListenEventAccess()
    }

    static func evaluateTakeover(
        _ event: EventSnapshot,
        mode: LumineTakeoverMonitorMode
    ) -> LumineTakeoverReason? {
        guard event.userData != syntheticEventTag else {
            return nil
        }

        if event.eventType == .keyDown {
            let isStopChord = event.keyCode == Int64(kVK_ANSI_Period)
                && event.flags.contains(.maskCommand)
                && event.flags.contains(.maskShift)
            if isStopChord {
                return .emergencyStop
            }
            return mode == .fullHumanTakeover ? .humanInput : nil
        }

        guard mode == .fullHumanTakeover else {
            return nil
        }

        switch event.eventType {
        case .leftMouseDown, .rightMouseDown, .leftMouseDragged, .rightMouseDragged, .scrollWheel:
            return .humanInput
        case .mouseMoved:
            return event.deltaFromPrevious > mouseMoveTakeoverThresholdPixels ? .humanInput : nil
        default:
            return nil
        }
    }

    static func shouldTriggerTakeover(
        userData: Int64,
        eventType: CGEventType,
        keyCode: Int64,
        flags: CGEventFlags,
        deltaFromPrevious: CGFloat
    ) -> LumineTakeoverReason? {
        evaluateTakeover(
            EventSnapshot(
                userData: userData,
                eventType: eventType,
                keyCode: keyCode,
                flags: flags,
                deltaFromPrevious: deltaFromPrevious
            ),
            mode: .fullHumanTakeover
        )
    }

    func start(
        mode: LumineTakeoverMonitorMode = .emergencyStopOnly,
        onTakeover: @escaping TakeoverCallback
    ) throws {
        guard Self.hasInputMonitoringPermission() else {
            throw LumineTakeoverError.inputMonitoringDenied
        }

        stop()

        let maskBits: UInt64
        switch mode {
        case .emergencyStopOnly:
            maskBits = (1 << CGEventType.keyDown.rawValue)
        case .fullHumanTakeover:
            maskBits =
                (1 << CGEventType.keyDown.rawValue)
                | (1 << CGEventType.leftMouseDown.rawValue)
                | (1 << CGEventType.rightMouseDown.rawValue)
                | (1 << CGEventType.mouseMoved.rawValue)
                | (1 << CGEventType.leftMouseDragged.rawValue)
                | (1 << CGEventType.rightMouseDragged.rawValue)
                | (1 << CGEventType.scrollWheel.rawValue)
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(maskBits),
            callback: { _, type, event, userInfo in
                guard let userInfo else {
                    return Unmanaged.passUnretained(event)
                }
                let monitor = Unmanaged<LumineHumanTakeoverMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                monitor.processCGEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) else {
            throw LumineTakeoverError.eventTapCreationFailed
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        lock.withLock {
            eventTap = tap
            runLoopSource = source
            callback = onTakeover
            monitorMode = mode
            lastMousePoint = nil
            triggered = false
        }

        let readySem = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            let rl = CFRunLoopGetCurrent()
            if let source {
                CFRunLoopAddSource(rl, source, .commonModes)
            }
            CGEvent.tapEnable(tap: tap, enable: true)
            self?.lock.withLock {
                self?.tapRunLoop = rl
            }
            readySem.signal()
            CFRunLoopRun()
        }
        thread.name = "app.makedie.MacOver.LumineTakeoverTap"
        thread.qualityOfService = .userInteractive

        lock.withLock {
            tapThread = thread
        }
        thread.start()
        readySem.wait()
    }

    func stop() {
        let state: (CFMachPort?, CFRunLoopSource?, CFRunLoop?) = lock.withLock {
            let captured = (eventTap, runLoopSource, tapRunLoop)
            eventTap = nil
            runLoopSource = nil
            tapRunLoop = nil
            tapThread = nil
            callback = nil
            lastMousePoint = nil
            triggered = false
            return captured
        }

        if let tap = state.0 {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = state.1, let rl = state.2 {
            CFRunLoopRemoveSource(rl, source, .commonModes)
        }
        if let rl = state.2 {
            CFRunLoopStop(rl)
        }
    }

    private func processCGEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let tap = lock.withLock { eventTap }
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        let userData = event.getIntegerValueField(.eventSourceUserData)
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let location = event.location

        let delta: CGFloat = lock.withLock {
            guard type == .mouseMoved else {
                if type == .leftMouseDown || type == .rightMouseDown
                    || type == .leftMouseDragged || type == .rightMouseDragged {
                    lastMousePoint = location
                }
                return 0
            }
            guard let prev = lastMousePoint else {
                lastMousePoint = location
                return 0
            }
            let dist = hypot(location.x - prev.x, location.y - prev.y)
            if dist > Self.mouseMoveTakeoverThresholdPixels {
                lastMousePoint = location
            }
            return dist
        }

        let currentMode = lock.withLock { monitorMode }
        guard let reason = Self.evaluateTakeover(
            EventSnapshot(
                userData: userData,
                eventType: type,
                keyCode: keyCode,
                flags: event.flags,
                deltaFromPrevious: delta
            ),
            mode: currentMode
        ) else {
            return
        }

        let fireCallback: TakeoverCallback? = lock.withLock {
            if triggered { return nil }
            triggered = true
            return callback
        }
        fireCallback?(reason)
    }
}

#if DEBUG
/// Debug-only fallback executor that stamps `LumineHumanTakeoverMonitor.syntheticEventTag`
/// so the listen-only CGEventTap does not confuse synthetic debug events with human input.
nonisolated final class LumineCGEventExecutor: LumineInputExecutor, @unchecked Sendable {
    func setControlMode(_ mode: LumineControlMode) async throws {
        _ = mode
    }

    func applySlice(_ slice: LuminePreparedSlice) async throws {
        let source = CGEventSource(stateID: .privateState)
        if slice.dx != 0 || slice.dy != 0,
           let moveEvent = CGEvent(
               mouseEventSource: source,
               mouseType: .mouseMoved,
               mouseCursorPosition: .zero,
               mouseButton: .left
           ) {
            moveEvent.setIntegerValueField(.eventSourceUserData, value: LumineHumanTakeoverMonitor.syntheticEventTag)
            moveEvent.setDoubleValueField(.mouseEventDeltaX, value: Double(slice.dx))
            moveEvent.setDoubleValueField(.mouseEventDeltaY, value: Double(slice.dy))
            moveEvent.post(tap: .cgSessionEventTap)
        }
    }

    func releaseAllInputs() async {}

    func pollFeedback() async -> LumineGuestFeedback? { nil }
}
#endif
