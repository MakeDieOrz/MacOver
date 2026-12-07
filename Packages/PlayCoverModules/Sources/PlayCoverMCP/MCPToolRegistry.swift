import Foundation

public struct MCPToolDescriptor: Equatable, Sendable, Codable {
    public let name: String
    public let description: String
    public let inputSchema: MCPJSONValue

    public init(name: String, description: String, inputSchema: MCPJSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public enum MCPToolRegistry {
    public static let maxToolsSchemaTokenBudget = 1_900

    public static let tools: [MCPToolDescriptor] = [
        MCPToolDescriptor(
            name: "macover_apps",
            description: "Manage apps/IPA.",
            inputSchema: schema(
                props: [
                    "op": enumProp(["list", "launch", "stop", "restart", "focus", "inspect_ipa"]),
                    "bundleID": strProp(),
                    "containerID": strProp(),
                    "path": strProp(),
                    "safeMode": boolProp(),
                    "debugTrace": boolProp(),
                    "enableMITM": boolProp()
                ],
                required: ["op"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_settings",
            description: "Read/patch settings.",
            inputSchema: schema(
                props: [
                    "op": enumProp(["get", "patch"]),
                    "bundleID": strProp(),
                    "keys": strArrayProp(),
                    "nonDefaultOnly": boolProp(),
                    "patch": objProp()
                ],
                required: ["op", "bundleID"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_ui_snapshot",
            description: "Read screen UI/diff.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "containerID": strProp(),
                    "interactiveOnly": boolProp(),
                    "viewportOnly": boolProp(),
                    "query": strProp(),
                    "roles": strArrayProp(),
                    "scopeRef": strProp(),
                    "maxNodes": intProp(),
                    "maxDepth": intProp(),
                    "bounds": enumProp(["none", "center", "rect"]),
                    "diff": boolProp(),
                    "sinceRev": intProp()
                ],
                required: ["bundleID"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_act",
            description: "UI tap, input, gesture, key.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "containerID": strProp(),
                    "action": enumProp([
                        "tap", "long_press", "input", "swipe", "drag", "pinch",
                        "scroll_to", "menu", "increment", "decrement",
                        "key", "shortcut", "clipboard"
                    ]),
                    "ref": strProp(),
                    "rev": intProp(),
                    "target": objProp(),
                    "x": numProp(),
                    "y": numProp(),
                    "nx": numProp(),
                    "ny": numProp(),
                    "toX": numProp(),
                    "toY": numProp(),
                    "toNx": numProp(),
                    "toNy": numProp(),
                    "text": strProp(),
                    "key": strProp(),
                    "modifiers": strArrayProp(),
                    "clipboardOp": enumProp(["get", "set"]),
                    "clear": boolProp(),
                    "durationMs": intProp(),
                    "scale": numProp(),
                    "steps": .object(["type": .string("array"), "items": .object(["type": .string("object")])]),
                    "settleMs": intProp(),
                    "observe": enumProp(["diff", "snapshot", "none"])
                ],
                required: ["bundleID"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_wait",
            description: "Wait for UI or MITM state.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "containerID": strProp(),
                    "condition": enumProp([
                        "textAppears", "textDisappears", "refExists", "networkMatch", "appReady", "uiStable"
                    ]),
                    "value": strProp(),
                    "host": strProp(),
                    "path": strProp(),
                    "status": intProp(),
                    "stableMs": intProp(),
                    "timeoutMs": intProp(),
                    "pollMs": intProp(),
                    "observe": enumProp(["diff", "snapshot", "none"])
                ],
                required: ["bundleID", "condition"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_screenshot",
            description: "Capture screen/region.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "containerID": strProp(),
                    "clipRef": strProp(),
                    "rev": intProp(),
                    "clipNorm": objProp(),
                    "maxDim": intProp(),
                    "format": enumProp(["jpeg", "png"]),
                    "quality": numProp(),
                    "overlayRefs": boolProp(),
                    "grid": boolProp()
                ],
                required: ["bundleID"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_network",
            description: "Inspect, replay, HAR, WS.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "op": enumProp(["list", "detail", "clear", "replay", "curl", "export_har", "ws_frames", "stats"]),
                    "id": strProp(),
                    "host": strProp(),
                    "path": strProp(),
                    "method": strProp(),
                    "status": intProp(),
                    "disposition": strProp(),
                    "rewrittenOnly": boolProp(),
                    "limit": intProp(),
                    "maxBodyBytes": intProp(),
                    "jsonPath": strProp(),
                    "grep": strProp(),
                    "overrides": objProp(),
                    "exportPath": strProp()
                ],
                required: ["bundleID", "op"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_network_rules",
            description: "Manage rules and rewrites.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "op": enumProp([
                        "get", "add", "remove", "set", "test",
                        "rewrites_get", "rewrites_add", "rewrites_remove", "rewrites_set"
                    ]),
                    "patterns": strArrayProp(),
                    "url": strProp(),
                    "method": strProp(),
                    "ruleID": strProp(),
                    "rewrites": .object(["type": .string("array"), "items": .object(["type": .string("object")])]),
                    "enableNetworkRules": boolProp(),
                    "networkBlockMock200": boolProp(),
                    "mitmAllHosts": boolProp(),
                    "mitmHostPatterns": strArrayProp()
                ],
                required: ["bundleID", "op"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_diagnostics",
            description: "App & runtime diagnostics.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "containerID": strProp(),
                    "sections": strArrayProp(),
                    "logLines": intProp(),
                    "logFilter": strProp()
                ],
                required: ["bundleID"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_keymap",
            description: "Manage .playmap keymaps.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "op": enumProp(["list", "get", "put", "validate"]),
                    "name": strProp(),
                    "keymap": objProp()
                ],
                required: ["bundleID", "op"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_ext",
            description: "Custom per-app commands.",
            inputSchema: schema(
                props: [
                    "op": enumProp(["list", "get", "put", "delete", "validate", "run", "capture_asset", "guide"]),
                    "bundleID": strProp(),
                    "command": strProp(),
                    "args": objProp(),
                    "confirmed": boolProp(),
                    "manifest": objProp(),
                    "assetName": strProp(),
                    "region": objProp()
                ],
                required: ["op"]
            )
        ),
        MCPToolDescriptor(
            name: "macover_cli",
            description: "Run container CLI.",
            inputSchema: schema(
                props: [
                    "args": strArrayProp(),
                    "format": enumProp(["json", "table"]),
                    "confirmed": boolProp()
                ],
                required: ["args"]
            )
        ),
        MCPToolDescriptor(
            name: "lumine_start",
            description: "Start Lumine 2 agent session.",
            inputSchema: schema(
                props: [
                    "bundleID": strProp(),
                    "endpointID": strProp(),
                    "templateID": strProp(),
                    "instruction": strProp(),
                    "confirmed": boolProp()
                ],
                required: ["bundleID"]
            )
        ),
        MCPToolDescriptor(
            name: "lumine_stop",
            description: "Stop Lumine 2 agent session.",
            inputSchema: schema(
                props: [
                    "reason": strProp()
                ],
                required: []
            )
        ),
        MCPToolDescriptor(
            name: "lumine_status",
            description: "Get Lumine 2 status.",
            inputSchema: schema(props: [:], required: [])
        )
    ]

    public static func toolsListPayload() -> MCPJSONValue {
        .object([
            "tools": .array(tools.map { tool in
                .object([
                    "name": .string(tool.name),
                    "description": .string(tool.description),
                    "inputSchema": tool.inputSchema
                ])
            })
        ])
    }

    public static func estimatedSchemaTokenCount() -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(toolsListPayload()) else {
            return Int.max
        }
        return Int(ceil(Double(data.count) / 3.5))
    }

    private static func schema(props: [String: MCPJSONValue], required: [String]) -> MCPJSONValue {
        .object([
            "type": .string("object"),
            "properties": .object(props),
            "required": .array(required.map { .string($0) })
        ])
    }

    private static func strProp() -> MCPJSONValue {
        .object(["type": .string("string")])
    }

    private static func boolProp() -> MCPJSONValue {
        .object(["type": .string("boolean")])
    }

    private static func intProp() -> MCPJSONValue {
        .object(["type": .string("integer")])
    }

    private static func numProp() -> MCPJSONValue {
        .object(["type": .string("number")])
    }

    private static func objProp() -> MCPJSONValue {
        .object(["type": .string("object")])
    }

    private static func strArrayProp() -> MCPJSONValue {
        .object([
            "type": .string("array"),
            "items": .object(["type": .string("string")])
        ])
    }

    private static func enumProp(_ values: [String]) -> MCPJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) })
        ])
    }
}
