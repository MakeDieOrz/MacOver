//
//  TouchscreenControllerEventAdapter.swift
//  PlayTools
//
//  Created by 许沂聪 on 2023/9/16.
//

import Foundation
import GameController
import QuartzCore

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

    func isButtonPressed(_ name: String, profileID: ObjectIdentifier) -> Bool {
        stateLock.withLock {
            pressedButtonsByProfile[profileID]?.contains(name) ?? false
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
            let isPressed: Bool
            if buttonElement === profile.leftTrigger || buttonElement === profile.rightTrigger {
                let wasPressed = state.isButtonPressed(name, profileID: profileID)
                isPressed = PTControllerStickShaper.triggerPressed(
                    value: buttonElement.value,
                    wasPressed: wasPressed,
                    threshold: PlaySettings.shared.controllerTriggerThreshold
                )
                if isPressed == wasPressed {
                    return
                }
            } else {
                isPressed = buttonElement.isPressed
            }
            state.recordButton(name, pressed: isPressed, profileID: profileID)
            _ = ActionDispatcher.dispatch(key: name, pressed: isPressed)
        } else if let dpadElement = element as? GCControllerDirectionPad {
            handleDirectionPad(profile, dpadElement)
        } else {
            Toast.showOver(msg: "unrecognised controller element input happens")
        }
    }

    public func deactivate() {
        ThumbstickCursorControl.invalidateAll()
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
        let settings = PlaySettings.shared
        let isLeftStick = dpad === profile.leftThumbstick
        let deadzone = CGFloat(isLeftStick ? settings.controllerLeftDeadzone : settings.controllerRightDeadzone)
        let shaped = PTControllerStickShaper.shapeAxisPair(
            x: CGFloat(xAxis.value),
            y: CGFloat(yAxis.value),
            deadzone: deadzone,
            curveRawValue: settings.controllerResponseCurve
        )
        let dispatchType = ActionDispatcher.getDispatchPriority(key: name)
        if dispatchType == nil {
            return
        } else if dispatchType == .DEFAULT {
            let isActive = shaped.dx != 0 || shaped.dy != 0
            state.recordJoystick(name, active: isActive, profileID: profileID)
            _ = ActionDispatcher.dispatch(key: name, valueX: shaped.dx, valueY: shaped.dy)
        } else {
            let isActive = ThumbstickCursorControl.isVectorSignificant(shaped)
            state.recordCursorThumbstick(name, active: isActive, profileID: profileID)
            let ctrl = Self.controlsLock.withLock { () -> ThumbstickCursorControl in
                if let existing = Self.thumbstickCursorControl[name] {
                    return existing
                }
                let created = ThumbstickCursorControl(name)
                Self.thumbstickCursorControl[name] = created
                return created
            }
            ctrl.update(shapedVector: shaped)
        }
    }

}

private final class PTDisplayLinkTarget: NSObject {
    weak var owner: ThumbstickCursorControl?

    init(owner: ThumbstickCursorControl) {
        self.owner = owner
        super.init()
    }

    @objc func handleDisplayLink(_ link: CADisplayLink) {
        owner?.displayLinkDidFire(link)
    }
}

final class ThumbstickCursorControl: @unchecked Sendable {
    private static let instancesLock = PTUnfairLock()
    nonisolated(unsafe) private static var activeInstances: [ThumbstickCursorControl] = []

    private let stateLock = PTUnfairLock()
    private var shapedVector: CGVector = .zero
    private var thumbstickPolling: Bool = false
    private var pollGeneration: UInt64 = 0
    private var pendingPollWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    private var lastDisplayTimestamp: CFTimeInterval = 0
    private var hasLastDisplayTimestamp: Bool = false
    private let key: String

    init(_ key: String) {
        self.key = key
        Self.instancesLock.withLock {
            Self.activeInstances.append(self)
        }
    }

    deinit {
        let link = displayLink
        displayLink = nil
        if let link {
            if Thread.isMainThread {
                link.invalidate()
            } else {
                DispatchQueue.main.async {
                    link.invalidate()
                }
            }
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
            shapedVector = .zero
            thumbstickPolling = false
            pollGeneration &+= 1
            hasLastDisplayTimestamp = false
            let pending = pendingPollWorkItem
            pendingPollWorkItem = nil
            return pending
        }
        workItem?.cancel()
        pauseDisplayLink()
    }

    static func isVectorSignificant(_ vector: CGVector) -> Bool {
        return hypot(vector.dx, vector.dy) > 0
    }

    public func update(shapedVector vector: CGVector) {
        let isSignificant = ThumbstickCursorControl.isVectorSignificant(vector)
        let action = stateLock.withLock {
            () -> (start: Bool, stop: Bool, generation: UInt64, prev: DispatchWorkItem?) in
            self.shapedVector = vector
            if !isSignificant {
                if thumbstickPolling {
                    thumbstickPolling = false
                    pollGeneration &+= 1
                    hasLastDisplayTimestamp = false
                    let prev = pendingPollWorkItem
                    pendingPollWorkItem = nil
                    return (false, true, pollGeneration, prev)
                }
                return (false, false, pollGeneration, nil)
            }
            if !thumbstickPolling {
                thumbstickPolling = true
                pollGeneration &+= 1
                hasLastDisplayTimestamp = false
                let prev = pendingPollWorkItem
                pendingPollWorkItem = nil
                return (true, false, pollGeneration, prev)
            }
            return (false, false, pollGeneration, nil)
        }

        if action.stop {
            action.prev?.cancel()
            pauseDisplayLink()
            return
        }

        if action.start {
            action.prev?.cancel()
            if PlaySettings.shared.controllerFrameAlignedInput {
                resumeOrStartDisplayLink(generation: action.generation)
            } else {
                PlayInput.touchQueue.async { [weak self] in
                    self?.thumbstickPoll(generation: action.generation)
                }
            }
        }
    }

    private func resumeOrStartDisplayLink(generation: UInt64) {
        let block = { [weak self] in
            guard let self else { return }
            let stillActive = self.stateLock.withLock {
                self.pollGeneration == generation && self.thumbstickPolling
            }
            guard stillActive else { return }
            if self.displayLink == nil {
                let target = PTDisplayLinkTarget(owner: self)
                let link = CADisplayLink(target: target, selector: #selector(PTDisplayLinkTarget.handleDisplayLink(_:)))
                link.add(to: .main, forMode: .common)
                self.displayLink = link
            }
            self.displayLink?.isPaused = false
        }
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func pauseDisplayLink() {
        let block = { [weak self] in
            guard let self else { return }
            let shouldPause = self.stateLock.withLock { !self.thumbstickPolling }
            if shouldPause {
                self.displayLink?.isPaused = true
            }
        }
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    fileprivate func displayLinkDidFire(_ link: CADisplayLink) {
        let tickInfo = stateLock.withLock {
            () -> (vector: CGVector, dt: CFTimeInterval, generation: UInt64)? in
            guard thumbstickPolling,
                  ThumbstickCursorControl.isVectorSignificant(shapedVector) else {
                thumbstickPolling = false
                hasLastDisplayTimestamp = false
                return nil
            }
            let frameDT = (link.targetTimestamp > link.timestamp)
                ? (link.targetTimestamp - link.timestamp)
                : (1.0 / 60.0)
            let dt: CFTimeInterval
            if hasLastDisplayTimestamp && link.timestamp > lastDisplayTimestamp {
                dt = link.timestamp - lastDisplayTimestamp
            } else {
                dt = frameDT
            }
            lastDisplayTimestamp = link.timestamp
            hasLastDisplayTimestamp = true
            return (shapedVector, dt, pollGeneration)
        }
        guard let (vector, dt, generation) = tickInfo else {
            link.isPaused = true
            return
        }
        let settings = PlaySettings.shared
        let delta = PTControllerStickShaper.cameraDelta(
            shapedVector: vector,
            deltaTimeSeconds: dt,
            sensitivityX: CGFloat(settings.controllerCameraSensitivityX),
            sensitivityY: CGFloat(settings.controllerCameraSensitivityY),
            invertY: settings.controllerInvertCameraY
        )
        guard delta.dx != 0 || delta.dy != 0 else { return }
        PlayInput.touchQueue.async { [weak self, key = self.key] in
            guard let self,
                  self.stateLock.withLock({
                      self.pollGeneration == generation && self.thumbstickPolling
                  }) else {
                return
            }
            _ = ActionDispatcher.dispatch(key: key, valueX: delta.dx, valueY: delta.dy)
        }
    }

    private func thumbstickPoll(generation: UInt64) {
        let vector: CGVector? = stateLock.withLock {
            guard pollGeneration == generation,
                  thumbstickPolling,
                  ThumbstickCursorControl.isVectorSignificant(shapedVector) else {
                if pollGeneration == generation {
                    thumbstickPolling = false
                    pendingPollWorkItem = nil
                }
                return nil
            }
            return shapedVector
        }
        guard let vector else { return }

        let settings = PlaySettings.shared
        let delta = PTControllerStickShaper.cameraDelta(
            shapedVector: vector,
            deltaTimeSeconds: 1.0 / 60.0,
            sensitivityX: CGFloat(settings.controllerCameraSensitivityX),
            sensitivityY: CGFloat(settings.controllerCameraSensitivityY),
            invertY: settings.controllerInvertCameraY
        )
        _ = ActionDispatcher.dispatch(key: key, valueX: delta.dx, valueY: delta.dy)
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
