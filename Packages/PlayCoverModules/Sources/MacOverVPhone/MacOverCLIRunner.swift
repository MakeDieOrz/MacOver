//
//  MacOverCLIRunner.swift
//  MacOverVPhone
//

import Foundation
import PlayCoverCore

public enum MCOutputFormat: String, Sendable {
    case table
    case json
}

public struct MCCLIStreams: Sendable {
    public let writeStdout: @Sendable (String) -> Void
    public let writeStderr: @Sendable (String) -> Void

    public init(
        writeStdout: @escaping @Sendable (String) -> Void,
        writeStderr: @escaping @Sendable (String) -> Void
    ) {
        self.writeStdout = writeStdout
        self.writeStderr = writeStderr
    }

    public static let standard = MCCLIStreams(
        writeStdout: { text in
            if let data = text.data(using: .utf8) {
                FileHandle.standardOutput.write(data)
            }
        },
        writeStderr: { text in
            if let data = text.data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
        }
    )
}

public enum MacOverCLIRunner {
    public static let cliVersion = "1.3.0-alpha3"

    public static func run() async {
        let manager = MCContainerManager()
        let code = await run(
            arguments: Array(CommandLine.arguments.dropFirst()),
            manager: manager,
            streams: .standard
        )
        exit(code)
    }

    public static func run(
        arguments: [String],
        manager: MCContainerManager,
        streams: MCCLIStreams = .standard
    ) async -> Int32 {
        do {
            return try await execute(arguments: arguments, manager: manager, streams: streams)
        } catch let error as MCRuntimeError {
            streams.writeStderr("error: \(error.localizedDescription)\n")
            if case .invalidArguments = error {
                return 2
            }
            return 1
        } catch {
            streams.writeStderr("error: \(error.localizedDescription)\n")
            return 1
        }
    }

    private static func execute(
        arguments: [String],
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        let (format, args) = try extractFormatFlag(arguments)
        guard let command = args.first else {
            streams.writeStdout(usageText)
            return 0
        }

        let rest = Array(args.dropFirst())
        switch command {
        case "-h", "--help", "help":
            streams.writeStdout(usageText)
            return 0
        case "--version", "version":
            streams.writeStdout("macover \(cliVersion)\n")
            return 0
        case "host":
            return try await handleHost(rest, format: format, manager: manager, streams: streams)
        case "bundle":
            return try handleBundle(rest, format: format, manager: manager, streams: streams)
        case "image", "images":
            return try await handleImage(rest, rawCommand: command, format: format, manager: manager, streams: streams)
        case "build":
            return try await handleBuild(rest, format: format, manager: manager, streams: streams)
        case "run":
            return try await handleRun(rest, format: format, manager: manager, streams: streams)
        case "create":
            return try await handleCreate(rest, format: format, manager: manager, streams: streams)
        case "start":
            return try await handleStart(rest, format: format, manager: manager, streams: streams)
        case "stop":
            return try await handleStop(rest, format: format, manager: manager, streams: streams)
        case "pause":
            return try await handleSimpleContainerOp(rest, format: format, streams: streams) { ref in
                try await manager.pauseContainer(reference: ref)
            }
        case "unpause":
            return try await handleSimpleContainerOp(rest, format: format, streams: streams) { ref in
                try await manager.unpauseContainer(reference: ref)
            }
        case "rm":
            return try await handleRemoveContainer(rest, manager: manager, streams: streams)
        case "ps":
            return try handlePS(rest, format: format, manager: manager, streams: streams)
        case "inspect":
            return try handleInspect(rest, manager: manager, streams: streams)
        case "commit":
            return try await handleCommit(rest, format: format, manager: manager, streams: streams)
        case "checkpoint":
            return try await handleCheckpoint(rest, format: format, manager: manager, streams: streams)
        case "exec":
            return try await handleExec(rest, format: format, manager: manager, streams: streams)
        case "cp":
            return try await handleCopy(rest, manager: manager, streams: streams)
        case "logs":
            return try await handleLogs(rest, manager: manager, streams: streams)
        case "app":
            return try await handleApp(rest, format: format, manager: manager, streams: streams)
        case "local-sign":
            return try handleLocalSign(rest, format: format, streams: streams)
        default:
            throw MCRuntimeError.invalidArguments("Unknown command '\(command)'. Run 'macover --help'.")
        }
    }

    private static func handleHost(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        guard args.first == "preflight" else {
            throw MCRuntimeError.invalidArguments("Usage: macover host preflight [--format table|json]")
        }
        let report = await manager.hostPreflight(runCLIPreflight: true)
        if format == .json {
            try printJSON(report, to: streams)
        } else {
            var lines: [String] = []
            lines.append("Ready:             \(report.isReady ? "yes" : "no")")
            lines.append("Apple Silicon:     \(report.isPhysicalAppleSilicon ? "yes" : "no")")
            lines.append("Nested VM:         \(report.isNestedVM ? "yes" : "no")")
            lines.append("Research Guests:   \(report.researchGuestsAllowed ? "enabled" : "disabled")")
            lines.append("AMFI Policy:       \(report.amfiPolicy.rawValue)")
            lines.append("VPhone Bundle:     \(report.bundle?.bundlePath ?? "not found")")
            lines.append("VPhone Root:       \(report.vphoneRootPath) (same APFS: \(report.vphoneRootSameAPFSVolume))")
            if !report.issues.isEmpty {
                lines.append("Issues:")
                for issue in report.issues {
                    lines.append("  - \(issue)")
                }
            }
            streams.writeStdout(lines.joined(separator: "\n") + "\n")
        }
        return 0
    }

    private static func handleBundle(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) throws -> Int32 {
        guard let sub = args.first else {
            throw MCRuntimeError.invalidArguments("Usage: macover bundle ls|use <path-or-ver>|verify [path]")
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "ls":
            let bundles = manager.listBundles()
            if format == .json {
                try printJSON(bundles, to: streams)
            } else if bundles.isEmpty {
                streams.writeStdout("No VPhone bundles found.\n")
            } else {
                streams.writeStdout("SOURCE\tVERSION\tPATH\n")
                for b in bundles {
                    streams.writeStdout("\(b.source.rawValue)\t\(b.version ?? "-")\t\(b.bundlePath)\n")
                }
            }
            return 0
        case "use":
            guard let target = rest.first else {
                throw MCRuntimeError.invalidArguments("Usage: macover bundle use <path-or-version>")
            }
            let info = try manager.useBundle(at: target)
            if format == .json {
                try printJSON(info, to: streams)
            } else {
                streams.writeStdout("Selected VPhone bundle: \(info.bundlePath)\n")
            }
            return 0
        case "verify":
            let info = try manager.verifyBundle(at: rest.first)
            if format == .json {
                try printJSON(info, to: streams)
            } else {
                streams.writeStdout("Verified \(info.cliPath) (sha256: \(info.cliSHA256))\n")
            }
            return 0
        default:
            throw MCRuntimeError.invalidArguments("Unknown bundle subcommand '\(sub)'.")
        }
    }

    private static func handleImage(
        _ args: [String],
        rawCommand: String,
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        let sub = rawCommand == "images" ? "ls" : (args.first ?? "ls")
        let rest = rawCommand == "images" ? args : Array(args.dropFirst())

        switch sub {
        case "ls":
            let images = try manager.listImages()
            if format == .json {
                try printJSON(images, to: streams)
            } else {
                streams.writeStdout("IMAGE ID\tREFERENCES\tDEVICE\tBASE\n")
                for image in images {
                    let refs = image.references.isEmpty ? "<none>" : image.references.joined(separator: ",")
                    streams.writeStdout("\(image.shortID)\t\(refs)\t\(image.deviceModel)\t\(image.baseSpec)\n")
                }
            }
            return 0
        case "pull":
            var spec: String?
            var tag: String?
            var device = "iPhone17,3"
            var index = 0
            while index < rest.count {
                switch rest[index] {
                case "--tag", "-t":
                    index += 1
                    guard index < rest.count else { throw MCRuntimeError.invalidArguments("Missing value for --tag") }
                    tag = rest[index]
                case "--device":
                    index += 1
                    guard index < rest.count else {
                        throw MCRuntimeError.invalidArguments("Missing value for --device")
                    }
                    device = rest[index]
                default:
                    if rest[index].hasPrefix("-") {
                        throw MCRuntimeError.invalidArguments("Unknown flag '\(rest[index])'")
                    }
                    guard spec == nil else {
                        throw MCRuntimeError.invalidArguments("Unexpected extra argument '\(rest[index])'")
                    }
                    spec = rest[index]
                }
                index += 1
            }
            guard let spec else {
                throw MCRuntimeError.invalidArguments(
                    "Usage: macover image pull <spec> [--tag <name:tag>] [--device <model>]"
                )
            }
            let image = try await manager.pullImage(spec: spec, tag: tag, deviceModel: device)
            if format == .json {
                try printJSON(image, to: streams)
            } else {
                streams.writeStdout("\(image.shortID)\n")
            }
            return 0
        case "tag":
            guard rest.count == 2 else {
                throw MCRuntimeError.invalidArguments("Usage: macover image tag <source> <target>")
            }
            let image = try manager.tagImage(source: rest[0], target: rest[1])
            if format == .json {
                try printJSON(image, to: streams)
            } else {
                streams.writeStdout("Tagged \(image.shortID) as \(rest[1])\n")
            }
            return 0
        case "save":
            var ref: String?
            var outputPath: String?
            var maxCompression = false
            var index = 0
            while index < rest.count {
                switch rest[index] {
                case "-o", "--output":
                    index += 1
                    guard index < rest.count else { throw MCRuntimeError.invalidArguments("Missing value for -o") }
                    outputPath = rest[index]
                case "--max":
                    maxCompression = true
                default:
                    if rest[index].hasPrefix("-") {
                        throw MCRuntimeError.invalidArguments("Unknown flag '\(rest[index])'")
                    }
                    guard ref == nil else {
                        throw MCRuntimeError.invalidArguments("Unexpected extra argument '\(rest[index])'")
                    }
                    ref = rest[index]
                }
                index += 1
            }
            guard let ref, let outputPath else {
                throw MCRuntimeError.invalidArguments("Usage: macover image save <image> -o <file.tzst> [--max]")
            }
            let outURL = URL(fileURLWithPath: (outputPath as NSString).expandingTildeInPath)
            try await manager.saveImage(reference: ref, outputURL: outURL, maxCompression: maxCompression)
            streams.writeStdout("Saved \(ref) -> \(outURL.path)\n")
            return 0
        case "load":
            var inputPath: String?
            var tag = "imported:latest"
            var index = 0
            while index < rest.count {
                switch rest[index] {
                case "-i", "--input":
                    index += 1
                    guard index < rest.count else { throw MCRuntimeError.invalidArguments("Missing value for -i") }
                    inputPath = rest[index]
                case "-t", "--tag":
                    index += 1
                    guard index < rest.count else { throw MCRuntimeError.invalidArguments("Missing value for -t") }
                    tag = rest[index]
                default:
                    throw MCRuntimeError.invalidArguments("Unknown flag '\(rest[index])'")
                }
                index += 1
            }
            guard let inputPath else {
                throw MCRuntimeError.invalidArguments("Usage: macover image load -i <archive.tzst> [-t <name:tag>]")
            }
            let inURL = URL(fileURLWithPath: (inputPath as NSString).expandingTildeInPath)
            let loaded = try await manager.loadImage(archiveURL: inURL, tag: tag)
            if format == .json {
                try printJSON(loaded, to: streams)
            } else {
                streams.writeStdout("Loaded \(loaded.shortID) (\(loaded.references.joined(separator: ", ")))\n")
            }
            return 0
        case "rm":
            var force = false
            var targets: [String] = []
            for arg in rest {
                if arg == "-f" || arg == "--force" {
                    force = true
                } else {
                    targets.append(arg)
                }
            }
            guard !targets.isEmpty else {
                throw MCRuntimeError.invalidArguments("Usage: macover image rm [-f] <image...>")
            }
            for ref in targets {
                try await manager.removeImage(reference: ref, force: force)
                streams.writeStdout("Removed image \(ref)\n")
            }
            return 0
        case "prune":
            let removed = try await manager.pruneImages()
            if format == .json {
                try printJSON(removed, to: streams)
            } else {
                streams.writeStdout("Pruned \(removed.count) dangling image(s).\n")
            }
            return 0
        default:
            throw MCRuntimeError.invalidArguments("Unknown image subcommand '\(sub)'.")
        }
    }

    private static func handleBuild(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        var tag: String?
        var coverfilePath: String?
        var noCache = false
        var contextPath: String?

        var index = 0
        while index < args.count {
            switch args[index] {
            case "-t", "--tag":
                index += 1
                guard index < args.count else { throw MCRuntimeError.invalidArguments("Missing value for -t") }
                tag = args[index]
            case "-f", "--file":
                index += 1
                guard index < args.count else { throw MCRuntimeError.invalidArguments("Missing value for -f") }
                coverfilePath = args[index]
            case "--no-cache":
                noCache = true
            default:
                if args[index].hasPrefix("-") {
                    throw MCRuntimeError.invalidArguments("Unknown flag '\(args[index])'")
                }
                guard contextPath == nil else {
                    throw MCRuntimeError.invalidArguments("Unexpected extra argument '\(args[index])'")
                }
                contextPath = args[index]
            }
            index += 1
        }

        guard let tag, let contextPath else {
            throw MCRuntimeError.invalidArguments(
                "Usage: macover build -t <name:tag> [-f Coverfile] [--no-cache] <context-dir>"
            )
        }

        let contextURL = URL(fileURLWithPath: (contextPath as NSString).expandingTildeInPath).standardizedFileURL
        let coverfileURL: URL
        if let coverfilePath {
            coverfileURL = URL(fileURLWithPath: (coverfilePath as NSString).expandingTildeInPath).standardizedFileURL
        } else {
            coverfileURL = contextURL.appendingPathComponent("Coverfile")
        }

        let image = try await manager.buildImage(
            coverfileURL: coverfileURL,
            contextDirectory: contextURL,
            tag: tag,
            noCache: noCache
        ) { event in
            if format != .json {
                let cacheMarker = event.cached ? " [CACHED]" : ""
                streams.writeStdout("[\(event.stepIndex)/\(event.totalSteps)] \(event.instruction)\(cacheMarker)\n")
            }
        }
        if format == .json {
            try printJSON(image, to: streams)
        } else {
            streams.writeStdout("Built image \(image.shortID) (\(image.references.joined(separator: ", ")))\n")
        }
        return 0
    }

    private static func handleCreate(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        let parsed = try parseContainerCreationArgs(args, allowRunFlags: false)
        let container = try await manager.createContainer(options: parsed.createOptions)
        if format == .json {
            try printJSON(container, to: streams)
        } else {
            streams.writeStdout("\(container.shortID)\n")
        }
        return 0
    }

    private static func handleRun(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        let parsed = try parseContainerCreationArgs(args, allowRunFlags: true)
        let container = try await manager.runContainer(options: MCContainerRunOptions(
            createOptions: parsed.createOptions,
            ipaPath: parsed.ipaPath,
            launchEntrypoint: true
        ))
        if format == .json {
            try printJSON(container, to: streams)
        } else {
            streams.writeStdout("\(container.name) (\(container.shortID)) running [\(container.mode.rawValue)]\n")
        }
        return 0
    }

    private static func handleStart(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        var mode: MCContainerExecutionMode?
        var ref: String?
        for arg in args {
            switch arg {
            case "--gui":
                mode = .gui
            case "--headless", "-d":
                mode = .headless
            default:
                if arg.hasPrefix("-") {
                    throw MCRuntimeError.invalidArguments("Unknown flag '\(arg)'")
                }
                guard ref == nil else {
                    throw MCRuntimeError.invalidArguments("Unexpected extra argument '\(arg)'")
                }
                ref = arg
            }
        }
        guard let ref else {
            throw MCRuntimeError.invalidArguments("Usage: macover start [--headless|--gui] <container>")
        }
        let container = try await manager.startContainer(reference: ref, mode: mode)
        if format == .json {
            try printJSON(container, to: streams)
        } else {
            streams.writeStdout("\(container.name)\n")
        }
        return 0
    }

    private static func handleStop(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        guard let ref = args.first else {
            throw MCRuntimeError.invalidArguments("Usage: macover stop <container>")
        }
        let container = try await manager.stopContainer(reference: ref)
        if format == .json {
            try printJSON(container, to: streams)
        } else {
            streams.writeStdout("\(container.name)\n")
        }
        return 0
    }

    private static func handleSimpleContainerOp(
        _ args: [String],
        format: MCOutputFormat,
        streams: MCCLIStreams,
        op: (String) async throws -> MCContainerRecord
    ) async throws -> Int32 {
        guard let ref = args.first else {
            throw MCRuntimeError.invalidArguments("Container reference is required.")
        }
        let container = try await op(ref)
        if format == .json {
            try printJSON(container, to: streams)
        } else {
            streams.writeStdout("\(container.name)\n")
        }
        return 0
    }

    private static func handleRemoveContainer(
        _ args: [String],
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        var force = false
        var targets: [String] = []
        for arg in args {
            if arg == "-f" || arg == "--force" {
                force = true
            } else {
                targets.append(arg)
            }
        }
        guard !targets.isEmpty else {
            throw MCRuntimeError.invalidArguments("Usage: macover rm [-f] <container...>")
        }
        for ref in targets {
            try await manager.removeContainer(reference: ref, force: force)
            streams.writeStdout("Removed container \(ref)\n")
        }
        return 0
    }

    private static func handlePS(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) throws -> Int32 {
        let showAll = args.contains("-a") || args.contains("--all")
        let containers = try manager.listContainers(all: showAll)
        if format == .json {
            try printJSON(containers, to: streams)
        } else {
            streams.writeStdout("CONTAINER ID\tNAME\tIMAGE\tSTATE\tMODE\n")
            for container in containers {
                streams.writeStdout(
                    "\(container.shortID)\t\(container.name)\t\(container.imageReference)"
                        + "\t\(container.state.rawValue)\t\(container.mode.rawValue)\n"
                )
            }
        }
        return 0
    }

    private static func handleInspect(
        _ args: [String],
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) throws -> Int32 {
        guard let ref = args.first else {
            throw MCRuntimeError.invalidArguments("Usage: macover inspect <container>")
        }
        let container = try manager.inspectContainer(reference: ref)
        try printJSON(container, to: streams)
        return 0
    }

    private static func handleCommit(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        guard args.count == 2 else {
            throw MCRuntimeError.invalidArguments("Usage: macover commit <container> <new-image:tag>")
        }
        let image = try await manager.commitContainer(reference: args[0], newTag: args[1])
        if format == .json {
            try printJSON(image, to: streams)
        } else {
            let refs = image.references.joined(separator: ", ")
            streams.writeStdout("Committed \(args[0]) -> \(image.shortID) (\(refs))\n")
        }
        return 0
    }

    private static func handleCheckpoint(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        guard let sub = args.first else {
            throw MCRuntimeError.invalidArguments(
                "Usage: macover checkpoint create|ls|restore|rm <container> [snapshot]"
            )
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "ls":
            guard let ref = rest.first else {
                throw MCRuntimeError.invalidArguments("Usage: macover checkpoint ls <container>")
            }
            let snaps = try await manager.checkpointList(containerRef: ref)
            if format == .json {
                try printJSON(snaps, to: streams)
            } else {
                for s in snaps {
                    streams.writeStdout("\(s.name)\n")
                }
            }
            return 0
        case "create":
            guard rest.count == 2 else {
                throw MCRuntimeError.invalidArguments("Usage: macover checkpoint create <container> <snapshot>")
            }
            try await manager.checkpointCreate(containerRef: rest[0], name: rest[1])
            streams.writeStdout("Created checkpoint \(rest[1])\n")
            return 0
        case "restore":
            guard rest.count == 2 else {
                throw MCRuntimeError.invalidArguments("Usage: macover checkpoint restore <container> <snapshot>")
            }
            try await manager.checkpointRestore(containerRef: rest[0], name: rest[1])
            streams.writeStdout("Restored checkpoint \(rest[1])\n")
            return 0
        case "rm":
            guard rest.count == 2 else {
                throw MCRuntimeError.invalidArguments("Usage: macover checkpoint rm <container> <snapshot>")
            }
            try await manager.checkpointRemove(containerRef: rest[0], name: rest[1])
            streams.writeStdout("Removed checkpoint \(rest[1])\n")
            return 0
        default:
            throw MCRuntimeError.invalidArguments("Unknown checkpoint subcommand '\(sub)'.")
        }
    }

    private static func handleExec(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        guard let ctrRef = args.first else {
            throw MCRuntimeError.invalidArguments("Usage: macover exec <container> [--] <command...>")
        }
        var cmdArgs = Array(args.dropFirst())
        if cmdArgs.first == "--" {
            cmdArgs.removeFirst()
        }
        guard !cmdArgs.isEmpty else {
            throw MCRuntimeError.invalidArguments("Command is required for macover exec.")
        }
        let result = try await manager.exec(containerRef: ctrRef, command: cmdArgs)
        let exitCode = Int32(result.objectValue?["exit_code"]?.intValue ?? 0)
        if format == .json {
            try printJSON(result, to: streams)
        } else {
            if let output = result.objectValue?["stdout"]?.stringValue ?? result.stringValue {
                if !output.isEmpty {
                    streams.writeStdout(output + (output.hasSuffix("\n") ? "" : "\n"))
                }
            } else {
                try printJSON(result, to: streams)
            }
            if let stderrText = result.objectValue?["stderr"]?.stringValue, !stderrText.isEmpty {
                streams.writeStderr(stderrText + (stderrText.hasSuffix("\n") ? "" : "\n"))
            }
        }
        return exitCode
    }

    private static func handleCopy(
        _ args: [String],
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        guard args.count == 2 else {
            throw MCRuntimeError.invalidArguments(
                "Usage: macover cp <local> <container>:<path> | <container>:<path> <local>"
            )
        }
        let src = args[0]
        let dst = args[1]

        if let (containerRef, guestPath) = splitContainerPath(src), splitContainerPath(dst) == nil {
            let localURL = URL(fileURLWithPath: (dst as NSString).expandingTildeInPath)
            try await manager.copyFromContainer(containerRef: containerRef, guestPath: guestPath, localURL: localURL)
            streams.writeStdout("Copied \(src) -> \(localURL.path)\n")
            return 0
        }
        if let (containerRef, guestPath) = splitContainerPath(dst), splitContainerPath(src) == nil {
            let localURL = URL(fileURLWithPath: (src as NSString).expandingTildeInPath)
            try await manager.copyToContainer(localURL: localURL, containerRef: containerRef, guestPath: guestPath)
            streams.writeStdout("Copied \(localURL.path) -> \(dst)\n")
            return 0
        }
        throw MCRuntimeError.invalidArguments("Exactly one side of macover cp must be <container>:<guest-path>.")
    }

    private static func handleLogs(
        _ args: [String],
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        var crashes = false
        var seconds = 5
        var ref: String?
        var index = 0
        while index < args.count {
            switch args[index] {
            case "--crashes":
                crashes = true
            case "--seconds":
                index += 1
                guard index < args.count, let parsed = Int(args[index]), parsed > 0 else {
                    throw MCRuntimeError.invalidArguments("Invalid --seconds value.")
                }
                seconds = parsed
            default:
                if args[index].hasPrefix("-") {
                    throw MCRuntimeError.invalidArguments("Unknown flag '\(args[index])'")
                }
                guard ref == nil else {
                    throw MCRuntimeError.invalidArguments("Unexpected extra argument '\(args[index])'")
                }
                ref = args[index]
            }
            index += 1
        }
        guard let ref else {
            throw MCRuntimeError.invalidArguments("Usage: macover logs [--crashes] [--seconds N] <container>")
        }
        let output = try await manager.logs(containerRef: ref, crashesOnly: crashes, seconds: seconds)
        streams.writeStdout(output + (output.hasSuffix("\n") ? "" : "\n"))
        return 0
    }

    private static func handleApp(
        _ args: [String],
        format: MCOutputFormat,
        manager: MCContainerManager,
        streams: MCCLIStreams
    ) async throws -> Int32 {
        guard let sub = args.first else {
            throw MCRuntimeError.invalidArguments(
                "Usage: macover app ls|refresh|install|launch|stop|uninstall <container> [arg]"
            )
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "ls":
            guard let containerRef = rest.first else {
                throw MCRuntimeError.invalidArguments("Usage: macover app ls <container>")
            }
            let apps = try await manager.appList(containerRef: containerRef)
            if format == .json {
                try printJSON(apps, to: streams)
            } else {
                streams.writeStdout("BUNDLE ID\tNAME\tVERSION\n")
                for app in apps {
                    streams.writeStdout("\(app.bundleIdentifier)\t\(app.name)\t\(app.version ?? "-")\n")
                }
            }
            return 0
        case "refresh":
            guard let containerRef = rest.first else {
                throw MCRuntimeError.invalidArguments("Usage: macover app refresh <container>")
            }
            let result = try await manager.appRefresh(containerRef: containerRef)
            if format == .json {
                try printJSON(result, to: streams)
            } else {
                streams.writeStdout("Refreshed app registration in \(containerRef)\n")
            }
            return 0
        case "install":
            guard rest.count == 2 else {
                throw MCRuntimeError.invalidArguments("Usage: macover app install <container> <local.ipa>")
            }
            let ipaURL = URL(fileURLWithPath: (rest[1] as NSString).expandingTildeInPath)
            let result = try await manager.appInstall(containerRef: rest[0], ipaURL: ipaURL)
            if format == .json {
                try printJSON(result, to: streams)
            } else {
                streams.writeStdout("Installed \(ipaURL.lastPathComponent) into \(rest[0])\n")
            }
            return 0
        case "launch":
            guard rest.count == 2 else {
                throw MCRuntimeError.invalidArguments("Usage: macover app launch <container> <bundleID>")
            }
            try await manager.appLaunch(containerRef: rest[0], bundleID: rest[1])
            streams.writeStdout("Launched \(rest[1]) in \(rest[0])\n")
            return 0
        case "stop":
            guard rest.count == 2 else {
                throw MCRuntimeError.invalidArguments("Usage: macover app stop <container> <bundleID>")
            }
            try await manager.appTerminate(containerRef: rest[0], bundleID: rest[1])
            streams.writeStdout("Stopped \(rest[1]) in \(rest[0])\n")
            return 0
        case "uninstall":
            guard rest.count == 2 else {
                throw MCRuntimeError.invalidArguments("Usage: macover app uninstall <container> <bundleID>")
            }
            let result = try await manager.appUninstall(containerRef: rest[0], bundleID: rest[1])
            if format == .json {
                try printJSON(result, to: streams)
            } else {
                streams.writeStdout("Uninstalled \(rest[1]) from \(rest[0])\n")
            }
            return 0
        default:
            throw MCRuntimeError.invalidArguments("Unknown app subcommand '\(sub)'.")
        }
    }

    private static func parseContainerCreationArgs(
        _ args: [String],
        allowRunFlags: Bool
    ) throws -> (createOptions: MCContainerCreateOptions, ipaPath: String?) {
        var mode: MCContainerExecutionMode = .headless
        var autoRemove = false
        var name: String?
        var cpu: Int?
        var memoryMB: Int?
        var diskGB: Int?
        var isolatedKeys = false
        var ipaPath: String?
        var imageRef: String?

        var index = 0
        while index < args.count {
            let arg = args[index]
            switch arg {
            case "-d", "--detach", "--headless":
                mode = .headless
            case "--gui":
                mode = .gui
            case "--rm":
                guard allowRunFlags else {
                    throw MCRuntimeError.invalidArguments("--rm is only supported on 'macover run'.")
                }
                autoRemove = true
            case "--name":
                index += 1
                guard index < args.count else { throw MCRuntimeError.invalidArguments("Missing value for --name") }
                name = args[index]
            case "--cpu":
                index += 1
                guard index < args.count, let parsed = Int(args[index]), parsed > 0 else {
                    throw MCRuntimeError.invalidArguments("Invalid --cpu value")
                }
                cpu = parsed
            case "--memory":
                index += 1
                guard index < args.count, let parsed = Int(args[index]), parsed > 0 else {
                    throw MCRuntimeError.invalidArguments("Invalid --memory value")
                }
                memoryMB = parsed
            case "--disk":
                index += 1
                guard index < args.count, let parsed = Int(args[index]), parsed > 0 else {
                    throw MCRuntimeError.invalidArguments("Invalid --disk value")
                }
                diskGB = parsed
            case "--isolated-keys":
                isolatedKeys = true
            case "--ipa":
                guard allowRunFlags else {
                    throw MCRuntimeError.invalidArguments("--ipa is only supported on 'macover run'.")
                }
                index += 1
                guard index < args.count else { throw MCRuntimeError.invalidArguments("Missing value for --ipa") }
                ipaPath = args[index]
            default:
                if arg.hasPrefix("-") {
                    throw MCRuntimeError.invalidArguments("Unknown flag '\(arg)'")
                }
                guard imageRef == nil else {
                    throw MCRuntimeError.invalidArguments("Unexpected extra argument '\(arg)'")
                }
                imageRef = arg
            }
            index += 1
        }

        guard let imageRef else {
            throw MCRuntimeError.invalidArguments("Image reference is required.")
        }

        return (
            MCContainerCreateOptions(
                imageReference: imageRef,
                name: name,
                mode: mode,
                cpu: cpu,
                memoryMB: memoryMB,
                diskGB: diskGB,
                isolatedKeys: isolatedKeys,
                autoRemove: autoRemove
            ),
            ipaPath
        )
    }

    private static func extractFormatFlag(_ args: [String]) throws -> (MCOutputFormat, [String]) {
        var format: MCOutputFormat = .table
        var filtered: [String] = []
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                filtered.append(contentsOf: args[index...])
                break
            }
            if arg == "--format" {
                index += 1
                guard index < args.count, let parsed = MCOutputFormat(rawValue: args[index].lowercased()) else {
                    throw MCRuntimeError.invalidArguments("Invalid --format (expected table or json).")
                }
                format = parsed
            } else if arg.hasPrefix("--format=") {
                let raw = String(arg.dropFirst("--format=".count)).lowercased()
                guard let parsed = MCOutputFormat(rawValue: raw) else {
                    throw MCRuntimeError.invalidArguments("Invalid --format (expected table or json).")
                }
                format = parsed
            } else {
                filtered.append(arg)
            }
            index += 1
        }
        return (format, filtered)
    }

    private static func splitContainerPath(_ arg: String) -> (String, String)? {
        guard let colonIndex = arg.firstIndex(of: ":") else { return nil }
        let containerRef = String(arg[..<colonIndex])
        let path = String(arg[arg.index(after: colonIndex)...])
        guard !containerRef.isEmpty,
              !containerRef.contains("/"),
              containerRef != ".",
              containerRef != "..",
              path.hasPrefix("/") else {
            return nil
        }
        return (containerRef, path)
    }

    private static func printJSON<T: Encodable>(_ value: T, to streams: MCCLIStreams) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        let text = String(data: data, encoding: .utf8) ?? "{}"
        streams.writeStdout(text + "\n")
    }

    private struct LocalSignStatusPayload: Codable {
        let state: String
        let identitySHA1: String?
        let appPath: String
        let appSignatureSummary: String
        let isAppSignedWithLocalCert: Bool
        let isAppWritable: Bool
    }

    private static func handleLocalSign(
        _ args: [String],
        format: MCOutputFormat,
        streams: MCCLIStreams
    ) throws -> Int32 {
        guard let sub = args.first else {
            throw MCRuntimeError.invalidArguments(
                "Usage: macover local-sign <status|setup|apply|remove> [--app <path>] [--no-resign] [--quiet]"
            )
        }
        let rest = Array(args.dropFirst())
        var appPath = LocalCodeSigningManager.defaultAppPath
        var noResign = false
        var quiet = false
        var idx = 0
        while idx < rest.count {
            switch rest[idx] {
            case "--app":
                idx += 1
                guard idx < rest.count else {
                    throw MCRuntimeError.invalidArguments("Missing value for --app")
                }
                appPath = rest[idx]
            case "--no-resign":
                noResign = true
            case "--quiet":
                quiet = true
            default:
                throw MCRuntimeError.invalidArguments("Unknown flag '\(rest[idx])'")
            }
            idx += 1
        }

        switch sub {
        case "status":
            let snap = LocalCodeSigningManager.inspectStatus(appPath: appPath)
            let stateSlug: String
            switch snap.state {
            case .notConfigured: stateSlug = "notConfigured"
            case .certificateReadyNeedsResign: stateSlug = "needsResign"
            case .active: stateSlug = "active"
            }
            if format == .json {
                try printJSON(LocalSignStatusPayload(
                    state: stateSlug,
                    identitySHA1: snap.identitySHA1,
                    appPath: snap.appPath,
                    appSignatureSummary: snap.appSignatureSummary,
                    isAppSignedWithLocalCert: snap.isAppSignedWithLocalCert,
                    isAppWritable: snap.isAppWritable
                ), to: streams)
            } else if !quiet {
                streams.writeStdout("State:      \(stateSlug)\n")
                streams.writeStdout("Identity:   \(snap.identitySHA1 ?? "none")\n")
                streams.writeStdout("App:        \(snap.appPath) (\(snap.appSignatureSummary))\n")
            }
            return 0

        case "setup":
            let identity = try LocalCodeSigningManager.setupLocalCertificate()
            if !noResign {
                try LocalCodeSigningManager.resignApp(at: appPath, identitySHA1: identity.sha1)
            }
            let snap = LocalCodeSigningManager.inspectStatus(appPath: appPath)
            if format == .json {
                try printJSON(LocalSignStatusPayload(
                    state: snap.isAppSignedWithLocalCert ? "active" : "needsResign",
                    identitySHA1: identity.sha1,
                    appPath: snap.appPath,
                    appSignatureSummary: snap.appSignatureSummary,
                    isAppSignedWithLocalCert: snap.isAppSignedWithLocalCert,
                    isAppWritable: snap.isAppWritable
                ), to: streams)
            } else if !quiet {
                streams.writeStdout("Configured '\(identity.commonName)' (\(identity.sha1))\n")
            }
            return 0

        case "apply":
            try LocalCodeSigningManager.resignApp(at: appPath)
            if !quiet {
                streams.writeStdout("Re-signed \(appPath)\n")
            }
            return 0

        case "remove":
            try LocalCodeSigningManager.removeLocalCertificate()
            if !quiet {
                streams.writeStdout("Removed '\(LocalCodeSigningManager.certificateCommonName)' certificate\n")
            }
            return 0

        default:
            throw MCRuntimeError.invalidArguments(
                "Unknown local-sign subcommand '\(sub)' (expected status|setup|apply|remove)."
            )
        }
    }

    private static let usageText = """
    MacOver Container Runtime CLI (vphone-backed)

    Usage:
      macover [--format table|json] <command> [options]

    Commands:
      host preflight            Check physical Apple Silicon, Research Guests, AMFI policy, and VPhone.bundle
      bundle ls|use|verify      Manage external VPhone.bundle toolchains
      image ls|pull|tag|save|load|rm|prune
      build -t <tag> [-f Coverfile] <context>
      run [-d|--gui] [--rm] [--name <n>] [--cpu N] [--memory MB] [--disk GB] [--isolated-keys] [--ipa <path>] <image>
      create|start|stop|pause|unpause|rm|ps|inspect
      commit <container> <new-image:tag>
      checkpoint create|ls|restore|rm <container> [snapshot]
      exec <container> -- <cmd...>
      cp <local> <container>:<path> | <container>:<path> <local>
      logs [--crashes] [--seconds N] <container>
      app ls|refresh|install|launch|stop|uninstall <container> [arg]
      local-sign status|setup|apply|remove [--app <path>] [--no-resign]
    """
}
