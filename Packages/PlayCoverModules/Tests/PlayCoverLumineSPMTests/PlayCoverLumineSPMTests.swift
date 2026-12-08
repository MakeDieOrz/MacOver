import CoreGraphics
import CPlayCoverLumineShm
import CryptoKit
import Darwin
import Foundation
@testable import PlayCoverCore
@testable import PlayCoverKeymapping
@testable import PlayCoverLumine
import Testing

private final class LumineMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override static func canInit(with request: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: NSError(domain: "MockURLProtocol", code: -1))
            return
        }
        do {
            let reqCopy = Self.materializeBody(request)
            let (response, data) = try handler(reqCopy)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func materializeBody(_ request: URLRequest) -> URLRequest {
        var mutable = request
        if mutable.httpBody == nil, let stream = mutable.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buf, maxLength: buf.count)
                if read <= 0 { break }
                data.append(buf, count: read)
            }
            mutable.httpBody = data
        }
        return mutable
    }
}

@Suite(.serialized)
struct PlayCoverLumineSPMTests {
    private static func fixturesDir() throws -> URL {
        if let bundleURL = Bundle.module.resourceURL?.appendingPathComponent("Fixtures", isDirectory: true),
           FileManager.default.fileExists(atPath: bundleURL.path) {
            return bundleURL
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
    }

    private static func loadFixture(_ name: String) throws -> Data {
        let url = try fixturesDir().appendingPathComponent(name, isDirectory: false)
        return try Data(contentsOf: url)
    }

    private static func makeMockSessionConfig() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [LumineMockURLProtocol.self]
        return cfg
    }

    private static func makeSampleImage(
        width: Int = 64,
        height: Int = 64,
        red: CGFloat = 0.25,
        green: CGFloat = 0.5,
        blue: CGFloat = 0.75
    ) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: red, green: green, blue: blue, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    @Test
    func cc0FixturesDecodeCleanly() throws {
        let healthInstant = try JSONDecoder().decode(
            LumineHealthResponse.self,
            from: Self.loadFixture("health_instant.json")
        )
        #expect(healthInstant.reasoning == false)
        #expect(healthInstant.isProtocolV1Compatible)

        let healthReasoning = try JSONDecoder().decode(
            LumineHealthResponse.self,
            from: Self.loadFixture("health_reasoning.json")
        )
        #expect(healthReasoning.reasoning == true)
        #expect(healthReasoning.reasoningHistoryRounds == 15)

        let handshakeTCP = try JSONDecoder().decode(
            LumineHandshakeReady.self,
            from: Self.loadFixture("handshake_tcp.json")
        )
        #expect(handshakeTCP.isValid)

        let handshakeUnix = try JSONDecoder().decode(
            LumineHandshakeReady.self,
            from: Self.loadFixture("handshake_unix.json")
        )
        #expect(handshakeUnix.isValid)

        let stderrLines = try String(data: Self.loadFixture("stderr_lifecycle.jsonl"), encoding: .utf8)?
            .split(separator: "\n") ?? []
        #expect(!stderrLines.isEmpty)
        for line in stderrLines {
            let evt = try JSONDecoder().decode(LumineStderrEvent.self, from: Data(line.utf8))
            #expect(!evt.event.isEmpty)
        }
    }

    @Test
    func wireClientReplaysFixturesAndEnforcesImmutability() async throws {
        let endpointURL = try #require(URL(string: "http://127.0.0.1:8000"))
        let endpoint = LumineEndpoint(displayName: "Local Mock", kind: .local, transport: .http(endpointURL))
        let secrets = InMemoryLumineSecretStore()
        try secrets.saveToken("secret-test-token", forAccount: endpoint.fingerprint)
        let suiteName = "lumine-wire-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let client = LumineWireClient(
            endpoint: endpoint,
            sessionConfiguration: Self.makeMockSessionConfig(),
            secretStore: secrets,
            consentStore: LuminePrivacyConsentStore(userDefaults: defaults)
        )

        let healthData = try Self.loadFixture("health_reasoning.json")
        let turnData = try Self.loadFixture("reasoning_turn_response.json")
        let resetData = try Self.loadFixture("reset_response.json")
        let busyData = try Self.loadFixture("error_409_busy.json")
        let base64Frame = try String(data: Self.loadFixture("sample_frame_1x1.b64"), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let imageURI = "data:image/png;base64,\(base64Frame)"

        LumineMockURLProtocol.handler = { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret-test-token")
            let url = req.url ?? endpointURL
            let path = url.path
            switch path {
            case "/health":
                let resp = try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                ))
                return (resp, healthData)
            case "/reset":
                let resp = try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                ))
                return (resp, resetData)
            case "/v1/chat/completions":
                let resp = try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                ))
                return (resp, turnData)
            default:
                let resp = try #require(HTTPURLResponse(
                    url: url,
                    statusCode: 409,
                    httpVersion: "HTTP/1.1",
                    headerFields: nil
                ))
                return (resp, busyData)
            }
        }

        let health = try await client.health()
        #expect(health.reasoning == true)

        let completion = try await client.chatCompletions(
            systemPrompt: "Session Prompt V1\n\n<instruction>Follow road</instruction>",
            imageDataURI: imageURI,
            options: LumineChatCompletionOptions(includeReasoningContext: true)
        )
        #expect(completion.choices.count == 1)

        // Mid-session prompt change without /reset must be blocked.
        do {
            _ = try await client.chatCompletions(
                systemPrompt: "Session Prompt V2\n\n<instruction>Different task</instruction>",
                imageDataURI: imageURI
            )
            Issue.record("Expected systemPromptChangedRequiresReset")
        } catch let err as LumineWireError {
            #expect(err == .systemPromptChangedRequiresReset)
        }

        _ = try await client.reset()
        _ = try await client.chatCompletions(
            systemPrompt: "Session Prompt V2\n\n<instruction>Different task</instruction>",
            imageDataURI: imageURI
        )

        // Verify 409 ActionOnlyViolation differentiation.
        LumineMockURLProtocol.handler = { req in
            let url = req.url ?? endpointURL
            let resp = try #require(HTTPURLResponse(
                url: url,
                statusCode: 409,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            ))
            let errBody = Data(
                #"{"error":{"message":"Call /reset before action_only","code":"action_only_violation"}}"#.utf8
            )
            return (resp, errBody)
        }
        await client.clearPinnedPromptSession()
        do {
            _ = try await client.chatCompletions(
                systemPrompt: "Prompt",
                imageDataURI: imageURI,
                options: LumineChatCompletionOptions(actionOnly: true)
            )
            Issue.record("Expected actionOnlyViolation")
        } catch let err as LumineWireError {
            if case .actionOnlyViolation = err {
                // expected
            } else {
                Issue.record("Unexpected wire error: \(err)")
            }
        }
    }

    @Test
    func endpointSecurityAndPrivacyConsentGate() async throws {
        let publicHTTP = LumineEndpoint(
            displayName: "Bad Remote",
            kind: .remote,
            transport: .http(try #require(URL(string: "http://8.8.8.8:8000")))
        )
        #expect(throws: LumineSecurityError.self) {
            try LumineEndpointSecurityPolicy.validate(endpoint: publicHTTP)
        }

        var lanHTTP = LumineEndpoint(
            displayName: "LAN GPU",
            kind: .remote,
            transport: .http(try #require(URL(string: "http://192.168.1.50:8000"))),
            allowInsecureLANHTTP: false
        )
        #expect(throws: LumineSecurityError.self) {
            try LumineEndpointSecurityPolicy.validate(endpoint: lanHTTP)
        }
        lanHTTP.allowInsecureLANHTTP = true
        try LumineEndpointSecurityPolicy.validate(endpoint: lanHTTP)

        let remoteHTTPS = LumineEndpoint(
            displayName: "Remote HTTPS",
            kind: .remote,
            transport: .http(try #require(URL(string: "https://gpu.example.com:8443")))
        )
        let suiteName = "lumine-consent-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let consent = LuminePrivacyConsentStore(userDefaults: defaults)
        #expect(consent.requiresConsent(for: remoteHTTPS))

        let base64Frame = try String(data: Self.loadFixture("sample_frame_1x1.b64"), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let client = LumineWireClient(
            endpoint: remoteHTTPS,
            sessionConfiguration: Self.makeMockSessionConfig(),
            consentStore: consent
        )
        do {
            _ = try await client.chatCompletions(
                systemPrompt: "Test",
                imageDataURI: "data:image/png;base64,\(base64Frame)"
            )
            Issue.record("Expected privacyConsentRequired before user consent")
        } catch let err as LumineWireError {
            if case .privacyConsentRequired = err {
                // expected
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }

        consent.grantConsent(for: remoteHTTPS)
        #expect(!consent.requiresConsent(for: remoteHTTPS))
    }

    @Test
    func actionParserAndSafetyGuardAndContinuity() throws {
        let instantResp = try JSONDecoder().decode(
            LumineChatCompletionResponse.self,
            from: Self.loadFixture("instant_turn_response.json")
        )
        let parsedInstant = try LumineActionParser.parse(instantResp.choices[0].message.content)
        #expect(!parsedInstant.hasThought)
        #expect(parsedInstant.dx == 120)
        #expect(parsedInstant.dy == -15)
        #expect(parsedInstant.slices.count == 6)

        let badThinkContent = "<think>nope</think><|action_start|>0 0 0"
            + "<|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_sep|><|action_end|>"
        #expect(throws: LumineActionParseError.forbiddenThinkTag) {
            _ = try LumineActionParser.parse(badThinkContent)
        }

        let guardEngine = LumineSafetyGuard()
        let unsafeTurn = LumineParsedTurn(
            thought: nil,
            dx: 60,
            dy: 0,
            wheel: 0,
            slices: [
                LumineActionSlice(tokens: ["Cmd+Q", "Ctrl+C", "Option", "W", "E"]),
                LumineActionSlice(tokens: ["Alt"]),
                LumineActionSlice(tokens: ["Alt", "LB"]),
                LumineActionSlice(tokens: ["W"]),
                LumineActionSlice(tokens: ["Alt+2", "W"]),
                LumineActionSlice(tokens: ["W", "Shift"])
            ]
        )
        let slices = guardEngine.sanitizeTurn(unsafeTurn)
        #expect(slices.count == 6)
        // Slice 0: Cmd+Q, Ctrl+C, Option stripped -> only W(26) and E(8), still cameraRotate
        #expect(slices[0].keyCodes == [26, 8])
        #expect(slices[0].desiredMode == .cameraRotate)
        // Slice 1 & 2: Alt held -> arbitraryClick
        #expect(slices[1].desiredMode == .arbitraryClick)
        #expect(slices[2].desiredMode == .arbitraryClick)
        #expect((slices[2].mouseButtons & 1) != 0)
        // Slice 3: Alt released -> immediately back to cameraRotate
        #expect(slices[3].desiredMode == .cameraRotate)
        // Slice 4: Alt+2 burst -> stays cameraRotate and maps digit 2 (31)
        #expect(slices[4].desiredMode == .cameraRotate)
        #expect(slices[4].keyCodes.contains(31))

        let continuity = LumineActionContinuity()
        let moveAndSkillSlice = LuminePreparedSlice(
            desiredMode: .cameraRotate,
            keyCodes: [26, 8, 225], // W, E, Shift
            mouseButtons: 1,
            dx: 20,
            dy: 5,
            wheel: 0,
            cursorNormX: 0.5,
            cursorNormY: 0.5,
            hasCursorPos: false,
            linearCamera: true
        )
        continuity.update(from: moveAndSkillSlice, hasThought: false, frameAnalysis: nil)
        let cont = try #require(continuity.continuationSlice())
        // Only pure movement (W=26) is extended; E, Shift, mouseButtons, and dx/dy are cleared!
        #expect(cont.keyCodes == [26])
        #expect(cont.mouseButtons == 0)
        #expect(cont.dx == 0 && cont.dy == 0)

        // Thought frame or scene cut clears continuity immediately.
        continuity.update(from: moveAndSkillSlice, hasThought: true, frameAnalysis: nil)
        #expect(continuity.continuationSlice() == nil)
    }

    @Test
    func frameAnalyzerVirtualCursorAndEvalRecorder() throws {
        let analyzer = LumineFrameAnalyzer(loadingStaticFramesRequired: 2)
        let darkFrame = try Self.makeSampleImage(red: 0.02, green: 0.02, blue: 0.02)
        let first = analyzer.analyze(image: darkFrame)
        #expect(!first.isLoadingScreen)
        let second = analyzer.analyze(image: darkFrame)
        #expect(second.isLoadingScreen)
        #expect(second.isNoProgress)

        let brightFrame = try Self.makeSampleImage(red: 0.9, green: 0.9, blue: 0.9)
        let cut = analyzer.analyze(image: brightFrame)
        #expect(cut.isSceneCut)
        #expect(!cut.isLoadingScreen)

        let cursorFrame = try LumineVirtualCursorCompositor.renderFrame(
            from: darkFrame,
            preset: .local448p,
            drawCursor: true,
            cursorNormX: 0.5,
            cursorNormY: 0.5
        )
        let noCursorFrame = try LumineVirtualCursorCompositor.renderFrame(
            from: darkFrame,
            preset: .local448p,
            drawCursor: false
        )
        #expect(cursorFrame.pixelSize == CGSize(width: 800, height: 448))
        #expect(cursorFrame.image.colorSpace?.name == CGColorSpace.sRGB)
        #expect(cursorFrame.jpegData != noCursorFrame.jpegData)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumine-eval-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let recorder = try LumineEvalRecorder(
            sessionDirectory: tempDir,
            bundleID: "com.example.game",
            templateID: "generic-action-rpg",
            maxFrames: 2
        )
        let turn = LumineParsedTurn(
            thought: nil,
            dx: 0,
            dy: 0,
            wheel: 0,
            slices: Array(repeating: LumineActionSlice(tokens: ["W"]), count: 6)
        )
        #expect(try recorder.record(
            jpegData: noCursorFrame.jpegData,
            latencyMs: 1.5,
            controlMode: "cameraRotate",
            meanAbsoluteDelta: 0.01,
            parsedTurn: turn
        ))
        #expect(try recorder.record(
            jpegData: cursorFrame.jpegData,
            latencyMs: 2.0,
            controlMode: "arbitraryClick",
            meanAbsoluteDelta: 0.02,
            parsedTurn: turn
        ))
        #expect(try !recorder.record(
            jpegData: noCursorFrame.jpegData,
            latencyMs: 2.5,
            controlMode: "cameraRotate",
            meanAbsoluteDelta: 0.03,
            parsedTurn: turn
        ))
        #expect(recorder.frameCount == 2)
    }

    @Test
    func shmClientRejectsSymlinksAndRoundTripsWithGuestStatus() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumine-shm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let client = LuminePlayToolsSHMClient(bundleID: "com.example.testgame", baseDirectoryURL: baseDir)
        try client.openAndInitialize()
        try client.setAgentActive(true)

        let fdCheck = Darwin.open(client.shmFileURL.path, O_RDONLY | O_NOFOLLOW)
        #expect(fdCheck >= 0)
        var initialHost = pt_synth_host_page_t()
        let initialRead = withUnsafeMutableBytes(of: &initialHost) { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.pread(fdCheck, base, MemoryLayout<pt_synth_host_page_t>.size, 0)
        }
        _ = Darwin.close(fdCheck)
        #expect(initialRead == MemoryLayout<pt_synth_host_page_t>.size)
        #expect(initialHost.active == 1)
        #expect(initialHost.heartbeat_ns > 0)

        #expect(client.sendHeartbeat())

        let slice = LuminePreparedSlice(
            desiredMode: .cameraRotate,
            keyCodes: [26, 225],
            mouseButtons: 1,
            dx: 12.5,
            dy: -3.0,
            wheel: 0,
            cursorNormX: 0.5,
            cursorNormY: 0.5,
            hasCursorPos: false,
            linearCamera: true,
            endCameraSwipe: false,
            cameraScale: 1.2
        )
        try await client.applySlice(slice)

        // Simulate guest reading host page & publishing status page via pread/pwrite.
        let fd = Darwin.open(client.shmFileURL.path, O_RDWR | O_NOFOLLOW)
        #expect(fd >= 0)
        defer { if fd >= 0 { _ = Darwin.close(fd) } }

        var hostPage = pt_synth_host_page_t()
        let hostRead = withUnsafeMutableBytes(of: &hostPage) { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.pread(fd, base, MemoryLayout<pt_synth_host_page_t>.size, 0)
        }
        #expect(hostRead == MemoryLayout<pt_synth_host_page_t>.size)
        #expect(hostPage.magic == PT_SYNTH_SHM_MAGIC)
        #expect(hostPage.active == 1)
        #expect(hostPage.heartbeat_ns >= initialHost.heartbeat_ns)
        #expect(hostPage.write_index == 1)
        #expect(hostPage.slots.0.dx == 12.5)

        var guestPage = pt_synth_guest_page_t()
        guestPage.magic = PT_SYNTH_SHM_MAGIC
        guestPage.version = PT_SYNTH_SHM_VERSION
        guestPage.guest_pid = 4242
        guestPage.status_seq = 2
        guestPage.last_consumed_seq = 1
        guestPage.actual_mode = LumineControlMode.textInput.rawValue
        guestPage.agent_attached = 1
        guestPage.guard_trip_reason = LuminePaymentGuardReason.storeKit.rawValue
        let detailBytes = Array("SKPaymentQueue.addPayment:".utf8)
        withUnsafeMutableBytes(of: &guestPage.guard_trip_detail) { raw in
            for (i, b) in detailBytes.enumerated() where i < raw.count - 1 {
                raw[i] = b
            }
        }
        let guestWritten = withUnsafeBytes(of: &guestPage) { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.pwrite(fd, base, MemoryLayout<pt_synth_guest_page_t>.size, off_t(PT_SYNTH_PAGE_SIZE))
        }
        #expect(guestWritten == MemoryLayout<pt_synth_guest_page_t>.size)

        let feedback = try #require(await client.pollFeedback())
        #expect(feedback.guestPID == 4242)
        #expect(feedback.actualMode == .textInput)
        #expect(feedback.guardTripReason == .storeKit)
        #expect(feedback.guardTripDetail == "SKPaymentQueue.addPayment:")

        client.releaseAllInputsSync()
        var releasedHost = pt_synth_host_page_t()
        let releasedRead = withUnsafeMutableBytes(of: &releasedHost) { raw -> ssize_t in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.pread(fd, base, MemoryLayout<pt_synth_host_page_t>.size, 0)
        }
        #expect(releasedRead == MemoryLayout<pt_synth_host_page_t>.size)
        #expect(releasedHost.active == 0)
        #expect(releasedHost.heartbeat_ns == 0)
        #expect(!client.sendHeartbeat())

        // Symlink trap check
        let linkTarget = baseDir.appendingPathComponent("evil.txt")
        try Data("x".utf8).write(to: linkTarget)
        let symDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumine-shm-sym-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: symDir) }
        try FileManager.default.createDirectory(at: symDir, withIntermediateDirectories: true)
        let symPath = symDir.appendingPathComponent("com.example.symlink.shm")
        try FileManager.default.createSymbolicLink(at: symPath, withDestinationURL: linkTarget)
        let symClient = LuminePlayToolsSHMClient(bundleID: "com.example.symlink", baseDirectoryURL: symDir)
        do {
            try symClient.openAndInitialize()
            Issue.record("Expected symlink rejection")
        } catch let err as LumineSHMError {
            if case .symlinkRejected = err {
                // expected
            } else {
                Issue.record("Unexpected error: \(err)")
            }
        }
    }

    @Test
    func promptCatalogAndImmutableSession() {
        let genshin = LuminePromptCatalog.recommendedTemplate(forBundleID: "com.miHoYo.Yuanshen")
        #expect(genshin.id == "genshin-impact")

        var map = Keymap(bundleIdentifier: "com.miHoYo.Yuanshen")
        map.buttonModels.append(ButtonModel(
            keyCode: 8,
            keyName: "E",
            transform: KeyModelTransform(size: 5, xCoord: 0.8, yCoord: 0.7),
            semanticDescription: "Elemental Skill"
        ))
        let rendered = LuminePromptCatalog.renderSystemPrompt(
            template: genshin,
            keymap: map,
            instruction: "Collect sweet flowers"
        )
        #expect(rendered.contains("Elemental Skill"))
        #expect(rendered.hasSuffix("<instruction>Collect sweet flowers</instruction>"))

        let session = LumineSystemPromptSession()
        #expect(session.startOrVerifySession(renderedPrompt: rendered))
        #expect(!session.requiresReset(for: rendered))
        #expect(session.requiresReset(for: rendered + " "))
    }

    @Test
    func keymapSemanticDescriptionIsOptionalAndRoundTrips() throws {
        let legacyJSON = #"""
        {
          "buttonModels": [
            { "keyCode": 8, "keyName": "E", "transform": { "size": 5, "xCoord": 0.8, "yCoord": 0.7 } }
          ],
          "draggableButtonModels": [],
          "joystickModel": [],
          "mouseAreaModel": [
            { "keyName": "Mouse", "transform": { "size": 25, "xCoord": 0.5, "yCoord": 0.5 } }
          ],
          "bundleIdentifier": "com.example.game",
          "version": "2.0.0"
        }
        """#
        let legacyDecoded = try JSONDecoder().decode(Keymap.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.buttonModels.first?.semanticDescription == nil)
        #expect(legacyDecoded.mouseAreaModel.first?.semanticDescription == nil)

        var annotated = legacyDecoded
        annotated.buttonModels[0].semanticDescription = "Elemental Skill"
        annotated.mouseAreaModel[0].semanticDescription = "Free Camera"
        let reencoded = try JSONEncoder().encode(annotated)
        let roundTripped = try JSONDecoder().decode(Keymap.self, from: reencoded)
        #expect(roundTripped.buttonModels[0].semanticDescription == "Elemental Skill")
        #expect(roundTripped.mouseAreaModel[0].semanticDescription == "Free Camera")
    }

    @Test
    func runtimeVerifierEnforcesEd25519HashesCDHashQuarantineAndSuspendedSpawn() throws {
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumine-runtime-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        // Build a minimal real arm64 Mach-O test binary signed with Hardened Runtime (--options runtime).
        let cSrcURL = workDir.appendingPathComponent("mini_server.c")
        let miniBinURL = workDir.appendingPathComponent("mini_server")
        let cSource = """
        #include <stdio.h>
        #include <unistd.h>
        int main(int argc, char **argv) {
            (void)argc; (void)argv;
            char tok[256];
            if (!fgets(tok, sizeof(tok), stdin)) return 1;
            printf(
                "{\\\"ready\\\":true,\\\"port\\\":18080,\\\"unixSocket\\\":null,"
                "\\\"protocolVersion\\\":\\\"1.0\\\",\\\"pid\\\":%d}\\n",
                getpid()
            );
            fflush(stdout);
            while (fgets(tok, sizeof(tok), stdin) != NULL) {}
            return 0;
        }
        """
        try Data(cSource.utf8).write(to: cSrcURL)

        let clangProc = Process()
        clangProc.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        clangProc.arguments = ["-arch", "arm64", cSrcURL.path, "-o", miniBinURL.path]
        try clangProc.run()
        clangProc.waitUntilExit()
        try #require(clangProc.terminationStatus == 0)

        let signProc = Process()
        signProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signProc.arguments = ["-s", "-", "--options", "runtime", "--force", miniBinURL.path]
        try signProc.run()
        signProc.waitUntilExit()
        try #require(signProc.terminationStatus == 0)

        let exeInfo = try LumineRuntimeVerifier.inspectStaticExecutable(at: miniBinURL)
        #expect(exeInfo.hasHardenedRuntime)
        #expect(exeInfo.cdhashHex.count == 40)

        // Ephemeral Ed25519 keypair
        let privKey = Curve25519.Signing.PrivateKey()
        let pubKeyBase64 = privKey.publicKey.rawRepresentation.base64EncodedString()
        let keyId = "test-key-v1"
        let trustStore = try LuminePinnedTrustStore(keys: [
            LuminePublicKeyRecord(keyId: keyId, role: .current, publicKeyBase64: pubKeyBase64)
        ])

        let runtimeRoot = workDir.appendingPathComponent("Modules/lumine", isDirectory: true)
        let modelsRoot = workDir.appendingPathComponent("Models", isDirectory: true)
        let manager = LumineExternalRuntimeManager(
            runtimeRootURL: runtimeRoot,
            modelsRootURL: modelsRoot,
            trustStore: trustStore
        )

        let staging = try manager.createStagingDirectory()
        let stagedBinDir = staging.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedBinDir, withIntermediateDirectories: true)
        let stagedBin = stagedBinDir.appendingPathComponent("macover-lumine-server")
        try FileManager.default.copyItem(at: miniBinURL, to: stagedBin)

        // Attach quarantine xattr manually to verify failure preserves it and success clears it.
        let qVal = Data("0081;65600000;Safari;".utf8)
        _ = qVal.withUnsafeBytes { raw in
            setxattr(stagedBin.path, "com.apple.quarantine", raw.baseAddress, qVal.count, 0, XATTR_NOFOLLOW)
        }

        let (binSha, binSize) = try LumineRuntimeVerifier.sha256AndSizeNoFollow(at: stagedBin.path)
        let manifest = LumineRuntimeManifest(
            id: "lumine-mock",
            version: "0.1.0",
            protocolVersion: "1.0",
            minHostVersion: "1.0.0",
            keyId: keyId,
            executables: [LumineManifestExecutable(path: "bin/macover-lumine-server", cdhash: exeInfo.cdhashHex)],
            files: [LumineManifestFileEntry(
                path: "bin/macover-lumine-server",
                sha256: binSha,
                size: binSize,
                mode: "0755"
            )]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let manifestData = try encoder.encode(manifest)
        let manifestURL = staging.appendingPathComponent("manifest.json")
        try manifestData.write(to: manifestURL)

        let sigBytes = try privKey.signature(for: manifestData)
        let sigEnvelope = LumineSignatureEnvelope(
            algorithm: "ed25519",
            keyId: keyId,
            signature: sigBytes.base64EncodedString()
        )
        let sigData = try encoder.encode(sigEnvelope)
        let sigURL = staging.appendingPathComponent("manifest.json.sig")
        try sigData.write(to: sigURL)

        // 1. Unexpected extra file must fail AND must NOT strip quarantine xattr.
        let extraFile = staging.appendingPathComponent("rogue.txt")
        try Data("rogue".utf8).write(to: extraFile)
        do {
            _ = try manager.installFromVerifiedStaging(stagingDir: staging)
            Issue.record("Expected unexpectedExtraFile failure")
        } catch let err as LumineVerificationError {
            #expect(err == .unexpectedExtraFile("rogue.txt"))
        }
        #expect(getxattr(stagedBin.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0)
        try FileManager.default.removeItem(at: extraFile)

        // 2. Valid install succeeds atomically & clears quarantine xattr.
        let installed = try manager.installFromVerifiedStaging(stagingDir: staging)
        #expect(installed.version == "0.1.0")
        #expect(getxattr(installed.executableURL.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) < 0)

        let resolved = try manager.resolveCurrentRuntime()
        #expect(resolved.cdhashHex == exeInfo.cdhashHex)

        // 3. Suspended-start + cdhash verification + stdin token + stdout handshake spawn test.
        let managed = try LumineSubprocessLauncher.launch(
            options: LumineSubprocessLauncher.LaunchOptions(
                runtimeInfo: resolved,
                runtimeRootURL: runtimeRoot,
                preferUnixSocket: false,
                handshakeTimeoutSeconds: 5.0,
                verifyLiveProcessCDHash: true
            )
        )
        #expect(managed.isRunning)
        #expect(managed.handshake.port == 18080)
        let exitCode = managed.stopGracefully(waitSeconds: 2.0)
        #expect(exitCode == 0)

        // 4. Expired signed index must be rejected.
        let expiredIndex = LumineReleaseIndex(
            id: "lumine-mock",
            keyId: keyId,
            generatedAt: "2020-01-01T00:00:00Z",
            notAfter: "2021-01-01T00:00:00Z",
            versions: []
        )
        let indexData = try encoder.encode(expiredIndex)
        let indexSig = LumineSignatureEnvelope(
            algorithm: "ed25519",
            keyId: keyId,
            signature: try privKey.signature(for: indexData).base64EncodedString()
        )
        let indexSigData = try encoder.encode(indexSig)
        #expect(throws: LumineVerificationError.indexExpired("2021-01-01T00:00:00Z")) {
            _ = try LumineRuntimeVerifier.verifySignedIndex(
                indexData: indexData,
                signatureData: indexSigData,
                trustStore: trustStore
            )
        }
    }

    @Test
    func liveMockServerEndToEndLifecycleWhenConfigured() async throws {
        guard let mockPath = ProcessInfo.processInfo.environment["MACOVER_LUMINE_MOCK_BIN"],
              !mockPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        let mockURL = URL(fileURLWithPath: mockPath)
        let exeInfo = try LumineRuntimeVerifier.inspectStaticExecutable(at: mockURL)
        #expect(exeInfo.hasHardenedRuntime)

        let runtimeRoot = URL(fileURLWithPath: "/tmp/lm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: runtimeRoot) }
        try FileManager.default.createDirectory(at: runtimeRoot, withIntermediateDirectories: true)

        let runtimeInfo = LumineRuntimeInstallInfo(
            version: "0.0.0-mock",
            directoryURL: mockURL.deletingLastPathComponent(),
            executableURL: mockURL,
            cdhashHex: exeInfo.cdhashHex,
            metallibSha256: nil,
            isDebugOverride: true
        )

        // 1. Verify Unix Domain Socket launch + full HTTP/1.1 lifecycle over AF_UNIX.
        let managed = try LumineSubprocessLauncher.launch(
            options: LumineSubprocessLauncher.LaunchOptions(
                runtimeInfo: runtimeInfo,
                runtimeRootURL: runtimeRoot,
                preferUnixSocket: true,
                handshakeTimeoutSeconds: 10.0,
                verifyLiveProcessCDHash: true
            )
        )
        #expect(managed.isRunning)
        #expect(managed.handshake.unixSocket != nil)

        let client = LumineWireClient(
            endpoint: managed.endpoint,
            overrideBearerToken: managed.bearerToken
        )

        let health = try await client.health()
        #expect(health.status == .ok)
        #expect(health.isProtocolV1Compatible)

        let template = LuminePromptCatalog.recommendedTemplate(forBundleID: "com.miHoYo.Yuanshen")
        let systemPrompt = LuminePromptCatalog.renderSystemPrompt(
            template: template,
            keymap: nil,
            instruction: "Look around and move forward"
        )
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bmpCtx = try #require(CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 64 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        let srcCG = try #require(bmpCtx.makeImage())
        let composited = try LumineVirtualCursorCompositor.renderFrame(
            from: srcCG,
            preset: .local544p,
            drawCursor: false
        )

        let completion = try await client.chatCompletions(
            systemPrompt: systemPrompt,
            imageDataURI: composited.dataURI
        )
        let rawContent = try #require(completion.choices.first?.message.content)
        let parsed = try LumineActionParser.parse(rawContent)
        #expect(parsed.slices.count == LumineActionParser.expectedSliceCount)

        let resetRes = try await client.reset()
        #expect(resetRes.status == "ok")

        let exitCode = managed.stopGracefully(waitSeconds: 3.0)
        #expect(exitCode == 0)

        // 2. Verify `--port 0` loopback TCP fallback handshake & /health.
        let tcpManaged = try LumineSubprocessLauncher.launch(
            options: LumineSubprocessLauncher.LaunchOptions(
                runtimeInfo: runtimeInfo,
                runtimeRootURL: runtimeRoot,
                preferUnixSocket: false,
                handshakeTimeoutSeconds: 10.0,
                verifyLiveProcessCDHash: true
            )
        )
        #expect(tcpManaged.isRunning)
        #expect((tcpManaged.handshake.port ?? 0) > 0)
        let tcpClient = LumineWireClient(
            endpoint: tcpManaged.endpoint,
            overrideBearerToken: tcpManaged.bearerToken
        )
        let tcpHealth = try await tcpClient.health()
        #expect(tcpHealth.status == .ok)
        #expect(tcpManaged.stopGracefully(waitSeconds: 3.0) == 0)
    }

    @Test
    func productionPinnedTrustStoreContainsCurrentAndNextKeys() throws {
        let store = LuminePinnedTrustStore.production
        #expect(store.keysByID.count == 2)
        let currentKey = try #require(store.keysByID["key-2026-01"])
        let nextKey = try #require(store.keysByID["key-2026-02"])
        #expect(currentKey.base64EncodedString() == "5AncTRgBpHR8De80qgHv7FFGlK+0VTQ1mNSBwgqRm6c=")
        #expect(nextKey.base64EncodedString() == "Elsihr1HVx4k7ssSU+tjO4lSR+orzvKJxnBJFuaCR3g=")
    }

    @Test
    func signedIndexOnlineInstallExtractsVerifiesRejectsTamperingAndIsIdempotent() async throws {
        struct MockFetcher: LumineRuntimeDataFetching {
            let responses: [String: Data]
            func fetchData(from url: URL) async throws -> Data {
                if let data = responses[url.absoluteString] {
                    return data
                }
                throw LumineRuntimeInstallError.downloadFailed(url.absoluteString, statusCode: 404)
            }
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumine-online-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workDir) }
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let payloadVersion = "0.2.0-test.1"
        let versionPayloadDir = workDir
            .appendingPathComponent("pack/versions/\(payloadVersion)/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: versionPayloadDir, withIntermediateDirectories: true)

        let cSrcURL = workDir.appendingPathComponent("mini_srv.c")
        let binURL = versionPayloadDir.appendingPathComponent("macover-lumine-server")
        let cSource = """
        #include <stdio.h>
        int main(void) { return 0; }
        """
        try Data(cSource.utf8).write(to: cSrcURL)

        let clang = Process()
        clang.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        clang.arguments = ["-arch", "arm64", cSrcURL.path, "-o", binURL.path]
        try clang.run()
        clang.waitUntilExit()
        try #require(clang.terminationStatus == 0)

        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["-s", "-", "--options", "runtime", "--force", binURL.path]
        try sign.run()
        sign.waitUntilExit()
        try #require(sign.terminationStatus == 0)

        let exeInfo = try LumineRuntimeVerifier.inspectStaticExecutable(at: binURL)
        let (binSha, binSize) = try LumineRuntimeVerifier.sha256AndSizeNoFollow(at: binURL.path)

        let archiveURL = workDir.appendingPathComponent("runtime.tar.gz")
        let tarProc = Process()
        tarProc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tarProc.arguments = [
            "-czf", archiveURL.path,
            "-C", workDir.appendingPathComponent("pack").path,
            "versions/\(payloadVersion)"
        ]
        try tarProc.run()
        tarProc.waitUntilExit()
        try #require(tarProc.terminationStatus == 0)
        let archiveData = try Data(contentsOf: archiveURL)
        let (archiveSha, archiveSize) = try LumineRuntimeVerifier.sha256AndSizeNoFollow(at: archiveURL.path)

        let symlinkPackDir = workDir.appendingPathComponent("sympack/versions/\(payloadVersion)/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkPackDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: symlinkPackDir.appendingPathComponent("evil-link").path,
            withDestinationPath: "/etc/passwd"
        )
        let symlinkArchiveURL = workDir.appendingPathComponent("symlink.tar.gz")
        let symTarProc = Process()
        symTarProc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        symTarProc.arguments = [
            "-czf", symlinkArchiveURL.path,
            "-C", workDir.appendingPathComponent("sympack").path,
            "versions/\(payloadVersion)"
        ]
        try symTarProc.run()
        symTarProc.waitUntilExit()
        try #require(symTarProc.terminationStatus == 0)
        let symlinkArchiveData = try Data(contentsOf: symlinkArchiveURL)
        let (symlinkArchiveSha, symlinkArchiveSize) = try LumineRuntimeVerifier.sha256AndSizeNoFollow(
            at: symlinkArchiveURL.path
        )

        let privKey = Curve25519.Signing.PrivateKey()
        let keyId = "test-online-key"
        let trustStore = try LuminePinnedTrustStore(keys: [
            LuminePublicKeyRecord(
                keyId: keyId,
                role: .current,
                publicKeyBase64: privKey.publicKey.rawRepresentation.base64EncodedString()
            )
        ])

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let manifest = LumineRuntimeManifest(
            id: "lumine",
            version: payloadVersion,
            protocolVersion: "1.0",
            minHostVersion: "1.2.2",
            keyId: keyId,
            executables: [LumineManifestExecutable(path: "bin/macover-lumine-server", cdhash: exeInfo.cdhashHex)],
            files: [LumineManifestFileEntry(
                path: "bin/macover-lumine-server",
                sha256: binSha,
                size: binSize,
                mode: "0755"
            )]
        )
        let manifestData = try encoder.encode(manifest)
        let manifestSha = SHA256.hash(data: manifestData).map { String(format: "%02x", $0) }.joined()
        let manifestSigData = try encoder.encode(LumineSignatureEnvelope(
            algorithm: "ed25519",
            keyId: keyId,
            signature: try privKey.signature(for: manifestData).base64EncodedString()
        ))

        let base = "https://releases.lumine.test"
        func makeIndexData(sha: String, size: Int) throws -> (Data, Data) {
            let entry = LumineReleaseVersionEntry(
                version: payloadVersion,
                protocolVersion: "1.0",
                minHostVersion: "1.2.2",
                archiveUrl: "\(base)/runtime.tar.gz",
                archiveSha256: sha,
                archiveSize: size,
                manifestUrl: "\(base)/manifest.json",
                manifestSigUrl: "\(base)/manifest.json.sig",
                manifestSha256: manifestSha,
                cdhashes: [exeInfo.cdhashHex],
                channel: "mock"
            )
            let index = LumineReleaseIndex(
                id: "lumine",
                keyId: keyId,
                generatedAt: "2026-12-07T00:00:00Z",
                notAfter: "2028-12-07T00:00:00Z",
                latest: payloadVersion,
                versions: [entry]
            )
            let idxData = try encoder.encode(index)
            let idxSigData = try encoder.encode(LumineSignatureEnvelope(
                algorithm: "ed25519",
                keyId: keyId,
                signature: try privKey.signature(for: idxData).base64EncodedString()
            ))
            return (idxData, idxSigData)
        }

        let (validIdxData, validIdxSigData) = try makeIndexData(sha: archiveSha, size: archiveSize)
        let runtimeRoot = workDir.appendingPathComponent("Modules/lumine", isDirectory: true)
        let modelsRoot = workDir.appendingPathComponent("Models", isDirectory: true)
        let manager = LumineExternalRuntimeManager(
            runtimeRootURL: runtimeRoot,
            modelsRootURL: modelsRoot,
            trustStore: trustStore
        )

        // 1. Refuse plain HTTP URL.
        let insecureURL = try #require(URL(string: "http://releases.lumine.test/index.json"))
        let insecureOpts = LumineExternalRuntimeManager.SignedIndexInstallOptions(
            channel: .preview,
            indexURL: insecureURL,
            hostVersion: "1.3.0-alpha1"
        )
        do {
            _ = try await manager.installFromSignedIndex(
                options: insecureOpts,
                fetcher: MockFetcher(responses: [:])
            )
            Issue.record("Expected insecureURL error")
        } catch let err as LumineRuntimeInstallError {
            #expect(err == .insecureURL(insecureURL.absoluteString))
        }

        // 2. Reject tampered archive bytes before extraction.
        var tamperedBytes = archiveData
        tamperedBytes[0] ^= 0xFF
        let validIndexURL = try #require(URL(string: "\(base)/index.json"))
        let validOpts = LumineExternalRuntimeManager.SignedIndexInstallOptions(
            channel: .preview,
            indexURL: validIndexURL,
            hostVersion: "1.3.0-alpha1"
        )
        do {
            _ = try await manager.installFromSignedIndex(
                options: validOpts,
                fetcher: MockFetcher(responses: [
                    "\(base)/index.json": validIdxData,
                    "\(base)/index.json.sig": validIdxSigData,
                    "\(base)/manifest.json": manifestData,
                    "\(base)/manifest.json.sig": manifestSigData,
                    "\(base)/runtime.tar.gz": tamperedBytes
                ])
            )
            Issue.record("Expected archiveIntegrityMismatch")
        } catch let err as LumineRuntimeInstallError {
            if case .archiveIntegrityMismatch = err { } else {
                Issue.record("Unexpected error for tampered archive: \(err)")
            }
        }

        // 3. Reject archive containing a symlink before promoting to versions/.
        let (symIdxData, symIdxSigData) = try makeIndexData(sha: symlinkArchiveSha, size: symlinkArchiveSize)
        do {
            _ = try await manager.installFromSignedIndex(
                options: validOpts,
                fetcher: MockFetcher(responses: [
                    "\(base)/index.json": symIdxData,
                    "\(base)/index.json.sig": symIdxSigData,
                    "\(base)/manifest.json": manifestData,
                    "\(base)/manifest.json.sig": manifestSigData,
                    "\(base)/runtime.tar.gz": symlinkArchiveData
                ])
            )
            Issue.record("Expected unsafeArchive for symlink tarball")
        } catch let err as LumineRuntimeInstallError {
            if case .unsafeArchive = err { } else {
                Issue.record("Unexpected error for symlink tarball: \(err)")
            }
        }

        // 4. Valid signed install extracts, verifies cdhash/Hardened Runtime, flips current.
        let installed = try await manager.installFromSignedIndex(
            options: validOpts,
            fetcher: MockFetcher(responses: [
                "\(base)/index.json": validIdxData,
                "\(base)/index.json.sig": validIdxSigData,
                "\(base)/manifest.json": manifestData,
                "\(base)/manifest.json.sig": manifestSigData,
                "\(base)/runtime.tar.gz": archiveData
            ])
        )
        #expect(installed.version == payloadVersion)
        #expect(installed.cdhashHex == exeInfo.cdhashHex)
        #expect(try manager.resolveCurrentRuntime(requireHardenedRuntime: true).cdhashHex == exeInfo.cdhashHex)

        // 5. Idempotent re-run does not re-download the archive if existing version passes verification.
        let idempotent = try await manager.installFromSignedIndex(
            options: validOpts,
            fetcher: MockFetcher(responses: [
                "\(base)/index.json": validIdxData,
                "\(base)/index.json.sig": validIdxSigData
            ])
        )
        #expect(idempotent == installed)
    }

    @Test
    func liveCDNPreviewReleaseDownloadVerifyAndSuspendedLaunchWhenEnabled() async throws {
        guard ProcessInfo.processInfo.environment["MACOVER_LUMINE_LIVE_CDN_TEST"] == "1" else {
            return
        }

        let runtimeRoot = URL(fileURLWithPath: "/tmp/lm-cdn-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let modelsRoot = runtimeRoot.appendingPathComponent("Models", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: runtimeRoot) }

        let manager = LumineExternalRuntimeManager(
            runtimeRootURL: runtimeRoot,
            modelsRootURL: modelsRoot,
            trustStore: .production
        )
        let options = LumineExternalRuntimeManager.SignedIndexInstallOptions(
            channel: .preview,
            hostVersion: "1.3.0-alpha1",
            requireHardenedRuntime: true
        )
        let installed = try await manager.installFromSignedIndex(options: options)
        #expect(installed.version == "0.2.0-mock.1")
        #expect(installed.cdhashHex == "ec27ea82cd5b599dde624c099dcbae7c606865de")

        let resolved = try manager.resolveCurrentRuntime(requireHardenedRuntime: true)
        #expect(resolved.cdhashHex == installed.cdhashHex)

        let managed = try LumineSubprocessLauncher.launch(
            options: LumineSubprocessLauncher.LaunchOptions(
                runtimeInfo: resolved,
                runtimeRootURL: runtimeRoot,
                preferUnixSocket: true,
                handshakeTimeoutSeconds: 10.0,
                verifyLiveProcessCDHash: true
            )
        )
        #expect(managed.isRunning)
        #expect(managed.handshake.unixSocket != nil)

        let client = LumineWireClient(
            endpoint: managed.endpoint,
            overrideBearerToken: managed.bearerToken
        )
        let health = try await client.health()
        #expect(health.status == .ok)
        #expect(health.isProtocolV1Compatible)

        let template = LuminePromptCatalog.recommendedTemplate(forBundleID: "com.miHoYo.Yuanshen")
        let systemPrompt = LuminePromptCatalog.renderSystemPrompt(
            template: template,
            keymap: nil,
            instruction: "Look around and walk forward"
        )
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bmpCtx = try #require(CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 64 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        let srcCG = try #require(bmpCtx.makeImage())
        let composited = try LumineVirtualCursorCompositor.renderFrame(
            from: srcCG,
            preset: .local544p,
            drawCursor: false
        )

        let completion = try await client.chatCompletions(
            systemPrompt: systemPrompt,
            imageDataURI: composited.dataURI
        )
        let rawContent = try #require(completion.choices.first?.message.content)
        let parsed = try LumineActionParser.parse(rawContent)
        #expect(parsed.slices.count == LumineActionParser.expectedSliceCount)

        let resetRes = try await client.reset()
        #expect(resetRes.status == "ok")

        #expect(managed.stopGracefully(waitSeconds: 3.0) == 0)
    }

    @Test
    func localMLXMemoryGateExemptsPrereleaseHostOrRuntimeAndEnforcesStable() throws {
        #expect(LumineExternalRuntimeManager.isPrereleaseVersion("1.3.0-alpha1"))
        #expect(LumineExternalRuntimeManager.isPrereleaseVersion("0.2.0-mock.1"))
        #expect(LumineExternalRuntimeManager.isPrereleaseVersion("1.3.0-beta.2+134"))
        #expect(LumineExternalRuntimeManager.isPrereleaseVersion("v1.3.0-rc1"))

        #expect(!LumineExternalRuntimeManager.isPrereleaseVersion("1.3.0"))
        #expect(!LumineExternalRuntimeManager.isPrereleaseVersion("1.2.3"))
        #expect(!LumineExternalRuntimeManager.isPrereleaseVersion("1.3.0+134"))
        #expect(!LumineExternalRuntimeManager.isPrereleaseVersion("1.3.0-"))
        #expect(!LumineExternalRuntimeManager.isPrereleaseVersion(""))
        #expect(!LumineExternalRuntimeManager.isPrereleaseVersion(nil))

        let sixteenGB: UInt64 = 16 * 1024 * 1024 * 1024
        let twentyFourGB: UInt64 = 24 * 1024 * 1024 * 1024

        #expect(
            throws: LumineRuntimeInstallError.insufficientUnifiedMemory(
                availableBytes: sixteenGB,
                minimumBytes: twentyFourGB
            )
        ) {
            try LumineExternalRuntimeManager.validateLocalMLXMemory(
                physicalMemoryBytes: sixteenGB,
                hostVersion: "1.3.0",
                runtimeVersion: "1.0.0"
            )
        }

        #expect(
            throws: LumineRuntimeInstallError.insufficientUnifiedMemory(
                availableBytes: sixteenGB,
                minimumBytes: twentyFourGB
            )
        ) {
            try LumineExternalRuntimeManager.validateLocalMLXMemory(
                physicalMemoryBytes: sixteenGB,
                hostVersion: nil,
                runtimeVersion: nil
            )
        }

        try LumineExternalRuntimeManager.validateLocalMLXMemory(
            physicalMemoryBytes: sixteenGB,
            hostVersion: "1.3.0-alpha1",
            runtimeVersion: "1.0.0"
        )
        try LumineExternalRuntimeManager.validateLocalMLXMemory(
            physicalMemoryBytes: sixteenGB,
            hostVersion: "1.3.0",
            runtimeVersion: "0.2.0-mock.1"
        )
        try LumineExternalRuntimeManager.validateLocalMLXMemory(
            physicalMemoryBytes: twentyFourGB,
            hostVersion: "1.3.0",
            runtimeVersion: "1.0.0"
        )
    }
}
