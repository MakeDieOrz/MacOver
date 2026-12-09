import Foundation

public enum LumineHealthStatus: String, Codable, Sendable {
    case ok
    case loading
    case warming
    case degraded
}

public enum LumineCapabilities: Codable, Sendable, Equatable {
    case flags([String: Bool])
    case list([String])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let dict = try? container.decode([String: Bool].self) {
            self = .flags(dict)
        } else if let arr = try? container.decode([String].self) {
            self = .list(arr)
        } else {
            throw DecodingError.typeMismatch(
                LumineCapabilities.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected [String: Bool] or [String] for capabilities"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .flags(let dict):
            try container.encode(dict)
        case .list(let arr):
            try container.encode(arr)
        }
    }

    public func supports(_ name: String) -> Bool {
        switch self {
        case .flags(let dict):
            return dict[name] ?? false
        case .list(let arr):
            return arr.contains(name)
        }
    }
}

public struct LumineHealthResponse: Codable, Sendable, Equatable {
    public let status: LumineHealthStatus?
    public let busy: Bool?
    public let engine: String?
    public let reasoning: Bool
    public let forceThinkingSteps: Int
    public let actionWindowFrames: Int
    public let maxLen: Int
    public let reasoningHistoryRounds: Int?
    public let cachedTurns: Int?
    public let episodeTurns: Int?
    public let totalTurns: Int?
    public let reasoningRounds: Int?
    public let actionFrames: Int?
    public let stepsSinceThinking: Int?
    public let actionOnlySupported: Bool?
    public let loadingProgress: Double?
    public let modelId: String?
    public let revision: String?
    public let quant: String?
    public let protocolVersion: String?
    public let capabilities: LumineCapabilities?

    enum CodingKeys: String, CodingKey {
        case status
        case busy
        case engine
        case reasoning
        case forceThinkingSteps = "force_thinking_steps"
        case actionWindowFrames = "action_window_frames"
        case maxLen = "max_len"
        case reasoningHistoryRounds = "reasoning_history_rounds"
        case cachedTurns = "cached_turns"
        case episodeTurns = "episode_turns"
        case totalTurns = "total_turns"
        case reasoningRounds = "reasoning_rounds"
        case actionFrames = "action_frames"
        case stepsSinceThinking = "steps_since_thinking"
        case actionOnlySupported = "action_only_supported"
        case loadingProgress = "loading_progress"
        case modelId
        case revision
        case quant
        case protocolVersion
        case capabilities
    }

    public var isProtocolV1Compatible: Bool {
        guard let protocolVersion else { return true }
        return Self.isCompatibleProtocolVersion(protocolVersion, expectedMajor: 1)
    }

    public static func isCompatibleProtocolVersion(_ version: String, expectedMajor: Int) -> Bool {
        let parts = version.split(separator: ".")
        guard parts.count == 2 || parts.count == 3,
              let major = Int(parts[0]),
              Int(parts[1]) != nil else {
            return false
        }
        if parts.count == 3 && Int(parts[2]) == nil {
            return false
        }
        return major == expectedMajor
    }
}

public struct LumineResetResponse: Codable, Sendable, Equatable {
    public let status: String
    public let kvSeq: Int?
    public let cachedTurns: Int?

    enum CodingKeys: String, CodingKey {
        case status
        case kvSeq = "kv_seq"
        case cachedTurns = "cached_turns"
    }
}

public struct LumineChatCompletionOptions: Sendable, Equatable {
    public var model: String?
    public var maxTokens: Int
    public var actionOnly: Bool
    public var includeReasoningContext: Bool
    public var temperature: Double?
    public var topP: Double?

    public init(
        model: String? = nil,
        maxTokens: Int = 512,
        actionOnly: Bool = false,
        includeReasoningContext: Bool = false,
        temperature: Double? = nil,
        topP: Double? = nil
    ) {
        self.model = model
        self.maxTokens = max(1, maxTokens)
        self.actionOnly = actionOnly
        self.includeReasoningContext = includeReasoningContext
        self.temperature = temperature
        self.topP = topP
    }
}

public struct LumineChatMessage: Codable, Sendable, Equatable {
    public enum Content: Codable, Sendable, Equatable {
        case text(String)
        case parts([LumineMessagePart])

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                self = .text(str)
            } else if let array = try? container.decode([LumineMessagePart].self) {
                self = .parts(array)
            } else {
                throw DecodingError.typeMismatch(
                    Content.self,
                    DecodingError.Context(
                        codingPath: decoder.codingPath,
                        debugDescription: "Expected String or [LumineMessagePart]"
                    )
                )
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let str):
                try container.encode(str)
            case .parts(let array):
                try container.encode(array)
            }
        }
    }

    public let role: String
    public let content: Content

    public init(role: String, content: Content) {
        self.role = role
        self.content = content
    }
}

public struct LumineImageURLPayload: Codable, Sendable, Equatable {
    public let url: String
    public let detail: String?

    public init(url: String, detail: String? = nil) {
        self.url = url
        self.detail = detail
    }
}

public struct LumineMessagePart: Codable, Sendable, Equatable {
    public let type: String
    public let imageUrl: LumineImageURLPayload?
    public let turn: Int?
    public let bytes: Int?

    enum CodingKeys: String, CodingKey {
        case type
        case imageUrl = "image_url"
        case turn
        case bytes
    }

    public init(imageURL: LumineImageURLPayload) {
        self.type = "image_url"
        self.imageUrl = imageURL
        self.turn = nil
        self.bytes = nil
    }
}

public enum LumineSASHValidationError: Error, LocalizedError, Equatable, Sendable {
    case emptySystemPrompt
    case invalidImageDataURI
    case invalidMessageCount(Int)

    public var errorDescription: String? {
        switch self {
        case .emptySystemPrompt:
            return "SASH system prompt must be non-empty."
        case .invalidImageDataURI:
            return "SASH user message must contain a valid base64 image data URI with zero text."
        case .invalidMessageCount(let count):
            return "SASH chat completion request must contain exactly 2 messages; got \(count)."
        }
    }
}

public struct LumineChatCompletionRequest: Codable, Sendable, Equatable {
    public let model: String?
    public let messages: [LumineChatMessage]
    public let maxTokens: Int
    public let stream: Bool
    public let actionOnly: Bool
    public let includeReasoningContext: Bool
    public let temperature: Double?
    public let topP: Double?

    enum CodingKeys: String, CodingKey {
        case model
        case messages
        case maxTokens = "max_tokens"
        case stream
        case actionOnly = "action_only"
        case includeReasoningContext = "include_reasoning_context"
        case temperature
        case topP = "top_p"
    }

    public init(
        systemPrompt: String,
        imageDataURI: String,
        detail: String? = nil,
        options: LumineChatCompletionOptions = LumineChatCompletionOptions()
    ) throws {
        guard !systemPrompt.isEmpty else {
            throw LumineSASHValidationError.emptySystemPrompt
        }
        guard Self.isValidImageDataURI(imageDataURI) else {
            throw LumineSASHValidationError.invalidImageDataURI
        }
        self.model = options.model
        self.messages = [
            LumineChatMessage(role: "system", content: .text(systemPrompt)),
            LumineChatMessage(
                role: "user",
                content: .parts([
                    LumineMessagePart(imageURL: LumineImageURLPayload(url: imageDataURI, detail: detail))
                ])
            )
        ]
        self.maxTokens = max(1, options.maxTokens)
        self.stream = false
        self.actionOnly = options.actionOnly
        self.includeReasoningContext = options.includeReasoningContext
        self.temperature = options.temperature
        self.topP = options.topP
    }

    public static func isValidImageDataURI(_ uri: String) -> Bool {
        guard uri.hasPrefix("data:image/"),
              let commaIdx = uri.firstIndex(of: ",") else {
            return false
        }
        let header = uri[..<commaIdx]
        let payload = uri[uri.index(after: commaIdx)...]
        return header.hasSuffix(";base64") && !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

public struct LumineDecoderPolicy: Codable, Sendable, Equatable {
    public let protocolVersion: String
    public let actionOnlyRequested: Bool
    public let actionOnlyEffective: Bool
    public let openingMarker: String
    public let reasoningTokensGenerated: Int

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case actionOnlyRequested = "action_only_requested"
        case actionOnlyEffective = "action_only_effective"
        case openingMarker = "opening_marker"
        case reasoningTokensGenerated = "reasoning_tokens_generated"
    }
}

public struct LumineReasoningContext: Codable, Sendable, Equatable {
    public let history: [[LumineChatMessage]]
    public let reasoningHistoryRounds: Int
    public let actionFramesBeforeCurrent: Int
    public let actionWindowFrames: Int

    enum CodingKeys: String, CodingKey {
        case history
        case reasoningHistoryRounds = "reasoning_history_rounds"
        case actionFramesBeforeCurrent = "action_frames_before_current"
        case actionWindowFrames = "action_window_frames"
    }
}

public struct LumineCompletionUsage: Codable, Sendable, Equatable {
    public let promptTokens: Int
    public let completionTokens: Int
    public let totalTokens: Int

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case totalTokens = "total_tokens"
    }
}

public struct LumineAssistantMessage: Codable, Sendable, Equatable {
    public let role: String
    public let content: String
}

public struct LumineCompletionChoice: Codable, Sendable, Equatable {
    public let index: Int
    public let message: LumineAssistantMessage
    public let finishReason: String

    enum CodingKeys: String, CodingKey {
        case index
        case message
        case finishReason = "finish_reason"
    }
}

public struct LumineChatCompletionResponse: Codable, Sendable, Equatable {
    public let id: String
    public let object: String
    public let created: Int
    public let model: String
    public let choices: [LumineCompletionChoice]
    public let usage: LumineCompletionUsage
    public let reasoningContext: LumineReasoningContext?
    public let decoderPolicy: LumineDecoderPolicy?
    public let stopTokenId: Int?
    public let latencyMs: Double?
    public let gpuWallMs: Double?

    enum CodingKeys: String, CodingKey {
        case id
        case object
        case created
        case model
        case choices
        case usage
        case reasoningContext = "reasoning_context"
        case decoderPolicy = "decoder_policy"
        case stopTokenId = "stop_token_id"
        case latencyMs = "_latency_ms"
        case gpuWallMs = "_gpu_wall_ms"
    }
}

public struct LumineErrorDetail: Codable, Sendable, Equatable {
    public enum Code: Codable, Sendable, Equatable {
        case string(String)
        case integer(Int)

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let str = try? container.decode(String.self) {
                self = .string(str)
            } else if let intVal = try? container.decode(Int.self) {
                self = .integer(intVal)
            } else {
                throw DecodingError.typeMismatch(
                    Code.self,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected String or Int")
                )
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let str):
                try container.encode(str)
            case .integer(let intVal):
                try container.encode(intVal)
            }
        }

        public var stringValue: String {
            switch self {
            case .string(let s): return s
            case .integer(let i): return String(i)
            }
        }
    }

    public let message: String?
    public let type: String?
    public let code: Code?
}

public struct LumineErrorResponse: Codable, Sendable, Equatable {
    public let detail: String?
    public let error: LumineErrorDetail?

    public var effectiveMessage: String {
        error?.message ?? detail ?? "Unknown Lumine server error"
    }

    public var isActionOnlyViolation: Bool {
        if let code = error?.code?.stringValue.lowercased(),
           code.contains("action_only_violation") {
            return true
        }
        let lower = effectiveMessage.lowercased()
        return lower.contains("action_only") && (lower.contains("reset") || lower.contains("reasoning"))
    }
}

public struct LumineHandshakeReady: Codable, Sendable, Equatable {
    public let ready: Bool
    public let port: Int?
    public let unixSocket: String?
    public let protocolVersion: String
    public let pid: Int32

    public var isValid: Bool {
        guard ready, pid >= 1,
              LumineHealthResponse.isCompatibleProtocolVersion(protocolVersion, expectedMajor: 1) else {
            return false
        }
        switch (port, unixSocket) {
        case (.some(let p), .none):
            return p >= 1 && p <= 65535
        case (.none, .some(let sock)):
            return !sock.isEmpty
        default:
            return false
        }
    }
}

public struct LumineStderrEvent: Codable, Sendable, Equatable {
    public let ts: String
    public let level: String
    public let event: String
    public let turn: Int?
    public let latencyMs: Double?
    public let state: String?
    public let pid: Int32?
    public let progress: Double?
    public let reason: String?
    public let code: LumineErrorDetail.Code?
    public let message: String?
    public let detail: String?
    public let exitCode: Int32?

    enum CodingKeys: String, CodingKey {
        case ts
        case level
        case event
        case turn
        case latencyMs
        case state
        case pid
        case progress
        case reason
        case code
        case message
        case detail
        case exitCode
    }

    public init(
        ts: String,
        level: String,
        event: String,
        turn: Int? = nil,
        latencyMs: Double? = nil,
        state: String? = nil,
        pid: Int32? = nil,
        progress: Double? = nil,
        reason: String? = nil,
        code: LumineErrorDetail.Code? = nil,
        message: String? = nil,
        detail: String? = nil,
        exitCode: Int32? = nil
    ) {
        self.ts = ts
        self.level = level
        self.event = event
        self.turn = turn
        self.latencyMs = latencyMs
        self.state = state
        self.pid = pid
        self.progress = progress
        self.reason = reason
        self.code = code
        self.message = message
        self.detail = detail
        self.exitCode = exitCode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let tsString = try? container.decode(String.self, forKey: .ts) {
            self.ts = tsString
        } else {
            let tsEpoch = try container.decode(Double.self, forKey: .ts)
            self.ts = String(tsEpoch)
        }
        self.level = try container.decode(String.self, forKey: .level)
        self.event = try container.decode(String.self, forKey: .event)
        self.turn = try container.decodeIfPresent(Int.self, forKey: .turn)
        self.latencyMs = try container.decodeIfPresent(Double.self, forKey: .latencyMs)
        self.state = try container.decodeIfPresent(String.self, forKey: .state)
        self.pid = try container.decodeIfPresent(Int32.self, forKey: .pid)
        self.progress = try container.decodeIfPresent(Double.self, forKey: .progress)
        self.reason = try container.decodeIfPresent(String.self, forKey: .reason)
        self.code = try container.decodeIfPresent(LumineErrorDetail.Code.self, forKey: .code)
        self.message = try container.decodeIfPresent(String.self, forKey: .message)
        self.detail = try container.decodeIfPresent(String.self, forKey: .detail)
        self.exitCode = try container.decodeIfPresent(Int32.self, forKey: .exitCode)
    }
}

public enum LumineExitCode: Int32, Sendable, Equatable {
    case normalExit = 0
    case genericFailure = 1
    case invalidArgumentsOrContractMismatch = 2
    case modelVerificationFailed = 3
    case metallibSelfCheckFailed = 4
    case memoryPrecheckFailedOrOOM = 5
    case unrecoverableEngineError = 6

    public var isRetryable: Bool {
        switch self {
        case .genericFailure, .unrecoverableEngineError:
            return true
        case .normalExit, .invalidArgumentsOrContractMismatch, .modelVerificationFailed,
             .metallibSelfCheckFailed, .memoryPrecheckFailedOrOOM:
            return false
        }
    }

    public init(rawStatus: Int32) {
        self = LumineExitCode(rawValue: rawStatus) ?? .genericFailure
    }
}
