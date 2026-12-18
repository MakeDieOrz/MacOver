import Foundation

public struct LumineActionSlice: Equatable, Sendable, Codable {
    public let tokens: [String]

    public init(tokens: [String]) {
        self.tokens = tokens
    }
}

public struct LumineParsedTurn: Equatable, Sendable {
    public let thought: String?
    public let dx: Double
    public let dy: Double
    public let wheel: Double
    public let slices: [LumineActionSlice]

    public var hasThought: Bool {
        thought != nil
    }

    public init(
        thought: String?,
        dx: Double,
        dy: Double,
        wheel: Double,
        slices: [LumineActionSlice]
    ) {
        self.thought = thought
        self.dx = dx
        self.dy = dy
        self.wheel = wheel
        self.slices = slices
    }
}

public enum LumineActionParseError: Error, LocalizedError, Equatable, Sendable {
    case forbiddenThinkTag
    case missingActionBlock
    case malformedThoughtBlock
    case unexpectedSegmentCount(Int)
    case invalidMouseDeltaSegment(String)

    public var errorDescription: String? {
        switch self {
        case .forbiddenThinkTag:
            return "Assistant output contains forbidden native '<think>' tag."
        case .missingActionBlock:
            return "Assistant output does not contain a valid '<|action_start|>...<|action_end|>' block."
        case .malformedThoughtBlock:
            return "Assistant thought tag structure is malformed."
        case .unexpectedSegmentCount(let count):
            return "Expected 7 action segments (mouse delta + 6 key slices), got \(count)."
        case .invalidMouseDeltaSegment(let raw):
            return "Invalid mouse delta segment '\(raw)'; expected 'dx dy wheel'."
        }
    }
}

public enum LumineActionParser {
    public static let expectedSliceCount = 6

    private static let thoughtStart = "<|thought_start|>"
    private static let thoughtEnd = "<|thought_end|>"
    private static let actionStart = "<|action_start|>"
    private static let actionSep = "<|action_sep|>"
    private static let actionEnd = "<|action_end|>"

    public static func parse(_ rawContent: String) throws -> LumineParsedTurn {
        if rawContent.range(of: "<think>", options: .caseInsensitive) != nil
            || rawContent.range(of: "</think>", options: .caseInsensitive) != nil {
            throw LumineActionParseError.forbiddenThinkTag
        }

        var thought: String?
        var remainder = rawContent[...]

        if let tStart = rawContent.range(of: thoughtStart) {
            guard let tEnd = rawContent.range(of: thoughtEnd, range: tStart.upperBound..<rawContent.endIndex) else {
                throw LumineActionParseError.malformedThoughtBlock
            }
            let extracted = rawContent[tStart.upperBound..<tEnd.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            thought = extracted.isEmpty ? "" : extracted
            remainder = rawContent[tEnd.upperBound...]
        } else if rawContent.contains(thoughtEnd) {
            throw LumineActionParseError.malformedThoughtBlock
        }

        guard let aStart = remainder.range(of: actionStart) else {
            throw LumineActionParseError.missingActionBlock
        }

        let afterStart = remainder[aStart.upperBound...]
        let actionBody: Substring
        if let aEnd = afterStart.range(of: actionEnd) {
            actionBody = afterStart[..<aEnd.lowerBound]
        } else {
            actionBody = afterStart
        }

        let segments = actionBody.components(separatedBy: actionSep)
        guard segments.count == expectedSliceCount + 1 else {
            throw LumineActionParseError.unexpectedSegmentCount(segments.count)
        }

        let deltaRaw = segments[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let deltaTokens = deltaRaw.split(whereSeparator: \.isWhitespace)
        guard deltaTokens.count == 3,
              let dx = Double(deltaTokens[0]),
              let dy = Double(deltaTokens[1]),
              let wheel = Double(deltaTokens[2]),
              dx.isFinite, dy.isFinite, wheel.isFinite else {
            throw LumineActionParseError.invalidMouseDeltaSegment(deltaRaw)
        }

        let slices = segments.dropFirst().map { segment in
            let tokens = segment
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            return LumineActionSlice(tokens: tokens)
        }

        let clampDelta: (Double) -> Double = { min(max($0, -10_000.0), 10_000.0) }
        return LumineParsedTurn(
            thought: thought,
            dx: clampDelta(dx),
            dy: clampDelta(dy),
            wheel: clampDelta(wheel),
            slices: slices
        )
    }
}
