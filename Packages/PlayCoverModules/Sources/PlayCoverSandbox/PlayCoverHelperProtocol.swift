import Foundation

@objc public protocol PlayCoverHelperProtocol {
    func repairContainerPermissions(at path: String, completion: @escaping (NSError?) -> Void)
    func manageTCCPermissions(for bundleID: String, reset: Bool, completion: @escaping (NSError?) -> Void)
}

public enum PrivilegeEscalationTrack: Equatable, Sendable {
    case xpcHelper
    case appleScriptGUI
}
