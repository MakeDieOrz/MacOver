//
//  NetworkRewriteRule.swift
//  PlayCover
//

import Foundation

public enum NetworkRewritePhase: String, Codable, CaseIterable, Equatable, Sendable {
    case request
    case response
}

public enum NetworkFaultKind: Codable, Equatable, Sendable {
    case dropConnection
    case httpStatus(Int)
}

public struct JSONBodyPatchOp: Codable, Equatable, Sendable {
    public enum Operation: String, Codable, CaseIterable, Equatable, Sendable {
        case set
        case remove
    }

    public var op: Operation
    public var path: String
    public var valueJSON: String?

    public init(op: Operation, path: String, valueJSON: String? = nil) {
        self.op = op
        self.path = path
        self.valueJSON = valueJSON
    }
}

public struct NetworkRewriteMatcher: Codable, Equatable, Sendable {
    public var urlPattern: String
    public var methods: [String]
    public var statusCodes: [Int]

    public init(urlPattern: String = "", methods: [String] = [], statusCodes: [Int] = []) {
        self.urlPattern = urlPattern
        self.methods = methods
        self.statusCodes = statusCodes
    }
}

public enum NetworkRewriteAction: Codable, Equatable, Sendable {
    case mockResponse(statusCode: Int, headers: [String: String], body: String, bodyIsBase64: Bool, delayMs: Int)
    case redirect(targetURL: String, statusCode: Int)
    case mapRemote(targetScheme: String?, targetHost: String, targetPort: Int?, targetPathPrefix: String?)
    case modifyHeaders(phase: NetworkRewritePhase, set: [String: String], remove: [String])
    case replaceBody(phase: NetworkRewritePhase, find: String, replace: String, isRegex: Bool)
    case jsonPatchBody(phase: NetworkRewritePhase, operations: [JSONBodyPatchOp])
    case delay(milliseconds: Int)
    case fault(kind: NetworkFaultKind)

    public var actionTypeTag: String {
        switch self {
        case .mockResponse: return "mockResponse"
        case .redirect: return "redirect"
        case .mapRemote: return "mapRemote"
        case .modifyHeaders: return "modifyHeaders"
        case .replaceBody: return "replaceBody"
        case .jsonPatchBody: return "jsonPatchBody"
        case .delay: return "delay"
        case .fault: return "fault"
        }
    }
}

public struct NetworkRewriteRule: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var matcher: NetworkRewriteMatcher
    public var action: NetworkRewriteAction

    public init(
        id: UUID = UUID(),
        name: String,
        enabled: Bool = true,
        matcher: NetworkRewriteMatcher = NetworkRewriteMatcher(),
        action: NetworkRewriteAction
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.matcher = matcher
        self.action = action
    }
}
