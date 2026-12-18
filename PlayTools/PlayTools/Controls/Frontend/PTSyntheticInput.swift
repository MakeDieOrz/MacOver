//
//  PTSyntheticInput.swift
//  PlayTools
//
//  Lock-free 30 Hz SHM synthetic input consumer for Lumine 2 (MO-ADR-0005).
//

import CoreGraphics
import Foundation

#if targetEnvironment(macCatalyst)
@_silgen_name("pt_synthetic_input_poll_slot_bytes")
private func pt_synth_poll_slot_bytes(
    _ outBytes: UnsafeMutablePointer<UInt8>,
    _ capacity: Int
) -> Bool

@_silgen_name("pt_synthetic_input_publish_status")
private func pt_synth_publish_status(
    _ actualMode: UInt8,
    _ agentAttached: Bool,
    _ lastConsumedSeq: UInt64
)

@_silgen_name("pt_synthetic_input_is_agent_active")
private func pt_synth_is_agent_active() -> Bool
#endif

public final class PTSyntheticInput: @unchecked Sendable {
    public static let shared = PTSyntheticInput()

    private static let flagActive: UInt32 = 1 << 0
    private static let flagReleaseAll: UInt32 = 1 << 1
    private static let flagLinearCamera: UInt32 = 1 << 2
    private static let flagHasCursorPos: UInt32 = 1 << 3
    private static let flagEndCameraSwipe: UInt32 = 1 << 4
    private static let maxKeysPerSlice = 16

    public static let leftMouseButtonID = 0
    public static let rightMouseButtonID = 1
    public static let middleMouseButtonID = 2

    public static func translateHIDKeyCodeToVirtualKeyCode(_ hidCode: UInt16) -> UInt16? {
        KeyCodeNames.mapGCKeyCodeRawValueToNSEventVirtualCode[hidCode]
    }

    private let stateLock = PTUnfairLock()
    private var timer: DispatchSourceTimer?
    private var started = false
    private var attached = false
    private var isFastPolling = false
    private var idleFastPolls = 0
    private var consumedSeq: UInt64 = 0
    private var heldKeysBuffer: [UInt16] = {
        var buf: [UInt16] = []
        buf.reserveCapacity(16)
        return buf
    }()
    private var newKeysBuffer: [UInt16] = {
        var buf: [UInt16] = []
        buf.reserveCapacity(16)
        return buf
    }()
    private var slotBytes = [UInt8](repeating: 0, count: 96)
    private var heldMouseButtons: UInt8 = 0
    private var virtualCursorPoint: CGPoint?
    private var idlePollCounter = 0
    private let linearCameraSwipe = LinearAgentCameraSwipe()

    public var isAgentAttached: Bool {
        stateLock.withLock { attached }
    }

    public var shouldBlockPhysicalInput: Bool {
        #if targetEnvironment(macCatalyst)
        return pt_synth_is_agent_active()
        #else
        return stateLock.withLock { attached }
        #endif
    }

    public var lastConsumedSeq: UInt64 {
        stateLock.withLock { consumedSeq }
    }

    public static func publishCurrentControlMode(_ currentMode: ControlModeLiteral) {
        #if targetEnvironment(macCatalyst)
        let (attachedFlag, currentSeq) = shared.stateLock.withLock { (shared.attached, shared.consumedSeq) }
        pt_synth_publish_status(currentMode.syntheticWireCode, attachedFlag, currentSeq)
        #else
        _ = currentMode
        #endif
    }

    func activeVirtualCursorPoint() -> CGPoint? {
        stateLock.withLock {
            attached ? virtualCursorPoint : nil
        }
    }

    func start() {
        #if targetEnvironment(macCatalyst)
        guard !PlaySettings.shared.strictEmulationMode else { return }
        stateLock.withLock {
            guard !started else { return }
            started = true
            isFastPolling = false
            idleFastPolls = 0
            let source = DispatchSource.makeTimerSource(flags: [], queue: PlayInput.touchQueue)
            source.schedule(
                deadline: .now() + .milliseconds(25),
                repeating: .milliseconds(100),
                leeway: .milliseconds(15)
            )
            source.setEventHandler(qos: .userInteractive) { [weak self] in
                self?.pollOnTouchQueue()
            }
            timer = source
            source.activate()
        }
        #endif
    }

    private func pollOnTouchQueue() {
        #if targetEnvironment(macCatalyst)
        let activeNow = pt_synth_is_agent_active()
        let wasAttached = stateLock.withLock { attached }
        if !activeNow {
            if wasAttached {
                let slotCount = slotBytes.count
                let gotFinal = slotBytes.withUnsafeMutableBufferPointer { buf -> Bool in
                    guard let base = buf.baseAddress else { return false }
                    return pt_synth_poll_slot_bytes(base, slotCount)
                }
                let finalSeq: UInt64
                if gotFinal {
                    finalSeq = slotBytes.withUnsafeBytes {
                        $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
                    }
                } else {
                    finalSeq = stateLock.withLock { consumedSeq }
                }
                releaseAllOnTouchQueue(seq: finalSeq)
            } else {
                idlePollCounter &+= 1
                if isFastPolling {
                    idleFastPolls += 1
                    if idleFastPolls >= 32 {
                        timer?.schedule(
                            deadline: .now() + .milliseconds(100),
                            repeating: .milliseconds(100),
                            leeway: .milliseconds(15)
                        )
                        isFastPolling = false
                        idleFastPolls = 0
                    }
                }
            }
            return
        }

        if !isFastPolling {
            timer?.schedule(
                deadline: .now() + .milliseconds(8),
                repeating: .milliseconds(8),
                leeway: .milliseconds(2)
            )
            isFastPolling = true
        }
        idleFastPolls = 0

        if !wasAttached {
            enterAgentControlOnTouchQueue()
        }

        let slotCount = slotBytes.count
        let hasSlot = slotBytes.withUnsafeMutableBufferPointer { buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return pt_synth_poll_slot_bytes(base, slotCount)
        }

        guard hasSlot else {
            return
        }

        let seq = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self) }
        let flags = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self) }
        let desiredModeRaw = slotBytes[20]
        let mouseButtons = slotBytes[21]
        let keyCount = slotBytes[22]
        let rawDx = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: Float.self) }
        let rawDy = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: Float.self) }
        let rawWheel = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32, as: Float.self) }
        let rawCursorX = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 36, as: Float.self) }
        let rawCursorY = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: Float.self) }
        let rawCameraScale = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 44, as: Float.self) }
        let dx: Float = rawDx.isFinite ? rawDx : 0
        let dy: Float = rawDy.isFinite ? rawDy : 0
        let wheel: Float = rawWheel.isFinite ? rawWheel : 0
        let cursorPosValid = (flags & Self.flagHasCursorPos) != 0 && rawCursorX.isFinite && rawCursorY.isFinite
        let cameraScale: Float = (rawCameraScale.isFinite && rawCameraScale > 0) ? rawCameraScale : 1
        newKeysBuffer.removeAll(keepingCapacity: true)
        let clampedCount = min(Int(keyCount), Self.maxKeysPerSlice)
        slotBytes.withUnsafeBytes { raw in
            for idx in 0..<clampedCount {
                let hidCode = raw.loadUnaligned(fromByteOffset: 48 + idx * 2, as: UInt16.self)
                guard hidCode > 0,
                      let virtualCode = Self.translateHIDKeyCodeToVirtualKeyCode(hidCode) else {
                    continue
                }
                // Carbon virtual keycode 0 ('A') is valid, so deduplicate after translation.
                if !newKeysBuffer.contains(virtualCode) {
                    newKeysBuffer.append(virtualCode)
                }
            }
        }

        if (flags & Self.flagReleaseAll) != 0 || (flags & Self.flagActive) == 0 {
            releaseAllOnTouchQueue(seq: seq)
            return
        }

        let desiredMode = ControlModeLiteral(syntheticWireCode: desiredModeRaw)
        let currentActual = mode.current
        if currentActual != .textInput && currentActual != .editor && currentActual != desiredMode {
            mode.setSyntheticMode(desiredMode)
        }

        let (previousCursorPoint, updatedCursorPoint) = stateLock.withLock { () -> (CGPoint?, CGPoint?) in
            let prevCursor = virtualCursorPoint
            attached = true
            consumedSeq = seq
            if cursorPosValid {
                let clampedX = min(max(Double(rawCursorX), 0.0), 1.0)
                let clampedY = min(max(Double(rawCursorY), 0.0), 1.0)
                virtualCursorPoint = CGPoint(x: clampedX * Double(screen.width), y: clampedY * Double(screen.height))
            } else if desiredMode != .arbitraryClick {
                virtualCursorPoint = nil
            }
            return (prevCursor, virtualCursorPoint)
        }

        let oldKeysSnapshot = stateLock.withLock { () -> [UInt16] in
            let prev = heldKeysBuffer
            heldKeysBuffer.removeAll(keepingCapacity: true)
            heldKeysBuffer.append(contentsOf: newKeysBuffer)
            return prev
        }

        for released in oldKeysSnapshot where !newKeysBuffer.contains(released) {
            mode.dispatchSyntheticKey(keyCode: released, pressed: false)
        }
        for pressed in newKeysBuffer where !oldKeysSnapshot.contains(pressed) {
            mode.dispatchSyntheticKey(keyCode: pressed, pressed: true)
        }

        let previousButtons = stateLock.withLock { () -> UInt8 in
            let prev = heldMouseButtons
            heldMouseButtons = mouseButtons
            return prev
        }
        syncMouseButton(
            bit: 1 << 0,
            buttonID: Self.leftMouseButtonID,
            previous: previousButtons,
            current: mouseButtons
        )
        syncMouseButton(
            bit: 1 << 1,
            buttonID: Self.rightMouseButtonID,
            previous: previousButtons,
            current: mouseButtons
        )
        syncMouseButton(
            bit: 1 << 2,
            buttonID: Self.middleMouseButtonID,
            previous: previousButtons,
            current: mouseButtons
        )

        if cursorPosValid,
           (mouseButtons & ((1 << 0) | (1 << 1))) != 0,
           let prevPt = previousCursorPoint,
           let curPt = updatedCursorPoint,
           abs(curPt.x - prevPt.x) > 0.01 || abs(curPt.y - prevPt.y) > 0.01 {
            mode.dispatchSyntheticMouseMove(deltaX: curPt.x - prevPt.x, deltaY: curPt.y - prevPt.y)
        }

        if abs(wheel) > 0.0001 {
            mode.dispatchSyntheticScrollWheel(deltaY: CGFloat(wheel))
        }

        if (flags & Self.flagLinearCamera) != 0 && (dx != 0 || dy != 0) {
            linearCameraSwipe.move(deltaX: CGFloat(dx), deltaY: CGFloat(dy), scale: CGFloat(cameraScale))
        } else if (flags & Self.flagEndCameraSwipe) != 0 {
            linearCameraSwipe.end()
        }

        pt_synth_publish_status(mode.current.syntheticWireCode, true, seq)
        #endif
    }

    private func syncMouseButton(bit: UInt8, buttonID: Int, previous: UInt8, current: UInt8) {
        let wasDown = (previous & bit) != 0
        let isDown = (current & bit) != 0
        guard wasDown != isDown else { return }
        if buttonID == Self.leftMouseButtonID {
            mode.dispatchSyntheticLeftButton(pressed: isDown)
        } else {
            mode.dispatchSyntheticOtherButton(id: buttonID, pressed: isDown)
        }
    }

    private func enterAgentControlOnTouchQueue() {
        EventAdapters.sharedKeyboardState.releaseHeldKeys()
        ActionDispatcher.invalidateActions()
        linearCameraSwipe.end()
        let currentSeq = stateLock.withLock { () -> UInt64 in
            attached = true
            heldKeysBuffer.removeAll(keepingCapacity: true)
            heldMouseButtons = 0
            virtualCursorPoint = nil
            return consumedSeq
        }
        #if targetEnvironment(macCatalyst)
        pt_synth_publish_status(mode.current.syntheticWireCode, true, currentSeq)
        #else
        _ = currentSeq
        #endif
    }

    private func releaseAllOnTouchQueue(seq: UInt64) {
        let (keysToRelease, buttonsToRelease) = stateLock.withLock { () -> ([UInt16], UInt8) in
            let keys = heldKeysBuffer
            let buttons = heldMouseButtons
            heldKeysBuffer.removeAll(keepingCapacity: true)
            heldMouseButtons = 0
            attached = false
            consumedSeq = seq
            virtualCursorPoint = nil
            return (keys, buttons)
        }
        for key in keysToRelease {
            mode.dispatchSyntheticKey(keyCode: key, pressed: false)
        }
        if (buttonsToRelease & (1 << 0)) != 0 {
            mode.dispatchSyntheticLeftButton(pressed: false)
        }
        if (buttonsToRelease & (1 << 1)) != 0 {
            mode.dispatchSyntheticOtherButton(id: Self.rightMouseButtonID, pressed: false)
        }
        if (buttonsToRelease & (1 << 2)) != 0 {
            mode.dispatchSyntheticOtherButton(id: Self.middleMouseButtonID, pressed: false)
        }
        linearCameraSwipe.end()
        EventAdapters.sharedKeyboardState.releaseHeldKeys()
        ActionDispatcher.invalidateActions()
        #if targetEnvironment(macCatalyst)
        pt_synth_publish_status(mode.current.syntheticWireCode, false, seq)
        #endif
    }
}
