import Compression
import CryptoKit
import Foundation
import Network
import Security
import Synchronization
import Testing
@testable import PlayCoverCore
@testable import PlayCoverNetwork

@Suite
struct PlayCoverNetworkSPMTests {
    private func evaluateTrust(leafDER: Data, rootDER: Data?, hostname: String) throws -> Bool {
        let leafCert = try #require(SecCertificateCreateWithData(nil, leafDER as CFData))
        let policy = SecPolicyCreateSSL(true, hostname as CFString)
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates(leafCert, policy, &trust)
        #expect(status == errSecSuccess)
        let unwrappedTrust = try #require(trust)
        if let rootDER {
            let rootCert = try #require(SecCertificateCreateWithData(nil, rootDER as CFData))
            SecTrustSetAnchorCertificates(unwrappedTrust, [rootCert] as CFArray)
            SecTrustSetAnchorCertificatesOnly(unwrappedTrust, false)
        }
        var error: CFError?
        return SecTrustEvaluateWithError(unwrappedTrust, &error)
    }

    @Test
    func generatedRootCAAndDynamicLeafVerifyCleanlyWithSecTrust() throws {
        let root = try X509CertificateGenerator.generateRootCA(commonName: "MacOver Test CA")
        let inspectedRoot = try X509CertificateInspector.inspect(
            der: root.certificateDER,
            label: "MacOver Test CA",
            source: .generatedBuiltIn
        )
        #expect(inspectedRoot.isCA)
        #expect(!inspectedRoot.isExpired)
        #expect(inspectedRoot.id.count == 64)

        let pem = X509CertificateInspector.exportPEM(der: root.certificateDER)
        let reparsed = try X509CertificateInspector.parseCertificates(from: Data(pem.utf8))
        #expect(reparsed == [root.certificateDER])

        let issuer = try X509LeafIssuer(
            rootCertificateDER: root.certificateDER,
            rootPrivateKeyDER: root.privateKeyDER
        )
        let apiLeafDER = try issuer.leafCertificateDER(for: "api.example.test")

        // Rejected without custom root anchor
        #expect(try !evaluateTrust(leafDER: apiLeafDER, rootDER: nil, hostname: "api.example.test"))
        // Trusted with custom root anchor for matching DNS hostname
        #expect(try evaluateTrust(leafDER: apiLeafDER, rootDER: root.certificateDER, hostname: "api.example.test"))
        // Rejected for mismatched hostname even with root anchor
        #expect(try !evaluateTrust(leafDER: apiLeafDER, rootDER: root.certificateDER, hostname: "wrong.example.test"))

        // IP literal SAN verification
        let ipLeafDER = try issuer.leafCertificateDER(for: "127.0.0.1")
        #expect(try evaluateTrust(leafDER: ipLeafDER, rootDER: root.certificateDER, hostname: "127.0.0.1"))
    }

    @Test
    func perAppCertificateStoreIsolationAndZeroPrivateKeyLeakage() throws {
        let fm = FileManager.default
        let rootDir = fm.temporaryDirectory.appendingPathComponent("cert-store-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: rootDir) }

        let certsDir = rootDir.appendingPathComponent("Certificates", isDirectory: true)
        let settingsDir = rootDir.appendingPathComponent("App Settings", isDirectory: true)
        let store = PerAppCertificateStore(certificatesBaseURL: certsDir, appSettingsBaseURL: settingsDir)

        let appA = "com.example.appA"
        let appB = "com.example.appB"

        let caA = try store.ensureBuiltInRootCA(for: appA)
        let externalCA = try X509CertificateGenerator.generateRootCA(commonName: "External Proxy CA")
        let importedB = try store.importCertificateData(
            Data(X509CertificateInspector.exportPEM(der: externalCA.certificateDER).utf8),
            label: "External CA",
            for: appB
        )
        #expect(importedB.count == 1)

        #expect(store.listCertificates(for: appA).map(\.id) == [caA.record.id])
        #expect(store.listCertificates(for: appB).map(\.id) == [importedB[0].id])

        // Private key stays inside Certificates/<bundleID>/ with 0600 permissions
        let privKeyURL = certsDir.appendingPathComponent(appA).appendingPathComponent("mitm-root-key.der")
        let attrs = try fm.attributesOfItem(atPath: privKeyURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        // Runtime certs live inside Certificates/<bundleID>/runtime.certs with ONLY public DER certs
        // and clean up any legacy App Settings/<bundleID>.plist.certs file
        try fm.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        let legacyCertsURL = settingsDir.appendingPathComponent("\(appA).plist.certs")
        try Data("legacy".utf8).write(to: legacyCertsURL)

        try store.syncRuntimeCertificates(for: appA, enabled: true)
        try store.syncRuntimeCertificates(for: appB, enabled: true)

        let runtimeAURL = try store.runtimeBundleURL(for: appA)
        #expect(runtimeAURL.path.hasSuffix("Certificates/\(appA)/runtime.certs"))
        #expect(!fm.fileExists(atPath: legacyCertsURL.path))
        let runtimeAData = try Data(contentsOf: runtimeAURL)
        let plistA = try PropertyListSerialization.propertyList(from: runtimeAData, format: nil) as? [String: Any]
        let certsA = try #require(plistA?["certificates"] as? [Data])
        #expect(certsA == [caA.certificateDER])
        #expect(runtimeAData.range(of: caA.privateKeyDER) == nil)

        // Disabling the cert or disabling custom CA injection removes runtime bundle
        try store.setCertificateEnabled(id: caA.record.id, enabled: false, for: appA)
        try store.syncRuntimeCertificates(for: appA, enabled: true)
        #expect(!fm.fileExists(atPath: runtimeAURL.path))

        try store.setCertificateEnabled(id: caA.record.id, enabled: true, for: appA)
        try store.syncRuntimeCertificates(for: appA, enabled: false)
        #expect(!fm.fileExists(atPath: runtimeAURL.path))

        store.removeAllData(for: appA)
        #expect(store.listCertificates(for: appA).isEmpty)
        #expect(store.listCertificates(for: appB).count == 1)
    }

    @Test
    func trafficCaptureStoreAndHARExporter() throws {
        let store = TrafficCaptureStore(bundleID: "com.example.har", maxEntries: 3, maxBodyBytes: 1024)
        for idx in 1...5 {
            store.append(MITMCaptureEntry(
                bundleID: "com.example.har",
                method: "POST",
                scheme: "https",
                host: "api.example.test",
                port: 443,
                path: "/v1/item/\(idx)",
                urlString: "https://api.example.test/v1/item/\(idx)",
                requestHeaders: ["Content-Type": "application/json"],
                requestBody: Data("{\"i\":\(idx)}".utf8),
                statusCode: 200,
                responseHeaders: ["Content-Type": "application/json"],
                responseBody: Data("{\"ok\":true}".utf8),
                durationMs: 12.5,
                disposition: .decrypted
            ))
        }
        let entries = store.entries()
        #expect(entries.count == 3)
        #expect(entries.first?.path == "/v1/item/3")
        #expect(entries.last?.path == "/v1/item/5")

        let harData = try store.exportHAR()
        let json = try #require(JSONSerialization.jsonObject(with: harData) as? [String: Any])
        let log = try #require(json["log"] as? [String: Any])
        #expect(log["version"] as? String == "1.2")
        let harEntries = try #require(log["entries"] as? [[String: Any]])
        #expect(harEntries.count == 3)
    }

    @Test
    func localMITMProxyServerEndToEndDecryptAndMockRules() async throws {
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MacOver Live MITM CA")
        let originCA = try X509CertificateGenerator.generateRootCA(commonName: "Origin CA")
        let originIssuer = try X509LeafIssuer(
            rootCertificateDER: originCA.certificateDER,
            rootPrivateKeyDER: originCA.privateKeyDER
        )
        let originIdentity = try originIssuer.makeSecIdentity(for: "origin.example.test")

        // Start a minimal HTTPS origin server on 127.0.0.1:0
        let originTLS = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(originTLS.securityProtocolOptions, originIdentity)
        sec_protocol_options_add_tls_application_protocol(originTLS.securityProtocolOptions, "http/1.1")
        let originParams = NWParameters(tls: originTLS, tcp: .init())
        originParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)

        let originListener = try NWListener(using: originParams)
        let originQueue = DispatchQueue(label: "test.origin.server")
        originListener.newConnectionHandler = { conn in
            conn.start(queue: originQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let raw = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let body = raw.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
                let respBody = "{\"echo\":\"\(body)\"}"
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" +
                    "Content-Length: \(respBody.utf8.count)\r\nConnection: close\r\n\r\n\(respBody)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        let originPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            originListener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let p = originListener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: p)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            originListener.start(queue: originQueue)
        }
        defer { originListener.cancel() }

        let captureStore = TrafficCaptureStore(bundleID: "com.example.mitmtest")
        let serverConfig = MITMServerConfiguration(
            bundleID: "com.example.mitmtest",
            listenPort: 0,
            mitmAllHosts: false,
            mitmHostPatterns: ["origin.example.test", "blocked.example.test"],
            enableNetworkRules: true,
            networkBlockMock200: true,
            blockedURLPatterns: ["||blocked.example.test"],
            captureBodies: true,
            hostOverrides: [
                "origin.example.test": "127.0.0.1",
                "tunnel.example.test": "127.0.0.1"
            ]
        )
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: serverConfig,
            captureStore: captureStore,
            upstreamTrustOverrideDER: originCA.certificateDER
        )
        let proxyPort = try await proxyServer.start()
        defer { Task { await proxyServer.stop() } }

        final class MITMTestDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
            let rootDER: Data
            init(rootDER: Data) { self.rootDER = rootDER }
            private func handle(
                _ challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) {
                guard let trust = challenge.protectionSpace.serverTrust,
                      let anchor = SecCertificateCreateWithData(nil, rootDER as CFData) else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, false)
                var err: CFError?
                if SecTrustEvaluateWithError(trust, &err) {
                    completionHandler(.useCredential, URLCredential(trust: trust))
                } else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                }
            }
            func urlSession(
                _ session: URLSession,
                didReceive challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) {
                handle(challenge, completionHandler: completionHandler)
            }
            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                didReceive challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) {
                handle(challenge, completionHandler: completionHandler)
            }
        }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: Int(proxyPort),
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: Int(proxyPort)
        ]
        let delegate = MITMTestDelegate(rootDER: mitmCA.certificateDER)
        let session = URLSession(configuration: sessionCfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        // 1. Live HTTPS MITM decrypt roundtrip
        let echoURL = try #require(URL(string: "https://origin.example.test:\(originPort)/v1/ping"))
        var request = URLRequest(url: echoURL)
        request.httpMethod = "POST"
        request.httpBody = Data("hello-mitm".utf8)
        let (respData, respObj) = try await session.data(for: request)
        let httpResp = try #require(respObj as? HTTPURLResponse)
        #expect(httpResp.statusCode == 200)
        #expect(String(data: respData, encoding: .utf8) == "{\"echo\":\"hello-mitm\"}")

        // 2. Blocked rule returns Mock 200 without upstream connection
        let blockedURL = try #require(URL(string: "https://blocked.example.test/telemetry"))
        let (mockData, mockObj) = try await session.data(from: blockedURL)
        let mockResp = try #require(mockObj as? HTTPURLResponse)
        #expect(mockResp.statusCode == 200)
        #expect(String(data: mockData, encoding: .utf8) == "{}")

        // 3. Unmatched host tunnels cleanly (originCA fails MITM-only trust while proxy logs .tunnel)
        let tunnelURL = try #require(URL(string: "https://tunnel.example.test:\(originPort)/tunnel"))
        await #expect(throws: (any Error).self) {
            _ = try await session.data(from: tunnelURL)
        }

        let entries = captureStore.entries()
        #expect(entries.count == 3)
        let decryptedEntry = try #require(entries.first { $0.path == "/v1/ping" })
        #expect(decryptedEntry.disposition == .decrypted)
        #expect(decryptedEntry.requestBody == Data("hello-mitm".utf8))
        #expect(decryptedEntry.responseBody == Data("{\"echo\":\"hello-mitm\"}".utf8))

        let mockedEntry = try #require(entries.first { $0.host == "blocked.example.test" })
        #expect(mockedEntry.disposition == .mocked200)

        let tunnelEntry = try #require(entries.first { $0.host == "tunnel.example.test" })
        #expect(tunnelEntry.disposition == .tunnel)
    }

    @Test
    func localMITMProxyServerHTTP11FramingExpectContinueAndNoDuplicateLeafCert() async throws {
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MacOver Framing MITM CA")
        let originCA = try X509CertificateGenerator.generateRootCA(commonName: "Framing Origin CA")
        let originIssuer = try X509LeafIssuer(
            rootCertificateDER: originCA.certificateDER,
            rootPrivateKeyDER: originCA.privateKeyDER
        )
        let originIdentity = try originIssuer.makeSecIdentity(for: "framing.example.test")

        let originTLS = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(originTLS.securityProtocolOptions, originIdentity)
        sec_protocol_options_add_tls_application_protocol(originTLS.securityProtocolOptions, "http/1.1")
        let originParams = NWParameters(tls: originTLS, tcp: .init())
        originParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)

        let capturedOriginHeaders = Mutex<[String]>([])
        let originListener = try NWListener(using: originParams)
        let originQueue = DispatchQueue(label: "test.framing.origin")
        originListener.newConnectionHandler = { conn in
            conn.start(queue: originQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let raw = String(data: data ?? Data(), encoding: .utf8) ?? ""
                capturedOriginHeaders.withLock { $0.append(raw) }
                let firstLine = raw.components(separatedBy: "\r\n").first ?? ""
                let resp: String
                if firstLine.contains("/no-content") {
                    resp = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
                } else {
                    let body = "{\"ok\":true}"
                    resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" +
                        "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                }
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        let originPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            originListener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let port = originListener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: port)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            originListener.start(queue: originQueue)
        }
        defer { originListener.cancel() }

        let captureStore = TrafficCaptureStore(bundleID: "com.example.framingtest")
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.framingtest",
                listenPort: 0,
                mitmAllHosts: true,
                hostOverrides: ["framing.example.test": "127.0.0.1"]
            ),
            captureStore: captureStore,
            upstreamTrustOverrideDER: originCA.certificateDER
        )
        let proxyPort = try await proxyServer.start()
        defer { Task { await proxyServer.stop() } }

        final class ChainInspectDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
            let rootDER: Data
            let observedChainCounts = Mutex<[Int]>([])
            init(rootDER: Data) { self.rootDER = rootDER }
            func urlSession(
                _ session: URLSession,
                didReceive challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) {
                guard let trust = challenge.protectionSpace.serverTrust,
                      let anchor = SecCertificateCreateWithData(nil, rootDER as CFData) else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                if let chain = SecTrustCopyCertificateChain(trust) {
                    observedChainCounts.withLock { $0.append(CFArrayGetCount(chain)) }
                }
                SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, false)
                var err: CFError?
                if SecTrustEvaluateWithError(trust, &err) {
                    completionHandler(.useCredential, URLCredential(trust: trust))
                } else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                }
            }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: Int(proxyPort),
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: Int(proxyPort)
        ]
        let delegate = ChainInspectDelegate(rootDER: mitmCA.certificateDER)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        // 1. Empty-body POST must emit Content-Length: 0 and verify non-duplicated leaf chain (count == 2)
        let emptyPostURL = try #require(
            URL(string: "https://framing.example.test:\(originPort)/empty-post")
        )
        var postReq = URLRequest(url: emptyPostURL)
        postReq.httpMethod = "POST"
        let (postData, postResp) = try await session.data(for: postReq)
        #expect((postResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: postData, encoding: .utf8) == "{\"ok\":true}")
        #expect(delegate.observedChainCounts.withLock { $0 }.allSatisfy { $0 == 2 })
        let originPostHeaders = capturedOriginHeaders.withLock { $0.first ?? "" }.lowercased()
        #expect(originPostHeaders.contains("content-length: 0"))

        // 2. 204 No Content must succeed cleanly
        let noContentURL = try #require(URL(string: "https://framing.example.test:\(originPort)/no-content"))
        let (noContentData, noContentResp) = try await session.data(from: noContentURL)
        #expect((noContentResp as? HTTPURLResponse)?.statusCode == 204)
        #expect(noContentData.isEmpty)

        // 3. Plain HTTP client sending Expect: 100-continue receives HTTP/1.1 100 Continue
        let plainParams = NWParameters.tcp
        plainParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let plainOrigin = try NWListener(using: plainParams)
        let plainQueue = DispatchQueue(label: "test.plain.origin")
        plainOrigin.newConnectionHandler = { conn in
            conn.start(queue: plainQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                let raw = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let body = raw.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        let plainPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            plainOrigin.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let port = plainOrigin.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: port)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            plainOrigin.start(queue: plainQueue)
        }
        defer { plainOrigin.cancel() }

        let tcpConn = NWConnection(
            host: "127.0.0.1",
            port: try #require(NWEndpoint.Port(rawValue: proxyPort)),
            using: .tcp
        )
        let rawQueue = DispatchQueue(label: "test.expect100.client")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            tcpConn.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state {
                    settled.withLock { $0 = true }
                    cont.resume()
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            tcpConn.start(queue: rawQueue)
        }
        defer { tcpConn.cancel() }

        let putHead = "PUT http://framing.example.test:\(plainPort)/upload HTTP/1.1\r\n" +
            "Host: framing.example.test:\(plainPort)\r\n" +
            "Expect: 100-continue\r\nContent-Length: 5\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            tcpConn.send(content: Data(putHead.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
        let interimData: Data = try await withCheckedThrowingContinuation { cont in
            tcpConn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: data ?? Data()) }
            }
        }
        #expect((String(data: interimData, encoding: .utf8) ?? "").contains("HTTP/1.1 100 Continue"))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            tcpConn.send(content: Data("hello".utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
        let finalData: Data = try await withCheckedThrowingContinuation { cont in
            tcpConn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: data ?? Data()) }
            }
        }
        let finalText = String(data: finalData, encoding: .utf8) ?? ""
        #expect(finalText.contains("200 OK") && finalText.contains("hello"))
        tcpConn.cancel()
    }

    @Test
    func localMITMProxyServerKeepAlivePlainHTTPAndErrorCapture() async throws {
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MacOver ErrorKeepAlive CA")

        // Upstream plain HTTP origin keeping one connection open across 2 requests
        let plainParams = NWParameters.tcp
        plainParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let plainOrigin = try NWListener(using: plainParams)
        let plainQueue = DispatchQueue(label: "test.keepalive.origin")
        plainOrigin.newConnectionHandler = { conn in
            conn.start(queue: plainQueue)
            @Sendable func serveNext() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, _ in
                    guard let data, !data.isEmpty else {
                        conn.cancel()
                        return
                    }
                    let text = String(data: data, encoding: .utf8) ?? ""
                    let body = text.contains("/second") ? "two" : "one"
                    let resp = "HTTP/1.1 200 OK\r\n" +
                        "Content-Length: \(body.utf8.count)\r\nConnection: keep-alive\r\n\r\n\(body)"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                        if isComplete {
                            conn.cancel()
                        } else {
                            serveNext()
                        }
                    })
                }
            }
            serveNext()
        }
        let plainPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            plainOrigin.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let port = plainOrigin.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: port)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            plainOrigin.start(queue: plainQueue)
        }
        defer { plainOrigin.cancel() }

        let captureStore = TrafficCaptureStore(bundleID: "com.example.keepalive")
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.keepalive",
                listenPort: 0,
                mitmAllHosts: true,
                hostOverrides: ["keepalive.example.test": "127.0.0.1"]
            ),
            captureStore: captureStore
        )
        let proxyPort = try await proxyServer.start()
        defer { Task { await proxyServer.stop() } }

        // 1. Two consecutive plain HTTP requests on the same socket
        let tcpConn = NWConnection(
            host: "127.0.0.1",
            port: try #require(NWEndpoint.Port(rawValue: proxyPort)),
            using: .tcp
        )
        let rawQueue = DispatchQueue(label: "test.keepalive.client")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            tcpConn.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state {
                    settled.withLock { $0 = true }
                    cont.resume()
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            tcpConn.start(queue: rawQueue)
        }
        defer { tcpConn.cancel() }

        let firstReq = "GET http://keepalive.example.test:\(plainPort)/first HTTP/1.1\r\n" +
            "Host: keepalive.example.test:\(plainPort)\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            tcpConn.send(content: Data(firstReq.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
        let firstRespData: Data = try await withCheckedThrowingContinuation { cont in
            tcpConn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: data ?? Data()) }
            }
        }
        #expect((String(data: firstRespData, encoding: .utf8) ?? "").contains("one"))

        let secondReq = "GET http://keepalive.example.test:\(plainPort)/second HTTP/1.1\r\n" +
            "Host: keepalive.example.test:\(plainPort)\r\nConnection: close\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            tcpConn.send(content: Data(secondReq.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
        let secondRespData: Data = try await withCheckedThrowingContinuation { cont in
            tcpConn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: data ?? Data()) }
            }
        }
        #expect((String(data: secondRespData, encoding: .utf8) ?? "").contains("two"))
        tcpConn.cancel()

        // 2. Client rejecting MITM CA during TLS handshake must record a .error entry
        let untrustCfg = URLSessionConfiguration.ephemeral
        untrustCfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: Int(proxyPort),
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: Int(proxyPort)
        ]
        let untrustSession = URLSession(configuration: untrustCfg)
        defer { untrustSession.invalidateAndCancel() }
        let untrustedURL = try #require(URL(string: "https://keepalive.example.test/pin-reject"))
        await #expect(throws: (any Error).self) {
            _ = try await untrustSession.data(from: untrustedURL)
        }

        // Wait briefly for server-side Task capture
        for _ in 0..<20 {
            if captureStore.entries().contains(where: { $0.disposition == .error }) {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        let captured = captureStore.entries()
        #expect(captured.contains { $0.path == "/first" && $0.disposition == .forwarded })
        #expect(captured.contains { $0.path == "/second" && $0.disposition == .forwarded })
        #expect(captured.contains {
            $0.host == "keepalive.example.test" && $0.disposition == .error && $0.method == "TLS"
        })
    }

    @Test
    func httpBodyDecoderDecompressesGzipDeflateBrotliAndHARExport() throws {
        let jsonString = #"{"hello":"world","count":42,"items":["a","b","c"]}"#
        let rawPayload = Data(jsonString.utf8)

        func compressWith(_ algorithm: compression_algorithm, data: Data) throws -> Data {
            try data.withUnsafeBytes { rawBuf in
                let srcPtr = try #require(rawBuf.bindMemory(to: UInt8.self).baseAddress)
                let dstCapacity = max(1024, data.count * 2 + 256)
                let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
                defer { dst.deallocate() }
                let written = compression_encode_buffer(dst, dstCapacity, srcPtr, data.count, nil, algorithm)
                #expect(written > 0)
                return Data(bytes: dst, count: written)
            }
        }

        func makeGzip(from uncompressed: Data, includeFName: Bool = false) throws -> Data {
            let compressedDeflate = try compressWith(COMPRESSION_ZLIB, data: uncompressed)
            var gzip = Data([0x1F, 0x8B, 0x08, includeFName ? 0x08 : 0x00, 0, 0, 0, 0, 0, 0xFF])
            if includeFName {
                gzip.append(contentsOf: "payload.json".utf8)
                gzip.append(0x00)
            }
            gzip.append(compressedDeflate)
            // RFC 1952 8-byte trailer (CRC32 placeholder + ISIZE LE)
            gzip.append(contentsOf: [0, 0, 0, 0])
            let isize = UInt32(truncatingIfNeeded: uncompressed.count).littleEndian
            withUnsafeBytes(of: isize) { gzip.append(contentsOf: $0) }
            return gzip
        }

        func makeZlib(from uncompressed: Data) throws -> Data {
            let compressedDeflate = try compressWith(COMPRESSION_ZLIB, data: uncompressed)
            var zlib = Data([0x78, 0x9C])
            zlib.append(compressedDeflate)
            zlib.append(contentsOf: [0, 0, 0, 0])
            return zlib
        }

        // 1. gzip with Content-Encoding & RFC 1952 FNAME header
        let gzipped = try makeGzip(from: rawPayload, includeFName: true)
        let gzipFmt = HTTPBodyDecoder.formatDisplayText(
            gzipped,
            headers: ["Content-Encoding": "gzip", "Content-Type": "application/json"]
        )
        #expect(!gzipFmt.isHex)
        #expect(gzipFmt.decoded.appliedEncodings == ["gzip"])
        #expect(!gzipFmt.decoded.decodingFailed)
        #expect(gzipFmt.text.contains("\"hello\" : \"world\""))

        // 2. gzip auto-detection by magic bytes without Content-Encoding header
        let gzipNoHeader = HTTPBodyDecoder.formatDisplayText(gzipped, headers: [:])
        #expect(!gzipNoHeader.isHex)
        #expect(gzipNoHeader.decoded.appliedEncodings == ["gzip"])
        #expect(gzipNoHeader.text.contains("\"count\" : 42"))

        // 3. deflate (RFC 1950 zlib-wrapped AND raw RFC 1951)
        let zlibData = try makeZlib(from: rawPayload)
        let zlibFmt = HTTPBodyDecoder.formatDisplayText(zlibData, headers: ["Content-Encoding": "deflate"])
        #expect(!zlibFmt.isHex)
        #expect(zlibFmt.decoded.appliedEncodings == ["deflate"])
        #expect(zlibFmt.text.contains("\"hello\" : \"world\""))

        let rawDeflate = try compressWith(COMPRESSION_ZLIB, data: rawPayload)
        let rawDeflateFmt = HTTPBodyDecoder.formatDisplayText(rawDeflate, headers: ["Content-Encoding": "deflate"])
        #expect(!rawDeflateFmt.isHex)
        #expect(rawDeflateFmt.text.contains("\"hello\" : \"world\""))

        // 4. Brotli & chained "gzip, br"
        let brotliData = try compressWith(COMPRESSION_BROTLI, data: rawPayload)
        let brotliFmt = HTTPBodyDecoder.formatDisplayText(brotliData, headers: ["Content-Encoding": "br"])
        #expect(!brotliFmt.isHex)
        #expect(brotliFmt.decoded.appliedEncodings == ["br"])
        #expect(brotliFmt.text.contains("\"hello\" : \"world\""))

        let chainedGzipThenBrotli = try compressWith(COMPRESSION_BROTLI, data: gzipped)
        let chainedFmt = HTTPBodyDecoder.formatDisplayText(
            chainedGzipThenBrotli,
            headers: ["Content-Encoding": "gzip, br"]
        )
        #expect(!chainedFmt.isHex)
        #expect(chainedFmt.decoded.appliedEncodings == ["br", "gzip"])
        #expect(chainedFmt.text.contains("\"hello\" : \"world\""))

        // 5. Max output truncation safety cap
        let largePlain = Data(repeating: 0x41, count: 4096)
        let largeGzip = try makeGzip(from: largePlain)
        let capped = HTTPBodyDecoder.decode(largeGzip, headers: ["Content-Encoding": "gzip"], maxOutputBytes: 1500)
        #expect(capped.outputTruncated)
        #expect(capped.data.count == 1500)

        // 6. Truly binary payload still formats as hex
        let binaryPayload = Data([0x08, 0x96, 0x01, 0x12, 0x00, 0xFF, 0xFE, 0xFD])
        let binaryFmt = HTTPBodyDecoder.formatDisplayText(binaryPayload, headers: [:])
        #expect(binaryFmt.isHex)
        #expect(binaryFmt.text.hasPrefix("08 96 01"))

        // 7. HARExporter writes decompressed JSON text without base64
        let harEntry = MITMCaptureEntry(
            bundleID: "com.example.har",
            method: "GET",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/data",
            urlString: "https://api.example.test/data",
            statusCode: 200,
            responseHeaders: ["Content-Encoding": "gzip", "Content-Type": "application/json"],
            responseBody: gzipped,
            durationMs: 12.0,
            disposition: .decrypted
        )
        let harJSON = try HARExporter.export(entries: [harEntry])
        let harText = try #require(String(data: harJSON, encoding: .utf8))
        #expect(harText.contains("\\\"hello\\\":\\\"world\\\""))
        #expect(!harText.contains("\"encoding\" : \"base64\""))
    }

    @Test
    func localMITMProxyServerCoalescesConnectRefusesFastAndPreservesWebSocket101() async throws {
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MacOver Regress MITM CA")
        let originCA = try X509CertificateGenerator.generateRootCA(commonName: "Regress Origin CA")
        let originIssuer = try X509LeafIssuer(
            rootCertificateDER: originCA.certificateDER,
            rootPrivateKeyDER: originCA.privateKeyDER
        )
        let originIdentity = try originIssuer.makeSecIdentity(for: "coalesce.example.test")

        let originTLS = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(originTLS.securityProtocolOptions, originIdentity)
        sec_protocol_options_add_tls_application_protocol(originTLS.securityProtocolOptions, "http/1.1")
        let originParams = NWParameters(tls: originTLS, tcp: .init())
        originParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)

        let originListener = try NWListener(using: originParams)
        let originQueue = DispatchQueue(label: "test.coalesce.origin")
        originListener.newConnectionHandler = { conn in
            conn.start(queue: originQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _, _, _, _ in
                let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        let originPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            originListener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let port = originListener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: port)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            originListener.start(queue: originQueue)
        }
        defer { originListener.cancel() }

        // Allocate and immediately close a loopback TCP socket to obtain an unbound dead port
        let deadSock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(deadSock >= 0)
        var deadAddr = sockaddr_in()
        deadAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        deadAddr.sin_family = sa_family_t(AF_INET)
        deadAddr.sin_port = 0
        deadAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindDeadRC = withUnsafePointer(to: &deadAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(deadSock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bindDeadRC == 0)
        var boundDeadLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &deadAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(deadSock, $0, &boundDeadLen)
            }
        }
        let deadPort = UInt16(bigEndian: deadAddr.sin_port)
        Darwin.close(deadSock)
        #expect(deadPort > 0)

        // WebSocket 101 origin listener
        let wsParams = NWParameters.tcp
        wsParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let wsListener = try NWListener(using: wsParams)
        let wsQueue = DispatchQueue(label: "test.ws101.origin")
        wsListener.newConnectionHandler = { conn in
            conn.start(queue: wsQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { _, _, _, _ in
                let reply = "HTTP/1.1 101 Switching Protocols\r\n" +
                    "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: dummy\r\n\r\n"
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
        }
        let wsPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            wsListener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let port = wsListener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: port)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            wsListener.start(queue: wsQueue)
        }
        defer { wsListener.cancel() }

        let captureStore = TrafficCaptureStore(bundleID: "com.example.mitmreg")
        let serverConfig = MITMServerConfiguration(
            bundleID: "com.example.mitmreg",
            listenPort: 0,
            mitmAllHosts: false,
            mitmHostPatterns: ["coalesce.example.test"],
            captureBodies: true,
            hostOverrides: [
                "coalesce.example.test": "127.0.0.1",
                "dead.example.test": "127.0.0.1",
                "ws.example.test": "127.0.0.1"
            ]
        )
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: serverConfig,
            captureStore: captureStore,
            upstreamTrustOverrideDER: originCA.certificateDER
        )
        let proxyPort = try await proxyServer.start()
        defer { Task { await proxyServer.stop() } }

        final class RegressDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
            let rootDER: Data
            init(rootDER: Data) { self.rootDER = rootDER }
            private func handle(
                _ challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) {
                guard let trust = challenge.protectionSpace.serverTrust,
                      let anchor = SecCertificateCreateWithData(nil, rootDER as CFData) else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, false)
                completionHandler(.useCredential, URLCredential(trust: trust))
            }
            func urlSession(
                _ session: URLSession,
                didReceive challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) { handle(challenge, completionHandler: completionHandler) }
            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                didReceive challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) { handle(challenge, completionHandler: completionHandler) }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: Int(proxyPort),
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: Int(proxyPort)
        ]
        let delegate = RegressDelegate(rootDER: mitmCA.certificateDER)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        // 1. Concurrent CONNECT requests to the same host coalesce through pendingTerminators
        let targetURL = try #require(URL(string: "https://coalesce.example.test:\(originPort)/ping"))
        try await withThrowingTaskGroup(of: (Data, Int).self) { group in
            for _ in 0..<6 {
                group.addTask {
                    let (data, resp) = try await session.data(from: targetURL)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    return (data, code)
                }
            }
            for try await (data, code) in group {
                #expect(code == 200)
                #expect(String(data: data, encoding: .utf8) == "ok")
            }
        }

        // 2. Refused upstream loopback port fails fast instead of stalling
        let startFail = ContinuousClock.now
        let deadURL = try #require(URL(string: "http://dead.example.test:\(deadPort)/fail"))
        let (_, deadResp) = try await session.data(from: deadURL)
        #expect((deadResp as? HTTPURLResponse)?.statusCode == 502)
        #expect(startFail.duration(to: .now) < .seconds(5))

        // 3. WebSocket 101 Switching Protocols preserves Connection: Upgrade
        let wsClient = NWConnection(
            host: "127.0.0.1",
            port: try #require(NWEndpoint.Port(rawValue: proxyPort)),
            using: .tcp
        )
        let wsClientQueue = DispatchQueue(label: "test.ws101.client")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            wsClient.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state {
                    settled.withLock { $0 = true }
                    cont.resume()
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            wsClient.start(queue: wsClientQueue)
        }
        defer { wsClient.cancel() }

        let wsReq = "GET http://ws.example.test:\(wsPort)/chat HTTP/1.1\r\n" +
            "Host: ws.example.test:\(wsPort)\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            wsClient.send(content: Data(wsReq.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
        let wsRespData: Data = try await withCheckedThrowingContinuation { cont in
            wsClient.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: data ?? Data()) }
            }
        }
        let wsRespText = String(data: wsRespData, encoding: .utf8) ?? ""
        #expect(wsRespText.contains("101 Switching Protocols"))
        #expect(wsRespText.localizedCaseInsensitiveContains("Connection: Upgrade"))
        #expect(wsRespText.localizedCaseInsensitiveContains("Upgrade: websocket"))
    }

    @Test
    func localMITMProxyServerBlocksSelfLoopHandlesIPv6ClampsLeafExpiryAndRotatesCA() async throws {
        // IPv4/IPv6 literal detection & authority formatting
        #expect(LocalMITMProxyServer.isIPLiteral("127.0.0.1"))
        #expect(LocalMITMProxyServer.isIPLiteral("::1"))
        #expect(LocalMITMProxyServer.isIPLiteral("2001:db8::1"))
        #expect(!LocalMITMProxyServer.isIPLiteral("api.example.test"))
        #expect(LocalMITMProxyServer.formatAuthorityHost("::1") == "[::1]")
        #expect(LocalMITMProxyServer.formatAuthorityHost("[::1]") == "[::1]")
        #expect(LocalMITMProxyServer.formatAuthorityHost("127.0.0.1") == "127.0.0.1")

        // Leaf certificate notAfter must be clamped to a shorter-lived Root CA notAfter
        let shortCA = try X509CertificateGenerator.generateRootCA(commonName: "Short CA", validDays: 30)
        let shortInfo = try X509CertificateInspector.inspect(
            der: shortCA.certificateDER,
            label: "Short CA",
            source: .generatedBuiltIn
        )
        let shortIssuer = try X509LeafIssuer(
            rootCertificateDER: shortCA.certificateDER,
            rootPrivateKeyDER: shortCA.privateKeyDER
        )
        let leafDER = try shortIssuer.leafCertificateDER(for: "short.example.test")
        let leafInfo = try X509CertificateInspector.inspect(
            der: leafDER,
            label: "Leaf",
            source: .generatedBuiltIn
        )
        let leafNotAfter = try #require(leafInfo.notAfter)
        let shortNotAfter = try #require(shortInfo.notAfter)
        #expect(leafNotAfter <= shortNotAfter)

        // Live server: block self-proxy loop with 403 and hot-rotate Root CA via updateRootCA
        let ca1 = try X509CertificateGenerator.generateRootCA(commonName: "Rotate CA 1")
        let ca2 = try X509CertificateGenerator.generateRootCA(commonName: "Rotate CA 2")
        let originCA = try X509CertificateGenerator.generateRootCA(commonName: "Rotate Origin CA")
        let originIssuer = try X509LeafIssuer(
            rootCertificateDER: originCA.certificateDER,
            rootPrivateKeyDER: originCA.privateKeyDER
        )
        let originIdentity = try originIssuer.makeSecIdentity(for: "rotate.example.test")
        let originTLS = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(originTLS.securityProtocolOptions, originIdentity)
        sec_protocol_options_add_tls_application_protocol(originTLS.securityProtocolOptions, "http/1.1")
        let originParams = NWParameters(tls: originTLS, tcp: .init())
        originParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let originListener = try NWListener(using: originParams)
        let originQueue = DispatchQueue(label: "test.rotate.origin")
        originListener.newConnectionHandler = { conn in
            conn.start(queue: originQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let reply = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        let originPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            originListener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let port = originListener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: port)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            originListener.start(queue: originQueue)
        }
        defer { originListener.cancel() }

        let captureStore = TrafficCaptureStore(bundleID: "com.example.rotate")
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: ca1.certificateDER,
            rootPrivateKeyDER: ca1.privateKeyDER,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.rotate",
                listenPort: 0,
                mitmAllHosts: true,
                hostOverrides: ["rotate.example.test": "127.0.0.1"]
            ),
            captureStore: captureStore,
            upstreamTrustOverrideDER: originCA.certificateDER
        )
        let proxyPort = try await proxyServer.start()
        defer { proxyServer.stopImmediately() }

        // Self-proxy loop request returns 403 Forbidden immediately
        let loopCfg = URLSessionConfiguration.ephemeral
        loopCfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: Int(proxyPort)
        ]
        let loopSession = URLSession(configuration: loopCfg)
        defer { loopSession.invalidateAndCancel() }
        let loopURL = try #require(URL(string: "http://127.0.0.1:\(proxyPort)/loop"))
        let (_, loopResp) = try await loopSession.data(from: loopURL)
        #expect((loopResp as? HTTPURLResponse)?.statusCode == 403)

        // Hot-rotate Root CA from ca1 to ca2
        try await proxyServer.updateRootCA(certificateDER: ca2.certificateDER, privateKeyDER: ca2.privateKeyDER)

        final class SingleCADelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, @unchecked Sendable {
            let rootDER: Data
            init(rootDER: Data) { self.rootDER = rootDER }
            private func handle(
                _ challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) {
                guard let trust = challenge.protectionSpace.serverTrust,
                      let anchor = SecCertificateCreateWithData(nil, rootDER as CFData) else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                    return
                }
                SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
                var err: CFError?
                if SecTrustEvaluateWithError(trust, &err) {
                    completionHandler(.useCredential, URLCredential(trust: trust))
                } else {
                    completionHandler(.cancelAuthenticationChallenge, nil)
                }
            }
            func urlSession(
                _ session: URLSession,
                didReceive challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) { handle(challenge, completionHandler: completionHandler) }
            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                didReceive challenge: URLAuthenticationChallenge,
                completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
            ) { handle(challenge, completionHandler: completionHandler) }
        }

        let httpsCfg = URLSessionConfiguration.ephemeral
        httpsCfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: Int(proxyPort),
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: Int(proxyPort)
        ]
        let ca2Session = URLSession(
            configuration: httpsCfg,
            delegate: SingleCADelegate(rootDER: ca2.certificateDER),
            delegateQueue: nil
        )
        defer { ca2Session.invalidateAndCancel() }
        let rotateURL = try #require(URL(string: "https://rotate.example.test:\(originPort)/check"))
        let (rotData, rotResp) = try await ca2Session.data(from: rotateURL)
        #expect((rotResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: rotData, encoding: .utf8) == "ok")
    }

    @Test
    func localMITMProxyServerStreamsLargeBodiesAndAbortsOnTruncatedOrMalformedUpstream() async throws {
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MacOver Stream CA")
        let originParams = NWParameters.tcp
        originParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let originListener = try NWListener(using: originParams)
        let originQueue = DispatchQueue(label: "test.stream.origin")
        originListener.newConnectionHandler = { conn in
            conn.start(queue: originQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let raw = String(data: data ?? Data(), encoding: .utf8) ?? ""
                let firstLine = raw.components(separatedBy: "\r\n").first ?? ""
                if firstLine.contains("/truncated") {
                    let partial = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n0123456789"
                    conn.send(content: Data(partial.utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                } else if firstLine.contains("/bad-chunk") {
                    let bad = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n" +
                        "Connection: close\r\n\r\n-5\r\nhello\r\n"
                    conn.send(content: Data(bad.utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                } else {
                    let payload = Data(repeating: 0x42, count: 65_536)
                    let hdr = "HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
                    var resp = Data(hdr.utf8)
                    resp.append(payload)
                    conn.send(content: resp, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
        }
        let originPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            originListener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let port = originListener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: port)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            originListener.start(queue: originQueue)
        }
        defer { originListener.cancel() }

        let captureStore = TrafficCaptureStore(bundleID: "com.example.stream", maxEntries: 32, maxBodyBytes: 1024)
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.stream",
                listenPort: 0,
                mitmAllHosts: true,
                captureBodies: true,
                hostOverrides: ["stream.example.test": "127.0.0.1"]
            ),
            captureStore: captureStore
        )
        let proxyPort = try await proxyServer.start()
        defer { proxyServer.stopImmediately() }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: Int(proxyPort)
        ]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }

        // 1. Large body streams completely to client while TrafficCaptureStore caps capture at 1024 bytes
        let largeURL = try #require(URL(string: "http://stream.example.test:\(originPort)/large"))
        let (largeData, largeResp) = try await session.data(from: largeURL)
        #expect((largeResp as? HTTPURLResponse)?.statusCode == 200)
        #expect(largeData.count == 65_536)
        let largeEntry = try #require(captureStore.entries().first { $0.path == "/large" })
        #expect(largeEntry.responseBody?.count == 1024)
        #expect(largeEntry.responseBodyTruncated)

        // 2. Truncated upstream Content-Length must abort client stream instead of succeeding with corrupt 200 OK
        let truncURL = try #require(URL(string: "http://stream.example.test:\(originPort)/truncated"))
        await #expect(throws: (any Error).self) {
            _ = try await session.data(from: truncURL)
        }

        // 3. Malformed negative chunk length must abort client stream
        let badChunkURL = try #require(URL(string: "http://stream.example.test:\(originPort)/bad-chunk"))
        await #expect(throws: (any Error).self) {
            _ = try await session.data(from: badChunkURL)
        }
    }

    @Test
    func perAppCertificateStoreRejectsTraversalAndExportsCustomAnchors() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CertStoreSec-\(UUID().uuidString)", isDirectory: true)
        let certsDir = root.appendingPathComponent("Certificates", isDirectory: true)
        let settingsDir = root.appendingPathComponent("App Settings", isDirectory: true)
        try FileManager.default.createDirectory(at: certsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: settingsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = PerAppCertificateStore(certificatesBaseURL: certsDir, appSettingsBaseURL: settingsDir)
        _ = try store.ensureBuiltInRootCA(for: "com.example.victim")

        // "." and traversal bundleIDs must be rejected and must never wipe sibling directories
        #expect(throws: (any Error).self) {
            _ = try store.appDirectoryURL(for: ".")
        }
        #expect(throws: (any Error).self) {
            _ = try store.appDirectoryURL(for: "..")
        }
        store.removeAllData(for: ".")
        #expect(store.builtInRootCAMaterial(for: "com.example.victim") != nil)

        // Malicious certificate IDs must be rejected
        #expect(throws: (any Error).self) {
            _ = try store.certificateDER(id: "../com.example.victim/mitm-root-key", for: "com.example.attacker")
        }
        #expect(throws: (any Error).self) {
            try store.deleteCertificate(id: "../com.example.victim/mitm-root-key", for: "com.example.attacker")
        }
        #expect(store.builtInRootCAMaterial(for: "com.example.victim") != nil)

        // enabledCustomAnchorDERs returns only enabled imported CAs, not built-in root or disabled certs
        let customCA = try X509CertificateGenerator.generateRootCA(commonName: "Corp Custom CA")
        let imported = try store.importCertificateData(
            customCA.certificateDER,
            label: "Corp",
            for: "com.example.victim"
        )
        #expect(imported.count == 1)
        #expect(store.enabledCustomAnchorDERs(for: "com.example.victim") == [customCA.certificateDER])

        try store.setCertificateEnabled(id: imported[0].id, enabled: false, for: "com.example.victim")
        #expect(store.enabledCustomAnchorDERs(for: "com.example.victim").isEmpty)
    }

    @Test
    func mitmProxyLoopbackCanonicalizationAuthAndDuplicateContentLength() async throws {
        // Loopback alias canonicalization
        #expect(LocalMITMProxyServer.isLoopbackHost("127.0.0.1"))
        #expect(LocalMITMProxyServer.isLoopbackHost("127.1"))
        #expect(LocalMITMProxyServer.isLoopbackHost("0x7f000001"))
        #expect(LocalMITMProxyServer.isLoopbackHost("localhost."))
        #expect(LocalMITMProxyServer.isLoopbackHost("api.localhost"))
        #expect(LocalMITMProxyServer.isLoopbackHost("::1"))
        #expect(LocalMITMProxyServer.isLoopbackHost("[::ffff:127.0.0.1]"))
        #expect(LocalMITMProxyServer.isLoopbackHost("[::ffff:7f00:1]"))
        #expect(LocalMITMProxyServer.isLoopbackHost("0.0.0.0"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("example.com"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("8.8.8.8"))

        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MITM Security Test CA")
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.sec",
                listenPort: 0,
                mitmAllHosts: true,
                blockLoopbackTargets: true,
                requiredProxyAuthToken: "secret-proxy-token"
            )
        )
        let proxyPort = try await proxyServer.start()
        defer { proxyServer.stopImmediately() }

        func sendRawProxyRequest(_ raw: String) async throws -> String {
            let conn = NWConnection(
                host: NWEndpoint.Host("127.0.0.1"),
                port: try #require(NWEndpoint.Port(rawValue: proxyPort)),
                using: .tcp
            )
            let q = DispatchQueue(label: "mitm.sec.test.client")
            defer { conn.cancel() }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let settled = Mutex(false)
                conn.stateUpdateHandler = { state in
                    guard !settled.withLock({ $0 }) else { return }
                    if case .ready = state {
                        settled.withLock { $0 = true }
                        cont.resume()
                    } else if case let .failed(err) = state {
                        settled.withLock { $0 = true }
                        cont.resume(throwing: err)
                    }
                }
                conn.start(queue: q)
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                conn.send(content: Data(raw.utf8), completion: .contentProcessed { err in
                    if let err { cont.resume(throwing: err) } else { cont.resume() }
                })
            }
            let data: Data = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { d, _, _, err in
                    if let err { cont.resume(throwing: err) } else { cont.resume(returning: d ?? Data()) }
                }
            }
            return String(data: data, encoding: .utf8) ?? ""
        }

        // 1. Missing Proxy-Authorization must return 407
        let unauthResp = try await sendRawProxyRequest(
            "CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n"
        )
        #expect(unauthResp.hasPrefix("HTTP/1.1 407"))

        // 2. Authorized request targeting [::ffff:127.0.0.1] must return 403 Forbidden
        let loopbackResp = try await sendRawProxyRequest(
            "CONNECT [::ffff:127.0.0.1]:\(proxyPort) HTTP/1.1\r\n" +
            "Host: [::ffff:127.0.0.1]:\(proxyPort)\r\n" +
            "Proxy-Authorization: Bearer secret-proxy-token\r\n\r\n"
        )
        #expect(loopbackResp.hasPrefix("HTTP/1.1 403"))

        // 3. Conflicting duplicate Content-Length headers must return 400 Bad Request
        let conflictCLResp = try await sendRawProxyRequest(
            "POST http://example.com/submit HTTP/1.1\r\n" +
            "Host: example.com\r\n" +
            "Proxy-Authorization: Bearer secret-proxy-token\r\n" +
            "Content-Length: 4\r\n" +
            "content-length: 9\r\n\r\nbody"
        )
        #expect(conflictCLResp.hasPrefix("HTTP/1.1 400"))
    }

    @Test
    func harExporterRedactsSecretsByDefaultAndSupportsOptOut() throws {
        let entry = MITMCaptureEntry(
            bundleID: "com.example.harsec",
            method: "POST",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/login",
            urlString: "https://user:pass@api.example.test/login?access_token=tok123&safe=1#code=frag9",
            requestHeaders: [
                "Authorization": "Bearer super-secret-jwt",
                "Cookie": "sid=abc123",
                "Content-Type": "application/json",
                "Accept": "application/json"
            ],
            requestBody: Data(
                #"{"password":"p@ss","redirect":"https://cb.example/x?token=innerTok","user":"alice"}"#.utf8
            ),
            statusCode: 200,
            responseHeaders: [
                "Set-Cookie": "session=xyz",
                "Location": "https://app.example/done?code=oauth99",
                "Content-Type": "application/json"
            ],
            responseBody: Data(#"{"api_key":"k-999","status":"ok"}"#.utf8),
            durationMs: 10,
            disposition: .decrypted
        )

        let redactedData = try HARExporter.export(entries: [entry])
        let redactedText = try #require(String(data: redactedData, encoding: .utf8))
        #expect(!redactedText.contains("super-secret-jwt"))
        #expect(!redactedText.contains("sid=abc123"))
        #expect(!redactedText.contains("session=xyz"))
        #expect(!redactedText.contains("tok123"))
        #expect(!redactedText.contains("p@ss"))
        #expect(!redactedText.contains("innerTok"))
        #expect(!redactedText.contains("k-999"))
        #expect(!redactedText.contains("oauth99"))
        #expect(redactedText.contains("[REDACTED]"))
        #expect(redactedText.contains("alice"))

        let unredactedData = try HARExporter.export(entries: [entry], redactSensitive: false)
        let unredactedText = try #require(String(data: unredactedData, encoding: .utf8))
        #expect(unredactedText.contains("super-secret-jwt"))
        #expect(unredactedText.contains("k-999"))
    }

    @Test
    func localMITMProxyServerWave3HardeningAndHARBinaryRedaction() async throws {
        // 1. R3-MED-07: Expanded loopback, 0.0.0.0/8, and link-local (IPv4 + IPv6) detection
        #expect(LocalMITMProxyServer.isLoopbackHost("0.0.0.1"))
        #expect(LocalMITMProxyServer.isLoopbackHost("0.42.0.1"))
        #expect(LocalMITMProxyServer.isLoopbackHost("[::ffff:0.0.0.1]"))
        #expect(LocalMITMProxyServer.isLoopbackHost("[::0.0.0.1]"))
        #expect(LocalMITMProxyServer.isLoopbackHost("169.254.169.254"))
        #expect(LocalMITMProxyServer.isLoopbackHost("[::ffff:169.254.169.254]"))
        #expect(LocalMITMProxyServer.isLoopbackHost("[fe80::1]"))
        #expect(LocalMITMProxyServer.isLoopbackHost("[fe80::1%en0]"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("1.1.1.1"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("169.253.0.1"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("2001:4860:4860::8888"))

        // 2. R3-LOW-05b: Case-insensitive headerMap merging + duplicate Host header detection
        var headerMap: [String: String] = [:]
        LocalMITMProxyServer.appendHeaderMapValue("a.example", forName: "Host", into: &headerMap)
        LocalMITMProxyServer.appendHeaderMapValue("b.example", forName: "host", into: &headerMap)
        #expect(headerMap.count == 1)
        #expect(headerMap["Host"] == "a.example, b.example")
        #expect(LocalMITMProxyServer.hasDuplicateHostHeaders([
            (name: "Host", value: "a.example"),
            (name: "host", value: "b.example")
        ]))
        #expect(!LocalMITMProxyServer.hasDuplicateHostHeaders([(name: "Host", value: "a.example")]))

        // 3. R3-MED-07: Post-connect resolved remoteEndpoint blocks DNS rebinding to loopback
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "Wave3 Hardening CA")
        let dummyOriginParams = NWParameters.tcp
        dummyOriginParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let dummyOrigin = try NWListener(using: dummyOriginParams)
        let originQueue = DispatchQueue(label: "test.wave3.origin")
        dummyOrigin.newConnectionHandler = { conn in
            conn.start(queue: originQueue)
        }
        let originPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            dummyOrigin.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    cont.resume(returning: dummyOrigin.port?.rawValue ?? 0)
                case let .failed(err):
                    cont.resume(throwing: err)
                default:
                    break
                }
            }
            dummyOrigin.start(queue: originQueue)
        }
        defer { dummyOrigin.cancel() }

        let baseConfig = MITMServerConfiguration(
            bundleID: "com.example.wave3",
            listenPort: 0,
            mitmAllHosts: true,
            blockLoopbackTargets: true
        )
        let rebindServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: baseConfig
        )
        let rebindProxyPort = try await rebindServer.start()
        defer { Task { await rebindServer.stop() } }

        var blockedRebind = false
        do {
            let conn = try await rebindServer.connectTCP(
                targetHost: "rebind.example.test",
                connectHost: "127.0.0.1",
                port: originPort
            )
            conn.cancel()
        } catch MITMProxyError.upstreamConnectionFailed {
            blockedRebind = true
        }
        #expect(blockedRebind)

        // 4. R3-LOW-05b live proxy test: Duplicate Host headers receive 400 Bad Request
        func sendRaw(_ raw: String, to port: UInt16) async -> String {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return "" }
            let conn = NWConnection(
                host: "127.0.0.1",
                port: nwPort,
                using: .tcp
            )
            let q = DispatchQueue(label: "test.wave3.raw.\(UUID().uuidString)")
            defer { conn.cancel() }
            let ready: Bool = await withCheckedContinuation { cont in
                let resumed = Mutex(false)
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if resumed.withLock({ let ok = !$0; $0 = true; return ok }) {
                            cont.resume(returning: true)
                        }
                    case .failed, .cancelled:
                        if resumed.withLock({ let ok = !$0; $0 = true; return ok }) {
                            cont.resume(returning: false)
                        }
                    default:
                        break
                    }
                }
                conn.start(queue: q)
            }
            guard ready else { return "" }
            let sent: Bool = await withCheckedContinuation { cont in
                conn.send(content: Data(raw.utf8), completion: .contentProcessed { err in
                    cont.resume(returning: err == nil)
                })
            }
            guard sent else { return "" }
            return await withCheckedContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                    cont.resume(returning: String(data: data ?? Data(), encoding: .utf8) ?? "")
                }
            }
        }

        let dupHostResp = await sendRaw(
            "GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\nhost: evil.com\r\n\r\n",
            to: rebindProxyPort
        )
        #expect(dupHostResp.hasPrefix("HTTP/1.1 400"))

        // 5. R3-MED-05: allowedClientAppBundleURL rejects non-matching processes and admits matching bundle path
        let rejectServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: baseConfig,
            allowedClientAppBundleURL: URL(fileURLWithPath: "/Applications/MacOverNonMatchingBundle.app")
        )
        let rejectPort = try await rejectServer.start()
        defer { Task { await rejectServer.stop() } }
        let rejectedResp = await sendRaw(
            "CONNECT 127.0.0.1:443 HTTP/1.1\r\nHost: 127.0.0.1:443\r\n\r\n",
            to: rejectPort
        )
        #expect(rejectedResp.isEmpty)

        var pathBuf = [CChar](repeating: 0, count: 4096)
        let pathLen = proc_pidpath(getpid(), &pathBuf, UInt32(pathBuf.count))
        let pathBytes = pathBuf.prefix(Int(max(0, pathLen))).map { UInt8(bitPattern: $0) }
        let currentExecPath = try #require(String(bytes: pathBytes, encoding: .utf8))
        let matchingDir = URL(fileURLWithPath: currentExecPath).deletingLastPathComponent()
        let admitServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: baseConfig,
            allowedClientAppBundleURL: matchingDir
        )
        let admitPort = try await admitServer.start()
        defer { Task { await admitServer.stop() } }
        let admittedResp = await sendRaw(
            "CONNECT 127.0.0.1:443 HTTP/1.1\r\nHost: 127.0.0.1:443\r\n\r\n",
            to: admitPort
        )
        #expect(admittedResp.hasPrefix("HTTP/1.1 403"))
        // Dynamic bundle-prefix admission must NOT permanently cache peerPID into static allowedClientPIDs.
        #expect(await admitServer.currentStaticAllowedClientPIDs == nil)

        // 5b. R4-MED-01 + R4-LOW-08: Apple networking helpers require matching responsible PID
        let webKitHelper =
            "/System/Volumes/Preboot/Cryptexes/OS/System/Library/Frameworks/WebKit.framework/" +
            "Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking"
        #expect(LocalMITMProxyServer.isAppleSystemNetworkHelperPath(webKitHelper))
        #expect(LocalMITMProxyServer.isAppleSystemNetworkHelperPath("/usr/libexec/nsurlsessiond"))
        #expect(!LocalMITMProxyServer.isAppleSystemNetworkHelperPath("/tmp/com.apple.WebKit.Networking"))
        #expect(!LocalMITMProxyServer.isAppleSystemNetworkHelperPath("/usr/bin/curl"))

        let allowedPrefixes = ["/Users/test/Applications/com.example.game.app/"]
        let fakeExecPaths: [pid_t: String] = [
            101: "/Users/test/Applications/com.example.game.app/Wrapper/Game.app/Game",
            202: webKitHelper,
            203: "/usr/libexec/nsurlsessiond",
            303: "/Users/test/Applications/com.other.app/Other",
            404: "/usr/bin/curl"
        ]
        #expect(LocalMITMProxyServer.shouldAdmitDynamicPeer(
            peerPID: 101,
            bundlePrefixes: allowedPrefixes,
            executablePathLookup: { fakeExecPaths[$0] },
            responsiblePIDLookup: { _ in nil }
        ))
        #expect(LocalMITMProxyServer.shouldAdmitDynamicPeer(
            peerPID: 202,
            bundlePrefixes: allowedPrefixes,
            executablePathLookup: { fakeExecPaths[$0] },
            responsiblePIDLookup: { _ in 101 }
        ))
        #expect(LocalMITMProxyServer.shouldAdmitDynamicPeer(
            peerPID: 203,
            bundlePrefixes: allowedPrefixes,
            executablePathLookup: { fakeExecPaths[$0] },
            responsiblePIDLookup: { _ in 101 }
        ))
        #expect(!LocalMITMProxyServer.shouldAdmitDynamicPeer(
            peerPID: 202,
            bundlePrefixes: allowedPrefixes,
            executablePathLookup: { fakeExecPaths[$0] },
            responsiblePIDLookup: { _ in 303 }
        ))
        #expect(!LocalMITMProxyServer.shouldAdmitDynamicPeer(
            peerPID: 202,
            bundlePrefixes: allowedPrefixes,
            executablePathLookup: { fakeExecPaths[$0] },
            responsiblePIDLookup: { _ in nil }
        ))
        #expect(!LocalMITMProxyServer.shouldAdmitDynamicPeer(
            peerPID: 404,
            bundlePrefixes: allowedPrefixes,
            executablePathLookup: { fakeExecPaths[$0] },
            responsiblePIDLookup: { _ in 101 }
        ))

        // 6. R3-LOW-04: HARExporter redacts binary bodies and HTML/multiline embedded URLs by default
        let binaryEntry = MITMCaptureEntry(
            bundleID: "com.example.wave3har",
            method: "POST",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/upload",
            urlString: "https://api.example.test/upload",
            requestHeaders: ["Content-Type": "application/octet-stream"],
            requestBody: Data([0x00, 0xFF, 0xFE, 0x10, 0x20]),
            statusCode: 200,
            responseHeaders: ["Content-Type": "application/octet-stream"],
            responseBody: Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00]),
            durationMs: 5,
            disposition: .decrypted
        )
        let htmlBody =
            "<a href=\"https://auth.example/cb?token=htmlSecret1\">link</a>\n" +
            "https://alice:pw99@api.example/x#code=frag88"
        let htmlEntry = MITMCaptureEntry(
            bundleID: "com.example.wave3har",
            method: "GET",
            scheme: "https",
            host: "web.example.test",
            port: 443,
            path: "/page",
            urlString: "https://web.example.test/page",
            statusCode: 200,
            responseHeaders: ["Content-Type": "text/html"],
            responseBody: Data(htmlBody.utf8),
            durationMs: 3,
            disposition: .decrypted
        )
        let redactedHAR = try HARExporter.export(entries: [binaryEntry, htmlEntry])
        let redactedHARText = try #require(String(data: redactedHAR, encoding: .utf8))
        #expect(!redactedHARText.contains(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00]).base64EncodedString()))
        #expect(!redactedHARText.contains(Data([0x00, 0xFF, 0xFE, 0x10, 0x20]).base64EncodedString()))
        #expect(!redactedHARText.contains("htmlSecret1"))
        #expect(!redactedHARText.contains("pw99"))
        #expect(!redactedHARText.contains("frag88"))
        #expect(redactedHARText.contains("[REDACTED]"))

        let unredactedHAR = try HARExporter.export(entries: [binaryEntry], redactSensitive: false)
        let unredactedHARText = try #require(String(data: unredactedHAR, encoding: .utf8))
        #expect(unredactedHARText.contains(Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00]).base64EncodedString()))
    }

    @Test("TrafficCaptureStore lock-free atomic counters and 250ms observer coalescing debounce")
    func testTrafficCaptureAtomicCountersAndDebounce() async throws {
        let store = TrafficCaptureStore(bundleID: "com.example.debounce")
        store.recordRxBytes(1500)
        store.recordTxBytes(750)
        store.incrementActiveConnections()
        store.incrementActiveConnections()
        store.decrementActiveConnections()

        let stream = store.updates()
        let collectedCounts = AtomicCallbackCounter()
        let readerTask = Task {
            for await snapshot in stream {
                collectedCounts.record(count: snapshot.count)
                if snapshot.count == 5 {
                    break
                }
            }
        }
        // Let initial `[]` snapshot arrive before appends
        try await Task.sleep(for: .milliseconds(30))

        for idx in 0..<5 {
            store.append(MITMCaptureEntry(
                bundleID: "com.example.debounce",
                method: "GET",
                scheme: "https",
                host: "api.example.com",
                port: 443,
                path: "/v1/\(idx)",
                urlString: "https://api.example.com/v1/\(idx)",
                statusCode: idx == 0 ? 403 : 200,
                durationMs: 2,
                disposition: idx == 0 ? .blocked : (idx == 1 ? .mocked200 : .decrypted)
            ))
        }

        let counters = store.countersSnapshot()
        #expect(counters.rxBytesTotal == 1500)
        #expect(counters.txBytesTotal == 750)
        #expect(counters.activeConnections == 1)
        #expect(counters.totalRequests == 5)
        #expect(counters.blockedCount == 1)
        #expect(counters.mock200Count == 1)
        #expect(counters.mitmCount == 3)

        // Wait past the 250ms debounce window so appends coalesce (+ initial []).
        try await Task.sleep(for: .milliseconds(450))
        readerTask.cancel()
        let invocations = collectedCounts.snapshot()
        #expect(invocations.calls == 2)
        #expect(invocations.lastEntryCount == 5)
    }

    @Test
    func networkRewriteEngineHeadersBodyJSONPatchCurlAndQueryParser() throws {
        let jsonData = Data("{\"data\":{\"user\":{\"vip\":false},\"items\":[{\"price\":100}],\"debug\":1}}".utf8)
        let rules = [
            NetworkRewriteRule(
                name: "Add Header",
                matcher: NetworkRewriteMatcher(urlPattern: "||api.example.test^", methods: ["POST"]),
                action: .modifyHeaders(
                    phase: .response,
                    set: ["X-Patched": "1", "Content-Type": "application/json"],
                    remove: ["X-Secret"]
                )
            ),
            NetworkRewriteRule(
                name: "Unlock VIP",
                matcher: NetworkRewriteMatcher(
                    urlPattern: "||api.example.test^",
                    methods: ["POST"],
                    statusCodes: [200]
                ),
                action: .jsonPatchBody(phase: .response, operations: [
                    JSONBodyPatchOp(op: .set, path: "data.user.vip", valueJSON: "true"),
                    JSONBodyPatchOp(op: .set, path: "data.items[0].price", valueJSON: "0"),
                    JSONBodyPatchOp(op: .remove, path: "data.debug")
                ])
            ),
            NetworkRewriteRule(
                name: "Regex Replace",
                matcher: NetworkRewriteMatcher(urlPattern: "||api.example.test^"),
                action: .replaceBody(phase: .response, find: "\"price\":0", replace: "\"price\":42", isRegex: false)
            )
        ]

        let engine = NetworkRewriteEngine(rules: rules)
        let out = engine.applyResponseMutations(
            method: "POST",
            host: "api.example.test",
            urlString: "https://api.example.test/v1/checkout?currency=USD&promo=test",
            statusCode: 200,
            headers: [("content-type", "text/plain"), ("X-Secret", "dropme")],
            rawBody: jsonData
        )
        #expect(out.headersModified)
        #expect(out.bodyModified)
        #expect(out.mutations.count == 3)
        let outMap = NetworkRewriteEngine.headerMap(from: out.headers)
        #expect(outMap["X-Patched"] == "1")
        #expect(outMap["X-Secret"] == nil)
        let outText = try #require(out.body.flatMap { String(data: $0, encoding: .utf8) })
        #expect(outText.contains("\"vip\":true"))
        #expect(outText.contains("\"price\":42"))
        #expect(!outText.contains("\"debug\""))

        let query = MITMQueryParser.queryItems(for: "https://api.example.test/v1/checkout?currency=USD&promo=test")
        #expect(query.count == 2)
        #expect(query[0].name == "currency" && query[0].value == "USD")

        let entry = MITMCaptureEntry(
            bundleID: "com.example.curl",
            method: "POST",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/v1/checkout",
            urlString: "https://api.example.test/v1/checkout",
            requestHeaders: ["Authorization": "Bearer 'tok'", "Host": "api.example.test"],
            requestBody: Data("{\"a\":1}".utf8),
            statusCode: 200,
            disposition: .rewritten
        )
        let curl = MITMCurlExporter.cURLCommand(for: entry)
        #expect(curl.contains("curl -i -X 'POST'"))
        #expect(curl.contains("'\"'\"'tok'\"'\"'"))
        #expect(curl.contains("--data-raw"))
        #expect(!curl.contains("'Host: api.example.test'"))
    }

    @Test
    func mitmProxyLiveMockRedirectAndWebSocketFrameTap() async throws {
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MITM Studio2 Test CA")
        let captureStore = TrafficCaptureStore(bundleID: "com.example.studio2")

        // Local plaintext HTTP + WebSocket test upstream
        let upstreamListener = try NWListener(using: .tcp, on: .any)
        upstreamListener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if raw.contains("Upgrade: websocket") {
                    let handshake = "HTTP/1.1 101 Switching Protocols\r\n" +
                        "Upgrade: websocket\r\n" +
                        "Connection: Upgrade\r\n" +
                        "Sec-WebSocket-Accept: dummy\r\n\r\n"
                    // Unmasked server->client RFC 6455 text frame: "hi" (0x81 0x02 "hi")
                    var respData = Data(handshake.utf8)
                    respData.append(contentsOf: [0x81, 0x02, 0x68, 0x69])
                    conn.send(content: respData, completion: .contentProcessed { _ in
                        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                            conn.cancel()
                        }
                    })
                } else {
                    let body = "{\"server\":true}"
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" +
                        "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                }
            }
        }
        let upstreamPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = Mutex(false)
            upstreamListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = upstreamListener.port?.rawValue,
                       resumed.withLock({ let was = $0; $0 = true; return !was }) {
                        cont.resume(returning: port)
                    }
                case let .failed(err):
                    if resumed.withLock({ let was = $0; $0 = true; return !was }) {
                        cont.resume(throwing: err)
                    }
                default:
                    break
                }
            }
            upstreamListener.start(queue: .global())
        }
        defer { upstreamListener.cancel() }

        let rewriteRules = [
            NetworkRewriteRule(
                name: "Mock Ping",
                matcher: NetworkRewriteMatcher(urlPattern: "mock.example.test/ping", methods: ["GET"]),
                action: .mockResponse(
                    statusCode: 201,
                    headers: ["X-Mocked": "true"],
                    body: "{\"mock\":1}",
                    bodyIsBase64: false,
                    delayMs: 0
                )
            ),
            NetworkRewriteRule(
                name: "Redirect Old",
                matcher: NetworkRewriteMatcher(urlPattern: "redir.example.test/old"),
                action: .redirect(targetURL: "https://new.example.test/fresh", statusCode: 302)
            ),
            NetworkRewriteRule(
                name: "Patch JSON",
                matcher: NetworkRewriteMatcher(urlPattern: "||patch.example.test/data"),
                action: .jsonPatchBody(phase: .response, operations: [
                    JSONBodyPatchOp(op: .set, path: "patched", valueJSON: "true")
                ])
            )
        ]

        let serverConfig = MITMServerConfiguration(
            bundleID: "com.example.studio2",
            listenPort: 0,
            mitmAllHosts: true,
            enableNetworkRules: true,
            blockedURLPatterns: ["DOMAIN,bypass.example.test,NO-MITM"],
            rewriteRules: rewriteRules,
            captureBodies: true,
            hostOverrides: [
                "patch.example.test": "127.0.0.1",
                "ws.example.test": "127.0.0.1"
            ]
        )
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: serverConfig,
            captureStore: captureStore
        )
        let proxyPort = try await proxyServer.start()
        defer { Task { await proxyServer.stop() } }

        // 1. Mock response & Redirect via URLSession proxying plain HTTP
        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.connectionProxyDictionary = [
            "HTTPEnable": true,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": Int(proxyPort)
        ]
        final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                willPerformHTTPRedirection response: HTTPURLResponse,
                newRequest request: URLRequest,
                completionHandler: @escaping (URLRequest?) -> Void
            ) {
                completionHandler(nil)
            }
        }
        let session = URLSession(configuration: sessionCfg, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (mockData, mockResp) = try await session.data(from: URL(string: "http://mock.example.test/ping")!)
        let mockHTTP = try #require(mockResp as? HTTPURLResponse)
        #expect(mockHTTP.statusCode == 201)
        #expect(mockHTTP.value(forHTTPHeaderField: "X-Mocked") == "true")
        #expect(String(data: mockData, encoding: .utf8) == "{\"mock\":1}")

        let (_, redirResp) = try await session.data(from: URL(string: "http://redir.example.test/old")!)
        let redirHTTP = try #require(redirResp as? HTTPURLResponse)
        #expect(redirHTTP.statusCode == 302)
        #expect(redirHTTP.value(forHTTPHeaderField: "Location") == "https://new.example.test/fresh")

        let patchURL = try #require(URL(string: "http://patch.example.test:\(upstreamPort)/data"))
        let (patchData, patchResp) = try await session.data(from: patchURL)
        let patchHTTP = try #require(patchResp as? HTTPURLResponse)
        #expect(patchHTTP.statusCode == 200)
        let patchText = try #require(String(data: patchData, encoding: .utf8))
        #expect(patchText.contains("\"patched\":true"))

        // 2. WebSocket 101 frame tap over proxy
        let wsPort = try #require(NWEndpoint.Port(rawValue: proxyPort))
        let wsConn = NWConnection(host: "127.0.0.1", port: wsPort, using: .tcp)
        wsConn.start(queue: .global())
        let wsReq = "GET http://ws.example.test:\(upstreamPort)/ws HTTP/1.1\r\n" +
            "Host: ws.example.test:\(upstreamPort)\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
            "Sec-WebSocket-Version: 13\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            wsConn.send(content: Data(wsReq.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
        // Masked client->server text frame "yo" (mask 0x01 0x02 0x03 0x04)
        let maskedFrame: [UInt8] = [0x81, 0x82, 0x01, 0x02, 0x03, 0x04, 0x79 ^ 0x01, 0x6F ^ 0x02]
        try await Task.sleep(for: .milliseconds(80))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            wsConn.send(content: Data(maskedFrame), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
        try await Task.sleep(for: .milliseconds(150))
        wsConn.cancel()

        let entries = captureStore.entries()
        #expect(entries.contains { $0.disposition == .mocked && $0.statusCode == 201 })
        #expect(entries.contains { $0.disposition == .redirected && $0.statusCode == 302 })
        #expect(entries.contains { $0.disposition == .rewritten && !$0.appliedMutations.isEmpty })
        let wsEntry = try #require(entries.first { $0.isWebSocket && $0.statusCode == 101 })
        let frames = captureStore.webSocketFrames(for: wsEntry.id)
        #expect(frames.contains { $0.direction == .inbound && $0.previewText == "hi" })
        #expect(frames.contains { $0.direction == .outbound && $0.previewText == "yo" })
        let stats = captureStore.statsSnapshot()
        #expect(stats.customMockCount == 1)
        #expect(stats.redirectedCount == 1)
        #expect(stats.rewrittenCount == 1)
        #expect(stats.wsFrameCount >= 2)
    }

    @Test("Direct disposition increments passthrough counters and MITMCaptureEntry decodes legacy JSON")
    func testDirectFlowDispositionAndBackwardsCompatibleDecoding() throws {
        let store = TrafficCaptureStore(bundleID: "com.example.direct")
        let directEntry = MITMCaptureEntry(
            bundleID: "com.example.direct",
            method: "GET",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/ping",
            urlString: "https://api.example.test/ping",
            disposition: .direct,
            isMetadataOnly: true,
            transportLayer: "URLSession"
        )
        store.append(directEntry)
        let counters = store.countersSnapshot()
        #expect(counters.totalRequests == 1)
        #expect(counters.passthroughCount == 1)
        #expect(counters.mitmCount == 0)

        let entryID = UUID()
        let legacyJSON = """
        {
          "id": "\(entryID.uuidString)",
          "timestamp": 0,
          "bundleID": "com.example.legacy",
          "method": "GET",
          "scheme": "https",
          "host": "legacy.example.test",
          "port": 443,
          "path": "/",
          "urlString": "https://legacy.example.test/",
          "requestHeaders": {},
          "requestBodyTruncated": false,
          "responseHeaders": {},
          "responseBodyTruncated": false,
          "durationMs": 12.0,
          "disposition": "decrypted",
          "appliedMutations": [],
          "isReplayed": false,
          "isWebSocket": false
        }
        """
        let decoded = try JSONDecoder().decode(MITMCaptureEntry.self, from: Data(legacyJSON.utf8))
        #expect(decoded.id == entryID)
        #expect(decoded.isMetadataOnly == false)
        #expect(decoded.transportLayer == nil)
    }

    private static func encodeChunkedBody(_ data: Data, pieceSize: Int) -> Data {
        var out = Data()
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + pieceSize)
            let slice = data[offset..<end]
            out.append(Data("\(String(slice.count, radix: 16))\r\n".utf8))
            out.append(slice)
            out.append(Data("\r\n".utf8))
            offset = end
        }
        out.append(Data("0\r\n\r\n".utf8))
        return out
    }

    private static func decodeChunkedBody(_ raw: Data) -> Data? {
        var idx = raw.startIndex
        var out = Data()
        let crlf = Data([0x0D, 0x0A])
        while true {
            guard let lineEnd = raw[idx...].range(of: crlf) else { return nil }
            let sizeStr = String(data: raw[idx..<lineEnd.lowerBound], encoding: .utf8) ?? ""
            guard let size = Int(sizeStr.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }
            idx = lineEnd.upperBound
            if size == 0 {
                return out
            }
            guard idx + size + 2 <= raw.endIndex else { return nil }
            out.append(raw[idx..<(idx + size)])
            idx += size + 2
        }
    }

    private static func sendRawProxyHTTP(_ rawRequest: Data, toPort port: UInt16) throws -> Data {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else { throw POSIXError(.ECONNREFUSED) }
        try rawRequest.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                guard n > 0 else { throw POSIXError(.EIO) }
                sent += n
            }
        }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                out.append(contentsOf: buf[0..<n])
            } else {
                break
            }
        }
        return out
    }

    @Test("Chunked response framing preserves Content-Length and >limit chunked req/resp stream without truncation")
    func testChunkedRewriteFramingAndLargeStreamSpillover() async throws {
        let largePayload = Data((0..<16_384).map { UInt8($0 & 0xFF) })
        let receivedPostBodies = Mutex<[Data]>([])
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            let acc = Mutex(Data())
            @Sendable func readLoop() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { chunk, _, isComplete, _ in
                    let snapshot = acc.withLock { data -> Data in
                        if let chunk, !chunk.isEmpty { data.append(chunk) }
                        return data
                    }
                    let sep = Data("\r\n\r\n".utf8)
                    if let hdrEnd = snapshot.range(of: sep) {
                        let hdrText = String(data: snapshot[..<hdrEnd.lowerBound], encoding: .utf8) ?? ""
                        let bodyData = Data(snapshot[hdrEnd.upperBound...])
                        if hdrText.contains("/chunked-unmodified") {
                            let plain = Data("{\"keep\":1}".utf8)
                            var resp = Data((
                                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" +
                                "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                            ).utf8)
                            resp.append(Self.encodeChunkedBody(plain, pieceSize: 5))
                            conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        } else if hdrText.contains("/chunked-large-resp") {
                            var resp = Data((
                                "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n" +
                                "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
                            ).utf8)
                            resp.append(Self.encodeChunkedBody(largePayload, pieceSize: 1024))
                            conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        } else if hdrText.contains("/chunked-large-req") {
                            let decoded: Data?
                            if hdrText.lowercased().contains("transfer-encoding: chunked") {
                                decoded = Self.decodeChunkedBody(bodyData)
                            } else {
                                decoded = bodyData
                            }
                            if let decoded {
                                receivedPostBodies.withLock { $0.append(decoded) }
                                let respStr = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
                                let resp = Data(respStr.utf8)
                                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                                return
                            }
                        }
                    }
                    if isComplete { conn.cancel(); return }
                    readLoop()
                }
            }
            readLoop()
        }
        let upstreamPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            listener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let port = listener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: port)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            listener.start(queue: .global())
        }
        defer { listener.cancel() }

        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MacOver Chunked Test CA")
        let captureStore = TrafficCaptureStore(bundleID: "com.example.chunktest")
        let rules = [
            NetworkRewriteRule(
                name: "Resp Noop Rule",
                matcher: NetworkRewriteMatcher(urlPattern: "/chunked-"),
                action: .jsonPatchBody(
                    phase: .response,
                    operations: [JSONBodyPatchOp(op: .remove, path: "absent_key", valueJSON: "null")]
                )
            ),
            NetworkRewriteRule(
                name: "Req JSON Patch",
                matcher: NetworkRewriteMatcher(urlPattern: "/chunked-large-req"),
                action: .jsonPatchBody(
                    phase: .request,
                    operations: [JSONBodyPatchOp(op: .remove, path: "absent_key", valueJSON: "null")]
                )
            )
        ]
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.chunktest",
                listenPort: 0,
                mitmAllHosts: true,
                rewriteRules: rules,
                captureBodies: true,
                hostOverrides: ["chunk.example.test": "127.0.0.1"],
                rewriteBufferLimit: 4096
            ),
            captureStore: captureStore
        )
        let proxyPort = try await proxyServer.start()
        defer { Task { await proxyServer.stop() } }

        // 1. Unmodified chunked response within limit must emit Content-Length, not Transfer-Encoding: chunked
        let req1 = Data((
            "GET http://chunk.example.test:\(upstreamPort)/chunked-unmodified HTTP/1.1\r\n" +
            "Host: chunk.example.test:\(upstreamPort)\r\nConnection: close\r\n\r\n"
        ).utf8)
        let rawResp1 = try await Task.detached { try Self.sendRawProxyHTTP(req1, toPort: proxyPort) }.value
        let sep = Data("\r\n\r\n".utf8)
        let sepRange1 = try #require(rawResp1.range(of: sep))
        let hdr1 = String(data: rawResp1[..<sepRange1.lowerBound], encoding: .utf8) ?? ""
        let body1 = Data(rawResp1[sepRange1.upperBound...])
        #expect(hdr1.lowercased().contains("content-length: 10"))
        #expect(!hdr1.lowercased().contains("transfer-encoding: chunked"))
        #expect(String(data: body1, encoding: .utf8) == "{\"keep\":1}")

        // 2. Chunked response > rewriteBufferLimit streams full 16 KiB intact without truncation
        let req2 = Data((
            "GET http://chunk.example.test:\(upstreamPort)/chunked-large-resp HTTP/1.1\r\n" +
            "Host: chunk.example.test:\(upstreamPort)\r\nConnection: close\r\n\r\n"
        ).utf8)
        let rawResp2 = try await Task.detached { try Self.sendRawProxyHTTP(req2, toPort: proxyPort) }.value
        let sepRange2 = try #require(rawResp2.range(of: sep))
        let hdr2 = String(data: rawResp2[..<sepRange2.lowerBound], encoding: .utf8) ?? ""
        #expect(hdr2.lowercased().contains("transfer-encoding: chunked"))
        let decoded2 = try #require(Self.decodeChunkedBody(Data(rawResp2[sepRange2.upperBound...])))
        #expect(decoded2 == largePayload)

        // 3. Chunked request > rewriteBufferLimit streams full 16 KiB to upstream intact
        var req3 = Data((
            "POST http://chunk.example.test:\(upstreamPort)/chunked-large-req HTTP/1.1\r\n" +
            "Host: chunk.example.test:\(upstreamPort)\r\nTransfer-Encoding: chunked\r\n" +
            "Connection: close\r\n\r\n"
        ).utf8)
        req3.append(Self.encodeChunkedBody(largePayload, pieceSize: 1024))
        let rawResp3 = try await Task.detached { try Self.sendRawProxyHTTP(req3, toPort: proxyPort) }.value
        let str3 = String(data: rawResp3, encoding: .utf8) ?? ""
        #expect(str3.contains("200 OK"))
        #expect(receivedPostBodies.withLock { $0.first } == largePayload)
    }

    @Test("NetworkReplayClient enforces SSRF, redirect, and cross-origin credential protections")
    func testNetworkReplaySSRFAndCredentialIsolation() async throws {
        // 1. Blocked loopback / link-local hosts
        for blocked in [
            "http://127.0.0.1:8080/a",
            "http://localhost:9000/a",
            "http://[::1]:8080/a",
            "http://169.254.169.254/latest/meta-data/"
        ] {
            let entry = MITMCaptureEntry(
                bundleID: "com.example.replay",
                method: "GET",
                scheme: "http",
                host: "api.example.test",
                port: 80,
                path: "/a",
                urlString: "http://api.example.test/a",
                disposition: .forwarded
            )
            var didBlock = false
            do {
                _ = try await NetworkReplayClient.replay(
                    entry: entry,
                    overrides: MITMReplayOverrides(urlString: blocked)
                )
            } catch let NetworkReplayError.blockedTarget(reason) {
                didBlock = !reason.isEmpty
            }
            #expect(didBlock, "Expected replay to block \(blocked)")
        }

        // 2. Sensitive header stripping on cross-origin override + redirect blocking
        let seenHeaders = Mutex<[String]>([])
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                seenHeaders.withLock { $0.append(raw) }
                let resp: String
                if raw.contains("/redir") {
                    resp = "HTTP/1.1 302 Found\r\nLocation: http://evil.example.test/steal\r\n" +
                        "Content-Length: 0\r\nConnection: close\r\n\r\n"
                } else {
                    resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                }
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            listener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let p = listener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: p)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            listener.start(queue: .global())
        }
        defer { listener.cancel() }

        let origEntry = MITMCaptureEntry(
            bundleID: "com.example.replay",
            method: "GET",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/v1/me",
            urlString: "https://api.example.test/v1/me",
            requestHeaders: [
                "Authorization": "Bearer super-secret",
                "Cookie": "sid=xyz",
                "X-Custom": "keep-me"
            ],
            disposition: .decrypted
        )

        // With allowSensitiveHeaders: false and cross-origin URL override, creds are stripped
        let replayedSafe = try await NetworkReplayClient.replay(
            entry: origEntry,
            overrides: MITMReplayOverrides(urlString: "http://127.0.0.1:\(port)/check"),
            allowSensitiveHeaders: false,
            blockLoopbackTargets: false
        )
        #expect(replayedSafe.statusCode == 200)
        let wire1 = seenHeaders.withLock { $0.last ?? "" }.lowercased()
        #expect(!wire1.contains("super-secret"))
        #expect(!wire1.contains("sid=xyz"))
        #expect(wire1.contains("x-custom: keep-me"))

        // Cross-origin redirect during replay is blocked
        var redirectBlocked = false
        do {
            _ = try await NetworkReplayClient.replay(
                entry: origEntry,
                overrides: MITMReplayOverrides(urlString: "http://127.0.0.1:\(port)/redir"),
                allowSensitiveHeaders: false,
                blockLoopbackTargets: false
            )
        } catch let NetworkReplayError.blockedTarget(reason) {
            redirectBlocked = reason.contains("redirect")
        }
        #expect(redirectBlocked)
    }

    @Test("v1.0.16 #26 #27 #70 #71 #124: Trailers, truncated decompression, HAR, CRLF, and ReDoS")
    func testRewriteSafetyHARRedactionAndReDoSGuards() throws {
        // #27: Decompression > 4 MB budget sets outputTruncated and skips body rewrite
        let zeros = Data(repeating: 0x41, count: 4 * 1024 * 1024 + 4096)
        let compressedZeros = try (zeros as NSData).compressed(using: .zlib) as Data
        let truncEngine = NetworkRewriteEngine(rules: [
            NetworkRewriteRule(
                name: "Replace A",
                matcher: NetworkRewriteMatcher(urlPattern: "example.test"),
                action: .replaceBody(phase: .response, find: "A", replace: "B", isRegex: false)
            )
        ])
        let truncOut = truncEngine.applyResponseMutations(
            method: "GET",
            host: "example.test",
            urlString: "https://example.test/big",
            statusCode: 200,
            headers: [("Content-Encoding", "deflate"), ("Content-Type", "text/plain")],
            rawBody: compressedZeros
        )
        #expect(!truncOut.bodyModified)
        #expect(truncOut.body == compressedZeros)
        #expect(truncOut.headers.contains {
            $0.name.lowercased() == "content-encoding" && $0.value == "deflate"
        })

        // #71: CR/LF/NUL stripped from headers, redirect targetURL, and mapRemote
        let crlfEngine = NetworkRewriteEngine(rules: [
            NetworkRewriteRule(
                name: "Header Inj",
                matcher: NetworkRewriteMatcher(urlPattern: "inj.example.test"),
                action: .modifyHeaders(
                    phase: .request,
                    set: ["X-Good": "val\r\nX-Injected: evil", "Bad\r\nName": "x"],
                    remove: []
                )
            ),
            NetworkRewriteRule(
                name: "Redirect Inj",
                matcher: NetworkRewriteMatcher(urlPattern: "redir-inj.example.test"),
                action: .redirect(targetURL: "https://safe.example.test/ok\r\nSet-Cookie: a=b", statusCode: 302)
            ),
            NetworkRewriteRule(
                name: "Map Inj",
                matcher: NetworkRewriteMatcher(urlPattern: "map-inj.example.test"),
                action: .mapRemote(
                    targetScheme: "https",
                    targetHost: "good.example.test\r\nEvil: 1",
                    targetPort: 443,
                    targetPathPrefix: "/v1"
                )
            )
        ])
        let injPlan = crlfEngine.planRequest(
            method: "GET",
            scheme: "https",
            host: "inj.example.test",
            port: 443,
            urlString: "https://inj.example.test/",
            headers: []
        )
        #expect(!injPlan.requestHeaders.contains { $0.name.contains("\r") || $0.name.contains("\n") })
        #expect(injPlan.requestHeaders.allSatisfy { !$0.value.contains("\r") && !$0.value.contains("\n") })
        let redirPlan = crlfEngine.planRequest(
            method: "GET",
            scheme: "https",
            host: "redir-inj.example.test",
            port: 443,
            urlString: "https://redir-inj.example.test/",
            headers: []
        )
        #expect(redirPlan.redirect == nil)
        let mapPlan = crlfEngine.planRequest(
            method: "GET",
            scheme: "https",
            host: "map-inj.example.test",
            port: 443,
            urlString: "https://map-inj.example.test/",
            headers: []
        )
        #expect(mapPlan.mapRemoteTarget == nil)

        // #124: Regex cache hit and ReDoS rejection
        let re1 = NetworkRewriteEngine.compiledRegex(pattern: "user_[0-9]+")
        let re2 = NetworkRewriteEngine.compiledRegex(pattern: "user_[0-9]+")
        #expect(re1 != nil)
        #expect(re1 === re2)
        #expect(!NetworkRewriteEngine.isSafeRegexPattern("(a+)+$"))
        #expect(!NetworkRewriteEngine.isSafeRegexPattern("(a|a)+b"))
        #expect(!NetworkRewriteEngine.isSafeRegexPattern("([0-9]+)*"))
        #expect(!NetworkRewriteEngine.isSafeRegexPattern(String(repeating: "a", count: 1025)))
        #expect(NetworkRewriteEngine.compiledRegex(pattern: "(a+)+$") == nil)

        // #70: HARExporter MIME-independent JSON, inline tokens, expanded keys, malformed URL
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signaturepart1234"
        let harEntry = MITMCaptureEntry(
            bundleID: "com.example.har",
            method: "POST",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/login",
            urlString: "https://user:s3cr3t@api.example.test/login?pin=1234&id_token=\(jwt)&extra=Bearer%20tok12345678",
            requestHeaders: [
                "Content-Type": "text/plain",
                "WWW-Authenticate": "Bearer realm=\"x\"",
                "X-Custom-Auth-Note": "Bearer secretToken12345"
            ],
            requestBody: Data(#"{"pass":"hunter2","jwt":"\#(jwt)","note":"Bearer inlineSecret999"}"#.utf8),
            statusCode: 200,
            responseHeaders: [
                "Content-Type": "application/octet-stream",
                "Proxy-Authenticate": "Basic realm=\"p\""
            ],
            responseBody: Data(#"{"totp":"654321","nested":{"signature":"sig999"}}"#.utf8),
            disposition: .decrypted
        )
        let malformedURL = "https://u:p@bad host.example/path?mfa=9988&tok=\(jwt)#access_token=fragsec"
        let malformedEntry = MITMCaptureEntry(
            bundleID: "com.example.har",
            method: "GET",
            scheme: "https",
            host: "bad.example",
            port: 443,
            path: "/path",
            urlString: malformedURL,
            statusCode: 200,
            disposition: .forwarded
        )
        let harData = try HARExporter.export(entries: [harEntry, malformedEntry], redactSensitive: true)
        let harText = try #require(String(data: harData, encoding: .utf8))
        for leaked in ["s3cr3t", "1234", jwt, "tok12345678", "hunter2", "inlineSecret999",
                       "654321", "sig999", "9988", "fragsec", "secretToken12345"] {
            #expect(!harText.contains(leaked), "HAR output leaked secret: \(leaked)")
        }
    }

    @Test("v1.0.16 #106 #113 #124: SSRF isolation, helper PID cache, and async DNS")
    func testSSRFHelperPIDCacheAndAsyncDNS() async throws {
        // #106: isLoopbackHost MUST NOT match RFC1918 / CGNAT / ULA
        #expect(!LocalMITMProxyServer.isLoopbackHost("10.0.0.1"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("172.16.5.4"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("192.168.1.1"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("100.64.0.1"))
        #expect(!LocalMITMProxyServer.isLoopbackHost("fc00::1"))

        // isBlockedSSRFTargetIP blocks loopback + link-local + RFC1918 + CGNAT + ULA
        for blocked in [
            "127.0.0.1", "169.254.169.254", "10.0.0.1", "172.16.0.1", "172.31.255.254",
            "192.168.1.1", "100.64.0.1", "100.127.255.254", "fc00::1", "fd12:3456::1",
            "::ffff:10.0.0.1", "::ffff:192.168.1.1", "::ffff:100.64.0.1"
        ] {
            #expect(LocalMITMProxyServer.isBlockedSSRFTargetIP(blocked), "Expected SSRF block for \(blocked)")
        }
        for allowed in ["8.8.8.8", "1.1.1.1", "172.15.255.254", "172.32.0.1", "100.128.0.1", "2001:4860:4860::8888"] {
            #expect(!LocalMITMProxyServer.isBlockedSSRFTargetIP(allowed), "Unexpected SSRF block for \(allowed)")
        }

        // #106: NetworkReplayClient blocks RFC1918 / CGNAT / ULA + transactionMetrics IP check
        let baseEntry = MITMCaptureEntry(
            bundleID: "com.example.ssrf",
            method: "GET",
            scheme: "http",
            host: "api.example.test",
            port: 80,
            path: "/",
            urlString: "http://api.example.test/",
            disposition: .forwarded
        )
        for target in ["http://10.0.0.1/x", "http://192.168.1.10/x", "http://100.64.0.5/x", "http://[fc00::1]/x"] {
            var blocked = false
            do {
                _ = try await NetworkReplayClient.replay(
                    entry: baseEntry,
                    overrides: MITMReplayOverrides(urlString: target),
                    blockLoopbackTargets: true
                )
            } catch NetworkReplayError.blockedTarget {
                blocked = true
            }
            #expect(blocked, "Expected replay SSRF block for \(target)")
        }
        #expect(NetworkReplayClient.validateConnectedRemoteAddresses(["10.0.0.1"], blockLoopbackTargets: true) != nil)
        #expect(NetworkReplayClient.validateConnectedRemoteAddresses(["127.0.0.1"], blockLoopbackTargets: true) != nil)
        #expect(
            NetworkReplayClient.validateConnectedRemoteAddresses(["93.184.216.34"], blockLoopbackTargets: true) == nil
        )

        // #124: Async DNS resolution off cooperative pool
        let literalAddrs = await NetworkReplayClient.resolveHostAddressesAsync("93.184.216.34")
        #expect(literalAddrs == ["93.184.216.34"])

        // #113: Bounded dynamic helper PID cache still enforces shouldAdmitDynamicPeer
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "HelperCache CA")
        let server = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: MITMServerConfiguration(bundleID: "com.example.cache"),
            allowedClientPIDs: [111]
        )
        let bundlePrefixes = ["/Applications/MyGame.app/"]
        let nsurlPID: pid_t = 9001
        let otherAppPID: pid_t = 222
        let scanCount = Mutex(0)
        let currentRespPID = Mutex<pid_t>(111)

        let execLookup: @Sendable (pid_t) -> String? = { pid in
            switch pid {
            case 111: return "/Applications/MyGame.app/Wrapper/MyGame.app/MyGame"
            case 222: return "/Applications/OtherApp.app/OtherApp"
            case nsurlPID: return "/usr/libexec/nsurlsessiond"
            default: return nil
            }
        }
        let respLookup: @Sendable (pid_t) -> pid_t? = { pid in
            pid == nsurlPID ? currentRespPID.withLock { $0 } : nil
        }

        // First call misses cache -> scans once and caches nsurlPID
        let hit1 = await server.admitDynamicPeer(
            peerPort: 50_001,
            bundlePrefixes: bundlePrefixes,
            portOwnerLookup: { pid, port, _ in pid == nsurlPID && port == 50_002 },
            findSameUIDLookup: { _, _ in
                scanCount.withLock { $0 += 1 }
                return nsurlPID
            },
            executablePathLookup: execLookup,
            responsiblePIDLookup: respLookup
        )
        #expect(hit1)
        #expect(scanCount.withLock { $0 } == 1)
        #expect(await server.currentCachedDynamicHelperPIDs == [nsurlPID])
        // NEVER put nsurlsessiond into static allowedClientPIDs!
        #expect(await server.currentStaticAllowedClientPIDs == [111])

        // Second call hits cache -> zero proc_listpids scans
        let hit2 = await server.admitDynamicPeer(
            peerPort: 50_002,
            bundlePrefixes: bundlePrefixes,
            portOwnerLookup: { pid, port, _ in pid == nsurlPID && port == 50_002 },
            findSameUIDLookup: { _, _ in
                scanCount.withLock { $0 += 1 }
                return nsurlPID
            },
            executablePathLookup: execLookup,
            responsiblePIDLookup: respLookup
        )
        #expect(hit2)
        #expect(scanCount.withLock { $0 } == 1)

        // Third call with different responsiblePID (otherAppPID) MUST be rejected and evicted!
        currentRespPID.withLock { $0 = otherAppPID }
        let hit3 = await server.admitDynamicPeer(
            peerPort: 50_002,
            bundlePrefixes: bundlePrefixes,
            portOwnerLookup: { pid, port, _ in pid == nsurlPID && port == 50_002 },
            findSameUIDLookup: { _, _ in
                scanCount.withLock { $0 += 1 }
                return nsurlPID
            },
            executablePathLookup: execLookup,
            responsiblePIDLookup: respLookup
        )
        #expect(!hit3)
        #expect(await server.currentCachedDynamicHelperPIDs.isEmpty)
    }

    @Test("v1.0.16 #26 #28 #106 #129: Non-UTF8 trailers, half-close FIN, mapRemote SSRF, HTTP/1.0")
    func testProxyFramingHalfCloseMapRemoteSSRFAndHTTP10() async throws {
        // #129 unit check for shouldKeepAlive
        #expect(!LocalMITMProxyServer.shouldKeepAlive(version: "HTTP/1.0", headers: []))
        #expect(LocalMITMProxyServer.shouldKeepAlive(
            version: "HTTP/1.0",
            headers: [("Connection", "keep-alive")]
        ))
        #expect(!LocalMITMProxyServer.shouldKeepAlive(
            version: "HTTP/1.1",
            headers: [("Connection", "keep-alive, close")]
        ))
        #expect(!LocalMITMProxyServer.shouldKeepAlive(
            version: "HTTP/1.1",
            headers: [("Connection", "close, upgrade")]
        ))

        // Upstream server: handles chunked response with non-UTF-8 trailer (#26) + half-close tunnel (#28)
        let upstreamParams = NWParameters.tcp
        upstreamParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let upstreamListener = try NWListener(using: upstreamParams)
        let upstreamQueue = DispatchQueue(label: "test.v1016.upstream")
        upstreamListener.newConnectionHandler = { conn in
            conn.start(queue: upstreamQueue)
            @Sendable func loop() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, _ in
                    guard let data, !data.isEmpty else {
                        conn.cancel()
                        return
                    }
                    let text = String(data: data, encoding: .utf8) ?? ""
                    if text.contains("HALFCLOSE") {
                        // Wait for client FIN (isComplete) or send delayed response after half-close
                        if isComplete {
                            let reply = Data("TUNNEL_DRAINED_OK".utf8)
                            conn.send(content: reply, contentContext: .finalMessage, isComplete: true,
                                      completion: .contentProcessed { _ in conn.cancel() })
                        } else {
                            conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { _, _, fin, _ in
                                if fin {
                                    let reply = Data("TUNNEL_DRAINED_OK".utf8)
                                    conn.send(content: reply, contentContext: .finalMessage, isComplete: true,
                                              completion: .contentProcessed { _ in conn.cancel() })
                                }
                            }
                        }
                        return
                    }
                    if text.contains("/trailer") {
                        var payload = Data(
                            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Obs: ".utf8
                        )
                        payload.append(contentsOf: [0xFF, 0xFE, 0x0D, 0x0A, 0x0D, 0x0A])
                        conn.send(content: payload, completion: .contentProcessed { _ in loop() })
                        return
                    }
                    let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in loop() })
                }
            }
            loop()
        }
        let upstreamPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            upstreamListener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let p = upstreamListener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: p)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            upstreamListener.start(queue: upstreamQueue)
        }
        defer { upstreamListener.cancel() }

        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "MacOver v1016 CA")
        let captureStore = TrafficCaptureStore(bundleID: "com.example.v1016")
        let proxy = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.v1016",
                listenPort: 0,
                mitmAllHosts: false,
                rewriteRules: [
                    NetworkRewriteRule(
                        name: "SSRF MapRemote",
                        matcher: NetworkRewriteMatcher(urlPattern: "ssrf-map.example.test"),
                        action: .mapRemote(
                            targetScheme: "http",
                            targetHost: "10.0.0.1",
                            targetPort: 80,
                            targetPathPrefix: nil
                        )
                    )
                ],
                hostOverrides: ["trailer.example.test": "127.0.0.1", "tunnel.example.test": "127.0.0.1"],
                blockLoopbackTargets: true
            ),
            captureStore: captureStore
        )
        let proxyPort = try await proxy.start()
        defer { Task { await proxy.stop() } }

        // 1. #26: Chunked response with 0xFF 0xFE trailer keeps HTTP/1.1 connection synchronized
        let c1 = NWConnection(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: proxyPort)), using: .tcp)
        let q1 = DispatchQueue(label: "test.v1016.c1")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            c1.stateUpdateHandler = { st in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = st {
                    settled.withLock { $0 = true }
                    cont.resume()
                } else if case let .failed(e) = st {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: e)
                }
            }
            c1.start(queue: q1)
        }
        defer { c1.cancel() }

        @Sendable func receiveUntil(_ conn: NWConnection, contains marker: String? = nil) async throws -> Data {
            var collected = Data()
            while true {
                let (chunk, isComplete): (Data, Bool) = try await withCheckedThrowingContinuation { cont in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { d, _, done, e in
                        if let e {
                            cont.resume(throwing: e)
                        } else {
                            cont.resume(returning: (d ?? Data(), done))
                        }
                    }
                }
                collected.append(chunk)
                if let marker, (String(data: collected, encoding: .utf8) ?? "").contains(marker) {
                    return collected
                }
                if isComplete || chunk.isEmpty {
                    return collected
                }
            }
        }

        let req1 = "GET http://trailer.example.test:\(upstreamPort)/trailer HTTP/1.1\r\n" +
            "Host: trailer.example.test:\(upstreamPort)\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c1.send(content: Data(req1.utf8), completion: .contentProcessed { e in
                if let e { cont.resume(throwing: e) } else { cont.resume() }
            })
        }
        let r1 = try await receiveUntil(c1, contains: "0\r\n\r\n")
        #expect((String(data: r1, encoding: .utf8) ?? "").contains("hello"))

        // Second request on same keep-alive socket with Connection: keep-alive, close (#129)
        let req2 = "GET http://trailer.example.test:\(upstreamPort)/ok HTTP/1.1\r\n" +
            "Host: trailer.example.test:\(upstreamPort)\r\nConnection: keep-alive, close\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c1.send(content: Data(req2.utf8), completion: .contentProcessed { e in
                if let e { cont.resume(throwing: e) } else { cont.resume() }
            })
        }
        let r2 = try await receiveUntil(c1, contains: "\r\n\r\nok")
        let r2Text = String(data: r2, encoding: .utf8) ?? ""
        #expect(r2Text.contains("200 OK"))
        #expect(r2Text.lowercased().contains("connection: close"))

        // 2. #106: mapRemote to RFC1918 (10.0.0.1) is blocked with 403 Forbidden
        let c2 = NWConnection(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: proxyPort)), using: .tcp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            c2.stateUpdateHandler = { st in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = st {
                    settled.withLock { $0 = true }
                    cont.resume()
                } else if case let .failed(e) = st {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: e)
                }
            }
            c2.start(queue: q1)
        }
        defer { c2.cancel() }
        let ssrfReq = "GET http://ssrf-map.example.test/api HTTP/1.1\r\nHost: ssrf-map.example.test\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c2.send(content: Data(ssrfReq.utf8), completion: .contentProcessed { e in
                if let e { cont.resume(throwing: e) } else { cont.resume() }
            })
        }
        let ssrfResp: Data = try await withCheckedThrowingContinuation { cont in
            c2.receive(minimumIncompleteLength: 1, maximumLength: 4096) { d, _, _, e in
                if let e { cont.resume(throwing: e) } else { cont.resume(returning: d ?? Data()) }
            }
        }
        #expect((String(data: ssrfResp, encoding: .utf8) ?? "").contains("403 Forbidden"))

        // 3. #28: CONNECT tunnel half-close (FIN) lets upstream drain response completely
        let c3 = NWConnection(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: proxyPort)), using: .tcp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            c3.stateUpdateHandler = { st in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = st {
                    settled.withLock { $0 = true }
                    cont.resume()
                } else if case let .failed(e) = st {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: e)
                }
            }
            c3.start(queue: q1)
        }
        defer { c3.cancel() }
        let connectReq = "CONNECT tunnel.example.test:\(upstreamPort) HTTP/1.1\r\n" +
            "Host: tunnel.example.test:\(upstreamPort)\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c3.send(content: Data(connectReq.utf8), completion: .contentProcessed { e in
                if let e { cont.resume(throwing: e) } else { cont.resume() }
            })
        }
        let connResp: Data = try await withCheckedThrowingContinuation { cont in
            c3.receive(minimumIncompleteLength: 1, maximumLength: 4096) { d, _, _, e in
                if let e { cont.resume(throwing: e) } else { cont.resume(returning: d ?? Data()) }
            }
        }
        #expect((String(data: connResp, encoding: .utf8) ?? "").contains("200 Connection Established"))
        // Send payload + TCP half-close FIN (.finalMessage, isComplete: true)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            c3.send(
                content: Data("HALFCLOSE".utf8),
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { e in
                    if let e { cont.resume(throwing: e) } else { cont.resume() }
                }
            )
        }
        let drained: Data = try await withCheckedThrowingContinuation { cont in
            c3.receive(minimumIncompleteLength: 1, maximumLength: 4096) { d, _, _, e in
                if let e { cont.resume(throwing: e) } else { cont.resume(returning: d ?? Data()) }
            }
        }
        #expect(String(data: drained, encoding: .utf8) == "TUNNEL_DRAINED_OK")
    }

    @Test
    func wave4SSRFEmptyDNSFailClosedDomainFrontingAndCertStoreConcurrency() async throws {
        // 1. Fail-closed SSRF checks on unresolvable hostnames + public IP allowance + expanded sensitive headers
        #expect(NetworkReplayClient.resolveHostAddressesSync("invalid host name").isEmpty)
        #expect(NetworkReplayClient.isBlockedTargetHost("invalid host name"))
        #expect(await NetworkReplayClient.isBlockedTargetHostAsync("invalid host name"))
        #expect(!NetworkReplayClient.isBlockedTargetHost("8.8.8.8"))
        #expect(NetworkReplayClient.isSensitiveHeaderName("X-CSRF-Header"))
        #expect(NetworkReplayClient.isSensitiveHeaderName("X-Api-Version"))
        #expect(NetworkReplayClient.isSensitiveHeaderName("Signature"))
        #expect(NetworkReplayClient.isSensitiveHeaderName("Credential"))
        #expect(NetworkReplayClient.isSensitiveHeaderName("JWT"))
        #expect(NetworkReplayClient.isSensitiveHeaderName("Bearer"))

        // 2. PerAppCertificateStore concurrent operations preserve valid index.json
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("Wave4CertStore-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let certsDir = tmpDir.appendingPathComponent("Certificates", isDirectory: true)
        let settingsDir = tmpDir.appendingPathComponent("App Settings", isDirectory: true)
        let certStore = PerAppCertificateStore(certificatesBaseURL: certsDir, appSettingsBaseURL: settingsDir)
        let caMaterial = try await withThrowingTaskGroup(
            of: (AppCertificateRecord, Data, Data).self
        ) { group in
            for _ in 0..<6 {
                group.addTask {
                    try certStore.ensureBuiltInRootCA(for: "com.example.wave4")
                }
            }
            var first: (AppCertificateRecord, Data, Data)?
            for try await res in group where first == nil {
                first = res
            }
            return try #require(first)
        }
        #expect(certStore.listCertificates(for: "com.example.wave4").count == 1)

        // 3. HTTPS CONNECT tunnel rejects mismatched Host header (domain fronting) with 421 Misdirected Request
        let captureStore = TrafficCaptureStore(bundleID: "com.example.wave4")
        let proxyServer = try LocalMITMProxyServer(
            rootCertificateDER: caMaterial.1,
            rootPrivateKeyDER: caMaterial.2,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.wave4",
                listenPort: 0,
                mitmAllHosts: true,
                enableNetworkRules: false
            ),
            captureStore: captureStore
        )
        let proxyPort = try await proxyServer.start()
        defer { Task { await proxyServer.stop() } }

        let tlsOpts = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tlsOpts.securityProtocolOptions, { _, _, completion in
            completion(true)
        }, DispatchQueue.global())
        let params = NWParameters(tls: tlsOpts, tcp: .init())
        let privacyCtx = NWParameters.PrivacyContext(description: "Wave4FrontingTest")
        guard let proxyPortObj = NWEndpoint.Port(rawValue: proxyPort) else {
            Issue.record("Invalid proxyPort \(proxyPort)")
            return
        }
        let proxyEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: proxyPortObj)
        privacyCtx.proxyConfigurations = [ProxyConfiguration(httpCONNECTProxy: proxyEndpoint)]
        params.setPrivacyContext(privacyCtx)

        let conn = NWConnection(host: "tunnel.example.test", port: 443, using: params)
        let clientQ = DispatchQueue(label: "wave4.mitm.fronting.client")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            conn.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state {
                    settled.withLock { $0 = true }
                    cont.resume()
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            conn.start(queue: clientQ)
        }
        defer { conn.cancel() }

        let frontedReq = "GET / HTTP/1.1\r\nHost: evil.other.test\r\nConnection: close\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(frontedReq.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
        let respData: Data = try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, err in
                if let err { cont.resume(throwing: err) } else { cont.resume(returning: data ?? Data()) }
            }
        }
        let respText = String(data: respData, encoding: .utf8) ?? ""
        #expect(respText.contains("421 Misdirected Request"))
    }

    @Test
    func wave1HostBucketedAdblockOrderingAndRewriteThroughputBenchmark() throws {
        // 1. Verify exact rule ordering across anchored ||domain/path, unanchored regex, and allow rules
        var patterns: [String] = []
        for idx in 0..<450 {
            patterns.append("||ad\(idx).tracker.test/beacon*")
        }
        patterns.append("@@||ad200.tracker.test/beacon/allow*")
        patterns.append("/evil-unanchored-token/")
        patterns.append("||ad10.tracker.test/beacon/special*,REJECT-200")
        let engine = CanonicalNetworkRuleEngine(rawPatterns: patterns)

        let allowAttr = engine.evaluateWithAttribution(
            host: "sub.ad200.tracker.test",
            urlString: "https://sub.ad200.tracker.test/beacon/allow/1"
        )
        #expect(allowAttr.decision == .allow)

        let blockFirstAttr = engine.evaluateWithAttribution(
            host: "ad10.tracker.test",
            urlString: "https://ad10.tracker.test/beacon/special/evil-unanchored-token/"
        )
        #expect(blockFirstAttr.decision == .block(.defaultBlock))
        #expect(blockFirstAttr.matchedRule == "||ad10.tracker.test/beacon*")

        let mockAttr = engine.evaluateWithAttribution(
            host: "ad10.tracker.test",
            urlString: "https://ad10.tracker.test/other/path"
        )
        #expect(mockAttr.decision == .pass)

        let unanchoredAttr = engine.evaluateWithAttribution(
            host: "clean.example.test",
            urlString: "https://clean.example.test/api/evil-unanchored-token/v1"
        )
        #expect(unanchoredAttr.decision == .block(.defaultBlock))

        let missStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<1_000 {
            let dec = engine.evaluate(host: "api.game.test", urlString: "https://api.game.test/v2/login?uid=42")
            #expect(dec == .pass)
        }
        let missElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - missStart) / 1_000_000.0

        // 2. Precompiled NetworkRewriteEngine throughput over 50 rules x 1,000 requests
        let rewriteRules: [NetworkRewriteRule] = (0..<48).map { idx in
            NetworkRewriteRule(
                name: "rule-\(idx)",
                matcher: NetworkRewriteMatcher(
                    urlPattern: "||svc\(idx).game.test/v1/*",
                    methods: ["GET", "POST"]
                ),
                action: .modifyHeaders(phase: .request, set: ["X-Rule": "\(idx)"], remove: [])
            )
        } + [
            NetworkRewriteRule(
                name: "resp-header",
                matcher: NetworkRewriteMatcher(
                    urlPattern: "||api.game.test/v2/*",
                    methods: ["GET"],
                    statusCodes: [200]
                ),
                action: .modifyHeaders(phase: .response, set: ["X-Matched": "1"], remove: [])
            ),
            NetworkRewriteRule(
                name: "resp-json",
                matcher: NetworkRewriteMatcher(urlPattern: "||other.game.test/*", methods: ["POST"]),
                action: .jsonPatchBody(
                    phase: .response,
                    operations: [JSONBodyPatchOp(op: .set, path: "$.ok", valueJSON: "true")]
                )
            )
        ]
        let rewriteEngine = NetworkRewriteEngine(rules: rewriteRules)
        let reqHeaders = [("Accept", "application/json"), ("User-Agent", "Game/1.0")]

        let rwStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<1_000 {
            let plan = rewriteEngine.planRequest(
                method: "GET",
                scheme: "https",
                host: "api.game.test",
                port: 443,
                urlString: "https://api.game.test/v2/config",
                headers: reqHeaders
            )
            #expect(!plan.isShortCircuited)
            #expect(!rewriteEngine.needsResponseBodyBuffering(
                method: "GET",
                host: "api.game.test",
                urlString: "https://api.game.test/v2/config",
                statusCode: 200
            ))
            let resp = rewriteEngine.applyResponseMutations(
                method: "GET",
                host: "api.game.test",
                urlString: "https://api.game.test/v2/config",
                statusCode: 200,
                headers: [("Content-Type", "application/json")],
                rawBody: nil
            )
            #expect(resp.headersModified)
        }
        let rwElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - rwStart) / 1_000_000.0
        print(
            "[BENCH] 452-rule CanonicalNetworkRuleEngine x1000: \(String(format: "%.2f", missElapsedMs)) ms | " +
                "50-rule NetworkRewriteEngine x1000: \(String(format: "%.2f", rwElapsedMs)) ms"
        )
        #expect(rwElapsedMs < 2_000.0)
    }

    @Test
    func wave2AUpstreamKeepAliveReuseAndStaleSocketRetry() async throws {
        let mitmCA = try X509CertificateGenerator.generateRootCA(commonName: "KeepAlive Test MITM CA")
        let originParams = NWParameters.tcp
        originParams.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let originListener = try NWListener(using: originParams)
        let originQueue = DispatchQueue(label: "test.wave2a.keepalive.origin")
        let acceptCount = Mutex<Int>(0)
        let reqCount = Mutex<Int>(0)

        originListener.newConnectionHandler = { conn in
            acceptCount.withLock { $0 += 1 }
            conn.start(queue: originQueue)
            @Sendable func serveLoop(_ accumulated: Data) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, _ in
                    var buf = accumulated
                    if let data {
                        buf.append(data)
                    }
                    let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
                    while let range = buf.range(of: sep) {
                        buf.removeSubrange(..<range.upperBound)
                        let n = reqCount.withLock { c -> Int in
                            c += 1
                            return c
                        }
                        if n == 51 {
                            conn.cancel()
                            return
                        }
                        let body = "ok-\(n)"
                        let resp = "HTTP/1.1 200 OK\r\n" +
                            "Content-Length: \(body.utf8.count)\r\n" +
                            "Connection: keep-alive\r\n\r\n\(body)"
                        conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in })
                    }
                    if isComplete || (data == nil || data?.isEmpty == true) {
                        return
                    }
                    serveLoop(buf)
                }
            }
            serveLoop(Data())
        }

        let originPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            originListener.stateUpdateHandler = { state in
                let ok = settled.withLock { done -> Bool in
                    guard !done else { return false }
                    switch state {
                    case .ready, .failed, .cancelled:
                        done = true
                        return true
                    default:
                        return false
                    }
                }
                guard ok else { return }
                if case .ready = state, let p = originListener.port?.rawValue {
                    cont.resume(returning: p)
                } else {
                    cont.resume(throwing: MITMProxyError.failedToStartListener("origin start failed"))
                }
            }
            originListener.start(queue: originQueue)
        }
        defer { originListener.cancel() }

        let config = MITMServerConfiguration(
            bundleID: "com.example.keepalive",
            listenPort: 0,
            mitmAllHosts: false,
            blockLoopbackTargets: false
        )
        let proxy = try LocalMITMProxyServer(
            rootCertificateDER: mitmCA.certificateDER,
            rootPrivateKeyDER: mitmCA.privateKeyDER,
            configuration: config
        )
        let proxyPort = try await proxy.start()
        defer { Task { await proxy.stop() } }

        let proxyConn = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: proxyPort) ?? .http,
            using: .tcp
        )
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            proxyConn.stateUpdateHandler = { state in
                let ok = settled.withLock { done -> Bool in
                    guard !done else { return false }
                    if case .ready = state { done = true; return true }
                    if case .failed = state { done = true; return true }
                    return false
                }
                guard ok else { return }
                if case .ready = state {
                    cont.resume()
                } else {
                    cont.resume(throwing: MITMProxyError.upstreamConnectionFailed("proxy connect failed"))
                }
            }
            proxyConn.start(queue: originQueue)
        }
        defer { proxyConn.cancel() }

        @Sendable func sendProxyHTTP(seq: Int) async throws -> String {
            let wire = "GET http://127.0.0.1:\(originPort)/ping/\(seq) HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(originPort)\r\n" +
                "Connection: keep-alive\r\n\r\n"
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                proxyConn.send(content: Data(wire.utf8), completion: .contentProcessed { err in
                    if let err { cont.resume(throwing: err) } else { cont.resume() }
                })
            }
            let reply = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                proxyConn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, err in
                    if let data {
                        cont.resume(returning: data)
                    } else if let err {
                        cont.resume(throwing: err)
                    } else {
                        cont.resume(returning: Data())
                    }
                }
            }
            return String(data: reply, encoding: .utf8) ?? ""
        }

        let startNs = DispatchTime.now().uptimeNanoseconds
        for idx in 1...50 {
            let reply = try await sendProxyHTTP(seq: idx)
            #expect(reply.contains("200 OK"))
            #expect(reply.contains("ok-\(idx)"))
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        let dialsDuring50 = acceptCount.withLock { $0 }
        #expect(dialsDuring50 <= 2)

        // Request #51 triggers origin close on pooled socket; proxy must seamlessly retry and deliver #52 (200 OK)
        let retryReply = try await sendProxyHTTP(seq: 51)
        #expect(retryReply.contains("200 OK"))
        #expect(retryReply.contains("ok-52"))
        #expect(acceptCount.withLock { $0 } >= dialsDuring50 + 1)

        print(
            "[BENCH] LocalMITMProxyServer 50 keep-alive HTTP requests: \(String(format: "%.2f", elapsedMs)) ms " +
                "(origin TCP dials: \(dialsDuring50))"
        )
    }

    @Test
    func wave2ADNSCacheAndPerAppCertificateStoreStatCache() async throws {
        async let r1 = NetworkReplayClient.resolveHostAddressesAsync("localhost")
        async let r2 = NetworkReplayClient.resolveHostAddressesAsync("localhost")
        async let r3 = NetworkReplayClient.resolveHostAddressesAsync("localhost")
        let resolved = await [r1, r2, r3]
        for list in resolved {
            #expect(!list.isEmpty)
        }
        let cachedSync = NetworkReplayClient.resolveHostAddressesSync("localhost")
        #expect(!cachedSync.isEmpty)

        let fm = FileManager.default
        let rootDir = fm.temporaryDirectory.appendingPathComponent("cert-cache-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: rootDir) }

        let store = PerAppCertificateStore(
            certificatesBaseURL: rootDir.appendingPathComponent("Certs", isDirectory: true),
            appSettingsBaseURL: rootDir.appendingPathComponent("Settings", isDirectory: true)
        )
        let bundleID = "com.example.cachetest"
        let rootCA = try store.ensureBuiltInRootCA(for: bundleID)
        #expect(store.listCertificates(for: bundleID).count == 1)
        #expect(store.builtInRootCAMaterial(for: bundleID)?.certificateDER == rootCA.certificateDER)

        let extraCA = try X509CertificateGenerator.generateRootCA(commonName: "Extra Test CA")
        let pemData = Data(X509CertificateInspector.exportPEM(der: extraCA.certificateDER).utf8)
        let imported = try store.importCertificateData(pemData, label: "Extra", for: bundleID)
        #expect(store.listCertificates(for: bundleID).count == 2)
        #expect(store.enabledCustomAnchorDERs(for: bundleID) == [extraCA.certificateDER])

        try store.setCertificateEnabled(id: imported[0].id, enabled: false, for: bundleID)
        #expect(store.enabledCustomAnchorDERs(for: bundleID).isEmpty)

        try store.deleteCertificate(id: imported[0].id, for: bundleID)
        #expect(store.listCertificates(for: bundleID).count == 1)
    }

    @Test
    func wave2BTrafficCaptureStoreRingBufferAndHTTPBodyDecoder() throws {
        let store = TrafficCaptureStore(bundleID: "com.test.ring", maxEntries: 4)
        var appendedIDs: [UUID] = []
        for idx in 0..<7 {
            let host = (idx % 2 == 0) ? "a.example.test" : "b.example.test"
            let entry = MITMCaptureEntry(
                bundleID: "com.test.ring",
                method: "GET",
                scheme: "https",
                host: host,
                port: 443,
                path: "/\(idx)",
                urlString: "https://\(host)/\(idx)",
                statusCode: 200,
                durationMs: Double(idx + 1),
                disposition: .decrypted
            )
            appendedIDs.append(entry.id)
            store.append(entry)
        }

        let retained = store.entries()
        #expect(retained.count == 4)
        #expect(retained.map(\.path) == ["/3", "/4", "/5", "/6"])
        #expect(store.revision == 7)
        for evictedID in appendedIDs.prefix(3) {
            #expect(store.entry(id: evictedID) == nil)
        }
        for keptID in appendedIDs.suffix(4) {
            #expect(store.entry(id: keptID)?.id == keptID)
        }

        let hostMap = Dictionary(uniqueKeysWithValues: store.statsSnapshot().topHosts.map { ($0.host, $0.count) })
        #expect(hostMap["a.example.test"] == 2)
        #expect(hostMap["b.example.test"] == 2)

        store.clear()
        #expect(store.entries().isEmpty)
        #expect(store.revision == 8)
        #expect(store.statsSnapshot().topHosts.isEmpty)

        #expect(HTTPBodyDecoder.hexString(for: Data([0x00, 0x0A, 0xFF, 0x42])) == "00 0A FF 42")
        let payload = Data(#"{"wave":"2b","ok":true}"#.utf8)
        let compressed = payload.withUnsafeBytes { rawBuf -> Data in
            guard let srcPtr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return Data() }
            let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)
            defer { dst.deallocate() }
            let written = compression_encode_buffer(dst, 1024, srcPtr, payload.count, nil, COMPRESSION_ZLIB)
            return written > 0 ? Data(bytes: dst, count: written) : Data()
        }
        #expect(!compressed.isEmpty)
        var gzipped = Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0, 0xFF])
        gzipped.append(compressed)
        gzipped.append(contentsOf: [0, 0, 0, 0])
        var isize = UInt32(truncatingIfNeeded: payload.count).littleEndian
        withUnsafeBytes(of: &isize) { gzipped.append(contentsOf: $0) }
        let decoded = HTTPBodyDecoder.decode(gzipped, headers: ["Content-Encoding": "gzip"])
        #expect(!decoded.decodingFailed)
        #expect(decoded.data == payload)
    }

    @Test
    func bufferedConnectionCompactionOver160KBAndSnapshotUpdatesAtomicity() async throws {
        // 1. Verify BufferedConnection.compactIfNeeded keeps buffer zero-indexed beyond >64 KB compactions
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "test.buffered.compact")

        let serverConnBox = Mutex<NWConnection?>(nil)
        listener.newConnectionHandler = { conn in
            conn.start(queue: queue)
            serverConnBox.withLock { $0 = conn }
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { cont in
            let settled = Mutex(false)
            listener.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state, let bound = listener.port?.rawValue {
                    settled.withLock { $0 = true }
                    cont.resume(returning: bound)
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            listener.start(queue: queue)
        }
        defer { listener.cancel() }

        let clientConn = NWConnection(
            host: "127.0.0.1",
            port: try #require(NWEndpoint.Port(rawValue: port)),
            using: .tcp
        )
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let settled = Mutex(false)
            clientConn.stateUpdateHandler = { state in
                guard !settled.withLock({ $0 }) else { return }
                if case .ready = state {
                    settled.withLock { $0 = true }
                    cont.resume()
                } else if case let .failed(err) = state {
                    settled.withLock { $0 = true }
                    cont.resume(throwing: err)
                }
            }
            clientConn.start(queue: queue)
        }
        defer { clientConn.cancel() }

        for _ in 0..<20 where serverConnBox.withLock({ $0 == nil }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let serverConn = try #require(serverConnBox.withLock { $0 })
        defer { serverConn.cancel() }

        var payload = Data(repeating: 0x41, count: 160_000)
        for i in 0..<payload.count {
            payload[i] = UInt8((i * 131 + 7) & 0x7F)
        }
        let headerSuffix = Data("GET /test HTTP/1.1\r\nHost: example.test\r\n\r\n".utf8)
        var wire = payload
        wire.append(headerSuffix)

        serverConn.send(content: wire, completion: .contentProcessed { _ in
            serverConn.send(content: Data(), contentContext: .finalMessage, isComplete: true, completion: .idempotent)
        })

        let buffered = BufferedConnection(connection: clientConn)
        var received = Data()
        while received.count < payload.count {
            let need = min(17_000, payload.count - received.count)
            let chunk = try await buffered.readUpTo(maxCount: need)
            if chunk.isEmpty { break }
            received.append(chunk)
        }
        #expect(received == payload)
        let headerBlock = try await buffered.readHeaderBlock()
        #expect(headerBlock == Data("GET /test HTTP/1.1\r\nHost: example.test".utf8))

        // 2. Verify TrafficCaptureStore.snapshotUpdates pairs entries and revision atomically
        let store = TrafficCaptureStore(bundleID: "com.example.snapatomic")
        let stream = store.snapshotUpdates()
        var iterator = stream.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial?.entries.isEmpty == true)
        #expect(initial?.revision == 0)

        let entry = MITMCaptureEntry(
            bundleID: "com.example.snapatomic",
            method: "GET",
            scheme: "https",
            host: "snap.example.test",
            port: 443,
            path: "/ok",
            urlString: "https://snap.example.test/ok",
            statusCode: 200,
            durationMs: 1.0,
            disposition: .forwarded
        )
        store.append(entry)
        let update = await iterator.next()
        #expect(update?.entries.count == 1)
        #expect(update?.revision == 1)
    }

    @Test
    func trafficCaptureStoreEnforcesTotalBodyByteBudgetWithFIFOEviction() {
        let store = TrafficCaptureStore(
            bundleID: "com.example.bytebudget",
            maxEntries: 50,
            maxBodyBytes: 4096,
            maxTotalBodyBytes: 3072
        )
        var ids: [UUID] = []
        for idx in 0..<4 {
            let entry = MITMCaptureEntry(
                bundleID: "com.example.bytebudget",
                method: "POST",
                scheme: "https",
                host: "api.example.test",
                port: 443,
                path: "/item/\(idx)",
                urlString: "https://api.example.test/item/\(idx)",
                requestBody: Data(repeating: UInt8(idx + 1), count: 1024),
                statusCode: 200,
                responseBody: Data(repeating: UInt8(idx + 10), count: 1024),
                durationMs: 2.0,
                disposition: .decrypted
            )
            ids.append(entry.id)
            store.append(entry)
        }

        // Total appended body bytes = 4 * 2048 = 8192 > 3072; only newest entry (2048 B) fits cleanly.
        let allEntries = store.entries()
        #expect(allEntries.count == 4)
        for i in 0..<3 {
            let entry = store.entry(id: ids[i])
            #expect(entry != nil)
            #expect(entry?.requestBody == nil)
            #expect(entry?.responseBody == nil)
            #expect(entry?.requestBodyTruncated == true)
            #expect(entry?.responseBodyTruncated == true)
        }
        let newest = store.entry(id: ids[3])
        #expect(newest?.requestBody?.count == 1024)
        #expect(newest?.responseBody?.count == 1024)
    }

    @Test
    func trafficCaptureStoreWebSocketRingBufferRetainsNewestFramesChronologically() {
        let store = TrafficCaptureStore(bundleID: "com.example.wsring")
        let entryID = UUID()
        for seq in 0..<250 {
            let frame = MITMWebSocketFrame(
                direction: seq.isMultiple(of: 2) ? .outbound : .inbound,
                opcode: 0x1,
                isText: true,
                isFin: true,
                payloadSize: seq + 1,
                previewText: "frame-\(seq)",
                payloadHex: ""
            )
            store.appendWebSocketFrame(frame, for: entryID)
        }
        let retained = store.webSocketFrames(for: entryID)
        #expect(retained.count == 200)
        #expect(retained.first?.previewText == "frame-50")
        #expect(retained.last?.previewText == "frame-249")
        #expect(store.statsSnapshot().wsFrameCount == 250)
    }

    @Test
    func postAuditHeadKeepAliveNoFramingDesyncAndOriginalBodyBudget() async throws {
        // 1. Original bodies are counted/clipped/stripped by TrafficCaptureStore.
        let store = TrafficCaptureStore(
            bundleID: "com.example.origbudget",
            maxEntries: 20,
            maxBodyBytes: 1024,
            maxTotalBodyBytes: 4500
        )
        let entry1 = MITMCaptureEntry(
            bundleID: "com.example.origbudget",
            method: "POST",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/first",
            urlString: "https://api.example.test/first",
            requestBody: Data(repeating: 0x41, count: 2048),
            statusCode: 200,
            responseBody: Data(repeating: 0x42, count: 2048),
            durationMs: 1.0,
            disposition: .rewritten,
            originalRequestBody: Data(repeating: 0x43, count: 2048),
            originalResponseBody: Data(repeating: 0x44, count: 2048)
        )
        let entry2 = MITMCaptureEntry(
            bundleID: "com.example.origbudget",
            method: "POST",
            scheme: "https",
            host: "api.example.test",
            port: 443,
            path: "/second",
            urlString: "https://api.example.test/second",
            requestBody: Data(repeating: 0x45, count: 512),
            statusCode: 200,
            responseBody: Data(repeating: 0x46, count: 512),
            durationMs: 1.0,
            disposition: .rewritten,
            originalRequestBody: Data(repeating: 0x47, count: 512),
            originalResponseBody: Data(repeating: 0x48, count: 512)
        )
        store.append(entry1)
        let clippedFirst = try #require(store.entry(id: entry1.id))
        #expect(clippedFirst.requestBody?.count == 1024)
        #expect(clippedFirst.originalRequestBody?.count == 1024)
        #expect(clippedFirst.originalResponseBody?.count == 1024)
        store.append(entry2)
        let evictedFirst = try #require(store.entry(id: entry1.id))
        #expect(evictedFirst.requestBody == nil)
        #expect(evictedFirst.responseBody == nil)
        #expect(evictedFirst.originalRequestBody == nil)
        #expect(evictedFirst.originalResponseBody == nil)

        // 2. NetworkRewriteEngine.planRequest populates requestHeaderMap when rules don't match.
        let emptyEngine = NetworkRewriteEngine(rules: [])
        let emptyPlan = emptyEngine.planRequest(
            method: "GET",
            scheme: "https",
            host: "example.test",
            port: 443,
            urlString: "https://example.test/ping",
            headers: [("X-Trace-ID", "abc-123")],
            existingHeaderMap: nil
        )
        #expect(emptyPlan.requestHeaderMap["X-Trace-ID"] == "abc-123")

        // 3. HEAD followed by GET over same keep-alive socket has zero framing desynchronization.
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("HeadKeepAlive-\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }
        let certStore = PerAppCertificateStore(
            certificatesBaseURL: tmpDir.appendingPathComponent("Certs", isDirectory: true),
            appSettingsBaseURL: tmpDir.appendingPathComponent("Settings", isDirectory: true)
        )
        let caMaterial = try certStore.ensureBuiltInRootCA(for: "com.example.headkeepalive")
        let mockRule = NetworkRewriteRule(
            name: "Mock KeepAlive",
            matcher: NetworkRewriteMatcher(urlPattern: "||head-test.example.test^"),
            action: .mockResponse(
                statusCode: 200,
                headers: [:],
                body: "{\"ok\":true}",
                bodyIsBase64: false,
                delayMs: 0
            )
        )
        let server = try LocalMITMProxyServer(
            rootCertificateDER: caMaterial.1,
            rootPrivateKeyDER: caMaterial.2,
            configuration: MITMServerConfiguration(
                bundleID: "com.example.headkeepalive",
                listenPort: 0,
                mitmAllHosts: false,
                rewriteRules: [mockRule]
            )
        )
        let port = try await server.start()
        defer { Task { await server.stop() } }

        let sockFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(sockFD >= 0)
        defer { if sockFD >= 0 { _ = Darwin.close(sockFD) } }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connectRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(sockFD, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(connectRC == 0)

        let req1 = "HEAD http://head-test.example.test/item HTTP/1.1\r\n" +
            "Host: head-test.example.test\r\nConnection: keep-alive\r\n\r\n"
        let req2 = "GET http://head-test.example.test/item HTTP/1.1\r\n" +
            "Host: head-test.example.test\r\nConnection: close\r\n\r\n"
        let wire = Data((req1 + req2).utf8)
        let sentCount = wire.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return Darwin.send(sockFD, base, wire.count, 0)
        }
        #expect(sentCount == wire.count)

        var responseBytes = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(sockFD, &buf, buf.count, 0)
            if n > 0 {
                responseBytes.append(contentsOf: buf.prefix(n))
            } else {
                break
            }
        }
        let responseText = try #require(String(bytes: responseBytes, encoding: .utf8))
        let parts = responseText.components(separatedBy: "\r\n\r\n")
        #expect(parts.count == 3)
        #expect(parts[0].contains("HTTP/1.1 200 OK"))
        #expect(parts[1].hasPrefix("HTTP/1.1 200 OK"))
        #expect(parts[2] == "{\"ok\":true}")
    }
}

private final class AtomicCallbackCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var lastEntryCount = 0

    func record(count: Int) {
        lock.lock()
        calls += 1
        lastEntryCount = count
        lock.unlock()
    }

    func snapshot() -> (calls: Int, lastEntryCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (calls, lastEntryCount)
    }
}
