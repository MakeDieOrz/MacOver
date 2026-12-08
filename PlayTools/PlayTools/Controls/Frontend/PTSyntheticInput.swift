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

    private let stateLock = PTUnfairLock()
    private var timer: DispatchSourceTimer?
    private var started = false
    private var attached = false
    private var consumedSeq: UInt64 = 0
    private var heldKeyCodes: Set<UInt16> = []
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
        stateLock.withLock {
            guard !started else { return }
            started = true
            let source = DispatchSource.makeTimerSource(flags: [], queue: PlayInput.touchQueue)
            source.schedule(deadline: .now() + .milliseconds(25), repeating: .milliseconds(8), leeway: .milliseconds(2))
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
                var releaseSlot = [UInt8](repeating: 0, count: 96)
                let slotCount = releaseSlot.count
                let gotFinal = releaseSlot.withUnsafeMutableBufferPointer { buf -> Bool in
                    guard let base = buf.baseAddress else { return false }
                    return pt_synth_poll_slot_bytes(base, slotCount)
                }
                let finalSeq: UInt64
                if gotFinal {
                    finalSeq = releaseSlot.withUnsafeBytes {
                        $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
                    }
                } else {
                    finalSeq = stateLock.withLock { consumedSeq }
                }
                releaseAllOnTouchQueue(seq: finalSeq)
            } else {
                idlePollCounter &+= 1
            }
            return
        }

        if !wasAttached {
            enterAgentControlOnTouchQueue()
        }

        var slotBytes = [UInt8](repeating: 0, count: 96)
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
        let dx = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: Float.self) }
        let dy = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: Float.self) }
        let wheel = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 32, as: Float.self) }
        let cursorX = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 36, as: Float.self) }
        let cursorY = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: Float.self) }
        let cameraScale = slotBytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 44, as: Float.self) }
        var keyCodes: [UInt16] = []
        let clampedCount = min(Int(keyCount), Self.maxKeysPerSlice)
        keyCodes.reserveCapacity(clampedCount)
        slotBytes.withUnsafeBytes { raw in
            for idx in 0..<clampedCount {
                keyCodes.append(raw.loadUnaligned(fromByteOffset: 48 + idx * 2, as: UInt16.self))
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

        if (flags & Self.flagHasCursorPos) != 0 {
            let clampedX = min(max(Double(cursorX), 0.0), 1.0)
            let clampedY = min(max(Double(cursorY), 0.0), 1.0)
            let point = CGPoint(x: clampedX * Double(screen.width), y: clampedY * Double(screen.height))
            stateLock.withLock {
                attached = true
                consumedSeq = seq
                virtualCursorPoint = point
            }
        } else {
            stateLock.withLock {
                attached = true
                consumedSeq = seq
                if desiredMode != .arbitraryClick {
                    virtualCursorPoint = nil
                }
            }
        }

        let newKeys = Set(keyCodes.prefix(min(Int(keyCount), Self.maxKeysPerSlice)).filter { $0 > 0 })
        let previousKeys = stateLock.withLock { () -> Set<UInt16> in
            let prev = heldKeyCodes
            heldKeyCodes = newKeys
            return prev
        }

        for released in previousKeys.subtracting(newKeys) {
            mode.dispatchSyntheticKey(keyCode: released, pressed: false)
        }
        for pressed in newKeys.subtracting(previousKeys) {
            mode.dispatchSyntheticKey(keyCode: pressed, pressed: true)
        }

        let previousButtons = stateLock.withLock { () -> UInt8 in
            let prev = heldMouseButtons
            heldMouseButtons = mouseButtons
            return prev
        }
        syncMouseButton(bit: 1 << 0, buttonID: -1, previous: previousButtons, current: mouseButtons)
        syncMouseButton(bit: 1 << 1, buttonID: -2, previous: previousButtons, current: mouseButtons)
        syncMouseButton(bit: 1 << 2, buttonID: -3, previous: previousButtons, current: mouseButtons)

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
        if buttonID == -1 {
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
            heldKeyCodes = []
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
        let (keysToRelease, buttonsToRelease) = stateLock.withLock { () -> (Set<UInt16>, UInt8) in
            let keys = heldKeyCodes
            let buttons = heldMouseButtons
            heldKeyCodes = []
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
            mode.dispatchSyntheticOtherButton(id: -2, pressed: false)
        }
        if (buttonsToRelease & (1 << 2)) != 0 {
            mode.dispatchSyntheticOtherButton(id: -3, pressed: false)
        }
        linearCameraSwipe.end()
        EventAdapters.sharedKeyboardState.releaseHeldKeys()
        ActionDispatcher.invalidateActions()
        #if targetEnvironment(macCatalyst)
        pt_synth_publish_status(mode.current.syntheticWireCode, false, seq)
        #endif
    }
}
