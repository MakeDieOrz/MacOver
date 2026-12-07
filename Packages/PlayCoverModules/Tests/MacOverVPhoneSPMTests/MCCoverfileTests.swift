//
//  MCCoverfileTests.swift
//  MacOverVPhoneSPMTests
//

import Foundation
import MacOverVPhone
import Testing

@Suite
struct MCCoverfileTests {
    @Test
    func parserParsesValidCoverfileWithLineContinuationsAndQuotes() throws {
        let workspace = try MCTempWorkspace()
        let ctxDir = workspace.rootURL.appendingPathComponent("ctx", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: ctxDir.appendingPathComponent("certs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: ctxDir.appendingPathComponent("artifacts"), withIntermediateDirectories: true)
        try Data("PEM".utf8).write(to: ctxDir.appendingPathComponent("certs/corp.pem"))
        try Data("IPA".utf8).write(to: ctxDir.appendingPathComponent("artifacts/App.ipa"))
        try Data("CFG".utf8).write(to: ctxDir.appendingPathComponent("cfg.plist"))

        let source = """
        # Comment line
        FROM ios:26.2-jb
        DEVICE iPhone17,1
        RESOURCES cpu=6 memory=6144 disk=64
        CA_TRUST certs/corp.pem
        IPA artifacts/App.ipa
        COPY cfg.plist /var/mobile/Documents/cfg.plist
        SETTING com.example.app env "qa staging"
        RUN /usr/bin/uicache \\
            -a
        LABEL team=mobile tier=qa
        ENTRYPOINT_APP com.example.app
        """

        let parsed = try MCCoverfileParser.parse(contents: source, contextDirectory: ctxDir)
        #expect(parsed.baseImage == "ios:26.2-jb")
        #expect(parsed.deviceModel == "iPhone17,1")
        #expect(parsed.cpu == 6)
        #expect(parsed.memoryMB == 6144)
        #expect(parsed.diskGB == 64)
        #expect(parsed.labels == ["team": "mobile", "tier": "qa"])
        #expect(parsed.entrypointApp == "com.example.app")
        #expect(parsed.steps.count == 10)
    }

    @Test
    func parserRejectsPathTraversalSymlinkEscapeAndMissingFrom() throws {
        let workspace = try MCTempWorkspace()
        let ctxDir = workspace.rootURL.appendingPathComponent("ctx-sec", isDirectory: true)
        try FileManager.default.createDirectory(at: ctxDir, withIntermediateDirectories: true)

        let outsideFile = workspace.rootURL.appendingPathComponent("secret.pem")
        try Data("SECRET".utf8).write(to: outsideFile)
        let escapingLink = ctxDir.appendingPathComponent("escape.pem")
        try FileManager.default.createSymbolicLink(at: escapingLink, withDestinationURL: outsideFile)

        #expect(throws: MCRuntimeError.unsafeContextPath("../secret.pem")) {
            _ = try MCCoverfileParser.parse(
                contents: "FROM ios:26.2-jb\nCA_TRUST ../secret.pem\n",
                contextDirectory: ctxDir
            )
        }
        #expect(throws: MCRuntimeError.unsafeContextPath("escape.pem")) {
            _ = try MCCoverfileParser.parse(
                contents: "FROM ios:26.2-jb\nCA_TRUST escape.pem\n",
                contextDirectory: ctxDir
            )
        }
        let expectedErr = MCRuntimeError.invalidCoverfile(
            line: 1,
            message: "First instruction in Coverfile must be FROM."
        )
        #expect(throws: expectedErr) {
            _ = try MCCoverfileParser.parse(contents: "RUN /bin/ls\n")
        }
    }

    @Test
    func builderCachesLayersInvalidatesOnContextChangeAndCleansUpOnFailure() async throws {
        let workspace = try MCTempWorkspace()
        let store = MCContainerStore(runtimeRootURL: workspace.runtimeRootURL)
        let driver = FakeContainerBackendDriver(vphoneRootURL: workspace.vphoneRootURL)
        let preflight = MCHostPreflightService(toolchain: workspace.makeToolchain())
        let manager = MCContainerManager(
            toolchain: workspace.makeToolchain(),
            store: store,
            driver: driver,
            preflightService: preflight,
            allocatePort: { 18_441 },
            generateToken: { String(repeating: "a", count: 64) }
        )

        _ = try await manager.pullImage(spec: "ios:26.2-jb")

        let ctxDir = workspace.rootURL.appendingPathComponent("build-ctx", isDirectory: true)
        try FileManager.default.createDirectory(at: ctxDir, withIntermediateDirectories: true)
        let pemURL = ctxDir.appendingPathComponent("ca.pem")
        let ipaURL = ctxDir.appendingPathComponent("Demo.ipa")
        let coverfileURL = ctxDir.appendingPathComponent("Coverfile")
        try Data("CA-v1".utf8).write(to: pemURL)
        try Data("IPA-v1".utf8).write(to: ipaURL)
        try """
        FROM ios:26.2-jb
        CA_TRUST ca.pem
        IPA Demo.ipa
        RUN /usr/bin/uicache -a
        ENTRYPOINT_APP com.example.demo
        """.write(to: coverfileURL, atomically: true, encoding: .utf8)

        let built1 = try await manager.buildImage(
            coverfileURL: coverfileURL,
            contextDirectory: ctxDir,
            tag: "demo:v1"
        )
        #expect(built1.entrypointApp == "com.example.demo")
        #expect(driver.daemon.snapshot().installedCAs.count == 1)
        #expect(driver.daemon.snapshot().installedIPAs == ["Demo.ipa"])
        #expect(driver.daemon.snapshot().refreshDirectories.count == 1)
        #expect(driver.snapshot().launches.count == 1)

        // Second build without changes hits cache and launches zero VMs.
        let built2 = try await manager.buildImage(
            coverfileURL: coverfileURL,
            contextDirectory: ctxDir,
            tag: "demo:cached"
        )
        #expect(built2.id == built1.id)
        #expect(driver.snapshot().launches.count == 1)

        // Modifying a referenced file invalidates the digest and triggers a rebuild.
        try Data("CA-v2".utf8).write(to: pemURL)
        let built3 = try await manager.buildImage(
            coverfileURL: coverfileURL,
            contextDirectory: ctxDir,
            tag: "demo:v2"
        )
        #expect(built3.id != built1.id)
        #expect(driver.snapshot().launches.count == 2)

        // Quoted RUN line + escaped \\ + mid-continuation comment parse accurately
        let complexCoverfile = """
        # leading comment

        FROM ios:26.2-jb
        RUN echo "don't strip quotes" \\
        # comment inside continuation
            && echo "done\\\\"
        """
        let complexParsed = try MCCoverfileParser.parse(contents: complexCoverfile)
        #expect(complexParsed.steps.count == 2)
        if case let .run(cmd) = complexParsed.steps[1].instruction {
            #expect(cmd.contains("\"don't strip quotes\""))
        } else {
            Issue.record("Expected RUN instruction")
        }

        // Failing step cleans up temporary build VM without leaving orphan running containers.
        driver.daemon.mutate { $0.failOnAppsRefresh = true }
        try Data("CA-v3".utf8).write(to: pemURL)
        await #expect(throws: MCRuntimeError.self) {
            _ = try await manager.buildImage(
                coverfileURL: coverfileURL,
                contextDirectory: ctxDir,
                tag: "demo:fail"
            )
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        #expect(!driver.snapshot().deletedVMs.isEmpty)
    }
}
