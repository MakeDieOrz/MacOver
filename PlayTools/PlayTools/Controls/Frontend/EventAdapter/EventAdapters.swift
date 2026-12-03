//
//  EventAdapters.swift
//  PlayTools
//
//  Created by 许沂聪 on 2023/9/15.
//

import Foundation

// This is a builder class for event adapters

public class EventAdapters {
    static let sharedKeyboardState = TouchscreenKeyboardState()
    static let sharedControllerState = TouchscreenControllerState()

    static func keyboard(controlMode: ControlModeLiteral) -> KeyboardEventAdapter {
        switch controlMode {
        case  .off, .textInput:
            return TransparentKeyboardEventAdapter()
        case .cameraRotate, .arbitraryClick:
            return TouchscreenKeyboardEventAdapter(state: sharedKeyboardState)
        case .editor:
            return EditorKeyboardEventAdapter()
        }
    }

    static func mouse(controlMode: ControlModeLiteral) -> MouseEventAdapter {
        switch controlMode {
        case .off:
            return TransparentMouseEventAdapter()
        case .textInput:
            return TouchscreenMouseEventAdapter(isTextInput: true)
        case .cameraRotate:
            return CameraControlMouseEventAdapter()
        case .arbitraryClick:
            return TouchscreenMouseEventAdapter()
        case .editor:
            return EditorMouseEventAdapter()
        }
    }

    static func controller(controlMode: ControlModeLiteral) -> ControllerEventAdapter {
        switch controlMode {
        case .off, .textInput:
            return TransparentControllerEventAdapter()
        case .cameraRotate, .arbitraryClick:
            return TouchscreenControllerEventAdapter(state: sharedControllerState)
        case .editor:
            return EditorControllerEventAdapter()
        }
    }
}
