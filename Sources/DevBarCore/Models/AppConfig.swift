import Foundation

public enum AppConfigDecodingError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedSchemaVersion(Int)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedSchemaVersion(version):
            "DevBar cannot read configuration schema version \(version). Update DevBar before opening this configuration."
        }
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public static let supportedSchemaVersion = 1

    public var schemaVersion: Int
    public var workspaces: [WorkspaceConfig]
    public var preferences: PreferencesConfig

    public init(
        schemaVersion: Int = AppConfig.supportedSchemaVersion,
        workspaces: [WorkspaceConfig],
        preferences: PreferencesConfig
    ) {
        self.schemaVersion = schemaVersion
        self.workspaces = workspaces
        self.preferences = preferences
    }

    public static let empty = AppConfig(workspaces: [], preferences: .default)

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.supportedSchemaVersion else {
            throw AppConfigDecodingError.unsupportedSchemaVersion(schemaVersion)
        }
        self.schemaVersion = schemaVersion
        workspaces = try container.decode([WorkspaceConfig].self, forKey: .workspaces)
        preferences = try container.decode(PreferencesConfig.self, forKey: .preferences)
    }
}

public struct WorkspaceConfig: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var rootDirectory: String
    public var iconSymbol: String
    public var tintHex: String
    public var environment: [EnvironmentEntry]
    public var services: [ServiceConfig]
    public var worktreeOverrides: [String: [String: WorktreeServiceOverride]]? = nil
    public var worktreeRules: [String: WorktreeServiceOverride]? = nil

    public func worktreeRule(for serviceID: UUID, at path: String) -> WorktreeServiceOverride? {
        worktreeOverrides?[path]?[serviceID.uuidString] ?? worktreeRules?[serviceID.uuidString]
    }

    mutating func removeOrphanedWorktreeOverrides() {
        let serviceIDs = Set(services.map { $0.id.uuidString })
        worktreeRules = worktreeRules?.filter { serviceIDs.contains($0.key) }
        guard let worktreeOverrides else { return }
        let remaining = worktreeOverrides.mapValues { $0.filter { serviceIDs.contains($0.key) } }
            .filter { !$0.value.isEmpty }
        self.worktreeOverrides = remaining.isEmpty ? nil : remaining
    }

    mutating func removeWorktreeOverride(at path: String) {
        worktreeOverrides?[path] = nil
        if worktreeOverrides?.isEmpty == true {
            worktreeOverrides = nil
        }
    }

    public init(
        id: UUID = UUID(),
        name: String,
        rootDirectory: String,
        iconSymbol: String,
        tintHex: String,
        environment: [EnvironmentEntry],
        services: [ServiceConfig]
    ) {
        self.id = id
        self.name = name
        self.rootDirectory = rootDirectory
        self.iconSymbol = iconSymbol
        self.tintHex = tintHex
        self.environment = environment
        self.services = services
    }
}

public struct ServiceConfig: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var workingDirectory: WorkingDirectory
    public var command: String
    public var includeInStartAll: Bool
    public var environment: [EnvironmentEntry]
    public var healthCheck: HealthCheckConfig
    public var listeningPorts: [Int]?
    public var mutualExclusionGroup: String?
    public var portEnvironmentVariable: String?

    public init(
        id: UUID = UUID(),
        name: String,
        workingDirectory: WorkingDirectory,
        command: String,
        includeInStartAll: Bool = true,
        environment: [EnvironmentEntry] = [],
        healthCheck: HealthCheckConfig = .none,
        listeningPorts: [Int]? = nil,
        mutualExclusionGroup: String? = nil,
        portEnvironmentVariable: String? = nil
    ) {
        self.id = id
        self.name = name
        self.workingDirectory = workingDirectory
        self.command = command
        self.includeInStartAll = includeInStartAll
        self.environment = environment
        self.healthCheck = healthCheck
        self.listeningPorts = listeningPorts
        self.mutualExclusionGroup = mutualExclusionGroup
        self.portEnvironmentVariable = portEnvironmentVariable
    }

    public var effectiveMutualExclusionGroup: String? {
        let value = mutualExclusionGroup?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    public var effectivePortEnvironmentVariable: String {
        let value = portEnvironmentVariable?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? "PORT" : value
    }
}

public enum WorkingDirectory: Codable, Equatable, Sendable {
    case relative(String)
    case absolute(String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case path
    }

    private enum Kind: String, Codable {
        case relative
        case absolute
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let path = try container.decode(String.self, forKey: .path)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .relative: self = .relative(path)
        case .absolute: self = .absolute(path)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .relative(path):
            try container.encode(Kind.relative, forKey: .kind)
            try container.encode(path, forKey: .path)
        case let .absolute(path):
            try container.encode(Kind.absolute, forKey: .kind)
            try container.encode(path, forKey: .path)
        }
    }
}

public struct EnvironmentEntry: Codable, Equatable, Sendable {
    public var key: String
    public var value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public enum HealthCheckConfig: Codable, Equatable, Sendable {
    case none
    case http(URL)
    case tcp(host: String, port: Int)

    private enum CodingKeys: String, CodingKey {
        case kind
        case url
        case host
        case port
    }

    private enum Kind: String, Codable {
        case none
        case http
        case tcp
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .none:
            self = .none
        case .http:
            self = .http(try container.decode(URL.self, forKey: .url))
        case .tcp:
            self = .tcp(
                host: try container.decode(String.self, forKey: .host),
                port: try container.decode(Int.self, forKey: .port)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none:
            try container.encode(Kind.none, forKey: .kind)
        case let .http(url):
            try container.encode(Kind.http, forKey: .kind)
            try container.encode(url, forKey: .url)
        case let .tcp(host, port):
            try container.encode(Kind.tcp, forKey: .kind)
            try container.encode(host, forKey: .host)
            try container.encode(port, forKey: .port)
        }
    }
}

public struct PreferencesConfig: Codable, Equatable, Sendable {
    public static let defaultLogDirectory = "/tmp/DevBar/Logs"
    public static let defaultLogViewerEntryLimit = 5_000
    public static let defaultLogRetentionDays = 7
    public static let logRetentionDaysRange = 1...365
    public static let logViewerEntryLimitRange = 100...10_000
    public static let mcpPortRange = 1_024...65_535
    public static let defaultMCPPort = 43_171

    public var shellPath: String
    public var logDirectory: String
    public var logFileSizeMiB: Int
    public var logFileCount: Int
    public var logRetentionDays: Int
    public var logViewerEntryLimit: Int
    public var sigintGraceSeconds: Int
    public var sigtermGraceSeconds: Int
    public var mcpPort: Int

    public init(
        shellPath: String,
        logDirectory: String = PreferencesConfig.defaultLogDirectory,
        logFileSizeMiB: Int,
        logFileCount: Int,
        logRetentionDays: Int = PreferencesConfig.defaultLogRetentionDays,
        logViewerEntryLimit: Int = PreferencesConfig.defaultLogViewerEntryLimit,
        sigintGraceSeconds: Int,
        sigtermGraceSeconds: Int,
        mcpPort: Int = PreferencesConfig.defaultMCPPort
    ) {
        self.shellPath = shellPath
        self.logDirectory = logDirectory
        self.logFileSizeMiB = logFileSizeMiB
        self.logFileCount = logFileCount
        self.logRetentionDays = logRetentionDays
        self.logViewerEntryLimit = logViewerEntryLimit
        self.sigintGraceSeconds = sigintGraceSeconds
        self.sigtermGraceSeconds = sigtermGraceSeconds
        self.mcpPort = mcpPort
    }

    public static let `default` = PreferencesConfig(
        shellPath: "",
        logDirectory: defaultLogDirectory,
        logFileSizeMiB: 5,
        logFileCount: 3,
        logRetentionDays: defaultLogRetentionDays,
        logViewerEntryLimit: defaultLogViewerEntryLimit,
        sigintGraceSeconds: 8,
        sigtermGraceSeconds: 3,
        mcpPort: defaultMCPPort
    )

    private enum CodingKeys: String, CodingKey {
        case shellPath
        case logDirectory
        case logFileSizeMiB
        case logFileCount
        case logRetentionDays
        case logViewerEntryLimit
        case sigintGraceSeconds
        case sigtermGraceSeconds
        case mcpPort
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shellPath = try container.decode(String.self, forKey: .shellPath)
        logDirectory = try container.decodeIfPresent(String.self, forKey: .logDirectory)
            ?? Self.defaultLogDirectory
        logFileSizeMiB = try container.decode(Int.self, forKey: .logFileSizeMiB)
        logFileCount = try container.decode(Int.self, forKey: .logFileCount)
        logRetentionDays = try container.decodeIfPresent(Int.self, forKey: .logRetentionDays)
            ?? Self.defaultLogRetentionDays
        logViewerEntryLimit = try container.decodeIfPresent(Int.self, forKey: .logViewerEntryLimit)
            ?? Self.defaultLogViewerEntryLimit
        sigintGraceSeconds = try container.decode(Int.self, forKey: .sigintGraceSeconds)
        sigtermGraceSeconds = try container.decode(Int.self, forKey: .sigtermGraceSeconds)
        mcpPort = try container.decodeIfPresent(Int.self, forKey: .mcpPort)
            ?? Self.defaultMCPPort
    }
}
