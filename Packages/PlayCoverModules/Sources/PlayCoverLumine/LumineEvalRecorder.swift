import Darwin
import Foundation

public struct LumineRecordedTurn: Codable, Sendable, Equatable {
    public let frameIndex: Int
    public let frameFile: String
    public let timestampISO8601: String
    public let latencyMs: Double
    public let controlMode: String
    public let meanAbsoluteDelta: Double
    public let thought: String?
    public let dx: Double
    public let dy: Double
    public let wheel: Double
    public let slices: [[String]]

    public init(
        frameIndex: Int,
        frameFile: String,
        timestampISO8601: String,
        latencyMs: Double,
        controlMode: String,
        meanAbsoluteDelta: Double,
        thought: String?,
        dx: Double,
        dy: Double,
        wheel: Double,
        slices: [[String]]
    ) {
        self.frameIndex = frameIndex
        self.frameFile = frameFile
        self.timestampISO8601 = timestampISO8601
        self.latencyMs = latencyMs
        self.controlMode = controlMode
        self.meanAbsoluteDelta = meanAbsoluteDelta
        self.thought = thought
        self.dx = dx
        self.dy = dy
        self.wheel = wheel
        self.slices = slices
    }
}

public final class LumineEvalRecorder: @unchecked Sendable {
    public static let defaultMaxFrames = 200

    public let sessionDirectory: URL
    public let maxFrames: Int
    private let framesDirectory: URL
    private let turnsFileURL: URL
    private let metadataFileURL: URL
    private let lock = NSLock()
    private let encoder = JSONEncoder()
    private let isoFormatter = ISO8601DateFormatter()
    private var turnsFD: Int32 = -1
    private var recordedCount = 0

    deinit {
        if turnsFD >= 0 {
            _ = Darwin.close(turnsFD)
            turnsFD = -1
        }
    }

    public init(
        sessionDirectory: URL,
        bundleID: String,
        templateID: String,
        maxFrames: Int = LumineEvalRecorder.defaultMaxFrames
    ) throws {
        self.sessionDirectory = sessionDirectory
        self.maxFrames = max(1, maxFrames)
        self.framesDirectory = sessionDirectory.appendingPathComponent("frames", isDirectory: true)
        self.turnsFileURL = sessionDirectory.appendingPathComponent("turns.jsonl", isDirectory: false)
        self.metadataFileURL = sessionDirectory.appendingPathComponent("episode.json", isDirectory: false)

        try FileManager.default.createDirectory(at: framesDirectory, withIntermediateDirectories: true)
        let fd = Darwin.open(turnsFileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        self.turnsFD = fd

        let meta: [String: String] = [
            "schemaVersion": "1.0",
            "bundleID": bundleID,
            "templateID": templateID,
            "createdAt": isoFormatter.string(from: Date()),
            "maxFrames": String(self.maxFrames)
        ]
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let metaData = try encoder.encode(meta)
        try metaData.write(to: metadataFileURL, options: .atomic)
        encoder.outputFormatting = [.sortedKeys]
    }

    @discardableResult
    public func record(
        jpegData: Data,
        latencyMs: Double,
        controlMode: String,
        meanAbsoluteDelta: Double,
        parsedTurn: LumineParsedTurn
    ) throws -> Bool {
        try lock.withLock {
            guard recordedCount < maxFrames else { return false }
            let index = recordedCount
            let fileName = String(format: "frames/frame_%04d.jpg", index)
            let frameURL = sessionDirectory.appendingPathComponent(fileName, isDirectory: false)
            try Self.writeFileDirectly(jpegData, to: frameURL)

            let entry = LumineRecordedTurn(
                frameIndex: index,
                frameFile: fileName,
                timestampISO8601: isoFormatter.string(from: Date()),
                latencyMs: latencyMs,
                controlMode: controlMode,
                meanAbsoluteDelta: meanAbsoluteDelta,
                thought: parsedTurn.thought,
                dx: parsedTurn.dx,
                dy: parsedTurn.dy,
                wheel: parsedTurn.wheel,
                slices: parsedTurn.slices.map(\.tokens)
            )
            var lineData = try encoder.encode(entry)
            lineData.append(0x0A)
            if turnsFD < 0 {
                let reopened = Darwin.open(turnsFileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
                guard reopened >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                turnsFD = reopened
            }
            try Self.writeAll(fd: turnsFD, data: lineData)

            recordedCount += 1
            return true
        }
    }

    private static func writeFileDirectly(_ data: Data, to url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.close(fd) }
        try writeAll(fd: fd, data: data)
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                offset += written
            }
        }
    }

    public var frameCount: Int {
        lock.withLock { recordedCount }
    }

    public var isFull: Bool {
        lock.withLock { recordedCount >= maxFrames }
    }
}
