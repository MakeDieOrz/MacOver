//
//  MCCoverfileParser.swift
//  MacOverVPhone
//

import Foundation

public enum MCCoverfileInstruction: Equatable, Sendable {
    case from(image: String)
    case device(model: String)
    case resources(cpu: Int?, memoryMB: Int?, diskGB: Int?)
    case caTrust(relativePath: String)
    case ipa(relativePath: String)
    case copy(relativeSource: String, guestDestination: String)
    case setting(domain: String, key: String, value: String)
    case run(command: String)
    case label(pairs: [String: String])
    case entrypointApp(bundleID: String)

    public var canonicalText: String {
        switch self {
        case let .from(image):
            return "FROM \(image)"
        case let .device(model):
            return "DEVICE \(model)"
        case let .resources(cpu, memoryMB, diskGB):
            return "RESOURCES cpu=\(cpu ?? -1) memory=\(memoryMB ?? -1) disk=\(diskGB ?? -1)"
        case let .caTrust(relativePath):
            return "CA_TRUST \(relativePath)"
        case let .ipa(relativePath):
            return "IPA \(relativePath)"
        case let .copy(src, dst):
            return "COPY \(src) \(dst)"
        case let .setting(domain, key, value):
            return "SETTING \(domain) \(key) \(value)"
        case let .run(command):
            return "RUN \(command)"
        case let .label(pairs):
            let sorted = pairs.keys.sorted().map { "\($0)=\(pairs[$0] ?? "")" }.joined(separator: " ")
            return "LABEL \(sorted)"
        case let .entrypointApp(bundleID):
            return "ENTRYPOINT_APP \(bundleID)"
        }
    }

    public var referencedContextPaths: [String] {
        switch self {
        case let .caTrust(path), let .ipa(path):
            return [path]
        case let .copy(src, _):
            return [src]
        default:
            return []
        }
    }
}

public struct MCCoverfileStep: Equatable, Sendable {
    public let lineNumber: Int
    public let instruction: MCCoverfileInstruction

    public init(lineNumber: Int, instruction: MCCoverfileInstruction) {
        self.lineNumber = lineNumber
        self.instruction = instruction
    }
}

public struct MCCoverfile: Equatable, Sendable {
    public let baseImage: String
    public let deviceModel: String?
    public let cpu: Int?
    public let memoryMB: Int?
    public let diskGB: Int?
    public let labels: [String: String]
    public let entrypointApp: String?
    public let steps: [MCCoverfileStep]

    public init(
        baseImage: String,
        deviceModel: String?,
        cpu: Int?,
        memoryMB: Int?,
        diskGB: Int?,
        labels: [String: String],
        entrypointApp: String?,
        steps: [MCCoverfileStep]
    ) {
        self.baseImage = baseImage
        self.deviceModel = deviceModel
        self.cpu = cpu
        self.memoryMB = memoryMB
        self.diskGB = diskGB
        self.labels = labels
        self.entrypointApp = entrypointApp
        self.steps = steps
    }
}

public enum MCCoverfileParser {
    public static func parse(contents: String, contextDirectory: URL? = nil) throws -> MCCoverfile {
        let logicalLines = joinLogicalLines(from: contents)
        guard !logicalLines.isEmpty else {
            throw MCRuntimeError.invalidCoverfile(line: 1, message: "Coverfile is empty.")
        }

        var baseImage: String?
        var deviceModel: String?
        var cpu: Int?
        var memoryMB: Int?
        var diskGB: Int?
        var labels: [String: String] = [:]
        var entrypointApp: String?
        var steps: [MCCoverfileStep] = []

        for (index, entry) in logicalLines.enumerated() {
            let lineNum = entry.lineNumber
            let trimmedLine = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }
            let rawFirstWord = trimmedLine
                .split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
                .first
                .map(String.init)
            let rawDirective = rawFirstWord?.uppercased() ?? ""
            let restText = dropFirstWord(from: trimmedLine)

            if index == 0 && rawDirective != "FROM" {
                throw MCRuntimeError.invalidCoverfile(
                    line: lineNum,
                    message: "First instruction in Coverfile must be FROM."
                )
            }

            if rawDirective == "RUN" {
                guard !restText.isEmpty else {
                    throw MCRuntimeError.invalidCoverfile(line: lineNum, message: "RUN command cannot be empty.")
                }
                steps.append(MCCoverfileStep(lineNumber: lineNum, instruction: .run(command: restText)))
                continue
            }

            let tokens = try tokenize(entry.text, lineNumber: lineNum)
            guard let directive = tokens.first?.uppercased() else { continue }

            let instruction: MCCoverfileInstruction
            switch directive {
            case "FROM":
                guard tokens.count == 2 else {
                    throw MCRuntimeError.invalidCoverfile(
                        line: lineNum,
                        message: "FROM requires exactly 1 image argument."
                    )
                }
                guard baseImage == nil else {
                    throw MCRuntimeError.invalidCoverfile(
                        line: lineNum,
                        message: "Multiple FROM directives are unsupported."
                    )
                }
                baseImage = tokens[1]
                instruction = .from(image: tokens[1])

            case "DEVICE":
                guard tokens.count == 2 else {
                    throw MCRuntimeError.invalidCoverfile(line: lineNum, message: "DEVICE requires 1 model argument.")
                }
                deviceModel = tokens[1]
                instruction = .device(model: tokens[1])

            case "RESOURCES":
                guard tokens.count >= 2 else {
                    throw MCRuntimeError.invalidCoverfile(
                        line: lineNum,
                        message: "RESOURCES requires cpu=<n>, memory=<mb>, or disk=<gb>."
                    )
                }
                var parsedCPU: Int?
                var parsedMemory: Int?
                var parsedDisk: Int?
                for pair in tokens.dropFirst() {
                    let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    guard parts.count == 2, let intVal = Int(parts[1]), intVal > 0 else {
                        throw MCRuntimeError.invalidCoverfile(
                            line: lineNum,
                            message: "Invalid RESOURCES key=value pair: \(pair)"
                        )
                    }
                    switch parts[0].lowercased() {
                    case "cpu":
                        parsedCPU = intVal
                        cpu = intVal
                    case "memory":
                        parsedMemory = intVal
                        memoryMB = intVal
                    case "disk":
                        parsedDisk = intVal
                        diskGB = intVal
                    default:
                        throw MCRuntimeError.invalidCoverfile(
                            line: lineNum,
                            message: "Unknown RESOURCES field '\(parts[0])'."
                        )
                    }
                }
                instruction = .resources(cpu: parsedCPU, memoryMB: parsedMemory, diskGB: parsedDisk)

            case "CA_TRUST":
                guard tokens.count == 2 else {
                    throw MCRuntimeError.invalidCoverfile(line: lineNum, message: "CA_TRUST requires 1 PEM file path.")
                }
                if let contextDirectory {
                    _ = try resolveContextURL(relativePath: tokens[1], in: contextDirectory)
                } else {
                    try validateRelativePathSyntax(tokens[1], lineNumber: lineNum)
                }
                instruction = .caTrust(relativePath: tokens[1])

            case "IPA":
                guard tokens.count == 2 else {
                    throw MCRuntimeError.invalidCoverfile(line: lineNum, message: "IPA requires 1 IPA file path.")
                }
                if let contextDirectory {
                    _ = try resolveContextURL(relativePath: tokens[1], in: contextDirectory)
                } else {
                    try validateRelativePathSyntax(tokens[1], lineNumber: lineNum)
                }
                instruction = .ipa(relativePath: tokens[1])

            case "COPY":
                guard tokens.count == 3 else {
                    throw MCRuntimeError.invalidCoverfile(
                        line: lineNum,
                        message: "COPY requires <context-src> <guest-abs-dst>."
                    )
                }
                guard tokens[2].hasPrefix("/") else {
                    throw MCRuntimeError.invalidCoverfile(
                        line: lineNum,
                        message: "COPY guest destination must be an absolute path starting with '/'."
                    )
                }
                if let contextDirectory {
                    _ = try resolveContextURL(relativePath: tokens[1], in: contextDirectory)
                } else {
                    try validateRelativePathSyntax(tokens[1], lineNumber: lineNum)
                }
                instruction = .copy(relativeSource: tokens[1], guestDestination: tokens[2])

            case "SETTING":
                guard tokens.count >= 4 else {
                    throw MCRuntimeError.invalidCoverfile(
                        line: lineNum,
                        message: "SETTING requires <domain> <key> <value>."
                    )
                }
                let value = tokens.dropFirst(3).joined(separator: " ")
                instruction = .setting(domain: tokens[1], key: tokens[2], value: value)

            case "RUN":
                let trimmedCmd = restText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedCmd.isEmpty else {
                    throw MCRuntimeError.invalidCoverfile(line: lineNum, message: "RUN command cannot be empty.")
                }
                instruction = .run(command: trimmedCmd)

            case "LABEL":
                guard tokens.count >= 2 else {
                    throw MCRuntimeError.invalidCoverfile(
                        line: lineNum,
                        message: "LABEL requires at least one key=value."
                    )
                }
                var parsedPairs: [String: String] = [:]
                for token in tokens.dropFirst() {
                    let parts = token.split(separator: "=", maxSplits: 1).map(String.init)
                    guard parts.count == 2, !parts[0].isEmpty else {
                        throw MCRuntimeError.invalidCoverfile(line: lineNum, message: "Invalid LABEL token '\(token)'.")
                    }
                    parsedPairs[parts[0]] = parts[1]
                    labels[parts[0]] = parts[1]
                }
                instruction = .label(pairs: parsedPairs)

            case "ENTRYPOINT_APP":
                guard tokens.count == 2 else {
                    throw MCRuntimeError.invalidCoverfile(
                        line: lineNum,
                        message: "ENTRYPOINT_APP requires 1 bundle identifier."
                    )
                }
                entrypointApp = tokens[1]
                instruction = .entrypointApp(bundleID: tokens[1])

            default:
                throw MCRuntimeError.invalidCoverfile(
                    line: lineNum,
                    message: "Unknown Coverfile directive '\(directive)'."
                )
            }

            steps.append(MCCoverfileStep(lineNumber: lineNum, instruction: instruction))
        }

        guard let resolvedBase = baseImage else {
            throw MCRuntimeError.invalidCoverfile(line: 1, message: "Missing FROM instruction.")
        }

        return MCCoverfile(
            baseImage: resolvedBase,
            deviceModel: deviceModel,
            cpu: cpu,
            memoryMB: memoryMB,
            diskGB: diskGB,
            labels: labels,
            entrypointApp: entrypointApp,
            steps: steps
        )
    }

    public static func resolveContextURL(relativePath: String, in contextDirectory: URL) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else {
            throw MCRuntimeError.unsafeContextPath(relativePath)
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") {
            throw MCRuntimeError.unsafeContextPath(relativePath)
        }

        let rootResolved = contextDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = rootResolved.appendingPathComponent(trimmed).standardizedFileURL
        let candidateResolved = candidate.resolvingSymlinksInPath()

        let rootPrefix = rootResolved.path.hasSuffix("/") ? rootResolved.path : rootResolved.path + "/"
        guard candidate.path.hasPrefix(rootPrefix),
              candidateResolved.path.hasPrefix(rootPrefix) else {
            throw MCRuntimeError.unsafeContextPath(relativePath)
        }
        return candidateResolved
    }

    private static func validateRelativePathSyntax(_ path: String, lineNumber: Int) throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else {
            throw MCRuntimeError.unsafeContextPath(path)
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") {
            throw MCRuntimeError.invalidCoverfile(line: lineNumber, message: "Path must stay inside context: \(path)")
        }
    }

    private static func joinLogicalLines(from contents: String) -> [(lineNumber: Int, text: String)] {
        let rawLines = contents.components(separatedBy: .newlines)
        var result: [(Int, String)] = []
        var buffer = ""
        var startLine = 0

        for (index, raw) in rawLines.enumerated() {
            let lineNumber = index + 1
            let trimmedRight = raw.replacingOccurrences(of: "[ \\t]+$", with: "", options: .regularExpression)
            let trimmed = trimmedRight.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            if buffer.isEmpty {
                startLine = lineNumber
            }

            if hasLineContinuationBackslash(trimmedRight) {
                let withoutSlash = String(trimmedRight.dropLast())
                buffer += (buffer.isEmpty ? "" : " ") + withoutSlash.trimmingCharacters(in: .whitespaces)
            } else {
                buffer += (buffer.isEmpty ? "" : " ") + trimmedRight.trimmingCharacters(in: .whitespaces)
                result.append((startLine, buffer))
                buffer = ""
            }
        }
        if !buffer.isEmpty {
            result.append((startLine, buffer))
        }
        return result
    }

    private static func hasLineContinuationBackslash(_ line: String) -> Bool {
        var count = 0
        for ch in line.reversed() {
            guard ch == "\\" else { break }
            count += 1
        }
        return count % 2 == 1
    }

    private static func dropFirstWord(from line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let spaceIdx = trimmed.firstIndex(where: { $0.isWhitespace }) else {
            return ""
        }
        return String(trimmed[spaceIdx...]).trimmingCharacters(in: .whitespaces)
    }

    private static func tokenize(_ line: String, lineNumber: Int) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false

        for ch in line {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && !inSingleQuote {
                escaped = true
                continue
            }
            if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                continue
            }
            if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                continue
            }
            if ch.isWhitespace && !inSingleQuote && !inDoubleQuote {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }

        if inSingleQuote || inDoubleQuote {
            throw MCRuntimeError.invalidCoverfile(line: lineNumber, message: "Unterminated string literal.")
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }
}
