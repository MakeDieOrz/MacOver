//
//  Toast.swift
//  PlayTools
//

import Foundation
import UIKit

@MainActor
private final class ToastObserverBox {
    var token: NSObjectProtocol?

    func remove(from center: NotificationCenter) {
        if let existing = token {
            center.removeObserver(existing)
            token = nil
        }
    }
}

final class Toast {
    public static let internalNotificationCenter = NotificationCenter()

    @MainActor
    private static func markInternalView(_ view: UIView) {
        PlaySettings.tagInternalView(view)
    }
    public static func showOver(msg: String) {
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let parent = PTOverlayWindowHost.shared.ensureOverlayContainerView() {
                        Toast.show(message: msg, parent: parent)
                    }
                }
            }
            return
        }
        MainActor.assumeIsolated {
            if let parent = PTOverlayWindowHost.shared.ensureOverlayContainerView() {
                Toast.show(message: msg, parent: parent)
            }
        }
    }
    @MainActor static var hintView: [UIView] = []
    @MainActor private static var hintObservers: [ObjectIdentifier: ToastObserverBox] = [:]

    private static let gap: CGFloat = 40

    @MainActor
    public static func hideHint(hint: UIView) {
        hintObservers.removeValue(forKey: ObjectIdentifier(hint))?.remove(from: Toast.internalNotificationCenter)
        guard let id = hintView.firstIndex(of: hint) else { return }
        let viewsToShift = Array(hintView[..<id])
        let deltaY = hint.frame.size.height + gap
        hintView.remove(at: id)

        if !viewsToShift.isEmpty {
            UIView.animate(withDuration: 0.5, delay: 0.0, options: .curveEaseOut, animations: {
                for target in viewsToShift {
                    target.center.y -= deltaY
                }
            })
        }
        UIView.animate(withDuration: 0.5, delay: 0.0, options: .curveEaseOut, animations: {
            hint.alpha = 0.0
        }, completion: { _ in
            hint.removeFromSuperview()
            PTOverlayWindowHost.shared.hideIfEmpty()
        })
    }

    private static func getAttributedString(title: String, text: [String]) -> NSMutableAttributedString {
        var heading = title
        if !text.isEmpty {
            heading += "\n"
        }
        let txt = NSMutableAttributedString(string: text.reduce(into: heading, { result, string in
            result += string
        }))
        let headingLength = heading.utf16.count
        var messageLength = 0
        var highlight = false
        for msg in text {
            let msgLength = msg.utf16.count
            txt.addAttribute(.foregroundColor, value: highlight ? UIColor.cyan : UIColor.white,
                             range: NSRange(location: headingLength + messageLength, length: msgLength))
            highlight = !highlight
            messageLength += msgLength
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        txt.addAttribute(.paragraphStyle, value: style,
                         range: NSRange(location: 0, length: headingLength + messageLength))
        txt.addAttribute(.font, value: UIFont.systemFont(ofSize: 28, weight: .bold),
                         range: NSRange(location: 0, length: headingLength))
        txt.addAttribute(.foregroundColor, value: UIColor.white,
                         range: NSRange(location: 0, length: headingLength))
        txt.addAttribute(.font, value: UIFont.systemFont(ofSize: 28),
                         range: NSRange(location: headingLength, length: messageLength))
        return txt
    }

    public static func showHint(title: String, text: [String] = [], timeout: Double = -3,
                                notification: NSNotification.Name? = nil) {
        if !Thread.isMainThread {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    showHintOnMain(title: title, text: text, timeout: timeout, notification: notification)
                }
            }
            return
        }
        MainActor.assumeIsolated {
            showHintOnMain(title: title, text: text, timeout: timeout, notification: notification)
        }
    }

    @MainActor
    private static func showHintOnMain(title: String, text: [String] = [], timeout: Double = -3,
                                       notification: NSNotification.Name? = nil) {
        guard let parent = PTOverlayWindowHost.shared.ensureOverlayContainerView() else { return }

        // Width and height here serve as an upper limit.
        // Text would fill width first, then wrap, then fill height, then scroll
        let messageLabel = UITextView(frame: CGRect(x: 0, y: 0, width: 800, height: 800))
        messageLabel.attributedText = getAttributedString(title: title, text: text)
        messageLabel.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        messageLabel.alpha = 1.0
        messageLabel.clipsToBounds = true
        messageLabel.isUserInteractionEnabled = false
        messageLabel.frame.size = messageLabel.sizeThatFits(messageLabel.frame.size)
        messageLabel.layer.cornerCurve = CALayerCornerCurve.continuous
        messageLabel.layer.cornerRadius = messageLabel.frame.size.height / 4
        messageLabel.frame.size.width += messageLabel.layer.cornerRadius * 2
        messageLabel.center.x = parent.center.x
        messageLabel.center.y = -messageLabel.frame.size.height / 2

        // Disable editing
        messageLabel.isEditable = false
        messageLabel.isSelectable = false
        markInternalView(messageLabel)

        hintView.append(messageLabel)
        parent.addSubview(messageLabel)

        if hintView.count > 4, let firstHint = hintView.first {
            hideHint(hint: firstHint)
        }
        var life = timeout
        let center = Toast.internalNotificationCenter
        let observerBox = ToastObserverBox()
        let hintKey = ObjectIdentifier(messageLabel)
        if let note = notification {
            hintObservers[hintKey] = observerBox
            observerBox.token = center.addObserver(
                forName: note,
                object: nil,
                queue: OperationQueue.main
            ) { [weak messageLabel] _ in
                MainActor.assumeIsolated {
                    hintObservers.removeValue(forKey: hintKey)?.remove(from: center)
                    if let label = messageLabel {
                        hideHint(hint: label)
                    }
                }
            }
        } else if life < 0 {
            life = 3
        }
        if life >= 0 {
            let delay: DispatchTime = .now() + 0.5 + life
            DispatchQueue.main.asyncAfter(deadline: delay, qos: .background) { [weak messageLabel] in
                MainActor.assumeIsolated {
                    hintObservers.removeValue(forKey: hintKey)?.remove(from: center)
                    if let label = messageLabel {
                        hideHint(hint: label)
                    }
                }
            }
        }
        let shiftY = messageLabel.frame.size.height + gap
        let activeHints = hintView
        UIView.animate(withDuration: 0.5, delay: 0.0, options: .curveEaseIn, animations: {
            for view in activeHints {
                view.center.y += shiftY
            }
        })
    }

    static func cleanupLegacyUserDefaults() {
        let persistenceKeyname = "playtoolsKeymappingDisabledAt"
        let defaults = UserDefaults.standard
        if let legacyVal = defaults.object(forKey: persistenceKeyname) {
            if let legacyNum = legacyVal as? NSNumber, PlaySettings.shared.keymappingDisabledAt < 1 {
                PlaySettings.shared.keymappingDisabledAt = legacyNum.floatValue
            }
            defaults.removeObject(forKey: persistenceKeyname)
        }
    }

    static func syncKeymappingState() -> Float {
        cleanupLegacyUserDefaults()
        let lastUse = PlaySettings.shared.keymappingDisabledAt
        let thisUse: Float = lastUse < 1 ? 2 : Float(Date.timeIntervalSinceReferenceDate)
        let center = Toast.internalNotificationCenter
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let observerBox = ToastObserverBox()
                observerBox.token = center.addObserver(forName: NSNotification.Name.playtoolsCursorWillShow,
                                                       object: nil, queue: OperationQueue.main) { _ in
                    MainActor.assumeIsolated {
                        observerBox.remove(from: center)
                    }
                    PlaySettings.shared.keymappingDisabledAt = thisUse
                }
            }
        }
        return lastUse
    }

    public static func initialize() {
        let lastUse = syncKeymappingState()
        if lastUse > Float(Date.now.addingTimeInterval(-86400*14).timeIntervalSinceReferenceDate) {
            return
        }
        Toast.showHint(title: playToolsLocalizedString("hint.mouseMapping.title", value: "Mouse mapping disabled"),
                       text: [playToolsLocalizedString("hint.mouseMapping.content.before", value: "Press"),
                              " option ⌥ ",
                              playToolsLocalizedString("hint.mouseMapping.content.after",
                                                       value: "to enable mouse mapping")],
                       timeout: 10,
                       notification: NSNotification.Name.playtoolsCursorWillHide)
        let center = Toast.internalNotificationCenter
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let observerBox = ToastObserverBox()
                observerBox.token = center.addObserver(forName: NSNotification.Name.playtoolsCursorWillHide,
                                                       object: nil, queue: OperationQueue.main) { _ in
                    MainActor.assumeIsolated {
                        observerBox.remove(from: center)
                    }
                    Toast.showHint(title: playToolsLocalizedString("hint.showCursor.title", value: "Cursor locked"),
                                   text: [playToolsLocalizedString("hint.showCursor.content.before", value: "Press"),
                                          " option ⌥ ",
                                          playToolsLocalizedString("hint.showCursor.content.after",
                                                                   value: "to unlock cursor")],
                                   timeout: 10,
                                   notification: NSNotification.Name.playtoolsCursorWillShow)
                }
            }
        }
    }

    @MainActor
    private static func show(message: String, parent: UIView) {
        let toastContainer = UIView(frame: CGRect())
        markInternalView(toastContainer)
        toastContainer.backgroundColor = UIColor.black.withAlphaComponent(0.6)
        toastContainer.alpha = 0.0
        toastContainer.layer.cornerRadius = 25
        toastContainer.clipsToBounds  =  true
        toastContainer.isUserInteractionEnabled = false

        let toastLabel = UILabel(frame: CGRect())
        toastLabel.textColor = UIColor.white
        toastLabel.textAlignment = .center
        toastLabel.font = toastLabel.font.withSize(12.0)
        toastLabel.text = message
        toastLabel.clipsToBounds  =  true
        toastLabel.numberOfLines = 0

        toastContainer.addSubview(toastLabel)
        parent.addSubview(toastContainer)

        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastContainer.translatesAutoresizingMaskIntoConstraints = false

        let toastConstraint1 = NSLayoutConstraint(item: toastLabel,
                                                  attribute: .leading,
                                                  relatedBy: .equal,
                                                  toItem: toastContainer,
                                                  attribute: .leading,
                                                  multiplier: 1,
                                                  constant: 15)
        let toastConstraint2 = NSLayoutConstraint(item: toastLabel,
                                                  attribute: .trailing,
                                                  relatedBy: .equal,
                                                  toItem: toastContainer,
                                                  attribute: .trailing,
                                                  multiplier: 1,
                                                  constant: -15)
        let toastConstraint3 = NSLayoutConstraint(item: toastLabel,
                                                  attribute: .bottom,
                                                  relatedBy: .equal,
                                                  toItem: toastContainer,
                                                  attribute: .bottom,
                                                  multiplier: 1,
                                                  constant: -15)
        let toastConstraint4 = NSLayoutConstraint(item: toastLabel,
                                                  attribute: .top,
                                                  relatedBy: .equal,
                                                  toItem: toastContainer,
                                                  attribute: .top,
                                                  multiplier: 1,
                                                  constant: 15)
        toastContainer.addConstraints([toastConstraint1, toastConstraint2, toastConstraint3, toastConstraint4])

        let controllerConstraint1 = NSLayoutConstraint(item: toastContainer,
                                                       attribute: .leading,
                                                       relatedBy: .equal,
                                                       toItem: parent,
                                                       attribute: .leading,
                                                       multiplier: 1,
                                                       constant: 65)
        let controllerConstraint2 = NSLayoutConstraint(item: toastContainer,
                                                       attribute: .trailing,
                                                       relatedBy: .equal,
                                                       toItem: parent,
                                                       attribute: .trailing,
                                                       multiplier: 1,
                                                       constant: -65)
        let controllerConstraint3 = NSLayoutConstraint(item: toastContainer,
                                                       attribute: .bottom,
                                                       relatedBy: .equal,
                                                       toItem: parent,
                                                       attribute: .bottom,
                                                       multiplier: 1,
                                                       constant: -75)
        parent.addConstraints([controllerConstraint1, controllerConstraint2, controllerConstraint3])

        UIView.animate(withDuration: 0.5, delay: 0.0, options: .curveEaseIn, animations: {
            toastContainer.alpha = 1.0
        }, completion: { _ in
            UIView.animate(withDuration: 0.5, delay: 1.5, options: .curveEaseOut, animations: {
                toastContainer.alpha = 0.0
            }, completion: { _ in
                toastContainer.removeFromSuperview()
                PTOverlayWindowHost.shared.hideIfEmpty()
            })
        })
    }
}
