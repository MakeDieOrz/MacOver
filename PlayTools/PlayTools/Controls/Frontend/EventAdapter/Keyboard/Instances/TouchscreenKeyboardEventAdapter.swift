//
//  TouchscreenKeyboardEventAdapter.swift
//  PlayTools
//
//  Created by 许沂聪 on 2023/9/16.
//

import Foundation

// Keyboard events handler when keyboard mapping is on

public final class TouchscreenKeyboardState: @unchecked Sendable {
    private let stateLock = PTUnfairLock()
    private var modifiedKeys: [UInt16] = []
    private var pressedKeyNames: [UInt16: String] = [:]

    public init() {}

    func handleKey(keycode: UInt16, pressed: Bool, isRepeat: Bool, ctrlModified: Bool) -> Bool {
        if isRepeat {
            // eat, eat, eat!
            return true
        }

        let baseName = KeyCodeNames.virtualCodes[keycode] ?? "Btn"

        if keycode == 59 || keycode == 62 {
            if pressed {
                stateLock.withLock {
                    pressedKeyNames[keycode] = baseName
                }
                return ActionDispatcher.dispatch(key: baseName, pressed: true)
            }

            let (keysToRelease, ctrlName) = stateLock.withLock { () -> ([UInt16], String?) in
                let keys = modifiedKeys
                modifiedKeys.removeAll()
                for key in keys {
                    pressedKeyNames.removeValue(forKey: key)
                }
                let ctrl = pressedKeyNames.removeValue(forKey: keycode)
                return (keys, ctrl)
            }
            for key in keysToRelease {
                let modName = "⌃" + (KeyCodeNames.virtualCodes[key] ?? "Btn")
                _ = ActionDispatcher.dispatch(key: modName, pressed: false)
            }
            return ActionDispatcher.dispatch(key: ctrlName ?? baseName, pressed: false)
        }

        if pressed {
            let resolvedName = ctrlModified ? ("⌃" + baseName) : baseName
            stateLock.withLock {
                if ctrlModified && !modifiedKeys.contains(keycode) {
                    modifiedKeys.append(keycode)
                }
                pressedKeyNames[keycode] = resolvedName
            }
            return ActionDispatcher.dispatch(key: resolvedName, pressed: true)
        }

        let dispatchName = stateLock.withLock { () -> String in
            let wasModified = modifiedKeys.contains(keycode)
            if wasModified {
                modifiedKeys.removeAll { $0 == keycode }
            }
            let tracked = pressedKeyNames.removeValue(forKey: keycode)
            return wasModified ? ("⌃" + baseName) : (tracked ?? baseName)
        }
        return ActionDispatcher.dispatch(key: dispatchName, pressed: false)
    }

    func releaseHeldKeys() {
        let (heldNames, staleModified) = stateLock.withLock { () -> ([String], [UInt16]) in
            let names = Array(pressedKeyNames.values)
            let stale = modifiedKeys
            pressedKeyNames.removeAll()
            modifiedKeys.removeAll()
            return (names, stale)
        }
        var released = Set<String>()
        for keyName in heldNames where released.insert(keyName).inserted {
            _ = ActionDispatcher.dispatch(key: keyName, pressed: false)
        }
        for keycode in staleModified {
            let modName = "⌃" + (KeyCodeNames.virtualCodes[keycode] ?? "Btn")
            if released.insert(modName).inserted {
                _ = ActionDispatcher.dispatch(key: modName, pressed: false)
            }
        }
    }
}

public class TouchscreenKeyboardEventAdapter: KeyboardEventAdapter {
    private let state: TouchscreenKeyboardState

    public init(state: TouchscreenKeyboardState = TouchscreenKeyboardState()) {
        self.state = state
    }

    public func handleKey(keycode: UInt16, pressed: Bool, isRepeat: Bool, ctrlModified: Bool) -> Bool {
        state.handleKey(keycode: keycode, pressed: pressed, isRepeat: isRepeat, ctrlModified: ctrlModified)
    }

    public func deactivate() {
        state.releaseHeldKeys()
    }
}
