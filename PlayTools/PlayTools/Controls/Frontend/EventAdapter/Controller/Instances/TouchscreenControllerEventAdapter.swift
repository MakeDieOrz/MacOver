//
//  TouchscreenControllerEventAdapter.swift
//  PlayTools
//
//  Created by 许沂聪 on 2023/9/16.
//

import Foundation
import GameController

// Controller events handler when keymap is on

public final class TouchscreenControllerState: @unchecked Sendable {
    private let stateLock = PTUnfairLock()
    private var directionPadStateByProfile: [ObjectIdentifier: (x: Float, y: Float)] = [:]
    private var pressedButtonsByProfile: [ObjectIdentifier: Set<String>] = [:]
    private var activeJoysticksByProfile: [ObjectIdentifier: Set<String>] = [:]
    private var activeCursorThumbsticksByProfile: [ObjectIdentifier: Set<String>] = [:]
    private var profileIDByControllerID: [ObjectIdentifier: ObjectIdentifier] = [:]

    public init() {}

    func registerController(_ controller: GCController) {
        guard let profile = controller.extendedGamepad else { return }
        let controllerID = ObjectIdentifier(controller)
        let profileID = ObjectIdentifier(profile)
        stateLock.withLock {
            profileIDByControllerID[controllerID] = profileID
        }
    }

    func recordButton(_ name: String, pressed: Bool, profileID: ObjectIdentifier) {
        stateLock.withLock {
            if pressed {
                pressedButtonsByProfile[profileID, default: []].insert(name)
            } else {
                pressedButtonsByProfile[profileID]?.remove(name)
            }
        }
    }

    func recordJoystick(_ name: String, active: Bool, profileID: ObjectIdentifier) {
        stateLock.withLock {
            if active {
                activeJoysticksByProfile[profileID, default: []].insert(name)
            } else {
                activeJoysticksByProfile[profileID]?.remove(name)
            }
        }
    }

    func recordCursorThumbstick(_ name: String, active: Bool, profileID: ObjectIdentifier) {
        stateLock.withLock {
            if active {
                activeCursorThumbsticksByProfile[profileID, default: []].insert(name)
            } else {
                activeCursorThumbsticksByProfile[profileID]?.remove(name)
            }
        }
    }

    func updateDirectionPad(profileID: ObjectIdentifier, nextX: Float, nextY: Float) -> (x: Float, y: Float) {
        stateLock.withLock {
            let prev = directionPadStateByProfile[profileID] ?? (0, 0)
            if directionPadStateByProfile.count > 32 {
                let activeIDs = Set(
                    GCController.controllers()
                        .compactMap { $0.extendedGamepad }
                        .map(ObjectIdentifier.init)
                )
                directionPadStateByProfile = directionPadStateByProfile.filter {
                    activeIDs.contains($0.key)
                }
            }
            directionPadStateByProfile[profileID] = (nextX, nextY)
            return prev
        }
    }

    func handleControllerDisconnected(_ controller: GCController) {
        let controllerID = ObjectIdentifier(controller)
        let fallbackProfileID = controller.extendedGamepad.map(ObjectIdentifier.init)
        let result = stateLock.withLock { () -> ([String], [String], Set<String>, Bool)? in
            guard let profileID = profileIDByControllerID.removeValue(forKey: controllerID) ?? fallbackProfileID else {
                return nil
            }
            directionPadStateByProfile.removeValue(forKey: profileID)
            let buttons = Array(pressedButtonsByProfile.removeValue(forKey: profileID) ?? [])
            let joysticks = Array(activeJoysticksByProfile.removeValue(forKey: profileID) ?? [])
            let cursorKeys = activeCursorThumbsticksByProfile.removeValue(forKey: profileID) ?? []
            let remainingCursorKeys = Set(activeCursorThumbsticksByProfile.values.flatMap { $0 })
            let cursorToStop = cursorKeys.subtracting(remainingCursorKeys)
            return (buttons, joysticks, cursorToStop, true)
        }

        if let (buttons, joysticks, cursorToStop, _) = result {
            for key in cursorToStop {
                ThumbstickCursorControl.invalidate(key: key)
            }
            for key in buttons {
                _ = ActionDispatcher.dispatch(key: key, pressed: false)
            }
            for key in joysticks {
                _ = ActionDispatcher.dispatch(key: key, valueX: 0, valueY: 0)
            }
        } else if GCController.controllers().isEmpty {
            deactivate()
        }
    }

    func deactivate() {
        let (buttons, joysticks) = stateLock.withLock { () -> (Set<String>, Set<String>) in
            let heldButtons = Set(pressedButtonsByProfile.values.flatMap { $0 })
            let heldJoysticks = Set(activeJoysticksByProfile.values.flatMap { $0 })
            directionPadStateByProfile.removeAll()
            pressedButtonsByProfile.removeAll()
            activeJoysticksByProfile.removeAll()
            activeCursorThumbsticksByProfile.removeAll()
            return (heldButtons, heldJoysticks)
        }

        ThumbstickCursorControl.invalidateAll()
        for key in buttons {
            _ = ActionDispatcher.dispatch(key: key, pressed: false)
        }
        for key in joysticks {
            _ = ActionDispatcher.dispatch(key: key, valueX: 0, valueY: 0)
        }
    }
}

public final class TouchscreenControllerEventAdapter: ControllerEventAdapter, @unchecked Sendable {

    private let state: TouchscreenControllerState
    private static let controlsLock = PTUnfairLock()
    nonisolated(unsafe) static private var thumbstickCursorControl: [String: ThumbstickCursorControl] = [:]

    public init(state: TouchscreenControllerState = TouchscreenControllerState()) {
        self.state = state
    }

    public func handleValueChanged(_ profile: GCExtendedGamepad, _ element: GCControllerElement) {
        guard let name = element.aliases.first else { return }
        let profileID = ObjectIdentifier(profile)
        if let buttonElement = element as? GCControllerButtonInput {
            state.recordButton(name, pressed: buttonElement.isPressed, profileID: profileID)
            _ = ActionDispatcher.dispatch(key: name, pressed: buttonElement.isPressed)
        } else if let dpadElement = element as? GCControllerDirectionPad {
            handleDirectionPad(profile, dpadElement)
        } else {
            Toast.showOver(msg: "unrecognised controller element input happens")
        }
    }

    public func deactivate() {
        state.deactivate()
    }

    private func handleDirectionPad(_ profile: GCExtendedGamepad, _ dpad: GCControllerDirectionPad) {
        guard let name = dpad.aliases.first else { return }
        let profileID = ObjectIdentifier(profile)
        let xAxis = dpad.xAxis, yAxis = dpad.yAxis
        if name == "Direction Pad" {
            let nextX = xAxis.value
            let nextY = yAxis.value
            let previous = state.updateDirectionPad(profileID: profileID, nextX: nextX, nextY: nextY)
            if (nextX > 0) != (previous.x > 0) {
                handleValueChanged(profile, dpad.right)
            }
            if (nextX < 0) != (previous.x < 0) {
                handleValueChanged(profile, dpad.left)
            }
            if (nextY > 0) != (previous.y > 0) {
                handleValueChanged(profile, dpad.up)
            }
            if (nextY < 0) != (previous.y < 0) {
                handleValueChanged(profile, dpad.down)
            }
            return
        }
        let deltaX = xAxis.value, deltaY = yAxis.value
        let cgDx = CGFloat(deltaX)
        let cgDy = CGFloat(deltaY)
        let dispatchType = ActionDispatcher.getDispatchPriority(key: name)
        if dispatchType == nil {
            return
        } else if dispatchType == .DEFAULT {
            let isActive = deltaX != 0 || deltaY != 0
            state.recordJoystick(name, active: isActive, profileID: profileID)
            _ = ActionDispatcher.dispatch(key: name, valueX: cgDx, valueY: cgDy)
        } else {
            let velX = cgDx * 6
            let velY = cgDy * 6
            let isActive = ThumbstickCursorControl.isVectorSignificant(CGVector(dx: velX, dy: velY))
            state.recordCursorThumbstick(name, active: isActive, profileID: profileID)
            let ctrl = Self.controlsLock.withLock { () -> ThumbstickCursorControl in
                if let existing = Self.thumbstickCursorControl[name] {
                    return existing
                }
                let created = ThumbstickCursorControl(name)
                Self.thumbstickCursorControl[name] = created
                return created
            }
            ctrl.update(velocityX: velX, velocityY: velY)
        }
    }

}

final class ThumbstickCursorControl: @unchecked Sendable {
    private static let instancesLock = PTUnfairLock()
    nonisolated(unsafe) private static var activeInstances: [ThumbstickCursorControl] = []

    private let stateLock = PTUnfairLock()
    private var thumbstickVelocity: CGVector = CGVector.zero
    private var thumbstickPolling: Bool = false
    private var pollGeneration: UInt64 = 0
    private var pendingPollWorkItem: DispatchWorkItem?
    private let key: String

    init(_ key: String) {
        self.key = key
        Self.instancesLock.withLock {
            Self.activeInstances.append(self)
        }
    }

    static func invalidateAll() {
        let snapshot = instancesLock.withLock { activeInstances }
        for instance in snapshot {
            instance.reset()
        }
    }

    static func invalidate(key: String) {
        let snapshot = instancesLock.withLock { activeInstances }
        for instance in snapshot where instance.key == key {
            instance.reset()
        }
    }

    func reset() {
        let workItem = stateLock.withLock { () -> DispatchWorkItem? in
            thumbstickVelocity = .zero
            thumbstickPolling = false
            pollGeneration &+= 1
            let pending = pendingPollWorkItem
            pendingPollWorkItem = nil
            return pending
        }
        workItem?.cancel()
    }

    static func isVectorSignificant(_ vector: CGVector) -> Bool {
        return vector.dx.magnitude + vector.dy.magnitude > 0.2
    }

    public func update(velocityX: CGFloat, velocityY: CGFloat) {
        let startInfo = stateLock.withLock { () -> (UInt64, DispatchWorkItem?)? in
            self.thumbstickVelocity.dx = velocityX
            self.thumbstickVelocity.dy = velocityY
            if !thumbstickPolling {
                thumbstickPolling = true
                pollGeneration &+= 1
                let prev = pendingPollWorkItem
                pendingPollWorkItem = nil
                return (pollGeneration, prev)
            }
            return nil
        }

        if let (generation, prevWorkItem) = startInfo {
            prevWorkItem?.cancel()
            PlayInput.touchQueue.async { [weak self] in
                self?.thumbstickPoll(generation: generation)
            }
        }
    }

    private func thumbstickPoll(generation: UInt64) {
        let velocity: CGVector? = stateLock.withLock {
            guard pollGeneration == generation,
                  thumbstickPolling,
                  ThumbstickCursorControl.isVectorSignificant(thumbstickVelocity) else {
                if pollGeneration == generation {
                    thumbstickPolling = false
                    pendingPollWorkItem = nil
                }
                return nil
            }
            return thumbstickVelocity
        }
        guard let velocity else { return }

        _ = ActionDispatcher.dispatch(key: key, valueX: velocity.dx, valueY: velocity.dy)
        let workItem = DispatchWorkItem { [weak self] in
            self?.thumbstickPoll(generation: generation)
        }
        let scheduled = stateLock.withLock { () -> Bool in
            guard pollGeneration == generation, thumbstickPolling else {
                return false
            }
            pendingPollWorkItem = workItem
            return true
        }
        if scheduled {
            PlayInput.touchQueue.asyncAfter(deadline: DispatchTime.now() + 0.017, execute: workItem)
        }
    }
}
