import Foundation

public struct LumineSignatureEnvelope: Codable, Sendable, Equatable {
    public let algorithm: String
    public let keyId: String
    public let signature: String

    public init(algorithm: String, keyId: String, signature: String) {
        self.algorithm = algorithm
        self.keyId = keyId
        self.signature = signature
    }
}

public enum LuminePublicKeyRole: String, Codable, Sendable {
    case current
    case next
    case retired
}

public struct LuminePublicKeyRecord: Codable, Sendable, Equatable {
    public let keyId: String
    public let algorithm: String
    public let role: LuminePublicKeyRole
    public let publicKeyBase64: String
    public let notAfter: String?

    public init(
        keyId: String,
        algorithm: String = "Ed25519",
        role: LuminePublicKeyRole,
        publicKeyBase64: String,
        notAfter: String? = nil
    ) {
        self.keyId = keyId
        self.algorithm = algorithm
        self.role = role
        self.publicKeyBase64 = publicKeyBase64
        self.notAfter = notAfter
    }
}

public struct LumineManifestExecutable: Codable, Sendable, Equatable {
    public let path: String
    public let cdhash: String

    public init(path: String, cdhash: String) {
        self.path = path
        self.cdhash = cdhash
    }
}

public struct LumineManifestFileEntry: Codable, Sendable, Equatable {
    public let path: String
    public let sha256: String
    public let size: Int
    public let mode: String

    public init(path: String, sha256: String, size: Int, mode: String) {
        self.path = path
        self.sha256 = sha256
        self.size = size
        self.mode = mode
    }
}

public struct LumineWeightShard: Codable, Sendable, Equatable {
    public let path: String
    public let sha256: String
    public let size: Int

    public init(path: String, sha256: String, size: Int) {
        self.path = path
        self.sha256 = sha256
        self.size = size
    }
}

public struct LumineWeightManifest: Codable, Sendable, Equatable {
    public let modelId: String
    public let sourceRepo: String?
    public let revision: String
    public let quant: String
    public let dirName: String?
    public let minMemoryGB: Int
    public let actionDfaSha256: String
    public let weightsSha256: String?
    public let draftVocabSha256: String?
    public let shards: [LumineWeightShard]

    public init(
        modelId: String,
        sourceRepo: String? = nil,
        revision: String,
        quant: String,
        dirName: String? = nil,
        minMemoryGB: Int,
        actionDfaSha256: String,
        weightsSha256: String? = nil,
        draftVocabSha256: String? = nil,
        shards: [LumineWeightShard]
    ) {
        self.modelId = modelId
        self.sourceRepo = sourceRepo
        self.revision = revision
        self.quant = quant
        self.dirName = dirName
        self.minMemoryGB = minMemoryGB
        self.actionDfaSha256 = actionDfaSha256
        self.weightsSha256 = weightsSha256
        self.draftVocabSha256 = draftVocabSha256
        self.shards = shards
    }
}

public struct LumineRuntimeManifest: Codable, Sendable, Equatable {
    public let schemaVersion: String?
    public let id: String
    public let version: String
    public let protocolVersion: String
    public let minHostVersion: String
    public let arch: String
    public let keyId: String
    public let metallibSha256: String?
    public let createdAt: String?
    public let executables: [LumineManifestExecutable]
    public let files: [LumineManifestFileEntry]
    public let weights: [LumineWeightManifest]?

    public init(
        schemaVersion: String? = "1.0",
        id: String,
        version: String,
        protocolVersion: String,
        minHostVersion: String,
        arch: String = "arm64",
        keyId: String,
        metallibSha256: String? = nil,
        createdAt: String? = nil,
        executables: [LumineManifestExecutable],
        files: [LumineManifestFileEntry],
        weights: [LumineWeightManifest]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.version = version
        self.protocolVersion = protocolVersion
        self.minHostVersion = minHostVersion
        self.arch = arch
        self.keyId = keyId
        self.metallibSha256 = metallibSha256
        self.createdAt = createdAt
        self.executables = executables
        self.files = files
        self.weights = weights
    }
}

public struct LumineReleaseRevocations: Codable, Sendable, Equatable {
    public let versions: [String]
    public let cdhashes: [String]
    public let keyIds: [String]

    public init(versions: [String] = [], cdhashes: [String] = [], keyIds: [String] = []) {
        self.versions = versions
        self.cdhashes = cdhashes
        self.keyIds = keyIds
    }
}

public struct LumineReleaseVersionEntry: Codable, Sendable, Equatable {
    public let version: String
    public let protocolVersion: String
    public let minHostVersion: String
    public let arch: String
    public let archiveUrl: String
    public let archiveSha256: String
    public let archiveSize: Int
    public let manifestUrl: String
    public let manifestSigUrl: String
    public let manifestSha256: String
    public let cdhashes: [String]?
    public let publishedAt: String?
    public let channel: String?

    public init(
        version: String,
        protocolVersion: String,
        minHostVersion: String,
        arch: String = "arm64",
        archiveUrl: String,
        archiveSha256: String,
        archiveSize: Int,
        manifestUrl: String,
        manifestSigUrl: String,
        manifestSha256: String,
        cdhashes: [String]? = nil,
        publishedAt: String? = nil,
        channel: String? = "stable"
    ) {
        self.version = version
        self.protocolVersion = protocolVersion
        self.minHostVersion = minHostVersion
        self.arch = arch
        self.archiveUrl = archiveUrl
        self.archiveSha256 = archiveSha256
        self.archiveSize = archiveSize
        self.manifestUrl = manifestUrl
        self.manifestSigUrl = manifestSigUrl
        self.manifestSha256 = manifestSha256
        self.cdhashes = cdhashes
        self.publishedAt = publishedAt
        self.channel = channel
    }
}

public struct LumineReleaseIndex: Codable, Sendable, Equatable {
    public let schemaVersion: String
    public let id: String
    public let keyId: String
    public let generatedAt: String
    public let notAfter: String
    public let latest: String?
    public let versions: [LumineReleaseVersionEntry]
    public let revoked: LumineReleaseRevocations
    public let publicKeys: [LuminePublicKeyRecord]?
    public let weights: [LumineWeightManifest]?

    public init(
        schemaVersion: String = "1.0",
        id: String,
        keyId: String,
        generatedAt: String,
        notAfter: String,
        latest: String? = nil,
        versions: [LumineReleaseVersionEntry],
        revoked: LumineReleaseRevocations = LumineReleaseRevocations(),
        publicKeys: [LuminePublicKeyRecord]? = nil,
        weights: [LumineWeightManifest]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.keyId = keyId
        self.generatedAt = generatedAt
        self.notAfter = notAfter
        self.latest = latest
        self.versions = versions
        self.revoked = revoked
        self.publicKeys = publicKeys
        self.weights = weights
    }
}
