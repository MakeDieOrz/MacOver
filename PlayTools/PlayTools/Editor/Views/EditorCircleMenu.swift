//
//  DragElementsView.swift.swift
//  PlayTools
//

import Foundation
import UIKit

@MainActor
final class EditorCircleMenu: CircleMenuDelegate {

    static let shared = EditorCircleMenu()

    private var menu: CircleMenu?

    public func add(_ location: CGPoint) {
        if menu != nil {
            hide()
        }
        guard let containerView = EditorController.shared.editorWindow?.rootViewController?.view
            ?? PTOverlayWindowHost.shared.ensureOverlayContainerView() else { return }
        let createdMenu = CircleMenu(
            frame: CGRect(x: 0, y: 0, width: 50, height: 50),
            normalIcon: "xmark.circle.fill",
            selectedIcon: "xmark.circle.fill",
            buttonsCount: 3,
            duration: 0.25,
            distance: 80)
        createdMenu.delegate = self
        createdMenu.center = location
        createdMenu.layer.cornerRadius = createdMenu.frame.size.width / 2
        createdMenu.backgroundColor = UIColor.black
        PlaySettings.tagInternalView(createdMenu)
        containerView.addSubview(createdMenu)
        menu = createdMenu
        createdMenu.onTap()
    }

    public func hide() {
        if self.menu != nil {
            self.menu?.removeFromSuperview()
            self.menu = nil
        }
    }

    public func hideWithAnimation() {
        guard let expectedMenu = self.menu else { return }
        PlayCover.delay(0.25) { [weak self, weak expectedMenu] in
            guard let self, let expectedMenu, self.menu === expectedMenu else { return }
            self.hide()
        }
    }

    func circleMenu(_: CircleMenu, buttonWillSelected btn: UIButton, atIndex: Int) {
        guard let menu, let globalPoint = menu.superview?.convert(menu.center, to: nil) else {
            hideWithAnimation()
            return
        }
        switch atIndex {
        case 0:
            EditorController.shared.addButton(globalPoint)
        case 1:
            EditorController.shared.addJoystick(globalPoint)
        case 2:
            EditorController.shared.addMouseArea(globalPoint)
        default:
            Toast.showHint(title: "item \(atIndex) is not recognizable")
//            EditorController.shared.addMouseJoystick(globalPoint)
        }
        hideWithAnimation()
    }

    func circleMenu(_: CircleMenu, willDisplay button: UIButton, atIndex: Int) {
        button.backgroundColor = UIColor.black
        button.setImage(UIImage(systemName: items[atIndex]), for: .normal)
        let highlightedImage = UIImage(named: items[atIndex])?.withRenderingMode(.alwaysTemplate)
        button.setImage(highlightedImage, for: .highlighted)
        button.tintColor = UIColor.white
    }

    private let items: [String] = [
          "circle.circle",
          "dpad",
//          "arrow.up.and.down.and.arrow.left.and.right",
//          "rb.rectangle.roundedbottom.fill",
//          "lb.rectangle.roundedbottom",
          "computermouse"
      ]
}
