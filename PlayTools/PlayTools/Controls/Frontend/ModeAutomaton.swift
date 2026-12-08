//
//  ModeAutomaton.swift
//  PlayTools
//
//  Created by 许沂聪 on 2023/9/17.
//

import Foundation

// This class manages control mode transitions

public class ModeAutomaton {
    private static let editorStateLock = PTUnfairLock()
    nonisolated(unsafe) private static var modeBeforeEditor: ControlModeLiteral?

    static public func onOption() -> Bool {
        if PTSyntheticInput.shared.shouldBlockPhysicalInput {
            return true
        }
        if mode == .editor || mode == .textInput {
            return false
        }
        if mode == .off {
            mode.set(.cameraRotate)

        } else if mode == .arbitraryClick && ActionDispatcher.cursorHideNecessary {
            mode.set(.cameraRotate)

        } else if mode == .cameraRotate {
            if PlaySettings.shared.noKMOnInput {
                mode.set(.arbitraryClick)
            } else {
                mode.set(.off)
            }
        }
        // Some people want option key act as touchpad-touchscreen mapper
        return false
    }

    @MainActor
    static public func onCmdK() {
        guard settings.keymapping else {
            return
        }

        let currentBeforeToggle = mode.current
        EditorController.shared.switchMode()

        if mode == .editor && !EditorController.shared.editorMode {
            ActionDispatcher.build()
            let priorMode = editorStateLock.withLock { () -> ControlModeLiteral? in
                let saved = modeBeforeEditor
                modeBeforeEditor = nil
                return saved
            }
            let fallbackMode: ControlModeLiteral = PlaySettings.shared.noKMOnInput ? .arbitraryClick : .off
            let restoredMode: ControlModeLiteral
            if !ActionDispatcher.cursorHideNecessary {
                let keepUnlocked = (priorMode == .off || priorMode == .arbitraryClick)
                restoredMode = keepUnlocked ? (priorMode ?? fallbackMode) : fallbackMode
            } else {
                switch priorMode {
                case .arbitraryClick, .off, .cameraRotate:
                    restoredMode = priorMode ?? .cameraRotate
                case .textInput:
                    restoredMode = fallbackMode
                case .editor, .none:
                    restoredMode = .cameraRotate
                }
            }
            mode.set(restoredMode)
            Toucher.writeLog(logMessage: "editor closed")
        } else if EditorController.shared.editorMode {
            if currentBeforeToggle != .editor {
                editorStateLock.withLock {
                    modeBeforeEditor = currentBeforeToggle
                }
            }
            mode.set(.editor)
            Toucher.writeLog(logMessage: "editor opened")
        }
    }

    static public func onUITextInputBeginEdit() {
        if mode == .editor {
            return
        }
        mode.set(.textInput)
    }

    static public func onUITextInputEndEdit() {
        if mode == .editor {
            return
        }
        mode.set(.arbitraryClick)
    }
}
